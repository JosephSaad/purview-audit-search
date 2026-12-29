/*
    Check-RunningLoad.sql

    The load that is running (or waiting to be resumed): how far its searches, its download and its merge are.
    Run it in SSMS, in the application's database, while a load runs. It only reads, and does not hold up the
    load. The account needs VIEW DATABASE STATE for the row counts in result 2.

    Result 1: the load, and its merge step if it is merging.
    Result 2: rows in the holding table right now (what is downloaded and not yet merged or cleaned up).
    Result 3: its searches by state. ApproxRecords is Microsoft's own count, which can run high.
    Result 4: each search: how long Microsoft took to run it (SearchMin), how long it has been out, how many
              records it holds, and whether its records were already merged during the download.
    No rows in result 1: no load is running.
*/
/* 1. The load. */
SELECT l.LoadId, l.SourceKey, l.RangeStartUtc, l.RangeEndUtc, l.StartedUtc,
       DATEDIFF(MINUTE, l.StartedUtc, SYSUTCDATETIME()) AS RunningMin,
       l.DownloadedUtc, l.MergeStartedUtc, l.MergeStep, l.MergeStepUtc,
       DATEDIFF(MINUTE, l.MergeStepUtc, SYSUTCDATETIME()) AS MinInThisStep,
       l.RowsStaged, l.RowsAdded, l.RowsAlreadyLoaded, l.RowsExcluded, l.Searches, l.SearchesResubmitted, l.Lanes
FROM audit.Load AS l
WHERE l.MergedUtc IS NULL
ORDER BY l.LoadId;

/* 2. Rows held for the load right now. */
SELECT t.name AS HoldingTable, SUM(ps.row_count) AS Rows, CAST(SUM(ps.reserved_page_count) / 128.0 AS DECIMAL(12, 1)) AS ReservedMB
FROM sys.dm_db_partition_stats AS ps
JOIN sys.tables AS t ON t.object_id = ps.object_id
WHERE SCHEMA_NAME(t.schema_id) = N'audit' AND t.name IN (N'LoadStage', N'LoadWindow', N'LoadFieldPath', N'LoadFieldScan') AND ps.index_id IN (0, 1)
GROUP BY t.name;

/* 3. Its searches by state. */
SELECT w.Status, COUNT(*) AS Searches, SUM(CAST(w.ApproxRecords AS BIGINT)) AS ApproxRecords, SUM(CAST(w.RowsLoaded AS BIGINT)) AS RowsLoaded,
       SUM(CASE WHEN w.MergedUtc IS NOT NULL THEN 1 ELSE 0 END) AS AlreadyMerged,
       MIN(w.SubmittedUtc) AS OldestSubmittedUtc, SUM(w.Submissions) AS Submissions, SUM(w.Attempts) AS Attempts,
       SUM(CASE WHEN w.LastError IS NOT NULL THEN 1 ELSE 0 END) AS WithAnError
FROM audit.LoadWindow AS w
GROUP BY w.Status
ORDER BY Searches DESC;

/* 4. Each search. */
SELECT w.WindowId, w.ParentWindowId, w.Lane, w.StartUtc, w.EndUtc,
       CAST(DATEDIFF(MINUTE, w.StartUtc, w.EndUtc) / 60.0 AS DECIMAL(9, 2)) AS WindowHours,
       w.Status, w.ApproxRecords, w.RowsLoaded, w.Attempts, w.Submissions, w.SubmittedUtc, w.CompletedUtc,
       DATEDIFF(MINUTE, w.SubmittedUtc, ISNULL(w.CompletedUtc, SYSUTCDATETIME())) AS SearchMin,
       DATEDIFF(MINUTE, w.SubmittedUtc, SYSUTCDATETIME()) AS MinSinceSubmitted,
       w.MergedUtc, LEFT(w.LastError, 300) AS LastError
FROM audit.LoadWindow AS w
ORDER BY w.StartUtc, w.WindowId;
