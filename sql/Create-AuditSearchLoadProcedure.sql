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
           - records older than the retention boundary (audit.RetentionCutoffUtc);
           - records of another service than the source requires. This is the
             exact check behind the search's service filter;
           - records on a personal (OneDrive) site, where the source leaves
             them out (audit.Source.ExcludePersonalSites): Microsoft files
             some of them under the service SharePoint;
           - records an enabled exclusion rule matches.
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

    DROP TABLE IF EXISTS #cand;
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

    /* The fields the search needs from each record's JSON. The engine reads them as it downloads (Extracted = 1);
       a record it left alone (staged by an older engine, or one whose JSON it could not be sure SQL Server reads the
       same way) is decompressed and read here, as every record used to be. TABLOCK lets the insert run in parallel. */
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
    WITH d AS (SELECT ROW_NUMBER() OVER (PARTITION BY RecordId ORDER BY WindowId DESC) AS rn FROM #cand)
    DELETE FROM d WHERE rn > 1;

    DECLARE @staged BIGINT = (SELECT COUNT_BIG(*) FROM #cand);

    /* ---- 3. What is left out ---------------------------------------------- */

    DROP TABLE IF EXISTS #out;
    CREATE TABLE #out (Reason NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL, Records BIGINT NOT NULL);

    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    DELETE FROM #cand WHERE CreatedDateTime < @cutoff;
    DECLARE @expired BIGINT = @@ROWCOUNT;

    /* Another service than the source requires, by the record's own service. A record that names no service is
       kept: the search asked for the source's service, and nothing says the record is anything else. */
    SELECT @required = RequiredService FROM audit.Source WHERE SourceKey = @source;
    IF @required IS NOT NULL
    BEGIN
        INSERT INTO #out (Reason, Records)
        SELECT LEFT(CONCAT(N'Service: ', Service), 200), COUNT_BIG(*)
        FROM #cand
        WHERE Service IS NOT NULL AND Service <> @required
        GROUP BY Service;

        DELETE FROM #cand WHERE Service IS NOT NULL AND Service <> @required;
    END;

    /* Records on a personal (OneDrive) site, where the source leaves them out: the host of the record's site, or
       with no site of its item, holds -my.sharepoint (as contoso-my.sharepoint.com, or -my.sharepoint-mil.us). Microsoft files some of these under the
       service SharePoint, so the test above keeps them. The same test as audit.usp_RemoveLeftOutRecords. */
    IF EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = @source AND ExcludePersonalSites = 1)
    BEGIN
        DELETE c
        FROM #cand AS c
        CROSS APPLY (SELECT ISNULL(c.Location, c.ObjectId) AS Address) AS x
        WHERE x.Address LIKE N'https://%-my.sharepoint[.-]%'
          AND CHARINDEX(N'-my.sharepoint', x.Address) < CHARINDEX(N'/', x.Address + N'/', 9);   -- in the host, not later in the address
        DECLARE @personal BIGINT = @@ROWCOUNT;
        IF @personal > 0
            INSERT INTO #out (Reason, Records) VALUES (N'Site: OneDrive personal site', @personal);
    END;

    /* Exclusion rules, one at a time in RuleId order, so each record is counted under the first rule that matches it. */
    DECLARE @ruleId INT, @field VARCHAR(16), @value NVARCHAR(512), @n BIGINT;
    DECLARE rules CURSOR LOCAL FAST_FORWARD FOR
        SELECT RuleId, Field, MatchValue FROM audit.ExclusionRule
        WHERE Enabled = 1 AND (SourceKey IS NULL OR SourceKey = @source)
        ORDER BY RuleId;
    OPEN rules;
    FETCH NEXT FROM rules INTO @ruleId, @field, @value;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        DELETE FROM #cand
        WHERE (@field = 'UserId'     AND UserId     = @value)
           OR (@field = 'Operation'  AND Operation  = @value)
           OR (@field = 'UserType'   AND UserType   = @value)
           OR (@field = 'RecordType' AND RecordType = @value);
        SET @n = @@ROWCOUNT;
        IF @n > 0
            INSERT INTO #out (Reason, Records) VALUES (LEFT(CONCAT(N'Rule ', @ruleId, N': ', @field, N' = ', @value), 200), @n);
        FETCH NEXT FROM rules INTO @ruleId, @field, @value;
    END;
    CLOSE rules;
    DEALLOCATE rules;

    DECLARE @excluded BIGINT = ISNULL((SELECT SUM(Records) FROM #out), 0);

    SET @step = CONCAT(N'Merge step 3 of 5: ', FORMAT(@staged, 'N0'), N' record(s) read; ', FORMAT(@excluded + @expired, 'N0'),
                       N' left out. Checking which are already held (', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;

    /* ---- 4. Skip what is already there ------------------------------------ */

    /* Split by day, a record is its RecordId at its time: the index on RecordId holds the day too, and looking a
       RecordId up without its time would read every day's partition for every record. */
    DECLARE @already BIGINT;
    IF EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
               WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.type = 'PS')
    BEGIN
        DELETE c
        FROM #cand AS c
        WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.CreatedUtc = c.CreatedDateTime AND a.RecordId = c.RecordId);
        SET @already = @@ROWCOUNT;
    END
    ELSE
    BEGIN
        DELETE c
        FROM #cand AS c
        WHERE EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.RecordId = c.RecordId);
        SET @already = @@ROWCOUNT;
    END;
    DECLARE @added BIGINT = (SELECT COUNT_BIG(*) FROM #cand);

    SET @step = CONCAT(N'Merge step 4 of 5: adding ', FORMAT(@added, 'N0'), N' new record(s) (', FORMAT(@already, 'N0'),
                       N' already held; ', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;

    /* ---- 5. Append, in the same transaction ------------------------------- */

    INSERT INTO audit.AuditRecord
        (CreatedUtc, RecordId, SourceKey, RecordType, Operation, Service, OrganizationId, UserType, UserId, UserPrincipalName,
         ObjectId, ClientIp, AdministrativeUnits, ItemName, Location, ResultStatus, AuditDataGz, LoadId)
    SELECT c.CreatedDateTime, c.RecordId, @source, c.RecordType, c.Operation, c.Service, c.OrganizationId, c.UserType, c.UserId,
           c.UserPrincipalName, c.ObjectId, c.ClientIp, c.AdministrativeUnits, c.ItemName, c.Location, c.ResultStatus,
           c.AuditDataGz, @loadId
    FROM #cand AS c;

    SET @step = CONCAT(N'Merge step 5 of 5: making every field of the new records searchable (', DATEDIFF(SECOND, @t0, SYSUTCDATETIME()), N' s so far).');
    IF @Partial = 0 RAISERROR(@step, 0, 1) WITH NOWAIT;

    /* The same records, every element a column. In this transaction: a record and its shredded row arrive together. */
    EXEC audit.usp_ShredCandidates @SourceKey = @source;

    /* What arrived, by day and operation, for Admin > Interactions. */
    MERGE audit.OperationDaily AS t
    USING (SELECT CAST(CreatedDateTime AS DATE) AS Day, ISNULL(Operation, '') AS Operation, COUNT_BIG(*) AS Records
           FROM #cand GROUP BY CAST(CreatedDateTime AS DATE), ISNULL(Operation, '')) AS s
        ON t.Day = s.Day AND t.SourceKey = @source AND t.Operation = s.Operation
    WHEN MATCHED THEN UPDATE SET Records = t.Records + s.Records
    WHEN NOT MATCHED THEN INSERT (Day, SourceKey, Operation, Records) VALUES (s.Day, @source, s.Operation, s.Records);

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
   @StopAfterMinutes ends the run by itself at the first hour that starts after that many minutes, so it can be
   fitted into a load's download. Run it while no load merges: a merge and this write the same table.
   ============================================================================================================ */
CREATE OR ALTER PROCEDURE audit.usp_RepairRecordUser
    @SourceKey        VARCHAR(32) = NULL,
    @WhatIf           BIT = 1,
    @StopAfterMinutes INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @src VARCHAR(32), @table SYSNAME, @col SYSNAME, @sql NVARCHAR(MAX), @msg NVARCHAR(400), @n BIGINT, @total BIGINT = 0;
    DECLARE @from DATETIME2(0), @to DATETIME2(0), @last DATETIME2(0), @began DATETIME2(7) = SYSUTCDATETIME(), @stopped BIT = 0;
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
        IF @stopped = 1 BREAK;
        FETCH NEXT FROM c INTO @src, @table, @col;
    END;
    CLOSE c; DEALLOCATE c;
    SET @msg = CONCAT(FORMAT(@total, 'N0'), CASE WHEN @WhatIf = 1 THEN N' record(s) would change. Run it with @WhatIf = 0 to change them.' ELSE N' record(s) changed.' END,
        CASE WHEN @stopped = 1 THEN CONCAT(N' Stopped after ', @StopAfterMinutes, N' minute(s) as asked: run it again to carry on.') ELSE N'' END);
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    SELECT @total AS Records, @WhatIf AS WhatIf, @stopped AS Stopped;
END;
GO
