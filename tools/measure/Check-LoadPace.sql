/*
    Check-LoadPace.sql

    How fast the loads have run: each load's download and merge times and its records an hour, then the same
    summed by size of load, by day, and overall. Use it to see where the time goes, and to compare before and
    after a change of settings. Run it in SSMS, in the application's database. It only reads audit.Load, and is
    safe while a load runs.

    Times are UTC. A load that was stopped and resumed counts the time it sat stopped. Since merging during the
    download was turned on, part of the merge is inside DownloadMin; MergeAfterMin is only what was left.

    Result 1, one row for each merged load, newest first:
      RangeHours        hours of audit records the load covered
      DownloadMin       from the load's start to the end of its download
      MergeAfterMin     from the end of the download to the end of the merge
      IdleBeforeMin     from the end of the load before it to this load's start (a stop, a wait for searches)
      DownloadPerHour   records downloaded an hour of download
      TotalPerHour      records downloaded an hour of the whole load
      KeptPercent       records added, as a share of those downloaded
      BehindHours       how old the load's newest record was when the load finished
    Result 2: by source and size of load.  Result 3: by day the load finished.  Result 4: by source, overall.
*/
DECLARE @Days INT = 14;   -- how far back to look

DROP TABLE IF EXISTS #l;
SELECT LoadId, SourceKey, RangeStartUtc, RangeEndUtc, StartedUtc, DownloadedUtc, MergedUtc,
       CAST(ISNULL(RowsStaged, 0) AS BIGINT) AS RowsStaged, CAST(ISNULL(RowsAdded, 0) AS BIGINT) AS RowsAdded,
       CAST(ISNULL(RowsAlreadyLoaded, 0) AS BIGINT) AS RowsAlreadyLoaded, CAST(ISNULL(RowsExcluded, 0) AS BIGINT) AS RowsExcluded,
       Searches, SearchesResubmitted,
       DATEDIFF(MINUTE, RangeStartUtc, RangeEndUtc) / 60.0 AS RangeHours,
       DATEDIFF(SECOND, StartedUtc, DownloadedUtc) / 60.0 AS DownloadMin,
       DATEDIFF(SECOND, DownloadedUtc, MergedUtc) / 60.0 AS MergeAfterMin,
       DATEDIFF(SECOND, StartedUtc, MergedUtc) / 60.0 AS TotalMin,
       DATEDIFF(SECOND, LAG(MergedUtc) OVER (ORDER BY LoadId), StartedUtc) / 60.0 AS IdleBeforeMin
INTO #l
FROM audit.Load
WHERE MergedUtc IS NOT NULL AND StartedUtc IS NOT NULL AND DownloadedUtc IS NOT NULL;

DELETE FROM #l WHERE MergedUtc < DATEADD(DAY, -@Days, SYSUTCDATETIME());

/* 1. Each load. */
SELECT LoadId, SourceKey, RangeStartUtc, RangeEndUtc, CAST(RangeHours AS DECIMAL(9, 1)) AS RangeHours,
       StartedUtc, MergedUtc, RowsStaged, RowsAdded, RowsAlreadyLoaded, RowsExcluded, Searches, SearchesResubmitted,
       CAST(DownloadMin AS DECIMAL(9, 1)) AS DownloadMin, CAST(MergeAfterMin AS DECIMAL(9, 1)) AS MergeAfterMin,
       CAST(TotalMin AS DECIMAL(9, 1)) AS TotalMin, CAST(IdleBeforeMin AS DECIMAL(9, 1)) AS IdleBeforeMin,
       CAST(RowsStaged / NULLIF(DownloadMin, 0) * 60 AS BIGINT) AS DownloadPerHour,
       CAST(RowsStaged / NULLIF(TotalMin, 0) * 60 AS BIGINT) AS TotalPerHour,
       CAST(RowsStaged / NULLIF(Searches, 0) AS BIGINT) AS RecordsPerSearch,
       CAST(100.0 * RowsAdded / NULLIF(RowsStaged, 0) AS DECIMAL(5, 1)) AS KeptPercent,
       CAST(DATEDIFF(MINUTE, RangeEndUtc, MergedUtc) / 60.0 AS DECIMAL(9, 1)) AS BehindHours
FROM #l
ORDER BY LoadId DESC;

/* 2. By source and size of load: where small loads lose time against big ones. */
SELECT SourceKey, b.Size, COUNT(*) AS Loads, SUM(RowsStaged) AS Records,
       CAST(SUM(DownloadMin) / 60 AS DECIMAL(9, 1)) AS DownloadHours, CAST(SUM(MergeAfterMin) / 60 AS DECIMAL(9, 1)) AS MergeAfterHours,
       CAST(SUM(RowsStaged) / NULLIF(SUM(DownloadMin), 0) * 60 AS BIGINT) AS DownloadPerHour,
       CAST(SUM(RowsStaged) / NULLIF(SUM(TotalMin), 0) * 60 AS BIGINT) AS TotalPerHour,
       CAST(AVG(TotalMin) AS DECIMAL(9, 1)) AS AvgTotalMin
FROM #l
CROSS APPLY (SELECT CASE WHEN RowsStaged < 100000 THEN '1: under 100 thousand' WHEN RowsStaged < 2000000 THEN '2: 100 thousand to 2 million'
                         WHEN RowsStaged < 5000000 THEN '3: 2 to 5 million' WHEN RowsStaged < 10000000 THEN '4: 5 to 10 million'
                         ELSE '5: 10 million or more' END AS Size) AS b
GROUP BY SourceKey, b.Size
ORDER BY SourceKey, b.Size;

/* 3. By day: what a day of loading achieved, and how much of it was idle. */
SELECT CAST(MergedUtc AS DATE) AS DayUtc, COUNT(*) AS Loads, SUM(RowsStaged) AS RecordsDownloaded, SUM(RowsAdded) AS RecordsAdded,
       CAST(SUM(DownloadMin) / 60 AS DECIMAL(9, 1)) AS DownloadHours, CAST(SUM(MergeAfterMin) / 60 AS DECIMAL(9, 1)) AS MergeAfterHours,
       CAST(SUM(CASE WHEN IdleBeforeMin > 0 THEN IdleBeforeMin ELSE 0 END) / 60 AS DECIMAL(9, 1)) AS IdleHours,
       CAST(SUM(RangeHours) AS DECIMAL(9, 1)) AS HoursOfRecordsCovered
FROM #l
GROUP BY CAST(MergedUtc AS DATE)
ORDER BY DayUtc DESC;

/* 4. By source, overall. */
SELECT SourceKey, COUNT(*) AS Loads, MIN(StartedUtc) AS FirstStartUtc, MAX(MergedUtc) AS LastMergedUtc,
       SUM(RowsStaged) AS RecordsDownloaded, SUM(RowsAdded) AS RecordsAdded, SUM(RowsExcluded) AS RecordsLeftOut,
       CAST(SUM(TotalMin) / 60 AS DECIMAL(9, 1)) AS LoadHours,
       CAST(SUM(RowsStaged) / NULLIF(SUM(TotalMin), 0) * 60 AS BIGINT) AS TotalPerHour,
       CAST(SUM(RowsStaged) / NULLIF(SUM(RangeHours), 0) * 24 AS BIGINT) AS RecordsPerDayOfAudit,
       SUM(Searches) AS Searches, SUM(SearchesResubmitted) AS SearchesResubmitted
FROM #l
GROUP BY SourceKey
ORDER BY RecordsDownloaded DESC;

DROP TABLE #l;
