/*
    Shredding: every value in a record's JSON as a column, at any depth.
    ------------------------------------------------------------------------
    The raw record in audit.AuditRecord stays the source of truth; the
    tables in the schema shred are what it reads as.

      - Each source has one table named for it (shred.SharePoint): one row
        per record, keyed like audit.AuditRecord (CreatedUtc, RecordId).
      - An object is followed down: each plain value inside it is a column,
        named by its path. AppAccessContext.ClientAppName becomes the column
        AppAccessContext_ClientAppName.
      - A list is a table of its own, one row per item, keyed by the record
        and the item's position (RowPath: 0, 1, 2 ...). The SharePoint list
        ExtendedProperties[] is shred.SharePoint__ExtendedProperties; each
        item's values are its columns (Name, Value). A list of plain values
        has one column, Value. A list inside an item of a list is a table
        again, its RowPath the two positions: 0.0, 0.1, 1.0.
      - A path seen as a plain value in one record and an object or a list
        in another is both: a column for the plain value, and columns or a
        table for what is inside.

    The tables and columns are not fixed. audit.ShredTable lists each table
    and the list it holds; audit.ShredField lists each value's path, its
    name as people read it (Element) and its column. When a load brings a
    path the lists do not have, it is listed and its table or column added
    before that load is merged, so no record is ever shredded with a value
    missing:

      audit.usp_DiscoverShredField   walks every record in the load waiting
                                     (audit.LoadStage), level by level, and
                                     lists the paths it finds: each window's
                                     last attempt once, as the loader scans
                                     the windows that have landed during the
                                     download (@WindowId) and the merge, before
                                     its transaction, the rest.
      audit.usp_ShredCandidates      shreds the records the merge is adding
                                     (#cand) into the source's tables, inside
                                     the merge's transaction: a record and
                                     its shredded rows arrive together or not
                                     at all.
      audit.usp_RebuildShred         shreds again from the raw records: the
                                     ones with no shredded row, or, with
                                     @Reset = 1, all of them.

    Rules:
      - Every column is NVARCHAR(MAX) and holds the value as text: numbers
        as written, true/false, and NULL for null or absent.
      - Column and table names keep letters, digits and underscore; anything
        else becomes an underscore. Two that would share a name get _2, _3.
        An Element shared by two paths (a key "a.b" and a key b inside a)
        gets " #2" on the second.
      - A value whose path holds a quote, a backslash or a control character,
        is longer than 1,000 characters, or is deeper than 16 levels, is
        listed as Skipped with the reason, and stays in the raw record only.
      - A table gets at most MaxShredColumns columns (400 unless set, never
        more than 1,000) and a source at most MaxShredTables tables (50
        unless set, never more than 500). Past that, values are listed as
        OverLimit and stay in the raw record only. This is what stops a
        record type that uses ids as names from adding columns without end.
      - Nothing is ever dropped or renamed here: a table or column, once
        added, stays.

    Safe to run again. Requires Create-AuditSearchSchema.sql.
*/
SET NOCOUNT ON;
GO

IF SCHEMA_ID(N'shred') IS NULL EXEC (N'CREATE SCHEMA shred AUTHORIZATION dbo;');
GO

/* From the first shape, which shredded top-level elements only and kept objects and lists as JSON text: its
   shredded tables cannot be turned into these in place. They are dropped, and refilled from the raw records at the
   end of this script (audit.usp_RebuildShred). Decided from the table's shape, not from "this run". */
IF OBJECT_ID(N'audit.ShredField', N'U') IS NOT NULL AND COL_LENGTH(N'audit.ShredField', N'TableId') IS NULL
BEGIN
    /* One transaction, the mark first: a run stopped part-way leaves either the old shape or the new one marked. */
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    MERGE audit.PipelineSetting AS t
    USING (SELECT N'ShredRebuildPending' AS Name) AS s ON t.Name = s.Name
    WHEN MATCHED THEN UPDATE SET Value = N'1', UpdatedUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (N'ShredRebuildPending', N'1');
    DECLARE @drop NVARCHAR(MAX);
    SELECT @drop = STRING_AGG(CAST(N'DROP TABLE shred.' + QUOTENAME(name) + N';' AS NVARCHAR(MAX)), N' ')
    FROM sys.tables WHERE schema_id = SCHEMA_ID(N'shred');
    IF @drop IS NOT NULL EXEC sys.sp_executesql @drop;
    DROP TABLE audit.ShredField;
    COMMIT TRANSACTION;
    RAISERROR('Shredding now follows objects and lists. The shredded tables were dropped; they are rebuilt from the raw records at the end of this script.', 0, 1) WITH NOWAIT;
END;
GO

IF OBJECT_ID(N'audit.ShredTable', N'U') IS NULL
    CREATE TABLE audit.ShredTable
    (
        TableId       INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ShredTable PRIMARY KEY,
        SourceKey     VARCHAR(32)     NOT NULL,
        ListPath      NVARCHAR(2000)  COLLATE Latin1_General_100_BIN2 NOT NULL,   -- '' for the record; else the parent's ListPath, the list's path in it, and [*]
        ListHash      AS CAST(HASHBYTES('SHA2_256', ListPath) AS BINARY(32)) PERSISTED,
        ParentTableId INT             NULL,                                       -- NULL for the record's own table
        ArrayPath     NVARCHAR(1000)  COLLATE Latin1_General_100_BIN2 NULL,       -- the list's JSON path inside a row of the parent table
        Element       NVARCHAR(1000)  NOT NULL,                                   -- as people read it: '' for the record, ExtendedProperties[], Datasets[].Tables[]
        TableName     SYSNAME         NULL,                                       -- in the schema shred; NULL unless Status = 'Table'
        Status        VARCHAR(16)     NOT NULL,                                   -- Table | OverLimit
        FirstSeenUtc  DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredTable_First DEFAULT (SYSUTCDATETIME()),
        FirstLoadId   INT             NULL,
        LastSeenUtc   DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredTable_Last DEFAULT (SYSUTCDATETIME()),
        TimesSeen     BIGINT          NOT NULL CONSTRAINT DF_ShredTable_Seen DEFAULT (0),     -- times the list was met; a lookback counts again
        CONSTRAINT UX_ShredTable_List UNIQUE (SourceKey, ListHash),
        CONSTRAINT CK_ShredTable_Status CHECK (Status IN ('Table', 'OverLimit')),
        CONSTRAINT CK_ShredTable_Name CHECK ((Status = 'Table' AND TableName IS NOT NULL) OR (Status <> 'Table' AND TableName IS NULL))
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.ShredTable') AND name = N'UX_ShredTable_Name')
    CREATE UNIQUE INDEX UX_ShredTable_Name ON audit.ShredTable (TableName) WHERE TableName IS NOT NULL;
GO

/*  A list an administrator chose not to split into a table of its own from now on (audit.usp_SetListSplit):
    Power Platform's PropertyCollection held 75.6 million name and value rows on one installation and was read
    four times in 28 days. NoSplit = 1 stops the merge and the rebuild from writing the list's table, and the
    tables of the lists inside it; the values stay in the raw record, and the rows already there stay until an
    administrator empties the table. 0, which every list is unless someone sets it: split as before. */
IF COL_LENGTH(N'audit.ShredTable', N'NoSplit') IS NULL
    ALTER TABLE audit.ShredTable ADD NoSplit BIT NOT NULL CONSTRAINT DF_ShredTable_NoSplit DEFAULT (0);
GO

IF OBJECT_ID(N'audit.ShredField', N'U') IS NULL
    CREATE TABLE audit.ShredField
    (
        FieldId      INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ShredField PRIMARY KEY,
        SourceKey    VARCHAR(32)     NOT NULL,
        TableId      INT             NOT NULL CONSTRAINT FK_ShredField_Table REFERENCES audit.ShredTable (TableId),
        JsonPath     NVARCHAR(1000)  COLLATE Latin1_General_100_BIN2 NOT NULL,   -- in a row of its table: $."AppAccessContext"."ClientAppName"; $ for a list of plain values
        PathHash     AS CAST(HASHBYTES('SHA2_256', JsonPath) AS BINARY(32)) PERSISTED,
        Element      NVARCHAR(1200)  COLLATE Latin1_General_100_BIN2 NOT NULL,   -- AppAccessContext.ClientAppName, ExtendedProperties[].Name: what a search names
        ColumnName   SYSNAME         NULL,                                       -- NULL unless Status = 'Column'
        Status       VARCHAR(16)     NOT NULL,                                   -- Column | Skipped | OverLimit
        Reason       NVARCHAR(200)   NULL,                                       -- why it has no column
        FirstSeenUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredField_First DEFAULT (SYSUTCDATETIME()),
        FirstLoadId  INT             NULL,
        LastSeenUtc  DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredField_Last DEFAULT (SYSUTCDATETIME()),
        TimesSeen    BIGINT          NOT NULL CONSTRAINT DF_ShredField_Seen DEFAULT (0),     -- times the value was met; a lookback counts again
        CONSTRAINT UX_ShredField_Path UNIQUE (TableId, PathHash),
        CONSTRAINT CK_ShredField_Status CHECK (Status IN ('Column', 'Skipped', 'OverLimit')),
        CONSTRAINT CK_ShredField_Column CHECK ((Status = 'Column' AND ColumnName IS NOT NULL) OR (Status <> 'Column' AND ColumnName IS NULL))
    );
GO

/* A path as a name: letters, digits and underscore kept, anything else an underscore, 100 characters at most,
   never empty and never starting with a digit. */
CREATE OR ALTER FUNCTION audit.fnShredColumnName (@JsonKey NVARCHAR(1200))
RETURNS SYSNAME
AS
BEGIN
    DECLARE @out NVARCHAR(128) = N'', @i INT = 1, @len INT = DATALENGTH(@JsonKey) / 2, @c NCHAR(1);
    IF @len > 100 SET @len = 100;
    WHILE @i <= @len
    BEGIN
        SET @c = SUBSTRING(@JsonKey, @i, 1);
        SET @out += CASE WHEN @c COLLATE Latin1_General_100_BIN2 LIKE N'[A-Za-z0-9_]' THEN @c ELSE N'_' END;
        SET @i += 1;
    END;
    IF @out = N'' SET @out = N'Field';
    IF LEFT(@out, 1) COLLATE Latin1_General_100_BIN2 LIKE N'[0-9]' SET @out = LEFT(N'_' + @out, 100);
    RETURN @out;
END;
GO

/* The limits as applied: a setting out of range reads as the default. Admin > Fields shows these, not the raw settings. */
CREATE OR ALTER FUNCTION audit.ShredLimits ()
RETURNS TABLE
AS
RETURN
    SELECT CASE WHEN c.V BETWEEN 1 AND 1000 THEN c.V ELSE 400 END AS MaxColumns,
           CASE WHEN t.V BETWEEN 1 AND 500 THEN t.V ELSE 50 END AS MaxTables,
           16 AS MaxDepth
    FROM (SELECT audit.SettingInt(N'MaxShredColumns', 400) AS V) AS c
    CROSS JOIN (SELECT audit.SettingInt(N'MaxShredTables', 50) AS V) AS t;
GO

CREATE OR ALTER PROCEDURE audit.usp_DiscoverShredField
    @SourceKey VARCHAR(32),
    @LoadId    INT = NULL,
    @FromCand  BIT = 0,         -- 1: the records in #cand (audit.usp_RebuildShred); 0: the load waiting in audit.LoadStage
    @CountSeen BIT = 1,         -- 0: a rebuild, which reads records already counted
    @WindowId  BIGINT = NULL    -- with @FromCand = 0: only this window, if it is Loaded and not scanned yet
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* The tables are named for the source, and a list's table is the source, two underscores and the list: a key
       with two underscores could take a list's name. */
    IF @SourceKey IS NULL OR @SourceKey = '' OR @SourceKey COLLATE Latin1_General_100_BIN2 LIKE '%[^A-Za-z0-9_]%' OR CHARINDEX('__', @SourceKey) > 0
    BEGIN
        DECLARE @badKey NVARCHAR(400) = CONCAT(N'Shredding refused: the source key ''', @SourceKey, N''' must be letters, digits and single underscores, which its tables'' names need. Nothing was merged.');
        THROW 50133, @badKey, 1;
    END;

    DECLARE @maxDepth INT = (SELECT MaxDepth FROM audit.ShredLimits()), @now DATETIME2(0) = SYSUTCDATETIME(),
            @ctrl NVARCHAR(10) = N'%[' + NCHAR(1) + N'-' + NCHAR(31) + N']%';

    /* ---- Walk every record, one level at a time ----------------------------- */
    /* #cur holds the objects and lists of one level, with their JSON; plain values are counted and not kept. */

    DROP TABLE IF EXISTS #seen, #cur, #nxt;
    CREATE TABLE #seen (TList NVARCHAR(2000) COLLATE Latin1_General_100_BIN2 NOT NULL, TEl NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Path NVARCHAR(1000) COLLATE Latin1_General_100_BIN2 NOT NULL, El NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Kind CHAR(1) NOT NULL, Times BIGINT NOT NULL);
    CREATE TABLE #cur  (TList NVARCHAR(2000) COLLATE Latin1_General_100_BIN2 NOT NULL, TEl NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Path NVARCHAR(1000) COLLATE Latin1_General_100_BIN2 NOT NULL, El NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Depth INT NOT NULL, Value NVARCHAR(MAX) NULL, Type TINYINT NOT NULL);
    CREATE TABLE #nxt  (TList NVARCHAR(2000) COLLATE Latin1_General_100_BIN2 NOT NULL, TEl NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Path NVARCHAR(1000) COLLATE Latin1_General_100_BIN2 NOT NULL, El NVARCHAR(1000) COLLATE DATABASE_DEFAULT NOT NULL,
                        Depth INT NOT NULL, Bad TINYINT NOT NULL, Value NVARCHAR(MAX) NULL, Type TINYINT NOT NULL);

    /* The load is walked a window at a time, so tempdb holds one window's objects, not the load's. */
    /* Only what the merge keeps: a Loaded window's last attempt, and each once (audit.LoadFieldScan). Earlier
       attempts, and windows split in two, are left in the stage table and merged by no one. */
    DECLARE @w BIGINT, @a INT;
    DECLARE @windows TABLE (WindowId BIGINT PRIMARY KEY, Attempt INT NOT NULL);
    DECLARE @scanned TABLE (WindowId BIGINT PRIMARY KEY, Attempt INT NOT NULL);
    IF @FromCand = 0
        INSERT INTO @windows (WindowId, Attempt)
        SELECT w.WindowId, w.Attempts
        FROM audit.LoadWindow AS w
        WHERE w.Status = 'Loaded' AND (@WindowId IS NULL OR w.WindowId = @WindowId)
          AND NOT EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = w.WindowId AND f.Attempt = w.Attempts);
    ELSE INSERT INTO @windows (WindowId, Attempt) VALUES (0, 0);

    WHILE 1 = 1
    BEGIN
        SET @w = (SELECT MIN(WindowId) FROM @windows);
        IF @w IS NULL BREAK;
        SET @a = (SELECT Attempt FROM @windows WHERE WindowId = @w);
        DELETE FROM @windows WHERE WindowId = @w;
        INSERT INTO @scanned (WindowId, Attempt) VALUES (@w, @a);

        /* A window the engine counted as it downloaded: its counts are this walk's, and the records are not read. */
        IF @FromCand = 0 AND EXISTS (SELECT 1 FROM audit.LoadWindow WHERE WindowId = @w AND FieldsAttempt = @a AND FieldsDepth = @maxDepth)
        BEGIN
            INSERT INTO #seen (TList, TEl, Path, El, Kind, Times)
            SELECT TList, TEl, Path, El, Kind, Times FROM audit.LoadFieldPath WHERE WindowId = @w AND Attempt = @a;
            CONTINUE;
        END;

        IF @FromCand = 0
            INSERT INTO #cur (TList, TEl, Path, El, Depth, Value, Type)
            SELECT N'', N'', N'$', N'', 0, r.Raw, 5
            FROM audit.LoadStage AS s
            CROSS APPLY (SELECT CAST(DECOMPRESS(s.AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r
            WHERE s.WindowId = @w AND s.Attempt = @a AND ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N'{';
        ELSE
            INSERT INTO #cur (TList, TEl, Path, El, Depth, Value, Type)
            SELECT N'', N'', N'$', N'', 0, r.Raw, 5
            FROM #cand AS s
            CROSS APPLY (SELECT CAST(DECOMPRESS(s.AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r
            WHERE ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N'{';

        WHILE EXISTS (SELECT 1 FROM #cur)
        BEGIN
            /* An object's members keep its table and extend its path. A list's items start a table of their own,
               each item at path $ of its row. */
            INSERT INTO #nxt (TList, TEl, Path, El, Depth, Bad, Value, Type)
            SELECT x.TList, x.TEl, LEFT(x.FullPath, 1000), LEFT(x.El, 1000), n.Depth + 1,
                   CASE WHEN n.Type = 5 AND (c.[key] = N'' OR CHARINDEX(N'"', c.[key]) > 0 OR CHARINDEX(N'\', c.[key]) > 0
                                             OR c.[key] COLLATE Latin1_General_100_BIN2 LIKE @ctrl) THEN 1
                        WHEN DATALENGTH(x.FullPath) / 2 > 1000 OR DATALENGTH(x.El) / 2 > 1000 THEN 2
                        WHEN c.[type] = 4 AND DATALENGTH(x.TList) / 2 + DATALENGTH(x.FullPath) / 2 + 3 > 2000 THEN 2
                        ELSE 0 END,
                   CASE WHEN c.[type] IN (4, 5) THEN c.[value] END,
                   c.[type]
            FROM #cur AS n
            CROSS APPLY OPENJSON(n.Value) AS c
            CROSS APPLY (SELECT
                CASE WHEN n.Type = 4 THEN n.TList + n.Path + N'[*]' ELSE n.TList END AS TList,
                CASE WHEN n.Type = 4 THEN LEFT(n.TEl + CASE WHEN n.TEl <> N'' AND n.El <> N'' THEN N'.' ELSE N'' END + n.El + N'[]', 1000) ELSE n.TEl END AS TEl,
                /* OPENJSON's key is Latin1_General_BIN2: each use says which collation it joins. */
                CASE WHEN n.Type = 4 THEN CAST(N'$' AS NVARCHAR(MAX)) COLLATE Latin1_General_100_BIN2
                     ELSE CAST(n.Path AS NVARCHAR(MAX)) + N'."' + c.[key] COLLATE Latin1_General_100_BIN2 + N'"' END AS FullPath,
                CASE WHEN n.Type = 4 THEN CAST(N'' AS NVARCHAR(MAX)) COLLATE DATABASE_DEFAULT
                     WHEN n.El = N'' THEN CAST(c.[key] AS NVARCHAR(MAX)) COLLATE DATABASE_DEFAULT
                     ELSE CAST(n.El AS NVARCHAR(MAX)) COLLATE DATABASE_DEFAULT + N'.' + c.[key] COLLATE DATABASE_DEFAULT END AS El
            ) AS x;

            INSERT INTO #seen (TList, TEl, Path, El, Kind, Times)
            SELECT TList, TEl, Path, El, k.Kind, COUNT_BIG(*)
            FROM #nxt
            CROSS APPLY (SELECT CASE WHEN Bad = 1 THEN 'K'                                  -- a name a JSON path cannot hold
                                     WHEN Bad = 2 THEN 'L'                                  -- a path too long
                                     WHEN Type IN (4, 5) AND Depth >= @maxDepth THEN 'D'    -- too deep to follow
                                     WHEN Type = 4 THEN 'A'                                 -- a list: a table
                                     WHEN Type = 5 THEN 'O'                                 -- an object: followed, no column of its own
                                     ELSE 'V' END AS Kind) AS k                             -- a plain value: a column
            GROUP BY TList, TEl, Path, El, k.Kind;

            TRUNCATE TABLE #cur;
            INSERT INTO #cur (TList, TEl, Path, El, Depth, Value, Type)
            SELECT TList, TEl, Path, El, Depth, Value, Type FROM #nxt WHERE Type IN (4, 5) AND Bad = 0 AND Depth < @maxDepth;
            TRUNCATE TABLE #nxt;
        END;
    END;

    DROP TABLE IF EXISTS #paths;
    SELECT TList, TEl, Path, El, Kind, SUM(Times) AS Times,
           CAST(HASHBYTES('SHA2_256', TList) AS BINARY(32)) AS ListHash,
           CAST(HASHBYTES('SHA2_256', Path) AS BINARY(32)) AS PathHash,
           CAST(CASE WHEN Kind = 'A' THEN HASHBYTES('SHA2_256', TList + Path + N'[*]') END AS BINARY(32)) AS NewListHash
    INTO #paths
    FROM #seen
    GROUP BY TList, TEl, Path, El, Kind;

    /* One row a path, which is what audit.ShredField is unique on. A plain value wins: a path seen both as a plain
       value and as something too deep to follow gets its column. Two names that spell one path (a key a"."b, which
       is skipped, beside a key b inside a) are one row too. */
    DROP TABLE IF EXISTS #fields;
    SELECT TList, ListHash, MIN(TEl) AS TEl, Path, PathHash,
           COALESCE(MIN(CASE WHEN Kind = 'V' THEN El END), MIN(El)) AS El,
           CASE WHEN MAX(CASE WHEN Kind = 'V' THEN 1 ELSE 0 END) = 1 THEN 'V' ELSE MAX(Kind) END AS Kind,
           SUM(Times) AS Times
    INTO #fields
    FROM #paths
    WHERE Kind IN ('V', 'K', 'L', 'D')
    GROUP BY TList, ListHash, Path, PathHash;

    /* ---- List what is new, and add its tables and columns ------------------- */
    /* Short, and one at a time: a rebuild and a merge never list the same path twice. */

    DECLARE @maxCols INT, @maxTables INT;
    SELECT @maxCols = MaxColumns, @maxTables = MaxTables FROM audit.ShredLimits();

    DECLARE @lock INT, @sql NVARCHAR(MAX), @addedCols INT = 0, @addedTables INT = 0, @notAdded INT = 0, @names NVARCHAR(1000) = N'',
            @tid INT, @parentId INT, @parentStatus VARCHAR(16), @tname SYSNAME, @tbase SYSNAME, @n INT, @status VARCHAR(16),
            @tlist NVARCHAR(2000), @tel NVARCHAR(1000), @path NVARCHAR(1000), @el NVARCHAR(1000), @kind CHAR(1), @times BIGINT,
            @element NVARCHAR(1200), @col SYSNAME, @base NVARCHAR(1200), @reason NVARCHAR(200);

    BEGIN TRANSACTION;
    EXEC @lock = sys.sp_getapplock @Resource = N'audit.ShredField:list', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = -1;
    IF @lock < 0
        THROW 50134, N'Shredding refused: the lock on the list of shredded fields was not granted. Run the same command again.', 1;

    /* The record's own table. */
    IF NOT EXISTS (SELECT 1 FROM audit.ShredTable WHERE SourceKey = @SourceKey AND ListPath = N'')
        INSERT INTO audit.ShredTable (SourceKey, ListPath, ParentTableId, ArrayPath, Element, TableName, Status, FirstSeenUtc, FirstLoadId, LastSeenUtc)
        VALUES (@SourceKey, N'', NULL, NULL, N'', @SourceKey, 'Table', @now, @LoadId, @now);

    UPDATE t
    SET LastSeenUtc = CASE WHEN @CountSeen = 1 THEN @now ELSE t.LastSeenUtc END, TimesSeen = t.TimesSeen + CASE WHEN @CountSeen = 1 THEN p.Times ELSE 0 END
    FROM audit.ShredTable AS t
    JOIN (SELECT NewListHash, SUM(Times) AS Times FROM #paths WHERE Kind = 'A' GROUP BY NewListHash) AS p ON p.NewListHash = t.ListHash
    WHERE t.SourceKey = @SourceKey;

    UPDATE f
    SET LastSeenUtc = CASE WHEN @CountSeen = 1 THEN @now ELSE f.LastSeenUtc END, TimesSeen = f.TimesSeen + CASE WHEN @CountSeen = 1 THEN p.Times ELSE 0 END
    FROM audit.ShredField AS f
    JOIN audit.ShredTable AS t ON t.TableId = f.TableId AND t.SourceKey = @SourceKey
    JOIN #fields AS p ON p.ListHash = t.ListHash AND p.PathHash = f.PathHash;

    /* New lists, parents before their children. A list inside a list that has no table has none either. */
    DECLARE lists CURSOR LOCAL FAST_FORWARD FOR
        SELECT p.TList, p.TEl, p.Path, p.El, SUM(p.Times)
        FROM #paths AS p
        WHERE p.Kind = 'A'
          AND NOT EXISTS (SELECT 1 FROM audit.ShredTable AS t WHERE t.SourceKey = @SourceKey AND t.ListHash = p.NewListHash)
        GROUP BY p.TList, p.TEl, p.Path, p.El
        ORDER BY DATALENGTH(p.TList) + DATALENGTH(p.Path), p.TList, p.Path;
    OPEN lists;
    FETCH NEXT FROM lists INTO @tlist, @tel, @path, @el, @times;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @parentId = NULL, @parentStatus = NULL;
        SELECT @parentId = TableId, @parentStatus = Status
        FROM audit.ShredTable WHERE SourceKey = @SourceKey AND ListHash = CAST(HASHBYTES('SHA2_256', @tlist) AS BINARY(32));

        IF @parentStatus = 'Table'
        BEGIN
            SET @element = LEFT(@tel + CASE WHEN @tel <> N'' AND @el <> N'' THEN N'.' ELSE N'' END + @el + N'[]', 1000);
            SET @tname = NULL;
            IF (SELECT COUNT(*) FROM audit.ShredTable WHERE SourceKey = @SourceKey AND Status = 'Table') >= @maxTables
                SET @status = 'OverLimit';
            ELSE
            BEGIN
                SET @status = 'Table';
                SET @tbase = LEFT(@SourceKey + N'__' + audit.fnShredColumnName(REPLACE(@element, N'[]', N'')), 100);
                SET @tname = @tbase;
                SET @n = 1;
                WHILE EXISTS (SELECT 1 FROM audit.ShredTable WHERE TableName = @tname) OR OBJECT_ID(N'shred.' + QUOTENAME(@tname)) IS NOT NULL
                BEGIN
                    SET @n += 1;
                    SET @tname = @tbase + N'_' + CAST(@n AS NVARCHAR(10));
                END;
                SET @addedTables += 1;
            END;
            INSERT INTO audit.ShredTable (SourceKey, ListPath, ParentTableId, ArrayPath, Element, TableName, Status, FirstSeenUtc, FirstLoadId, LastSeenUtc, TimesSeen)
            VALUES (@SourceKey, @tlist + @path + N'[*]', @parentId, @path, @element, @tname, @status, @now, @LoadId, @now, @times);
            IF @status <> 'Table' SET @notAdded += 1;
        END;
        FETCH NEXT FROM lists INTO @tlist, @tel, @path, @el, @times;
    END;
    CLOSE lists;
    DEALLOCATE lists;

    /* New values. */
    DECLARE fresh CURSOR LOCAL FAST_FORWARD FOR
        SELECT t.TableId, p.TEl, p.Path, p.El, p.Kind, p.Times
        FROM #fields AS p
        JOIN audit.ShredTable AS t ON t.SourceKey = @SourceKey AND t.ListHash = p.ListHash AND t.Status = 'Table'
        WHERE NOT EXISTS (SELECT 1 FROM audit.ShredField AS f WHERE f.TableId = t.TableId AND f.PathHash = p.PathHash)
        ORDER BY t.TableId, p.Path;
    OPEN fresh;
    FETCH NEXT FROM fresh INTO @tid, @tel, @path, @el, @kind, @times;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @col = NULL, @reason = NULL;
        SET @base = LEFT(@tel + CASE WHEN @tel <> N'' AND @el <> N'' THEN N'.' ELSE N'' END + @el, 1100);
        SET @element = @base;
        SET @n = 1;
        WHILE EXISTS (SELECT 1 FROM audit.ShredField WHERE SourceKey = @SourceKey AND Element = @element)
        BEGIN
            SET @n += 1;
            SET @element = @base + N' #' + CAST(@n AS NVARCHAR(10));
        END;

        IF @kind = 'K'      SELECT @status = 'Skipped', @reason = N'A name in its path holds a quote, a backslash or a control character.';
        ELSE IF @kind = 'L' SELECT @status = 'Skipped', @reason = N'Its path is longer than 1,000 characters.';
        ELSE IF @kind = 'D' SELECT @status = 'Skipped', @reason = CONCAT(N'It is deeper than ', @maxDepth, N' levels.');
        ELSE IF (SELECT COUNT(*) FROM audit.ShredField WHERE TableId = @tid AND Status = 'Column') >= @maxCols
            SELECT @status = 'OverLimit', @reason = CONCAT(N'Its table reached ', @maxCols, N' columns (MaxShredColumns).');
        ELSE
        BEGIN
            SET @status = 'Column';
            SET @base = CASE WHEN @el = N'' THEN N'Value' ELSE audit.fnShredColumnName(@el) END;
            SET @col = @base;
            SET @n = 1;
            WHILE @col IN (N'CreatedUtc', N'RecordId', N'RowPath')
               OR EXISTS (SELECT 1 FROM audit.ShredField WHERE TableId = @tid AND ColumnName = @col)
            BEGIN
                SET @n += 1;
                SET @col = LEFT(@base, 100) + N'_' + CAST(@n AS NVARCHAR(10));
            END;
        END;

        INSERT INTO audit.ShredField (SourceKey, TableId, JsonPath, Element, ColumnName, Status, Reason, FirstSeenUtc, FirstLoadId, LastSeenUtc, TimesSeen)
        VALUES (@SourceKey, @tid, @path, @element, @col, @status, @reason, @now, @LoadId, @now, @times);

        IF @status = 'Column'
        BEGIN
            SET @addedCols += 1;
            IF LEN(@names) < 800 SET @names += CASE WHEN @names = N'' THEN N'' ELSE N', ' END + @element;
        END
        ELSE SET @notAdded += 1;

        FETCH NEXT FROM fresh INTO @tid, @tel, @path, @el, @kind, @times;
    END;
    CLOSE fresh;
    DEALLOCATE fresh;

    /* Every listed table and column exists. From the lists, not from "this run": a run stopped part-way is put
       right by the next. */
    DECLARE tableList CURSOR LOCAL FAST_FORWARD FOR
        SELECT TableId, TableName, ParentTableId FROM audit.ShredTable WHERE SourceKey = @SourceKey AND Status = 'Table' ORDER BY TableId;
    OPEN tableList;
    FETCH NEXT FROM tableList INTO @tid, @tname, @parentId;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF OBJECT_ID(N'shred.' + QUOTENAME(@tname), N'U') IS NULL
        BEGIN
            SET @sql = N'CREATE TABLE shred.' + QUOTENAME(@tname) + N'
            (
                CreatedUtc DATETIME2(7)  NOT NULL,
                RecordId   VARCHAR(64)   NOT NULL,'
                + CASE WHEN @parentId IS NULL THEN N'' ELSE N'
                RowPath    VARCHAR(200)  NOT NULL,   -- the item''s position in its list: 0, 1 ... and 0.1 for a list in a list' END + N'
                CONSTRAINT ' + QUOTENAME(LEFT(N'PK_shred_' + @tname, 128)) + N' PRIMARY KEY CLUSTERED (CreatedUtc, RecordId'
                + CASE WHEN @parentId IS NULL THEN N'' ELSE N', RowPath' END + N') WITH (DATA_COMPRESSION = PAGE)
            )'   /* where the records are split by day, so are their fields */
            + CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                                WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay')
                   THEN N' ON psAuditDay (CreatedUtc)' ELSE N'' END + N';';
            EXEC sys.sp_executesql @sql;
        END;

        SET @sql = NULL;
        SELECT @sql = STRING_AGG(CAST(QUOTENAME(f.ColumnName) + N' NVARCHAR(MAX) NULL' AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY f.FieldId)
        FROM audit.ShredField AS f
        WHERE f.TableId = @tid AND f.Status = 'Column'
          AND NOT EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'shred.' + QUOTENAME(@tname)) AND c.name = f.ColumnName);
        IF @sql IS NOT NULL
        BEGIN
            SET @sql = N'ALTER TABLE shred.' + QUOTENAME(@tname) + N' ADD ' + @sql + N';';
            EXEC sys.sp_executesql @sql;
        END;

        FETCH NEXT FROM tableList INTO @tid, @tname, @parentId;
    END;
    CLOSE tableList;
    DEALLOCATE tableList;

    /* In the same transaction as the counts: a window is marked scanned exactly when its paths are listed. */
    IF @FromCand = 0
        INSERT INTO audit.LoadFieldScan (WindowId, Attempt)
        SELECT s.WindowId, s.Attempt FROM @scanned AS s
        WHERE NOT EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = s.WindowId AND f.Attempt = s.Attempt);

    COMMIT TRANSACTION;

    DECLARE @msg NVARCHAR(1200);
    IF @addedCols > 0 OR @addedTables > 0
    BEGIN
        SET @msg = CONCAT(@SourceKey, N': ', @addedCols, N' new value(s) in this load, each now a column', CASE WHEN @addedTables > 0 THEN CONCAT(N', and ', @addedTables, N' new list(s), each now a table') ELSE N'' END,
                          N': ', @names, CASE WHEN LEN(@names) >= 800 THEN N' ...' ELSE N'' END);
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
    IF @notAdded > 0
    BEGIN
        SET @msg = CONCAT(@SourceKey, N': ', @notAdded, N' new value(s) or list(s) were not given a column or table (Admin > Fields says why). They stay in the raw record.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
END;
GO

CREATE OR ALTER PROCEDURE audit.usp_ShredCandidates
    @SourceKey VARCHAR(32),
    @AllNew    BIT = 0          -- 1: no record in #cand was this source's until now (the merge): a field row one has already is a leftover
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* THROW, not RAISERROR: the merge must not commit records it could not shred. */
    IF OBJECT_ID(N'tempdb..#cand') IS NULL
        THROW 50131, N'audit.usp_ShredCandidates is run by the merge, which gives it the records to shred (#cand).', 1;

    DECLARE @mainName SYSNAME = (SELECT TableName FROM audit.ShredTable WHERE SourceKey = @SourceKey AND ListPath = N'' AND Status = 'Table');
    IF @mainName IS NULL OR OBJECT_ID(N'shred.' + QUOTENAME(@mainName), N'U') IS NULL
    BEGIN
        DECLARE @refused NVARCHAR(400) = CONCAT(N'Shredding refused: the shredded table of ', @SourceKey, N' does not exist. audit.usp_DiscoverShredField creates it, and says why when it cannot; the merge runs that first. Nothing was merged.');
        THROW 50132, @refused, 1;
    END;

    /* A record not shredded yet. The lists are filled first and the record's own row last, so this holds for them all. */
    DECLARE @notYet NVARCHAR(400) = N'NOT EXISTS (SELECT 1 FROM shred.' + QUOTENAME(@mainName) + N' AS x WHERE x.CreatedUtc = c.CreatedDateTime AND x.RecordId = c.RecordId)',
            /* The record's text. It is named several times below, and SQL Server unpacked the record anew for each: the
               aggregate over its one value, which changes nothing, makes it do so once. Half the processor time. */
            @raw NVARCHAR(400) = N'
FROM #cand AS c
CROSS APPLY (SELECT MAX(d.Raw) AS Raw FROM (VALUES (CAST(DECOMPRESS(c.AuditDataGz) AS NVARCHAR(MAX)))) AS d (Raw)) AS r',
            @valid NVARCHAR(200) = N'CASE WHEN ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N''{'' THEN r.Raw END',
            /* A statement that decompresses and parses every record is CPU work that divides well, yet the optimizer
               often costs it as one core's: it is told to prefer the cores the database allows (MAXDOP 1 stays 1). */
            @cores NVARCHAR(100) = N'
OPTION (USE HINT(''ENABLE_PARALLEL_PLAN_PREFERENCE''))';

    DECLARE @tid INT, @tname SYSNAME, @level INT, @levels INT, @from NVARCHAR(MAX), @prev NVARCHAR(MAX), @rowPath NVARCHAR(MAX),
            @cols NVARCHAR(MAX), @sel NVARCHAR(MAX), @with NVARCHAR(MAX), @sql NVARCHAR(MAX), @item NVARCHAR(20), @arrayPath NVARCHAR(1000),
            @topKey NVARCHAR(1000), @rest NVARCHAR(1000), @where NVARCHAR(MAX), @opt NVARCHAR(100);

    DROP TABLE IF EXISTS #chain, #f, #want, #skip, #unshredded;
    CREATE TABLE #chain (Lvl INT NOT NULL PRIMARY KEY, ArrayPath NVARCHAR(1000) NOT NULL);

    /* The records that have no shredded row yet, found once, before anything is written. Each statement below used
       to look every record up in the record's own field table for itself, and the last of them did so in the
       table it was writing, on several cores: a statement that reads what it writes is the kind that can stop
       itself (see the merge). In a merge every record in hand is new, and then nothing is looked up at all. */
    CREATE TABLE #unshredded (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, PRIMARY KEY (CreatedDateTime, RecordId));
    SET @sql = N'INSERT INTO #unshredded (CreatedDateTime, RecordId) SELECT c.CreatedDateTime, c.RecordId FROM #cand AS c WHERE ' + @notYet + N';';
    EXEC sys.sp_executesql @sql;

    /* A purge deletes records and their field rows a table at a time. One that was interrupted, and whose boundary
       was then moved back, leaves field rows with no record. The same records can arrive again: their old rows go
       first, here from the record's own table and below from each list's, and they are shredded anew. Left in
       place they stopped the merge (a list's row already there), or would pass a record off as shredded whose
       lists are gone. Only when some are found is anything done; looking costs one seek a record and table. */
    DECLARE @stale BIGINT, @staleMsg NVARCHAR(400), @staleFrom NVARCHAR(MAX), @sorted BIT;
    IF @AllNew = 1 AND (SELECT COUNT_BIG(*) FROM #unshredded) < (SELECT COUNT_BIG(*) FROM #cand)
    BEGIN
        SET @sql = N'DELETE t FROM #cand AS c JOIN shred.' + QUOTENAME(@mainName) + N' AS t ON t.CreatedUtc = c.CreatedDateTime AND t.RecordId = c.RecordId OPTION (MAXDOP 1, LOOP JOIN, FORCE ORDER); SET @stale = @@ROWCOUNT;';
        EXEC sys.sp_executesql @sql, N'@stale BIGINT OUTPUT', @stale = @stale OUTPUT;
        INSERT INTO #unshredded (CreatedDateTime, RecordId)
        SELECT c.CreatedDateTime, c.RecordId FROM #cand AS c
        WHERE NOT EXISTS (SELECT 1 FROM #unshredded AS x WHERE x.CreatedDateTime = c.CreatedDateTime AND x.RecordId = c.RecordId);
        SET @staleMsg = CONCAT(N'shred.', @mainName, N': ', FORMAT(@stale, 'N0'), N' field row(s) without a record, left by an interrupted purge, made anew for records that arrived again.');
        RAISERROR(@staleMsg, 0, 1) WITH NOWAIT;
    END;
    SET @notYet = CASE WHEN (SELECT COUNT_BIG(*) FROM #unshredded) = (SELECT COUNT_BIG(*) FROM #cand) THEN N'1 = 1'
                       ELSE N'EXISTS (SELECT 1 FROM #unshredded AS x WHERE x.CreatedDateTime = c.CreatedDateTime AND x.RecordId = c.RecordId)' END;

    /* The lists that are not split any more (audit.ShredTable.NoSplit), and the lists inside them: no table of
       theirs is written here, and no record is read for them. */
    CREATE TABLE #skip (TableId INT NOT NULL PRIMARY KEY);
    IF EXISTS (SELECT 1 FROM audit.ShredTable WHERE SourceKey = @SourceKey AND NoSplit = 1)
    BEGIN
        WITH down AS
        (
            SELECT TableId FROM audit.ShredTable WHERE SourceKey = @SourceKey AND NoSplit = 1 AND ParentTableId IS NOT NULL
            UNION ALL
            SELECT t.TableId FROM audit.ShredTable AS t JOIN down AS d ON t.ParentTableId = d.TableId
        )
        INSERT INTO #skip (TableId) SELECT DISTINCT TableId FROM down;
    END;
    CREATE TABLE #f (N INT NOT NULL, ColumnName SYSNAME NOT NULL, JsonPath NVARCHAR(1000) NOT NULL);

    /* The lists, read once. Most records hold none of a source's lists, and each list's table used to decompress
       and parse every record to find that out: 27 lists, 27 passes. One pass now keeps, per record, the top-level
       objects and lists some table starts from (#top); each list's table then reads only the records that have it.
       A key written twice in one record is taken as JSON_QUERY takes it, the first, whatever it holds: so every
       value under a wanted key is read (T is its JSON type), and only then the plain ones dropped. A list under a
       key longer than 400 characters is read the old way. */
    CREATE TABLE #want (K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY);
    /* #top is filled on several cores at once only when the caller made it before its transaction and it is as
       made: empty, with no index. A table made inside an open transaction and then filled on several cores stops
       the statement on itself when its rows are large (see audit.usp_MergeAuditSearchLoad), so one made here, or
       used before, is filled by one thread; the reading and parsing still use every core. */
    DECLARE @topLock NVARCHAR(20) = N' WITH (TABLOCK)', @makeTop BIT = 0;
    IF OBJECT_ID(N'tempdb..#top') IS NULL SET @makeTop = 1;
    ELSE IF NOT EXISTS (SELECT 1 FROM tempdb.sys.indexes WHERE object_id = OBJECT_ID(N'tempdb..#top') AND index_id = 0) SET @makeTop = 1;
    ELSE IF EXISTS (SELECT 1 FROM #top) SET @makeTop = 1;
    IF @makeTop = 1
    BEGIN
        DROP TABLE IF EXISTS #top;
        CREATE TABLE #top (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL,
                           K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL, T TINYINT NOT NULL, V NVARCHAR(MAX) NULL);
        IF @@TRANCOUNT > 0 SET @topLock = N'';
    END;
    INSERT INTO #want (K)
    SELECT DISTINCT SUBSTRING(t.ArrayPath, 4, CHARINDEX(N'"', t.ArrayPath, 4) - 4)
    FROM audit.ShredTable AS t
    JOIN audit.ShredTable AS m ON m.TableId = t.ParentTableId AND m.ParentTableId IS NULL
    WHERE t.SourceKey = @SourceKey AND t.Status = 'Table' AND t.ArrayPath LIKE N'$."_%"%' AND CHARINDEX(N'"', t.ArrayPath, 4) BETWEEN 5 AND 404
      AND t.TableId NOT IN (SELECT TableId FROM #skip);

    IF EXISTS (SELECT 1 FROM #want)
    BEGIN
        SET @sql = N'
INSERT INTO #top' + @topLock + N' (CreatedDateTime, RecordId, K, T, V)
SELECT c.CreatedDateTime, c.RecordId, e.[key], e.[type], CASE WHEN e.[type] IN (4, 5) THEN e.[value] END' + @raw + N'
CROSS APPLY OPENJSON(' + @valid + N') AS e
WHERE e.[key] COLLATE Latin1_General_100_BIN2 IN (' + (SELECT STRING_AGG(CAST(N'N''' + REPLACE(K, N'''', N'''''') + N'''' AS NVARCHAR(MAX)), N', ') FROM #want) + N')
  AND ' + @notYet + @cores + N';';
        EXEC sys.sp_executesql @sql;

        IF EXISTS (SELECT 1 FROM #top GROUP BY CreatedDateTime, RecordId, K HAVING COUNT(*) > 1)
        BEGIN
            DROP TABLE IF EXISTS #twice;
            SELECT CreatedDateTime, RecordId, K INTO #twice FROM #top GROUP BY CreatedDateTime, RecordId, K HAVING COUNT(*) > 1;
            DELETE t FROM #top AS t JOIN #twice AS d ON d.CreatedDateTime = t.CreatedDateTime AND d.RecordId = t.RecordId AND d.K = t.K;
            SET @sql = N'
INSERT INTO #top (CreatedDateTime, RecordId, K, T, V)
SELECT c.CreatedDateTime, c.RecordId, d.K, 4, JSON_QUERY(' + @valid + N', N''$."'' + d.K + N''"'')' + @raw + N'
JOIN #twice AS d ON d.CreatedDateTime = c.CreatedDateTime AND d.RecordId = c.RecordId
WHERE JSON_QUERY(' + @valid + N', N''$."'' + d.K + N''"'') IS NOT NULL;';
            EXEC sys.sp_executesql @sql;
        END;
        DELETE FROM #top WHERE V IS NULL;
        CREATE CLUSTERED INDEX CIX_top ON #top (K, CreatedDateTime, RecordId);
    END;

    DECLARE tableList CURSOR LOCAL FAST_FORWARD FOR
        SELECT TableId, TableName
        FROM audit.ShredTable
        WHERE SourceKey = @SourceKey AND Status = 'Table' AND OBJECT_ID(N'shred.' + QUOTENAME(TableName), N'U') IS NOT NULL
          AND TableId NOT IN (SELECT TableId FROM #skip)
        ORDER BY CASE WHEN ParentTableId IS NULL THEN 1 ELSE 0 END, TableId;      -- the record's own table last
    OPEN tableList;
    FETCH NEXT FROM tableList INTO @tid, @tname;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* The lists from the record down to this one. */
        TRUNCATE TABLE #chain;
        WITH up AS
        (
            SELECT TableId, ParentTableId, ArrayPath, 0 AS Up FROM audit.ShredTable WHERE TableId = @tid
            UNION ALL
            SELECT t.TableId, t.ParentTableId, t.ArrayPath, u.Up + 1 FROM audit.ShredTable AS t JOIN up AS u ON t.TableId = u.ParentTableId
        )
        INSERT INTO #chain (Lvl, ArrayPath)
        SELECT ROW_NUMBER() OVER (ORDER BY Up DESC), ArrayPath FROM up WHERE ParentTableId IS NOT NULL;

        SELECT @from = @raw, @prev = @valid, @rowPath = NULL, @item = NULL, @level = 1, @levels = (SELECT COUNT(*) FROM #chain),
               @where = @notYet, @opt = @cores;
        WHILE @level <= @levels
        BEGIN
            /* JSON_QUERY returns the list, or NULL where this record has a plain value or an object there. */
            SET @arrayPath = (SELECT ArrayPath FROM #chain WHERE Lvl = @level);
            SET @topKey = CASE WHEN @level = 1 AND @arrayPath LIKE N'$."_%"%' AND CHARINDEX(N'"', @arrayPath, 4) BETWEEN 5 AND 404
                               THEN SUBSTRING(@arrayPath, 4, CHARINDEX(N'"', @arrayPath, 4) - 4) END;
            IF @topKey IS NOT NULL AND EXISTS (SELECT 1 FROM #want WHERE K = @topKey)
            BEGIN
                /* From the records that have the top-level value the list is in: it is the list, or holds it. */
                SET @rest = SUBSTRING(@arrayPath, CHARINDEX(N'"', @arrayPath, 4) + 1, 1000);
                SET @from = N'
FROM #top AS c
CROSS APPLY (SELECT ' + CASE WHEN @rest = N'' THEN N'c.V' ELSE N'JSON_QUERY(c.V, N''$' + REPLACE(@rest, N'''', N'''''') + N''')' END + N' AS q) AS q1
CROSS APPLY OPENJSON(CASE WHEN LEFT(q1.q, 1) = N''['' THEN q1.q END) AS e1';
                SET @where = N'c.K = N''' + REPLACE(@topKey, N'''', N'''''') + N'''';
                SET @opt = N'';
            END
            ELSE
            SET @from += CONCAT(N'
CROSS APPLY (SELECT JSON_QUERY(', @prev, N', N''', REPLACE(@arrayPath, N'''', N''''''), N''') AS q) AS q', @level, N'
CROSS APPLY OPENJSON(CASE WHEN LEFT(q', @level, N'.q, 1) = N''['' THEN q', @level, N'.q END) AS e', @level);
            SET @item = CONCAT(N'e', @level);
            SET @prev = CONCAT(N'CASE WHEN ', @item, N'.[type] IN (4, 5) THEN ', @item, N'.[value] END');
            SET @rowPath = CASE WHEN @rowPath IS NULL THEN @item + N'.[key]' ELSE @rowPath + N' + N''.'' + ' + @item + N'.[key]' END;
            SET @level += 1;
        END;

        TRUNCATE TABLE #f;
        INSERT INTO #f (N, ColumnName, JsonPath)
        SELECT ROW_NUMBER() OVER (ORDER BY f.FieldId), f.ColumnName, f.JsonPath
        FROM audit.ShredField AS f
        WHERE f.TableId = @tid AND f.Status = 'Column'
          AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'shred.' + QUOTENAME(@tname)) AND c.name = f.ColumnName);

        /* Plain values inside the object (the record, or a list's item) come from one OPENJSON ... WITH; the item of
           a list of plain values is the value itself. */
        SELECT @cols = NULL, @sel = NULL, @with = NULL;
        SELECT @cols = STRING_AGG(CAST(QUOTENAME(ColumnName) AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N),
               @sel  = STRING_AGG(CAST(CASE WHEN JsonPath = N'$' THEN CONCAT(N'CASE WHEN ', @item, N'.[type] NOT IN (4, 5) THEN ', @item, N'.[value] END')
                                            ELSE CONCAT(N'p.c', N) END AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N)
        FROM #f;
        SELECT @with = STRING_AGG(CAST(CONCAT(N'c', N, N' NVARCHAR(MAX) N''', REPLACE(JsonPath, N'''', N''''''), N'''') AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N)
        FROM #f WHERE JsonPath <> N'$';

        IF @with IS NOT NULL
            SET @from += N'
OUTER APPLY OPENJSON(' + CASE WHEN @item IS NULL THEN @valid ELSE CONCAT(N'CASE WHEN ', @item, N'.[type] = 5 THEN ', @item, N'.[value] END') END
                       + N') WITH (' + @with + N') AS p';

        /* A list's rows left with no record: see above. Looked for only among the records this statement reads, by
           a seek on the table's key each and never by reading the table, however large it is; deleted, when there
           are any, on one core. */
        IF @rowPath IS NOT NULL
        BEGIN
            SET @staleFrom = CASE WHEN @opt = N'' THEN N' FROM #top AS c' ELSE N' FROM #unshredded AS c' END
                           + N' JOIN shred.' + QUOTENAME(@tname) + N' AS t ON t.CreatedUtc = c.CreatedDateTime AND t.RecordId = c.RecordId'
                           + CASE WHEN @opt = N'' THEN N' WHERE ' + @where ELSE N'' END;
            SET @sql = N'SELECT @stale = COUNT_BIG(*)' + @staleFrom + N' OPTION (LOOP JOIN, FORCE ORDER);';
            EXEC sys.sp_executesql @sql, N'@stale BIGINT OUTPUT', @stale = @stale OUTPUT;
            IF @stale > 0
            BEGIN
                SET @sql = N'DELETE t' + @staleFrom + N' OPTION (MAXDOP 1, LOOP JOIN, FORCE ORDER);';
                EXEC sys.sp_executesql @sql;
                SET @staleMsg = CONCAT(N'shred.', @tname, N': ', FORMAT(@stale, 'N0'), N' list row(s) without a record, left by an interrupted purge, made anew for records that arrived again.');
                RAISERROR(@staleMsg, 0, 1) WITH NOWAIT;
            END;
        END;

        /* Read from the records on several cores and written in the order of the table's key. The cores, each with a
           stretch of the records, then handed theirs over one after another: eight cores worked as one. What helps is
           a sort of the records before they are parsed, which SQL Server adds when a statement also reads the table
           it writes. One look for a key no record has is enough for that: it is made once and finds nothing. The
           sort is given a tenth of the memory queries have, so that searches are not kept waiting for theirs. A
           columnstore has no such order. */
        SET @sorted = CASE WHEN @opt = N'' OR EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'shred.' + QUOTENAME(@tname)) AND type = 5) THEN 0 ELSE 1 END;
        SET @sql = N'
INSERT INTO shred.' + QUOTENAME(@tname) + N' (CreatedUtc, RecordId' + CASE WHEN @rowPath IS NULL THEN N'' ELSE N', RowPath' END
            + ISNULL(N', ' + @cols, N'') + N')
SELECT c.CreatedDateTime, c.RecordId' + ISNULL(N', ' + @rowPath, N'') + ISNULL(N', ' + @sel, N'')
            + @from + N'
WHERE ' + @where + CASE WHEN @sorted = 1 THEN N'
  AND NOT EXISTS (SELECT 1 FROM shred.' + QUOTENAME(@tname) + N' AS w WHERE w.CreatedUtc = ''0001-01-01'' AND w.RecordId = '''')
OPTION (MAX_GRANT_PERCENT = 10, USE HINT(''ENABLE_PARALLEL_PLAN_PREFERENCE''))' ELSE @opt END + N';';

        EXEC sys.sp_executesql @sql;
        FETCH NEXT FROM tableList INTO @tid, @tname;
    END;
    CLOSE tableList;
    DEALLOCATE tableList;
END;
GO

/* The name of the copy a conversion fills beside a field table (audit.usp_ConvertFieldTable): shred.<table>__build. A
   list called "build" in a source's records has a field table of that very name, which must never be taken for a
   copy and dropped: a name that is a field table's is passed over, for __build_2 and so on. A stopped conversion's
   copy is found by the same name, and no new field table is given the name of a copy that is there. */
CREATE OR ALTER FUNCTION audit.FieldTableCopyName (@TableName SYSNAME)
RETURNS SYSNAME
AS
BEGIN
    DECLARE @base SYSNAME = LEFT(@TableName, 110) + N'__build', @name SYSNAME, @n INT = 1;
    SET @name = @base;
    WHILE EXISTS (SELECT 1 FROM audit.ShredTable WHERE TableName = @name)
    BEGIN
        SET @n += 1;
        SET @name = @base + N'_' + CAST(@n AS NVARCHAR(10));
    END;
    RETURN @name;
END;
GO

/* Shreds again from the raw records, in batches: the records of a source with no shredded row, or with @Reset = 1
   every record, its shredded rows deleted first. Use it after raising MaxShredColumns or MaxShredTables (values
   listed as OverLimit stay so: delete their rows from audit.ShredField first), or after an upgrade. Run it while
   no load runs: the run lock is the caller's (the installer holds it). */
CREATE OR ALTER PROCEDURE audit.usp_RebuildShred
    @SourceKey VARCHAR(32) = NULL,
    @Reset     BIT = 0,
    @BatchRows INT = 50000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @BatchRows IS NULL OR @BatchRows < 1000 OR @BatchRows > 1000000 SET @BatchRows = 50000;

    DECLARE @s VARCHAR(32), @tname SYSNAME, @sql NVARCHAR(MAX), @c DATETIME2(7), @r VARCHAR(64), @n BIGINT, @done BIGINT, @lock INT, @msg NVARCHAR(400);

    CREATE TABLE #cand (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, AuditDataGz VARBINARY(MAX) NULL,
                        PRIMARY KEY (CreatedDateTime, RecordId));

    DECLARE sources CURSOR LOCAL FAST_FORWARD FOR
        SELECT SourceKey FROM audit.Source WHERE @SourceKey IS NULL OR SourceKey = @SourceKey ORDER BY SourceKey;
    OPEN sources;
    FETCH NEXT FROM sources INTO @s;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @Reset = 1
        BEGIN
            /* Marked first, so a reset stopped part-way is finished by the installer's next run; and under the merge's
               lock, so no merge lands between the tables of one record. */
            BEGIN TRANSACTION;
            EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = -1;
            IF @lock < 0 THROW 50135, N'Rebuild refused: the merge lock on audit.AuditRecord was not granted. Run the same command again.', 1;
            MERGE audit.PipelineSetting AS t
            USING (SELECT N'ShredRebuildPending' AS Name) AS s ON t.Name = s.Name
            WHEN MATCHED THEN UPDATE SET Value = N'1', UpdatedUtc = SYSUTCDATETIME()
            WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (N'ShredRebuildPending', N'1');
            DECLARE wipe CURSOR LOCAL FAST_FORWARD FOR
                SELECT TableName FROM audit.ShredTable
                WHERE SourceKey = @s AND Status = 'Table' AND OBJECT_ID(N'shred.' + QUOTENAME(TableName), N'U') IS NOT NULL;
            OPEN wipe;
            FETCH NEXT FROM wipe INTO @tname;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                /* And the copy a stopped conversion left of it (audit.usp_ConvertFieldTable), whose values are the
                   ones being replaced: carried on with, it would bring them back. */
                SET @sql = N'TRUNCATE TABLE shred.' + QUOTENAME(@tname) + N'; DROP TABLE IF EXISTS shred.' + QUOTENAME(audit.FieldTableCopyName(@tname)) + N';';
                EXEC sys.sp_executesql @sql;
                FETCH NEXT FROM wipe INTO @tname;
            END;
            CLOSE wipe;
            DEALLOCATE wipe;
            COMMIT TRANSACTION;
        END;

        SELECT @c = '0001-01-01', @r = '', @done = 0;
        WHILE 1 = 1
        BEGIN
            TRUNCATE TABLE #cand;
            INSERT INTO #cand (CreatedDateTime, RecordId, AuditDataGz)
            SELECT TOP (@BatchRows) a.CreatedUtc, a.RecordId, a.AuditDataGz
            FROM audit.AuditRecord AS a
            WHERE a.SourceKey = @s AND (a.CreatedUtc > @c OR (a.CreatedUtc = @c AND a.RecordId > @r))
            ORDER BY a.CreatedUtc, a.RecordId;
            SET @n = @@ROWCOUNT;
            IF @n = 0 BREAK;
            SELECT TOP (1) @c = CreatedDateTime, @r = RecordId FROM #cand ORDER BY CreatedDateTime DESC, RecordId DESC;

            EXEC audit.usp_DiscoverShredField @SourceKey = @s, @FromCand = 1, @CountSeen = 0;

            /* Made before the transaction, so audit.usp_ShredCandidates can fill it on several cores: see there. */
            DROP TABLE IF EXISTS #top;
            CREATE TABLE #top (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL,
                               K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL, T TINYINT NOT NULL, V NVARCHAR(MAX) NULL);

            BEGIN TRANSACTION;
            EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = -1;
            IF @lock < 0 THROW 50135, N'Rebuild refused: the merge lock on audit.AuditRecord was not granted. Run the same command again.', 1;
            EXEC audit.usp_ShredCandidates @SourceKey = @s;
            COMMIT TRANSACTION;
            SET @done += @n;
        END;

        IF @done > 0
        BEGIN
            SET @msg = CONCAT(@s, N': ', @done, N' record(s) read and shredded where they had no shredded row.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        FETCH NEXT FROM sources INTO @s;
    END;
    CLOSE sources;
    DEALLOCATE sources;

    /* Every record of every source asked for now has its shredded rows. Only a run over all sources clears a mark,
       since only it covers whatever the mark was for. */
    IF @SourceKey IS NULL DELETE FROM audit.PipelineSetting WHERE Name = N'ShredRebuildPending';
END;
GO

/* Stops a list being split into its table, or starts it again (audit.ShredTable.NoSplit), and can empty the table.

   @TableName is the list's table as Admin > Fields and audit.ShredTable name it (PowerPlatform__PropertyCollection).
   @Split = 0 stops the merge and the rebuild writing it and the tables of the lists inside it, from the next
   merge; the rows already there stay, and searches still find them. @Split = 1 starts it again from the next
   merge; records merged meanwhile have no rows in it until audit.usp_RebuildShred @SourceKey = ..., @Reset = 1
   shreds the source again. @Empty = 1, with @Split = 0, also empties those tables (TRUNCATE): it is refused
   while a load is unfinished, because a merge may be writing them. The record's own table (shred.<source>) is
   not a list and is refused. Returns the list's row. */
CREATE OR ALTER PROCEDURE audit.usp_SetListSplit
    @TableName SYSNAME,
    @Split     BIT,
    @Empty     BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @id INT, @parent INT, @msg NVARCHAR(600), @sql NVARCHAR(MAX), @name SYSNAME, @rows BIGINT = 0;
    SELECT @id = TableId, @parent = ParentTableId FROM audit.ShredTable WHERE TableName = @TableName AND Status = 'Table';
    SET @Empty = ISNULL(@Empty, 0);
    IF @id IS NULL
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: there is no field table named ', @TableName, N'. SELECT SourceKey, Element, TableName, NoSplit FROM audit.ShredTable; lists them.');
        THROW 50170, @msg, 1;
    END;
    IF @parent IS NULL
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: ', @TableName, N' is the record''s own field table, not a list. Only a list''s table can be left unsplit.');
        THROW 50171, @msg, 1;
    END;
    IF @Split IS NULL OR (@Split = 1 AND @Empty = 1)
        THROW 50172, N'Nothing was changed: @Split is 0 (stop splitting) or 1 (split again), and @Empty = 1 goes with @Split = 0 only.', 1;
    IF @Empty = 1 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
        THROW 50173, N'Nothing was changed: a load is unfinished (audit.Load has a row with no MergedUtc), and its merge may be writing this table. Empty it when no load is running.', 1;

    UPDATE audit.ShredTable SET NoSplit = CASE WHEN @Split = 1 THEN 0 ELSE 1 END WHERE TableId = @id;

    IF @Empty = 1
    BEGIN
        DECLARE emptied CURSOR LOCAL FAST_FORWARD FOR
            WITH down AS
            (
                SELECT TableId, TableName FROM audit.ShredTable WHERE TableId = @id
                UNION ALL
                SELECT t.TableId, t.TableName FROM audit.ShredTable AS t JOIN down AS d ON t.ParentTableId = d.TableId
            )
            SELECT TableName FROM down WHERE TableName IS NOT NULL AND OBJECT_ID(N'shred.' + QUOTENAME(TableName), N'U') IS NOT NULL;
        OPEN emptied;
        FETCH NEXT FROM emptied INTO @name;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @rows += ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'shred.' + QUOTENAME(@name)) AND p.index_id IN (0, 1)), 0);
            SET @sql = N'TRUNCATE TABLE shred.' + QUOTENAME(@name) + N';';
            EXEC sys.sp_executesql @sql;
            FETCH NEXT FROM emptied INTO @name;
        END;
        CLOSE emptied;
        DEALLOCATE emptied;
    END;

    SET @msg = CONCAT(N'shred.', @TableName, CASE WHEN @Split = 1 THEN N' is split again from the next merge.' ELSE N' is not split any more, from the next merge; its values stay in the raw record.' END,
                      CASE WHEN @Empty = 1 THEN CONCAT(N' Emptied: ', FORMAT(@rows, 'N0'), N' row(s), with the tables of the lists inside it.') WHEN @Split = 0 THEN N' The rows it holds stay until it is emptied (@Empty = 1).' ELSE N'' END);
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    SELECT SourceKey, Element, TableName, NoSplit FROM audit.ShredTable WHERE TableId = @id;
END;
GO

/* A field table kept as a clustered columnstore, or put back as a rowstore.
   ------------------------------------------------------------------------
   A source's field table is wide and sparse: one row a record, hundreds of columns, most of them empty in any
   one row (shred.SharePoint: 469 GB at about 2 KB a row with page compression on one installation). Kept as a
   columnstore it is stored a column at a time, and an empty column costs next to nothing. A choice, a table at
   a time: nothing converts a table by itself, no install or upgrade does, and a table that was converted is
   left as it is by everything else. The merge, the rebuild, the purge and the searches work on either form.

   As a columnstore the table keeps a unique index on its key (CreatedUtc, RecordId, and RowPath in a list's
   table), named as its key was (PK_shred_<table>): the merge looks a record up there, the purge and the
   searches find a record's rows by it.

   @WhatIf = 1 (the default) changes nothing and returns one row: the table's form, rows and size, the size it
   would have (worked out from its first @SampleRows rows, copied to tempdb in the other form), the room the
   conversion needs, and what stands in its way. It does not wait for a load.

   Where the records are split by day the table it makes is split by day too, and the split by day itself
   (audit.usp_PartitionByDay) copies a columnstore field table the same way (@Rebuild = 1), since SQL Server
   does not move a columnstore onto the day scheme by rebuilding it.

   @WhatIf = 0 converts. The table is copied a day of records at a time into a new table beside it
   (shred.<table>__build), each day its own transaction with a line of progress; then the two change places in
   one short transaction and the old one is dropped. So the room it needs is the new table's size, not twice
   the old one's.

   A run that is stopped leaves the table as it was and the copy beside it, and the next run carries on, though
   loads and purges ran meanwhile: it compares every day already copied with the table by the records' keys, takes out
   of the copy the days that differ, gives the copy the columns added since, and copies what the copy then lacks. A
   copy it cannot carry on (made for the other form, or before the split by day) is dropped and begun anew.
   audit.usp_DiscardFieldTableCopy drops a copy that is not wanted any more.

   It holds the merge's lock and the purge's for as long as it runs: no merge and no purge runs meanwhile (a load's
   rounds wait for the load's end; a purge started meanwhile says one is already running), and it refuses to start
   while a load is unfinished. It holds a third, AuditSearch.Convert, by which others can tell that what holds the
   purge's lock is a conversion. Searches go on until the moment the tables change places. */
CREATE OR ALTER PROCEDURE audit.usp_ConvertFieldTable
    @TableName  SYSNAME,
    @To         VARCHAR(16),        -- Columnstore | Rowstore
    @WhatIf     BIT = 1,
    @SampleRows INT = 200000,
    @Rebuild    BIT = 0             -- 1: copy the table anew though it has the form asked for (the split by day does)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @WhatIf = ISNULL(@WhatIf, 1);
    SET @Rebuild = ISNULL(@Rebuild, 0);
    IF @SampleRows IS NULL OR @SampleRows < 1000 OR @SampleRows > 5000000 SET @SampleRows = 200000;

    DECLARE @msg NVARCHAR(900), @sql NVARCHAR(MAX), @obj INT = OBJECT_ID(N'shred.' + QUOTENAME(@TableName), N'U'),
            @full NVARCHAR(300) = N'shred.' + QUOTENAME(@TableName), @build SYSNAME = audit.FieldTableCopyName(@TableName);
    DECLARE @buildFull NVARCHAR(300) = N'shred.' + QUOTENAME(@build), @pk SYSNAME = LEFT(N'PK_shred_' + @TableName, 128), @cci SYSNAME = LEFT(N'CS_shred_' + @TableName, 128),
            /* A key's name is one of the schema's, so the copy's is made from the copy's own name. */
            @buildPk SYSNAME = LEFT(N'PK_shred_' + @build, 128);

    IF @To IS NULL OR @To NOT IN ('Columnstore', 'Rowstore')
        THROW 50180, N'Nothing was changed: @To is Columnstore or Rowstore.', 1;
    IF @obj IS NULL OR NOT EXISTS (SELECT 1 FROM audit.ShredTable WHERE TableName = @TableName AND Status = 'Table')
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: there is no field table named ', @TableName, N'. SELECT SourceKey, Element, TableName FROM audit.ShredTable WHERE Status = ''Table''; lists them.');
        THROW 50181, @msg, 1;
    END;

    DECLARE @now VARCHAR(16) = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = @obj AND type IN (5, 6)) THEN 'Columnstore' ELSE 'Rowstore' END,
            /* Where the records are split by day, so is the table this makes, as a new field table is. */
            @byDay BIT = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                                           WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay') THEN 1 ELSE 0 END,
            @isList BIT = CASE WHEN COL_LENGTH(@full, N'RowPath') IS NOT NULL THEN 1 ELSE 0 END,
            @rows BIGINT, @sizeMB DECIMAL(18, 1), @unfinished BIT = CASE WHEN EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL) THEN 1 ELSE 0 END;
    DECLARE @keys NVARCHAR(100) = N'CreatedUtc, RecordId' + CASE WHEN @isList = 1 THEN N', RowPath' ELSE N'' END,
            @on NVARCHAR(60) = CASE WHEN @byDay = 1 THEN N' ON psAuditDay (CreatedUtc)' ELSE N'' END;
    /* The sizes are read with NOLOCK, here and below: a merge holds the catalog's rows of the tables it made in its
       transaction until it commits, and a report that waited for them sat without a word for as long as the merge ran. */
    /* A columnstore's row count in sys.partitions still holds the rows deleted from it: its row groups say how many. */
    IF @now = 'Columnstore'
        SELECT @rows = ISNULL(SUM(g.total_rows - ISNULL(g.deleted_rows, 0)), 0) FROM sys.column_store_row_groups AS g WITH (NOLOCK) WHERE g.object_id = @obj AND g.state <> 4;   -- 4: a group already replaced
    ELSE
        SELECT @rows = ISNULL(SUM(p.rows), 0) FROM sys.partitions AS p WITH (NOLOCK) WHERE p.object_id = @obj AND p.index_id IN (0, 1);
    SELECT @sizeMB = ISNULL(SUM(a.total_pages), 0) / 128.0 FROM sys.partitions AS p WITH (NOLOCK) JOIN sys.allocation_units AS a WITH (NOLOCK) ON a.container_id = p.partition_id WHERE p.object_id = @obj;

    IF @WhatIf = 1
    BEGIN
        /* The first rows of the table, in the other form, in tempdb: what a row costs there. */
        DECLARE @sampleMB DECIMAL(18, 3) = NULL, @sampled BIGINT = 0, @afterMB DECIMAL(18, 1) = NULL, @leftRows BIGINT;
        IF @now <> @To AND @rows > 0
        BEGIN
            DROP TABLE IF EXISTS #sample;
            SET @sql = N'SELECT TOP (@n) * INTO #sample FROM ' + @full + N'; SET @sampled = @@ROWCOUNT;
' + CASE WHEN @To = 'Columnstore' THEN N'CREATE CLUSTERED COLUMNSTORE INDEX CS_sample ON #sample; CREATE UNIQUE INDEX UX_sample ON #sample (' + @keys + N') WITH (DATA_COMPRESSION = PAGE);'
         ELSE N'CREATE UNIQUE CLUSTERED INDEX UX_sample ON #sample (' + @keys + N') WITH (DATA_COMPRESSION = PAGE);' END + N'
SELECT @mb = SUM(a.total_pages) / 128.0 FROM tempdb.sys.partitions AS p WITH (NOLOCK) JOIN tempdb.sys.allocation_units AS a WITH (NOLOCK) ON a.container_id = p.partition_id WHERE p.object_id = OBJECT_ID(N''tempdb..#sample'');';
            EXEC sys.sp_executesql @sql, N'@n INT, @sampled BIGINT OUTPUT, @mb DECIMAL(18, 3) OUTPUT', @n = @SampleRows, @sampled = @sampled OUTPUT, @mb = @sampleMB OUTPUT;
            IF @sampled > 0 SET @afterMB = @sampleMB * @rows / @sampled;
        END;
        IF OBJECT_ID(@buildFull, N'U') IS NOT NULL
            SELECT @leftRows = ISNULL(SUM(p.rows), 0) FROM sys.partitions AS p WITH (NOLOCK) WHERE p.object_id = OBJECT_ID(@buildFull, N'U') AND p.index_id IN (0, 1);
        SELECT @TableName AS TableName, @now AS FormNow, @To AS FormAsked, @rows AS FieldRows, @sizeMB AS SizeNowMB, @afterMB AS EstimatedSizeAfterMB,
               /* The new table whole, beside the old one, and a fifth again for the day being copied and its log. */
               CAST(@afterMB * 1.2 AS DECIMAL(18, 1)) AS RoomNeededMB, @sampled AS RowsSampled, @byDay AS SplitByDay, @unfinished AS LoadUnfinished,
               CONCAT(CASE WHEN @now = @To THEN CONCAT(N'It is a ', LOWER(@To), N' already: nothing to do.')
                           WHEN @unfinished = 1 THEN N'A load is unfinished: the conversion refuses to start until it is merged.'
                           ELSE N'Nothing stands in the way.' END,
                      CASE WHEN @leftRows IS NOT NULL
                           THEN CONCAT(N' A conversion that has not finished left a copy, ', @buildFull, N', of about ', FORMAT(@leftRows, 'N0'), N' row(s): ',
                                       CASE WHEN @now = @To THEN N'' ELSE N'converting carries on from it, and ' END, N'audit.usp_DiscardFieldTableCopy (tools\Convert-AuditSearchFieldTable.ps1 -Discard) drops it.') END) AS Standing;
        RETURN;
    END;

    IF @now = @To AND @Rebuild = 0 AND OBJECT_ID(@buildFull, N'U') IS NULL
    BEGIN
        SET @msg = CONCAT(@full, N' is a ', LOWER(@To), N' already: nothing to do.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        RETURN;
    END;
    IF @unfinished = 1
        THROW 50182, N'Nothing was changed: a load is unfinished (audit.Load has a row with no MergedUtc). Convert a field table when no load is running.', 1;
    IF @@TRANCOUNT > 0
        THROW 50183, N'Nothing was changed: run the conversion outside a transaction; it commits a day of records at a time.', 1;

    /* No merge and no purge while the table is copied: both write it. Session locks, freed at the end however it ends.
       The conversion's own is taken before the purge's, so that whoever finds the purge's lock held can tell why. */
    DECLARE @lock INT, @t0 DATETIME2(3) = SYSUTCDATETIME();
    EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 60000;
    IF @lock < 0
        THROW 50184, N'Nothing was changed: a merge is running. Convert a field table when no load is running.', 1;
    EXEC @lock = sys.sp_getapplock @Resource = N'AuditSearch.Convert', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0, @DbPrincipal = N'public';
    IF @lock < 0
    BEGIN
        EXEC sys.sp_releaseapplock @Resource = N'audit.AuditRecord:append', @LockOwner = N'Session';
        THROW 50187, N'Nothing was changed: another conversion of a field table is running, or a copy is being dropped. Run this when it has ended.', 1;
    END;
    EXEC @lock = sys.sp_getapplock @Resource = N'AuditSearch.Purge', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
    IF @lock < 0
    BEGIN
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
        EXEC sys.sp_releaseapplock @Resource = N'audit.AuditRecord:append', @LockOwner = N'Session';
        THROW 50185, N'Nothing was changed: a purge is running. Convert a field table when it has ended.', 1;
    END;

    DECLARE @nothing BIT = 0;
    BEGIN TRY
        IF ISNULL(OBJECT_ID(@full, N'U'), 0) <> @obj
            THROW 50188, N'Nothing was changed: another run converted the table meanwhile. Run this again to see how it stands.', 1;

        /* ---- 1. A copy left by a run that was stopped ---- */
        DECLARE @left INT = OBJECT_ID(@buildFull, N'U'), @anew NVARCHAR(200) = NULL, @missing NVARCHAR(MAX) = NULL, @fresh NVARCHAR(MAX) = NULL,
                @cmp NVARCHAR(MAX), @differ BIGINT, @days INT = 0, @again INT = 0, @said DATETIME2(3) = SYSUTCDATETIME(),
                @d DATETIME2(7), @e DATETIME2(7), @first DATETIME2(7), @last DATETIME2(7), @done DATETIME2(7), @n BIGINT, @copied BIGINT = 0;
        IF @left IS NOT NULL
        BEGIN
            /* What cannot be carried on. */
            SET @anew = CASE
                WHEN @now = @To AND @Rebuild = 0 THEN N'the table has the form asked for'
                WHEN CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = @left AND type = 5) THEN 'Columnstore'
                          WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = @left AND type = 1 AND is_primary_key = 1 AND name = @buildPk) THEN 'Rowstore' ELSE '' END <> @To
                    THEN N'it was begun for the other form'
                WHEN @byDay <> CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS s ON s.data_space_id = i.data_space_id
                                                 WHERE i.object_id = @left AND i.index_id = 1 AND s.name = N'psAuditDay') THEN 1 ELSE 0 END
                    THEN N'it was begun before the records were split by day'
                WHEN EXISTS (SELECT name, system_type_id, max_length, scale, is_nullable, collation_name FROM sys.columns WHERE object_id = @left
                             EXCEPT SELECT name, system_type_id, max_length, scale, is_nullable, collation_name FROM sys.columns WHERE object_id = @obj)
                     OR EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = @obj AND NOT (c.system_type_id = 231 AND c.max_length = -1 AND c.is_nullable = 1)
                                AND NOT EXISTS (SELECT 1 FROM sys.columns AS b WHERE b.object_id = @left AND b.name = c.name))
                    THEN N'its columns are not the table''s' END;
            IF @anew IS NOT NULL
            BEGIN
                SET @sql = N'DROP TABLE ' + @buildFull + N';';
                EXEC sys.sp_executesql @sql;
                SET @left = NULL;
                SET @msg = CONCAT(N'  The copy a stopped conversion left, ', @buildFull, N', was dropped: ', @anew, N'.');
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END;
        END;
        IF @now = @To AND @Rebuild = 0 SET @nothing = 1;

        IF @nothing = 0
        BEGIN
        IF @left IS NULL
        BEGIN
            /* Table and index together: a copy that is there has its form. */
            SET @sql = N'SELECT TOP (0) * INTO ' + @buildFull + N' FROM ' + @full + N';
' + CASE WHEN @To = 'Columnstore'    /* a columnstore goes on the day scheme only over a table that is on it: the empty table is put there first */
              THEN CASE WHEN @byDay = 1 THEN N'CREATE CLUSTERED INDEX ' + QUOTENAME(@cci) + N' ON ' + @buildFull + N' (CreatedUtc)' + @on + N';
CREATE CLUSTERED COLUMNSTORE INDEX ' + QUOTENAME(@cci) + N' ON ' + @buildFull + N' WITH (DROP_EXISTING = ON)' + @on + N';'
                        ELSE N'CREATE CLUSTERED COLUMNSTORE INDEX ' + QUOTENAME(@cci) + N' ON ' + @buildFull + N';' END
         ELSE N'ALTER TABLE ' + @buildFull + N' ADD CONSTRAINT ' + QUOTENAME(@buildPk) + N' PRIMARY KEY CLUSTERED (' + @keys + N') WITH (DATA_COMPRESSION = PAGE)' + @on + N';' END;
            BEGIN TRANSACTION;
            EXEC sys.sp_executesql @sql;
            COMMIT TRANSACTION;
        END;

        DECLARE @cols NVARCHAR(MAX) = (SELECT STRING_AGG(CAST(QUOTENAME(c.name) AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY c.column_id) FROM sys.columns AS c WHERE c.object_id = @obj);
        SET @sql = N'SELECT @d = MIN(CreatedUtc), @last = MAX(CreatedUtc) FROM ' + @full + N'; SELECT @first = MIN(CreatedUtc), @done = MAX(CreatedUtc) FROM ' + @buildFull + N';';
        EXEC sys.sp_executesql @sql, N'@d DATETIME2(7) OUTPUT, @last DATETIME2(7) OUTPUT, @first DATETIME2(7) OUTPUT, @done DATETIME2(7) OUTPUT', @d = @d OUTPUT, @last = @last OUTPUT, @first = @first OUTPUT, @done = @done OUTPUT;
        SET @d = CAST(CAST(@d AS DATE) AS DATETIME2(7));
        SET @msg = CONCAT(N'Converting ', @full, N' to a ', LOWER(@To), N': ', FORMAT(@rows, 'N0'), N' row(s), ', FORMAT(@sizeMB, 'N0'), N' MB',
                          CASE WHEN @done IS NOT NULL THEN CONCAT(N'; carrying on from the copy a stopped run left, which reaches ', CONVERT(NVARCHAR(10), @done, 120)) ELSE N'' END, N'.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;

        IF @left IS NOT NULL
        BEGIN
            /* A day is copied whole or not at all, but what ran since may have changed a day already copied: a load
               adds late records to it, a purge or a clean-up deletes some. Each day's keys are compared, and a day
               that differs leaves the copy whole, to be copied again below. So does one where a column the copy
               lacks holds a value, which is why those columns are added after the comparing and not before: stopped in
               between, the next run finds them missing still. */
            SELECT @missing = STRING_AGG(CAST(QUOTENAME(c.name) + N' NVARCHAR(MAX) COLLATE ' + c.collation_name + N' NULL' AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY c.column_id),
                   @fresh = STRING_AGG(CAST(QUOTENAME(c.name) + N' IS NOT NULL' AS NVARCHAR(MAX)), N' OR ') WITHIN GROUP (ORDER BY c.column_id)
            FROM sys.columns AS c
            WHERE c.object_id = @obj AND NOT EXISTS (SELECT 1 FROM sys.columns AS b WHERE b.object_id = @left AND b.name = c.name);
            SET @cmp = N'SELECT @differ = COUNT_BIG(*)
FROM (SELECT ' + @keys + N', ' + CASE WHEN @fresh IS NULL THEN N'0' ELSE N'CASE WHEN ' + @fresh + N' THEN 1 ELSE 0 END' END + N' AS Fresh FROM ' + @full + N' WHERE CreatedUtc >= @d AND CreatedUtc < @e) AS l
FULL JOIN (SELECT ' + @keys + N' FROM ' + @buildFull + N' WHERE CreatedUtc >= @d AND CreatedUtc < @e) AS b
  ON b.CreatedUtc = l.CreatedUtc AND b.RecordId = l.RecordId' + CASE WHEN @isList = 1 THEN N' AND b.RowPath = l.RowPath' ELSE N'' END + N'
WHERE l.RecordId IS NULL OR b.RecordId IS NULL OR l.Fresh = 1;';
            SET @sql = N'DELETE FROM ' + @buildFull + N' WHERE CreatedUtc >= @d AND CreatedUtc < @e;';
            DECLARE @c DATETIME2(7) = CASE WHEN @d IS NULL OR @first < @d THEN CAST(CAST(@first AS DATE) AS DATETIME2(7)) ELSE @d END;
            WHILE @c <= @done
            BEGIN
                SET @e = DATEADD(DAY, 1, @c);
                EXEC sys.sp_executesql @cmp, N'@d DATETIME2(7), @e DATETIME2(7), @differ BIGINT OUTPUT', @d = @c, @e = @e, @differ = @differ OUTPUT;
                SET @days += 1;
                IF @differ > 0
                BEGIN
                    EXEC sys.sp_executesql @sql, N'@d DATETIME2(7), @e DATETIME2(7)', @d = @c, @e = @e;
                    SET @again += 1;
                    SET @msg = CONCAT(N'  ', CONVERT(NVARCHAR(10), @c, 120), N': changed since it was copied, to be copied again.');
                    RAISERROR(@msg, 0, 1) WITH NOWAIT;
                    SET @said = SYSUTCDATETIME();
                END
                ELSE IF DATEDIFF(SECOND, @said, SYSUTCDATETIME()) >= 15
                BEGIN
                    SET @msg = CONCAT(N'  Comparing what is copied with the table: up to ', CONVERT(NVARCHAR(10), @c, 120), N', ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s.');
                    RAISERROR(@msg, 0, 1) WITH NOWAIT;
                    SET @said = SYSUTCDATETIME();
                END;
                SET @c = @e;
            END;
            IF @missing IS NOT NULL
            BEGIN
                SET @sql = N'ALTER TABLE ' + @buildFull + N' ADD ' + @missing + N';';
                EXEC sys.sp_executesql @sql;
            END;
            SET @msg = CONCAT(N'  ', @days, N' day(s) of the copy compared with the table: ', @again, N' to copy again', CASE WHEN @missing IS NOT NULL THEN N'; the columns added since are added to it' ELSE N'' END, N'.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;

        /* ---- 2. The days the copy does not hold ---- */
        SET @sql = N'IF @look = 1 AND EXISTS (SELECT 1 FROM ' + @buildFull + N' WHERE CreatedUtc >= @d AND CreatedUtc < @e) BEGIN SET @n = 0; RETURN; END;
INSERT INTO ' + @buildFull + N' WITH (TABLOCK) (' + @cols + N') SELECT ' + @cols + N' FROM ' + @full + N' WHERE CreatedUtc >= @d AND CreatedUtc < @e'
                 + CASE WHEN @To = 'Rowstore' THEN N' ORDER BY ' + @keys ELSE N'' END + N'; SET @n = @@ROWCOUNT;';
        DECLARE @look BIT;
        WHILE @d IS NOT NULL AND @d <= @last
        BEGIN
            SELECT @e = DATEADD(DAY, 1, @d), @look = CASE WHEN @left IS NOT NULL AND @d <= @done THEN 1 ELSE 0 END;
            EXEC sys.sp_executesql @sql, N'@d DATETIME2(7), @e DATETIME2(7), @look BIT, @n BIGINT OUTPUT', @d = @d, @e = @e, @look = @look, @n = @n OUTPUT;
            IF @n > 0
            BEGIN
                SET @copied += @n;
                SET @msg = CONCAT(N'  ', CONVERT(NVARCHAR(10), @d, 120), N': ', FORMAT(@n, 'N0'), N' row(s) copied; ', FORMAT(@copied, 'N0'), N' in this run, ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s.');
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END;
            SET @d = @e;
        END;

        IF @To = 'Columnstore'
        BEGIN
            /* Days of under 102,400 rows wait uncompressed: compress them, then the key's index, built once over the whole. */
            SET @msg = CONCAT(N'  Compressing what is not yet and building the index on the key, ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far...');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            SET @sql = N'ALTER INDEX ' + QUOTENAME(@cci) + N' ON ' + @buildFull + N' REORGANIZE WITH (COMPRESS_ALL_ROW_GROUPS = ON);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(@b) AND name = @pk)
    CREATE UNIQUE INDEX ' + QUOTENAME(@pk) + N' ON ' + @buildFull + N' (' + @keys + N') WITH (DATA_COMPRESSION = PAGE)' + @on + N';';
            EXEC sys.sp_executesql @sql, N'@b NVARCHAR(300), @pk SYSNAME', @b = @buildFull, @pk = @pk;
        END;

        /* ---- 3. The two change places, when the new one holds every row of the old ---- */
        DECLARE @newRows BIGINT;
        SET @sql = N'SELECT @n = COUNT_BIG(*) FROM ' + @buildFull + N';';
        EXEC sys.sp_executesql @sql, N'@n BIGINT OUTPUT', @n = @newRows OUTPUT;
        IF @now = 'Columnstore'
            SELECT @rows = ISNULL(SUM(g.total_rows - ISNULL(g.deleted_rows, 0)), 0) FROM sys.column_store_row_groups AS g WHERE g.object_id = @obj AND g.state <> 4;   -- 4: a group already replaced
        ELSE
            SELECT @rows = ISNULL(SUM(p.rows), 0) FROM sys.partitions AS p WHERE p.object_id = @obj AND p.index_id IN (0, 1);
        IF @newRows <> @rows
        BEGIN
            /* The catalog's count is not promised to be exact: the rows themselves decide. */
            SET @sql = N'SELECT @n = COUNT_BIG(*) FROM ' + @full + N';';
            EXEC sys.sp_executesql @sql, N'@n BIGINT OUTPUT', @n = @rows OUTPUT;
        END;
        IF @newRows <> @rows
        BEGIN
            SET @msg = CONCAT(N'The tables were not exchanged: the new one holds ', FORMAT(@newRows, 'N0'), N' row(s) and ', @full, N' holds ', FORMAT(@rows, 'N0'), N'. ', @full, N' is as it was. Something wrote it meanwhile: run the conversion again. It compares what is copied, day by day, and copies again only the days that differ.');
            THROW 50186, @msg, 1;
        END;
        SET LOCK_TIMEOUT 60000;
        BEGIN TRANSACTION;
        DECLARE @old SYSNAME = LEFT(@TableName, 110) + N'__old', @o INT = 1;
        WHILE OBJECT_ID(N'shred.' + QUOTENAME(@old)) IS NOT NULL   -- a list called "old" has a field table of that name
            SELECT @o += 1, @old = LEFT(@TableName, 110) + N'__old_' + CAST(@o AS NVARCHAR(10));
        EXEC sys.sp_rename @objname = @full, @newname = @old, @objtype = N'OBJECT';
        EXEC sys.sp_rename @objname = @buildFull, @newname = @TableName, @objtype = N'OBJECT';
        SET @sql = N'DROP TABLE shred.' + QUOTENAME(@old) + N';';
        EXEC sys.sp_executesql @sql;
        IF @To = 'Rowstore'
        BEGIN
            DECLARE @tmpPk NVARCHAR(300) = N'shred.' + QUOTENAME(@buildPk);
            EXEC sys.sp_rename @objname = @tmpPk, @newname = @pk, @objtype = N'OBJECT';
        END;
        COMMIT TRANSACTION;
        SET LOCK_TIMEOUT -1;
        END;   -- @nothing = 0
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET LOCK_TIMEOUT -1;
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
        EXEC sys.sp_releaseapplock @Resource = N'audit.AuditRecord:append', @LockOwner = N'Session';
        THROW;
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
    EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
    EXEC sys.sp_releaseapplock @Resource = N'audit.AuditRecord:append', @LockOwner = N'Session';
    IF @nothing = 1 RETURN;

    DECLARE @after DECIMAL(18, 1);
    SELECT @after = ISNULL(SUM(a.total_pages), 0) / 128.0 FROM sys.partitions AS p WITH (NOLOCK) JOIN sys.allocation_units AS a WITH (NOLOCK) ON a.container_id = p.partition_id WHERE p.object_id = OBJECT_ID(@full, N'U');
    SET @msg = CONCAT(@full, N' is a ', LOWER(@To), N' now: ', FORMAT(@rows, 'N0'), N' row(s), ', FORMAT(@after, 'N0'), N' MB where it was ', FORMAT(@sizeMB, 'N0'), N' MB, in ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    SELECT @TableName AS TableName, @To AS FormNow, @rows AS FieldRows, @sizeMB AS SizeBeforeMB, @after AS SizeAfterMB;
END;
GO

/* Drops the copy a stopped conversion left beside a field table (shred.<table>__build), when the conversion is not
   to be carried on: the copy takes room until it is. The field table itself is not touched. Refused while a
   conversion runs, whose copy it would be, and while a purge runs, which may be deleting from it. */
CREATE OR ALTER PROCEDURE audit.usp_DiscardFieldTableCopy
    @TableName SYSNAME
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @msg NVARCHAR(600), @lock INT, @build SYSNAME, @sql NVARCHAR(MAX), @rows BIGINT, @mb DECIMAL(18, 1);
    IF NOT EXISTS (SELECT 1 FROM audit.ShredTable WHERE TableName = @TableName AND Status = 'Table')
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: there is no field table named ', @TableName, N'. SELECT SourceKey, Element, TableName FROM audit.ShredTable WHERE Status = ''Table''; lists them.');
        THROW 50181, @msg, 1;
    END;
    EXEC @lock = sys.sp_getapplock @Resource = N'AuditSearch.Convert', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0, @DbPrincipal = N'public';
    IF @lock < 0
        THROW 50187, N'Nothing was changed: a conversion of a field table is running, and the copy may be its own. Stop it first, or let it end.', 1;
    EXEC @lock = sys.sp_getapplock @Resource = N'AuditSearch.Purge', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
    IF @lock < 0
    BEGIN
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
        THROW 50185, N'Nothing was changed: a purge is running. Drop the copy when it has ended.', 1;
    END;
    BEGIN TRY
        SET @build = audit.FieldTableCopyName(@TableName);
        IF OBJECT_ID(N'shred.' + QUOTENAME(@build), N'U') IS NULL
            SET @msg = CONCAT(N'There is no copy of shred.', QUOTENAME(@TableName), N' to drop: nothing was changed.');
        ELSE
        BEGIN
            SELECT @rows = ISNULL(SUM(p.rows), 0) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'shred.' + QUOTENAME(@build), N'U') AND p.index_id IN (0, 1);
            SELECT @mb = ISNULL(SUM(a.total_pages), 0) / 128.0 FROM sys.partitions AS p JOIN sys.allocation_units AS a ON a.container_id = p.partition_id WHERE p.object_id = OBJECT_ID(N'shred.' + QUOTENAME(@build), N'U');
            SET @sql = N'DROP TABLE shred.' + QUOTENAME(@build) + N';';
            EXEC sys.sp_executesql @sql;
            SET @msg = CONCAT(N'Dropped the copy shred.', QUOTENAME(@build), N': about ', FORMAT(@rows, 'N0'), N' row(s), ', FORMAT(@mb, 'N0'), N' MB. shred.', QUOTENAME(@TableName), N' is as it was.');
        END;
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
        THROW;
    END CATCH;
    EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
    EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Convert', @LockOwner = N'Session', @DbPrincipal = N'public';
END;
GO

/* The upgrade from the first shape, finished: every record shredded again. */
IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'ShredRebuildPending' AND Value = N'1')
    EXEC audit.usp_RebuildShred;      -- clears the mark when it finishes
GO
