/*
    Check-PurgeBlocked.sql

    What a purge that does not move is waiting for. Run it in the audit database (1.2.0 or later) while Admin >
    Health shows a purge running and its "Last batch" time stays the same. It only reads, and takes a moment.

    Results 1 to 4 need no permission on the server. Result 1 needs the database role db_owner.
    Results 5 and 6 need VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022 and later): without it
    they are one line that says so. A database administrator can run the same file.

    Result 1: the oldest change open in this database, whose it is and what it is. Run this two or three times, a
              few seconds apart: a session that shows once is only passing by.
                Index maintenance: an ALTER INDEX ... REORGANIZE is running, most often a scheduled job of the
                database administrators. See result 2. Stopping it is safe: it keeps what it has done.
                A transaction open: a query window or a program changed something and neither committed nor rolled
                back. SSMS shows a window's session number in brackets on its tab. Commit or roll back there. The
                merge of a load is one long transaction as well: it ends by itself.
                A change under way: one statement of another session; TransactionName says which kind.
                The purge itself, SQL Server's own work, or none: nothing is named. Where result 2 says YES, index
                maintenance can still be the cause: it has no change open while it works through compact pages.
              Once it is let go, the purge carries on by itself.
    Result 2: whether index maintenance can hold up this database. It can where statistics are refreshed in the
              background and not at low priority, as Install-AuditSearch.ps1 set it before 1.2.1.
    Result 3: how far the purge has got.
    Result 4: whether a run (load or pipeline) is under way, the last one, and the load that is unfinished, if any.
    Result 5: the purge, the sessions between it and the one that holds it up, and what else runs here.
                Only THE PURGE: nothing blocks it, and WaitsFor says what it waits for.
                THE PURGE, CANCELLED: it was stopped in a query window that still holds its lock, and it will not
                go on. Close that window.
    Result 6: what the transaction log waits for.

    Look at what a session is doing before ending it: it may be someone's work. "Stop after this batch" is read
    between batches, so a purge that waits inside one does not see it until it moves again.
*/
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;     -- waits for no row
SET LOCK_TIMEOUT 5000;                                -- and at most 5 seconds for a table someone is altering

DECLARE @sid INT, @purgeId INT, @holder INT, @by INT, @head INT, @i INT = 0, @note NVARCHAR(400), @spid NVARCHAR(256), @tran NVARCHAR(256), @since DATETIME;
DECLARE @background BIT, @low INT, @exposed BIT = 0, @run BIT = 0;
SELECT TOP (1) @purgeId = PurgeId, @sid = CASE WHEN Outcome IS NULL AND EndedUtc IS NULL THEN SessionId END
FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC;
/* A row with no end is a purge only while its lock is held: one whose session was lost leaves the row as it was. */
IF APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 1 SET @sid = NULL;
IF APPLOCK_TEST(N'public', N'AuditSearch.Run', N'Exclusive', N'Session') = 0 SET @run = 1;
SELECT @background = is_auto_update_stats_async_on FROM sys.databases WHERE database_id = DB_ID();
SELECT @low = CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY';
IF @background = 1 AND ISNULL(@low, 0) = 0 SET @exposed = 1;

/* 1. The oldest open change. */
DROP TABLE IF EXISTS #open;
CREATE TABLE #open (K NVARCHAR(128) NULL, V NVARCHAR(256) NULL);
IF ISNULL(IS_ROLEMEMBER(N'db_owner'), 0) = 1 OR ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
    INSERT INTO #open (K, V) EXEC (N'DBCC OPENTRAN WITH TABLERESULTS, NO_INFOMSGS');
ELSE
    SET @note = N'Not shown: this account is not in the database role db_owner.';     -- DBCC answers it with no rows, which would read as none open
SELECT @spid = LTRIM(RTRIM(V)) FROM #open WHERE K = N'OLDACT_SPID';
SELECT @tran = V FROM #open WHERE K = N'OLDACT_NAME';
SELECT @since = TRY_CONVERT(DATETIME, V, 109) FROM #open WHERE K = N'OLDACT_STARTTIME';
SET @holder = TRY_CONVERT(INT, REPLACE(@spid, N's', N''));     -- SQL Server's own sessions read 12s
SELECT CASE WHEN @note IS NOT NULL THEN @note
            WHEN @holder <> ISNULL(@sid, -1) AND @spid NOT LIKE N'%s' AND @tran IN (N'ReorderPages', N'RebalanceSpaces', N'SwapPage', N'AllocUnlinkedReorgPage', N'DeallocUnlinkedReorgPage', N'sys.tuplemover')
                THEN N'INDEX MAINTENANCE is running: ALTER INDEX ... REORGANIZE'
            WHEN @holder <> ISNULL(@sid, -1) AND @spid NOT LIKE N'%s' AND @tran IN (N'user_transaction', N'implicit_transaction')
                THEN N'ANOTHER SESSION has a transaction open' + CASE WHEN @run = 1 AND EXISTS (SELECT 1 FROM audit.Load WHERE MergedUtc IS NULL AND MergeStep IS NOT NULL) THEN N'. A load is merging (result 4): this may be its merge, which ends by itself' ELSE N'' END
            WHEN @holder <> ISNULL(@sid, -1) AND @spid NOT LIKE N'%s' THEN N'ANOTHER SESSION has a change under way'
            ELSE CASE WHEN @holder IS NULL THEN N'No open change found' WHEN @spid LIKE N'%s' THEN N'The oldest open change is SQL Server''s own work' ELSE N'The oldest open change is the purge itself' END
                 + CASE WHEN @sid IS NOT NULL AND @exposed = 1 THEN N'. Index maintenance can still be the cause: run this again a few times, or ask a database administrator for result 5'
                        WHEN @sid IS NOT NULL AND @holder IS NULL THEN N'. If it stays so, the purge may have been cancelled in a query window that is still open: close that window' ELSE N'' END
       END + CASE WHEN @sid IS NULL AND @note IS NULL THEN N'. No purge is running' ELSE N'' END AS Finding,
       @spid AS Session, @since AS OpenSinceServerTime, DATEDIFF(SECOND, @since, GETDATE()) AS OpenSeconds, @tran AS TransactionName, @sid AS PurgeSession, GETDATE() AS ServerTime;

/* 2. Whether index maintenance can hold this database up. */
SELECT CASE WHEN @exposed = 1 THEN N'YES: a statistics refresh waiting for ALTER INDEX ... REORGANIZE holds up the purge, the merge and searches. Install-AuditSearch.ps1 of 1.2.1 or later puts it right'
            WHEN @background = 0 THEN N'No: statistics are not refreshed in the background'
            ELSE N'No: statistics are refreshed in the background at low priority' END AS IndexMaintenanceCanHoldItUp,
       @background AS StatisticsInBackground, ISNULL(CAST(@low AS NVARCHAR(20)), N'not in this version') AS AtLowPriority;

/* 3. The purge. */
SELECT PurgeId, StartedUtc, EndedUtc, ISNULL(Outcome, CASE WHEN @sid IS NOT NULL THEN 'running' WHEN EndedUtc IS NULL THEN 'its session was lost' END) AS Outcome,
       Phase, RecordsDeleted, FieldTable, FieldTablesDone, FieldTablesTotal, FieldRowsDeleted, LastProgressUtc,
       CASE WHEN @sid IS NOT NULL THEN DATEDIFF(MINUTE, LastProgressUtc, SYSUTCDATETIME()) END AS MinutesSinceLastBatch, Detail
FROM audit.PurgeRun WHERE PurgeId = @purgeId;

/* 4. The run and the load. A run whose process was ended keeps the status Running, so the run's lock is asked. */
SELECT CASE WHEN @run = 1 THEN N'A run is under way' ELSE N'No run is under way' END AS What,
       N'last pipeline run ' + CAST(r.RunId AS NVARCHAR(20)) AS Id, r.StartedUtc, r.Host AS Detail
FROM (VALUES (1)) AS one (N) OUTER APPLY (SELECT TOP (1) RunId, StartedUtc, Host FROM audit.PipelineRun ORDER BY RunId DESC) AS r
UNION ALL
SELECT N'Unfinished load', CONCAT(LoadId, N' ', SourceKey), StartedUtc, CONCAT(CASE WHEN DownloadedUtc IS NULL THEN N'downloading' ELSE N'downloaded' END, N', merge step: ' + MergeStep)
FROM audit.Load WHERE MergedUtc IS NULL;

/* 5 and 6. Who holds it up. */
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 0 AND ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER PERFORMANCE STATE'), 0) = 0
    SELECT N'Results 5 and 6 are not shown: this account may not read the server''s state. Ask a database administrator to run this file.' AS Note;
ELSE
BEGIN
    /* The line from the purge to the session at its head. One in between is often SQL Server's own background task. */
    DECLARE @line TABLE (Session INT NOT NULL PRIMARY KEY, Place INT NOT NULL);
    SET @head = @sid;
    WHILE @i < 20 AND @head IS NOT NULL AND NOT EXISTS (SELECT 1 FROM @line WHERE Session = @head)
    BEGIN
        INSERT INTO @line (Session, Place) VALUES (@head, @i);
        SET @by = (SELECT MAX(blocking_session_id) FROM sys.dm_exec_requests WHERE session_id = @head);
        IF ISNULL(@by, 0) <= 0 BREAK;
        SELECT @head = @by, @i += 1;
    END;
    SELECT CASE WHEN s.session_id = @sid AND r.session_id IS NULL THEN N'THE PURGE, CANCELLED: close its window' WHEN s.session_id = @sid THEN N'THE PURGE' WHEN s.session_id = @head THEN N'HOLDS IT UP' WHEN l.Session IS NOT NULL THEN N'waits in between' ELSE N'other' END AS Role,
           s.session_id AS Session, s.status AS Status, r.command AS Command, r.wait_type AS WaitsFor, r.wait_time / 60000 AS WaitMinutes, r.blocking_session_id AS BlockedBy,
           s.open_transaction_count AS OpenTransactions, s.last_request_start_time AS LastRequest, s.login_name AS Login, s.host_name AS Computer, s.program_name AS Program,
           r.wait_resource AS WaitsOn, SUBSTRING(t.text, ISNULL(r.statement_start_offset, 0) / 2 + 1, 300) AS StatementText
    FROM sys.dm_exec_sessions AS s
    LEFT JOIN @line AS l ON l.Session = s.session_id
    LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
    LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id AND c.parent_connection_id IS NULL
    OUTER APPLY sys.dm_exec_sql_text(ISNULL(r.sql_handle, c.most_recent_sql_handle)) AS t
    WHERE l.Session IS NOT NULL
       OR (s.is_user_process = 1 AND s.session_id <> @@SPID AND s.database_id = DB_ID() AND (r.session_id IS NOT NULL OR s.open_transaction_count > 0))
    ORDER BY ISNULL(l.Place, 100), s.session_id;

    SELECT log_reuse_wait_desc AS LogWaitsFor FROM sys.databases WHERE database_id = DB_ID();
END;
DROP TABLE IF EXISTS #open;
