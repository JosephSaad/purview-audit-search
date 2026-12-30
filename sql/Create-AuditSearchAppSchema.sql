/*
    Purview Audit Search - the site's schema
    ------------------------------------------------------------------------
    Idempotent. Run after Create-AuditSearchSchema.sql.

      app.RoleGrant               who holds Searcher or Admin (a Windows account or group), or Researcher (a person and everyone who reports to them), by SID
      app.AccessLog               every search, record opened, export, refusal and admin change
      app.usp_SearchAuditRecords  the one search: the results page and the CSV export both call it
      app.usp_GetAuditRecord      one record, with its raw JSON
      app.usp_ListRecordTypes     the record types held, by source, for the search form's list
      app.usp_PurgeAccessLog      the access log's own retention (AccessLogRetentionDays, 365)
      app.ExportJob               exports run in the background: the search, its state, and the file, kept a day
      app.DataProtectionKey       the keys that sign the site's forms, shared by every web server and kept across restarts
      AuditSearchWebApp           the database role the site's application pool account holds

    Design decisions:

      * The site cannot select audit.AuditRecord. It may only execute the two
        procedures, which run as their owner, apply the retention boundary and
        cap what one call returns. So no page, export or later addition can
        read records another way or past retention.
      * A grant is to a SID, never to a name: an account renamed keeps its
        grant and a name reused by someone else does not inherit one.
      * The first administrators are named in the site's configuration file,
        not here, so there is always a way in.
*/
SET NOCOUNT ON;

IF SCHEMA_ID(N'app') IS NULL
    EXEC (N'CREATE SCHEMA app AUTHORIZATION dbo;');
GO

IF OBJECT_ID(N'app.RoleGrant', N'U') IS NULL
    CREATE TABLE app.RoleGrant
    (
        GrantId       INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_RoleGrant PRIMARY KEY,
        PrincipalSid  VARCHAR(184)    NOT NULL,   -- S-1-5-21-...
        PrincipalName NVARCHAR(256)   NOT NULL,   -- DOMAIN\name as it was when granted: a label, not the key
        PrincipalType VARCHAR(8)      NOT NULL CONSTRAINT CK_RoleGrant_Type CHECK (PrincipalType IN ('User', 'Group', 'Org')),   -- Org, shown as "All users under": the person named and everyone who reports to them, directly or not
        Role          VARCHAR(16)     NOT NULL CONSTRAINT CK_RoleGrant_Role CHECK (Role IN ('Searcher', 'Admin', 'Researcher')),
        GrantedBy     NVARCHAR(256)   NOT NULL,
        GrantedUtc    DATETIME2(0)    NOT NULL CONSTRAINT DF_RoleGrant_Utc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT UX_RoleGrant UNIQUE (PrincipalSid, Role, PrincipalType),
        CONSTRAINT CK_RoleGrant_Org CHECK ((PrincipalType = 'Org' AND Role = 'Researcher') OR (PrincipalType <> 'Org' AND Role <> 'Researcher'))   -- all users under someone are Researchers, and nobody else is
    );
GO
/* A table made before grants to an organization: it takes them now. Every grant it holds is kept. */
IF OBJECT_ID(N'app.CK_RoleGrant_Org', N'C') IS NULL
BEGIN
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    ALTER TABLE app.RoleGrant DROP CONSTRAINT CK_RoleGrant_Type;
    ALTER TABLE app.RoleGrant ADD CONSTRAINT CK_RoleGrant_Type CHECK (PrincipalType IN ('User', 'Group', 'Org'));
    ALTER TABLE app.RoleGrant DROP CONSTRAINT UX_RoleGrant;
    ALTER TABLE app.RoleGrant ADD CONSTRAINT UX_RoleGrant UNIQUE (PrincipalSid, Role, PrincipalType);   -- a leader may hold a role alone, and through their organization
    ALTER TABLE app.RoleGrant DROP CONSTRAINT CK_RoleGrant_Role;
    ALTER TABLE app.RoleGrant ADD CONSTRAINT CK_RoleGrant_Role CHECK (Role IN ('Searcher', 'Admin', 'Researcher'));
    ALTER TABLE app.RoleGrant ADD CONSTRAINT CK_RoleGrant_Org CHECK ((PrincipalType = 'Org' AND Role = 'Researcher') OR (PrincipalType <> 'Org' AND Role <> 'Researcher'));
    COMMIT TRANSACTION;
END;
GO

IF OBJECT_ID(N'app.AccessLog', N'U') IS NULL
    CREATE TABLE app.AccessLog
    (
        LogId     BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_AccessLog PRIMARY KEY,
        AtUtc     DATETIME2(0)    NOT NULL CONSTRAINT DF_AccessLog_At DEFAULT (SYSUTCDATETIME()),
        UserSid   VARCHAR(184)    NOT NULL,
        UserName  NVARCHAR(256)   NOT NULL,
        Action    VARCHAR(16)     NOT NULL,   -- Search | View | Export | Denied | Admin
        Path      NVARCHAR(400)   NOT NULL,
        Detail    NVARCHAR(MAX)   NULL,       -- the search's filters, the record id, or the change made
        Records   INT             NULL,       -- rows returned or exported
        ClientIp  VARCHAR(64)     NULL
    );
GO
/* Widened from NVARCHAR(4000): a search with many activities ticked could push its refine rows, and what it found,
   past the cut, so the log kept less than what was searched for. */
IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'app.AccessLog') AND name = N'Detail' AND max_length <> -1)
    ALTER TABLE app.AccessLog ALTER COLUMN Detail NVARCHAR(MAX) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'app.AccessLog') AND name = N'IX_AccessLog_At')
    CREATE INDEX IX_AccessLog_At ON app.AccessLog (AtUtc) INCLUDE (UserName, Action);
GO

/*  Exports run in the background: a search too big for a page's time limit, or a file of a million rows, is asked
    for, run by the site without the limit, and downloaded when it is ready by the person who asked, and only them.
    The file is the CSV, gzip-compressed, in FileGz: in the database rather than a folder, so any web server can hand
    it over and no folder needs rights. It is kept ExportKeepHours (24) after it is made, then emptied; the row is
    kept 30 days. The search is the same procedure as every other, so it applies the same retention and limits. */
IF OBJECT_ID(N'app.ExportJob', N'U') IS NULL
    CREATE TABLE app.ExportJob
    (
        JobId         INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ExportJob PRIMARY KEY,
        OwnerSid      VARCHAR(184)    NOT NULL,
        OwnerName     NVARCHAR(256)   NOT NULL,
        Criteria      NVARCHAR(MAX)   NOT NULL,   -- the search, as JSON
        Summary       NVARCHAR(2000)  NOT NULL,   -- the search in words, as the page said it
        FromUtc       DATETIME2(0)    NOT NULL,
        ToUtc         DATETIME2(0)    NOT NULL,
        IncludeRaw    BIT             NOT NULL,
        MaxRows       INT             NOT NULL,
        Status        VARCHAR(16)     NOT NULL CONSTRAINT DF_ExportJob_Status DEFAULT ('Queued')
                      CONSTRAINT CK_ExportJob_Status CHECK (Status IN ('Queued', 'Running', 'Ready', 'Failed', 'Cancelled', 'Expired')),
        RequestedUtc  DATETIME2(0)    NOT NULL CONSTRAINT DF_ExportJob_Requested DEFAULT (SYSUTCDATETIME()),
        StartedUtc    DATETIME2(0)    NULL,
        HeartbeatUtc  DATETIME2(0)    NULL,
        FinishedUtc   DATETIME2(0)    NULL,
        Attempts      INT             NOT NULL CONSTRAINT DF_ExportJob_Attempts DEFAULT (0),
        ClaimToken    UNIQUEIDENTIFIER NULL,      -- the run that holds it: only that run says it is alive, finishes or fails it
        RowsWritten   INT             NULL,
        Matches       INT             NULL,
        Note          NVARCHAR(400)   NULL,       -- why it failed, in words; or that it stopped at its limit
        FileName      NVARCHAR(200)   NULL,
        FileBytes     BIGINT          NULL,
        FileGz        VARBINARY(MAX)  NULL
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'app.ExportJob') AND name = N'IX_ExportJob_Owner')
    CREATE INDEX IX_ExportJob_Owner ON app.ExportJob (OwnerSid, RequestedUtc) INCLUDE (Status);
GO
/* The keys behind the site's anti-forgery tokens (ASP.NET Core data protection). In memory only they were lost at
   each app pool recycle, and a page opened before it failed when its form was sent. Only the site reads them. */
IF OBJECT_ID(N'app.DataProtectionKey', N'U') IS NULL
    CREATE TABLE app.DataProtectionKey
    (
        KeyId        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DataProtectionKey PRIMARY KEY,
        FriendlyName NVARCHAR(200)  NULL,
        Xml          NVARCHAR(MAX)  NOT NULL,
        AddedUtc     DATETIME2(0)   NOT NULL CONSTRAINT DF_DataProtectionKey_Added DEFAULT (SYSUTCDATETIME())
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'app.ExportJob') AND name = N'IX_ExportJob_Status')
    CREATE INDEX IX_ExportJob_Status ON app.ExportJob (Status, JobId);
GO

/*
    app.usp_SearchAuditRecords
    ------------------------------------------------------------------------
    Every filter is optional except the dates. Text filters match exactly, or
    as a prefix when the value ends in *; @ObjectContains matches anywhere in
    the object id, which reads every record in the date range that the other
    filters leave, so it is slow alone over many days.

    What happened:
      @Category     a kind of interaction (app.Interaction.Category, "Sharing
                    and access"): the records whose operation the catalog
                    puts in it, in their own source. '~other' is every
                    operation the catalog does not list.
      @Operations   any number of exact operations, comma-separated.
      @Operation    one operation, exact or a prefix (File*).

    Several at once, as Purview's own search takes them. Each is given beside
    the single value it extends, and the two are added together:
      @SourceKeys   any number of sources, comma-separated.
      @UserIds      any number of whole user names, as a JSON list of text
                    (a name may hold a comma, so no separator is safe).
      @RecordTypes  any number of record types, comma-separated.

    @Keyword is text anywhere in the record's own JSON, in any letter case.
    The JSON is stored compressed and is in no index, so every record the
    other filters leave is read whole and unpacked: by far the dearest
    filter. It is refused (50140) under 3 characters and over a time range
    longer than @KeywordMaxDays (31), and the site runs it only as a
    background export, under that export's time limit. The text is matched
    as the JSON holds it: the caller writes a backslash or a double quote
    as JSON does (\\ and \").

    @Filters refines by any shredded value of the source, at any depth: a
    JSON list of up to 10 {"field": Element, "op": ..., "value": ...}, all of
    which must hold. Element is the path as people read it (UserAgent,
    AppAccessContext.ClientAppName, ExtendedProperties[].Name); a value in a
    list matches when any item has it. The operators:
      is, isnot           equal, or no value equal (case as the database's
                          collation: not case-sensitive by default)
      starts, contains    the start, or any part
      has, empty          has a value, or has none
      gt, ge, lt, le      greater or less than, as a number when the value
                          is one, else as a date and time (ISO 8601)
    Filters need @SourceKey: the same Element in two sources is two columns.
    The table and column are read from audit.ShredTable and audit.ShredField,
    never taken from the caller; a field the source does not have matches
    nothing. A malformed @Filters is refused (50140). No shredded column is
    indexed, so a filter reads every record the other filters leave.

    @WithFacets adds counts of the latest @FacetCap matches by interaction,
    person and location: what the results hold, at a bounded cost.

    Returns one page of rows, newest first, and one row of counts. The count
    stops at @CountCap + 1: counting forty million matches to show "page 1"
    costs more than the page. @IncludeRaw adds the record's JSON (the export
    asks for it; the results page does not).

    The statement is built from the filters given, so each search gets a plan
    for its own filters (OPTION (RECOMPILE)). Values are always parameters;
    only fixed text is concatenated.
*/
CREATE OR ALTER PROCEDURE app.usp_SearchAuditRecords
    @FromUtc        DATETIME2(0),
    @ToUtc          DATETIME2(0),
    @SourceKey      VARCHAR(32)     = NULL,
    @Operation      NVARCHAR(128)   = NULL,
    @UserId         NVARCHAR(512)   = NULL,
    @ItemName       NVARCHAR(400)   = NULL,
    @Location       NVARCHAR(1000)  = NULL,
    @ObjectContains NVARCHAR(400)   = NULL,
    @ClientIp       NVARCHAR(128)   = NULL,
    @RecordId       VARCHAR(64)     = NULL,
    @Category       NVARCHAR(100)   = NULL,
    @Operations     NVARCHAR(4000)  = NULL,
    @Filters        NVARCHAR(MAX)   = NULL,
    @WithFacets     BIT             = 0,
    @FacetCap       INT             = 20000,
    @Page           INT             = 1,
    @PageSize       INT             = 50,
    @CountCap       INT             = 10000,
    @IncludeRaw     BIT             = 0,
    @Probe          INT             = 500000,   -- matches kept from the first look; when that is all of them, they answer the search
    @SortMax        INT             = 500000,   -- up to this many matches the newest are found by a sort; above it the table is read backward
    @SourceKeys     VARCHAR(4000)   = NULL,
    @UserIds        NVARCHAR(MAX)   = NULL,
    @RecordTypes    VARCHAR(4000)   = NULL,
    @Keyword        NVARCHAR(400)   = NULL,
    @KeywordMaxDays INT             = 31
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    /* A search of one source alone goes by that source's own boundary, which is the setting's or later (a source
       can be kept shorter, never longer). A search across sources goes by the setting's: a record of a source kept
       shorter is then shown until the purge deletes it. */
    IF NULLIF(@SourceKey, '') IS NOT NULL AND NULLIF(LTRIM(RTRIM(@SourceKeys)), '') IS NULL
    BEGIN
        DECLARE @own DATETIME2(0) = audit.SourceRetentionCutoffUtc(@SourceKey);
        IF @own > @cutoff SET @cutoff = @own;
    END;
    IF @FromUtc IS NULL OR @FromUtc < @cutoff SET @FromUtc = @cutoff;   -- nothing past retention is shown, purged yet or not
    IF @ToUtc IS NULL SET @ToUtc = SYSUTCDATETIME();
    IF @PageSize IS NULL OR @PageSize < 1 SET @PageSize = 50;
    IF @PageSize > 1000000 SET @PageSize = 1000000;                     -- the CSV export's ceiling; a page of results is 50
    IF @Page IS NULL OR @Page < 1 SET @Page = 1;
    IF @Page > 2147483647 / @PageSize SET @Page = 2147483647 / @PageSize;  -- (page - 1) * size stays inside an INT
    IF @CountCap IS NULL OR @CountCap < 1 SET @CountCap = 10000;
    IF @CountCap > 1000000 SET @CountCap = 1000000;                     -- the export counts to its own limit, no further
    IF @FacetCap IS NULL OR @FacetCap < 100 OR @FacetCap > 200000 SET @FacetCap = 20000;

    /* A value ending in * is a prefix; anything else is exact. LIKE's own wildcards in the value are escaped. */
    DECLARE @where NVARCHAR(MAX) = N'a.CreatedUtc >= @FromUtc AND a.CreatedUtc < @ToUtc';
    DECLARE @esc TABLE (Name SYSNAME PRIMARY KEY, Value NVARCHAR(2100) NULL, IsPrefix BIT NOT NULL);   -- a 1,000-character Location, every character escaped
    INSERT INTO @esc (Name, Value, IsPrefix)
    SELECT v.Name,
           CASE WHEN RIGHT(v.Value, 1) = N'*'
                THEN REPLACE(REPLACE(REPLACE(REPLACE(LEFT(v.Value, LEN(v.Value) - 1), N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%'
                ELSE v.Value END,
           CASE WHEN RIGHT(v.Value, 1) = N'*' THEN 1 ELSE 0 END
    FROM (VALUES (N'Operation', NULLIF(LTRIM(RTRIM(@Operation)), N'')), (N'UserId', NULLIF(LTRIM(RTRIM(@UserId)), N'')),
                 (N'ItemName', NULLIF(LTRIM(RTRIM(@ItemName)), N'')), (N'Location', NULLIF(LTRIM(RTRIM(@Location)), N'')),
                 (N'ClientIp', NULLIF(LTRIM(RTRIM(@ClientIp)), N''))) AS v (Name, Value)
    WHERE v.Value IS NOT NULL;

    /* VARCHAR for the VARCHAR columns, so the comparison can seek their index under any collation. */
    DECLARE @pOperation VARCHAR(300), @pUserId NVARCHAR(1100), @pItemName NVARCHAR(900), @pLocation NVARCHAR(2100), @pClientIp VARCHAR(300);
    SELECT @pOperation = MAX(CASE WHEN Name = N'Operation' THEN Value END), @pUserId   = MAX(CASE WHEN Name = N'UserId' THEN Value END),
           @pItemName  = MAX(CASE WHEN Name = N'ItemName'  THEN Value END), @pLocation = MAX(CASE WHEN Name = N'Location' THEN Value END),
           @pClientIp  = MAX(CASE WHEN Name = N'ClientIp'  THEN Value END)
    FROM @esc;

    /* A site is stored as its records give it, most with a last "/" (https://contoso.sharepoint.com/sites/finance/).
       Typed without it, or with one the records lack, it matched nothing; an exact place matches either way. */
    DECLARE @pLocationAlt NVARCHAR(2100) = (SELECT CASE WHEN RIGHT(Value, 1) = N'/' THEN LEFT(Value, LEN(Value) - 1) ELSE Value + N'/' END
                                            FROM @esc WHERE Name = N'Location' AND IsPrefix = 0);

    /* The site is written as a.<site> here and named further down, once it is known which way the look goes: by
       the site index, whose key is LocationKey (the first 400 characters of Location: the same text for a site of
       up to 400), or through the columnstore, which holds Location. */
    DECLARE @locKey BIT = CASE WHEN COL_LENGTH(N'audit.AuditRecord', N'LocationKey') IS NOT NULL
                                    AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Location')
                                    AND EXISTS (SELECT 1 FROM @esc WHERE Name = N'Location' AND LEN(Value) <= 380) THEN 1 ELSE 0 END;
    SELECT @where += ISNULL(STRING_AGG(CONVERT(NVARCHAR(MAX),
               CONCAT(N' AND a.', CASE WHEN Name = N'Location' THEN N'<site>' ELSE Name END,
                      CASE WHEN IsPrefix = 1 THEN N' LIKE @p' + Name + N' ESCAPE N''\'''
                           WHEN Name = N'Location' THEN N' IN (@pLocation, @pLocationAlt)'
                           ELSE N' = @p' + Name END)), N''), N'')
    FROM @esc;

    IF NULLIF(@SourceKey, '') IS NOT NULL SET @where += N' AND a.SourceKey = @SourceKey';
    IF NULLIF(@RecordId, '') IS NOT NULL SET @where += N' AND a.RecordId = @RecordId';

    /* ---- Several sources, users or record types ------------------------------ */
    DECLARE @pSourceKeys VARCHAR(4000) = NULLIF(LTRIM(RTRIM(@SourceKeys)), ''), @pRecordTypes VARCHAR(4000) = NULLIF(LTRIM(RTRIM(@RecordTypes)), '');
    IF @pSourceKeys IS NOT NULL
        SET @where += N' AND a.SourceKey IN (SELECT CAST(LTRIM(RTRIM(s.value)) AS VARCHAR(32)) FROM STRING_SPLIT(@pSourceKeys, '','') AS s)';
    IF @pRecordTypes IS NOT NULL
        SET @where += N' AND a.RecordType IN (SELECT CAST(LTRIM(RTRIM(t.value)) AS VARCHAR(128)) FROM STRING_SPLIT(@pRecordTypes, '','') AS t)';
    /* The users go into a table of their own, so that SQL Server knows how many there are and seeks the user index
       once for each. A statement run by sp_executesql sees a temporary table of the procedure that runs it. */
    DECLARE @users INT = 0;
    CREATE TABLE #u (UserId NVARCHAR(512) COLLATE DATABASE_DEFAULT NOT NULL);
    IF NULLIF(LTRIM(RTRIM(@UserIds)), N'') IS NOT NULL
    BEGIN
        IF ISJSON(@UserIds) = 0 OR LEFT(LTRIM(@UserIds), 1) <> N'['
            THROW 50140, N'Search refused: @UserIds must be a JSON list of user names.', 1;
        INSERT INTO #u (UserId)
        SELECT DISTINCT TOP (201) LTRIM(RTRIM(CAST(j.[value] AS NVARCHAR(512))))
        FROM OPENJSON(@UserIds) AS j
        WHERE j.[type] = 1 AND LTRIM(RTRIM(j.[value])) <> N'';
        SET @users = @@ROWCOUNT;
        IF @users > 200
            THROW 50140, N'Search refused: at most 200 users.', 1;
        IF @users > 0 SET @where += N' AND a.UserId IN (SELECT u.UserId FROM #u AS u)';
    END;

    /* ---- Text anywhere in the record ------------------------------------------ */
    DECLARE @pKeyword NVARCHAR(900) = NULL;
    IF NULLIF(LTRIM(RTRIM(@Keyword)), N'') IS NOT NULL
    BEGIN
        IF @KeywordMaxDays IS NULL OR @KeywordMaxDays < 1 SET @KeywordMaxDays = 31;
        IF @KeywordMaxDays > 366 SET @KeywordMaxDays = 366;
        IF LEN(LTRIM(RTRIM(@Keyword))) < 3
            THROW 50140, N'Search refused: a keyword needs at least 3 characters.', 1;
        /* Measured to now, not to an End in the future: nothing is held past now. */
        IF DATEDIFF(MINUTE, @FromUtc, CASE WHEN @ToUtc > SYSUTCDATETIME() THEN SYSUTCDATETIME() ELSE @ToUtc END) > @KeywordMaxDays * 1440
        BEGIN
            DECLARE @km NVARCHAR(300) = CONCAT(N'Search refused: a keyword search reads the whole of every record, so its time range may be at most ', @KeywordMaxDays, N' days.');
            THROW 50140, @km, 1;
        END;
        /* Upper case compared byte by byte, as for "contains" in the object id. */
        SET @pKeyword = UPPER(N'%' + REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(@Keyword)), N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%');
        SET @where += N' AND UPPER(CAST(DECOMPRESS(a.AuditDataGz) AS NVARCHAR(MAX))) COLLATE Latin1_General_100_BIN2 LIKE @pKeyword ESCAPE N''\''';
    END;

    DECLARE @pObject NVARCHAR(900) = NULL;
    IF NULLIF(LTRIM(RTRIM(@ObjectContains)), N'') IS NOT NULL
    BEGIN
        SET @pObject = N'%' + REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(@ObjectContains)), N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%';
        /* Upper case compared byte by byte: the same matches as the column's own case-blind comparison for the
           addresses records hold, at a quarter of the cost (30 million records: 8 s against 35 s). "Contains" has no
           index to use and reads every record the other filters leave. */
        SET @pObject = UPPER(@pObject);
        SET @where += N' AND UPPER(a.ObjectId) COLLATE Latin1_General_100_BIN2 LIKE @pObject ESCAPE N''\''';
    END;

    /* ---- What happened ----------------------------------------------------- */
    DECLARE @pCategory NVARCHAR(100) = NULLIF(LTRIM(RTRIM(@Category)), N''), @pOperations NVARCHAR(4000) = NULLIF(LTRIM(RTRIM(@Operations)), N'');
    IF @pCategory = N'~other'
        SET @where += N' AND NOT EXISTS (SELECT 1 FROM app.Interaction AS i WHERE i.SourceKey = a.SourceKey AND i.Operation = a.Operation)';
    ELSE IF @pCategory IS NOT NULL
        SET @where += N' AND EXISTS (SELECT 1 FROM app.Interaction AS i WHERE i.SourceKey = a.SourceKey AND i.Operation = a.Operation AND i.Category = @pCategory)';
    IF @pOperations IS NOT NULL
        SET @where += N' AND a.Operation IN (SELECT CAST(LTRIM(RTRIM(o.value)) AS VARCHAR(128)) FROM STRING_SPLIT(@pOperations, N'','') AS o)';

    /* ---- Refine by any value ------------------------------------------------ */
    /* A paired field, List[Key=k].Field, is the Field of the list's item whose Key is k: PropertyCollection holds
       pairs (Name, Value), and "the app's name" is the Value of the item named ...power_app.display_name. */
    DECLARE @flt TABLE (N INT PRIMARY KEY, Field NVARCHAR(1200) NULL, Op VARCHAR(16) NULL, Value NVARCHAR(400) NULL,
                        ValueElement NVARCHAR(1200) NULL, KeyElement NVARCHAR(1200) NULL, KeyValue NVARCHAR(900) NULL,
                        TableName SYSNAME NULL, ColumnName SYSNAME NULL, KeyColumn SYSNAME NULL, Kind CHAR(1) NULL, Param NVARCHAR(900) NULL);
    IF NULLIF(LTRIM(RTRIM(@Filters)), N'') IS NOT NULL
    BEGIN
        IF ISJSON(@Filters) = 0 OR LEFT(LTRIM(@Filters), 1) <> N'['
            THROW 50140, N'Search refused: @Filters must be a JSON list of {"field", "op", "value"}.', 1;
        INSERT INTO @flt (N, Field, Op, Value)
        SELECT TOP (11) CAST(j.[key] AS INT) + 1, LTRIM(RTRIM(f.field)), LOWER(LTRIM(RTRIM(f.op))), LTRIM(RTRIM(f.value))
        FROM OPENJSON(@Filters) AS j
        CROSS APPLY OPENJSON(CASE WHEN j.[type] = 5 THEN j.[value] END)
             WITH (field NVARCHAR(1200) '$.field', op VARCHAR(16) '$.op', value NVARCHAR(400) '$.value') AS f
        ORDER BY CAST(j.[key] AS INT);
        IF (SELECT COUNT(*) FROM @flt) > 10
            THROW 50140, N'Search refused: at most 10 filters.', 1;
        IF EXISTS (SELECT 1 FROM @flt WHERE Field IS NULL OR Field = N'' OR Op IS NULL
                   OR Op NOT IN ('is', 'isnot', 'starts', 'contains', 'has', 'empty', 'gt', 'ge', 'lt', 'le')
                   OR (Op NOT IN ('has', 'empty') AND (Value IS NULL OR Value = N'')))
            THROW 50140, N'Search refused: each filter needs a field, an operator (is, isnot, starts, contains, has, empty, gt, ge, lt, le) and, except for has and empty, a value.', 1;

        UPDATE x
        SET ValueElement = CASE WHEN p.Paired = 1 THEN LEFT(x.Field, p.B - 1) + N'[].' + SUBSTRING(x.Field, p.E + 2, 1200) ELSE x.Field END,
            KeyElement   = CASE WHEN p.Paired = 1 THEN LEFT(x.Field, p.B - 1) + N'[].' + SUBSTRING(x.Field, p.B + 1, p.Q - p.B - 1) END,
            KeyValue     = CASE WHEN p.Paired = 1 THEN SUBSTRING(x.Field, p.Q + 1, p.E - p.Q - 1) END
        FROM @flt AS x
        CROSS APPLY (SELECT CHARINDEX(N'[', x.Field) AS B) AS b
        CROSS APPLY (SELECT b.B, CHARINDEX(N'=', x.Field, b.B + 1) AS Q, CHARINDEX(N'].', x.Field, b.B + 1) AS E) AS q
        CROSS APPLY (SELECT q.B, q.Q, q.E, CASE WHEN q.B > 1 AND q.Q > q.B + 1 AND q.E > q.Q THEN 1 ELSE 0 END AS Paired) AS p;

        UPDATE x
        SET TableName = r.TableName, ColumnName = r.ColumnName,
            KeyColumn = CASE WHEN x.KeyElement IS NULL THEN NULL ELSE k.ColumnName END,
            Kind = CASE WHEN x.Op IN ('gt', 'ge', 'lt', 'le') THEN
                            CASE WHEN TRY_CAST(x.Value AS DECIMAL(38, 10)) IS NOT NULL THEN 'N'
                                 WHEN TRY_CAST(x.Value AS DATETIMEOFFSET) IS NOT NULL THEN 'D' END
                        ELSE 'T' END,
            Param = CASE x.Op
                        WHEN 'starts'   THEN REPLACE(REPLACE(REPLACE(REPLACE(x.Value, N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%'
                        WHEN 'contains' THEN N'%' + REPLACE(REPLACE(REPLACE(REPLACE(x.Value, N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%'
                        ELSE x.Value END
        FROM @flt AS x
        OUTER APPLY (SELECT TOP (1) t.TableName, f.ColumnName
                     FROM audit.ShredField AS f
                     JOIN audit.ShredTable AS t ON t.TableId = f.TableId AND t.Status = 'Table'
                     WHERE f.SourceKey = @SourceKey AND f.Element = x.ValueElement COLLATE Latin1_General_100_BIN2 AND f.Status = 'Column'
                       AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'shred.' + QUOTENAME(t.TableName)) AND c.name = f.ColumnName)) AS r
        OUTER APPLY (SELECT TOP (1) f.ColumnName
                     FROM audit.ShredField AS f
                     JOIN audit.ShredTable AS t ON t.TableId = f.TableId AND t.TableName = r.TableName
                     WHERE f.SourceKey = @SourceKey AND f.Element = x.KeyElement COLLATE Latin1_General_100_BIN2 AND f.Status = 'Column') AS k;

        /* A field the source does not have, or a comparison with a value that is neither a number nor a date, matches nothing. */
        IF EXISTS (SELECT 1 FROM @flt WHERE TableName IS NULL OR Kind IS NULL OR (KeyElement IS NOT NULL AND KeyColumn IS NULL))
            SET @where += N' AND 1 = 0';
        ELSE
            SELECT @where += ISNULL(STRING_AGG(CAST(
                CONCAT(N' AND ', CASE WHEN Op IN ('isnot', 'empty') THEN N'NOT ' ELSE N'' END,
                       N'EXISTS (SELECT 1 FROM shred.', QUOTENAME(TableName), N' AS x WHERE x.CreatedUtc = a.CreatedUtc AND x.RecordId = a.RecordId AND ',
                       CASE WHEN KeyColumn IS NOT NULL THEN CONCAT(N'x.', QUOTENAME(KeyColumn), N' = @k', N, N' AND ') ELSE N'' END,
                       CASE WHEN Op IN ('is', 'isnot')        THEN CONCAT(N'x.', QUOTENAME(ColumnName), N' = @v', N)
                            WHEN Op IN ('starts', 'contains') THEN CONCAT(N'x.', QUOTENAME(ColumnName), N' LIKE @v', N, N' ESCAPE N''\''')
                            WHEN Op IN ('has', 'empty')       THEN CONCAT(N'x.', QUOTENAME(ColumnName), N' <> N''''')
                            ELSE CONCAT(N'TRY_CAST(x.', QUOTENAME(ColumnName), CASE Kind WHEN 'N' THEN N' AS DECIMAL(38, 10))' ELSE N' AS DATETIMEOFFSET)' END,
                                        CASE Op WHEN 'gt' THEN N' > ' WHEN 'ge' THEN N' >= ' WHEN 'lt' THEN N' < ' ELSE N' <= ' END,
                                        N'TRY_CAST(@v', N, CASE Kind WHEN 'N' THEN N' AS DECIMAL(38, 10))' ELSE N' AS DATETIMEOFFSET)' END) END,
                       N')') AS NVARCHAR(MAX)), N'') WITHIN GROUP (ORDER BY N), N'')
            FROM @flt;
    END;
    DECLARE @v1 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 1), @v2 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 2),
            @v3 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 3), @v4 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 4),
            @v5 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 5), @v6 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 6),
            @v7 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 7), @v8 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 8),
            @v9 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 9), @v10 NVARCHAR(900) = (SELECT Param FROM @flt WHERE N = 10);
    DECLARE @k1 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 1), @k2 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 2),
            @k3 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 3), @k4 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 4),
            @k5 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 5), @k6 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 6),
            @k7 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 7), @k8 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 8),
            @k9 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 9), @k10 NVARCHAR(900) = (SELECT KeyValue FROM @flt WHERE N = 10);

    /*  How the rows are found depends on how many match, which nothing tells beforehand:

        few     Reading the record table backward from the newest record and stopping at a page is instant when
                matches are everywhere, and reads the whole table when there are few or none: a search for one site
                that matched nothing read every record of the time range (23 s on 30 million, a time-out on 200
                million). So the matches are first looked for through the columnstore index, which reads the range
                once in seconds whatever matches: up to @Probe of them are kept, and when that is all of them the
                page, the count and the facets come from those keys.
        some    More than @Probe but no more than @SortMax: counted, and the page's keys are the newest by a sort
                of the matches, again through the columnstore.
        many    More than @SortMax (the count stops there): matches are dense, so the table is read backward as
                before, from the service's newest record (not from the end of the range: a service whose data ends
                weeks back has nothing there).

        The look and the count go through the columnstore unless a filter names a person, an item, an IP address
        or a record, which have indexes of their own to seek: left to choose, SQL Server read the table row by row
        for "contains" (60 s on 30 million, against 8 s).  */
    IF @Probe IS NULL OR @Probe < 1 OR @Probe > 1000000 SET @Probe = 500000;
    IF @SortMax IS NULL OR @SortMax < @Probe OR @SortMax > 10000000 SET @SortMax = CASE WHEN @Probe > 500000 THEN @Probe ELSE 500000 END;
    DECLARE @CountTo INT = CASE WHEN @CountCap > @SortMax THEN @CountCap ELSE @SortMax END;   -- the count is right up to the larger of the two
    /* A site has an index too (IX_AuditRecord_Location), which carries what the look takes: left to SQL Server
       unless "contains" or a refine row is also asked, which that index does not hold. */
    /* An index an administrator has dropped (tools/Set-AuditSearchIndexes.ps1) cannot be sought: that look goes
       through the columnstore too. */
    DECLARE @ixUser BIT = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_User') THEN 1 ELSE 0 END,
            @ixItem BIT = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Item') THEN 1 ELSE 0 END,
            @ixIp   BIT = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_ClientIp') THEN 1 ELSE 0 END;
    /* The columnstore itself is away while a database is split by day (audit.usp_PartitionByDay builds it again
       last): naming it then would fail every search. */
    DECLARE @csHint NVARCHAR(100) = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'CS_AuditRecord_Search')
                                         THEN N' WITH (INDEX (CS_AuditRecord_Search))' ELSE N'' END;
    DECLARE @cs NVARCHAR(100) = CASE WHEN NULLIF(@RecordId, '') IS NOT NULL
                                          OR ((@pUserId IS NOT NULL OR @users > 0) AND @ixUser = 1)
                                          OR (@pItemName IS NOT NULL AND @ixItem = 1)
                                          OR (@pClientIp IS NOT NULL AND @ixIp = 1)
                                          OR @pKeyword IS NOT NULL
                                          OR (@pLocation IS NOT NULL AND @locKey = 1 AND @pObject IS NULL AND NOT EXISTS (SELECT 1 FROM @flt))
                                     THEN N'' ELSE @csHint END;
    /* A keyword is not in the columnstore: every look for it unpacks the records it reads. So the first look keeps
       as many matches as the count goes to, and nothing is counted or sorted a second time: its keys answer the
       search, or, past that many, the table is read backward and stops at the rows asked for. */
    IF @pKeyword IS NOT NULL
        SELECT @Probe = @CountTo, @SortMax = @CountTo;
    IF @locKey = 1 AND (@pObject IS NOT NULL OR EXISTS (SELECT 1 FROM @flt)) SET @locKey = 0;   -- that look goes through the columnstore
    SET @where = REPLACE(@where, N'a.<site>', CASE WHEN @locKey = 1 THEN N'a.LocationKey' ELSE N'a.Location' END);
    /* Comparing text costs far more a record than SQL Server reckons, so it planned the look on one core ("contains":
       60 s on 30 million records, under 7 s on eight cores; one site: 4 s on 113 million, about 1 s). The hint that
       prefers a parallel plan is not one every version lists, so it is tried first on a statement that reads nothing,
       and left out where it is refused. */
    DECLARE @par NVARCHAR(100) = N'';
    BEGIN TRY
        EXEC (N'DECLARE @one INT; SELECT @one = 1 OPTION (USE HINT (''ENABLE_PARALLEL_PLAN_PREFERENCE''));');
        SET @par = N', USE HINT (''ENABLE_PARALLEL_PLAN_PREFERENCE'')';
    END TRY
    BEGIN CATCH
        SET @par = N'';
    END CATCH;
    DECLARE @cols NVARCHAR(MAX) = N'a.CreatedUtc, a.RecordId, a.SourceKey, a.RecordType, a.Operation, a.Service, a.UserId, a.UserType, a.ItemName, a.Location,
       a.ObjectId, a.ClientIp, a.ResultStatus'
     + CASE WHEN @IncludeRaw = 1 THEN N', CAST(DECOMPRESS(a.AuditDataGz) AS NVARCHAR(MAX)) AS AuditData' ELSE N', CAST(NULL AS NVARCHAR(MAX)) AS AuditData' END;

    DECLARE @sql NVARCHAR(MAX) = N'
CREATE TABLE #k (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, SourceKey VARCHAR(32) NOT NULL, Operation VARCHAR(128) NULL,
                 UserId NVARCHAR(512) NULL, Location NVARCHAR(1000) NULL);
CREATE TABLE #p (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL);
DECLARE @found BIGINT, @newest DATETIME2(7), @tier CHAR(1) = ''F'';

INSERT INTO #k (CreatedUtc, RecordId, SourceKey, Operation, UserId, Location)
SELECT TOP (@Probe + 1) a.CreatedUtc, a.RecordId, a.SourceKey, a.Operation, a.UserId, a.Location
FROM audit.AuditRecord AS a' + @cs + N'
WHERE ' + @where + N'
OPTION (RECOMPILE, USE HINT (''DISABLE_OPTIMIZER_ROWGOAL'')' + @par + N');   -- planned for all the matches, not for "the first few are near"
SET @found = @@ROWCOUNT;

IF @found > @Probe
BEGIN
    /* Counted again only where the count has to go further than the look did (the limit of an export, say). */
    IF @CountTo > @Probe
    SELECT @found = COUNT_BIG(*)
    FROM (SELECT TOP (@CountTo + 1) 1 AS One
          FROM audit.AuditRecord AS a' + @cs + N'
          WHERE ' + @where + N') AS c
    OPTION (RECOMPILE, USE HINT (''DISABLE_OPTIMIZER_ROWGOAL'')' + @par + N');
    SET @tier = CASE WHEN @found <= @SortMax THEN ''S'' ELSE ''M'' END;
    /* Where the backward read starts: the newest record of the service searched, one seek of its index. */
    SET @newest = ISNULL((SELECT TOP (1) x.CreatedUtc FROM audit.AuditRecord AS x
                          WHERE x.SourceKey = @SourceKey AND x.CreatedUtc < @ToUtc ORDER BY x.CreatedUtc DESC), @ToUtc);
END;

IF @tier = ''F''
    INSERT INTO #p (CreatedUtc, RecordId)
    SELECT k.CreatedUtc, k.RecordId FROM #k AS k
    ORDER BY k.CreatedUtc DESC, k.RecordId DESC
    OFFSET (@Page - 1) * CAST(@PageSize AS BIGINT) ROWS FETCH NEXT @PageSize ROWS ONLY;
ELSE IF @tier = ''S''
    INSERT INTO #p (CreatedUtc, RecordId)
    SELECT a.CreatedUtc, a.RecordId
    FROM audit.AuditRecord AS a' + @csHint + N'
    WHERE ' + @where + N'
    ORDER BY a.CreatedUtc DESC, a.RecordId DESC
    OFFSET (@Page - 1) * CAST(@PageSize AS BIGINT) ROWS FETCH NEXT @PageSize ROWS ONLY
    OPTION (RECOMPILE' + @par + N');

IF @tier = ''M''
    SELECT ' + @cols + N'
    FROM audit.AuditRecord AS a
    WHERE a.CreatedUtc <= @newest AND ' + @where + N'
    ORDER BY a.CreatedUtc DESC, a.RecordId DESC
    OFFSET (@Page - 1) * CAST(@PageSize AS BIGINT) ROWS FETCH NEXT @PageSize ROWS ONLY
    OPTION (RECOMPILE, IGNORE_NONCLUSTERED_COLUMNSTORE_INDEX);   -- the newest rows first: read back from the newest match and stop
ELSE
    SELECT ' + @cols + N'
    FROM #p AS p
    JOIN audit.AuditRecord AS a ON a.CreatedUtc = p.CreatedUtc AND a.RecordId = p.RecordId
    ORDER BY a.CreatedUtc DESC, a.RecordId DESC
    OPTION (RECOMPILE, LOOP JOIN, FORCE ORDER);                  -- one seek a row of the page

SELECT CAST(CASE WHEN @found > @CountCap THEN @CountCap + 1 ELSE @found END AS INT) AS Matches, @CountCap AS CountCap, @FromUtc AS FromUtc, @ToUtc AS ToUtc;'
     + CASE WHEN @WithFacets = 1 THEN N'

CREATE TABLE #facet (SourceKey VARCHAR(32) NOT NULL, Operation VARCHAR(128) NULL, UserId NVARCHAR(512) NULL, Location NVARCHAR(1000) NULL);
IF @tier = ''F''
    INSERT INTO #facet SELECT TOP (@FacetCap) k.SourceKey, k.Operation, k.UserId, k.Location FROM #k AS k ORDER BY k.CreatedUtc DESC;
ELSE IF @tier = ''S''
    INSERT INTO #facet
    SELECT TOP (@FacetCap) a.SourceKey, a.Operation, a.UserId, a.Location
    FROM audit.AuditRecord AS a' + @csHint + N'
    WHERE ' + @where + N'
    ORDER BY a.CreatedUtc DESC
    OPTION (RECOMPILE' + @par + N');
ELSE
    INSERT INTO #facet
    SELECT TOP (@FacetCap) a.SourceKey, a.Operation, a.UserId, a.Location
    FROM audit.AuditRecord AS a
    WHERE a.CreatedUtc <= @newest AND ' + @where + N'
    ORDER BY a.CreatedUtc DESC
    OPTION (RECOMPILE, IGNORE_NONCLUSTERED_COLUMNSTORE_INDEX);
DECLARE @sampled INT = (SELECT COUNT(*) FROM #facet);
SELECT Dimension, SourceKey, Value, Records, @sampled AS Sampled, @FacetCap AS FacetCap
FROM (
    SELECT ''Interaction'' AS Dimension, SourceKey, CAST(Operation AS NVARCHAR(1000)) AS Value, COUNT(*) AS Records,
           ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC) AS R
    FROM #facet WHERE Operation IS NOT NULL GROUP BY SourceKey, Operation
    UNION ALL
    SELECT ''Person'', NULL, CAST(UserId AS NVARCHAR(1000)), COUNT(*), ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC)
    FROM #facet WHERE UserId IS NOT NULL GROUP BY UserId
    UNION ALL
    SELECT ''Location'', NULL, Location, COUNT(*), ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC)
    FROM #facet WHERE Location IS NOT NULL GROUP BY Location
) AS f
WHERE (Dimension = ''Interaction'' AND R <= 50) OR R <= 10
ORDER BY Dimension, Records DESC;' ELSE N'' END;

    EXEC sys.sp_executesql @sql,
        N'@FromUtc DATETIME2(0), @ToUtc DATETIME2(0), @SourceKey VARCHAR(32), @RecordId VARCHAR(64), @pOperation VARCHAR(300),
          @pUserId NVARCHAR(1100), @pItemName NVARCHAR(900), @pLocation NVARCHAR(2100), @pLocationAlt NVARCHAR(2100), @pClientIp VARCHAR(300), @pObject NVARCHAR(900),
          @pCategory NVARCHAR(100), @pOperations NVARCHAR(4000), @pSourceKeys VARCHAR(4000), @pRecordTypes VARCHAR(4000), @pKeyword NVARCHAR(900), @v1 NVARCHAR(900), @v2 NVARCHAR(900), @v3 NVARCHAR(900),
          @v4 NVARCHAR(900), @v5 NVARCHAR(900), @v6 NVARCHAR(900), @v7 NVARCHAR(900), @v8 NVARCHAR(900), @v9 NVARCHAR(900),
          @v10 NVARCHAR(900), @k1 NVARCHAR(900), @k2 NVARCHAR(900), @k3 NVARCHAR(900), @k4 NVARCHAR(900), @k5 NVARCHAR(900),
          @k6 NVARCHAR(900), @k7 NVARCHAR(900), @k8 NVARCHAR(900), @k9 NVARCHAR(900), @k10 NVARCHAR(900),
          @Page INT, @PageSize INT, @CountCap INT, @FacetCap INT, @Probe INT, @SortMax INT, @CountTo INT',
        @FromUtc, @ToUtc, @SourceKey, @RecordId, @pOperation, @pUserId, @pItemName, @pLocation, @pLocationAlt, @pClientIp, @pObject,
        @pCategory, @pOperations, @pSourceKeys, @pRecordTypes, @pKeyword, @v1, @v2, @v3, @v4, @v5, @v6, @v7, @v8, @v9, @v10, @k1, @k2, @k3, @k4, @k5, @k6, @k7, @k8, @k9, @k10, @Page, @PageSize, @CountCap, @FacetCap, @Probe, @SortMax, @CountTo;
END;
GO

/* One record with its raw JSON. Past the retention boundary it is not returned, purged yet or not: the setting's
   boundary, and its own source's where that source is kept shorter. */
CREATE OR ALTER PROCEDURE app.usp_GetAuditRecord
    @RecordId VARCHAR(64)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();

    SELECT a.CreatedUtc, a.RecordId, a.SourceKey, a.RecordType, a.Operation, a.Service, a.OrganizationId, a.UserType, a.UserId,
           a.UserPrincipalName, a.ObjectId, a.ClientIp, a.AdministrativeUnits, a.ItemName, a.Location, a.ResultStatus,
           CAST(DECOMPRESS(a.AuditDataGz) AS NVARCHAR(MAX)) AS AuditData, a.LoadId, a.LoadedUtc
    FROM audit.AuditRecord AS a
    WHERE a.RecordId = @RecordId AND a.CreatedUtc >= @cutoff
      AND a.CreatedUtc >= audit.SourceRetentionCutoffUtc(a.SourceKey);
END;
GO

/*  The record types held, by source, for the search form's list: Purview's "Record types". Nothing keeps a count
    of them by day, so they are read from the search columnstore, which holds the source and the type of every
    record: the whole of retention, grouped. The site asks at most every ten minutes and keeps the answer. */
CREATE OR ALTER PROCEDURE app.usp_ListRecordTypes
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    SELECT a.SourceKey, a.RecordType, COUNT_BIG(*) AS Records
    FROM audit.AuditRecord AS a WITH (INDEX (CS_AuditRecord_Search))
    WHERE a.CreatedUtc >= @cutoff AND a.RecordType IS NOT NULL AND a.RecordType <> ''
    GROUP BY a.SourceKey, a.RecordType
    ORDER BY a.SourceKey, a.RecordType;
END;
GO

/* The operations a source holds, for the search form's list: read from the index, not the records. */
CREATE OR ALTER PROCEDURE app.usp_ListOperations
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    /* From the daily counts the merge keeps, not the record table: inside retention, whole days. */
    SELECT d.SourceKey, d.Operation, SUM(d.Records) AS Records, MIN(d.Day) AS FirstDay, MAX(d.Day) AS LastDay
    FROM audit.OperationDaily AS d
    WHERE d.Operation <> '' AND d.Day >= CAST(audit.RetentionCutoffUtc() AS DATE)
    GROUP BY d.SourceKey, d.Operation
    ORDER BY d.SourceKey, d.Operation;
END;
GO

/*  Records held by source, for Admin > Health. The count is the daily counts the merge and the purge keep
    (audit.OperationDaily), the oldest and newest two seeks of IX_AuditRecord_Source: counting millions of records
    on every view of the page made it slow, and during a merge it waited for the merge to finish. Days before the
    retention boundary are not counted, and a source with no record left counts none. */
CREATE OR ALTER PROCEDURE app.usp_RecordCounts
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SELECT k.SourceKey, CASE WHEN o.OldestUtc IS NULL THEN 0 ELSE ISNULL(d.Records, 0) END AS Records, o.OldestUtc, n.NewestUtc
    FROM (SELECT SourceKey FROM audit.Source UNION SELECT DISTINCT SourceKey FROM audit.OperationDaily) AS k
    OUTER APPLY (SELECT SUM(x.Records) AS Records FROM audit.OperationDaily AS x
                 WHERE x.SourceKey = k.SourceKey AND x.Day >= CAST(audit.RetentionCutoffUtc() AS DATE)) AS d
    OUTER APPLY (SELECT TOP (1) a.CreatedUtc AS OldestUtc FROM audit.AuditRecord AS a WITH (FORCESEEK) WHERE a.SourceKey = k.SourceKey ORDER BY a.CreatedUtc) AS o
    OUTER APPLY (SELECT TOP (1) a.CreatedUtc AS NewestUtc FROM audit.AuditRecord AS a WITH (FORCESEEK) WHERE a.SourceKey = k.SourceKey ORDER BY a.CreatedUtc DESC) AS n
    WHERE d.Records IS NOT NULL OR o.OldestUtc IS NOT NULL;
END;
GO

/* Records held between two times, for one service or all, from the daily counts: whole days, so a little over
   for a range that starts or ends inside a day. The search page asks it before a search that has to read every
   record of its range ("address contains", a refine row), to say so first when they are very many. */
CREATE OR ALTER PROCEDURE app.usp_RecordsInRange
    @FromUtc DATETIME2(0), @ToUtc DATETIME2(0), @SourceKey VARCHAR(32) = NULL
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SELECT ISNULL(SUM(d.Records), 0) AS Records
    FROM audit.OperationDaily AS d
    WHERE d.Day >= CAST(@FromUtc AS DATE) AND d.Day <= CAST(@ToUtc AS DATE)
      AND d.Day >= CAST(audit.RetentionCutoffUtc() AS DATE)
      AND (NULLIF(@SourceKey, '') IS NULL OR d.SourceKey = @SourceKey);
END;
GO

CREATE OR ALTER PROCEDURE app.usp_PurgeAccessLog
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @days INT = audit.SettingInt(N'AccessLogRetentionDays', 365);
    IF @days < 30 SET @days = 30;
    DELETE FROM app.AccessLog WHERE AtUtc < DATEADD(DAY, -@days, SYSUTCDATETIME());
END;
GO

/* ---- The site's database role ------------------------------------------- */

IF DATABASE_PRINCIPAL_ID(N'AuditSearchWebApp') IS NULL
    CREATE ROLE AuditSearchWebApp AUTHORIZATION dbo;
GO

/* Re-granted on every run: a procedure dropped and made again loses its grants. */
GRANT EXECUTE ON app.usp_SearchAuditRecords TO AuditSearchWebApp;
GRANT EXECUTE ON app.usp_GetAuditRecord     TO AuditSearchWebApp;
GRANT EXECUTE ON app.usp_ListOperations     TO AuditSearchWebApp;
GRANT EXECUTE ON app.usp_ListRecordTypes    TO AuditSearchWebApp;
GRANT EXECUTE ON app.usp_RecordCounts       TO AuditSearchWebApp;
GRANT EXECUTE ON app.usp_RecordsInRange     TO AuditSearchWebApp;
GRANT EXECUTE ON audit.SettingInt           TO AuditSearchWebApp;
GRANT EXECUTE ON audit.ReportingTimeZone    TO AuditSearchWebApp;
GRANT EXECUTE ON audit.RetentionCutoffUtc   TO AuditSearchWebApp;
GRANT EXECUTE ON audit.SourceRetentionDays      TO AuditSearchWebApp;   -- a source's own retention, for the pages that say how long records are kept
GRANT EXECUTE ON audit.SourceRetentionCutoffUtc TO AuditSearchWebApp;
GRANT SELECT  ON audit.ShredLimits          TO AuditSearchWebApp;

GRANT SELECT, INSERT, DELETE ON app.RoleGrant TO AuditSearchWebApp;
GRANT SELECT, INSERT ON app.AccessLog TO AuditSearchWebApp;          -- the log is added to and read, never changed

GRANT SELECT, UPDATE ON audit.Source TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE, DELETE ON audit.ExclusionRule TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE ON audit.PipelineSetting TO AuditSearchWebApp;
GRANT SELECT ON audit.Load TO AuditSearchWebApp;
GRANT SELECT ON audit.LoadExclusion TO AuditSearchWebApp;
GRANT SELECT ON audit.LoadWindow TO AuditSearchWebApp;
GRANT SELECT ON audit.PipelineRun TO AuditSearchWebApp;
GRANT SELECT ON audit.PipelineRunStep TO AuditSearchWebApp;
GRANT SELECT ON audit.PurgeRun TO AuditSearchWebApp;
GRANT SELECT ON audit.SearchSubmission TO AuditSearchWebApp;
GRANT SELECT ON audit.OperationDaily TO AuditSearchWebApp;       -- which sources hold records: the search form lists a source that is on or has some
GRANT SELECT, INSERT, UPDATE ON app.Interaction TO AuditSearchWebApp;    -- Admin > Activities renames, hides, and names an operation the catalog lacks (its MERGE needs INSERT even to rename)
GRANT SELECT, INSERT, UPDATE, DELETE ON app.InteractionFilter TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE, DELETE ON app.FieldLabel TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE, DELETE ON app.ValueLabel TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE, DELETE ON app.SavedSearch TO AuditSearchWebApp;   -- the site shows, saves over and deletes only the viewer's own (MERGE needs UPDATE)
GRANT SELECT ON audit.ShredTable TO AuditSearchWebApp;           -- the list of shredded tables
GRANT SELECT ON audit.ShredField TO AuditSearchWebApp;           -- the list of elements; the shredded tables themselves are not granted
GRANT SELECT, INSERT ON app.DataProtectionKey TO AuditSearchWebApp;
GRANT SELECT, INSERT, UPDATE, DELETE ON app.ExportJob TO AuditSearchWebApp;   -- the site runs the jobs; a person sees and downloads only their own
GO
