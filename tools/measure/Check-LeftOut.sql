/*
    Check-LeftOut.sql

    Which records the loads downloaded and then left out, and why. A record is left out when it belongs to
    another service than its source asks for ("Service: ..."), or when an exclusion rule matches it
    ("Rule n: field = value"; the rules are in audit.ExclusionRule). Health shows the count as "Left out".
    Run it in SSMS, in the application's database. It only reads, and is safe while a load runs.

    First result: one row for each source and reason, over every merged load.
      Records          how many were left out for that reason
      PercentOfSource  their share of all the records that source's loads downloaded
    Second result: the same for each of the last 20 merged loads, newest first.
*/
WITH staged AS (
    SELECT SourceKey, SUM(CAST(RowsStaged AS BIGINT)) AS Downloaded
    FROM audit.Load WHERE MergedUtc IS NOT NULL GROUP BY SourceKey
)
SELECT l.SourceKey, x.Reason, SUM(x.Records) AS Records,
       CAST(100.0 * SUM(x.Records) / NULLIF(MAX(s.Downloaded), 0) AS DECIMAL(6, 2)) AS PercentOfSource,
       COUNT(DISTINCT x.LoadId) AS Loads, MIN(l.RangeStartUtc) AS FirstRangeUtc, MAX(l.RangeEndUtc) AS LastRangeUtc
FROM audit.LoadExclusion AS x
JOIN audit.Load AS l ON l.LoadId = x.LoadId
JOIN staged AS s ON s.SourceKey = l.SourceKey
GROUP BY l.SourceKey, x.Reason
ORDER BY l.SourceKey, Records DESC;

SELECT l.LoadId, l.SourceKey, l.RangeStartUtc, l.RangeEndUtc, l.RowsStaged, x.Reason, x.Records,
       CAST(100.0 * x.Records / NULLIF(l.RowsStaged, 0) AS DECIMAL(6, 2)) AS PercentOfLoad
FROM audit.LoadExclusion AS x
JOIN audit.Load AS l ON l.LoadId = x.LoadId
WHERE l.LoadId IN (SELECT TOP (20) LoadId FROM audit.Load WHERE MergedUtc IS NOT NULL ORDER BY LoadId DESC)
ORDER BY l.LoadId DESC, x.Records DESC;
