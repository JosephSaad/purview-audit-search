/*
    audit.usp_MergeAuditSearchLoad
    ------------------------------------------------------------------------
    Appends the one load that has finished downloading to audit.AuditRecord.
    Structure taken from copilot-audit-backfill's audit.usp_MergeCopilotLoad.

      1. Refuses unless every window of the load is Loaded and together they
         cover its range with no gap. A load with a hole is never merged.
      2. Keeps each window's final attempt only, one row per RecordId, and
         reads each record's searchable fields once (audit.fnShredAuditRecord).
      3. Leaves out, and counts by reason in audit.LoadExclusion:
           - records older than the source's retention boundary (audit.SourceRetentionCutoffUtc);
           - records of another service than the source requires. This is the
             exact check behind the search's service filter;
           - records on a personal (OneDrive) site, where the source leaves
             them out (audit.Source.ExcludePersonalSites): Microsoft files
             some of them under the service SharePoint;
           - records an enabled exclusion rule matches.
         A record that is filed under another source (audit.SourceOperationClaim)
         is judged by that source's four, not by the load's.
      4. Skips the records audit.AuditRecord already holds. Every load searches
         a lookback again, because Purview can deliver a record hours after the
         event; those are counted, never stored twice. The unique index on
         RecordId is the guarantee behind this step.
      5. Appends the rest, shreds each appended record's JSON into its
         source's table (shred.<source>, audit.usp_ShredCandidates), records
         the load's figures and its searches, all in one transaction, then
         empties the window and stage tables.

    Before the transaction it runs audit.usp_DiscoverShredField on the windows
    the loader did not scan during the download: an element
    of the JSON this source has not carried before becomes a column of the
    source's shredded table first, so step 5 never meets one it has no column
    for. A column is added outside the transaction because adding one takes
    the table for an instant, and the merge's transaction can last minutes.

    Re-runnable: with nothing waiting it says so and returns. One merge at a
    time: steps 1 to 5 hold a transaction-owned application lock, taken before
    the load is chosen, so two merges never both find a record missing and
    both append it.
*/
SET NOCOUNT ON;
GO

CREATE OR ALTER PROCEDURE audit.usp_MergeAuditSearchLoad
    @Partial      BIT = 0,          -- 1: one round of the windows that have landed, while the load still downloads
    @MaxRoundRows BIGINT = 500000   -- with @Partial = 1: about how many records one round takes
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    -- A deadlock with a search or a page of the site stops that, not the merge: a search is run again in seconds,
    -- a merge of millions of records is not. The setting ends with the procedure.
    SET DEADLOCK_PRIORITY HIGH;
    IF @MaxRoundRows IS NULL OR @MaxRoundRows < 1 SET @MaxRoundRows = 500000;

    DECLARE @msg NVARCHAR(800), @loadId INT, @source VARCHAR(32), @start DATETIME2(0), @end DATETIME2(0),
            @downloaded DATETIME2(0), @lock INT, @required VARCHAR(128), @t0 DATETIME2(3) = SYSUTCDATETIME(), @step NVARCHAR(400);

    /* ---- 0. New JSON elements become columns, before the transaction ------- */
    /* One run at a time is the run lock's job (AuditSearch.Run), so the load found here is the load merged below.
       Were it not, the worst case is an element listed and never used. */
    DECLARE @preLoad INT, @preSource VARCHAR(32);
    SELECT TOP (1) @preLoad = LoadId, @preSource = CASE WHEN DownloadedUtc IS NOT NULL THEN SourceKey END
    FROM audit.Load
    WHERE MergedUtc IS NULL
    ORDER BY LoadId;
    IF @preSource IS NOT NULL AND @Partial = 0
    BEGIN
        /* Each step says so as it starts (WITH NOWAIT: the loader shows it at once). This one reads every downloaded
           record's fields and takes minutes on millions of them. */
        DECLARE @toScan BIGINT, @toScanWindows INT, @scannedWindows INT;
        SELECT @toScan = ISNULL(SUM(CASE WHEN f.WindowId IS NULL THEN w.RowsLoaded END), 0),
               @toScanWindows = COUNT(CASE WHEN f.WindowId IS NULL THEN 1 END),
               @scannedWindows = COUNT(f.WindowId)
        FROM audit.LoadWindow AS w
        LEFT JOIN audit.LoadFieldScan AS f ON f.WindowId = w.WindowId AND f.Attempt = w.Attempts
        WHERE w.Status = 'Loaded';
        SET @step = CONCAT(N'Merge step 1 of 5: looking for new fields in ', FORMAT(@toScan, 'N0'), N' record(s) of ', @toScanWindows,
                           N' window(s) (', @scannedWindows, N' already scanned during the download).');
        RAISERROR(@step, 0, 1) WITH NOWAIT;
        EXEC audit.usp_DiscoverShredField @SourceKey = @preSource, @LoadId = @preLoad;
    END;

    /* Where the records are split by day: a partition for each day of the load, before the transaction (adding
       one inside it would hold every search off the record table until the merge commits). */
    EXEC audit.usp_EnsureDayPartition;

    /* The tables the records are gathered in are made here, before the transaction, and filled inside it. Made
       inside it, a table that several cores then fill at once (INSERT ... WITH (TABLOCK)) stopped the merge on
       itself whenever the records were large enough to be stored off the row: every core waited for a page of
       the new table that the merge's own first thread held until the transaction's end ("deadlocked on lock |
       communication buffer resources", after minutes of nothing, at the same place however often it was run
       again, and gone on one core). Seen in step 2 on one source and in step 5, on the first load of a new
       source, on another. #top is audit.usp_ShredCandidates's, which uses the one it is given. */
    DROP TABLE IF EXISTS #cand, #top;
    CREATE TABLE #cand
    (
        RecordId            VARCHAR(64)     COLLATE DATABASE_DEFAULT NOT NULL,
        CreatedDateTime     DATETIME2(7)    NOT NULL,
        WindowId            BIGINT          NOT NULL,
        RecordType          VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        Operation           VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        OrganizationId      VARCHAR(64)     COLLATE DATABASE_DEFAULT NULL,
        UserType            VARCHAR(64)     COLLATE DATABASE_DEFAULT NULL,
        UserId              NVARCHAR(512)   COLLATE DATABASE_DEFAULT NULL,
        UserPrincipalName   NVARCHAR(512)   COLLATE DATABASE_DEFAULT NULL,
        Service             VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        ObjectId            NVARCHAR(4000)  COLLATE DATABASE_DEFAULT NULL,
        ClientIp            VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        AdministrativeUnits NVARCHAR(4000)  COLLATE DATABASE_DEFAULT NULL,
        ItemName            NVARCHAR(400)   COLLATE DATABASE_DEFAULT NULL,
        Location            NVARCHAR(1000)  COLLATE DATABASE_DEFAULT NULL,
        ResultStatus        NVARCHAR(64)    COLLATE DATABASE_DEFAULT NULL,
        AuditDataGz         VARBINARY(MAX)  NULL
    );
    CREATE TABLE #top (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL,
                       K NVARCHAR(400) COLLATE Latin1_General_100_BIN2 NOT NULL, T TINYINT NOT NULL, V NVARCHAR(MAX) NULL);

    /* Records another source is asked to hold (audit.SourceOperationClaim) are added under that source, so their
       fields are that source's. Which activities, and whose, is read here once and kept in #claim for the whole
       merge: Admin > Sources and the source tool can change it at any moment, and a merge that looked for fields by
       one answer and filed the records by another failed for want of a field table, or left out values that had no
       column. A change made during a merge holds from the next one. */
    DROP TABLE IF EXISTS #claim, #judge;
    CREATE TABLE #claim (Operation VARCHAR(128) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY, SourceKey VARCHAR(32) COLLATE DATABASE_DEFAULT NOT NULL);
    INSERT INTO #claim (Operation, SourceKey)
    SELECT k.Operation, k.SourceKey
    FROM audit.SourceOperationClaim() AS k
    WHERE k.SourceKey <> (SELECT SourceKey FROM audit.Load WHERE LoadId = @preLoad);
    DECLARE @filing BIT = CASE WHEN EXISTS (SELECT 1 FROM #claim) THEN 1 ELSE 0 END;
    /* What each of those sources leaves out, for the records filed under it (step 3). */
    CREATE TABLE #judge (SourceKey VARCHAR(32) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY, CutoffUtc DATETIME2(0) NOT NULL,
                         RequiredService VARCHAR(128) COLLATE DATABASE_DEFAULT NULL, PersonalOut BIT NOT NULL);

    /* The fields of those records are looked for here, before the transaction, as the load's own are: a column
       added inside it would keep every search of that source's fields waiting until the merge commits. The
       windows are the ones this run merges (see #round below), and only the records that source asks for are read. */
    IF @filing = 1
    BEGIN
        DECLARE @fileUnder VARCHAR(32) = '';
        WHILE 1 = 1
        BEGIN
            SET @fileUnder = (SELECT MIN(SourceKey) FROM #claim WHERE SourceKey > @fileUnder);
            IF @fileUnder IS NULL BREAK;
            INSERT INTO #cand (RecordId, CreatedDateTime, WindowId, Operation, AuditDataGz)
            SELECT s.RecordId, s.CreatedDateTime, s.WindowId, s.Operation, s.AuditDataGz
            FROM (SELECT w.WindowId, w.Attempts,
                         SUM(ISNULL(w.RowsLoaded, 0)) OVER (ORDER BY w.WindowId ROWS UNBOUNDED PRECEDING) - ISNULL(w.RowsLoaded, 0) AS Before
                  FROM audit.LoadWindow AS w
                  WHERE w.Status = 'Loaded' AND (w.MergedAttempt IS NULL OR w.MergedAttempt <> w.Attempts)
                    AND (@Partial = 0 OR EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = w.WindowId AND f.Attempt = w.Attempts))) AS x
            JOIN audit.LoadStage AS s ON s.WindowId = x.WindowId AND s.Attempt = x.Attempts
            JOIN #claim AS k ON k.Operation = s.Operation AND k.SourceKey = @fileUnder
            WHERE @Partial = 0 OR x.Before < @MaxRoundRows;
            IF @@ROWCOUNT > 0
            BEGIN
                EXEC audit.usp_DiscoverShredField @SourceKey = @fileUnder, @LoadId = @preLoad, @FromCand = 1;
                TRUNCATE TABLE #cand;
            END;
        END;
    END;
    /* Where those records wait between leaving the load's and being added under their own source. Made here for
       the reason #cand is, and filled by one thread. */
    DROP TABLE IF EXISTS #refile;
    CREATE TABLE #refile
    (
        FileUnder           VARCHAR(32)     COLLATE DATABASE_DEFAULT NOT NULL,
        RecordId            VARCHAR(64)     COLLATE DATABASE_DEFAULT NOT NULL,
        CreatedDateTime     DATETIME2(7)    NOT NULL,
        WindowId            BIGINT          NOT NULL,
        RecordType          VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        Operation           VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        OrganizationId      VARCHAR(64)     COLLATE DATABASE_DEFAULT NULL,
        UserType            VARCHAR(64)     COLLATE DATABASE_DEFAULT NULL,
        UserId              NVARCHAR(512)   COLLATE DATABASE_DEFAULT NULL,
        UserPrincipalName   NVARCHAR(512)   COLLATE DATABASE_DEFAULT NULL,
        Service             VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        ObjectId            NVARCHAR(4000)  COLLATE DATABASE_DEFAULT NULL,
        ClientIp            VARCHAR(128)    COLLATE DATABASE_DEFAULT NULL,
        AdministrativeUnits NVARCHAR(4000)  COLLATE DATABASE_DEFAULT NULL,
        ItemName            NVARCHAR(400)   COLLATE DATABASE_DEFAULT NULL,
        Location            NVARCHAR(1000)  COLLATE DATABASE_DEFAULT NULL,
        ResultStatus        NVARCHAR(64)    COLLATE DATABASE_DEFAULT NULL,
        AuditDataGz         VARBINARY(MAX)  NULL
    );

    BEGIN TRANSACTION;
    /* Another merge holding the lock (a run started by hand beside the scheduled one) is waited for, and said. */
    EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive',
                                   @LockOwner = N'Transaction', @LockTimeout = 0;
    IF @lock < 0 AND @Partial = 1
    BEGIN
        ROLLBACK TRANSACTION;   -- a round never waits: the next one, or the load's own merge, takes these windows
        RETURN;
    END;
    IF @lock < 0
    BEGIN
        RAISERROR(N'Merge waiting: another merge holds the lock on the record table; this one starts when it ends.', 0, 1) WITH NOWAIT;
        EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive',
                                       @LockOwner = N'Transaction', @LockTimeout = -1;
    END;
    IF @lock < 0
    BEGIN
        ROLLBACK TRANSACTION;
        RAISERROR('Merge refused: the merge lock on audit.AuditRecord was not granted (%d). Run the same command again.', 16, 1, @lock);
        RETURN;
    END;

    SELECT TOP (1) @loadId = LoadId, @source = SourceKey, @start = RangeStartUtc, @end = RangeEndUtc, @downloaded = DownloadedUtc
    FROM audit.Load
    WHERE MergedUtc IS NULL
    ORDER BY LoadId;

    IF @loadId IS NULL
    BEGIN
        ROLLBACK TRANSACTION;
        IF @Partial = 0 RAISERROR('Nothing to merge: no load is waiting.', 0, 1) WITH NOWAIT;
        RETURN;
    END;
    /* Another merge took the load looked through above while this one waited for the lock, and this is the next one:
       its new fields have no columns yet, so merging it now would leave values out. */
    IF @preLoad IS NULL OR @loadId <> @preLoad
    BEGIN
        ROLLBACK TRANSACTION;
        IF @Partial = 0 RAISERROR('Merge refused: another run merged the load this one had prepared, and load %d is now the one waiting. Nothing was changed. Run the same command again.', 16, 1, @loadId);
        RETURN;
    END;

    /* The windows this run merges. A round: those that have landed, been looked through for new fields (so every
       field has its column) and not been merged, oldest first, about @MaxRoundRows records of them. The load's own
       merge: every window not merged yet. A window is merged once, at the attempt the merge keeps
       (MergedAttempt); one downloaded again after that is merged again, and its records found already held. */
    DROP TABLE IF EXISTS #round;
    CREATE TABLE #round (WindowId BIGINT NOT NULL PRIMARY KEY, Attempt INT NOT NULL, RowsLoaded BIGINT NOT NULL);
    INSERT INTO #round (WindowId, Attempt, RowsLoaded)
    SELECT x.WindowId, x.Attempts, x.RowsLoaded
    FROM (SELECT w.WindowId, w.Attempts, ISNULL(w.RowsLoaded, 0) AS RowsLoaded,
                 SUM(ISNULL(w.RowsLoaded, 0)) OVER (ORDER BY w.WindowId ROWS UNBOUNDED PRECEDING) - ISNULL(w.RowsLoaded, 0) AS Before
          FROM audit.LoadWindow AS w
          WHERE w.Status = 'Loaded' AND (w.MergedAttempt IS NULL OR w.MergedAttempt <> w.Attempts)
            AND (@Partial = 0 OR EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = w.WindowId AND f.Attempt = w.Attempts))) AS x
    WHERE @Partial = 0 OR x.Before < @MaxRoundRows;
    IF @Partial = 1 AND NOT EXISTS (SELECT 1 FROM #round)
    BEGIN
        ROLLBACK TRANSACTION;
        RETURN;
    END;

    IF @Partial = 0
    BEGIN
    IF @downloaded IS NULL
    BEGIN
        ROLLBACK TRANSACTION;
        RAISERROR('Merge refused: load %d has not finished downloading. Run the same command again to finish it.', 16, 1, @loadId);
        RETURN;
    END;

    /* ---- 1. Coverage ------------------------------------------------------ */

    DECLARE @unfinished INT = (SELECT COUNT(*) FROM audit.LoadWindow WHERE Status NOT IN ('Loaded', 'Split'));
    IF @unfinished > 0
    BEGIN
        ROLLBACK TRANSACTION;
        RAISERROR('Merge refused: %d window(s) of load %d are not Loaded.', 16, 1, @unfinished, @loadId);
        RETURN;
    END;

    /* Each lane (a record type searched on its own, or the one lane of a load that has none) must cover the range
       end to end with no gap or overlap, and every lane the load was started with must be there. */
    DECLARE @gaps INT;
    WITH w AS
    (
        SELECT StartUtc, LAG(EndUtc) OVER (PARTITION BY ISNULL(Lane, '') ORDER BY StartUtc) AS PrevEnd
        FROM audit.LoadWindow
        WHERE Status = 'Loaded'
    )
    SELECT @gaps = COUNT(*) FROM w WHERE PrevEnd IS NOT NULL AND PrevEnd <> StartUtc;

    DECLARE @lanes NVARCHAR(4000) = (SELECT Lanes FROM audit.Load WHERE LoadId = @loadId);
    DECLARE @want TABLE (Lane VARCHAR(128) NOT NULL PRIMARY KEY);
    IF @lanes IS NULL INSERT INTO @want (Lane) VALUES ('');
    ELSE INSERT INTO @want (Lane) SELECT DISTINCT LTRIM(RTRIM(value)) FROM STRING_SPLIT(@lanes, N',') WHERE LTRIM(RTRIM(value)) <> N'';

    SET @gaps += (SELECT COUNT(*) FROM @want AS want
                  OUTER APPLY (SELECT MIN(StartUtc) AS S, MAX(EndUtc) AS E FROM audit.LoadWindow AS lw
                               WHERE lw.Status = 'Loaded' AND ISNULL(lw.Lane, '') = want.Lane) AS c
                  WHERE c.S IS NULL OR c.S <> @start OR c.E <> @end)
               + (SELECT COUNT(*) FROM audit.LoadWindow AS lw WHERE NOT EXISTS (SELECT 1 FROM @want AS want WHERE want.Lane = ISNULL(lw.Lane, '')));

    IF @gaps > 0
    BEGIN
        ROLLBACK TRANSACTION;
        RAISERROR('Merge refused: the Loaded windows of load %d have %d gap(s) or overlap(s). Inspect audit.LoadWindow.', 16, 1, @loadId, @gaps);
        RETURN;
    END;
    END;   -- @Partial = 0

    /* ---- 2. The load's records: final attempt, one per RecordId ----------- */
    DECLARE @inStage BIGINT, @roundWindows INT, @before INT = (SELECT COUNT(*) FROM audit.LoadWindow WHERE Status = 'Loaded' AND MergedAttempt = Attempts);
    SELECT @inStage = SUM(RowsLoaded), @roundWindows = COUNT(*) FROM #round;
    SET @step = CONCAT(N'Merge step 2 of 5: reading the fields of ', FORMAT(ISNULL(@inStage, 0), 'N0'), N' downloaded record(s) of ', ISNULL(@roundWindows, 0),
                       N' window(s), one per RecordId', CASE WHEN @before > 0 THEN CONCAT(N' (', @before, N' window(s) were merged during the download)') ELSE N'' END, N'.');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;


    /* The fields the search needs from each record's JSON. The engine reads them as it downloads (Extracted = 1);
       a record it left alone (staged by an older engine, or one whose JSON it could not be sure SQL Server reads the
       same way) is decompressed and read here, as every record used to be. TABLOCK lets the insert run in parallel.
       #cand was made before the transaction, which that needs: see there. */
    INSERT INTO #cand WITH (TABLOCK)
        (RecordId, CreatedDateTime, WindowId, RecordType, Operation, OrganizationId, UserType, UserId, UserPrincipalName, Service,
         ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz)
    SELECT s.RecordId, s.CreatedDateTime, s.WindowId, s.RecordType, s.Operation, s.OrganizationId, s.UserType,
           /* The person is the UserId inside the record, as Purview shows it. The search's own userId can be SharePoint's
              directory key instead (i:0h.f|membership|...@live.com, the record's UserKey), which names nobody. */
           LEFT(COALESCE(NULLIF(CASE WHEN s.Extracted = 1 THEN s.JsonUserId ELSE x.JsonUserId END, N''), s.UserPrincipalName, s.UserId), 512), s.UserPrincipalName,
           COALESCE(s.Service, CASE WHEN s.Extracted = 1 THEN s.JsonService ELSE x.JsonService END),
           COALESCE(s.ObjectId, CASE WHEN s.Extracted = 1 THEN s.JsonObjectId ELSE x.JsonObjectId END),
           COALESCE(s.ClientIp, CASE WHEN s.Extracted = 1 THEN s.JsonClientIp ELSE x.JsonClientIp END),
           s.AdministrativeUnits,
           CASE WHEN s.Extracted = 1 THEN s.ItemName ELSE x.ItemName END,
           CASE WHEN s.Extracted = 1 THEN s.Location ELSE x.Location END,
           CASE WHEN s.Extracted = 1 THEN s.ResultStatus ELSE x.ResultStatus END,
           s.AuditDataGz
    FROM audit.LoadStage AS s
    JOIN #round AS w
      ON  w.WindowId = s.WindowId
      AND w.Attempt  = s.Attempt
    OUTER APPLY audit.fnShredAuditRecord(CASE WHEN s.Extracted = 1 THEN NULL ELSE s.AuditDataGz END) AS x;

    /* In the record table's own order, so the records and their shredded rows are added without another sort of
       the documents. Then one per RecordId: a record on a window boundary comes back from both windows, and the
       later window's is kept. */
    CREATE CLUSTERED INDEX CIX_cand ON #cand (CreatedDateTime, RecordId);
    CREATE INDEX IX_cand_Id ON #cand (RecordId, WindowId DESC);

    /* No statement below reads #cand on several cores while it deletes from it. One that does can stop itself:
       the threads that read hold their place in the table and wait for the one that deletes to take their
       rows, and that one waits for a place they hold ("deadlocked on lock | communication buffer resources",
       with no other session in it; it came back at the same place however often the merge was repeated, and
       went away on one core). So the rows to go are found first, on as many cores as the database allows, and
       their keys kept (#gone); the delete then goes by those keys on one core, which is all the deleting itself
       ever used. The duplicates are the exception: two rows of one record can be the same to the last column,
       so no key tells them apart, and the statement that numbers them deletes them, on one core. It reads the
       narrow index on RecordId, not the documents. */
    WITH d AS (SELECT ROW_NUMBER() OVER (PARTITION BY RecordId ORDER BY WindowId DESC) AS rn FROM #cand)
    DELETE FROM d WHERE rn > 1
    OPTION (MAXDOP 1);

    DECLARE @staged BIGINT = (SELECT COUNT_BIG(*) FROM #cand);

    /* Records another source is asked to hold: see #claim. They leave #cand here, before anything is left out, so
       that they are judged by the source they are filed under and not by the load's: what is stored is then the
       same whichever source's load meets a record first. They are added under that source further down, in this
       transaction, so each is held once and never by neither. */
    DECLARE @refiled BIGINT = 0;
    IF @filing = 1
    BEGIN
        INSERT INTO #refile (FileUnder, RecordId, CreatedDateTime, WindowId, RecordType, Operation, OrganizationId, UserType, UserId, UserPrincipalName,
                             Service, ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz)
        SELECT k.SourceKey, c.RecordId, c.CreatedDateTime, c.WindowId, c.RecordType, c.Operation, c.OrganizationId, c.UserType, c.UserId, c.UserPrincipalName,
               c.Service, c.ObjectId, c.ClientIp, c.AdministrativeUnits, c.ItemName, c.Location, c.ResultStatus, c.AuditDataGz
        FROM #cand AS c
        JOIN #claim AS k ON k.Operation = c.Operation;
        SET @refiled = @@ROWCOUNT;
        IF @refiled > 0
            DELETE c
            FROM #cand AS c
            JOIN #refile AS g ON g.CreatedDateTime = c.CreatedDateTime AND g.RecordId = c.RecordId
            OPTION (MAXDOP 1);
    END;

    /* ---- 3. What is left out ---------------------------------------------- */

    DROP TABLE IF EXISTS #out, #rule, #gone;
    CREATE TABLE #out (Reason NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL, Records BIGINT NOT NULL);
    CREATE TABLE #rule (SourceKey VARCHAR(32) COLLATE DATABASE_DEFAULT NOT NULL, RuleId INT NOT NULL, Field VARCHAR(16) COLLATE DATABASE_DEFAULT NOT NULL,
                        MatchValue NVARCHAR(512) COLLATE DATABASE_DEFAULT NOT NULL, PRIMARY KEY (SourceKey, RuleId));   -- a rule for every source is there once for each source judged
    /* Why: 1 another service, 2 a personal site, 3 a rule (RuleId), 4 already held. */
    CREATE TABLE #gone (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, Why TINYINT NOT NULL,
                        RuleId INT NULL, Service VARCHAR(128) COLLATE DATABASE_DEFAULT NULL);

    /* Past the source's own retention where it has one, else the setting's: what the purge at the end of the same
       run would delete is not stored first. The oldest end of #cand's own order, so one core reads only that. */
    DECLARE @cutoff DATETIME2(0) = audit.SourceRetentionCutoffUtc(@source);
    DELETE FROM #cand WHERE CreatedDateTime < @cutoff OPTION (MAXDOP 1);
    DECLARE @expired BIGINT = @@ROWCOUNT;

    /* The three reasons a record is left out as not relevant, looked for in one reading of the records, and each
       record counted under the first that holds, in this order:
         1. Another service than the source requires, by the record's own service. A record that names no service
            is kept: the search asked for the source's service, and nothing says the record is anything else.
         2. A personal (OneDrive) site, where the source leaves them out: the host of the record's site, or with no
            site of its item, holds -my.sharepoint (as contoso-my.sharepoint.com, or -my.sharepoint-mil.us).
            Microsoft files some of these under the service SharePoint, so the first test keeps them. The same
            test as audit.usp_RemoveLeftOutRecords.
         3. An exclusion rule that is on: the first that matches, in RuleId order.
       A source with none of the three is not read for them at all. */
    DECLARE @personalOut BIT = CASE WHEN EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = @source AND ExcludePersonalSites = 1) THEN 1 ELSE 0 END;
    SELECT @required = RequiredService FROM audit.Source WHERE SourceKey = @source;
    IF @refiled > 0
        INSERT INTO #judge (SourceKey, CutoffUtc, RequiredService, PersonalOut)
        SELECT s.SourceKey, audit.SourceRetentionCutoffUtc(s.SourceKey), s.RequiredService, s.ExcludePersonalSites
        FROM audit.Source AS s
        WHERE s.SourceKey IN (SELECT FileUnder FROM #refile);
    /* Every rule needed, read by one statement: a rule edited meanwhile is the same rule for every record. */
    INSERT INTO #rule (SourceKey, RuleId, Field, MatchValue)
    SELECT k.SourceKey, r.RuleId, r.Field, r.MatchValue
    FROM (SELECT @source AS SourceKey UNION SELECT SourceKey FROM #judge) AS k
    JOIN audit.ExclusionRule AS r ON r.Enabled = 1 AND (r.SourceKey IS NULL OR r.SourceKey = k.SourceKey);

    IF @required IS NOT NULL OR @personalOut = 1 OR EXISTS (SELECT 1 FROM #rule WHERE SourceKey = @source)
    BEGIN
        INSERT INTO #gone (CreatedDateTime, RecordId, Why, RuleId, Service)
        SELECT c.CreatedDateTime, c.RecordId, w.Why, CASE WHEN w.Why = 3 THEN r.RuleId END, CASE WHEN w.Why = 1 THEN c.Service END
        FROM #cand AS c
        OUTER APPLY (SELECT MIN(r.RuleId) AS RuleId
                     FROM #rule AS r
                     WHERE r.SourceKey = @source
                       AND (   (r.Field = 'UserId'     AND c.UserId     = r.MatchValue)
                            OR (r.Field = 'Operation'  AND c.Operation  = r.MatchValue)
                            OR (r.Field = 'UserType'   AND c.UserType   = r.MatchValue)
                            OR (r.Field = 'RecordType' AND c.RecordType = r.MatchValue))) AS r
        CROSS APPLY (SELECT ISNULL(c.Location, c.ObjectId) AS Address) AS x
        CROSS APPLY (SELECT CASE WHEN @required IS NOT NULL AND c.Service IS NOT NULL AND c.Service <> @required THEN 1
                                 WHEN @personalOut = 1 AND x.Address LIKE N'https://%-my.sharepoint[.-]%'
                                      AND CHARINDEX(N'-my.sharepoint', x.Address) < CHARINDEX(N'/', x.Address + N'/', 9) THEN 2   -- in the host, not later in the address
                                 WHEN r.RuleId IS NOT NULL THEN 3 END AS Why) AS w
        WHERE w.Why IS NOT NULL;
    END;

    /* The records filed under another source, by that source's own boundary, service, personal sites and rules: the
       tests above, in the same order, each source's own values in place of the load's. */
    IF @refiled > 0
    BEGIN
        DELETE f
        FROM #refile AS f
        JOIN #judge AS j ON j.SourceKey = f.FileUnder
        WHERE f.CreatedDateTime < j.CutoffUtc
        OPTION (MAXDOP 1);
        SET @expired += @@ROWCOUNT;

        INSERT INTO #gone (CreatedDateTime, RecordId, Why, RuleId, Service)
        SELECT f.CreatedDateTime, f.RecordId, w.Why, CASE WHEN w.Why = 3 THEN r.RuleId END, CASE WHEN w.Why = 1 THEN f.Service END
        FROM #refile AS f
        JOIN #judge AS j ON j.SourceKey = f.FileUnder
        OUTER APPLY (SELECT MIN(r.RuleId) AS RuleId
                     FROM #rule AS r
                     WHERE r.SourceKey = f.FileUnder
                       AND (   (r.Field = 'UserId'     AND f.UserId     = r.MatchValue)
                            OR (r.Field = 'Operation'  AND f.Operation  = r.MatchValue)
                            OR (r.Field = 'UserType'   AND f.UserType   = r.MatchValue)
                            OR (r.Field = 'RecordType' AND f.RecordType = r.MatchValue))) AS r
        CROSS APPLY (SELECT ISNULL(f.Location, f.ObjectId) AS Address) AS x
        CROSS APPLY (SELECT CASE WHEN j.RequiredService IS NOT NULL AND f.Service IS NOT NULL AND f.Service <> j.RequiredService THEN 1
                                 WHEN j.PersonalOut = 1 AND x.Address LIKE N'https://%-my.sharepoint[.-]%'
                                      AND CHARINDEX(N'-my.sharepoint', x.Address) < CHARINDEX(N'/', x.Address + N'/', 9) THEN 2
                                 WHEN r.RuleId IS NOT NULL THEN 3 END AS Why) AS w
        WHERE w.Why IS NOT NULL;
        IF @@ROWCOUNT > 0
            DELETE f
            FROM #refile AS f
            JOIN #gone AS g ON g.CreatedDateTime = f.CreatedDateTime AND g.RecordId = f.RecordId
            OPTION (MAXDOP 1);
    END;

    /* Both counted together, by reason, and the load's own taken out of #cand. */
    IF EXISTS (SELECT 1 FROM #gone)
    BEGIN
        INSERT INTO #out (Reason, Records)
        SELECT LEFT(CONCAT(N'Service: ', Service), 200), COUNT_BIG(*)
        FROM #gone WHERE Why = 1
        GROUP BY Service;

        INSERT INTO #out (Reason, Records)
        SELECT N'Site: OneDrive personal site', COUNT_BIG(*)
        FROM #gone WHERE Why = 2
        HAVING COUNT_BIG(*) > 0;

        INSERT INTO #out (Reason, Records)
        SELECT LEFT(CONCAT(N'Rule ', r.RuleId, N': ', r.Field, N' = ', r.MatchValue), 200), COUNT_BIG(*)
        FROM #gone AS g
        JOIN (SELECT DISTINCT RuleId, Field, MatchValue FROM #rule) AS r ON r.RuleId = g.RuleId
        WHERE g.Why = 3
        GROUP BY r.RuleId, r.Field, r.MatchValue;

        DELETE c
        FROM #cand AS c
        JOIN #gone AS g ON g.CreatedDateTime = c.CreatedDateTime AND g.RecordId = c.RecordId
        OPTION (MAXDOP 1);
    END;

    DECLARE @excluded BIGINT = ISNULL((SELECT SUM(Records) FROM #out), 0);

    SET @step = CONCAT(N'Merge step 3 of 5: ', FORMAT(@staged, 'N0'), N' record(s) read; ', FORMAT(@excluded + @expired, 'N0'),
                       N' left out. Checking which are already held (', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;

    /* ---- 4. Skip what is already there ------------------------------------ */

    /* Split by day, a record is its RecordId at its time: the index on RecordId holds the day too, and looking a
       RecordId up without its time would read every day's partition for every record. */
    /* Found first and deleted by key, as above: the looking-up is the work, and it may use every core. */
    DECLARE @already BIGINT;
    TRUNCATE TABLE #gone;
    IF EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
               WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.type = 'PS')
    BEGIN
        INSERT INTO #gone (CreatedDateTime, RecordId, Why)
        SELECT c.CreatedDateTime, c.RecordId, 4
        FROM #cand AS c
        WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.CreatedUtc = c.CreatedDateTime AND a.RecordId = c.RecordId);
        SET @already = @@ROWCOUNT;
        IF @refiled > 0
            INSERT INTO #gone (CreatedDateTime, RecordId, Why)
            SELECT f.CreatedDateTime, f.RecordId, 4
            FROM #refile AS f
            WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.CreatedUtc = f.CreatedDateTime AND a.RecordId = f.RecordId);
    END
    ELSE
    BEGIN
        INSERT INTO #gone (CreatedDateTime, RecordId, Why)
        SELECT c.CreatedDateTime, c.RecordId, 4
        FROM #cand AS c
        WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.RecordId = c.RecordId);
        SET @already = @@ROWCOUNT;
        IF @refiled > 0
            INSERT INTO #gone (CreatedDateTime, RecordId, Why)
            SELECT f.CreatedDateTime, f.RecordId, 4
            FROM #refile AS f
            WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.RecordId = f.RecordId);
    END;
    IF @already > 0
        DELETE c
        FROM #cand AS c
        JOIN #gone AS g ON g.CreatedDateTime = c.CreatedDateTime AND g.RecordId = c.RecordId
        OPTION (MAXDOP 1);

    IF @refiled > 0
    BEGIN
        /* A record another source's load brought first is held already, under whichever source holds it. */
        DELETE f
        FROM #refile AS f
        JOIN #gone AS g ON g.CreatedDateTime = f.CreatedDateTime AND g.RecordId = f.RecordId
        OPTION (MAXDOP 1);
        SET @already += @@ROWCOUNT;
        SET @refiled = (SELECT COUNT_BIG(*) FROM #refile);
    END;
    DECLARE @added BIGINT = (SELECT COUNT_BIG(*) FROM #cand) + @refiled;

    SET @step = CONCAT(N'Merge step 4 of 5: adding ', FORMAT(@added, 'N0'), N' new record(s) (', FORMAT(@already, 'N0'),
                       N' already held; ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;

    /* ---- 5. Append, in the same transaction ------------------------------- */

    /* Once for the load's own source, which is all there is unless records are filed under another source: then
       once more for each such source, with its records in #cand in place of the load's. */
    DECLARE @fileAs VARCHAR(32) = @source, @lastFiled VARCHAR(32) = '';
    WHILE @fileAs IS NOT NULL
    BEGIN
        INSERT INTO audit.AuditRecord
            (CreatedUtc, RecordId, SourceKey, RecordType, Operation, Service, OrganizationId, UserType, UserId, UserPrincipalName,
             ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz, LoadId)
        SELECT c.CreatedDateTime, c.RecordId, @fileAs, c.RecordType, c.Operation, c.Service, c.OrganizationId, c.UserType, c.UserId,
               c.UserPrincipalName, c.ObjectId, c.ClientIp, c.AdministrativeUnits, c.ItemName, c.Location, c.ResultStatus,
               c.AuditDataGz, @loadId
        FROM #cand AS c;

        IF @fileAs = @source
        BEGIN
            SET @step = CONCAT(N'Merge step 5 of 5: making every field of the new records searchable (', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
            IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;
        END;

        /* The same records, every element a column. In this transaction: a record and its shredded row arrive together.
           None was held a moment ago, so a field row one already has is a purge's leftover: @AllNew. */
        EXEC audit.usp_ShredCandidates @SourceKey = @fileAs, @AllNew = 1;

        /* What arrived, by day and operation, for Admin > Interactions. */
        MERGE audit.OperationDaily AS t
        USING (SELECT CAST(CreatedDateTime AS DATE) AS Day, ISNULL(Operation, '') AS Operation, COUNT_BIG(*) AS Records
               FROM #cand GROUP BY CAST(CreatedDateTime AS DATE), ISNULL(Operation, '')) AS s
            ON t.Day = s.Day AND t.SourceKey = @fileAs AND t.Operation = s.Operation
        WHEN MATCHED THEN UPDATE SET Records = t.Records + s.Records
        WHEN NOT MATCHED THEN INSERT (Day, SourceKey, Operation, Records) VALUES (s.Day, @fileAs, s.Operation, s.Records);

        SET @fileAs = NULL;
        IF @refiled > 0
        BEGIN
            SELECT @fileAs = MIN(FileUnder) FROM #refile WHERE FileUnder > @lastFiled;
            IF @fileAs IS NOT NULL
            BEGIN
                SET @lastFiled = @fileAs;
                TRUNCATE TABLE #cand;
                INSERT INTO #cand (RecordId, CreatedDateTime, WindowId, RecordType, Operation, OrganizationId, UserType, UserId, UserPrincipalName, Service,
                                   ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz)
                SELECT RecordId, CreatedDateTime, WindowId, RecordType, Operation, OrganizationId, UserType, UserId, UserPrincipalName, Service,
                       ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz
                FROM #refile WHERE FileUnder = @fileAs;
                /* That source's fields were found before the transaction: see there. */
                SET @step = CONCAT(FORMAT((SELECT COUNT_BIG(*) FROM #cand), 'N0'), N' of the new record(s) are filed under ', @fileAs, N', which asks for their activities by name.');
                RAISERROR(@step, 0, 1) WITH NOWAIT;
            END;
        END;
    END;

    /* Added to what the load's earlier rounds left out. */
    MERGE audit.LoadExclusion AS t
    USING (SELECT Reason, SUM(Records) AS Records FROM #out GROUP BY Reason) AS s
        ON t.LoadId = @loadId AND t.Reason = s.Reason
    WHEN MATCHED THEN UPDATE SET Records = t.Records + s.Records
    WHEN NOT MATCHED THEN INSERT (LoadId, Reason, Records) VALUES (@loadId, s.Reason, s.Records);

    /* Last, so the windows' rows are held only for an instant. In this transaction: a window is marked merged
       with its records, or neither. */
    UPDATE w
    SET MergedAttempt = r.Attempt, MergedUtc = SYSUTCDATETIME()
    FROM audit.LoadWindow AS w
    JOIN #round AS r ON r.WindowId = w.WindowId;

    IF @Partial = 1
    BEGIN
        UPDATE audit.Load
        SET RowsStaged = ISNULL(RowsStaged, 0) + @staged, RowsAdded = ISNULL(RowsAdded, 0) + @added,
            RowsAlreadyLoaded = ISNULL(RowsAlreadyLoaded, 0) + @already, RowsExcluded = ISNULL(RowsExcluded, 0) + @excluded,
            RowsExpired = ISNULL(RowsExpired, 0) + @expired
        WHERE LoadId = @loadId AND MergedUtc IS NULL;
        IF @@ROWCOUNT = 0
            THROW 50120, N'Merge refused: the load was merged by another run meanwhile.', 1;
        COMMIT TRANSACTION;
        SET @msg = CONCAT(N'Window merge: ', @roundWindows, N' window(s) of load ', @loadId, N' (', @source, N') merged during the download: ',
                          FORMAT(@staged, 'N0'), N' record(s), ', FORMAT(@added, 'N0'), N' new, ', FORMAT(@already, 'N0'), N' already loaded, ',
                          FORMAT(@excluded + @expired, 'N0'), N' left out, in ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        RETURN;
    END;

    /* The searches the load took, kept past the windows emptied below: one row per submission, at the window's last
       submission time, for the next load's 24-hour count. */
    DECLARE @searches INT, @resubmitted INT;
    SELECT @searches = COUNT(CASE WHEN Submissions > 0 THEN 1 END), @resubmitted = COUNT(CASE WHEN Submissions > 1 THEN 1 END)
    FROM audit.LoadWindow;

    INSERT INTO audit.SearchSubmission (SubmittedUtc, LoadId, SourceKey)
    SELECT w.SubmittedUtc, @loadId, @source
    FROM audit.LoadWindow AS w
    CROSS APPLY (SELECT TOP (w.Submissions) 1 AS One FROM sys.all_objects) AS n
    WHERE w.SubmittedUtc IS NOT NULL AND w.Submissions > 0;

    DELETE FROM audit.SearchSubmission WHERE SubmittedUtc < DATEADD(DAY, -2, SYSUTCDATETIME());

    UPDATE audit.Load
    SET MergedUtc = SYSUTCDATETIME(), RowsStaged = ISNULL(RowsStaged, 0) + @staged, RowsAdded = ISNULL(RowsAdded, 0) + @added,
        RowsAlreadyLoaded = ISNULL(RowsAlreadyLoaded, 0) + @already, RowsExcluded = ISNULL(RowsExcluded, 0) + @excluded,
        RowsExpired = ISNULL(RowsExpired, 0) + @expired, Searches = @searches, SearchesResubmitted = @resubmitted
    WHERE LoadId = @loadId AND MergedUtc IS NULL;
    IF @@ROWCOUNT = 0   -- cannot happen under the lock; if it ever does, nothing is appended twice
        THROW 50120, N'Merge refused: the load was merged by another run meanwhile.', 1;

    /* The load's figures: this merge's and its rounds' during the download. */
    SELECT @staged = RowsStaged, @added = RowsAdded, @already = RowsAlreadyLoaded, @excluded = RowsExcluded, @expired = RowsExpired
    FROM audit.Load WHERE LoadId = @loadId;

    COMMIT TRANSACTION;

    TRUNCATE TABLE audit.LoadStage;
    TRUNCATE TABLE audit.LoadWindow;
    TRUNCATE TABLE audit.LoadFieldScan;
    TRUNCATE TABLE audit.LoadFieldPath;

    SET @msg = CONCAT(N'Load ', @loadId, N' (', @source, N') merged: ', FORMAT(@staged, 'N0'), N' record(s) in ',
                      CONVERT(NVARCHAR(16), @start, 120), N'Z -> ', CONVERT(NVARCHAR(16), @end, 120), N'Z; ',
                      FORMAT(@added, 'N0'), N' new, ', FORMAT(@already, 'N0'), N' already loaded, ',
                      FORMAT(@excluded, 'N0'), N' left out as not relevant, ', FORMAT(@expired, 'N0'), N' past retention.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;

    SELECT @loadId AS LoadId, @source AS SourceKey, @start AS RangeStartUtc, @end AS RangeEndUtc, @staged AS RowsStaged,
           @added AS RowsAdded, @already AS RowsAlreadyLoaded, @excluded AS RowsExcluded, @expired AS RowsExpired;
END;
GO

/* ============================================================================================================
   audit.usp_CompressSearchIndex: after a load, compresses the rows of the search columnstore that are not yet.

   Every search first reads CS_AuditRecord_Search. Rows a merge adds sit in its uncompressed row groups until SQL
   Server's background task gets to them, and those are read many times more slowly (30 million rows: 15 GB
   uncompressed, 0.4 GB compressed). REORGANIZE is online: searches go on while it runs.

   Compressing each load's rows at once leaves the index in many small row groups (a third of them under 100,000
   rows on a database of 237 million records), and a search reads every group. So it also tidies: once
   @MinSmallGroups compressed row groups hold under 100,000 rows each, a plain REORGANIZE joins them into full
   ones, online as well. It does that again only when half as many more small groups have gathered than the last tidy
   left (kept in the setting SearchIndexSmallGroups), so a database whose groups cannot be joined (records split
   by day: a day's groups stay in its partition) is not reorganized after every load for nothing.

   The tidying is not timed on a very large index, and it runs inside the load. So, with the setting
   TidySearchIndex not there, it is done only while the index holds under 50 million records (and compressing is
   not turned off); TidySearchIndex = 1 does it at any size, 0 never. A database owner can also run it by hand at
   a quiet time: EXEC audit.usp_CompressSearchIndex @Tidy = 1;

   Does nothing when the index is not there. The setting CompressSearchIndex = 0 turns the compressing off,
   in audit.PipelineSetting.
   ============================================================================================================ */
CREATE OR ALTER PROCEDURE audit.usp_CompressSearchIndex
    @MinOpenRows    BIGINT = 100000,
    @MinSmallGroups INT    = 20,
    @Tidy           BIT    = NULL    -- 1: tidy now whatever the setting and the size; 0: do not; not given: as the setting says
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @msg NVARCHAR(400), @open BIGINT = 0, @t DATETIME2(7) = SYSUTCDATETIME();

    /* A field table kept as a columnstore (audit.usp_ConvertFieldTable) takes a load's rows the same way: under
       about 100,000 at a time they wait uncompressed, several times the size, until a million have gathered.
       Each such table is compressed here by the same rule. There is none unless one was converted. */
    IF audit.SettingInt(N'CompressSearchIndex', 1) <> 0
       AND EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.tables AS t ON t.object_id = i.object_id WHERE t.schema_id = SCHEMA_ID(N'shred') AND i.type = 5)
    BEGIN
        DECLARE @fieldTable SYSNAME, @fieldIndex SYSNAME, @fieldOpen BIGINT, @sql NVARCHAR(MAX);
        DECLARE fieldStores CURSOR LOCAL STATIC FOR
            SELECT t.name, i.name, SUM(g.total_rows)
            FROM sys.indexes AS i
            JOIN sys.tables AS t ON t.object_id = i.object_id
            JOIN sys.dm_db_column_store_row_group_physical_stats AS g ON g.object_id = i.object_id AND g.index_id = i.index_id
            WHERE t.schema_id = SCHEMA_ID(N'shred') AND i.type = 5 AND g.state_desc IN (N'OPEN', N'CLOSED')
            GROUP BY t.name, i.name
            HAVING SUM(g.total_rows) >= @MinOpenRows
            ORDER BY t.name;
        OPEN fieldStores;
        FETCH NEXT FROM fieldStores INTO @fieldTable, @fieldIndex, @fieldOpen;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @t = SYSUTCDATETIME();
            SET @sql = N'ALTER INDEX ' + QUOTENAME(@fieldIndex) + N' ON shred.' + QUOTENAME(@fieldTable) + N' REORGANIZE WITH (COMPRESS_ALL_ROW_GROUPS = ON);';
            EXEC sys.sp_executesql @sql;
            SET @msg = CONCAT(N'Field table shred.', QUOTENAME(@fieldTable), N': ', FORMAT(@fieldOpen, 'N0'), N' row(s) not yet compressed, compressed in ',
                              DATEDIFF(SECOND, @t, SYSUTCDATETIME()), N' s.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            FETCH NEXT FROM fieldStores INTO @fieldTable, @fieldIndex, @fieldOpen;
        END;
        CLOSE fieldStores;
        DEALLOCATE fieldStores;
        SET @t = SYSUTCDATETIME();
    END;

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'CS_AuditRecord_Search') RETURN;

    IF audit.SettingInt(N'CompressSearchIndex', 1) <> 0
    BEGIN
        SELECT @open = ISNULL(SUM(g.total_rows), 0)
        FROM sys.dm_db_column_store_row_group_physical_stats AS g
        JOIN sys.indexes AS i ON i.object_id = g.object_id AND i.index_id = g.index_id
        WHERE g.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = N'CS_AuditRecord_Search' AND g.state_desc IN (N'OPEN', N'CLOSED');
        IF @open >= @MinOpenRows
        BEGIN
            SET @msg = CONCAT(N'Search index: compressing ', FORMAT(@open, 'N0'), N' record(s) not yet compressed (searches go on meanwhile)...');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            ALTER INDEX CS_AuditRecord_Search ON audit.AuditRecord REORGANIZE WITH (COMPRESS_ALL_ROW_GROUPS = ON);
            SET @msg = CONCAT(N'Search index: compressed in ', DATEDIFF(SECOND, @t, SYSUTCDATETIME()), N' s.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
    END;

    DECLARE @tidySetting INT = ISNULL(CAST(@Tidy AS INT), audit.SettingInt(N'TidySearchIndex', -1));   -- -1: not set
    IF @tidySetting = 0 RETURN;
    IF @tidySetting = -1 AND audit.SettingInt(N'CompressSearchIndex', 1) = 0 RETURN;   -- an index left alone on purpose stays alone
    DECLARE @small INT = 0, @groups INT = 0, @held BIGINT = 0, @left INT = audit.SettingInt(N'SearchIndexSmallGroups', 0);
    SELECT @groups = COUNT(*), @held = ISNULL(SUM(g.total_rows), 0),
           @small = ISNULL(SUM(CASE WHEN g.total_rows - ISNULL(g.deleted_rows, 0) < 100000 THEN 1 ELSE 0 END), 0)
    FROM sys.dm_db_column_store_row_group_physical_stats AS g
    JOIN sys.indexes AS i ON i.object_id = g.object_id AND i.index_id = g.index_id
    WHERE g.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = N'CS_AuditRecord_Search' AND g.state_desc = N'COMPRESSED';
    IF @tidySetting = -1 AND @held >= 50000000
    BEGIN
        IF @small >= @MinSmallGroups AND @small >= @left + @MinSmallGroups / 2
        BEGIN
            SET @msg = CONCAT(N'Search index: ', @small, N' of its ', @groups, N' row groups hold under 100,000 records. Not joined by the load on an index this large: run EXEC audit.usp_CompressSearchIndex @Tidy = 1; at a quiet time, or set TidySearchIndex to 1.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        RETURN;
    END;
    /* Fewer small groups than the last tidy left (a purge emptied some): remember the lower count, or the next
       tidy would wait for groups that are no longer there. */
    IF @small < @left
    BEGIN
        UPDATE audit.PipelineSetting SET Value = CONVERT(NVARCHAR(20), @small), UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME() WHERE Name = N'SearchIndexSmallGroups';
        SET @left = @small;
    END;
    IF @small < @MinSmallGroups OR @small < @left + @MinSmallGroups / 2 RETURN;

    SET @t = SYSUTCDATETIME();
    SET @msg = CONCAT(N'Search index: ', @small, N' of its ', @groups, N' row groups hold under 100,000 records; joining them (searches go on meanwhile)...');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    ALTER INDEX CS_AuditRecord_Search ON audit.AuditRecord REORGANIZE;

    SELECT @groups = COUNT(*), @left = ISNULL(SUM(CASE WHEN g.total_rows - ISNULL(g.deleted_rows, 0) < 100000 THEN 1 ELSE 0 END), 0)
    FROM sys.dm_db_column_store_row_group_physical_stats AS g
    JOIN sys.indexes AS i ON i.object_id = g.object_id AND i.index_id = g.index_id
    WHERE g.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.name = N'CS_AuditRecord_Search' AND g.state_desc = N'COMPRESSED';
    MERGE audit.PipelineSetting WITH (HOLDLOCK) AS s
    USING (SELECT N'SearchIndexSmallGroups' AS Name, CONVERT(NVARCHAR(20), @left) AS Value) AS v ON s.Name = v.Name
    WHEN MATCHED THEN UPDATE SET Value = v.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
    WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (v.Name, v.Value);
    SET @msg = CONCAT(N'Search index: tidied in ', DATEDIFF(SECOND, @t, SYSUTCDATETIME()), N' s: ', @groups, N' row groups, ', @left, N' of them small.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
END;
GO

/* ============================================================================================================
   audit.usp_RepairRecordUser: gives records loaded before 1.1.14 the person their own JSON names.

   Until 1.1.14 a record's person was the audit search's userId, and the UserId inside the record only when that
   was empty. For SharePoint the search's value can be the directory key (i:0h.f|membership|...@live.com), so the
   site showed, and searched by, a name nobody has. New loads take the record's own UserId. This brings the records
   already held into line, from the source's field table (shred.<source>.UserId), an hour of records at a time,
   each hour its own transaction with its own line of progress: cancelling it undoes one hour at most, a run after
   that carries on where it stopped, and searches go on meanwhile. A whole day in one transaction took half an hour
   on a busy SharePoint day, and cancelling it took as long to undo.

   @WhatIf = 1 (the default) counts what would change, a day at a time, and changes nothing.
   @StopAfterMinutes ends the run by itself at the first hour that starts after that many minutes.
   It refuses to change anything while a load is unfinished (audit.Load has a row with no MergedUtc), because a
   merge and this write the same table, and a load merges its windows in rounds while it still downloads. It
   stops the same way, between two hours, if a load starts meanwhile. @EvenWithUnfinishedLoad = 1 overrides, for
   a load that was stopped and will not be resumed meanwhile. Counting (@WhatIf = 1) is never refused.
   ============================================================================================================ */
CREATE OR ALTER PROCEDURE audit.usp_RepairRecordUser
    @SourceKey        VARCHAR(32) = NULL,
    @WhatIf           BIT = 1,
    @StopAfterMinutes INT = NULL,
    @EvenWithUnfinishedLoad BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @src VARCHAR(32), @table SYSNAME, @col SYSNAME, @sql NVARCHAR(MAX), @msg NVARCHAR(400), @n BIGINT, @total BIGINT = 0;
    DECLARE @from DATETIME2(0), @to DATETIME2(0), @last DATETIME2(0), @began DATETIME2(7) = SYSUTCDATETIME(), @stopped TINYINT = 0;
    /* A value given as NULL is the safe default, never a way past the check. */
    SET @WhatIf = ISNULL(@WhatIf, 1);
    SET @EvenWithUnfinishedLoad = ISNULL(@EvenWithUnfinishedLoad, 0);
    IF @WhatIf = 0 AND @EvenWithUnfinishedLoad = 0 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
        THROW 50151, N'A load is unfinished (audit.Load has a row with no MergedUtc). Run this when no load is running, or pass @EvenWithUnfinishedLoad = 1 for a load that will not run meanwhile. Nothing was changed.', 1;
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT f.SourceKey, t.TableName, f.ColumnName
        FROM audit.ShredField AS f
        JOIN audit.ShredTable AS t ON t.TableId = f.TableId
        WHERE f.Element = N'UserId' AND f.Status = 'Column' AND t.Element = N'' AND t.Status = 'Table'
          AND (NULLIF(@SourceKey, '') IS NULL OR f.SourceKey = @SourceKey)
          AND OBJECT_ID(N'shred.' + QUOTENAME(t.TableName)) IS NOT NULL;
    OPEN c;
    FETCH NEXT FROM c INTO @src, @table, @col;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @from = MIN(CreatedUtc), @last = MAX(CreatedUtc) FROM audit.AuditRecord WHERE SourceKey = @src;
        SET @from = CASE WHEN @WhatIf = 1 THEN CAST(CAST(@from AS DATE) AS DATETIME2(0)) ELSE DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', @from), CAST('2000-01-01' AS DATETIME2(0))) END;
        WHILE @from IS NOT NULL AND @from <= @last
        BEGIN
            IF @StopAfterMinutes IS NOT NULL AND DATEDIFF(SECOND, @began, SYSUTCDATETIME()) >= @StopAfterMinutes * 60
            BEGIN
                SET @stopped = 1;
                BREAK;
            END;
            /* A load that started meanwhile merges into the same table: stop here, between two hours, and let it run. */
            IF @WhatIf = 0 AND @EvenWithUnfinishedLoad = 0 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
            BEGIN
                SET @stopped = 2;
                BREAK;
            END;
            SET @to = CASE WHEN @WhatIf = 1 THEN DATEADD(DAY, 1, @from) ELSE DATEADD(HOUR, 1, @from) END;
            SET @sql = CASE WHEN @WhatIf = 1 THEN N'SELECT @n = COUNT_BIG(*)' ELSE N'UPDATE a SET a.UserId = s.' + QUOTENAME(@col) END + N'
FROM audit.AuditRecord AS a
JOIN shred.' + QUOTENAME(@table) + N' AS s ON s.CreatedUtc = a.CreatedUtc AND s.RecordId = a.RecordId
WHERE a.CreatedUtc >= @d AND a.CreatedUtc < @e AND a.SourceKey = @src
  AND NULLIF(s.' + QUOTENAME(@col) + N', N'''') IS NOT NULL AND (a.UserId IS NULL OR a.UserId <> LEFT(s.' + QUOTENAME(@col) + N', 512));' +
                CASE WHEN @WhatIf = 1 THEN N'' ELSE N' SET @n = @@ROWCOUNT;' END;
            SET @n = 0;
            EXEC sys.sp_executesql @sql, N'@d DATETIME2(0), @e DATETIME2(0), @src VARCHAR(32), @n BIGINT OUTPUT', @d = @from, @e = @to, @src = @src, @n = @n OUTPUT;
            IF @n > 0
            BEGIN
                SET @total += @n;
                SET @msg = CONCAT(@src, N' ', LEFT(CONVERT(NVARCHAR(16), @from, 120), CASE WHEN @WhatIf = 1 THEN 10 ELSE 16 END), N': ', FORMAT(@n, 'N0'),
                    CASE WHEN @WhatIf = 1 THEN N' record(s) would be given their own UserId.' ELSE CONCAT(N' record(s) given their own UserId; ', FORMAT(@total, 'N0'), N' so far in ', DATEDIFF(MINUTE, @began, SYSUTCDATETIME()), N' min.') END);
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END;
            SET @from = @to;
        END;
        IF @stopped > 0 BREAK;
        FETCH NEXT FROM c INTO @src, @table, @col;
    END;
    CLOSE c; DEALLOCATE c;
    SET @msg = CONCAT(FORMAT(@total, 'N0'), CASE WHEN @WhatIf = 1 THEN N' record(s) would change. Run it with @WhatIf = 0 to change them.' ELSE N' record(s) changed.' END,
        CASE WHEN @stopped = 1 THEN CONCAT(N' Stopped after ', @StopAfterMinutes, N' minute(s) as asked: run it again to carry on.')
             WHEN @stopped = 2 THEN N' Stopped: a load has started. Run it again when no load is unfinished.' ELSE N'' END);
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    SELECT @total AS Records, @WhatIf AS WhatIf, CAST(CASE WHEN @stopped > 0 THEN 1 ELSE 0 END AS BIT) AS Stopped;
END;
GO

/*  audit.usp_RefileRecordsByOperation: moves records already held to the source that asks for their activity by name.

    The merge files new records that way once the setting SourcesFiledByOperation names a source (see
    audit.SourceOperationClaim); this does the same for the records held from before. Run by hand, by a database
    owner, while no load runs.

    @WhatIf = 1 (the default) changes nothing and returns what would move: the source a record is under, the
    source it would go to, the activity, and the number of records.

    @WhatIf = 0 moves them, @BatchRows at a time, each batch one transaction under the merge's lock: the
    record's source is changed, its rows leave the old source's field tables and are made in the new source's
    from the record's own JSON, and the daily counts follow. A record is under one source before, during and
    after. Stopped part-way, it leaves whole batches moved; run it again for the rest. Nothing is downloaded and
    nothing is deleted. Returns the same rows, with the records moved. */
CREATE OR ALTER PROCEDURE audit.usp_RefileRecordsByOperation
    @WhatIf    BIT = 1,
    @BatchRows INT = 20000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @WhatIf = ISNULL(@WhatIf, 1);
    IF @BatchRows IS NULL OR @BatchRows < 100 OR @BatchRows > 1000000 SET @BatchRows = 20000;
    DECLARE @msg NVARCHAR(600);

    IF NOT EXISTS (SELECT 1 FROM audit.SourceOperationClaim())
    BEGIN
        RAISERROR(N'Nothing to do: no source is asked to hold records by their activity. Set SourcesFiledByOperation in audit.PipelineSetting to the source''s key (N''CopilotStudio''); the source must be switched on and made of activity names alone.', 0, 1) WITH NOWAIT;
        RETURN;
    END;

    DROP TABLE IF EXISTS #move;
    SELECT a.SourceKey AS FromSource, k.SourceKey AS ToSource, a.Operation, COUNT_BIG(*) AS Records
    INTO #move
    FROM audit.SourceOperationClaim() AS k
    JOIN audit.AuditRecord AS a ON a.Operation = k.Operation
    WHERE a.SourceKey <> k.SourceKey
    GROUP BY a.SourceKey, k.SourceKey, a.Operation;

    IF @WhatIf = 1
    BEGIN
        SELECT FromSource, ToSource, Operation, Records, CAST(0 AS BIT) AS Moved FROM #move ORDER BY FromSource, ToSource, Operation;
        RETURN;
    END;
    IF EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
        THROW 50190, N'Nothing was changed: a load is unfinished (audit.Load has a row with no MergedUtc). Move records when no load is running.', 1;
    IF @@TRANCOUNT > 0
        THROW 50191, N'Nothing was changed: run this outside a transaction; it commits a batch at a time.', 1;

    CREATE TABLE #cand (CreatedDateTime DATETIME2(7) NOT NULL, RecordId VARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, AuditDataGz VARBINARY(MAX) NULL,
                        Operation VARCHAR(128) COLLATE DATABASE_DEFAULT NULL, PRIMARY KEY (CreatedDateTime, RecordId));
    DECLARE @from VARCHAR(32), @to VARCHAR(32), @n BIGINT, @lock INT, @shred NVARCHAR(MAX), @total BIGINT = 0;
    DECLARE pairs CURSOR LOCAL STATIC FOR SELECT DISTINCT FromSource, ToSource FROM #move ORDER BY FromSource, ToSource;
    OPEN pairs;
    FETCH NEXT FROM pairs INTO @from, @to;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* The old source's field tables: the record's own, and one for each list. */
        SET @shred = N'';
        SELECT @shred += N'DELETE s FROM shred.' + QUOTENAME(t.name) + N' AS s JOIN #cand AS b ON b.CreatedDateTime = s.CreatedUtc AND b.RecordId = s.RecordId;' + NCHAR(10)
        FROM sys.tables AS t
        WHERE t.schema_id = SCHEMA_ID(N'shred') AND (t.name = @from OR t.name LIKE REPLACE(@from, N'_', N'[_]') + N'[_][_]%')
          AND COL_LENGTH(N'shred.' + QUOTENAME(t.name), N'RecordId') IS NOT NULL AND COL_LENGTH(N'shred.' + QUOTENAME(t.name), N'CreatedUtc') IS NOT NULL;

        WHILE 1 = 1
        BEGIN
            TRUNCATE TABLE #cand;
            INSERT INTO #cand (CreatedDateTime, RecordId, AuditDataGz, Operation)
            SELECT TOP (@BatchRows) a.CreatedUtc, a.RecordId, a.AuditDataGz, a.Operation
            FROM audit.SourceOperationClaim() AS k
            JOIN audit.AuditRecord AS a ON a.Operation = k.Operation
            WHERE a.SourceKey = @from AND k.SourceKey = @to;
            SET @n = @@ROWCOUNT;
            IF @n = 0 BREAK;

            /* The new source's fields, from these records; a column it adds is added before the transaction. */
            EXEC audit.usp_DiscoverShredField @SourceKey = @to, @FromCand = 1, @CountSeen = 0;

            BEGIN TRANSACTION;
            EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 60000;
            IF @lock < 0 THROW 50192, N'Stopped: a merge is running. The batches moved so far stay moved; run this again when the load has ended.', 1;

            UPDATE a SET SourceKey = @to
            FROM audit.AuditRecord AS a
            JOIN #cand AS b ON b.CreatedDateTime = a.CreatedUtc AND b.RecordId = a.RecordId
            WHERE a.SourceKey = @from;
            /* A record the purge took meanwhile is not shredded anew. */
            IF @@ROWCOUNT <> @n
                DELETE b FROM #cand AS b
                WHERE NOT EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.CreatedUtc = b.CreatedDateTime AND a.RecordId = b.RecordId AND a.SourceKey = @to);

            IF @shred <> N'' EXEC sys.sp_executesql @shred;
            EXEC audit.usp_ShredCandidates @SourceKey = @to, @AllNew = 1;   -- none of them was this source's until now

            UPDATE t SET Records = CASE WHEN t.Records > s.Records THEN t.Records - s.Records ELSE 0 END
            FROM audit.OperationDaily AS t
            JOIN (SELECT CAST(CreatedDateTime AS DATE) AS Day, ISNULL(Operation, '') AS Operation, COUNT_BIG(*) AS Records
                  FROM #cand GROUP BY CAST(CreatedDateTime AS DATE), ISNULL(Operation, '')) AS s
              ON t.Day = s.Day AND t.SourceKey = @from AND t.Operation = s.Operation;
            MERGE audit.OperationDaily AS t
            USING (SELECT CAST(CreatedDateTime AS DATE) AS Day, ISNULL(Operation, '') AS Operation, COUNT_BIG(*) AS Records
                   FROM #cand GROUP BY CAST(CreatedDateTime AS DATE), ISNULL(Operation, '')) AS s
                ON t.Day = s.Day AND t.SourceKey = @to AND t.Operation = s.Operation
            WHEN MATCHED THEN UPDATE SET Records = t.Records + s.Records
            WHEN NOT MATCHED THEN INSERT (Day, SourceKey, Operation, Records) VALUES (s.Day, @to, s.Operation, s.Records);
            COMMIT TRANSACTION;

            SET @total += @n;
            SET @msg = CONCAT(N'  ', FORMAT(@total, 'N0'), N' record(s) moved so far (', @from, N' to ', @to, N').');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        FETCH NEXT FROM pairs INTO @from, @to;
    END;
    CLOSE pairs;
    DEALLOCATE pairs;

    SELECT FromSource, ToSource, Operation, Records, CAST(1 AS BIT) AS Moved FROM #move ORDER BY FromSource, ToSource, Operation;
END;
GO
