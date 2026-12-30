/*
    audit.usp_PurgeAuditSearch
    ------------------------------------------------------------------------
    Deletes every record older than its retention boundary, by the record's
    own time in UTC. The boundary is audit.RetentionCutoffUtc() (RetentionDays,
    180 unless set); a source with a retention of its own
    (audit.Source.RetentionDays, never longer than the setting) loses its
    records at its own boundary. The pipeline runs it after every load.

    @WhatIf defaults to 1: it counts what would go and deletes nothing. The
    pipeline passes 0.

    Deletes in batches from the old end of the clustered key, each its own
    transaction, so a purge that is stopped keeps what it did and the next one
    carries on. A run behind by many days works through them the same way.
    Nothing here may wrap the batches in one transaction, and no caller should
    (INSERT ... EXEC does).

    A retention made longer while it runs: each boundary is read again before
    every batch, and the earlier of the two is used from then on. So setting a
    mistaken retention back stops the deletes at the batch in hand, as a request
    to stop does. A retention made shorter meanwhile waits for the next purge.

    What a purge that ends early leaves behind. The daily counts are lowered in
    the same transaction as the records, so they are right at every moment. The
    field rows (shred.*) go after the records, so some can be left without
    theirs. audit.PurgeUnfinished says how far, source by source, written with
    the records too. Mostly the next purge deletes those rows as any others past
    the boundary; where the retention has been made longer since, it looks
    between the new boundary and that mark, and deletes only the field rows that
    have no record. With no such mark past the boundary nothing is looked for.

    How far it has got is in its row of audit.PurgeRun after every batch: the
    step, the records deleted, the field table in hand and the field rows
    deleted. Each field table that lost rows gets a line as it is finished.

    To stop it cleanly, set PurgeStopRequested to 1 in audit.PipelineSetting
    (tools/Stop-AuditSearchPurge.ps1 does): it is read before every batch, the
    purge ends after the batch in hand as Stopped, and the request is taken
    away so the next purge runs. A request left from when no purge ran is
    taken away at the start.

    One purge at a time: it holds an application lock (AuditSearch.Purge) while
    it runs, and a second one is refused. SQL Server frees the lock when the
    session ends, whatever ended it, so the next purge can tell a purge that
    died from one still running, and marks the rows of the dead ones Abandoned.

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
    SET @WhatIf = ISNULL(@WhatIf, 1);     -- NULL is the safe default, never a way to delete

    DECLARE @cutoff DATETIME2(0) = audit.RetentionCutoffUtc();
    DECLARE @days INT = DATEDIFF(DAY, @cutoff, SYSUTCDATETIME());
    DECLARE @deleted BIGINT = 0, @n INT = 1, @purgeId INT, @msg NVARCHAR(600);
    DECLARE @fieldRows BIGINT = 0, @stop BIT = 0, @tran0 INT = @@TRANCOUNT;
    DECLARE @src VARCHAR(32), @srcCut DATETIME2(0), @srcDays INT, @srcDeleted BIGINT;
    DECLARE @firstDay DATE, @lastDay DATE;
    DECLARE @nowCut DATETIME2(0), @longer BIT = 0;     -- a boundary as it is now, and whether one moved back while this ran

    /* The sources kept shorter than the setting, each with its own boundary. */
    DECLARE @own TABLE (SourceKey VARCHAR(32) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY, Days INT NOT NULL, CutoffUtc DATETIME2(0) NOT NULL);
    INSERT INTO @own (SourceKey, Days, CutoffUtc)
    SELECT s.SourceKey, audit.SourceRetentionDays(s.SourceKey), audit.SourceRetentionCutoffUtc(s.SourceKey)
    FROM audit.Source AS s
    WHERE s.RetentionDays IS NOT NULL;
    DELETE FROM @own WHERE Days >= @days OR CutoffUtc <= @cutoff;
    DECLARE @ownText NVARCHAR(400) = (SELECT LEFT(N'Sources at a retention of their own: ' + STRING_AGG(CONCAT(SourceKey, N' ', Days, N' d'), N', ') WITHIN GROUP (ORDER BY SourceKey), 400) FROM @own);

    IF @WhatIf = 1
    BEGIN
        INSERT INTO audit.PurgeRun (CutoffUtc, RetentionDays, WhatIf, SessionId) VALUES (@cutoff, @days, 1, @@SPID);
        SET @purgeId = SCOPE_IDENTITY();
        SELECT @deleted = COUNT_BIG(*) FROM audit.AuditRecord WHERE CreatedUtc < @cutoff OPTION (RECOMPILE);
        DECLARE ownCount CURSOR LOCAL STATIC FOR SELECT SourceKey, Days, CutoffUtc FROM @own ORDER BY SourceKey;
        OPEN ownCount;
        FETCH NEXT FROM ownCount INTO @src, @srcDays, @srcCut;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT @srcDeleted = COUNT_BIG(*) FROM audit.AuditRecord WHERE SourceKey = @src AND CreatedUtc >= @cutoff AND CreatedUtc < @srcCut OPTION (RECOMPILE);
            SET @deleted += @srcDeleted;
            SET @msg = CONCAT(N'Report only: ', @src, N' is kept ', @srcDays, N' days: ', FORMAT(@srcDeleted, 'N0'), N' more of its record(s) are older than ', CONVERT(NVARCHAR(16), @srcCut, 120), N'Z.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            FETCH NEXT FROM ownCount INTO @src, @srcDays, @srcCut;
        END;
        CLOSE ownCount;
        DEALLOCATE ownCount;
        UPDATE audit.PurgeRun SET EndedUtc = SYSUTCDATETIME(), RecordsDeleted = @deleted, Outcome = 'Completed', Detail = @ownText WHERE PurgeId = @purgeId;
        SET @msg = CONCAT(N'Report only: ', FORMAT(@deleted, 'N0'), N' record(s) are older than ', CONVERT(NVARCHAR(16), @cutoff, 120),
                          N'Z (', @days, N' days)', CASE WHEN @ownText IS NULL THEN N'' ELSE N', or than their source''s own boundary' END, N'. Pass @WhatIf = 0 to delete them.');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        SELECT @purgeId AS PurgeId, @cutoff AS CutoffUtc, @deleted AS RecordsDeleted, @WhatIf AS WhatIf;
        RETURN;
    END;

    /* One purge at a time. The lock is the session's, not a transaction's: it lasts across the batches, and SQL
       Server frees it when the session ends. A session that already holds it (a purge cancelled in this same
       query window) carries on with it. */
    DECLARE @lock INT = 0;
    IF ISNULL(APPLOCK_MODE(N'public', N'AuditSearch.Purge', N'Session'), N'NoLock') <> N'Exclusive'
        EXEC @lock = sys.sp_getapplock @Resource = N'AuditSearch.Purge', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
    IF @lock < 0
        THROW 50150, N'A purge is already running in another session, and two must not run at once. Nothing was deleted by this one. Admin > Health and audit.PurgeRun show how far the other has got. If none is running, a query window that ran a purge and was cancelled still holds its lock: close that window.', 1;

    BEGIN TRY
        /* Purges that ended without a word (a closed window, a restart, a killed session): no purge is running now,
           so a row with no end is one of those. Its end is the time of its last batch, where that was kept. */
        UPDATE audit.PurgeRun
        SET Outcome = 'Abandoned', EndedUtc = LastProgressUtc
        WHERE EndedUtc IS NULL AND Outcome IS NULL AND (WhatIf = 0 OR StartedUtc < DATEADD(DAY, -1, SYSUTCDATETIME()));
        IF @@ROWCOUNT > 0 RAISERROR(N'An earlier purge ended without finishing (its session was closed or lost): marked Abandoned in audit.PurgeRun. This one carries on from where it stopped.', 0, 1) WITH NOWAIT;

        /* A request to stop left from when no purge ran would stop this one at its first batch. */
        DELETE FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested';

        INSERT INTO audit.PurgeRun (CutoffUtc, RetentionDays, WhatIf, Phase, RecordsDeleted, FieldRowsDeleted, LastProgressUtc, Detail, SessionId)
        VALUES (@cutoff, @days, 0, 'Records', 0, 0, SYSUTCDATETIME(), @ownText, @@SPID);
        SET @purgeId = SCOPE_IDENTITY();

        /* Where the records are split by day (audit.usp_PartitionByDay): the days wholly past retention are emptied
           at once, the record table first and then each field table, and their partitions folded away. Only days
           past the setting's boundary, which is past every source's: a source kept shorter has the days between
           deleted in batches below. It needs each table to itself for a moment; if a search holds one for a minute,
           or an index someone added is not split by day, the rows are deleted in batches below, as in a database
           not split. */
        DECLARE @dayStart DATETIME2(7) = CAST(CAST(@cutoff AS DATE) AS DATETIME2(7)), @k INT, @emptied BIGINT = 0, @sqlp NVARCHAR(MAX), @tname NVARCHAR(300), @tplain NVARCHAR(300), @trows BIGINT,
                @tobj INT, @emptyTo DATETIME2(7), @dayStop BIT = 0;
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
                    UPDATE audit.PurgeRun SET Phase = 'Days' WHERE PurgeId = @purgeId;
                    SET LOCK_TIMEOUT 60000;
                    /* The records first, then the lists' tables, then each source's own: see the field tables below. */
                    DECLARE dayTables CURSOR LOCAL STATIC FOR
                        SELECT QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name), SCHEMA_NAME(t.schema_id) + N'.' + t.name, t.object_id
                        FROM sys.tables AS t
                        JOIN sys.indexes AS i ON i.object_id = t.object_id AND i.index_id = 1
                        JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
                        WHERE d.name = N'psAuditDay' AND (t.schema_id = SCHEMA_ID(N'shred') OR t.object_id = OBJECT_ID(N'audit.AuditRecord'))
                          AND EXISTS (SELECT 1 FROM sys.partitions AS p WHERE p.object_id = t.object_id AND p.index_id = 1 AND p.partition_number <= @k AND p.rows > 0)
                        ORDER BY CASE WHEN t.object_id = OBJECT_ID(N'audit.AuditRecord') THEN 0
                                      WHEN EXISTS (SELECT 1 FROM audit.ShredTable AS r WHERE r.TableName = t.name AND r.ParentTableId IS NULL) THEN 2
                                      ELSE 1 END, t.name;
                    OPEN dayTables;
                    FETCH NEXT FROM dayTables INTO @tname, @tplain, @tobj;
                    WHILE @@FETCH_STATUS = 0
                    BEGIN
                        IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested' AND TRY_CONVERT(BIT, Value) = 1)
                        BEGIN
                            SET @dayStop = 1;     -- the records' first batch, below, finds the request and ends the purge
                            BREAK;
                        END;
                        /* The retention made longer since: only the days past the new boundary. */
                        SET @nowCut = audit.RetentionCutoffUtc();
                        IF @nowCut < @cutoff
                        BEGIN
                            IF @nowCut < DATEADD(HOUR, -1, @cutoff) SET @longer = 1;
                            SELECT @cutoff = @nowCut, @dayStart = CAST(CAST(@nowCut AS DATE) AS DATETIME2(7));
                            EXEC sys.sp_executesql N'SELECT @k = $PARTITION.pfAuditDay(@d) - 1;', N'@d DATETIME2(7), @k INT OUTPUT', @dayStart, @k OUTPUT;
                            IF @k < 1 BREAK;
                        END;
                        SET @trows = (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions AS p WHERE p.object_id = @tobj AND p.index_id = 1 AND p.partition_number <= @k);
                        SET @sqlp = N'TRUNCATE TABLE ' + @tname + N' WITH (PARTITIONS (1 TO ' + CAST(@k AS NVARCHAR(10)) + N'));';
                        IF @tobj = OBJECT_ID(N'audit.AuditRecord')
                        BEGIN
                            /* The records, their counts and the mark for their field rows, together or not at all.
                               Partition @k ends where boundary @k stands. */
                            SET @emptyTo = (SELECT CAST(v.value AS DATETIME2(7)) FROM sys.partition_range_values AS v
                                            JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = N'pfAuditDay' AND v.boundary_id = @k);
                            BEGIN TRANSACTION;
                                EXEC sys.sp_executesql @sqlp;
                                DELETE FROM audit.OperationDaily WHERE Day < CAST(@emptyTo AS DATE);
                                MERGE audit.PurgeUnfinished AS t
                                USING (SELECT SourceKey FROM audit.ShredTable UNION SELECT SourceKey FROM audit.Source) AS s ON t.SourceKey = s.SourceKey
                                WHEN MATCHED AND t.DeletedToUtc < DATEADD(NANOSECOND, -100, @emptyTo) THEN UPDATE SET DeletedToUtc = DATEADD(NANOSECOND, -100, @emptyTo), NotedUtc = SYSUTCDATETIME()
                                WHEN NOT MATCHED THEN INSERT (SourceKey, DeletedToUtc) VALUES (s.SourceKey, DATEADD(NANOSECOND, -100, @emptyTo));
                                UPDATE audit.PurgeRun SET RecordsDeleted = @deleted + @trows, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;
                            COMMIT TRANSACTION;
                            SET @emptied = @trows;
                            SET @deleted += @emptied;
                        END
                        ELSE
                        BEGIN
                            UPDATE audit.PurgeRun SET FieldTable = @tplain WHERE PurgeId = @purgeId;
                            EXEC sys.sp_executesql @sqlp;
                            SET @fieldRows += @trows;
                            UPDATE audit.PurgeRun SET FieldRowsDeleted = @fieldRows, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;
                            SET @msg = CONCAT(N'  ', @tplain, N': whole days emptied, ', FORMAT(@trows, 'N0'), N' field row(s).');
                            RAISERROR(@msg, 0, 1) WITH NOWAIT;
                        END;
                        FETCH NEXT FROM dayTables INTO @tname, @tplain, @tobj;
                    END;
                    CLOSE dayTables;
                    DEALLOCATE dayTables;

                    /* The emptied days' partitions, folded into the first: the count of partitions stays near the
                       retention. Only up to where every table was emptied: a fold of days that hold rows moves them. */
                    IF @dayStop = 0 AND @k >= 1
                    BEGIN
                        DECLARE @v DATETIME2(7), @foldTo DATETIME2(7) = (SELECT CAST(v.value AS DATETIME2(7)) FROM sys.partition_range_values AS v
                                                                         JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = N'pfAuditDay' AND v.boundary_id = @k);
                        WHILE 1 = 1
                        BEGIN
                            SET @v = (SELECT MIN(CAST(v.value AS DATETIME2(7))) FROM sys.partition_range_values AS v
                                      JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = N'pfAuditDay');
                            IF @v IS NULL OR @foldTo IS NULL OR @v >= @foldTo BREAK;
                            ALTER PARTITION FUNCTION pfAuditDay() MERGE RANGE (@v);
                        END;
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
                SET @msg = LEFT(CONCAT(N'The days past retention could not be emptied at once, so their rows are deleted in batches: ', ERROR_MESSAGE()), 400);
                IF @tran0 = 0 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
                IF CURSOR_STATUS('local', 'dayTables') >= 0 CLOSE dayTables;
                IF CURSOR_STATUS('local', 'dayTables') >= -1 DEALLOCATE dayTables;
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END CATCH;
        END;

        /* The records in batches: first those past the setting's boundary, whatever their source (the empty key), then
           for each source kept shorter its records between its own boundary and the setting's, found by the source's
           index. With each batch, in its transaction, the daily counts lose what it deleted and audit.PurgeUnfinished
           notes how far each source's records are gone: whatever ends the purge, both are right. */
        UPDATE audit.PurgeRun SET Phase = 'Records', FieldTable = NULL WHERE PurgeId = @purgeId;
        DROP TABLE IF EXISTS #purgedBatch;
        CREATE TABLE #purgedBatch (CreatedUtc DATETIME2(7) NOT NULL, SourceKey VARCHAR(32) COLLATE DATABASE_DEFAULT NOT NULL, Operation VARCHAR(128) COLLATE DATABASE_DEFAULT NULL);
        DECLARE recordRounds CURSOR LOCAL STATIC FOR
            SELECT '' AS SourceKey, 0 AS Days, @cutoff AS CutoffUtc UNION ALL SELECT SourceKey, Days, CutoffUtc FROM @own ORDER BY SourceKey;
        OPEN recordRounds;
        FETCH NEXT FROM recordRounds INTO @src, @srcDays, @srcCut;
        WHILE @@FETCH_STATUS = 0 AND @stop = 0
        BEGIN
            SELECT @n = 1, @srcDeleted = 0;
            WHILE @n > 0
            BEGIN
                IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested' AND TRY_CONVERT(BIT, Value) = 1)
                BEGIN
                    SET @stop = 1;
                    BREAK;
                END;
                /* The retention made longer since this started: the earlier boundary, from this batch on. */
                SET @nowCut = CASE WHEN @src = '' THEN audit.RetentionCutoffUtc() ELSE audit.SourceRetentionCutoffUtc(@src) END;
                IF @nowCut < @srcCut
                BEGIN
                    IF @nowCut < DATEADD(HOUR, -1, @srcCut) SET @longer = 1;
                    SET @srcCut = @nowCut;
                    IF @src = '' SET @cutoff = @nowCut ELSE UPDATE @own SET CutoffUtc = @nowCut WHERE SourceKey = @src;
                END;
                TRUNCATE TABLE #purgedBatch;
                BEGIN TRANSACTION;
                    IF @src = ''
                        DELETE TOP (@BatchRows) FROM audit.AuditRecord
                        OUTPUT deleted.CreatedUtc, deleted.SourceKey, deleted.Operation INTO #purgedBatch (CreatedUtc, SourceKey, Operation)
                        WHERE CreatedUtc < @srcCut OPTION (RECOMPILE);
                    ELSE
                        DELETE TOP (@BatchRows) FROM audit.AuditRecord
                        OUTPUT deleted.CreatedUtc, deleted.SourceKey, deleted.Operation INTO #purgedBatch (CreatedUtc, SourceKey, Operation)
                        WHERE SourceKey = @src AND CreatedUtc < @srcCut OPTION (RECOMPILE);
                    SET @n = @@ROWCOUNT;
                    IF @n > 0
                    BEGIN
                        /* Only the days of this batch are read: a running merge holds the rows of its own days. */
                        SELECT @firstDay = CAST(MIN(CreatedUtc) AS DATE), @lastDay = CAST(MAX(CreatedUtc) AS DATE) FROM #purgedBatch;
                        UPDATE d SET Records = d.Records - g.Records
                        FROM audit.OperationDaily AS d
                        JOIN (SELECT CAST(CreatedUtc AS DATE) AS Day, SourceKey, ISNULL(Operation, '') AS Operation, COUNT_BIG(*) AS Records
                              FROM #purgedBatch GROUP BY CAST(CreatedUtc AS DATE), SourceKey, ISNULL(Operation, '')) AS g
                          ON g.Day = d.Day AND g.SourceKey = d.SourceKey AND g.Operation = d.Operation
                        WHERE d.Day >= @firstDay AND d.Day <= @lastDay OPTION (RECOMPILE);
                        DELETE FROM audit.OperationDaily
                        WHERE Records <= 0 AND Day >= @firstDay AND Day <= @lastDay OPTION (RECOMPILE);
                        MERGE audit.PurgeUnfinished AS t
                        USING (SELECT SourceKey, MAX(CreatedUtc) AS ToUtc FROM #purgedBatch GROUP BY SourceKey) AS s ON t.SourceKey = s.SourceKey
                        WHEN MATCHED AND t.DeletedToUtc < s.ToUtc THEN UPDATE SET DeletedToUtc = s.ToUtc, NotedUtc = SYSUTCDATETIME()
                        WHEN NOT MATCHED THEN INSERT (SourceKey, DeletedToUtc) VALUES (s.SourceKey, s.ToUtc);
                    END;
                    UPDATE audit.PurgeRun SET RecordsDeleted = @deleted + @n, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;   -- a stopped purge shows how far it got
                COMMIT TRANSACTION;
                SET @deleted += @n;
                SET @srcDeleted += @n;
            END;
            IF @srcDeleted > 0 AND @src <> ''
            BEGIN
                SET @msg = CONCAT(N'  ', @src, N' (kept ', @srcDays, N' days): ', FORMAT(@srcDeleted, 'N0'), N' record(s) older than ', CONVERT(NVARCHAR(16), @srcCut, 120), N'Z.');
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END;
            FETCH NEXT FROM recordRounds INTO @src, @srcDays, @srcCut;
        END;
        CLOSE recordRounds;
        DEALLOCATE recordRounds;

        /* The shredded rows of the same records, table by table, each table to its source's boundary. After the
           records, so a purge stopped part-way leaves shredded rows without a record (which no search can reach: every
           search starts from the record) and never a record that claims fields it has lost. The lists' tables go before
           each source's own table, the order the merge fills them in: it takes a row in a source's own table to mean
           the record is there whole, and with that row gone and the lists' rows still there, the same record delivered
           again would break the lists' keys.

           A table's source is what audit.ShredTable says it is. A table not listed there (the copy a stopped
           conversion left, <table>__build) goes by the table it copies, else by the longest source key its name starts
           with: cut at its first "__" a name would be read wrong where a key ends in an underscore. */
        DECLARE @ft TABLE (N INT IDENTITY(1,1) NOT NULL PRIMARY KEY, Name SYSNAME NOT NULL, SourceKey VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL, Own BIT NOT NULL);
        INSERT INTO @ft (Name, SourceKey, Own)
        SELECT t.name, k.SourceKey, CASE WHEN o.SourceKey IS NULL THEN 0 ELSE 1 END
        FROM sys.tables AS t
        CROSS APPLY (SELECT CAST(t.name COLLATE DATABASE_DEFAULT AS NVARCHAR(128)) AS Name) AS b
        OUTER APPLY (SELECT TOP (1) r.SourceKey, CASE WHEN r.ParentTableId IS NULL THEN 1 ELSE 0 END AS Main
                     FROM audit.ShredTable AS r
                     WHERE r.TableName = b.Name
                        OR LEFT(b.Name, LEN(LEFT(r.TableName, 110)) + 7) = LEFT(r.TableName, 110) + N'__build'
                        OR LEFT(b.Name, LEN(LEFT(r.TableName, 110)) + 5) = LEFT(r.TableName, 110) + N'__old'
                     ORDER BY CASE WHEN r.TableName = b.Name THEN 0 ELSE 1 END, LEN(r.TableName) DESC) AS r
        OUTER APPLY (SELECT TOP (1) s.SourceKey FROM audit.Source AS s WHERE b.Name = s.SourceKey OR LEFT(b.Name, LEN(s.SourceKey) + 2) = s.SourceKey + '__' ORDER BY LEN(s.SourceKey) DESC) AS s
        CROSS APPLY (SELECT COALESCE(r.SourceKey, s.SourceKey, CAST(CASE WHEN CHARINDEX(N'__', b.Name) > 1 THEN LEFT(b.Name, CHARINDEX(N'__', b.Name) - 1) ELSE b.Name END AS VARCHAR(100))) AS SourceKey) AS k
        LEFT JOIN @own AS o ON o.SourceKey = k.SourceKey
        WHERE t.schema_id = SCHEMA_ID(N'shred') AND COL_LENGTH(N'shred.' + QUOTENAME(t.name), N'CreatedUtc') IS NOT NULL
        ORDER BY ISNULL(r.Main, CASE WHEN b.Name = k.SourceKey THEN 1 ELSE 0 END), t.name;
        DECLARE @fi INT = 1, @fn INT = (SELECT COUNT(*) FROM @ft), @fname SYSNAME, @fsrc VARCHAR(100), @fown BIT, @fcut DATETIME2(0), @shredSql NVARCHAR(MAX), @tableRows BIGINT, @batches INT, @withRows INT = 0,
                @goneTo DATETIME2(7), @from DATETIME2(7), @next DATETIME2(7), @to DATETIME2(7), @orphans BIGINT, @busy BIT = 0;
        IF @stop = 0 UPDATE audit.PurgeRun SET Phase = 'Fields', FieldTablesDone = 0, FieldTablesTotal = @fn WHERE PurgeId = @purgeId;
        WHILE @fi <= @fn AND @stop = 0
        BEGIN
            SELECT @fname = Name, @fsrc = SourceKey, @fown = Own FROM @ft WHERE N = @fi;
            SET @fcut = CASE WHEN @fown = 1 THEN (SELECT CutoffUtc FROM @own WHERE SourceKey = @fsrc) ELSE @cutoff END;
            SET @shredSql = N'DELETE TOP (@BatchRows) FROM shred.' + QUOTENAME(@fname) + N' WHERE CreatedUtc < @cutoff OPTION (RECOMPILE); SET @n = @@ROWCOUNT;';
            UPDATE audit.PurgeRun SET FieldTable = N'shred.' + @fname, FieldTablesDone = @fi - 1, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;
            SELECT @n = 1, @tableRows = 0, @batches = 0;
            WHILE @n > 0
            BEGIN
                IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested' AND TRY_CONVERT(BIT, Value) = 1)
                BEGIN
                    SET @stop = 1;
                    BREAK;
                END;
                SET @nowCut = CASE WHEN @fown = 1 THEN audit.SourceRetentionCutoffUtc(@fsrc) ELSE audit.RetentionCutoffUtc() END;
                IF @nowCut < @fcut
                BEGIN
                    IF @nowCut < DATEADD(HOUR, -1, @fcut) SET @longer = 1;
                    SET @fcut = @nowCut;
                    IF @fown = 1 UPDATE @own SET CutoffUtc = @nowCut WHERE SourceKey = @fsrc; ELSE SET @cutoff = @nowCut;
                END;
                EXEC sys.sp_executesql @shredSql, N'@BatchRows INT, @cutoff DATETIME2(0), @n INT OUTPUT', @BatchRows, @fcut, @n OUTPUT;
                IF @n > 0
                BEGIN
                    SELECT @fieldRows += @n, @tableRows += @n, @batches += 1;
                    UPDATE audit.PurgeRun SET FieldRowsDeleted = @fieldRows, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;
                    IF @batches % 50 = 0
                    BEGIN
                        SET @msg = CONCAT(N'  shred.', @fname, N': ', FORMAT(@tableRows, 'N0'), N' field row(s) so far.');
                        RAISERROR(@msg, 0, 1) WITH NOWAIT;
                    END;
                END;
            END;

            /* Records deleted past today's boundary: a purge ended early, or this one's boundary moved back, and the
               retention was made longer. Between the boundary and that mark a field row goes only when its record is
               not there. A day at a time, from the next day that has rows, under the merge's lock: a merge that commits
               a record and its fields between the two reads would otherwise have the fields taken for left over. While
               a merge holds the lock for a minute, this is left to the next purge. */
            SET @goneTo = (SELECT DeletedToUtc FROM audit.PurgeUnfinished WHERE SourceKey = @fsrc);
            IF @stop = 0 AND @busy = 0 AND @goneTo >= @fcut AND COL_LENGTH(N'shred.' + QUOTENAME(@fname), N'RecordId') IS NOT NULL
            BEGIN
                SELECT @from = @fcut, @orphans = 0;
                WHILE @from <= @goneTo AND @stop = 0 AND @busy = 0
                BEGIN
                    SET @shredSql = N'SELECT @next = MIN(CreatedUtc) FROM shred.' + QUOTENAME(@fname) + N' WHERE CreatedUtc >= @from AND CreatedUtc <= @goneTo OPTION (RECOMPILE);';
                    SET @next = NULL;
                    EXEC sys.sp_executesql @shredSql, N'@from DATETIME2(7), @goneTo DATETIME2(7), @next DATETIME2(7) OUTPUT', @from, @goneTo, @next OUTPUT;
                    IF @next IS NULL BREAK;
                    SELECT @from = @next, @to = DATEADD(DAY, 1, CAST(CAST(@next AS DATE) AS DATETIME2(7)));
                    SET @shredSql = N'DELETE TOP (@BatchRows) s FROM shred.' + QUOTENAME(@fname) + N' AS s WHERE s.CreatedUtc >= @from AND s.CreatedUtc < @to AND s.CreatedUtc <= @goneTo
  AND NOT EXISTS (SELECT 1 FROM audit.AuditRecord AS a WHERE a.CreatedUtc = s.CreatedUtc AND a.RecordId = s.RecordId) OPTION (RECOMPILE); SET @n = @@ROWCOUNT;';
                    SET @n = @BatchRows;
                    WHILE @n = @BatchRows AND @stop = 0 AND @busy = 0
                    BEGIN
                        IF EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested' AND TRY_CONVERT(BIT, Value) = 1)
                        BEGIN
                            SET @stop = 1;
                            BREAK;
                        END;
                        BEGIN TRANSACTION;
                            EXEC @lock = sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 60000;
                            IF @lock < 0 SET @busy = 1;
                            ELSE
                            BEGIN
                                EXEC sys.sp_executesql @shredSql, N'@BatchRows INT, @from DATETIME2(7), @to DATETIME2(7), @goneTo DATETIME2(7), @n INT OUTPUT', @BatchRows, @from, @to, @goneTo, @n OUTPUT;
                                UPDATE audit.PurgeRun SET FieldRowsDeleted = @fieldRows + @n, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;
                            END;
                        COMMIT TRANSACTION;
                        IF @busy = 0 SELECT @fieldRows += @n, @tableRows += @n, @orphans += @n;
                    END;
                    SET @from = @to;
                END;
                IF @orphans > 0
                BEGIN
                    SET @msg = CONCAT(N'  shred.', @fname, N': ', FORMAT(@orphans, 'N0'), N' of its field row(s) had lost their record to a purge that did not finish.');
                    RAISERROR(@msg, 0, 1) WITH NOWAIT;
                END;
                IF @busy = 1 RAISERROR(N'  A merge is running: field rows left without their record by a purge that did not finish are left to the next purge. No search reaches them.', 0, 1) WITH NOWAIT;
            END;

            IF @tableRows > 0
            BEGIN
                SET @withRows += 1;
                SET @msg = CONCAT(N'  shred.', @fname, N' (table ', @fi, N' of ', @fn, N'): ', FORMAT(@tableRows, 'N0'), N' field row(s) deleted', CASE WHEN @stop = 1 THEN N' before the stop' ELSE N'' END,
                                  N'; ', FORMAT(@fieldRows, 'N0'), N' in all so far.');
                RAISERROR(@msg, 0, 1) WITH NOWAIT;
            END;
            IF @stop = 0 SET @fi += 1;
        END;

        IF @longer = 1 RAISERROR(N'The retention was made longer while this purge ran: from the next batch on it deleted nothing the new retention keeps. What was deleted before that does not come back.', 0, 1) WITH NOWAIT;
        IF @stop = 1
        BEGIN
            /* Asked to stop: what is deleted stays deleted, and the next purge does the rest. The request is taken
               away, so that next purge runs. */
            DECLARE @who NVARCHAR(400) = (SELECT CONCAT(N'Stopped on request of ', UpdatedBy, N' at ', CONVERT(NVARCHAR(16), UpdatedUtc, 120), N'Z.')
                                          FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested');
            DELETE FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested';
            UPDATE audit.PurgeRun
            SET EndedUtc = SYSUTCDATETIME(), LastProgressUtc = SYSUTCDATETIME(), Outcome = 'Stopped', Detail = ISNULL(@who, N'Stopped on request.'),
                RecordsDeleted = @deleted, FieldRowsDeleted = @fieldRows
            WHERE PurgeId = @purgeId;
            EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
            SET @msg = CONCAT(N'Stopped as asked, after the batch in hand: ', FORMAT(@deleted, 'N0'), N' record(s) and ', FORMAT(@fieldRows, 'N0'),
                              N' field row(s) deleted, and kept. The next purge carries on.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
            SELECT @purgeId AS PurgeId, @cutoff AS CutoffUtc, @deleted AS RecordsDeleted, @WhatIf AS WhatIf;
            RETURN;
        END;

        /* Every field table has been through: no field row is left without its record. */
        IF @busy = 0 DELETE FROM audit.PurgeUnfinished;

        IF @fieldRows > 0
        BEGIN
            SET @msg = CONCAT(N'Field tables: ', FORMAT(@fieldRows, 'N0'), N' row(s) deleted; ', @withRows, N' of ', @fn, N' table(s) had rows to delete in batches.');
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END;
        UPDATE audit.PurgeRun SET Phase = 'Counts', FieldTable = NULL, FieldTablesDone = @fn, LastProgressUtc = SYSUTCDATETIME() WHERE PurgeId = @purgeId;

        /* Whole days past retention leave the daily counts. */
        DELETE FROM audit.OperationDaily WHERE Day < CAST(@cutoff AS DATE);

        /* The day the boundary falls in keeps only its records after the boundary: counted again from the records.
           The batches above lowered its counts by what they deleted; this also mends counts left wrong by a purge of
           an earlier version (a first load at the retention line showed records held and none to search). One day of
           records, read from the columnstore. */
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

        /* The same for each source kept shorter: its days before its own boundary go, and its boundary day is
           counted again from its records. */
        DECLARE ownDays CURSOR LOCAL STATIC FOR SELECT SourceKey, CutoffUtc FROM @own ORDER BY SourceKey;
        OPEN ownDays;
        FETCH NEXT FROM ownDays INTO @src, @srcCut;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @day = CAST(@srcCut AS DATE);
            SET @dayEnd = DATEADD(DAY, 1, CAST(@day AS DATETIME2(0)));
            BEGIN TRANSACTION;
                DELETE FROM audit.OperationDaily WHERE SourceKey = @src AND Day <= @day;
                INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records)
                SELECT @day, @src, ISNULL(Operation, ''), COUNT_BIG(*)
                FROM audit.AuditRecord
                WHERE SourceKey = @src AND CreatedUtc >= @srcCut AND CreatedUtc < @dayEnd
                GROUP BY ISNULL(Operation, '')
                OPTION (RECOMPILE);
            COMMIT;
            FETCH NEXT FROM ownDays INTO @src, @srcCut;
        END;
        CLOSE ownDays;
        DEALLOCATE ownDays;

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
        DELETE FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested';   -- asked too late to act on: not left for the next purge

        UPDATE audit.PurgeRun
        SET EndedUtc = SYSUTCDATETIME(), LastProgressUtc = SYSUTCDATETIME(), Outcome = 'Completed', Phase = NULL, RecordsDeleted = @deleted, FieldRowsDeleted = @fieldRows,
            Detail = CASE WHEN @longer = 1 THEN LEFT(CONCAT(N'The retention was made longer while it ran, and it kept to that from the next batch. ', @ownText), 400) ELSE @ownText END
        WHERE PurgeId = @purgeId;
        EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
    END TRY
    BEGIN CATCH
        /* An error ends the purge with its reason and its end time, and frees the lock; what it deleted stays. A
           transaction of its own left open (the batch in hand, the daily counts) is undone; a caller's is left to the caller. */
        DECLARE @err NVARCHAR(400) = LEFT(ERROR_MESSAGE(), 400);
        IF @tran0 = 0 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        IF XACT_STATE() <> -1
            UPDATE audit.PurgeRun
            SET EndedUtc = SYSUTCDATETIME(), Outcome = 'Failed', Detail = @err, RecordsDeleted = @deleted, FieldRowsDeleted = @fieldRows
            WHERE PurgeId = @purgeId;
        IF APPLOCK_MODE(N'public', N'AuditSearch.Purge', N'Session') = N'Exclusive'
            EXEC sys.sp_releaseapplock @Resource = N'AuditSearch.Purge', @LockOwner = N'Session';
        THROW;
    END CATCH;

    SET @days = DATEDIFF(DAY, @cutoff, SYSUTCDATETIME());     -- as it ended: the retention may have been made longer meanwhile
    SET @msg = CONCAT(N'Purged ', FORMAT(@deleted, 'N0'), N' record(s) older than ', CONVERT(NVARCHAR(16), @cutoff, 120), N'Z (', @days, N' days)',
                      CASE WHEN @ownText IS NULL THEN N'' ELSE N', or than their source''s own boundary' END, N', and ', FORMAT(@fieldRows, 'N0'), N' field row(s).');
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
