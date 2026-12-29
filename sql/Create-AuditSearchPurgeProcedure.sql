/*
    audit.usp_PurgeAuditSearch
    ------------------------------------------------------------------------
    Deletes every record older than the retention boundary
    (audit.RetentionCutoffUtc(): RetentionDays, 180 unless set), by the record's
    own time in UTC. The pipeline runs it after every load.

    @WhatIf defaults to 1: it counts what would go and deletes nothing. The
    pipeline passes 0.

    Deletes in batches from the old end of the clustered key, each its own
    transaction, so a purge that is stopped keeps what it did and the next one
    carries on: there is nothing to roll back and nothing to repair. A run
    behind by many days works through them the same way.

    Also removes, once nothing refers to them: load rows older than 90 days
    with their exclusion counts, and pipeline and purge run rows older than 90
    days. The site's own access log has its own retention (app.usp_PurgeAccessLog).
*/
SET NOCOUNT ON;
GO

CREATE OR ALTER PROCEDURE audit.usp_PurgeAuditSearch
    @WhatIf     BIT = 1,
    @BatchRows  INT = 20000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @BatchRows IS NULL OR @BatchRows < 100 SET @BatchRows = 100;

    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    DECLARE @days INT = DATEDIFF(DAY, @cutoff, SYSUTCDATETIME());
    DECLARE @deleted BIGINT = 0, @n INT = 1, @purgeId INT, @msg NVARCHAR(400);

    INSERT INTO audit.PurgeRun (CutoffUtc, RetentionDays, WhatIf) VALUES (@cutoff, @days, @WhatIf);
    SET @purgeId = SCOPE_IDENTITY();

    IF @WhatIf = 1
    BEGIN
        SELECT @deleted = COUNT_BIG(*) FROM audit.AuditRecord WHERE CreatedUtc < @cutoff OPTION (RECOMPILE);
        UPDATE audit.PurgeRun SET EndedUtc = SYSUTCDATETIME(), RecordsDeleted = @deleted WHERE PurgeId = @purgeId;
        SET @msg = CONCAT(N'Report only: ', FORMAT(@deleted, 'N0'), N' record(s) are older than ', CONVERT(NVARCHAR(16), @cutoff, 120),
                          N'Z (', @days, N' days). Pass @WhatIf = 0 to delete them.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        SELECT @purgeId AS PurgeId, @cutoff AS CutoffUtc, @deleted AS RecordsDeleted, @WhatIf AS WhatIf;
        RETURN;
    END;

    /* Where the records are split by day (audit.usp_PartitionByDay): the days wholly past retention are emptied
       at once, the record table first and then each field table, and their partitions folded away. It needs each
       table to itself for a moment; if a search holds one for a minute, or an index someone added is not split
       by day, the rows are deleted in batches below, as in a database not split. */
    DECLARE @dayStart DATETIME2(7) = CAST(CAST(@cutoff AS DATE) AS DATETIME2(7)), @k INT, @emptied BIGINT = 0, @sqlp NVARCHAR(MAX), @tname NVARCHAR(300);
    IF EXISTS (SELECT 1 FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
               WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay')
    BEGIN
        BEGIN TRY
            DECLARE @ahead DATETIME2(7) = DATEADD(DAY, 7, SYSUTCDATETIME());
            EXEC audit.usp_EnsureDayPartition @FromUtc = @dayStart, @ToUtc = @ahead;     -- every day from the boundary to a week ahead
            /* Partitions 1 to @k hold only days before the boundary's day. Asked in its own batch: the function is
               not there in a database not split. */
            EXEC sys.sp_executesql N'SELECT @k = $PARTITION.pfAuditDay(@d) - 1;', N'@d DATETIME2(7), @k INT OUTPUT', @dayStart, @k OUTPUT;
            IF @k >= 1
            BEGIN
                SET LOCK_TIMEOUT 60000;
                DECLARE dayTables CURSOR LOCAL FAST_FORWARD FOR
                    SELECT QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name)
                    FROM sys.tables AS t
                    JOIN sys.indexes AS i ON i.object_id = t.object_id AND i.index_id = 1
                    JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                    WHERE d.name = N'psAuditDay' AND (t.schema_id = SCHEMA_ID(N'shred') OR t.object_id = OBJECT_ID(N'audit.AuditRecord'))
                      AND EXISTS (SELECT 1 FROM sys.partitions AS p WHERE p.object_id = t.object_id AND p.index_id = 1 AND p.partition_number <= @k AND p.rows > 0)
                    ORDER BY CASE WHEN t.object_id = OBJECT_ID(N'audit.AuditRecord') THEN 0 ELSE 1 END, t.name;
                OPEN dayTables;
                FETCH NEXT FROM dayTables INTO @tname;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    IF @tname = N'[audit].[AuditRecord]'
                        SET @emptied = ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WHERE p.object_id = OBJECT_ID(N'audit.AuditRecord') AND p.index_id = 1 AND p.partition_number <= @k), 0);
                    SET @sqlp = N'TRUNCATE TABLE ' + @tname + N' WITH (PARTITIONS (1 TO ' + CAST(@k AS NVARCHAR(10)) + N'));';
                    EXEC sys.sp_executesql @sqlp;
                    IF @tname = N'[audit].[AuditRecord]'
                    BEGIN
                        SET @deleted += @emptied;
                        UPDATE audit.PurgeRun SET RecordsDeleted = @deleted WHERE PurgeId = @purgeId;
                    END;
                    FETCH NEXT FROM dayTables INTO @tname;
                END;
                CLOSE dayTables;
                DEALLOCATE dayTables;

                /* The emptied days' partitions, folded into the first: the count of partitions stays near the retention. */
                DECLARE @v DATETIME2(7);
                WHILE 1 = 1
                BEGIN
                    SET @v = (SELECT MIN(CAST(v.value AS DATETIME2(7))) FROM sys.partition_range_values AS v
                              JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = N'pfAuditDay');
                    IF @v IS NULL OR @v >= @dayStart BREAK;
                    ALTER PARTITION FUNCTION pfAuditDay() MERGE RANGE (@v);
                END;
                SET LOCK_TIMEOUT -1;
                IF @emptied > 0
                BEGIN
                    SET @msg = CONCAT(N'Whole days past retention emptied at once: ', FORMAT(@emptied, 'N0'), N' record(s).');
                    RAISERROR(@msg, 0, 1) WITH NOWAIT;
                END;
            END;
        END TRY
        BEGIN CATCH
            SET LOCK_TIMEOUT -1;
            IF CURSOR_STATUS('local', 'dayTables') >= 0 CLOSE dayTables;
            IF CURSOR_STATUS('local', 'dayTables') >= -1 DEALLOCATE dayTables;
            SET @msg = LEFT(CONCAT(N'The days past retention could not be emptied at once, so their rows are deleted in batches: ', ERROR_MESSAGE()), 400);
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END CATCH;
    END;

    WHILE @n > 0
    BEGIN
        DELETE TOP (@BatchRows) FROM audit.AuditRecord WHERE CreatedUtc < @cutoff OPTION (RECOMPILE);
        SET @n = @@ROWCOUNT;
        SET @deleted += @n;
        UPDATE audit.PurgeRun SET RecordsDeleted = @deleted WHERE PurgeId = @purgeId;   -- a stopped purge shows how far it got
    END;

    /* The shredded rows of the same records, table by table. After the records, so a purge stopped part-way leaves
       shredded rows without a record (which no search can reach: every search starts from the record) and never
       a record that claims fields it has lost. */
    DECLARE @shredTable NVARCHAR(300), @shredSql NVARCHAR(MAX), @shredDeleted BIGINT = 0;
    DECLARE shredTables CURSOR LOCAL FAST_FORWARD FOR
        SELECT N'shred.' + QUOTENAME(t.name) FROM sys.tables AS t WHERE t.schema_id = SCHEMA_ID(N'shred') ORDER BY t.name;
    OPEN shredTables;
    FETCH NEXT FROM shredTables INTO @shredTable;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @shredSql = N'DELETE TOP (@BatchRows) FROM ' + @shredTable + N' WHERE CreatedUtc < @cutoff OPTION (RECOMPILE); SET @n = @@ROWCOUNT;';
        SET @n = 1;
        WHILE @n > 0
        BEGIN
            EXEC sys.sp_executesql @shredSql, N'@BatchRows INT, @cutoff DATETIME2(0), @n INT OUTPUT', @BatchRows, @cutoff, @n OUTPUT;
            SET @shredDeleted += @n;
        END;
        FETCH NEXT FROM shredTables INTO @shredTable;
    END;
    CLOSE shredTables;
    DEALLOCATE shredTables;

    /* Whole days past retention leave the daily counts. */
    DELETE FROM audit.OperationDaily WHERE Day < CAST(@cutoff AS DATE);

    /* The day the boundary falls in keeps only its records after the boundary: counted again from the records, as
       the merge's counts include the hours just deleted. Without it Admin > Health kept counting a day of records
       that were gone (a first load at the retention line showed records held and none to search). One day of
       records, read from the columnstore; it also mends counts left wrong by an earlier purge. */
    DECLARE @day DATE = CAST(@cutoff AS DATE);
    DECLARE @dayEnd DATETIME2(0) = DATEADD(DAY, 1, CAST(@day AS DATETIME2(0)));
    BEGIN TRANSACTION;
        DELETE FROM audit.OperationDaily WHERE Day = @day;
        INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records)
        SELECT @day, SourceKey, ISNULL(Operation, ''), COUNT_BIG(*)
        FROM audit.AuditRecord
        WHERE CreatedUtc >= @cutoff AND CreatedUtc < @dayEnd
        GROUP BY SourceKey, ISNULL(Operation, '')
        OPTION (RECOMPILE);
    COMMIT;

    DELETE x FROM audit.LoadExclusion AS x
    JOIN audit.Load AS l ON l.LoadId = x.LoadId
    WHERE l.MergedUtc < DATEADD(DAY, -90, SYSUTCDATETIME());
    DELETE FROM audit.Load WHERE MergedUtc < DATEADD(DAY, -90, SYSUTCDATETIME())
                             AND LoadId NOT IN (SELECT MAX(LoadId) FROM audit.Load WHERE MergedUtc IS NOT NULL GROUP BY SourceKey);   -- each source's last load is where its next one starts
    DELETE s FROM audit.PipelineRunStep AS s
    JOIN audit.PipelineRun AS r ON r.RunId = s.RunId
    WHERE r.StartedUtc < DATEADD(DAY, -90, SYSUTCDATETIME());
    DELETE FROM audit.PipelineRun WHERE StartedUtc < DATEADD(DAY, -90, SYSUTCDATETIME());
    DELETE FROM audit.PurgeRun WHERE StartedUtc < DATEADD(DAY, -90, SYSUTCDATETIME()) AND PurgeId <> @purgeId;

    UPDATE audit.PurgeRun SET EndedUtc = SYSUTCDATETIME(), RecordsDeleted = @deleted WHERE PurgeId = @purgeId;

    SET @msg = CONCAT(N'Purged ', FORMAT(@deleted, 'N0'), N' record(s) older than ', CONVERT(NVARCHAR(16), @cutoff, 120), N'Z (', @days, N' days).');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    SELECT @purgeId AS PurgeId, @cutoff AS CutoffUtc, @deleted AS RecordsDeleted, @WhatIf AS WhatIf;
END;
GO

/* ============================================================================================================
   audit.usp_RemoveLeftOutRecords: removes the records already held that today's rules would leave out.

   A rule changes what is loaded from then on. The records stored before it stay until they age out: a rule added
   for a service account still shows a week of that account, and switching a source to leave out personal
   (OneDrive) sites leaves the ones already held. This removes them now:

     - records an enabled exclusion rule matches (audit.ExclusionRule), by the same exact test as the merge;
     - records on a personal site, for a source that leaves them out (audit.Source.ExcludePersonalSites): the
       host of the record's site, or with no site of its item, ends in -my.sharepoint.<something>.

   @WhatIf = 1 (the default) counts what would go, by source and reason, and deletes nothing.
   @What: 'All', 'Rules' or 'PersonalSites'. @SourceKey: one source; NULL for every source.
   IT DELETES RECORDS, AND THERE IS NO UNDO but a restore of the database.

   For each record it removes the record, its rows in the source's field tables (shred.*) and its count in
   audit.OperationDaily, @BatchRows records at a time, each batch whole or not at all with its own line of
   progress: it can be stopped and run again. @StopAfterMinutes ends it by itself after the batch in hand.
   It refuses while a load is unfinished, because a merge writes the same tables (@EvenWithUnfinishedLoad = 1
   overrides, for a load that was stopped and will not be resumed meanwhile). Searches go on while it runs.
   One read of the search index for each rule finds the records.
   ============================================================================================================ */
CREATE OR ALTER PROCEDURE audit.usp_RemoveLeftOutRecords
    @WhatIf                 BIT         = 1,
    @SourceKey              VARCHAR(32) = NULL,
    @What                   VARCHAR(16) = 'All',
    @BatchRows              INT         = 50000,
    @EvenWithUnfinishedLoad BIT         = 0,
    @StopAfterMinutes       INT         = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @msg NVARCHAR(600), @total BIGINT = 0, @done BIGINT = 0, @fieldRowsAll BIGINT = 0, @started DATETIME2(0) = SYSUTCDATETIME();
    /* A value given as NULL is the safe default, never a way past a check: NULL for @WhatIf must not delete. */
    SET @WhatIf = ISNULL(@WhatIf, 1);
    SET @EvenWithUnfinishedLoad = ISNULL(@EvenWithUnfinishedLoad, 0);
    SET @What = ISNULL(@What, 'All');
    IF @What NOT IN ('All', 'Rules', 'PersonalSites')
        THROW 50130, N'@What is ''All'', ''Rules'' or ''PersonalSites''.', 1;
    IF @SourceKey IS NOT NULL AND NOT EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = @SourceKey)
        THROW 50131, N'No source of that key in audit.Source.', 1;
    IF @BatchRows IS NULL OR @BatchRows < 100 SET @BatchRows = 100;
    /* Said before anything is read, so the refusal is the first thing seen and costs no search of the records. */
    IF @WhatIf = 0 AND @EvenWithUnfinishedLoad = 0 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
        THROW 50132, N'A load is unfinished (audit.Load has a row with no MergedUtc). Run this when no load is running, or pass @EvenWithUnfinishedLoad = 1 for a load that will not run meanwhile. Nothing was deleted.', 1;

    /* 1. The records, each under the first reason that matches it, in the merge's order: site, then rules by id. */
    DROP TABLE IF EXISTS #k;
    CREATE TABLE #k
    (
        CreatedUtc DATETIME2(7)  NOT NULL,
        RecordId   VARCHAR(64)   COLLATE DATABASE_DEFAULT NOT NULL,
        SourceKey  VARCHAR(32)   COLLATE DATABASE_DEFAULT NOT NULL,
        Day        DATE          NOT NULL,
        Operation  VARCHAR(128)  COLLATE DATABASE_DEFAULT NOT NULL,
        ReasonId   INT           NOT NULL,   -- 0: personal site; else the rule's id. A number, not the text: this can hold tens of millions of rows
        PRIMARY KEY (SourceKey, CreatedUtc, RecordId)   -- a batch is the next rows of one source, read in order
    );
    DECLARE @reason TABLE (ReasonId INT NOT NULL PRIMARY KEY, Reason NVARCHAR(200) NOT NULL);
    INSERT INTO @reason (ReasonId, Reason) VALUES (0, N'Site: OneDrive personal site');

    IF @What IN ('All', 'PersonalSites')
        INSERT INTO #k (CreatedUtc, RecordId, SourceKey, Day, Operation, ReasonId)
        SELECT a.CreatedUtc, a.RecordId, a.SourceKey, CAST(a.CreatedUtc AS DATE), ISNULL(a.Operation, ''), 0
        FROM audit.AuditRecord AS a
        JOIN audit.Source AS s ON s.SourceKey = a.SourceKey AND s.ExcludePersonalSites = 1
        CROSS APPLY (SELECT ISNULL(a.Location, a.ObjectId) AS Address) AS x
        WHERE (@SourceKey IS NULL OR a.SourceKey = @SourceKey)
          AND x.Address LIKE N'https://%-my.sharepoint[.-]%'
          AND CHARINDEX(N'-my.sharepoint', x.Address) < CHARINDEX(N'/', x.Address + N'/', 9)   -- in the host, not later in the address
        OPTION (RECOMPILE);

    IF @What IN ('All', 'Rules')
    BEGIN
        DECLARE @ruleId INT, @ruleSource VARCHAR(32), @field VARCHAR(16), @value NVARCHAR(512);
        DECLARE rules CURSOR LOCAL FAST_FORWARD FOR
            SELECT RuleId, SourceKey, Field, MatchValue FROM audit.ExclusionRule
            WHERE Enabled = 1 AND (@SourceKey IS NULL OR SourceKey IS NULL OR SourceKey = @SourceKey)
            ORDER BY RuleId;
        OPEN rules;
        FETCH NEXT FROM rules INTO @ruleId, @ruleSource, @field, @value;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            INSERT INTO @reason (ReasonId, Reason) VALUES (@ruleId, LEFT(CONCAT(N'Rule ', @ruleId, N': ', @field, N' = ', @value), 200));
            INSERT INTO #k (CreatedUtc, RecordId, SourceKey, Day, Operation, ReasonId)
            SELECT a.CreatedUtc, a.RecordId, a.SourceKey, CAST(a.CreatedUtc AS DATE), ISNULL(a.Operation, ''), @ruleId
            FROM audit.AuditRecord AS a
            WHERE (@ruleSource IS NULL OR a.SourceKey = @ruleSource)
              AND (@SourceKey IS NULL OR a.SourceKey = @SourceKey)
              AND (   (@field = 'UserId'     AND a.UserId     = @value)
                   OR (@field = 'Operation'  AND a.Operation  = @value)
                   OR (@field = 'UserType'   AND a.UserType   = @value)
                   OR (@field = 'RecordType' AND a.RecordType = @value))
              AND NOT EXISTS (SELECT 1 FROM #k AS k WHERE k.SourceKey = a.SourceKey AND k.CreatedUtc = a.CreatedUtc AND k.RecordId = a.RecordId)
            OPTION (RECOMPILE);
            FETCH NEXT FROM rules INTO @ruleId, @ruleSource, @field, @value;
        END;
        CLOSE rules;
        DEALLOCATE rules;
    END;
    SET @total = (SELECT COUNT_BIG(*) FROM #k);

    /* 2. What was found. */
    SELECT g.SourceKey, r.Reason, g.Records, g.OldestUtc, g.NewestUtc,
           TRY_CAST(100.0 * g.Records / NULLIF((SELECT SUM(d.Records) FROM audit.OperationDaily AS d WHERE d.SourceKey = g.SourceKey), 0) AS DECIMAL(9, 2)) AS PercentOfSource,
           CASE WHEN @WhatIf = 1 THEN 'What-if: nothing deleted' ELSE 'Deleting' END AS Mode
    FROM (SELECT k.SourceKey, k.ReasonId, COUNT_BIG(*) AS Records, MIN(k.CreatedUtc) AS OldestUtc, MAX(k.CreatedUtc) AS NewestUtc
          FROM #k AS k GROUP BY k.SourceKey, k.ReasonId) AS g
    JOIN @reason AS r ON r.ReasonId = g.ReasonId
    ORDER BY g.SourceKey, g.Records DESC;

    IF @WhatIf = 1
    BEGIN
        SET @msg = CONCAT(N'What-if: ', FORMAT(@total, 'N0'), N' record(s) held would be left out by today''s rules. Nothing was deleted. Pass @WhatIf = 0 to delete them.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        RETURN;
    END;
    IF @total = 0
    BEGIN
        RAISERROR(N'Nothing to delete: no record held is left out by today''s rules.', 0, 1) WITH NOWAIT;
        RETURN;
    END;

    /* 3. Source by source, batch by batch, each batch whole or not at all: field rows, records, daily counts. */
    CREATE TABLE #b
    (
        CreatedUtc DATETIME2(7) NOT NULL,
        RecordId   VARCHAR(64)  COLLATE DATABASE_DEFAULT NOT NULL,
        Day        DATE         NOT NULL,
        Operation  VARCHAR(128) COLLATE DATABASE_DEFAULT NOT NULL,
        PRIMARY KEY (CreatedUtc, RecordId)
    );
    /* The time limit counts the deleting, not the finding above (which a rerun has to do again), and always lets
       one batch through: a short limit still gets somewhere. */
    DECLARE @src VARCHAR(32), @shred NVARCHAR(MAX), @records BIGINT, @fieldRows BIGINT, @stopped TINYINT = 0, @batches INT = 0,
            @deleteStarted DATETIME2(0) = SYSUTCDATETIME();
    DECLARE sources CURSOR LOCAL STATIC FOR SELECT DISTINCT SourceKey FROM #k ORDER BY SourceKey;
    OPEN sources;
    FETCH NEXT FROM sources INTO @src;
    WHILE @@FETCH_STATUS = 0 AND @stopped = 0
    BEGIN
        /* One statement that removes a batch from every field table of the source. */
        SET @shred = N'';
        SELECT @shred += N'DELETE s FROM shred.' + QUOTENAME(t.name) + N' AS s JOIN #b AS b ON b.CreatedUtc = s.CreatedUtc AND b.RecordId = s.RecordId; SET @rows += @@ROWCOUNT;' + NCHAR(10)
        FROM sys.tables AS t
        WHERE t.schema_id = SCHEMA_ID(N'shred') AND (t.name = @src OR t.name LIKE REPLACE(@src, N'_', N'[_]') + N'[_][_]%')
          AND COL_LENGTH(N'shred.' + QUOTENAME(t.name), N'RecordId') IS NOT NULL AND COL_LENGTH(N'shred.' + QUOTENAME(t.name), N'CreatedUtc') IS NOT NULL;

        WHILE 1 = 1
        BEGIN
            IF @StopAfterMinutes IS NOT NULL AND @batches > 0 AND DATEDIFF(SECOND, @deleteStarted, SYSUTCDATETIME()) >= @StopAfterMinutes * 60
            BEGIN
                SET @stopped = 1;
                BREAK;
            END;
            /* A load that started meanwhile writes the same tables: stop here, cleanly, and let it run. */
            IF @EvenWithUnfinishedLoad = 0 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL)
            BEGIN
                SET @stopped = 2;
                BREAK;
            END;
            TRUNCATE TABLE #b;
            INSERT INTO #b (CreatedUtc, RecordId, Day, Operation)
            SELECT TOP (@BatchRows) CreatedUtc, RecordId, Day, Operation FROM #k WHERE SourceKey = @src ORDER BY CreatedUtc, RecordId;
            IF @@ROWCOUNT = 0 BREAK;

            BEGIN TRANSACTION;
                SET @fieldRows = 0;
                IF @shred <> N'' EXEC sys.sp_executesql @shred, N'@rows BIGINT OUTPUT', @fieldRows OUTPUT;

                DELETE a FROM audit.AuditRecord AS a JOIN #b AS b ON b.CreatedUtc = a.CreatedUtc AND b.RecordId = a.RecordId;
                SET @records = @@ROWCOUNT;

                /* The daily counts lose what was really deleted. Where some were already gone (a purge ran
                   meanwhile), the batch's days are counted again from the records. */
                IF @records = (SELECT COUNT_BIG(*) FROM #b)
                    UPDATE d SET Records = d.Records - c.Records
                    FROM audit.OperationDaily AS d
                    JOIN (SELECT Day, Operation, COUNT_BIG(*) AS Records FROM #b GROUP BY Day, Operation) AS c
                      ON c.Day = d.Day AND c.Operation = d.Operation
                    WHERE d.SourceKey = @src;
                ELSE
                BEGIN
                    DELETE d FROM audit.OperationDaily AS d WHERE d.SourceKey = @src AND d.Day IN (SELECT Day FROM #b);
                    INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records)
                    SELECT CAST(a.CreatedUtc AS DATE), @src, ISNULL(a.Operation, ''), COUNT_BIG(*)
                    FROM (SELECT DISTINCT Day FROM #b) AS g
                    JOIN audit.AuditRecord AS a ON a.CreatedUtc >= CAST(g.Day AS DATETIME2(7)) AND a.CreatedUtc < DATEADD(DAY, 1, CAST(g.Day AS DATETIME2(7)))
                    WHERE a.SourceKey = @src
                    GROUP BY CAST(a.CreatedUtc AS DATE), ISNULL(a.Operation, '');
                END;
                DELETE FROM audit.OperationDaily WHERE SourceKey = @src AND Records <= 0;
            COMMIT;

            DELETE k FROM #k AS k JOIN #b AS b ON b.CreatedUtc = k.CreatedUtc AND b.RecordId = k.RecordId WHERE k.SourceKey = @src;
            SET @batches += 1;
            SET @done += @records;
            SET @fieldRowsAll += @fieldRows;
            SET @msg = CONCAT(@src, N': ', FORMAT(@done, 'N0'), N' of ', FORMAT(@total, 'N0'), N' record(s) removed, ', FORMAT(@fieldRowsAll, 'N0'),
                              N' field row(s), in ', DATEDIFF(SECOND, @started, SYSUTCDATETIME()) / 60, N' min. Up to ',
                              CONVERT(VARCHAR(19), (SELECT MAX(CreatedUtc) FROM #b), 120), N'Z.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        FETCH NEXT FROM sources INTO @src;
    END;
    CLOSE sources;
    DEALLOCATE sources;

    IF @stopped = 2
    BEGIN
        SET @msg = CONCAT(N'Stopped: a load has started. ', FORMAT((SELECT COUNT_BIG(*) FROM #k), 'N0'), N' record(s) are still to remove. Run it again when no load is unfinished.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
    IF @stopped = 1
    BEGIN
        SET @msg = CONCAT(N'Stopped after ', @StopAfterMinutes, N' minute(s) of deleting as asked, with ', FORMAT((SELECT COUNT_BIG(*) FROM #k), 'N0'), N' record(s) still to remove. Run it again to carry on.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END;
    SELECT @done AS RecordsRemoved, @fieldRowsAll AS FieldRowsRemoved, (SELECT COUNT_BIG(*) FROM #k) AS StillToRemove;
END;
GO
