/*
    Purview Audit Search - the site's schema
    ------------------------------------------------------------------------
    Idempotent. Run after Create-AuditSearchSchema.sql.

      app.RoleGrant               who holds Searcher or Admin: a Windows account or group, by SID
      app.AccessLog               every search, record opened, export, refusal and admin change
      app.usp_SearchAuditRecords  the one search: the results page and the CSV export both call it
      app.usp_GetAuditRecord      one record, with its raw JSON
      app.usp_PurgeAccessLog      the access log's own retention (AccessLogRetentionDays, 365)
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
        PrincipalType VARCHAR(8)      NOT NULL CONSTRAINT CK_RoleGrant_Type CHECK (PrincipalType IN ('User', 'Group')),
        Role          VARCHAR(16)     NOT NULL CONSTRAINT CK_RoleGrant_Role CHECK (Role IN ('Searcher', 'Admin')),
        GrantedBy     NVARCHAR(256)   NOT NULL,
        GrantedUtc    DATETIME2(0)    NOT NULL CONSTRAINT DF_RoleGrant_Utc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT UX_RoleGrant UNIQUE (PrincipalSid, Role)
    );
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
        Detail    NVARCHAR(4000)  NULL,       -- the search's filters, the record id, or the change made
        Records   INT             NULL,       -- rows returned or exported
        ClientIp  VARCHAR(64)     NULL
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'app.AccessLog') AND name = N'IX_AccessLog_At')
    CREATE INDEX IX_AccessLog_At ON app.AccessLog (AtUtc) INCLUDE (UserName, Action);
GO

/*
    app.usp_SearchAuditRecords
    ------------------------------------------------------------------------
    Every filter is optional except the dates. Text filters match exactly, or
    as a prefix when the value ends in *; @ObjectContains matches anywhere in
    the object id, which reads every record in the date range that the other
    filters leave, so it is slow alone over many days.

    @Field and @FieldValue search one shredded value of one source
    (audit.ShredField): @Field is its Element, the path as people read it
    (UserAgent, AppAccessContext.ClientAppName, ExtendedProperties[].Name),
    and needs @SourceKey. A value inside a list matches when any item of the
    list has it. The table and column are read from audit.ShredTable and
    audit.ShredField, never taken from the caller. A value the source does
    not have as a column matches nothing. No shredded column is
    indexed, so this too reads every record the other filters leave.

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
    @Field          NVARCHAR(1200)  = NULL,
    @FieldValue     NVARCHAR(400)   = NULL,
    @Page           INT             = 1,
    @PageSize       INT             = 50,
    @CountCap       INT             = 10000,
    @IncludeRaw     BIT             = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    IF @FromUtc IS NULL OR @FromUtc < @cutoff SET @FromUtc = @cutoff;   -- nothing past retention is shown, purged yet or not
    IF @ToUtc IS NULL SET @ToUtc = SYSUTCDATETIME();
    IF @PageSize IS NULL OR @PageSize < 1 SET @PageSize = 50;
    IF @PageSize > 50000 SET @PageSize = 50000;
    IF @Page IS NULL OR @Page < 1 SET @Page = 1;
    IF @Page > 100000 SET @Page = 100000;                               -- (page - 1) * size stays inside an INT
    IF @CountCap IS NULL OR @CountCap < 1 SET @CountCap = 10000;

    /* A value ending in * is a prefix; anything else is exact. LIKE's own wildcards in the value are escaped. */
    DECLARE @where NVARCHAR(MAX) = N'a.CreatedUtc >= @FromUtc AND a.CreatedUtc < @ToUtc';
    DECLARE @esc TABLE (Name SYSNAME PRIMARY KEY, Value NVARCHAR(1100) NULL, IsPrefix BIT NOT NULL);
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

    DECLARE @pOperation NVARCHAR(300), @pUserId NVARCHAR(1100), @pItemName NVARCHAR(900), @pLocation NVARCHAR(1100), @pClientIp NVARCHAR(300);
    SELECT @pOperation = MAX(CASE WHEN Name = N'Operation' THEN Value END), @pUserId   = MAX(CASE WHEN Name = N'UserId' THEN Value END),
           @pItemName  = MAX(CASE WHEN Name = N'ItemName'  THEN Value END), @pLocation = MAX(CASE WHEN Name = N'Location' THEN Value END),
           @pClientIp  = MAX(CASE WHEN Name = N'ClientIp'  THEN Value END)
    FROM @esc;

    SELECT @where += ISNULL(STRING_AGG(CONVERT(NVARCHAR(MAX),
               CONCAT(N' AND a.', Name, CASE WHEN IsPrefix = 1 THEN N' LIKE @p' + Name + N' ESCAPE N''\''' ELSE N' = @p' + Name END)), N''), N'')
    FROM @esc;

    IF NULLIF(@SourceKey, '') IS NOT NULL SET @where += N' AND a.SourceKey = @SourceKey';
    IF NULLIF(@RecordId, '') IS NOT NULL SET @where += N' AND a.RecordId = @RecordId';

    DECLARE @pObject NVARCHAR(900) = NULL;
    IF NULLIF(LTRIM(RTRIM(@ObjectContains)), N'') IS NOT NULL
    BEGIN
        SET @pObject = N'%' + REPLACE(REPLACE(REPLACE(REPLACE(LTRIM(RTRIM(@ObjectContains)), N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%';
        SET @where += N' AND a.ObjectId LIKE @pObject ESCAPE N''\''';
    END;

    DECLARE @pField NVARCHAR(900) = NULL;
    IF NULLIF(LTRIM(RTRIM(@Field)), N'') IS NOT NULL AND NULLIF(LTRIM(RTRIM(@FieldValue)), N'') IS NOT NULL
    BEGIN
        /* A value inside a list is in the list's table, one row an item: the record matches when any item does. */
        DECLARE @shredColumn SYSNAME = NULL, @shredTable SYSNAME = NULL, @fv NVARCHAR(400) = LTRIM(RTRIM(@FieldValue));
        SELECT @shredColumn = f.ColumnName, @shredTable = t.TableName
        FROM audit.ShredField AS f
        JOIN audit.ShredTable AS t ON t.TableId = f.TableId AND t.Status = 'Table'
        WHERE f.SourceKey = @SourceKey AND f.Element = LTRIM(RTRIM(@Field)) AND f.Status = 'Column'
          AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = OBJECT_ID(N'shred.' + QUOTENAME(t.TableName)) AND c.name = f.ColumnName);

        IF @shredColumn IS NULL
            SET @where += N' AND 1 = 0';     -- no such element in that source: nothing matches
        ELSE IF RIGHT(@fv, 1) = N'*'
        BEGIN
            SET @pField = REPLACE(REPLACE(REPLACE(REPLACE(LEFT(@fv, LEN(@fv) - 1), N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') + N'%';
            SET @where += N' AND EXISTS (SELECT 1 FROM shred.' + QUOTENAME(@shredTable) + N' AS x WHERE x.CreatedUtc = a.CreatedUtc AND x.RecordId = a.RecordId AND x.'
                        + QUOTENAME(@shredColumn) + N' LIKE @pField ESCAPE N''\'')';
        END
        ELSE
        BEGIN
            SET @pField = @fv;
            SET @where += N' AND EXISTS (SELECT 1 FROM shred.' + QUOTENAME(@shredTable) + N' AS x WHERE x.CreatedUtc = a.CreatedUtc AND x.RecordId = a.RecordId AND x.'
                        + QUOTENAME(@shredColumn) + N' = @pField)';
        END;
    END;

    DECLARE @sql NVARCHAR(MAX) = N'
SELECT a.CreatedUtc, a.RecordId, a.SourceKey, a.RecordType, a.Operation, a.Service, a.UserId, a.UserType, a.ItemName, a.Location,
       a.ObjectId, a.ClientIp, a.ResultStatus'
     + CASE WHEN @IncludeRaw = 1 THEN N', CAST(DECOMPRESS(a.AuditDataGz) AS NVARCHAR(MAX)) AS AuditData' ELSE N', CAST(NULL AS NVARCHAR(MAX)) AS AuditData' END + N'
FROM audit.AuditRecord AS a
WHERE ' + @where + N'
ORDER BY a.CreatedUtc DESC, a.RecordId DESC
OFFSET (@Page - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY
OPTION (RECOMPILE);

SELECT COUNT(*) AS Matches, @CountCap AS CountCap, @FromUtc AS FromUtc, @ToUtc AS ToUtc
FROM (SELECT TOP (@CountCap + 1) 1 AS One FROM audit.AuditRecord AS a WHERE ' + @where + N') AS c
OPTION (RECOMPILE);';

    EXEC sys.sp_executesql @sql,
        N'@FromUtc DATETIME2(0), @ToUtc DATETIME2(0), @SourceKey VARCHAR(32), @RecordId VARCHAR(64), @pOperation NVARCHAR(300),
          @pUserId NVARCHAR(1100), @pItemName NVARCHAR(900), @pLocation NVARCHAR(1100), @pClientIp NVARCHAR(300), @pObject NVARCHAR(900),
          @pField NVARCHAR(900), @Page INT, @PageSize INT, @CountCap INT',
        @FromUtc, @ToUtc, @SourceKey, @RecordId, @pOperation, @pUserId, @pItemName, @pLocation, @pClientIp, @pObject,
        @pField, @Page, @PageSize, @CountCap;
END;
GO

/* One record with its raw JSON. Past the retention boundary it is not returned, purged yet or not. */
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
    WHERE a.RecordId = @RecordId AND a.CreatedUtc >= @cutoff;
END;
GO

/* The operations a source holds, for the search form's list: read from the index, not the records. */
CREATE OR ALTER PROCEDURE app.usp_ListOperations
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SELECT a.SourceKey, a.Operation, COUNT_BIG(*) AS Records
    FROM audit.AuditRecord AS a
    WHERE a.Operation IS NOT NULL
    GROUP BY a.SourceKey, a.Operation
    ORDER BY a.SourceKey, a.Operation;
END;
GO

/* Records held by source and day (UTC), for Admin > Health. */
CREATE OR ALTER PROCEDURE app.usp_RecordCounts
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SELECT a.SourceKey, COUNT_BIG(*) AS Records, MIN(a.CreatedUtc) AS OldestUtc, MAX(a.CreatedUtc) AS NewestUtc
    FROM audit.AuditRecord AS a
    GROUP BY a.SourceKey;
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
GRANT EXECUTE ON app.usp_RecordCounts       TO AuditSearchWebApp;
GRANT EXECUTE ON audit.SettingInt           TO AuditSearchWebApp;
GRANT EXECUTE ON audit.ReportingTimeZone    TO AuditSearchWebApp;
GRANT EXECUTE ON audit.RetentionCutoffUtc   TO AuditSearchWebApp;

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
GRANT SELECT ON audit.ShredTable TO AuditSearchWebApp;           -- the list of shredded tables
GRANT SELECT ON audit.ShredField TO AuditSearchWebApp;           -- the list of elements; the shredded tables themselves are not granted
GO
