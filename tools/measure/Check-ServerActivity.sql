/*
    Check-ServerActivity.sql

    What the SQL Server is busy with: run it while a merge or a search is slow, to see what it waits for and
    what else is running. It only reads. It takes about 30 seconds, because result 5 measures the waits over
    that long. Results 1 to 7 need VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022 and later):
    without it each says so in one line, and results 8 to 11 still answer, from what the database itself may
    show. Result 8 reads the backup history in msdb and is skipped if that is not allowed.

    Result 1: the server: cores, memory, MAXDOP, how long it has been up.
    Result 2: everything running now, on every database: what it waits for, who blocks it, on how many cores,
              how much memory it was granted, how much tempdb it uses.
    Result 3: who is blocked, and by whom (empty when nothing is blocked).
    Result 4: queries waiting for memory (empty when none is waiting).
    Result 5: what the server waited for in the last 30 seconds, most first.
    Result 6: how slow each file of this database and of tempdb answers (ms per read and per write, since the
              server started). Over 20 ms on the data files or 5 ms on the log points to the disks.
    Result 7: tempdb use right now.
    Result 8: backups of this database in the last 7 days: a merge that overlaps a full backup runs slower.
    Result 9: this database's settings that decide how a merge runs, and what its log waits for.
    Result 10: what the load itself says it is doing: the unfinished load, its merge step, its searches by state.
    Result 11: this database's files and log: size, used, free.
*/
SET NOCOUNT ON;

/* 1. The server. */
BEGIN TRY
    SELECT i.cpu_count AS Cores, CAST(i.physical_memory_kb / 1048576.0 AS DECIMAL(9, 1)) AS ServerMemoryGB,
           CAST(i.committed_kb / 1048576.0 AS DECIMAL(9, 1)) AS SqlMemoryInUseGB, CAST(i.committed_target_kb / 1048576.0 AS DECIMAL(9, 1)) AS SqlMemoryTargetGB,
           (SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = N'max degree of parallelism') AS ServerMaxDop,
           (SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = N'cost threshold for parallelism') AS CostThreshold,
           (SELECT CAST(value_in_use AS BIGINT) FROM sys.configurations WHERE name = N'max server memory (MB)') AS MaxServerMemoryMB,
           i.sqlserver_start_time AS ServerStarted, CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(40)) AS Version,
           CAST(SERVERPROPERTY('Edition') AS NVARCHAR(80)) AS Edition
    FROM sys.dm_os_sys_info AS i;

END TRY
BEGIN CATCH
    SELECT N'Result 1 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 2. Everything running now. */
BEGIN TRY
    SELECT r.session_id AS SessionId, DB_NAME(r.database_id) AS DatabaseName, r.status AS Status, r.command AS Command,
           r.wait_type AS WaitsFor, r.wait_time / 1000 AS WaitSec, r.blocking_session_id AS BlockedBy, r.dop AS Cores,
           r.total_elapsed_time / 60000 AS RunningMin, r.cpu_time / 1000 AS CpuSec, r.logical_reads AS PagesRead, r.writes AS PagesWritten,
           CAST(g.granted_memory_kb / 1024.0 AS DECIMAL(12, 1)) AS MemoryGrantedMB,
           CAST((u.user_objects_alloc_page_count + u.internal_objects_alloc_page_count) / 128.0 AS DECIMAL(12, 1)) AS TempdbMB,
           r.percent_complete AS PercentComplete, s.program_name AS Program,
           SUBSTRING(t.text, r.statement_start_offset / 2 + 1, 300) AS StatementText
    FROM sys.dm_exec_requests AS r
    JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
    LEFT JOIN sys.dm_exec_query_memory_grants AS g ON g.session_id = r.session_id AND g.request_id = r.request_id
    LEFT JOIN (SELECT session_id, request_id, SUM(user_objects_alloc_page_count) AS user_objects_alloc_page_count,
                      SUM(internal_objects_alloc_page_count) AS internal_objects_alloc_page_count
               FROM sys.dm_db_task_space_usage GROUP BY session_id, request_id) AS u ON u.session_id = r.session_id AND u.request_id = r.request_id
    OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
    WHERE r.session_id <> @@SPID AND s.is_user_process = 1
    ORDER BY r.total_elapsed_time DESC;

END TRY
BEGIN CATCH
    SELECT N'Result 2 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 3. Who is blocked, and by whom. */
BEGIN TRY
    SELECT r.session_id AS BlockedSession, r.blocking_session_id AS BlockedBy, r.wait_type AS WaitsFor, r.wait_time / 1000 AS WaitSec,
           r.wait_resource AS WaitsOn, DB_NAME(r.database_id) AS DatabaseName,
           SUBSTRING(t.text, r.statement_start_offset / 2 + 1, 300) AS BlockedStatement,
           (SELECT TOP (1) LEFT(bt.text, 300) FROM sys.dm_exec_connections AS c CROSS APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS bt
            WHERE c.session_id = r.blocking_session_id) AS BlockersLastStatement
    FROM sys.dm_exec_requests AS r
    OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
    WHERE r.blocking_session_id <> 0;

END TRY
BEGIN CATCH
    SELECT N'Result 3 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 4. Queries waiting for memory. */
BEGIN TRY
    SELECT g.session_id AS SessionId, g.request_time AS AskedAt, CAST(g.requested_memory_kb / 1024.0 AS DECIMAL(12, 1)) AS AskedMB,
           g.dop AS Cores, g.wait_time_ms / 1000 AS WaitSec
    FROM sys.dm_exec_query_memory_grants AS g
    WHERE g.grant_time IS NULL;

END TRY
BEGIN CATCH
    SELECT N'Result 4 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 5. What the server waited for over 30 seconds. */
BEGIN TRY
    DROP TABLE IF EXISTS #w;
    SELECT wait_type, waiting_tasks_count, wait_time_ms, signal_wait_time_ms INTO #w FROM sys.dm_os_wait_stats;
    WAITFOR DELAY '00:00:30';
    SELECT TOP (15) n.wait_type AS WaitType, n.waiting_tasks_count - w.waiting_tasks_count AS Waits,
           CAST((n.wait_time_ms - w.wait_time_ms) / 1000.0 AS DECIMAL(12, 1)) AS WaitSec,
           CAST((n.signal_wait_time_ms - w.signal_wait_time_ms) / 1000.0 AS DECIMAL(12, 1)) AS OfWhichWaitingForACoreSec
    FROM sys.dm_os_wait_stats AS n
    JOIN #w AS w ON w.wait_type = n.wait_type
    WHERE n.wait_time_ms > w.wait_time_ms
      AND n.wait_type NOT LIKE N'SLEEP%' AND n.wait_type NOT LIKE N'XE%' AND n.wait_type NOT LIKE N'BROKER%'
      AND n.wait_type NOT LIKE N'HADR%' AND n.wait_type NOT LIKE N'QDS%' AND n.wait_type NOT LIKE N'SP_SERVER%'
      AND n.wait_type NOT LIKE N'PREEMPTIVE%' AND n.wait_type NOT LIKE N'%_IDLE'
      AND n.wait_type NOT IN (N'WAITFOR', N'LAZYWRITER_SLEEP', N'SQLTRACE_BUFFER_FLUSH', N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP', N'CHECKPOINT_QUEUE',
                              N'REQUEST_FOR_DEADLOCK_SEARCH', N'LOGMGR_QUEUE', N'DIRTY_PAGE_POLL', N'DISPATCHER_QUEUE_SEMAPHORE', N'CLR_AUTO_EVENT',
                              N'CLR_MANUAL_EVENT', N'CLR_SEMAPHORE', N'ONDEMAND_TASK_QUEUE', N'FT_IFTS_SCHEDULER_IDLE_WAIT', N'KSOURCE_WAKEUP',
                              N'RESOURCE_QUEUE', N'PWAIT_ALL_COMPONENTS_INITIALIZED', N'PWAIT_DIRECTLOGCONSUMER_GETNEXT', N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG',
                              N'PARALLEL_REDO_WORKER_WAIT_WORK', N'PVS_PREALLOCATE', N'SOS_WORK_DISPATCHER', N'STARTUP_DEPENDENCY_MANAGER', N'VDI_CLIENT_OTHER')
    ORDER BY n.wait_time_ms - w.wait_time_ms DESC;
    DROP TABLE #w;

END TRY
BEGIN CATCH
    SELECT N'Result 5 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 6. How slow the files answer. */
BEGIN TRY
    SELECT DB_NAME(v.database_id) AS DatabaseName, f.name AS FileName, f.type_desc AS FileType,
           v.num_of_reads AS Reads, CAST(1.0 * v.io_stall_read_ms / NULLIF(v.num_of_reads, 0) AS DECIMAL(9, 1)) AS MsPerRead,
           v.num_of_writes AS Writes, CAST(1.0 * v.io_stall_write_ms / NULLIF(v.num_of_writes, 0) AS DECIMAL(9, 1)) AS MsPerWrite,
           CAST(v.num_of_bytes_read / 1073741824.0 AS DECIMAL(12, 1)) AS ReadGB, CAST(v.num_of_bytes_written / 1073741824.0 AS DECIMAL(12, 1)) AS WrittenGB
    FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
    JOIN sys.master_files AS f ON f.database_id = v.database_id AND f.file_id = v.file_id
    WHERE v.database_id IN (DB_ID(), DB_ID(N'tempdb'))
    ORDER BY DatabaseName, f.file_id;

END TRY
BEGIN CATCH
    SELECT N'Result 6 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 7. tempdb right now. */
BEGIN TRY
    SELECT CAST(SUM(total_page_count) / 128.0 AS DECIMAL(14, 1)) AS TempdbSizeMB,
           CAST(SUM(unallocated_extent_page_count) / 128.0 AS DECIMAL(14, 1)) AS FreeMB,
           CAST(SUM(user_object_reserved_page_count) / 128.0 AS DECIMAL(14, 1)) AS TempTablesMB,
           CAST(SUM(internal_object_reserved_page_count) / 128.0 AS DECIMAL(14, 1)) AS SortsAndHashesMB,
           CAST(SUM(version_store_reserved_page_count) / 128.0 AS DECIMAL(14, 1)) AS RowVersionsMB
    FROM tempdb.sys.dm_db_file_space_usage;

END TRY
BEGIN CATCH
    SELECT N'Result 7 is not shown: this account may not read the server''s state. ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 8. Backups of this database in the last 7 days. */
BEGIN TRY
    SELECT CASE b.type WHEN 'D' THEN 'full' WHEN 'I' THEN 'differential' WHEN 'L' THEN 'log' ELSE b.type END AS BackupType,
           b.backup_start_date AS StartedLocal, b.backup_finish_date AS FinishedLocal,
           DATEDIFF(MINUTE, b.backup_start_date, b.backup_finish_date) AS Minutes,
           CAST(b.backup_size / 1073741824.0 AS DECIMAL(12, 2)) AS SizeGB
    FROM msdb.dbo.backupset AS b
    WHERE b.database_name = DB_NAME() AND b.backup_start_date >= DATEADD(DAY, -7, GETDATE())
    ORDER BY b.backup_start_date DESC;
END TRY
BEGIN CATCH
    SELECT 'The backup history could not be read: ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 9. This database's settings. Needs no right on the server. */
BEGIN TRY
    SELECT d.name AS DatabaseName, d.compatibility_level AS CompatibilityLevel, d.recovery_model_desc AS RecoveryModel,
           d.is_read_committed_snapshot_on AS ReadCommittedSnapshot, d.is_auto_update_stats_async_on AS StatisticsInBackground,
           (SELECT CAST(c.value AS INT) FROM sys.database_scoped_configurations AS c WHERE c.name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY') AS AtLowPriority,
           d.log_reuse_wait_desc AS LogWaitsFor,
           (SELECT CAST(c.value AS INT) FROM sys.database_scoped_configurations AS c WHERE c.name = N'MAXDOP') AS DatabaseMaxDop,
           CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(40)) AS Version, CAST(SERVERPROPERTY('Edition') AS NVARCHAR(80)) AS Edition
    FROM sys.databases AS d WHERE d.database_id = DB_ID();
END TRY
BEGIN CATCH
    SELECT N'Result 9 is not shown: ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 10. What the load says it is doing. */
BEGIN TRY
    /* Run as its own statement, so a database from before these columns were added gets the note, not an error for the whole file. */
    EXEC sys.sp_executesql N'
    SELECT l.LoadId, l.SourceKey, l.RangeStartUtc, l.RangeEndUtc, l.StartedUtc, l.DownloadedUtc, l.MergeStartedUtc, l.MergeStep, l.MergeStepUtc,
           DATEDIFF(MINUTE, ISNULL(l.MergeStepUtc, l.StartedUtc), SYSUTCDATETIME()) AS MinutesInThisStep,
           (SELECT COUNT(*) FROM audit.LoadWindow AS w WHERE w.Status = ''Submitted'') AS SearchesRunning,
           (SELECT COUNT(*) FROM audit.LoadWindow AS w WHERE w.Status IN (''Ready'', ''Downloading'')) AS SearchesDownloading,
           (SELECT COUNT(*) FROM audit.LoadWindow AS w WHERE w.Status = ''Loaded'') AS SearchesLoaded,
           (SELECT MAX(w.UpdatedUtc) FROM audit.LoadWindow AS w) AS LastChangeUtc
    FROM audit.Load AS l WHERE l.MergedUtc IS NULL ORDER BY l.LoadId;';
END TRY
BEGIN CATCH
    SELECT N'Result 10 is not shown: ' + ERROR_MESSAGE() AS Note;
END CATCH;

/* 11. This database's files and log. */
BEGIN TRY
    SELECT f.name AS FileName, f.type_desc AS FileType, CAST(f.size / 128.0 AS DECIMAL(14, 1)) AS SizeMB,
           CAST(FILEPROPERTY(f.name, 'SpaceUsed') / 128.0 AS DECIMAL(14, 1)) AS UsedMB,
           CAST((f.size - FILEPROPERTY(f.name, 'SpaceUsed')) / 128.0 AS DECIMAL(14, 1)) AS FreeMB,
           CASE WHEN f.is_percent_growth = 1 THEN CAST(f.growth AS VARCHAR(12)) + '%' ELSE CAST(f.growth / 128 AS VARCHAR(12)) + ' MB' END AS GrowsBy
    FROM sys.database_files AS f ORDER BY f.file_id;
END TRY
BEGIN CATCH
    SELECT N'Result 11 is not shown: ' + ERROR_MESSAGE() AS Note;
END CATCH;
