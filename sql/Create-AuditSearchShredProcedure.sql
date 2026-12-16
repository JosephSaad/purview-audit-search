/*
    Shredding: every element of a record's JSON as a column.
    ------------------------------------------------------------------------
    Each source has one table in the schema shred, named for the source
    (shred.SharePoint, shred.PowerBI ...): one row per record, keyed like
    audit.AuditRecord (CreatedUtc, RecordId), and one column per top-level
    element of the record's JSON. The raw record in audit.AuditRecord stays
    the source of truth; these tables are what it reads as.

    The columns are not fixed. audit.ShredField lists every element seen in
    each source and the column it has. When a load brings an element the
    list does not have, the element is added to the list and its column to
    the table, before that load is merged, so no record is ever shredded
    with an element missing:

      audit.usp_DiscoverShredField   reads every element name in the load
                                     waiting in audit.LoadStage, adds the
                                     new ones to audit.ShredField and their
                                     columns to the source's table. Run by
                                     the merge before its transaction: a
                                     column is added in an instant (it is
                                     nullable) and searches are not held
                                     for the length of a merge.
      audit.usp_ShredCandidates      shreds the records the merge is adding
                                     (#cand) into the source's table, inside
                                     the merge's transaction: a record and
                                     its shredded row arrive together or not
                                     at all.

    Rules:
      - Top-level elements only. An element that is an object or an array is
        stored in its column as JSON text (JSON_VALUE and OPENJSON read it).
      - Every column is NVARCHAR(MAX) and holds the value as text: numbers
        as written, true/false, and NULL for null or absent.
      - A column's name is the element's name with anything but letters,
        digits and underscore replaced by underscore. Two elements that
        would share a name (Id and id, or a-b and a_b) get _2, _3.
      - An element whose name cannot be used in a JSON path (a quote, a
        backslash, a control character, or longer than 128 characters) is
        listed as Skipped and stays in the raw record only.
      - A source gets at most MaxShredColumns columns (400 unless set, never
        more than 1000). Elements past that are listed as OverLimit and stay
        in the raw record only. This is what stops a record type that uses
        ids as element names from adding columns without end.
      - Nothing is ever dropped or renamed here: a column, once added, stays.

    Safe to run again. Requires Create-AuditSearchSchema.sql.
*/
SET NOCOUNT ON;
GO

IF SCHEMA_ID(N'shred') IS NULL EXEC (N'CREATE SCHEMA shred AUTHORIZATION dbo;');
GO

IF OBJECT_ID(N'audit.ShredField', N'U') IS NULL
    CREATE TABLE audit.ShredField
    (
        FieldId      INT IDENTITY(1,1) NOT NULL,
        SourceKey    VARCHAR(32)     NOT NULL,
        JsonKey      NVARCHAR(256)   COLLATE Latin1_General_100_BIN2 NOT NULL,   -- as written: JSON names are case-sensitive
        ColumnName   SYSNAME         NULL,                                       -- NULL unless Status = 'Column'
        Status       VARCHAR(16)     NOT NULL,                                   -- Column | Skipped | OverLimit
        IsJson       BIT             NOT NULL CONSTRAINT DF_ShredField_IsJson DEFAULT (0),   -- seen as an object or array at least once
        FirstSeenUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredField_First DEFAULT (SYSUTCDATETIME()),
        FirstLoadId  INT             NULL,
        LastSeenUtc  DATETIME2(0)    NOT NULL CONSTRAINT DF_ShredField_Last DEFAULT (SYSUTCDATETIME()),
        TimesSeen    BIGINT          NOT NULL CONSTRAINT DF_ShredField_Seen DEFAULT (0),     -- downloaded records carrying it; a lookback counts again
        CONSTRAINT PK_ShredField PRIMARY KEY (SourceKey, JsonKey),
        CONSTRAINT UX_ShredField_Id UNIQUE (FieldId),
        CONSTRAINT CK_ShredField_Status CHECK (Status IN ('Column', 'Skipped', 'OverLimit')),
        CONSTRAINT CK_ShredField_Column CHECK ((Status = 'Column' AND ColumnName IS NOT NULL) OR (Status <> 'Column' AND ColumnName IS NULL))
    );
GO

/* An element's name as a column name: letters, digits and underscore kept, anything else an underscore, 100
   characters at most, never empty and never starting with a digit. */
CREATE OR ALTER FUNCTION audit.fnShredColumnName (@JsonKey NVARCHAR(256))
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

CREATE OR ALTER PROCEDURE audit.usp_DiscoverShredField
    @SourceKey VARCHAR(32),
    @LoadId    INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* The table is named for the source. QUOTENAME makes any name safe; this keeps the names readable too. */
    IF @SourceKey IS NULL OR @SourceKey = '' OR @SourceKey COLLATE Latin1_General_100_BIN2 LIKE '%[^A-Za-z0-9_]%'
    BEGIN
        RAISERROR('Shredding refused: the source key ''%s'' is not letters, digits and underscore, which its table''s name needs. Rename the source in audit.Source.', 16, 1, @SourceKey);
        RETURN;
    END;

    DECLARE @table NVARCHAR(300) = N'shred.' + QUOTENAME(@SourceKey), @sql NVARCHAR(MAX), @now DATETIME2(0) = SYSUTCDATETIME();

    IF OBJECT_ID(@table, N'U') IS NULL
    BEGIN
        SET @sql = N'CREATE TABLE ' + @table + N'
        (
            CreatedUtc DATETIME2(7) NOT NULL,
            RecordId   VARCHAR(64)  NOT NULL,
            CONSTRAINT ' + QUOTENAME(N'PK_shred_' + @SourceKey) + N' PRIMARY KEY CLUSTERED (CreatedUtc, RecordId) WITH (DATA_COMPRESSION = PAGE)
        );';
        EXEC sys.sp_executesql @sql;
    END;

    /* ---- Every element name in the load waiting, once ---------------------- */

    DROP TABLE IF EXISTS #keys;
    CREATE TABLE #keys
    (
        JsonKey NVARCHAR(256) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY,
        Records BIGINT NOT NULL,
        IsJson  INT    NOT NULL,
        TooLong INT    NOT NULL
    );

    INSERT INTO #keys (JsonKey, Records, IsJson, TooLong)
    SELECT k.JsonKey, COUNT_BIG(*),
           MAX(CASE WHEN j.[type] IN (4, 5) THEN 1 ELSE 0 END),       -- 4 array, 5 object
           MAX(CASE WHEN DATALENGTH(j.[key]) > 256 THEN 1 ELSE 0 END)  -- longer than 128 characters
    FROM audit.LoadStage AS s
    CROSS APPLY (SELECT CAST(DECOMPRESS(s.AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r
    CROSS APPLY OPENJSON(CASE WHEN ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N'{' THEN r.Raw END) AS j
    CROSS APPLY (SELECT CAST(LEFT(j.[key], 256) AS NVARCHAR(256)) COLLATE Latin1_General_100_BIN2 AS JsonKey) AS k
    GROUP BY k.JsonKey;

    /* ---- Elements already listed ------------------------------------------- */

    UPDATE f
    SET LastSeenUtc = @now,
        TimesSeen   = f.TimesSeen + k.Records,
        IsJson      = CASE WHEN k.IsJson = 1 THEN 1 ELSE f.IsJson END   -- once an object, always read both ways
    FROM audit.ShredField AS f
    JOIN #keys AS k ON k.JsonKey = f.JsonKey
    WHERE f.SourceKey = @SourceKey;

    /* ---- New elements: a name, a status, a row ----------------------------- */

    DECLARE @max INT = audit.SettingInt(N'MaxShredColumns', 400);
    IF @max < 1 OR @max > 1000 SET @max = 400;
    DECLARE @have INT = (SELECT COUNT(*) FROM audit.ShredField WHERE SourceKey = @SourceKey AND Status = 'Column');

    DECLARE @key NVARCHAR(256), @records BIGINT, @isJson INT, @tooLong INT, @base SYSNAME, @col SYSNAME, @n INT,
            @status VARCHAR(16), @added INT = 0, @notAdded INT = 0, @names NVARCHAR(1000) = N'';

    DECLARE fresh CURSOR LOCAL FAST_FORWARD FOR
        SELECT k.JsonKey, k.Records, k.IsJson, k.TooLong
        FROM #keys AS k
        WHERE NOT EXISTS (SELECT 1 FROM audit.ShredField AS f WHERE f.SourceKey = @SourceKey AND f.JsonKey = k.JsonKey)
        ORDER BY k.JsonKey;
    OPEN fresh;
    FETCH NEXT FROM fresh INTO @key, @records, @isJson, @tooLong;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @col = NULL;
        IF @tooLong = 1 OR DATALENGTH(@key) = 0
           OR CHARINDEX(N'"', @key) > 0 OR CHARINDEX(N'\', @key) > 0
           OR @key COLLATE Latin1_General_100_BIN2 LIKE N'%[' + NCHAR(1) + N'-' + NCHAR(31) + N']%'
            SET @status = 'Skipped';        -- cannot be written as a JSON path: it stays in the raw record
        ELSE IF @have >= @max
            SET @status = 'OverLimit';
        ELSE
        BEGIN
            SET @status = 'Column';
            SET @base = audit.fnShredColumnName(@key);
            SET @col = @base;
            SET @n = 1;
            WHILE @col IN (N'CreatedUtc', N'RecordId')
               OR EXISTS (SELECT 1 FROM audit.ShredField WHERE SourceKey = @SourceKey AND ColumnName = @col)
            BEGIN
                SET @n += 1;
                SET @col = LEFT(@base, 100) + N'_' + CAST(@n AS NVARCHAR(10));
            END;
            SET @have += 1;
        END;

        INSERT INTO audit.ShredField (SourceKey, JsonKey, ColumnName, Status, IsJson, FirstSeenUtc, FirstLoadId, LastSeenUtc, TimesSeen)
        VALUES (@SourceKey, @key, @col, @status, @isJson, @now, @LoadId, @now, @records);

        IF @status = 'Column'
        BEGIN
            SET @added += 1;
            IF LEN(@names) < 800 SET @names += CASE WHEN @names = N'' THEN N'' ELSE N', ' END + @key;
        END
        ELSE SET @notAdded += 1;

        FETCH NEXT FROM fresh INTO @key, @records, @isJson, @tooLong;
    END;
    CLOSE fresh;
    DEALLOCATE fresh;

    /* ---- Every listed column exists ---------------------------------------- */
    /* From the list, not from "this run": a run stopped between the list and the table is put right by the next. */

    SET @sql = NULL;
    SELECT @sql = STRING_AGG(CAST(QUOTENAME(f.ColumnName) + N' NVARCHAR(MAX) NULL' AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY f.FieldId)
    FROM audit.ShredField AS f
    WHERE f.SourceKey = @SourceKey AND f.Status = 'Column'
      AND NOT EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(@table) AND c.name = f.ColumnName);

    IF @sql IS NOT NULL
    BEGIN
        SET @sql = N'ALTER TABLE ' + @table + N' ADD ' + @sql + N';';
        EXEC sys.sp_executesql @sql;
    END;

    DECLARE @msg NVARCHAR(1200);
    IF @added > 0
    BEGIN
        SET @msg = CONCAT(@SourceKey, N': ', @added, N' new element(s) in this load, each now a column of ', @table, N': ', @names, CASE WHEN LEN(@names) >= 800 THEN N' ...' ELSE N'' END);
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
    IF @notAdded > 0
    BEGIN
        SET @msg = CONCAT(@SourceKey, N': ', @notAdded, N' new element(s) were not given a column (see audit.ShredField: Skipped or OverLimit). They stay in the raw record.');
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

    DECLARE @table NVARCHAR(300) = N'shred.' + QUOTENAME(@SourceKey);
    IF OBJECT_ID(@table, N'U') IS NULL
    BEGIN
        DECLARE @refused NVARCHAR(400) = CONCAT(N'Shredding refused: ', @table, N' does not exist. audit.usp_DiscoverShredField creates it, and says why when it cannot; the merge runs that first. Nothing was merged.');
        THROW 50132, @refused, 1;
    END;

    /* The columns that are listed and exist, numbered. An element seen as an object or array is read both ways:
       AS JSON returns objects and arrays and NULL for a plain value; without it, the reverse. */
    DROP TABLE IF EXISTS #f;
    SELECT ROW_NUMBER() OVER (ORDER BY f.FieldId) AS N, f.ColumnName, f.IsJson,
           N'N''$."' + REPLACE(f.JsonKey, N'''', N'''''') + N'"''' AS PathLiteral
    INTO #f
    FROM audit.ShredField AS f
    WHERE f.SourceKey = @SourceKey AND f.Status = 'Column'
      AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(@table) AND c.name = f.ColumnName);

    DECLARE @cols NVARCHAR(MAX), @sel NVARCHAR(MAX), @with NVARCHAR(MAX), @sql NVARCHAR(MAX);
    SELECT @cols = STRING_AGG(CAST(QUOTENAME(ColumnName) AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N),
           @sel  = STRING_AGG(CAST(CASE WHEN IsJson = 1 THEN CONCAT(N'COALESCE(p.j', N, N', p.c', N, N')') ELSE CONCAT(N'p.c', N) END AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N),
           @with = STRING_AGG(CAST(CONCAT(N'c', N, N' NVARCHAR(MAX) ', PathLiteral,
                                          CASE WHEN IsJson = 1 THEN CONCAT(N', j', N, N' NVARCHAR(MAX) ', PathLiteral, N' AS JSON') ELSE N'' END) AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY N)
    FROM #f;

    IF @cols IS NULL
        SET @sql = N'
INSERT INTO ' + @table + N' (CreatedUtc, RecordId)
SELECT c.CreatedDateTime, c.RecordId
FROM #cand AS c
WHERE NOT EXISTS (SELECT 1 FROM ' + @table + N' AS x WHERE x.CreatedUtc = c.CreatedDateTime AND x.RecordId = c.RecordId);';
    ELSE
        SET @sql = N'
INSERT INTO ' + @table + N' (CreatedUtc, RecordId, ' + @cols + N')
SELECT c.CreatedDateTime, c.RecordId, ' + @sel + N'
FROM #cand AS c
CROSS APPLY (SELECT CAST(DECOMPRESS(c.AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r
OUTER APPLY OPENJSON(CASE WHEN ISJSON(r.Raw) = 1 AND LEFT(LTRIM(r.Raw), 1) = N''{'' THEN r.Raw END) WITH (' + @with + N') AS p
WHERE NOT EXISTS (SELECT 1 FROM ' + @table + N' AS x WHERE x.CreatedUtc = c.CreatedDateTime AND x.RecordId = c.RecordId);';

    EXEC sys.sp_executesql @sql;
END;
GO
