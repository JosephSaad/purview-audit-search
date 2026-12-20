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
    @SourceKey VARCHAR(32)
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
            @raw NVARCHAR(400) = N'
FROM #cand AS c
CROSS APPLY (SELECT CAST(DECOMPRESS(c.AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r',
            @valid NVARCHAR(200) = N'CASE WHEN ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N''{'' THEN r.Raw END',
            /* A statement that decompresses and parses every record is CPU work that divides well, yet the optimizer
               often costs it as one core's: it is told to prefer the cores the database allows (MAXDOP 1 stays 1). */
            @cores NVARCHAR(100) = N'
OPTION (USE HINT(''ENABLE_PARALLEL_PLAN_PREFERENCE''))';

    DECLARE @tid INT, @tname SYSNAME, @level INT, @levels INT, @from NVARCHAR(MAX), @prev NVARCHAR(MAX), @rowPath NVARCHAR(MAX),
            @cols NVARCHAR(MAX), @sel NVARCHAR(MAX), @with NVARCHAR(MAX), @sql NVARCHAR(MAX), @item NVARCHAR(20), @arrayPath NVARCHAR(1000),
            @topKey NVARCHAR(1000), @rest NVARCHAR(1000), @where NVARCHAR(MAX), @opt NVARCHAR(100);

    DROP TABLE IF EXISTS #chain, #f, #want, #top;
    CREATE TABLE #chain (Lvl INT NOT NULL PRIMARY KEY, ArrayPath NVARCHAR(1000) NOT NULL);
    CREATE TABLE #f (N INT NOT NULL, ColumnName SYSNAME NOT NULL, JsonPath NVARCHAR(1000) NOT NULL);

    /* The lists, read once. Most records hold none of a source's lists, and each list's table used to decompress
       and parse every record to find that out: 27 lists, 27 passes. One pass now keeps, per record, the top-level
       objects and lists some table starts from (#top); each list's table then reads only the records that have it.
       A key written twice in one record is taken as JSON_QUERY takes it, the first, whatever it holds: so every
       value under a wanted key is read (T is its JSON type), and only then the plain ones dropped. A list under a
       key longer than 400 characters is read the old way. */
    CREATE TABLE #want (K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY);
    CREATE TABLE #top (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL,
                       K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL, T TINYINT NOT NULL, V NVARCHAR(MAX) NULL);
    INSERT INTO #want (K)
    SELECT DISTINCT SUBSTRING(t.ArrayPath, 4, CHARINDEX(N'"', t.ArrayPath, 4) - 4)
    FROM audit.ShredTable AS t
    JOIN audit.ShredTable AS m ON m.TableId = t.ParentTableId AND m.ParentTableId IS NULL
    WHERE t.SourceKey = @SourceKey AND t.Status = 'Table' AND t.ArrayPath LIKE N'$."_%"%' AND CHARINDEX(N'"', t.ArrayPath, 4) BETWEEN 5 AND 404;

    IF EXISTS (SELECT 1 FROM #want)
    BEGIN
        SET @sql = N'
INSERT INTO #top WITH (TABLOCK) (CreatedDateTime, RecordId, K, T, V)
SELECT c.CreatedDateTime, c.RecordId, e.[key], e.[type], CASE WHEN e.[type] IN (4, 5) THEN e.[value] END' + @raw + N'
CROSS APPLY OPENJSON(' + @valid + N') AS e
WHERE e.[key] COLLATE Latin1_General_100_BIN2 IN (SELECT K FROM #want)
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

        SET @sql = N'
INSERT INTO shred.' + QUOTENAME(@tname) + N' (CreatedUtc, RecordId' + CASE WHEN @rowPath IS NULL THEN N'' ELSE N', RowPath' END
            + ISNULL(N', ' + @cols, N'') + N')
SELECT c.CreatedDateTime, c.RecordId' + ISNULL(N', ' + @rowPath, N'') + ISNULL(N', ' + @sel, N'')
            + @from + N'
WHERE ' + @where + @opt + N';';

        EXEC sys.sp_executesql @sql;
        FETCH NEXT FROM tableList INTO @tid, @tname;
    END;
    CLOSE tableList;
    DEALLOCATE tableList;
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
                SET @sql = N'TRUNCATE TABLE shred.' + QUOTENAME(@tname) + N';';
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

/* The upgrade from the first shape, finished: every record shredded again. */
IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'ShredRebuildPending' AND Value = N'1')
    EXEC audit.usp_RebuildShred;      -- clears the mark when it finishes
GO
