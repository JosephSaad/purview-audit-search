/*
    Check-IndexUse.sql

    Which indexes are read, and how often each is written. Every index is written by each merge; one that is
    never read costs merge time and disk space for nothing. Run it in SSMS, in the application's database. It
    only reads, and is safe while a load runs.

    It needs VIEW DATABASE STATE only (VIEW DATABASE PERFORMANCE STATE on SQL Server 2022). With a server-level
    right as well (VIEW SERVER STATE, or VIEW SERVER PERFORMANCE STATE on 2022) it adds result 4, SQL Server's
    own count of how many queries used each index and when the last one did; without it, result 4 is a note.

    The counts start again when SQL Server restarts, and a table's counts also start again if SQL Server drops
    it from memory, so look at CountingSince first: a few days that include real searching are needed before an
    index with no reads can be called unused. The index the table is stored in (CLUSTERED) and the unique ones
    are needed whatever their counts.

    Result 1: when SQL Server started (tempdb is made new at each start).
    Result 2: the record table's indexes: size, reads (RangeReads + RowLookups) and writes, counted in rows
              and ranges touched, not in queries.
    Result 3: the same for every other index over 100 MB in the database (the field tables).
    Result 4: with the server-level right: queries that used each index of the record table, and the last time.
*/
/* 1. Counting since. */
SELECT create_date AS CountingSince, DATEDIFF(HOUR, create_date, SYSDATETIME()) AS HoursOfCounting
FROM sys.databases WHERE name = N'tempdb';

DROP TABLE IF EXISTS #size;
SELECT object_id, index_id, SUM(reserved_page_count) / 128.0 AS ReservedMB, SUM(row_count) AS Rows
INTO #size FROM sys.dm_db_partition_stats GROUP BY object_id, index_id;

DROP TABLE IF EXISTS #use;
SELECT o.object_id, o.index_id, SUM(o.range_scan_count) AS RangeReads, SUM(o.singleton_lookup_count) AS RowLookups,
       SUM(o.leaf_insert_count) AS RowsInserted, SUM(o.leaf_update_count) AS RowsUpdated,
       SUM(o.leaf_delete_count + o.leaf_ghost_count) AS RowsDeleted
INTO #use FROM sys.dm_db_index_operational_stats(DB_ID(), NULL, NULL, NULL) AS o GROUP BY o.object_id, o.index_id;

/* 2. The record table's indexes. */
SELECT i.name AS IndexName, i.type_desc AS IndexType, i.is_unique AS IsUnique, CAST(z.ReservedMB AS DECIMAL(14, 1)) AS ReservedMB,
       ISNULL(u.RangeReads, 0) AS RangeReads, ISNULL(u.RowLookups, 0) AS RowLookups,
       ISNULL(u.RangeReads, 0) + ISNULL(u.RowLookups, 0) AS Reads,
       ISNULL(u.RowsInserted, 0) AS RowsInserted, ISNULL(u.RowsUpdated, 0) AS RowsUpdated, ISNULL(u.RowsDeleted, 0) AS RowsDeleted
FROM sys.indexes AS i
JOIN #size AS z ON z.object_id = i.object_id AND z.index_id = i.index_id
LEFT JOIN #use AS u ON u.object_id = i.object_id AND u.index_id = i.index_id
WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord')
ORDER BY i.index_id;

/* 3. Every other index over 100 MB. */
SELECT SCHEMA_NAME(t.schema_id) AS SchemaName, t.name AS TableName, ISNULL(i.name, N'(heap)') AS IndexName, i.type_desc AS IndexType,
       CAST(z.ReservedMB AS DECIMAL(14, 1)) AS ReservedMB, z.Rows,
       ISNULL(u.RangeReads, 0) + ISNULL(u.RowLookups, 0) AS Reads,
       ISNULL(u.RowsInserted, 0) AS RowsInserted, ISNULL(u.RowsUpdated, 0) AS RowsUpdated, ISNULL(u.RowsDeleted, 0) AS RowsDeleted
FROM sys.indexes AS i
JOIN sys.tables AS t ON t.object_id = i.object_id
JOIN #size AS z ON z.object_id = i.object_id AND z.index_id = i.index_id
LEFT JOIN #use AS u ON u.object_id = i.object_id AND u.index_id = i.index_id
WHERE i.object_id <> OBJECT_ID(N'audit.AuditRecord') AND z.ReservedMB >= 100
ORDER BY z.ReservedMB DESC;

/* 4. Queries that used each index of the record table: needs the server-level right. */
BEGIN TRY
    EXEC (N'
    SELECT i.name AS IndexName, ISNULL(s.user_seeks, 0) AS Seeks, ISNULL(s.user_scans, 0) AS Scans, ISNULL(s.user_lookups, 0) AS Lookups,
           ISNULL(s.user_seeks, 0) + ISNULL(s.user_scans, 0) + ISNULL(s.user_lookups, 0) AS QueriesThatReadIt,
           ISNULL(s.user_updates, 0) AS QueriesThatWroteIt,
           (SELECT MAX(v) FROM (VALUES (s.last_user_seek), (s.last_user_scan), (s.last_user_lookup)) AS x(v)) AS LastRead,
           s.last_user_update AS LastWrite
    FROM sys.indexes AS i
    LEFT JOIN sys.dm_db_index_usage_stats AS s ON s.object_id = i.object_id AND s.index_id = i.index_id AND s.database_id = DB_ID()
    WHERE i.object_id = OBJECT_ID(N''audit.AuditRecord'')
    ORDER BY i.index_id;');
END TRY
BEGIN CATCH
    SELECT 'Not shown: this account has no server-level right to the query counts. Results 2 and 3 are complete without it.' AS Note;
END CATCH;

DROP TABLE #size;
DROP TABLE #use;
