/*
    Check-MergeProgress.sql

    What a long merge is doing right now. Run both in SSMS, in the application's database
    (the one that holds the audit and shred schemas), while the merge is running.
    They only read; they change nothing and do not block the merge.
    The account needs VIEW DATABASE STATE (and VIEW SERVER STATE to see other sessions).
*/

/* 1. What is running in this database right now: the statement, how long, what it waits for, on how many cores. */
SELECT r.session_id, r.status, r.wait_type, r.dop, r.total_elapsed_time / 60000 AS minutes,
       SUBSTRING(t.text, r.statement_start_offset / 2 + 1, 300) AS statement_text
FROM sys.dm_exec_requests AS r
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE r.session_id <> @@SPID AND r.database_id = DB_ID();

/* 2. Rows in each searchable-field table, the merge's uncommitted rows included.
      Run it twice, a minute apart: the table whose count grows is the one being written. */
SELECT t.name, SUM(ps.row_count) AS row_count
FROM sys.dm_db_partition_stats AS ps
JOIN sys.tables AS t ON t.object_id = ps.object_id
WHERE SCHEMA_NAME(t.schema_id) = N'shred' AND ps.index_id IN (0, 1)
GROUP BY t.name
ORDER BY row_count DESC;
