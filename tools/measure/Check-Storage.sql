/*
    Check-Storage.sql

    How big the database is and how healthy the record table's indexes are. Run it in SSMS, in the
    application's database. It only reads. The account needs VIEW DATABASE STATE. Results 1 to 3 are quick;
    result 4 reads the columnstore's row group list and can take a minute on hundreds of millions of records.

    Result 1: the database's settings that matter to the load (recovery model, row versioning, MAXDOP).
    Result 2: its files: size, space used, growth step. A small growth step on a big file makes merges wait.
    Result 3: every table by size, with its row count.
    Result 4: each index of the record table, its size and compression.
    Result 5: the search index's row groups by state. Many OPEN or small COMPRESSED groups, or a large share
              of deleted rows, make searches slower until the server tidies them.
    Result 6: transaction log use right now.
*/
/* 1. Settings. */
SELECT d.name AS DatabaseName, d.recovery_model_desc AS RecoveryModel, d.is_read_committed_snapshot_on AS RowVersioningOn,
       d.compatibility_level AS CompatibilityLevel, d.is_auto_create_stats_on AS AutoCreateStats, d.is_auto_update_stats_on AS AutoUpdateStats,
       d.is_auto_update_stats_async_on AS AutoUpdateStatsAsync,
       (SELECT CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY') AS AsyncAtLowPriority, d.delayed_durability_desc AS DelayedDurability,
       (SELECT CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'MAXDOP') AS DatabaseMaxDop,
       (SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = N'max degree of parallelism') AS ServerMaxDop
FROM sys.databases AS d
WHERE d.database_id = DB_ID();

/* 2. Files. */
SELECT f.name AS FileName, f.type_desc AS FileType, CAST(f.size / 128.0 AS DECIMAL(14, 1)) AS SizeMB,
       CAST(FILEPROPERTY(f.name, 'SpaceUsed') / 128.0 AS DECIMAL(14, 1)) AS UsedMB,
       CASE WHEN f.is_percent_growth = 1 THEN CONCAT(f.growth, N' %') ELSE CONCAT(CAST(f.growth / 128.0 AS DECIMAL(14, 1)), N' MB') END AS GrowthStep,
       CASE f.max_size WHEN -1 THEN N'no limit' WHEN 0 THEN N'no growth' ELSE CONCAT(CAST(f.max_size / 128.0 AS DECIMAL(14, 1)), N' MB') END AS MaxSize
FROM sys.database_files AS f;

/* 3. Tables by size. */
SELECT SCHEMA_NAME(t.schema_id) AS SchemaName, t.name AS TableName,
       SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS Rows,
       CAST(SUM(ps.reserved_page_count) / 128.0 AS DECIMAL(14, 1)) AS ReservedMB,
       CAST(SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS DECIMAL(14, 1)) AS TableMB,
       CAST(SUM(CASE WHEN ps.index_id > 1 THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS DECIMAL(14, 1)) AS OtherIndexesMB,
       COUNT(DISTINCT ps.partition_number) AS Partitions
FROM sys.dm_db_partition_stats AS ps
JOIN sys.tables AS t ON t.object_id = ps.object_id
GROUP BY t.schema_id, t.name
ORDER BY SUM(ps.reserved_page_count) DESC;

/* 4. The record table's indexes. */
SELECT i.name AS IndexName, i.type_desc AS IndexType, SUM(ps.row_count) AS Rows,
       CAST(SUM(ps.reserved_page_count) / 128.0 AS DECIMAL(14, 1)) AS ReservedMB,
       MAX(p.data_compression_desc) AS Compression, COUNT(*) AS Partitions
FROM sys.indexes AS i
JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
JOIN sys.partitions AS p ON p.partition_id = ps.partition_id
WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord')
GROUP BY i.name, i.type_desc, i.index_id
ORDER BY i.index_id;

/* 5. The search index's row groups. */
SELECT i.name AS IndexName, g.state_desc AS State, COUNT(*) AS RowGroups, SUM(g.total_rows) AS Rows,
       SUM(ISNULL(g.deleted_rows, 0)) AS DeletedRows,
       CAST(100.0 * SUM(ISNULL(g.deleted_rows, 0)) / NULLIF(SUM(g.total_rows), 0) AS DECIMAL(5, 1)) AS DeletedPercent,
       AVG(g.total_rows) AS AvgRowsPerGroup, MIN(g.total_rows) AS SmallestGroup,
       SUM(CASE WHEN g.state_desc = 'COMPRESSED' AND g.total_rows < 100000 THEN 1 ELSE 0 END) AS GroupsUnder100Thousand,
       CAST(SUM(g.size_in_bytes) / 1048576.0 AS DECIMAL(14, 1)) AS SizeMB
FROM sys.dm_db_column_store_row_group_physical_stats AS g
JOIN sys.indexes AS i ON i.object_id = g.object_id AND i.index_id = g.index_id
WHERE g.object_id = OBJECT_ID(N'audit.AuditRecord')
GROUP BY i.name, g.state_desc
ORDER BY i.name, Rows DESC;

/* 6. Transaction log. */
SELECT CAST(total_log_size_in_bytes / 1048576.0 AS DECIMAL(14, 1)) AS LogSizeMB,
       CAST(used_log_space_in_bytes / 1048576.0 AS DECIMAL(14, 1)) AS LogUsedMB,
       CAST(used_log_space_in_percent AS DECIMAL(5, 1)) AS LogUsedPercent,
       (SELECT log_reuse_wait_desc FROM sys.databases WHERE database_id = DB_ID()) AS WhatHoldsTheLog
FROM sys.dm_db_log_space_usage;
