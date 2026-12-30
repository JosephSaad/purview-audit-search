/*
    Purview Audit Search - schema
    ------------------------------------------------------------------------
    Idempotent: creates what is missing, adds what a newer version needs, never
    drops data. Install-AuditSearch.ps1 runs it on every install and upgrade,
    and Invoke-AuditSearchLoad.ps1 runs it at every start.

    What it holds:

      audit.Source           what is collected: one row per source, each one audit search filter
      audit.ExclusionRule    what is left out of a source as not relevant (system accounts)
      audit.Load             one row per load of one source: its range, and what the merge did
      audit.LoadWindow       the engine's state for the load in progress (resume reads this)
      audit.LoadStage        the landing heap for the load in progress
      audit.LoadExclusion    what each merge left out, by reason
      audit.SearchSubmission the audit searches submitted, kept two days: the 24-hour budget
      audit.AuditRecord      the records: one row per RecordId, raw JSON gzip-compressed
      audit.PipelineSetting  settings, one row each; audit.SettingInt / audit.ReportingTimeZone read them
      audit.PipelineRun      one row per pipeline run, audit.PipelineRunStep one per step
      audit.PurgeRun         one row per retention purge: how far it got, and how it ended
      audit.PurgeUnfinished  one row per source while a purge has deleted records and not yet all their field rows

    Design decisions:

      * A record is its RecordId. audit.AuditRecord has a unique index on it, so
        no path can store a record twice: the merge skips what is there, and the
        index refuses what a defect would add.
      * Rowstore, clustered on (CreatedUtc, RecordId). Searches seek a date range
        and the purge deletes from the old end of the same key. Beside it, a
        nonclustered columnstore of the searched columns (not the JSON): a search
        that has to read every record in its range ("contains", a kind of
        activity, the counts and facets) reads a few columns, compressed, in
        batch mode, instead of every row whole. At millions of records that is
        the difference between seconds and a timeout.
      * Retention is by the record's own time (CreatedUtc), in UTC. One function,
        audit.RetentionCutoffUtc(), gives the boundary to the merge, the purge
        and the search, so a record past it is never loaded, kept or shown.
      * Raw JSON is stored as gzip of UTF-16LE, which is what COMPRESS() makes:
        CAST(DECOMPRESS(AuditDataGz) AS NVARCHAR(MAX)) reads it back unchanged.

    Requires SQL Server 2017 or later, compatibility level 130 or higher.
*/
SET NOCOUNT ON;

IF SCHEMA_ID(N'audit') IS NULL
    EXEC (N'CREATE SCHEMA audit AUTHORIZATION dbo;');
GO

/* ---- Settings ----------------------------------------------------------- */

IF OBJECT_ID(N'audit.PipelineSetting', N'U') IS NULL
    CREATE TABLE audit.PipelineSetting
    (
        Name       SYSNAME         NOT NULL CONSTRAINT PK_PipelineSetting PRIMARY KEY,
        Value      NVARCHAR(400)   NULL,
        UpdatedUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_PipelineSetting_Updated DEFAULT (SYSUTCDATETIME()),
        UpdatedBy  NVARCHAR(256)   NOT NULL CONSTRAINT DF_PipelineSetting_By DEFAULT (SUSER_SNAME())
    );
GO

/* A whole-number setting, or the default when it is missing or not a number. */
CREATE OR ALTER FUNCTION audit.SettingInt (@Name SYSNAME, @Default INT)
RETURNS INT
AS
BEGIN
    RETURN COALESCE((SELECT TRY_CONVERT(INT, Value) FROM audit.PipelineSetting WHERE Name = @Name), @Default);
END;
GO

/* The zone the site shows times in. Storage, ordering and retention are UTC. */
CREATE OR ALTER FUNCTION audit.ReportingTimeZone ()
RETURNS SYSNAME
AS
BEGIN
    RETURN COALESCE((SELECT Value FROM audit.PipelineSetting WHERE Name = N'ReportingTimeZone'), N'UTC');
END;
GO

/*  1 for an index of the record table that an administrator dropped on purpose (audit.usp_SetRecordIndex,
    tools/Set-AuditSearchIndexes.ps1). The setting RecordIndexesLeftOut lists them, comma-separated, and
    nothing in this script builds one that is listed: an index is put back only by the same procedure. Not
    set, which is every database until someone drops one: every index is built as before. */
CREATE OR ALTER FUNCTION audit.RecordIndexLeftOut (@IndexName SYSNAME)
RETURNS BIT
AS
BEGIN
    RETURN CASE WHEN EXISTS (SELECT 1 FROM audit.PipelineSetting AS p
                             CROSS APPLY STRING_SPLIT(p.Value, N',') AS k
                             WHERE p.Name = N'RecordIndexesLeftOut' AND LTRIM(RTRIM(k.value)) = @IndexName) THEN 1 ELSE 0 END;
END;
GO

/*  The retention boundary: a record created before it is not loaded, not kept
    and not shown. RetentionDays is 180 unless set, which is as long as Purview
    itself keeps these records; a value outside 1 to 180 is read as 180
    (nothing older can be loaded anyway, and 0 would empty the table). */
CREATE OR ALTER FUNCTION audit.RetentionCutoffUtc ()
RETURNS DATETIME2(0)
AS
BEGIN
    DECLARE @days INT = audit.SettingInt(N'RetentionDays', 180);
    IF @days < 1 OR @days > 180 SET @days = 180;
    RETURN DATEADD(DAY, -@days, SYSUTCDATETIME());
END;
GO

/* ---- Sources and relevance ---------------------------------------------- */

/*  One row per source. A source is one audit search filter: services (the
    record's Workload), record types, operations, comma-separated, any of them
    empty but not all. RequiredService is checked exactly at the merge, because
    a service filter is not an equality test: the SharePoint source keeps only
    records whose service is SharePoint (both share the record type
    SharePointFileOperation). That alone does not keep OneDrive out: Microsoft
    files some activity on personal sites under the service SharePoint, so the
    source also leaves out records on a personal site (ExcludePersonalSites,
    below). */
IF OBJECT_ID(N'audit.Source', N'U') IS NULL
    CREATE TABLE audit.Source
    (
        SourceKey       VARCHAR(32)     NOT NULL CONSTRAINT PK_Source PRIMARY KEY,
        DisplayName     NVARCHAR(100)   NOT NULL,
        Services        NVARCHAR(400)   NULL,
        RecordTypes     NVARCHAR(2000)  NULL,
        Operations      NVARCHAR(2000)  NULL,
        RequiredService VARCHAR(128)    NULL,
        Enabled         BIT             NOT NULL CONSTRAINT DF_Source_Enabled DEFAULT (1),
        SortOrder       INT             NOT NULL CONSTRAINT DF_Source_Sort DEFAULT (100),
        Note            NVARCHAR(400)   NULL,
        UpdatedUtc      DATETIME2(0)    NOT NULL CONSTRAINT DF_Source_Updated DEFAULT (SYSUTCDATETIME()),
        UpdatedBy       NVARCHAR(256)   NOT NULL CONSTRAINT DF_Source_By DEFAULT (SUSER_SNAME()),
        CONSTRAINT CK_Source_Filter CHECK (Services IS NOT NULL OR RecordTypes IS NOT NULL OR Operations IS NOT NULL)
    );
GO

/*  The sources switched on as shipped. A row is added only when its key is
    missing: a source someone changed or switched off stays as they left it.
    Four more are offered switched off, below. */
INSERT INTO audit.Source (SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, SortOrder, Note)
SELECT v.SourceKey, v.DisplayName, v.Services, v.RecordTypes, v.Operations, v.RequiredService, v.SortOrder, v.Note
FROM (VALUES
    ('SharePoint', N'SharePoint', N'SharePoint', NULL, NULL, 'SharePoint', 10,
        N'Every record whose service is SharePoint: files, sharing, lists, sites, permissions, pages. OneDrive is left out: another service, and records on personal sites.'),
    ('PowerBI', N'Power BI', NULL, N'PowerBIAudit,PowerBIDlp', NULL, NULL, 20,
        N'Power BI activity: reports viewed, exports, shares, dataset and workspace changes.'),
    ('PowerPlatform', N'Power Apps, Power Automate, Power Pages and admin', NULL,
        N'PowerAppsApp,PowerAppsPlan,PowerAppsResource,MicrosoftFlow,PowerPagesSite,PowerPlatformAdminDlp,PowerPlatformAdminEnvironment,PowerPlatformAdministratorActivity', NULL, NULL, 30,
        N'App and flow activity, Power Pages sites, and Power Platform admin actions (environments, DLP policies).'),
    ('Dataverse', N'Dataverse', NULL, N'CRM', NULL, NULL, 40,
        N'Dataverse and Dynamics 365 record activity. High volume where table auditing is on.'),
    ('CopilotStudio', N'Copilot Studio', NULL, NULL,
        N'BotCreate,BotDelete,BotDeleteCleanup,BotUpdateOperation-BotPublish,BotUpdateOperation-BotShare,BotUpdateOperation-BotNameUpdate,BotUpdateOperation-BotAuthUpdate,BotUpdateOperation-BotIconUpdate,BotAppInsightsUpdate,BotComponentCreate,BotComponentUpdate,BotComponentDelete,BotComponentCollectionCreate,BotComponentCollectionDelete',
        NULL, 50, N'Copilot Studio authoring: agents created, published, shared, changed and deleted.')
) AS v (SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, SortOrder, Note)
WHERE NOT EXISTS (SELECT 1 FROM audit.Source AS s WHERE s.SourceKey = v.SourceKey);
GO

/*  Sources offered switched off: OneDrive, Teams, Exchange and Entra ID. A row is added only when its key is
    missing AND no source already asks for that service by itself, so a source someone added by hand, under this
    key or another, stays as they made it and gets no twin. Off as added: each takes its share of the day's audit
    searches and of the disk once it is switched on (Admin > Sources, or tools/Set-AuditSearchSource.ps1 -Enable),
    and Exchange and Entra ID are large in most tenants. RequiredService keeps only the records whose own service
    is the one named. OneDrive keeps personal sites (ExcludePersonalSites stays 0): they are where its records are. */
INSERT INTO audit.Source (SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, SortOrder, Enabled, Note)
SELECT v.SourceKey, v.DisplayName, v.Services, NULL, NULL, v.RequiredService, v.SortOrder, 0, v.Note
FROM (VALUES
    ('OneDrive', N'OneDrive', N'OneDrive', 'OneDrive', 60,
        N'Off as shipped. Every record whose service is OneDrive: files, sharing and sync on personal sites. Records on a personal site that Microsoft labels SharePoint are in neither source.'),
    ('Teams', N'Microsoft Teams', N'MicrosoftTeams', 'MicrosoftTeams', 70,
        N'Off as shipped. Every record whose service is MicrosoftTeams: teams, channels, members, meetings, chats, apps.'),
    ('Exchange', N'Exchange Online', N'Exchange', 'Exchange', 80,
        N'Off as shipped. Every record whose service is Exchange: mailbox activity and admin changes. Large: read the rule for MailItemsAccessed before switching it on.'),
    ('Entra', N'Microsoft Entra ID', N'AzureActiveDirectory', 'AzureActiveDirectory', 90,
        N'Off as shipped. Every record whose service is AzureActiveDirectory: sign-ins and directory changes. Large in most tenants.')
) AS v (SourceKey, DisplayName, Services, RequiredService, SortOrder, Note)
WHERE NOT EXISTS (SELECT 1 FROM audit.Source AS s WHERE s.SourceKey = v.SourceKey)
  AND NOT EXISTS (SELECT 1 FROM audit.Source AS s WHERE s.Services = v.Services AND s.RecordTypes IS NULL AND s.Operations IS NULL);
GO

/* Skip ahead: the source's next load starts no earlier than this (tools/Set-AuditSearchSource.ps1 -StartDaysBack),
   leaving the time before it unloaded. It has no effect once the source's data reaches past it. */
IF COL_LENGTH(N'audit.Source', N'SkipToUtc') IS NULL
    ALTER TABLE audit.Source ADD SkipToUtc DATETIME2(0) NULL;
GO

/*  Leave out records on a personal (OneDrive) site: those whose site address has a host ending in
    -my.sharepoint.<something>, as https://contoso-my.sharepoint.com/personal/someone has; a record that names no
    site is judged by its item's address. The service label does not tell them apart: on a test tenant 1.4% to 2.4%
    of the records labeled SharePoint sat on personal sites. On for the SharePoint source when the column is added, which
    happens once; after that it is as an administrator leaves it (Admin > Sources, or
    tools/Set-AuditSearchSource.ps1 -PersonalSites Exclude). Records already held stay until they age out, or until
    audit.usp_RemoveLeftOutRecords removes them. */
IF COL_LENGTH(N'audit.Source', N'ExcludePersonalSites') IS NULL
BEGIN
    /* Both or neither: a column added without its first value would leave SharePoint keeping them for good. */
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
        ALTER TABLE audit.Source ADD ExcludePersonalSites BIT NOT NULL CONSTRAINT DF_Source_ExcludePersonalSites DEFAULT (0);
        EXEC (N'UPDATE audit.Source SET ExcludePersonalSites = 1 WHERE SourceKey = ''SharePoint'' AND RequiredService = ''SharePoint'';');
    COMMIT;
    SET XACT_ABORT OFF;
END;
GO

/* A source key names its shredded tables (shred.<key>, shred.<key>__<list>): a letter, then letters, digits and single
   underscores, as tools/Set-AuditSearchSource.ps1 and the merge also require. Added where it is missing; a row that
   breaks it makes this fail with the constraint's name, before any load downloads what it could not merge. */
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE parent_object_id = OBJECT_ID(N'audit.Source') AND name = N'CK_Source_Key')
    ALTER TABLE audit.Source ADD CONSTRAINT CK_Source_Key
        CHECK (SourceKey COLLATE Latin1_General_100_BIN2 LIKE '[A-Za-z]%'
               AND SourceKey COLLATE Latin1_General_100_BIN2 NOT LIKE '%[^A-Za-z0-9_]%'
               AND CHARINDEX('__', SourceKey) = 0);
GO

/*  A source's own retention, in days: NULL keeps its records as long as the setting RetentionDays says, which is
    every source as installed. A source can be kept shorter than the setting, never longer: RetentionDays stays the
    outer boundary that the load, the search and the whole-day purge go by, and a value above it is read as the
    setting. The purge deletes each source's records past its own boundary (audit.SourceRetentionCutoffUtc). */
IF COL_LENGTH(N'audit.Source', N'RetentionDays') IS NULL
    ALTER TABLE audit.Source ADD RetentionDays INT NULL CONSTRAINT CK_Source_Retention CHECK (RetentionDays IS NULL OR RetentionDays BETWEEN 1 AND 180);
GO

/* The days a source's records are kept: its own RetentionDays where that is set and no more than the setting,
   else the setting. A key that is no source gets the setting. */
CREATE OR ALTER FUNCTION audit.SourceRetentionDays (@SourceKey VARCHAR(32))
RETURNS INT
AS
BEGIN
    DECLARE @days INT = audit.SettingInt(N'RetentionDays', 180);
    IF @days < 1 OR @days > 180 SET @days = 180;
    DECLARE @own INT = (SELECT RetentionDays FROM audit.Source WHERE SourceKey = @SourceKey);
    RETURN CASE WHEN @own >= 1 AND @own < @days THEN @own ELSE @days END;
END;
GO

/* A source's retention boundary: never earlier than audit.RetentionCutoffUtc(). */
CREATE OR ALTER FUNCTION audit.SourceRetentionCutoffUtc (@SourceKey VARCHAR(32))
RETURNS DATETIME2(0)
AS
BEGIN
    RETURN DATEADD(DAY, -audit.SourceRetentionDays(@SourceKey), SYSUTCDATETIME());
END;
GO

/*  Records filed under the source that asks for them by name.
    A source made of activity names alone (Operations, with no service and no record type: Copilot Studio as
    shipped) asks for records that another source's search brings too: Copilot Studio's arrive among Power
    Platform's record types. A record is its RecordId and is held once, by the load that met it first, so the
    Copilot Studio source stayed empty while its records sat under Power Platform.

    The setting SourcesFiledByOperation names such sources, comma-separated (N'CopilotStudio'). While a source
    named there is switched on, the merge of any other source's load files the new records whose activity is
    on that source's list under that source: its SourceKey, its field tables, its counts. Whichever load meets
    a record first, it is held once and under the source that names its activity. An activity on two such
    sources' lists goes to the first by key. Not set, which is every database until someone sets it: nothing is
    filed elsewhere, and the merge asks no more than whether the setting is there. Records already held are
    moved only by audit.usp_RefileRecordsByOperation. */
CREATE OR ALTER FUNCTION audit.SourceOperationClaim ()
RETURNS TABLE
AS
RETURN
    SELECT o.Operation, MIN(s.SourceKey) AS SourceKey
    FROM audit.PipelineSetting AS p
    CROSS APPLY STRING_SPLIT(p.Value, N',') AS k
    JOIN audit.Source AS s ON s.SourceKey = LTRIM(RTRIM(k.value)) AND s.Enabled = 1
                          AND s.Services IS NULL AND s.RecordTypes IS NULL AND s.Operations IS NOT NULL
    CROSS APPLY (SELECT DISTINCT CAST(LTRIM(RTRIM(x.value)) AS VARCHAR(128)) AS Operation
                 FROM STRING_SPLIT(s.Operations, N',') AS x
                 WHERE LTRIM(RTRIM(x.value)) <> N'') AS o
    WHERE p.Name = N'SourcesFiledByOperation'
    GROUP BY o.Operation;
GO

/*  What is left out as not relevant. A rule names a field and one value,
    matched exactly (case as the database collates). SourceKey NULL applies it
    to every source. The merge counts what each rule left out
    (audit.LoadExclusion). A rule changes what is loaded from then on: records
    already stored stay until they age out. */
IF OBJECT_ID(N'audit.ExclusionRule', N'U') IS NULL
    CREATE TABLE audit.ExclusionRule
    (
        RuleId      INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ExclusionRule PRIMARY KEY,
        SourceKey   VARCHAR(32)     NULL,
        Field       VARCHAR(16)     NOT NULL CONSTRAINT CK_ExclusionRule_Field CHECK (Field IN ('UserId', 'Operation', 'UserType', 'RecordType')),
        MatchValue  NVARCHAR(512)   NOT NULL,
        Enabled     BIT             NOT NULL CONSTRAINT DF_ExclusionRule_Enabled DEFAULT (1),
        Note        NVARCHAR(400)   NULL,
        UpdatedUtc  DATETIME2(0)    NOT NULL CONSTRAINT DF_ExclusionRule_Updated DEFAULT (SYSUTCDATETIME()),
        UpdatedBy   NVARCHAR(256)   NOT NULL CONSTRAINT DF_ExclusionRule_By DEFAULT (SUSER_SNAME())
    );
GO

/* The rules as shipped, added once: a mark records it, so a rule an administrator deleted is not put back. */
IF NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'ExclusionRulesSeededUtc')
BEGIN
    INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Note)
    VALUES ('SharePoint', 'UserId', N'app@sharepoint', N'SharePoint''s own app-only account: background jobs, not a person.'),
           ('SharePoint', 'UserId', N'SHAREPOINT\system', N'SharePoint''s system account: timer jobs and maintenance.');
    INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'ExclusionRulesSeededUtc', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126));
END;
GO

/*  Activities that are mostly noise, offered as rules that are OFF: an administrator who does not want them
    switches a rule on (Admin > Sources). Microsoft's search cannot leave an activity out, so a rule saves merge
    time and storage, not download time. Added once, under a mark of their own, and only where no rule for the
    same activity is there already. Measured on a busy tenant: the SharePoint ones were about 12% of its records,
    ApiEndpointCallEvent 87% of Power Platform's. */
IF NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'NoiseRulesSeededUtc')
BEGIN
    INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note)
    SELECT v.SourceKey, 'Operation', v.MatchValue, 0, v.Note
    FROM (VALUES
        ('SharePoint', N'PagePrefetched', N'Off as shipped. A page the browser fetched ahead of the reader, not one somebody opened.'),
        ('SharePoint', N'FileAccessedExtended', N'Off as shipped. The same person reading the same file again within hours; FileAccessed records the first.'),
        ('SharePoint', N'FileModifiedExtended', N'Off as shipped. The same person changing the same file again within hours; FileModified records the first.'),
        ('SharePoint', N'PageViewedExtended', N'Off as shipped. The same person viewing the same page again within hours; PageViewed records the first.'),
        ('SharePoint', N'PreAuthTokenUsedExtended', N'Off as shipped. Repeated use of a pre-authenticated link by the same person.'),
        ('PowerPlatform', N'ApiEndpointCallEvent', N'Off as shipped. One record for each web call a connector makes: very many, and none names what a person did.')
    ) AS v (SourceKey, MatchValue, Note)
    WHERE EXISTS (SELECT 1 FROM audit.Source AS s WHERE s.SourceKey = v.SourceKey)
      AND NOT EXISTS (SELECT 1 FROM audit.ExclusionRule AS r WHERE r.Field = 'Operation' AND r.MatchValue = v.MatchValue AND (r.SourceKey IS NULL OR r.SourceKey = v.SourceKey));
    INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'NoiseRulesSeededUtc', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126));
END;
GO

/*  Exchange's mail-read activity, offered as a rule that is OFF, as the noise rules above are. MailItemsAccessed is
    written each time a mail item is read or synchronized: on one small tenant it was 120,528 of about 142,000
    Exchange records in 180 days (85%). It is also the record an investigation of a broken-into mailbox reads to
    say which mail was seen, so leaving it out is the customer's call, not the product's. Added once, under a mark
    of its own, for the Exchange source that asks for the service Exchange, and only where no rule for the activity
    is there already. The mark is set when that source is there, so a database whose Exchange source arrives
    later is still offered the rule; after that a rule an administrator deleted is not put back. */
IF NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'ExchangeRulesSeededUtc')
   AND EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = 'Exchange' AND Services = N'Exchange')
BEGIN
    INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note)
    SELECT s.SourceKey, 'Operation', N'MailItemsAccessed', 0,
           N'Off as shipped. Mail read or synchronized: about 85% of Exchange records where measured. Switch on to leave it out; leave off where mailbox investigations need it.'
    FROM audit.Source AS s
    WHERE s.SourceKey = 'Exchange' AND s.Services = N'Exchange'
      AND NOT EXISTS (SELECT 1 FROM audit.ExclusionRule AS r WHERE r.Field = 'Operation' AND r.MatchValue = N'MailItemsAccessed' AND (r.SourceKey IS NULL OR r.SourceKey = s.SourceKey));
    INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'ExchangeRulesSeededUtc', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126));
END;
GO

/*  Teams' noisy activities, offered as rules that are OFF, as the Exchange rule above is. Measured on one small
    tenant over 180 days (7,563 Teams records): a session starting 24.1%, messages listed through the API 23.8%,
    read receipts 16.6%, reactions 6.6%, a message read through the API 1.9%. MessagesListed and MessageRead are
    also the record of an app reading chats in bulk, so leaving them out is the customer's call. Added once,
    under a mark of their own, for the Teams source that asks for the service MicrosoftTeams, and only where no
    rule for the activity is there already. The mark is set when that source is there, so a database whose
    Teams source arrives later is still offered them; after that a rule an administrator deleted is not put back. */
IF NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'TeamsRulesSeededUtc')
   AND EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = 'Teams' AND Services = N'MicrosoftTeams')
BEGIN
    INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note)
    SELECT s.SourceKey, 'Operation', v.MatchValue, 0, v.Note
    FROM audit.Source AS s
    CROSS JOIN (VALUES
        (N'TeamsSessionStarted',        N'Off as shipped. A Teams session starting: 24.1% of Teams records where measured. Switch on to leave it out.'),
        (N'MessagesListed',             N'Off as shipped. Messages listed through the API by an app or an administrator: 23.8% of Teams records where measured. Also the record of an app reading chats in bulk: leave off where that matters.'),
        (N'MessageReadReceiptReceived', N'Off as shipped. Read receipts: 16.6% of Teams records where measured. Switch on to leave them out.'),
        (N'ReactedToMessage',           N'Off as shipped. Reactions to messages: 6.6% of Teams records where measured. Switch on to leave them out.'),
        (N'MessageRead',                N'Off as shipped. A message read through the API: 1.9% of Teams records where measured. Also the record of an app reading chats: leave off where that matters.')
    ) AS v (MatchValue, Note)
    WHERE s.SourceKey = 'Teams' AND s.Services = N'MicrosoftTeams'
      AND NOT EXISTS (SELECT 1 FROM audit.ExclusionRule AS r WHERE r.Field = 'Operation' AND r.MatchValue = v.MatchValue AND (r.SourceKey IS NULL OR r.SourceKey = s.SourceKey));
    INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'TeamsRulesSeededUtc', CONVERT(NVARCHAR(30), SYSUTCDATETIME(), 126));
END;
GO

/* ---- Loads -------------------------------------------------------------- */

/*  One row per load of one source. Loads run one at a time: the window and
    stage tables below belong to the single load that is not merged yet. */
IF OBJECT_ID(N'audit.Load', N'U') IS NULL
    CREATE TABLE audit.Load
    (
        LoadId              INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Load PRIMARY KEY,
        SourceKey           VARCHAR(32)     NOT NULL,
        RangeStartUtc       DATETIME2(0)    NOT NULL,
        RangeEndUtc         DATETIME2(0)    NOT NULL,
        Filter              NVARCHAR(4000)  NOT NULL,   -- the source's filter as this load asked it
        StartedUtc          DATETIME2(0)    NOT NULL CONSTRAINT DF_Load_Started DEFAULT (SYSUTCDATETIME()),
        DownloadedUtc       DATETIME2(0)    NULL,       -- every window Loaded; ready to merge
        MergedUtc           DATETIME2(0)    NULL,
        RowsStaged          BIGINT          NULL,       -- final-attempt rows, one per RecordId
        RowsAdded           BIGINT          NULL,       -- new to audit.AuditRecord
        RowsAlreadyLoaded   BIGINT          NULL,       -- in the lookback, already there
        RowsExcluded        BIGINT          NULL,       -- left out: another service, or an exclusion rule
        RowsExpired         BIGINT          NULL,       -- older than the retention boundary at the merge
        Searches            INT             NULL,
        SearchesResubmitted INT             NULL,
        CONSTRAINT CK_Load_Range CHECK (RangeEndUtc > RangeStartUtc)
    );
GO
/* The record types a load searches each on its own (its lanes), comma-separated; NULL: one search covers them all. */
IF COL_LENGTH(N'audit.Load', N'Lanes') IS NULL
    ALTER TABLE audit.Load ADD Lanes NVARCHAR(4000) NULL;
GO
/* The merge's step as the loader last heard it, for Admin > Health: written by the loader on a connection of its
   own, as the merge's own writes are not seen until it commits. */
IF COL_LENGTH(N'audit.Load', N'MergeStartedUtc') IS NULL
    ALTER TABLE audit.Load ADD MergeStartedUtc DATETIME2(0) NULL, MergeStep NVARCHAR(400) NULL, MergeStepUtc DATETIME2(0) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.Load') AND name = N'IX_Load_Source')
    CREATE INDEX IX_Load_Source ON audit.Load (SourceKey, RangeEndUtc) INCLUDE (MergedUtc);
GO

/* The engine's durable state: one row per time window of the load in progress. */
IF OBJECT_ID(N'audit.LoadWindow', N'U') IS NULL
    CREATE TABLE audit.LoadWindow
    (
        WindowId        BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_LoadWindow PRIMARY KEY CLUSTERED,
        ParentWindowId  BIGINT          NULL,       -- set when a window was split
        StartUtc        DATETIME2(0)    NOT NULL,
        EndUtc          DATETIME2(0)    NOT NULL,
        Status          VARCHAR(16)     NOT NULL,   -- Pending|Submitted|Ready|Downloading|Loaded|Split|Failed
        QueryId         VARCHAR(64)     NULL,       -- Graph auditLogQuery id
        Attempts        INT             NOT NULL CONSTRAINT DF_LoadWindow_Attempts    DEFAULT (0),
        Submissions     INT             NOT NULL CONSTRAINT DF_LoadWindow_Submissions DEFAULT (0),
        ApproxRecords   BIGINT          NULL,
        RowsLoaded      BIGINT          NULL,
        SubmittedUtc    DATETIME2(0)    NULL,
        CompletedUtc    DATETIME2(0)    NULL,
        LastError       NVARCHAR(2000)  NULL,
        CreatedUtc      DATETIME2(0)    NOT NULL CONSTRAINT DF_LoadWindow_Created DEFAULT (SYSUTCDATETIME()),
        UpdatedUtc      DATETIME2(0)    NOT NULL CONSTRAINT DF_LoadWindow_Updated DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT CK_LoadWindow_Range CHECK (EndUtc > StartUtc)
    );
GO
/* The record type the window searches, when its load searches each type on its own (audit.Load.Lanes). */
IF COL_LENGTH(N'audit.LoadWindow', N'Lane') IS NULL
    ALTER TABLE audit.LoadWindow ADD Lane VARCHAR(128) NULL;
GO

/*  Landing table. A HEAP on purpose: SqlBulkCopy with TABLOCK takes
    bulk-update (BU) locks on a heap, so several writers load it concurrently
    with minimal logging. Every row carries (WindowId, Attempt); the merge keeps
    only each Loaded window's final attempt, so a download that was interrupted
    and done again never double-counts.

    Column lengths must match RowSchema.MaxLength in AuditSearchEngine.cs. */
IF OBJECT_ID(N'audit.LoadStage', N'U') IS NULL
    CREATE TABLE audit.LoadStage
    (
        WindowId            BIGINT          NOT NULL,
        Attempt             INT             NOT NULL,
        RecordId            VARCHAR(64)     NOT NULL,
        CreatedDateTime     DATETIME2(7)    NOT NULL,
        RecordType          VARCHAR(128)    NULL,
        Operation           VARCHAR(128)    NULL,
        OrganizationId      VARCHAR(64)     NULL,
        UserType            VARCHAR(64)     NULL,
        UserId              NVARCHAR(512)   NULL,
        UserPrincipalName   NVARCHAR(512)   NULL,
        Service             VARCHAR(128)    NULL,
        ObjectId            NVARCHAR(4000)  NULL,
        ClientIp            VARCHAR(128)    NULL,
        AdministrativeUnits NVARCHAR(4000)  NULL,
        AuditDataGz         VARBINARY(MAX)  NULL,
        LoadedUtc           DATETIME2(0)    NOT NULL CONSTRAINT DF_LoadStage_Loaded DEFAULT (SYSUTCDATETIME())
    );
GO

/* The fields the engine counted in a window's records as it downloaded them (FieldWalk in AuditSearchEngine.cs):
   the rows audit.usp_DiscoverShredField's own walk of those records would count. The procedure reads them, and
   does not walk the records, for a window whose FieldsAttempt is the attempt the merge keeps and whose FieldsDepth
   is the depth it walks to. Emptied with audit.LoadStage. */
IF OBJECT_ID(N'audit.LoadFieldPath', N'U') IS NULL
    CREATE TABLE audit.LoadFieldPath
    (
        WindowId BIGINT         NOT NULL,
        Attempt  INT            NOT NULL,
        TList    NVARCHAR(2000) COLLATE Latin1_General_100_BIN2 NOT NULL,
        TEl      NVARCHAR(1000) NOT NULL,
        Path     NVARCHAR(1000) COLLATE Latin1_General_100_BIN2 NOT NULL,
        El       NVARCHAR(1000) NOT NULL,
        Kind     CHAR(1)        NOT NULL,
        Times    BIGINT         NOT NULL
    );
GO
IF COL_LENGTH(N'audit.LoadWindow', N'FieldsAttempt') IS NULL
    ALTER TABLE audit.LoadWindow ADD FieldsAttempt INT NULL, FieldsDepth INT NULL;
GO
/* The attempt of the window whose records are in the record table, and when: set by the merge, which takes the
   windows that have landed in rounds while the load still downloads, and the rest when it ends. */
IF COL_LENGTH(N'audit.LoadWindow', N'MergedAttempt') IS NULL
    ALTER TABLE audit.LoadWindow ADD MergedAttempt INT NULL, MergedUtc DATETIME2(0) NULL;
GO

/* What audit.fnShredAuditRecord would read from the record's JSON, read by the engine as it downloads
   (FieldExtractor in AuditSearchEngine.cs), so the merge does not decompress and parse every record for it.
   Extracted = 1: the seven values are the function's. NULL: the engine left the record to the function. */
IF COL_LENGTH(N'audit.LoadStage', N'Extracted') IS NULL
    ALTER TABLE audit.LoadStage ADD
        JsonService  NVARCHAR(128)  NULL,
        JsonUserId   NVARCHAR(512)  NULL,
        JsonClientIp NVARCHAR(128)  NULL,
        JsonObjectId NVARCHAR(4000) NULL,
        ItemName     NVARCHAR(400)  NULL,
        Location     NVARCHAR(1000) NULL,
        ResultStatus NVARCHAR(64)   NULL,
        Extracted    BIT            NULL;
GO

/* The windows of the load in progress whose records were already looked through for new fields
   (audit.usp_DiscoverShredField), by the attempt that was: the loader scans each window as it lands, during the
   download, and the merge scans only what is left. Emptied with audit.LoadStage. */
IF OBJECT_ID(N'audit.LoadFieldScan', N'U') IS NULL
    CREATE TABLE audit.LoadFieldScan
    (
        WindowId   BIGINT       NOT NULL,
        Attempt    INT          NOT NULL,
        ScannedUtc DATETIME2(0) NOT NULL CONSTRAINT DF_LoadFieldScan_Scanned DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_LoadFieldScan PRIMARY KEY (WindowId, Attempt)
    );
GO

IF OBJECT_ID(N'audit.LoadExclusion', N'U') IS NULL
    CREATE TABLE audit.LoadExclusion
    (
        LoadId   INT             NOT NULL,
        Reason   NVARCHAR(200)   NOT NULL,   -- 'Service: OneDrive' | 'Rule 3: UserId = app@sharepoint'
        Records  BIGINT          NOT NULL,
        CONSTRAINT PK_LoadExclusion PRIMARY KEY (LoadId, Reason)
    );
GO

/*  The searches each merged load submitted. A merge empties the load's
    windows, and the engine counts its 24-hour budget from them: these rows
    carry the count from one source's load to the next. Kept two days. */
IF OBJECT_ID(N'audit.SearchSubmission', N'U') IS NULL
    CREATE TABLE audit.SearchSubmission
    (
        SubmissionId BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_SearchSubmission PRIMARY KEY,
        SubmittedUtc DATETIME2(0)    NOT NULL,
        LoadId       INT             NOT NULL,
        SourceKey    VARCHAR(32)     NOT NULL
    );
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.SearchSubmission') AND name = N'IX_SearchSubmission_When')
    CREATE INDEX IX_SearchSubmission_When ON audit.SearchSubmission (SubmittedUtc);
GO

/* ---- The records -------------------------------------------------------- */

/*  One row per audit record. The first block is what Microsoft Graph returns
    beside the record; ItemName, Location and ResultStatus are read out of the
    record's JSON by audit.fnShredAuditRecord so they can be searched; and
    AuditDataGz is the record itself, whole. */
IF OBJECT_ID(N'audit.AuditRecord', N'U') IS NULL
    CREATE TABLE audit.AuditRecord
    (
        CreatedUtc          DATETIME2(7)    NOT NULL,
        RecordId            VARCHAR(64)     NOT NULL,
        SourceKey           VARCHAR(32)     NOT NULL,
        RecordType          VARCHAR(128)    NULL,
        Operation           VARCHAR(128)    NULL,
        Service             VARCHAR(128)    NULL,
        OrganizationId      VARCHAR(64)     NULL,
        UserType            VARCHAR(64)     NULL,
        UserId              NVARCHAR(512)   NULL,
        UserPrincipalName   NVARCHAR(512)   NULL,
        ObjectId            NVARCHAR(4000)  NULL,
        ClientIp            VARCHAR(128)    NULL,
        AdministrativeUnits NVARCHAR(4000)  NULL,
        ItemName            NVARCHAR(400)   NULL,   -- the file, report, dataset, app or flow named in the record
        Location            NVARCHAR(1000)  NULL,   -- the site, workspace or environment it is in
        ResultStatus        NVARCHAR(64)    NULL,
        AuditDataGz         VARBINARY(MAX)  NULL,   -- CAST(DECOMPRESS(AuditDataGz) AS NVARCHAR(MAX))
        LoadId              INT             NOT NULL,
        LoadedUtc           DATETIME2(0)    NOT NULL CONSTRAINT DF_AuditRecord_Loaded DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_AuditRecord PRIMARY KEY CLUSTERED (CreatedUtc, RecordId) WITH (DATA_COMPRESSION = PAGE)
    );
GO

/* No record twice, whatever loads it. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'UX_AuditRecord_RecordId')
    CREATE UNIQUE INDEX UX_AuditRecord_RecordId ON audit.AuditRecord (RecordId) WITH (DATA_COMPRESSION = PAGE);
GO
/* What people search by. Each ends in CreatedUtc, so a filter and a date range are one seek. Each is also written
   by every merge, and on a busy installation some are hardly read: one an administrator dropped
   (audit.usp_SetRecordIndex) is left out here, and by every later run of this script. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_User')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_User') = 0
    CREATE INDEX IX_AuditRecord_User ON audit.AuditRecord (UserId, CreatedUtc) WITH (DATA_COMPRESSION = PAGE);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Operation')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_Operation') = 0
    CREATE INDEX IX_AuditRecord_Operation ON audit.AuditRecord (Operation, CreatedUtc) INCLUDE (SourceKey) WITH (DATA_COMPRESSION = PAGE);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Source')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_Source') = 0
    CREATE INDEX IX_AuditRecord_Source ON audit.AuditRecord (SourceKey, CreatedUtc) WITH (DATA_COMPRESSION = PAGE);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Item')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_Item') = 0
    CREATE INDEX IX_AuditRecord_Item ON audit.AuditRecord (ItemName, CreatedUtc) WITH (DATA_COMPRESSION = PAGE);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_ClientIp')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_ClientIp') = 0
    CREATE INDEX IX_AuditRecord_ClientIp ON audit.AuditRecord (ClientIp, CreatedUtc) WITH (DATA_COMPRESSION = PAGE);
GO
/* A site and a date range are one seek, with the columns a search's first look takes carried in the index, so a
   site of a few thousand records out of hundreds of millions is answered without reading the rest (4 s through the
   columnstore on 113 million). Built once; on a large table that takes minutes, and the script says so first. On a
   table split by day it is split the same way, as an index whose key holds CreatedUtc is by default.
   Its key is the first 400 characters of the site (LocationKey, a column worked out from Location and stored only
   in the index): an index key holds 1,700 bytes at most, and a Location may be 1,000 characters, so an index on
   Location itself would fail the merge that met a very long one. The search uses it for a site of up to 400. */
IF COL_LENGTH(N'audit.AuditRecord', N'LocationKey') IS NULL
    ALTER TABLE audit.AuditRecord ADD LocationKey AS CAST(LEFT(Location, 400) AS NVARCHAR(400));
GO
IF EXISTS (SELECT 1 FROM sys.indexes AS i
           JOIN sys.index_columns AS ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal = 1
           JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
           WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = N'IX_AuditRecord_Location' AND c.name = N'Location')
    DROP INDEX IX_AuditRecord_Location ON audit.AuditRecord;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Location')
   AND audit.RecordIndexLeftOut(N'IX_AuditRecord_Location') = 0
BEGIN
    DECLARE @lrows BIGINT = (SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'audit.AuditRecord') AND p.index_id = 1);
    IF ISNULL(@lrows, 0) > 1000000
    BEGIN
        DECLARE @lm NVARCHAR(300) = CONCAT(N'Building the site index over ', FORMAT(@lrows, 'N0'), N' record(s); about 3 minutes for each 25 million.');
        RAISERROR(@lm, 0, 1) WITH NOWAIT;
    END;
    CREATE INDEX IX_AuditRecord_Location ON audit.AuditRecord (LocationKey, CreatedUtc) INCLUDE (SourceKey, Operation, UserId, Location) WITH (DATA_COMPRESSION = PAGE);
END;
GO
/* The searched columns as a columnstore, for the searches that read a whole range: see the design notes above.
   Built once; on a large table that takes minutes, and the script says so first. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'CS_AuditRecord_Search')
BEGIN
    DECLARE @rows BIGINT = (SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'audit.AuditRecord') AND p.index_id = 1);
    DECLARE @m NVARCHAR(300) = CONCAT(N'Building the search columnstore over ', FORMAT(ISNULL(@rows, 0), 'N0'), N' record(s); a large table takes a few minutes.');
    RAISERROR(@m, 0, 1) WITH NOWAIT;
    CREATE NONCLUSTERED COLUMNSTORE INDEX CS_AuditRecord_Search ON audit.AuditRecord
        (CreatedUtc, RecordId, SourceKey, RecordType, Operation, Service, UserType, UserId, ObjectId, ClientIp, ItemName, Location, ResultStatus, LoadId);
END;
GO

/*  The record table's indexes that an administrator may drop, and put back.
    ------------------------------------------------------------------------
    Every new record is written to the table and to each of its indexes. Measured over 28 days on an installation
    holding 237 million records: searches read the columnstore 253,091 times, the index on the person 111 times,
    on the site 34, on the IP address 18, and those on the activity and the item never; the five took 92 GB.
    Nothing here drops one by itself, and no install or upgrade does: audit.usp_SetRecordIndex is run by a
    database owner who has looked at audit.usp_ListRecordIndexes first. What each is for:

      IX_AuditRecord_Operation  no search needs it: a search by activity goes through the columnstore.
      IX_AuditRecord_Location   a search for one site alone; without it the search page sends that search
                                through the columnstore by itself (about 4 s where it took 1 on 113 million).
      IX_AuditRecord_User       a search by person,
      IX_AuditRecord_Item       by the start of an item's name,
      IX_AuditRecord_ClientIp   by IP address. Without one of these three the search page sends that search
                                through the columnstore, which reads the whole time range. Dropped only with
                                @Force = 1.
      The rest are needed and are never dropped here: the table's own key, the unique index on RecordId (no
      record twice), the index on the source (Health's first and last record) and the search columnstore.

    Dropping takes the table for an instant and waits up to 30 seconds for a merge or a search to let go; it
    fails, and changes nothing, if they do not. Putting an index back builds it over every record (about 3
    minutes for each 25 million, online where the edition can), split by day where the table is. */
CREATE OR ALTER FUNCTION audit.RecordIndexCatalog ()
RETURNS TABLE
AS
RETURN
    SELECT v.IndexName, v.Columns, v.CanDrop, v.Purpose
    FROM (VALUES
        (N'PK_AuditRecord',           CAST(NULL AS NVARCHAR(400)), 'No',        N'The table itself, in the order of the records'' time: every search and the purge.'),
        (N'UX_AuditRecord_RecordId',  NULL, 'No',        N'No record twice: the merge looks each new record up here.'),
        (N'IX_AuditRecord_Source',    NULL, 'No',        N'Health''s first and last record of each source.'),
        (N'CS_AuditRecord_Search',    NULL, 'No',        N'The search columnstore: every search that reads a range of records.'),
        (N'IX_AuditRecord_Operation', N'(Operation, CreatedUtc) INCLUDE (SourceKey)', 'Yes', N'No search needs it: a search by activity goes through the columnstore.'),
        (N'IX_AuditRecord_Location',  N'(LocationKey, CreatedUtc) INCLUDE (SourceKey, Operation, UserId, Location)', 'Yes', N'A search for one site alone. Without it that search goes through the columnstore: seconds, not a fraction of one.'),
        (N'IX_AuditRecord_User',      N'(UserId, CreatedUtc)',   'WithForce', N'A search by person. Without it that search goes through the columnstore and reads the whole time range: seconds, not a fraction of one.'),
        (N'IX_AuditRecord_Item',      N'(ItemName, CreatedUtc)', 'WithForce', N'A search by the start of an item''s name. Without it that search goes through the columnstore and reads the whole time range.'),
        (N'IX_AuditRecord_ClientIp',  N'(ClientIp, CreatedUtc)', 'WithForce', N'A search by IP address. Without it that search goes through the columnstore and reads the whole time range.')
    ) AS v (IndexName, Columns, CanDrop, Purpose);
GO

/* The record table's indexes: size, whether each may be dropped and what it is for, and how often it was read
   since SQL Server last started. The reads come from SQL Server's count of queries where the account may see it
   (VIEW SERVER STATE, or VIEW SERVER PERFORMANCE STATE on 2022), else from its count of rows and ranges touched
   (VIEW DATABASE STATE), else they are NULL and UseCounted says 'not visible'. An index that was dropped is
   listed with Present = 0. */
CREATE OR ALTER PROCEDURE audit.usp_ListRecordIndexes
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #use (IndexName SYSNAME COLLATE DATABASE_DEFAULT NOT NULL, Reads BIGINT NULL, Writes BIGINT NULL, LastRead DATETIME NULL);
    DECLARE @counted VARCHAR(16) = 'not visible';
    BEGIN TRY
        INSERT INTO #use (IndexName, Reads, Writes, LastRead)
        EXEC (N'SELECT i.name, ISNULL(s.user_seeks, 0) + ISNULL(s.user_scans, 0) + ISNULL(s.user_lookups, 0), ISNULL(s.user_updates, 0),
                       (SELECT MAX(v) FROM (VALUES (s.last_user_seek), (s.last_user_scan), (s.last_user_lookup)) AS x(v))
                FROM sys.indexes AS i
                LEFT JOIN sys.dm_db_index_usage_stats AS s ON s.object_id = i.object_id AND s.index_id = i.index_id AND s.database_id = DB_ID()
                WHERE i.object_id = OBJECT_ID(N''audit.AuditRecord'');');
        SET @counted = 'queries';
    END TRY
    BEGIN CATCH
        BEGIN TRY
            INSERT INTO #use (IndexName, Reads, Writes, LastRead)
            EXEC (N'SELECT i.name, ISNULL(SUM(o.range_scan_count + o.singleton_lookup_count), 0), ISNULL(SUM(o.leaf_insert_count + o.leaf_update_count + o.leaf_delete_count + o.leaf_ghost_count), 0), NULL
                    FROM sys.indexes AS i
                    LEFT JOIN sys.dm_db_index_operational_stats(DB_ID(), OBJECT_ID(N''audit.AuditRecord''), NULL, NULL) AS o ON o.object_id = i.object_id AND o.index_id = i.index_id
                    WHERE i.object_id = OBJECT_ID(N''audit.AuditRecord'')
                    GROUP BY i.name;');
            SET @counted = 'rows';
        END TRY
        BEGIN CATCH
            SET @counted = 'not visible';
        END CATCH;
    END CATCH;

    SELECT ISNULL(i.name, c.IndexName) AS IndexName, ISNULL(i.type_desc, N'') AS IndexType, ISNULL(i.is_unique, 0) AS IsUnique,
           CAST(CASE WHEN i.index_id IS NULL THEN 0 ELSE 1 END AS BIT) AS Present,
           CAST(audit.RecordIndexLeftOut(ISNULL(i.name, c.IndexName)) AS BIT) AS LeftOut,
           CAST(ISNULL(z.SizeMB, 0) AS DECIMAL(14, 1)) AS SizeMB, ISNULL(z.Records, 0) AS Records,
           ISNULL(c.CanDrop, 'No') AS CanDrop,
           ISNULL(c.Purpose, N'Not one of this application''s indexes: someone added it. It is left alone.') AS Purpose,
           @counted AS UseCounted, u.Reads, u.Writes, u.LastRead,
           (SELECT create_date FROM sys.databases WHERE name = N'tempdb') AS CountingSince
    FROM (SELECT * FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord')) AS i
    FULL JOIN audit.RecordIndexCatalog() AS c ON c.IndexName = i.name
    OUTER APPLY (SELECT SUM(a.total_pages) / 128.0 AS SizeMB, MAX(r.Records) AS Records
                 FROM sys.partitions AS p
                 JOIN sys.allocation_units AS a ON a.container_id = p.partition_id
                 CROSS APPLY (SELECT SUM(p2.rows) AS Records FROM sys.partitions AS p2 WHERE p2.object_id = i.object_id AND p2.index_id = i.index_id) AS r
                 WHERE p.object_id = i.object_id AND p.index_id = i.index_id) AS z
    LEFT JOIN #use AS u ON u.IndexName = i.name
    ORDER BY CASE WHEN i.index_id IS NULL THEN 1 ELSE 0 END, i.index_id, c.IndexName;
END;
GO

CREATE OR ALTER PROCEDURE audit.usp_SetRecordIndex
    @IndexName SYSNAME,
    @Action    VARCHAR(8),      -- Drop | Create
    @Force     BIT = 0,         -- Drop: also an index a kind of search is slow without (CanDrop = WithForce)
    @Online    BIT = NULL       -- Create: NULL builds online where the edition can (Enterprise, Developer, Azure SQL)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @columns NVARCHAR(400), @canDrop VARCHAR(16), @purpose NVARCHAR(400), @msg NVARCHAR(900), @sql NVARCHAR(MAX), @list NVARCHAR(400),
            @there BIT = CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = @IndexName) THEN 1 ELSE 0 END;
    SELECT @columns = Columns, @canDrop = CanDrop, @purpose = Purpose FROM audit.RecordIndexCatalog() WHERE IndexName = @IndexName;
    SET @Force = ISNULL(@Force, 0);

    IF @Action IS NULL OR @Action NOT IN ('Drop', 'Create')
        THROW 50160, N'Nothing was changed: @Action is Drop or Create.', 1;
    IF @canDrop IS NULL
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: ', @IndexName, N' is not an index of the record table this application makes. EXEC audit.usp_ListRecordIndexes; lists them.');
        THROW 50161, @msg, 1;
    END;
    IF @canDrop = 'No'
    BEGIN
        SET @msg = CONCAT(N'Nothing was changed: ', @IndexName, N' is needed and is not dropped or rebuilt here. ', @purpose);
        THROW 50162, @msg, 1;
    END;

    /* The names left out, without this one: the list as it will be after a Create, and before this name is added for a Drop. */
    SELECT @list = STRING_AGG(x.v, N',')
    FROM (SELECT DISTINCT LTRIM(RTRIM(k.value)) AS v
          FROM audit.PipelineSetting AS p CROSS APPLY STRING_SPLIT(p.Value, N',') AS k
          WHERE p.Name = N'RecordIndexesLeftOut' AND LTRIM(RTRIM(k.value)) NOT IN (N'', @IndexName)) AS x;

    IF @Action = 'Drop'
    BEGIN
        IF @canDrop = 'WithForce' AND @Force = 0
        BEGIN
            SET @msg = CONCAT(N'Nothing was changed: ', @IndexName, N' is what a kind of search goes by. ', @purpose, N' To drop it all the same, pass @Force = 1 (the tool: -Force), and try that search afterwards.');
            THROW 50163, @msg, 1;
        END;
        SET @list = CONCAT(@list + N',', @IndexName);
        /* The mark and the drop together: an index dropped without its mark would be built again by the next
           load, and a mark without the drop would say something untrue. */
        SET LOCK_TIMEOUT 30000;
        BEGIN TRY
            BEGIN TRANSACTION;
            MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
            USING (SELECT N'RecordIndexesLeftOut' AS Name, @list AS Value) AS s ON t.Name = s.Name
            WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
            WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
            IF @there = 1
            BEGIN
                SET @sql = N'DROP INDEX ' + QUOTENAME(@IndexName) + N' ON audit.AuditRecord;';
                EXEC sys.sp_executesql @sql;
            END;
            COMMIT TRANSACTION;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            SET LOCK_TIMEOUT -1;
            SET @msg = LEFT(CONCAT(N'Nothing was changed: ', @IndexName, N' could not be dropped. If a merge or a long search held the record table, run this again when it has ended. ', ERROR_MESSAGE()), 900);
            THROW 50164, @msg, 1;
        END CATCH;
        SET LOCK_TIMEOUT -1;
        SET @msg = CONCAT(@IndexName, CASE WHEN @there = 1 THEN N' is dropped' ELSE N' was not there' END, N' and will not be built again by an install, an upgrade or a load. To put it back: EXEC audit.usp_SetRecordIndex @IndexName = N''', @IndexName, N''', @Action = ''Create'';');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END
    ELSE
    BEGIN
        IF @there = 0
        BEGIN
            DECLARE @canOnline BIT = CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS INT) IN (3, 5, 8) THEN 1 ELSE 0 END;
            IF @Online IS NULL OR (@Online = 1 AND @canOnline = 0) SET @Online = @canOnline;
            DECLARE @rows BIGINT = ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'audit.AuditRecord') AND p.index_id = 1), 0);
            SET @msg = CONCAT(N'Building ', @IndexName, N' over ', FORMAT(@rows, 'N0'), N' record(s), ', CASE WHEN @Online = 1 THEN N'online (searches and loads go on)' ELSE N'offline (searches and loads wait)' END, N'; about 3 minutes for each 25 million.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            SET @sql = N'CREATE INDEX ' + QUOTENAME(@IndexName) + N' ON audit.AuditRecord ' + @columns + N' WITH (DATA_COMPRESSION = PAGE' + CASE WHEN @Online = 1 THEN N', ONLINE = ON' ELSE N'' END + N')'
                     + CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                                         WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay')
                            THEN N' ON psAuditDay (CreatedUtc)' ELSE N'' END + N';';
            EXEC sys.sp_executesql @sql;
        END;
        /* After the build: a build that fails leaves the mark, and the index stays left out. */
        IF @list IS NULL DELETE FROM audit.PipelineSetting WHERE Name = N'RecordIndexesLeftOut';
        ELSE UPDATE audit.PipelineSetting SET Value = @list, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME() WHERE Name = N'RecordIndexesLeftOut';
        SET @msg = CONCAT(@IndexName, CASE WHEN @there = 1 THEN N' was there already' ELSE N' is built' END, N', and is kept by installs and upgrades again.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
    SELECT @IndexName AS IndexName, @Action AS Action, audit.RecordIndexLeftOut(@IndexName) AS LeftOut;
END;
GO

/*  audit.fnShredAuditRecord - the searchable fields of one record's JSON.
    One rule, used by the merge only, so a record reads the same whenever it
    was loaded. The document is parsed once (OPENJSON ... WITH), not once a
    field. Json* columns are the record's own copies of fields Graph also
    returns beside it, for rows that arrived without them.

    The Power Platform field names are taken from Microsoft's published record
    samples and have not been checked against a live tenant: a name that is
    wrong leaves ItemName or Location empty, and the record is still stored
    whole and found by its other fields. */
CREATE OR ALTER FUNCTION audit.fnShredAuditRecord (@AuditDataGz VARBINARY(MAX))
RETURNS TABLE
AS
RETURN
SELECT
    LEFT(j.Workload, 128)   AS JsonService,
    LEFT(j.UserId, 512)     AS JsonUserId,
    LEFT(j.ClientIP, 128)   AS JsonClientIp,
    LEFT(j.ObjectId, 4000)  AS JsonObjectId,
    LEFT(COALESCE(NULLIF(j.SourceFileName, N''), NULLIF(j.ItemName, N''), NULLIF(j.ReportName, N''), NULLIF(j.DatasetName, N''),
                  NULLIF(j.DashboardName, N''), NULLIF(j.AppName, N''), NULLIF(j.FlowDisplayName, N''), NULLIF(j.BotSchemaName, N''),
                  NULLIF(j.ListTitle, N''), NULLIF(j.EntityName, N''), NULLIF(pc.ResourceName, N'')), 400)  AS ItemName,
    LEFT(COALESCE(NULLIF(j.SiteUrl, N''), NULLIF(j.WorkSpaceName, N''), NULLIF(j.EnvironmentName, N''), NULLIF(pc.EnvironmentName, N''),
                  NULLIF(j.CrmOrganizationUniqueName, N''), NULLIF(j.InstanceUrl, N'')), 1000)       AS Location,
    LEFT(j.ResultStatus, 64) AS ResultStatus
FROM (SELECT CAST(DECOMPRESS(@AuditDataGz) AS NVARCHAR(MAX)) AS Raw) AS r
CROSS APPLY (SELECT CASE WHEN ISJSON(r.Raw) = 1 THEN r.Raw END AS Doc) AS d
OUTER APPLY OPENJSON(d.Doc) WITH
(
    Workload        NVARCHAR(200)   '$.Workload',
    UserId          NVARCHAR(600)   '$.UserId',
    ClientIP        NVARCHAR(200)   '$.ClientIP',
    ObjectId        NVARCHAR(MAX)   '$.ObjectId',
    ResultStatus    NVARCHAR(200)   '$.ResultStatus',
    SiteUrl         NVARCHAR(2000)  '$.SiteUrl',
    SourceFileName  NVARCHAR(1000)  '$.SourceFileName',
    ListTitle       NVARCHAR(1000)  '$.ListTitle',
    ItemName        NVARCHAR(1000)  '$.ItemName',
    ReportName      NVARCHAR(1000)  '$.ReportName',
    DatasetName     NVARCHAR(1000)  '$.DatasetName',
    DashboardName   NVARCHAR(1000)  '$.DashboardName',
    WorkSpaceName   NVARCHAR(1000)  '$.WorkSpaceName',
    AppName         NVARCHAR(1000)  '$.AppName',
    FlowDisplayName NVARCHAR(1000)  '$.FlowDisplayName',
    EnvironmentName NVARCHAR(1000)  '$.EnvironmentName',
    BotSchemaName   NVARCHAR(1000)  '$.BotSchemaName',
    EntityName      NVARCHAR(1000)  '$.EntityName',
    CrmOrganizationUniqueName NVARCHAR(1000) '$.CrmOrganizationUniqueName',
    InstanceUrl     NVARCHAR(2000)  '$.InstanceUrl',
    PropertyCollection NVARCHAR(MAX) '$.PropertyCollection' AS JSON
) AS j
/* Power Apps and Power Platform admin records name the app and the environment as Name/Value pairs in
   PropertyCollection (Microsoft's samples), not as fields of their own. */
OUTER APPLY (
    SELECT MAX(CASE WHEN p.Name IN (N'powerplatform.analytics.resource.power_app.display_name', N'powerplatform.analytics.resource.display_name') THEN p.Value END) AS ResourceName,
           MAX(CASE WHEN p.Name = N'powerplatform.analytics.resource.environment.name' THEN p.Value END) AS EnvironmentName
    FROM OPENJSON(j.PropertyCollection) WITH (Name NVARCHAR(400) '$.Name', Value NVARCHAR(1000) '$.Value') AS p
) AS pc;
GO

/*  Records held by day, source and operation: kept by the merge (what it adds) and the purge (the days it passes),
    so Admin > Interactions lists what has arrived without counting the record table. */
IF OBJECT_ID(N'audit.OperationDaily', N'U') IS NULL
    CREATE TABLE audit.OperationDaily
    (
        Day       DATE          NOT NULL,
        SourceKey VARCHAR(32)   NOT NULL,
        Operation VARCHAR(128)  NOT NULL,   -- '' where the record has none
        Records   BIGINT        NOT NULL,
        CONSTRAINT PK_OperationDaily PRIMARY KEY (Day, SourceKey, Operation)
    );
GO
/* Filled once from the records where it is empty and records exist (an install from before it). */
IF NOT EXISTS (SELECT 1 FROM audit.OperationDaily) AND EXISTS (SELECT 1 FROM audit.AuditRecord)
    INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records)
    SELECT CAST(CreatedUtc AS DATE), SourceKey, ISNULL(Operation, ''), COUNT_BIG(*)
    FROM audit.AuditRecord
    GROUP BY CAST(CreatedUtc AS DATE), SourceKey, ISNULL(Operation, '');
GO

/* ---- Runs --------------------------------------------------------------- */

/*  One row per run of Invoke-AuditSearchPipeline.ps1 and one per step. A row
    left Running means the run died without saying so (a reboot). */
IF OBJECT_ID(N'audit.PipelineRun', N'U') IS NULL
    CREATE TABLE audit.PipelineRun
    (
        RunId      INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_PipelineRun PRIMARY KEY,
        StartedUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_PipelineRun_Started DEFAULT (SYSUTCDATETIME()),
        EndedUtc   DATETIME2(0)    NULL,
        Status     VARCHAR(16)     NOT NULL CONSTRAINT DF_PipelineRun_Status DEFAULT ('Running'),   -- Running | Succeeded | Failed
        FailedStep NVARCHAR(200)   NULL,
        Detail     NVARCHAR(4000)  NULL,
        Host       NVARCHAR(128)   NULL,
        RunAs      NVARCHAR(256)   NULL,
        CertificateThumbprint VARCHAR(64) NULL,
        CertificateExpiresUtc DATETIME2(0) NULL
    );
GO
IF OBJECT_ID(N'audit.PipelineRunStep', N'U') IS NULL
    CREATE TABLE audit.PipelineRunStep
    (
        RunId      INT             NOT NULL,
        StepNo     TINYINT         NOT NULL,
        Name       NVARCHAR(200)   NOT NULL,
        StartedUtc DATETIME2(0)    NOT NULL CONSTRAINT DF_PipelineRunStep_Started DEFAULT (SYSUTCDATETIME()),
        EndedUtc   DATETIME2(0)    NULL,
        ExitCode   INT             NULL,
        Detail     NVARCHAR(4000)  NULL,
        CONSTRAINT PK_PipelineRunStep PRIMARY KEY (RunId, StepNo)
    );
GO

IF OBJECT_ID(N'audit.PurgeRun', N'U') IS NULL
    CREATE TABLE audit.PurgeRun
    (
        PurgeId        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_PurgeRun PRIMARY KEY,
        StartedUtc     DATETIME2(0)    NOT NULL CONSTRAINT DF_PurgeRun_Started DEFAULT (SYSUTCDATETIME()),
        EndedUtc       DATETIME2(0)    NULL,
        CutoffUtc      DATETIME2(0)    NOT NULL,
        RetentionDays  INT             NOT NULL,
        WhatIf         BIT             NOT NULL,
        RecordsDeleted BIGINT          NULL,       -- with WhatIf, the records that would be
        RunBy          NVARCHAR(256)   NOT NULL CONSTRAINT DF_PurgeRun_By DEFAULT (SUSER_SNAME())
    );
GO
/*  How far a purge has got and how it ended, for Admin > Health. The purge writes them after every batch.

      Phase             what it is doing: Days (whole days emptied at once, in a database split by day), Records,
                        Fields (the field tables, shred.*), Counts (the daily counts and old run rows); NULL once ended
      FieldTable        the field table in hand, as shred.<name>; NULL when it is in none
      FieldTablesDone   field tables finished, of FieldTablesTotal
      FieldRowsDeleted  rows deleted from the field tables so far
      LastProgressUtc   when it last finished a batch
      Outcome           NULL while it runs; then Completed, Stopped (asked to stop: the setting PurgeStopRequested),
                        Failed (an error, in Detail) or Abandoned (its session ended without a word: a closed window,
                        a restart; marked by the next purge, which gives it the time of its last batch as its end)
      Detail            the error, who asked for the stop, or the sources purged at a retention of their own
      SessionId         the session that ran it

    A row from before these columns has them NULL. A row with no EndedUtc and no Outcome is running if a purge
    is, and otherwise stopped without a word and not yet marked. Whether a purge is running is asked of its
    application lock (AuditSearch.Purge), which the purge holds from its first statement to its last and SQL
    Server frees when its session ends however it ends, so it cannot be left saying yes by a purge that died, as
    a mark in a table could. Any user of the database may ask, in a query (SQL Server refuses it in a function):
      SELECT CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END */
IF COL_LENGTH(N'audit.PurgeRun', N'Outcome') IS NULL
    ALTER TABLE audit.PurgeRun ADD
        Phase            VARCHAR(16)   NULL,
        FieldTable       NVARCHAR(300) NULL,
        FieldTablesDone  INT           NULL,
        FieldTablesTotal INT           NULL,
        FieldRowsDeleted BIGINT        NULL,
        LastProgressUtc  DATETIME2(0)  NULL,
        Outcome          VARCHAR(16)   NULL,
        Detail           NVARCHAR(400) NULL,
        SessionId        INT           NULL;
GO

/*  How far a purge has deleted a source's records while their field rows (shred.*) may still stand. The purge writes
    it with each batch of records and empties the table once every field table has been through, so a row here means
    a purge that is running or one that ended early. The next purge reads it: where the retention was made longer in
    between, the field rows up to DeletedToUtc are past no boundary any more, and those with no record are deleted. */
IF OBJECT_ID(N'audit.PurgeUnfinished', N'U') IS NULL
    CREATE TABLE audit.PurgeUnfinished
    (
        SourceKey    VARCHAR(32)  NOT NULL CONSTRAINT PK_PurgeUnfinished PRIMARY KEY,
        DeletedToUtc DATETIME2(7) NOT NULL,       -- the newest record deleted, by the record's own time
        NotedUtc     DATETIME2(0) NOT NULL CONSTRAINT DF_PurgeUnfinished_Noted DEFAULT (SYSUTCDATETIME())
    );
GO

/*  Records by day (a new database is split as it is installed; one already in use only when asked:
    tools/Convert-AuditSearchToDaily.ps1, or Install-AuditSearch.ps1 -PartitionByDay).
    ------------------------------------------------------------------------
    The record table and the sources' field tables can be split by the day of the record (UTC), one partition a
    day, so the purge empties whole days at once (TRUNCATE ... WITH (PARTITIONS)) in place of deleting their rows
    in batches. Nothing here runs by itself: this script never splits a database.

      audit.usp_PartitionByDay        makes the split, once: every index of the record table and each field
                                      table's key is rebuilt on the partition scheme. One way: there is no
                                      procedure to undo it.
      audit.usp_EnsureDayPartition    a partition for each day of a range; the merge calls it for its load, the
                                      purge for the retention boundary. Does nothing in a database not split.

    What changes for a database that is split: a record is its RecordId and its time. The unique index on
    RecordId alone cannot stay (an index of a partitioned table that leaves out the day cannot be emptied by
    partition), so it becomes (RecordId, CreatedUtc), and the merge takes a record as already held when the same
    RecordId at the same CreatedUtc is there. Purview does not move a record's time, so this is the same test for
    its records; a RecordId delivered again under another time would be stored twice. */
CREATE OR ALTER PROCEDURE audit.usp_EnsureDayPartition
    @FromUtc DATETIME2(7) = NULL,
    @ToUtc   DATETIME2(7) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM sys.partition_functions WHERE name = N'pfAuditDay') RETURN;

    /* No range given: the load waiting to be merged, a day before it and a week after. */
    IF @FromUtc IS NULL OR @ToUtc IS NULL
        SELECT TOP (1) @FromUtc = DATEADD(DAY, -1, RangeStartUtc), @ToUtc = DATEADD(DAY, 7, RangeEndUtc)
        FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId;
    IF @FromUtc IS NULL OR @ToUtc IS NULL RETURN;

    DECLARE @d DATE = CAST(@FromUtc AS DATE), @last DATE = CAST(@ToUtc AS DATE), @b DATETIME2(7);
    IF DATEDIFF(DAY, @d, @last) > 400 SET @d = DATEADD(DAY, -400, @last);
    /* A new partition needs the record table and the field tables to itself for a moment. While it waits for a
       long search (a keyword export reads for up to an hour), every search and page that comes after waits behind
       it. So it waits three seconds and no more: days are made a week ahead, and the next merge or purge asks again. */
    SET LOCK_TIMEOUT 3000;
    WHILE @d <= @last
    BEGIN
        SET @b = CAST(@d AS DATETIME2(7));
        IF NOT EXISTS (SELECT 1 FROM sys.partition_range_values AS v
                       JOIN sys.partition_functions AS f ON f.function_id = v.function_id
                       WHERE f.name = N'pfAuditDay' AND CAST(v.value AS DATETIME2(7)) = @b)
        BEGIN
            /* A day is split off while its partition is empty: days are made ahead of their records (a week
               ahead by every merge and purge). SQL Server refuses to split a partition that holds rows under a
               columnstore; then the day stays in the wider partition, its records are stored and searched as
               any other, and the purge deletes that partition's rows in place of emptying it. */
            BEGIN TRY
                ALTER PARTITION SCHEME psAuditDay NEXT USED [PRIMARY];
                ALTER PARTITION FUNCTION pfAuditDay() SPLIT RANGE (@b);
            END TRY
            BEGIN CATCH
                IF ERROR_NUMBER() = 1222
                BEGIN
                    RAISERROR(N'A search in progress holds the records: the partitions of the days ahead are left to the next merge or purge.', 0, 1) WITH NOWAIT;
                    BREAK;
                END;
                DECLARE @why NVARCHAR(400) = LEFT(CONCAT(N'No partition of its own for ', CONVERT(NVARCHAR(10), @d, 120), N' (its records are kept in a wider one): ', ERROR_MESSAGE()), 400);
                RAISERROR(@why, 0, 1) WITH NOWAIT;
            END CATCH;
        END;
        SET @d = DATEADD(DAY, 1, @d);
    END;
    SET LOCK_TIMEOUT -1;
END;
GO

CREATE OR ALTER PROCEDURE audit.usp_PartitionByDay
    @Online BIT = NULL      -- NULL: online where the edition can (Enterprise, Developer, Azure SQL), so searches go on
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @msg NVARCHAR(600), @sql NVARCHAR(MAX), @t0 DATETIME2(7) = SYSUTCDATETIME();
    DECLARE @canOnline BIT = CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS INT) IN (3, 5, 8) THEN 1 ELSE 0 END;
    IF @Online IS NULL SET @Online = @canOnline;
    IF @Online = 1 AND @canOnline = 0 SET @Online = 0;
    DECLARE @with NVARCHAR(100) = N'DROP_EXISTING = ON, DATA_COMPRESSION = PAGE' + CASE WHEN @Online = 1 THEN N', ONLINE = ON' ELSE N'' END;
    DECLARE @on NVARCHAR(60) = N' ON psAuditDay (CreatedUtc)';

    IF NOT EXISTS (SELECT 1 FROM sys.partition_functions WHERE name = N'pfAuditDay')
    BEGIN
        DECLARE @first DATETIME2(7) = CAST(CAST(ISNULL((SELECT MIN(CreatedUtc) FROM audit.AuditRecord), audit.RetentionCutoffUtc()) AS DATE) AS DATETIME2(7));
        SET @sql = N'CREATE PARTITION FUNCTION pfAuditDay (DATETIME2(7)) AS RANGE RIGHT FOR VALUES (''' + CONVERT(NVARCHAR(30), @first, 126) + N''');';
        EXEC sys.sp_executesql @sql;
    END;
    IF NOT EXISTS (SELECT 1 FROM sys.partition_schemes WHERE name = N'psAuditDay')
        CREATE PARTITION SCHEME psAuditDay AS PARTITION pfAuditDay ALL TO ([PRIMARY]);

    /* A partition for every day there are records of, and a week ahead. While the tables are not yet on the
       scheme this moves nothing. */
    DECLARE @lo DATETIME2(7) = ISNULL((SELECT MIN(CreatedUtc) FROM audit.AuditRecord), audit.RetentionCutoffUtc()),
            @hi DATETIME2(7) = DATEADD(DAY, 7, SYSUTCDATETIME());
    IF @lo < audit.RetentionCutoffUtc() SET @lo = audit.RetentionCutoffUtc();
    EXEC audit.usp_EnsureDayPartition @FromUtc = @lo, @ToUtc = @hi;

    DECLARE @rows BIGINT = ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'audit.AuditRecord') AND p.index_id = 1), 0);
    SET @msg = CONCAT(N'Splitting the records by day: ', FORMAT(@rows, 'N0'), N' record(s), ', CASE WHEN @Online = 1 THEN N'online (searches go on)' ELSE N'offline (searches wait; this edition cannot rebuild online)' END,
                      N'. Each index is rebuilt once; a large table takes a while.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;

    /* The record table: its key first, then each index, by name. One left as it was (a run stopped part-way) is
       done by the next run. */
    DECLARE @todo TABLE (N INT IDENTITY(1,1) PRIMARY KEY, Name SYSNAME NOT NULL, Sql NVARCHAR(MAX) NOT NULL);
    INSERT INTO @todo (Name, Sql) VALUES
        (N'PK_AuditRecord',           N'CREATE UNIQUE CLUSTERED INDEX PK_AuditRecord ON audit.AuditRecord (CreatedUtc, RecordId) WITH (' + @with + N')' + @on),
        (N'UX_AuditRecord_RecordId',  N'CREATE UNIQUE INDEX UX_AuditRecord_RecordId ON audit.AuditRecord (RecordId, CreatedUtc) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_User',      N'CREATE INDEX IX_AuditRecord_User ON audit.AuditRecord (UserId, CreatedUtc) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_Operation', N'CREATE INDEX IX_AuditRecord_Operation ON audit.AuditRecord (Operation, CreatedUtc) INCLUDE (SourceKey) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_Source',    N'CREATE INDEX IX_AuditRecord_Source ON audit.AuditRecord (SourceKey, CreatedUtc) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_Item',      N'CREATE INDEX IX_AuditRecord_Item ON audit.AuditRecord (ItemName, CreatedUtc) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_ClientIp',  N'CREATE INDEX IX_AuditRecord_ClientIp ON audit.AuditRecord (ClientIp, CreatedUtc) WITH (' + @with + N')' + @on),
        (N'IX_AuditRecord_Location',  N'CREATE INDEX IX_AuditRecord_Location ON audit.AuditRecord (LocationKey, CreatedUtc) INCLUDE (SourceKey, Operation, UserId, Location) WITH (' + @with + N')' + @on),
        (N'CS_AuditRecord_Search',    N'CREATE NONCLUSTERED COLUMNSTORE INDEX CS_AuditRecord_Search ON audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, Service, UserType, UserId, ObjectId, ClientIp, ItemName, Location, ResultStatus, LoadId) WITH (DROP_EXISTING = ON'
                                          + CASE WHEN @Online = 1 THEN N', ONLINE = ON' ELSE N'' END + N')' + @on);
    DECLARE @n INT = 1, @name SYSNAME, @t DATETIME2(7);
    DECLARE @cs NVARCHAR(MAX) = REPLACE(REPLACE((SELECT Sql FROM @todo WHERE Name = N'CS_AuditRecord_Search'), N'DROP_EXISTING = ON, ', N''), N' WITH (DROP_EXISTING = ON)', N'');

    /* SQL Server will not move a table's key onto a partition scheme while a columnstore over it is not on it:
       the search columnstore goes first and is built again last. Until then searches read the table and its other
       indexes (app.usp_SearchAuditRecords looks whether it is there): slower, and one over many records can time
       out. */
    IF EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
               WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = N'CS_AuditRecord_Search' AND d.name <> N'psAuditDay')
        DROP INDEX CS_AuditRecord_Search ON audit.AuditRecord;

    WHILE @n <= (SELECT MAX(N) FROM @todo)
    BEGIN
        SELECT @name = Name, @sql = Sql FROM @todo WHERE N = @n;
        IF @name = N'CS_AuditRecord_Search' AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = @name)
        BEGIN
            SET @t = SYSUTCDATETIME();
            EXEC sys.sp_executesql @cs;
            SET @msg = CONCAT(N'  ', @name, N' is by day (', DATEDIFF(SECOND, @t, SYSUTCDATETIME()), N' s).');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END
        ELSE IF EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                   WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = @name AND d.name <> N'psAuditDay')
        BEGIN
            SET @t = SYSUTCDATETIME();
            EXEC sys.sp_executesql @sql;
            SET @msg = CONCAT(N'  ', @name, N' is by day (', DATEDIFF(SECOND, @t, SYSUTCDATETIME()), N' s).');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        SET @n += 1;
    END;

    /* Each field table: its key, which starts with the record's time. */
    DECLARE @tbl SYSNAME, @pk SYSNAME, @cols NVARCHAR(400), @done INT = 0;
    DECLARE shredKeys CURSOR LOCAL FAST_FORWARD FOR
        SELECT t.name, i.name,
               (SELECT STRING_AGG(QUOTENAME(c.name), N', ') WITHIN GROUP (ORDER BY ic.key_ordinal)
                FROM sys.index_columns AS ic JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal > 0)
        FROM sys.tables AS t
        JOIN sys.indexes AS i ON i.object_id = t.object_id AND i.index_id = 1 AND i.type = 1
        JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
        WHERE t.schema_id = SCHEMA_ID(N'shred') AND d.name <> N'psAuditDay'
          AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = t.object_id AND c.name = N'CreatedUtc')
        ORDER BY t.name;
    OPEN shredKeys;
    FETCH NEXT FROM shredKeys INTO @tbl, @pk, @cols;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = N'CREATE UNIQUE CLUSTERED INDEX ' + QUOTENAME(@pk) + N' ON shred.' + QUOTENAME(@tbl) + N' (' + @cols + N') WITH (' + @with + N')' + @on;
        EXEC sys.sp_executesql @sql;
        SET @done += 1;
        FETCH NEXT FROM shredKeys INTO @tbl, @pk, @cols;
    END;
    CLOSE shredKeys;
    DEALLOCATE shredKeys;

    /* A field table kept as a columnstore (audit.usp_ConvertFieldTable) stays one. SQL Server does not move a
       columnstore onto a partition scheme by rebuilding it, so the table is copied into a new one that is split
       by day, as its conversion copied it: a day at a time, the two changing places at the end. */
    DECLARE shredColumnstore CURSOR LOCAL STATIC FOR
        SELECT t.name
        FROM sys.tables AS t
        JOIN sys.indexes AS i ON i.object_id = t.object_id AND i.type = 5
        JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
        WHERE t.schema_id = SCHEMA_ID(N'shred') AND d.name <> N'psAuditDay'
          AND EXISTS (SELECT 1 FROM audit.ShredTable AS s WHERE s.TableName = t.name AND s.Status = 'Table')
        ORDER BY t.name;
    OPEN shredColumnstore;
    FETCH NEXT FROM shredColumnstore INTO @tbl;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC audit.usp_ConvertFieldTable @TableName = @tbl, @To = 'Columnstore', @WhatIf = 0, @Rebuild = 1;
        SET @done += 1;
        FETCH NEXT FROM shredColumnstore INTO @tbl;
    END;
    CLOSE shredColumnstore;
    DEALLOCATE shredColumnstore;

    SET @msg = CONCAT(N'Records are split by day: the record table and ', (SELECT COUNT(*) FROM sys.tables WHERE schema_id = SCHEMA_ID(N'shred')),
                      N' field table(s) (', @done, N' now), in ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s. The purge now empties whole days at once.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
END;
GO
