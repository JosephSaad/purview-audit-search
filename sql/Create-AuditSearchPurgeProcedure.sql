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
