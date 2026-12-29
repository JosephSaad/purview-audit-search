/*
    Check-SiteUse.sql

    How the search site is used: how many people search, view and export each day, and how long exports take.
    It shows counts only, no names. Run it in SSMS, in the application's database, as someone who may read the
    app schema. It only reads, and is safe while a load runs. Times are UTC.

    Result 1: for each day and kind of action, how many times and by how many people.
    Result 2: the busiest hours of the day (UTC) for searches: when a merge competes with people searching.
    Result 3: exports by state: how many, how many rows, how long they took, how big the files are.
    Result 4: the 20 longest exports, newest first by request time.
*/
DECLARE @Days INT = 30;   -- how far back to look
DECLARE @from DATETIME2(0) = DATEADD(DAY, -@Days, SYSUTCDATETIME());

/* 1. Each day. */
SELECT CAST(a.AtUtc AS DATE) AS DayUtc, a.Action, COUNT(*) AS Times, COUNT(DISTINCT a.UserSid) AS People,
       SUM(CAST(ISNULL(a.Records, 0) AS BIGINT)) AS Records
FROM app.AccessLog AS a
WHERE a.AtUtc >= @from
GROUP BY CAST(a.AtUtc AS DATE), a.Action
ORDER BY DayUtc DESC, Times DESC;

/* 2. Searches by hour of the day. */
SELECT DATEPART(HOUR, a.AtUtc) AS HourUtc, COUNT(*) AS Searches, COUNT(DISTINCT a.UserSid) AS People
FROM app.AccessLog AS a
WHERE a.AtUtc >= @from AND a.Action = N'Search'
GROUP BY DATEPART(HOUR, a.AtUtc)
ORDER BY HourUtc;

/* 3. Exports by state. */
SELECT j.Status, COUNT(*) AS Exports, SUM(CAST(ISNULL(j.RowsWritten, 0) AS BIGINT)) AS RowsWritten, MAX(j.RowsWritten) AS MostRows,
       AVG(DATEDIFF(SECOND, j.StartedUtc, j.FinishedUtc)) AS AvgSeconds, MAX(DATEDIFF(SECOND, j.StartedUtc, j.FinishedUtc)) AS LongestSeconds,
       AVG(DATEDIFF(SECOND, j.RequestedUtc, j.StartedUtc)) AS AvgWaitToStartSeconds,
       CAST(SUM(CAST(ISNULL(j.FileBytes, 0) AS BIGINT)) / 1048576.0 AS DECIMAL(12, 1)) AS FilesMB,
       SUM(CASE WHEN j.IncludeRaw = 1 THEN 1 ELSE 0 END) AS WithRawJson, SUM(CASE WHEN j.Attempts > 1 THEN 1 ELSE 0 END) AS TriedMoreThanOnce
FROM app.ExportJob AS j
WHERE j.RequestedUtc >= @from
GROUP BY j.Status
ORDER BY Exports DESC;

/* 4. The longest exports. */
SELECT TOP (20) j.JobId, j.Status, j.RequestedUtc, DATEDIFF(SECOND, j.RequestedUtc, j.StartedUtc) AS WaitToStartSeconds,
       DATEDIFF(SECOND, j.StartedUtc, j.FinishedUtc) AS Seconds, j.RowsWritten, j.Matches, j.MaxRows, j.IncludeRaw, j.Attempts,
       CAST(j.FileBytes / 1048576.0 AS DECIMAL(12, 1)) AS FileMB,
       CAST(j.RowsWritten / NULLIF(DATEDIFF(SECOND, j.StartedUtc, j.FinishedUtc), 0) AS BIGINT) AS RowsPerSecond
FROM app.ExportJob AS j
WHERE j.RequestedUtc >= @from
ORDER BY DATEDIFF(SECOND, j.StartedUtc, j.FinishedUtc) DESC;
