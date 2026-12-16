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
