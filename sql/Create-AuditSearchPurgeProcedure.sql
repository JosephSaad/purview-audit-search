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
