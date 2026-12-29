/*
    Check-RecordsByDay.sql

    How many records each source holds for each day, which days of the week are busy, and which activities
    make up the volume. It reads the small daily summary (audit.OperationDaily), not the record table, so it
    answers in a moment and is safe while a load runs. Run it in SSMS, in the application's database.
    Days are UTC days. The newest day is partial until the loads reach its end.

    Result 1: records for each day and source, newest first.
    Result 2: the average for each day of the week, by source: what a load on that day has to carry.
    Result 3: the 25 busiest activities of each source over the period, with their share of the source.
*/
DECLARE @Days INT = 35;   -- how far back to look
DECLARE @from DATE = DATEADD(DAY, -@Days, CAST(SYSUTCDATETIME() AS DATE));

/* 1. Each day. */
SELECT d.Day, DATENAME(WEEKDAY, d.Day) AS DayOfWeek, d.SourceKey, SUM(d.Records) AS Records, COUNT(*) AS Activities
FROM audit.OperationDaily AS d
WHERE d.Day >= @from
GROUP BY d.Day, d.SourceKey
ORDER BY d.Day DESC, Records DESC;

/* 2. By day of the week. */
SELECT x.SourceKey, x.DayOfWeek, COUNT(*) AS Days, AVG(x.Records) AS AvgRecords, MIN(x.Records) AS FewestRecords, MAX(x.Records) AS MostRecords
FROM (SELECT d.SourceKey, d.Day, DATENAME(WEEKDAY, d.Day) AS DayOfWeek, (DATEDIFF(DAY, '19000101', d.Day) % 7) AS DayNo, SUM(d.Records) AS Records
      FROM audit.OperationDaily AS d
      WHERE d.Day >= @from
      GROUP BY d.SourceKey, d.Day) AS x
GROUP BY x.SourceKey, x.DayOfWeek, x.DayNo
ORDER BY x.SourceKey, x.DayNo;

/* 3. The busiest activities. */
SELECT r.SourceKey, r.Operation, r.Records, CAST(100.0 * r.Records / NULLIF(r.SourceRecords, 0) AS DECIMAL(5, 1)) AS PercentOfSource, r.DaysSeen
FROM (SELECT d.SourceKey, d.Operation, SUM(d.Records) AS Records, COUNT(DISTINCT d.Day) AS DaysSeen,
             SUM(SUM(d.Records)) OVER (PARTITION BY d.SourceKey) AS SourceRecords,
             ROW_NUMBER() OVER (PARTITION BY d.SourceKey ORDER BY SUM(d.Records) DESC) AS n
      FROM audit.OperationDaily AS d
      WHERE d.Day >= @from
      GROUP BY d.SourceKey, d.Operation) AS r
WHERE r.n <= 25
ORDER BY r.SourceKey, r.Records DESC;
