#Requires -Version 7.2
<#
.SYNOPSIS
    Creates or upgrades the Purview Audit Search database.

.DESCRIPTION
    Safe to run again at any time: it creates what is missing, upgrades what is there, and keeps every setting it is
    not given, but for how statistics are refreshed (Get-StatisticsRefreshPlan says why). Run it once before the first load, and again after copying in a newer version.

      1. Creates the database when it does not exist (SIMPLE recovery: the bulk loads are minimally logged, and the
         data can be loaded again from Purview for as long as Purview keeps it).
      2. Runs every script in sql\ in order.
      3. Stores the settings given: -RetentionDays, -FirstLoadDays and -ReportingTimeZone (UTC unless set). A
         database this run creates keeps records 30 days and starts each source 7 days back unless told
         otherwise: the intake rules. More than 30 days of retention, or a first load reaching further back
         than 7 days, needs -OverrideIntakeLimit, and the override is written to the site's access log with
         -OverrideReason. A database that exists keeps what it has (180 days and the retention boundary where
         nothing was ever set) and is asked nothing when run again without them. -DatabaseMaxDop sets how many
         cores a query in this database may use, over the server's own setting (for a server kept at MAXDOP 1,
         as SharePoint asks). Without it the database is left as it is.
      4. Splits a NEW database's records by day, so the purge empties whole days at once in place of deleting
         their rows (-NoPartitionByDay leaves a new database unsplit). A database that already holds the record
         table is never split by an upgrade: tools\Convert-AuditSearchToDaily.ps1 reports what the split would
         take and makes it when told to.
      5. Gives -ServiceAccount (the account the scheduled load runs as) ownership of the build, and adds
         -WebAppAccount (the site's application pool account) to the role AuditSearchWebApp, which can run the
         search procedures and cannot select the records.

    Holds the run lock (AuditSearch.Run): it stops at once if a load or the pipeline is running.

    The account running this needs to create the database (or be db_owner of one a DBA created) and, for the two
    accounts, to create logins (securityadmin), or pass -SkipLogins and have a DBA create them.

.EXAMPLE
    ./Install-AuditSearch.ps1 -SqlServer sql01 -ServiceAccount 'CONTOSO\svc-auditsearch$' -WebAppAccount 'CONTOSO\svc-auditweb$'

.EXAMPLE
    ./Install-AuditSearch.ps1 -SqlServer sql01 -RetentionDays 30 -ReportingTimeZone 'Eastern Standard Time'

.EXAMPLE
    ./Install-AuditSearch.ps1 -SqlServer sql01 -RetentionDays 90 -OverrideIntakeLimit -OverrideReason 'Quarterly access reviews'
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [string] $ServiceAccount,
    [string] $WebAppAccount,
    [switch] $SkipLogins,
    # How long records are kept: 1 to 30 days, or up to 180 with -OverrideIntakeLimit. Kept as it is when not
    # given; 30 in a database this run creates.
    [ValidateRange(1, 180)] [int] $RetentionDays,
    # Needed where -RetentionDays is shorter than now and records older than it are held: the next purge deletes
    # them for good. Without it the installer says about how many, and changes nothing.
    [switch] $DeleteOlderRecords,
    # How far back a source never loaded starts: 1 to 7 days; more, or 0 for the retention boundary where that
    # is further back than 7 days, needs -OverrideIntakeLimit. Records then build up to RetentionDays as the
    # days pass. Kept as it is when not given; 7 in a database this run creates.
    [ValidateRange(0, 180)] [int] $FirstLoadDays,
    # Lets -RetentionDays go past 30 and a first load reach past 7 days. Each override is written to the site's
    # access log (app.AccessLog, action Admin) with the account that ran this and -OverrideReason.
    [switch] $OverrideIntakeLimit,
    [ValidateLength(0, 400)] [string] $OverrideReason,
    [string] $ReportingTimeZone,
    # The cores one query in this database may use (ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP), over the
    # server's max degree of parallelism; 0 hands it back to the server. Only this database: a server kept at 1 for
    # SharePoint keeps its other databases at 1. Kept as it is when not given.
    [ValidateRange(0, 64)] [int] $DatabaseMaxDop,
    # Splits the record table and the field tables of a database already in use by the day of the record, once, so
    # the purge empties whole days at once in place of deleting their rows. One way: there is no switch to undo
    # it. Every index is rebuilt (online on Enterprise and Developer; elsewhere searches wait). After it a record
    # is its RecordId at its time: see docs/DECISIONS.md. A new database is split without it. For a database that
    # holds records, tools\Convert-AuditSearchToDaily.ps1 says first what the split needs.
    [switch] $PartitionByDay,
    # Leaves a new database unsplit: its purge deletes rows in batches. It can be split later, at the cost of
    # rebuilding every index. No effect on a database that already holds the record table.
    [switch] $NoPartitionByDay
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'tools' 'RunLock.ps1')

# The scripts, in the order they must run. A new script is added here; none is renamed to make room.
$script:SqlScripts = @(
    'Create-AuditSearchSchema.sql'
    'Create-AuditSearchShredProcedure.sql'
    'Create-AuditSearchLoadProcedure.sql'
    'Create-AuditSearchPurgeProcedure.sql'
    'Create-AuditSearchCatalog.sql'
    'Create-AuditSearchAppSchema.sql'
)

function Write-Step { param([string] $Message) Write-Host ('{0:HH:mm:ss}  {1}' -f (Get-Date), $Message) }

function New-InstallConnectionString {
    param([string] $Catalog, [switch] $Unpooled)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Catalog; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $b['Application Name'] = 'AuditSearchInstall'
    if ($Unpooled) { $b['Pooling'] = $false }
    $b.ConnectionString
}

function Invoke-InstallSql {
    param([Parameter(Mandatory)][string] $Sql, [string] $Catalog = $Database, [hashtable] $Parameters = @{}, [switch] $Scalar, [int] $TimeoutSeconds = 0)
    $c = [System.Data.SqlClient.SqlConnection]::new((New-InstallConnectionString -Catalog $Catalog))
    $c.add_InfoMessage({ param($source, $e) foreach ($m in $e.Errors) { Write-Host ('          ' + $m.Message) } })
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $TimeoutSeconds
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        if ($Scalar) { return $cmd.ExecuteScalar() }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}

function Invoke-SqlFile {
    <# Runs a script with GO separators, split the way sqlcmd does: GO alone on a line (CRLF or LF). #>
    param([Parameter(Mandatory)][string] $Path)
    $text = Get-Content -LiteralPath $Path -Raw
    foreach ($batch in [regex]::Split($text, '(?im)^[ \t]*GO[ \t]*(?:--[^\r\n]*)?\r?$')) {
        if (-not [string]::IsNullOrWhiteSpace($batch)) { Invoke-InstallSql -Sql $batch }
    }
}

function ConvertTo-SqlName { param([string] $Name) '[' + $Name.Replace(']', ']]') + ']' }

function Set-InstallSetting {
    <# Given now, else what is there, else the default. Returns the value in force. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Name, $Given, [Parameter(Mandatory)][string] $Default)
    $current = Invoke-InstallSql -Scalar -Sql 'SELECT Value FROM audit.PipelineSetting WHERE Name = @n' -Parameters @{ '@n' = $Name }
    $has = $null -ne $current -and $current -isnot [DBNull]
    if ($null -ne $Given -and "$Given" -ne '') { $value = [string] $Given }
    elseif ($has) { return [string] $current }
    else { $value = $Default }
    if ($PSCmdlet.ShouldProcess("$Database audit.PipelineSetting", "Set $Name = $value")) {
        Invoke-InstallSql -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
USING (SELECT @n AS Name, @v AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@ -Parameters @{ '@n' = $Name; '@v' = $value }
    }
    return $value
}

function Grant-DatabaseAccess {
    <# A login for the account when it has none, a user for it in the database (found by SID, not by name), and the role. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Account, [Parameter(Mandatory)][string] $Role)
    $login = ConvertTo-SqlName $Account
    if (-not $SkipLogins) {
        $exists = Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.server_principals WHERE name = @a' -Parameters @{ '@a' = $Account }
        if ([int] $exists -eq 0 -and $PSCmdlet.ShouldProcess($SqlServer, "Create login $Account")) {
            Invoke-InstallSql -Catalog 'master' -Sql "CREATE LOGIN $login FROM WINDOWS;"
            Write-Step "Login created: $Account."
        }
    }
    # The account may own the database or be in it under another name: look it up by the login's SID.
    $user = Invoke-InstallSql -Scalar -Sql 'SELECT name FROM sys.database_principals WHERE sid = SUSER_SID(@a)' -Parameters @{ '@a' = $Account }
    if ($null -eq $user -or $user -is [DBNull]) {
        if ($null -eq (Invoke-InstallSql -Scalar -Sql 'SELECT SUSER_SID(@a)' -Parameters @{ '@a' = $Account }) -or
            (Invoke-InstallSql -Scalar -Sql 'SELECT SUSER_SID(@a)' -Parameters @{ '@a' = $Account }) -is [DBNull]) {
            throw "SQL Server does not know the account $Account. Check the name (DOMAIN\name; a gMSA ends in `$), or have a DBA create its login and run this again."
        }
        if ($PSCmdlet.ShouldProcess($Database, "Create user $Account")) { Invoke-InstallSql -Sql "CREATE USER $login FOR LOGIN $login;" }
        $user = $Account
    }
    if ([string] $user -eq 'dbo') { Write-Step "$Account owns $Database already: no role needed."; return }
    if ($PSCmdlet.ShouldProcess($Database, "Add $user to $Role")) {
        Invoke-InstallSql -Sql "ALTER ROLE $(ConvertTo-SqlName $Role) ADD MEMBER $(ConvertTo-SqlName ([string] $user));"
    }
    Write-Step "$Account is in $Role."
}

function Enable-RowVersioning {
    <#
        Read-committed snapshot: a reader sees the last committed rows instead of waiting for a writer. Without it a
        merge of millions of records holds the record table for minutes, and every search, record page and Admin >
        Health waits behind it, then times out. Turning it on needs the database to itself for a moment, so other
        sessions (the site's) are disconnected; they reconnect by themselves. Not while a load runs: it would be cut.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $on = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE name = @d' -Parameters @{ '@d' = $Database })
    if ($on -eq 1) { Write-Step 'Read-committed snapshot is on: searches never wait for a load.'; return }
    # The change is made on the connection that holds the run lock, so no load can start between the check and the
    # change and be cut off by it: the session making the change is the one it keeps.
    $db = ConvertTo-SqlName $Database
    $probe = [System.Data.SqlClient.SqlConnection]::new((New-InstallConnectionString -Catalog $Database -Unpooled))
    try {
        $probe.Open()
        $cmd = $probe.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        $free = [int] $cmd.ExecuteScalar() -ge 0
        if (-not $free) {
            Write-Step "Read-committed snapshot is off and a load is running, so it was left off. Run this again when the load has finished, or run: ALTER DATABASE $db SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;"
            return
        }
        if ($PSCmdlet.ShouldProcess($Database, 'Turn on read-committed snapshot (disconnects other sessions for a moment)')) {
            $cmd.CommandText = "ALTER DATABASE CURRENT SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;"
            $cmd.CommandTimeout = 0
            [void] $cmd.ExecuteNonQuery()
            Write-Step 'Read-committed snapshot turned on: searches and Admin > Health no longer wait for a load. Other sessions were disconnected for a moment.'
        }
    }
    finally { $probe.Dispose() }
}

function Get-StatisticsRefreshPlan {
    <#
        What to change in how this database refreshes its statistics, and the words for it. In the background, a
        merge or a search does not wait for a refresh, which on hundreds of millions of rows can take minutes. But
        a background refresh that is ready to write waits for whatever holds the statistics, and everything that
        needs them then waits behind it. Index maintenance (ALTER INDEX ... REORGANIZE) holds them for as long as
        it works on the index, so a purge, a merge and every search stood still for hours. SQL Server 2022 and
        later can have the refresh wait at low priority, where nothing queues behind it; before that, the refresh
        is left to the query that needs it: slower now and then, and never stuck.

        Background: AUTO_UPDATE_STATISTICS_ASYNC. LowPriority: ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY, 0 or 1, or
        -1 where SQL Server has no such setting. Sql is in the order to run it: low priority first, so that the
        background refresh is never turned on without it. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][bool] $Background, [Parameter(Mandatory)][int] $LowPriority)
    if ($LowPriority -lt 0) {
        return [pscustomobject]@{
            Sql  = [string[]] @(if ($Background) { 'ALTER DATABASE CURRENT SET AUTO_UPDATE_STATISTICS_ASYNC OFF;' })
            Text = 'Statistics are refreshed by the query that needs them, no longer in the background: before SQL Server 2022, a background refresh waiting for index maintenance holds up the purge, the merge and every search until the maintenance ends.'
        }
    }
    return [pscustomobject]@{
        Sql  = [string[]] @(if ($LowPriority -eq 0) { 'ALTER DATABASE SCOPED CONFIGURATION SET ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY = ON;' }
                            if (-not $Background) { 'ALTER DATABASE CURRENT SET AUTO_UPDATE_STATISTICS_ASYNC ON;' })
        Text = 'Statistics are refreshed in the background, at low priority: a merge or a search does not wait for a refresh, and a refresh waiting for index maintenance holds nothing up.'
    }
}

function Set-StatisticsRefresh {
    <# Puts the plan above into the database, and says so only where something changed. Never a reason to fail an install. #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $now = [string] (Invoke-InstallSql -Scalar -Sql @'
SELECT CONCAT((SELECT CAST(is_auto_update_stats_async_on AS INT) FROM sys.databases WHERE database_id = DB_ID()), N'|',
              ISNULL((SELECT CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY'), -1));
'@)
    $background, $low = $now.Split('|') | ForEach-Object { [int] $_ }
    $plan = Get-StatisticsRefreshPlan -Background ($background -eq 1) -LowPriority $low
    if ($plan.Sql.Count -eq 0 -or -not $PSCmdlet.ShouldProcess($Database, "Change how statistics are refreshed ($($plan.Sql -join ' '))")) { return }
    try {
        foreach ($sql in $plan.Sql) { Invoke-InstallSql -Sql $sql -TimeoutSeconds 60 }
        Write-Step $plan.Text
    }
    catch {
        $why = if ($background -eq 1) { 'Until it is, index maintenance on this database can hold up a purge, a merge and searches.' } else { 'Not needed to run: a merge or a search now and then waits for a refresh.' }
        Write-Step "How statistics are refreshed could not be changed ($($_.Exception.GetBaseException().Message)). $why A database owner can run: USE $(ConvertTo-SqlName $Database); $($plan.Sql -join ' ')"
    }
}

function Get-DatabaseMaxDop {
    <# How many cores one query in the database may use: its own MAXDOP, else the server's (0: all of them). #>
    $row = Invoke-InstallSql -Scalar -Sql @'
DECLARE @cpus INT = 0;   -- needs VIEW SERVER STATE; 0 when the account cannot see it
BEGIN TRY SELECT @cpus = cpu_count FROM sys.dm_os_sys_info; END TRY BEGIN CATCH END CATCH;
SELECT CONCAT(CAST((SELECT value FROM sys.database_scoped_configurations WHERE name = N'MAXDOP') AS INT), N'|',
              CAST((SELECT value_in_use FROM sys.configurations WHERE name = N'max degree of parallelism') AS INT), N'|', @cpus);
'@
    $db, $server, $cpus = ([string] $row).Split('|') | ForEach-Object { [int] $_ }
    return [pscustomobject]@{ Database = $db; Server = $server; Cpus = $cpus; Text = (Format-MaxDop -Database $db -Server $server -Cpus $cpus) }
}

function Format-MaxDop {
    <# The cores a query in the database may use, in words. Pure, for the tests. #>
    param([int] $Database, [int] $Server, [int] $Cpus)
    # Cpus 0: not known (the account cannot see it).
    $n = if ($Database -gt 0) { $Database } elseif ($Server -gt 0) { $Server } else { $Cpus }
    if ($Cpus -gt 0) { $n = [Math]::Min($n, $Cpus) }
    $why = if ($Database -gt 0) { "this database's MAXDOP $Database" } elseif ($Server -gt 0) { "the server's MAXDOP $Server" } else { 'MAXDOP 0, all of them' }
    $text = if ($Cpus -gt 0) { "A query in this database may use $n of the server's $Cpus core(s) ($why)." }
            elseif ($n -gt 0) { "A query in this database may use up to $n core(s) ($why)." }
            else { "A query in this database may use every core of the server ($why)." }
    if ($n -eq 1 -and $Cpus -ne 1) { $text += ' Merges and searches run on one core: -DatabaseMaxDop gives this database more without changing the server.' }
    return $text
}

function Get-DatabaseFile {
    <# The database's files: name, ROWS or LOG, size, and the growth step in MB or in percent (the other is 0). #>
    $t = [System.Data.DataTable]::new()
    $c = [System.Data.SqlClient.SqlConnection]::new((New-InstallConnectionString -Catalog $Database))
    try {
        $c.Open()
        $cmd = $c.CreateCommand()
        $cmd.CommandText = 'SELECT name, type_desc, CAST(size AS BIGINT) / 128 AS SizeMB, CASE WHEN is_percent_growth = 1 THEN 0 ELSE CAST(CEILING(growth / 128.0) AS BIGINT) END AS GrowthMB, CASE WHEN is_percent_growth = 1 THEN growth ELSE 0 END AS GrowthPercent FROM sys.database_files WHERE type_desc IN (N''ROWS'', N''LOG'') ORDER BY file_id'
        [void] ([System.Data.SqlClient.SqlDataAdapter]::new($cmd)).Fill($t)
    }
    catch { Write-Step "The database's files could not be read ($($_.Exception.GetBaseException().Message)); their growth step was not checked." }
    finally { $c.Dispose() }
    foreach ($r in $t.Rows) { [pscustomobject]@{ Name = [string] $r.name; Type = [string] $r.type_desc; SizeMB = [long] $r.SizeMB; GrowthMB = [long] $r.GrowthMB; GrowthPercent = [int] $r.GrowthPercent } }
}

function Get-FileGrowthAdvice {
    <#
        What to say about one file's growth step, or nothing when it is sound. A step under 256 MB on a file past
        10 GB means thousands of small growths, each a pause for whatever is writing; growth by percent on a big
        file means ever larger ones; growth turned off stops the load when the file fills. The installer says so
        and gives the command, and changes nothing on a database it did not create. Pure, for the tests.
    #>
    param([string] $Name, [string] $Type, [long] $SizeMB, [long] $GrowthMB, [int] $GrowthPercent, [string] $Database)
    $step = if ($Type -eq 'LOG') { 512 } else { 1024 }
    $fix = "ALTER DATABASE [$($Database.Replace(']', ']]'))] MODIFY FILE (NAME = [$($Name.Replace(']', ']]'))], FILEGROWTH = ${step}MB);"
    $what = if ($Type -eq 'LOG') { 'log file' } else { 'data file' }
    if ($GrowthPercent -eq 0 -and $GrowthMB -eq 0) { return "The $what $Name does not grow by itself: a load stops when it is full. To let it grow: $fix" }
    if ($SizeMB -lt 10240) { return $null }
    if ($GrowthPercent -gt 0) { return "The $what $Name ($('{0:N0}' -f ($SizeMB / 1024)) GB) grows $GrowthPercent% at a time, which is larger each time. A fixed step is steadier: $fix" }
    if ($GrowthMB -lt 256) { return "The $what $Name ($('{0:N0}' -f ($SizeMB / 1024)) GB) grows $GrowthMB MB at a time: many small growths, each a pause for the load. A larger step: $fix" }
    return $null
}

function Get-LogShrinkAdvice {
    <#
        What to say about a log file that is very large and almost empty, or nothing. A log file grows to hold
        the largest transaction it ever met (a first load's merge of many millions of records) and SQL Server
        never gives that room back by itself. Over 50 GB with under 5% in use, the installer says so and gives
        the commands; it shrinks nothing. The size it names is 16 GB, or ten times what is in use now where
        that is more, so the next merges do not have to grow it again at once. Pure, for the tests.
    #>
    param([string] $Name, [long] $SizeMB, [double] $UsedMB, [string] $Database, [string] $RecoveryModel = 'SIMPLE')
    if ($SizeMB -le 51200 -or $UsedMB -lt 0 -or $UsedMB -ge $SizeMB * 0.05) { return $null }
    $target = [long] ([Math]::Max(16384, [Math]::Ceiling($UsedMB * 10 / 1024) * 1024))
    $db = '[' + $Database.Replace(']', ']]') + ']'
    $file = $Name.Replace("'", "''")
    $backup = if ($RecoveryModel -ne 'SIMPLE') { " This database's recovery model is ${RecoveryModel}: back up the log first, or the space is not free to give back." } else { '' }
    return ("The log file $Name is $('{0:N0}' -f ($SizeMB / 1024)) GB with $('{0:N1}' -f ($UsedMB / 1024)) GB in use. It grew for a large load and stays that size until it is shrunk; " +
            "nothing in it is needed. Once loads are small, and with no load running, a database owner can give the room back:$backup " +
            "USE $db; CHECKPOINT; DBCC SHRINKFILE (N'$file', $target);   -- to $('{0:N0}' -f ($target / 1024)) GB. " +
            'If it stops above that size, run the two commands again: the part in use was at the end of the file. ' +
            'A merge that needs more grows the file again by its growth step. This installer shrinks nothing.')
}

function Get-LogUse {
    <# The log's space in use, in MB, and the recovery model; -1 where the account cannot see it. #>
    try {
        $row = [string] (Invoke-InstallSql -Scalar -Sql "SELECT CONCAT(CAST(used_log_space_in_bytes / 1048576.0 AS DECIMAL(18, 1)), N'|', (SELECT recovery_model_desc FROM sys.databases WHERE database_id = DB_ID())) FROM sys.dm_db_log_space_usage")
        $used, $model = $row.Split('|')
        return [pscustomobject]@{ UsedMB = [double]::Parse($used, [cultureinfo]::InvariantCulture); RecoveryModel = $model }
    }
    catch { return [pscustomobject]@{ UsedMB = -1.0; RecoveryModel = 'SIMPLE' } }
}

# The intake rules: the most the installer stores without -OverrideIntakeLimit.
$script:IntakeFirstLoadDays = 7
$script:IntakeRetentionDays = 30

function Get-InstallIntake {
    <#
        What this run stores for RetentionDays and FirstLoadDays, and what of it is over the intake rules.

        A database this run creates gets the rules' own values where none is given. One that exists keeps what
        it has, and a value given that is the one already stored is no change and is not judged: an
        installation holding 36 days, or a first load of 25, is left alone by an upgrade. A first load of 0
        starts at the retention boundary, so it reaches as far back as the records are kept.

        Returns RetentionDays and FirstLoadDays (what to store; $null: leave as it is), RetentionDefault (what
        an existing database with nothing stored reads as), and Over, one line for each value over its limit.
        Pure, for the tests.
    #>
    param([bool] $Created, $GivenRetention, $GivenFirstLoad, $StoredRetention, $StoredFirstLoad)
    $over = [System.Collections.Generic.List[string]]::new()
    $default = if ($Created) { $script:IntakeRetentionDays } else { 180 }
    $retention = if ($null -ne $GivenRetention) { [int] $GivenRetention } elseif ($null -ne $StoredRetention) { [int] $StoredRetention } else { $default }
    if ($null -ne $GivenRetention -and [int] $GivenRetention -gt $script:IntakeRetentionDays -and ($null -eq $StoredRetention -or [int] $StoredRetention -ne [int] $GivenRetention)) {
        $over.Add("records kept $([int] $GivenRetention) day(s), over the limit of $($script:IntakeRetentionDays)")
    }
    $first = $null
    if ($null -ne $GivenFirstLoad) {
        $first = [int] $GivenFirstLoad
        $reach = if ($first -gt 0) { [Math]::Min($first, $retention) } else { $retention }
        # Nothing stored in a database that exists reads as 0, the retention boundary.
        $was = if ($null -ne $StoredFirstLoad) { [int] $StoredFirstLoad } elseif ($Created) { $null } else { 0 }
        if ($reach -gt $script:IntakeFirstLoadDays -and ($null -eq $was -or $was -ne $first)) {
            $over.Add("a first load reaching $reach day(s) back$(if ($first -eq 0) { ' (the retention boundary)' }), over the limit of $($script:IntakeFirstLoadDays)")
        }
    }
    elseif ($Created) { $first = $script:IntakeFirstLoadDays }
    return [pscustomobject]@{
        RetentionDays = $(if ($null -ne $GivenRetention) { [int] $GivenRetention }); RetentionDefault = [string] $default
        FirstLoadDays = $first; Over = @($over)
    }
}

function Get-InstallRecordsPast {
    <#
        About how many records held are older than a number of days, from the daily counts; at least 1 where the
        record table holds any. 0 in a database with no record table yet. The time limit is short: a merge that
        holds the counts is no reason to wait, and what cannot be read is not taken for none ($null).
    #>
    param([Parameter(Mandatory)][int] $Days)
    try {
        return [long] (Invoke-InstallSql -Scalar -TimeoutSeconds 30 -Parameters @{ '@d' = $Days } -Sql @'
IF OBJECT_ID(N'audit.AuditRecord', N'U') IS NULL OR OBJECT_ID(N'audit.OperationDaily', N'U') IS NULL SELECT CAST(0 AS BIGINT);
ELSE
BEGIN
    DECLARE @cut DATETIME2(0) = DATEADD(DAY, -@d, SYSUTCDATETIME()), @n BIGINT;
    SET @n = (SELECT CAST(ISNULL(SUM(CASE WHEN Day < CAST(@cut AS DATE) THEN CAST(Records AS FLOAT)
                                          ELSE Records * (DATEDIFF(SECOND, CAST(@cut AS DATE), @cut) / 86400.0) END), 0) AS BIGINT)
              FROM audit.OperationDaily WITH (NOLOCK) WHERE Day <= CAST(@cut AS DATE));
    IF @n < 1 AND EXISTS (SELECT 1 FROM audit.AuditRecord WITH (NOLOCK) WHERE CreatedUtc < @cut) SET @n = 1;
    SELECT @n;
END;
'@)
    }
    catch {
        Write-Verbose "The records held could not be counted: $($_.Exception.Message)"
        return $null
    }
}

function Write-IntakeOverride {
    <# One override of an intake rule, in the site's access log, where an administrator reads changes. #>
    param([Parameter(Mandatory)][string] $What, [string] $Reason)
    $sid = try { [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { 'unknown' }
    $why = if ([string]::IsNullOrWhiteSpace($Reason)) { 'no reason given' } else { $Reason.Trim() }
    $detail = "Intake limit overridden: $What. Reason: $why"
    Invoke-InstallSql -Parameters @{ '@sid' = $sid; '@detail' = $detail } -Sql "INSERT INTO app.AccessLog (UserSid, UserName, Action, Path, Detail) VALUES (@sid, SUSER_SNAME(), 'Admin', N'Install-AuditSearch.ps1', @detail);"
    Write-Step "$detail (written to the access log)"
}

function Invoke-Main {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PartitionByDay -and $NoPartitionByDay) { throw 'Give -PartitionByDay or -NoPartitionByDay, not both.' }
    $version = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql "SELECT CAST(SERVERPROPERTY('ProductMajorVersion') AS INT)")
    if ($version -lt 14) { throw "SQL Server 2017 or later is needed; $SqlServer is version $version." }

    $exists = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.databases WHERE name = @d' -Parameters @{ '@d' = $Database })

    # The intake rules, asked before anything is made or changed: a refusal leaves no database behind.
    $storedRetention = $null; $storedFirstLoad = $null
    if ($exists -gt 0) {
        $row = [string] (Invoke-InstallSql -Scalar -Sql "IF OBJECT_ID(N'audit.PipelineSetting', N'U') IS NULL SELECT N'|' ELSE SELECT CONCAT((SELECT TRY_CONVERT(INT, Value) FROM audit.PipelineSetting WHERE Name = N'RetentionDays'), N'|', (SELECT TRY_CONVERT(INT, Value) FROM audit.PipelineSetting WHERE Name = N'FirstLoadDays'))")
        $r, $f = $row.Split('|')
        if ($r) { $storedRetention = if ([int] $r -lt 1 -or [int] $r -gt 180) { 180 } else { [int] $r } }
        if ($f) { $storedFirstLoad = [int] $f }
    }
    $intake = Get-InstallIntake -Created ($exists -eq 0) -StoredRetention $storedRetention -StoredFirstLoad $storedFirstLoad `
        -GivenRetention $(if ($script:Given.ContainsKey('RetentionDays')) { $RetentionDays }) -GivenFirstLoad $(if ($script:Given.ContainsKey('FirstLoadDays')) { $FirstLoadDays })
    if ($intake.Over.Count -gt 0 -and -not $OverrideIntakeLimit) {
        throw "Over the intake rules: $($intake.Over -join '; '). Nothing was changed. To go past them give -OverrideIntakeLimit, with -OverrideReason saying why: the override is written to the access log."
    }

    # A shorter retention deletes records for good at the next purge, so it is asked for in so many words.
    $keptNow = if ($null -ne $storedRetention) { $storedRetention } else { 180 }
    if ($exists -gt 0 -and $script:Given.ContainsKey('RetentionDays') -and $RetentionDays -lt $keptNow -and -not $DeleteOlderRecords) {
        $past = Get-InstallRecordsPast -Days $RetentionDays
        if ($null -eq $past -or $past -gt 0) {
            $many = if ($null -eq $past) { 'the records older than that (they could not be counted)' } else { 'about {0:N0} record(s) older than that' -f $past }
            throw "Records are kept $keptNow days now. With $RetentionDays the next purge deletes $many, for good. Nothing was changed. If that is meant, give -DeleteOlderRecords as well."
        }
    }

    if ($exists -eq 0) {
        if ($PSCmdlet.ShouldProcess($SqlServer, "Create database $Database")) {
            $db = ConvertTo-SqlName $Database
            Invoke-InstallSql -Catalog 'master' -Sql "CREATE DATABASE $db; ALTER DATABASE $db SET RECOVERY SIMPLE;"
            Write-Step "Database $Database created (SIMPLE recovery)."
            # SQL Server's own step is 64 MB: a database that takes in millions of records a day would grow thousands of times.
            # A managed service that sizes the files itself refuses this, and needs nothing.
            try {
                $set = 0
                foreach ($f in @(Get-DatabaseFile)) {
                    $step = if ($f.Type -eq 'LOG') { 512 } else { 1024 }
                    Invoke-InstallSql -Catalog 'master' -Sql "ALTER DATABASE $db MODIFY FILE (NAME = $(ConvertTo-SqlName $f.Name), FILEGROWTH = ${step}MB);"
                    $set++
                }
                if ($set -gt 0) { Write-Step 'Its files grow 1 GB at a time (data) and 512 MB (log).' }
            }
            catch { Write-Step "The files' growth step was left as the server set it ($($_.Exception.GetBaseException().Message))." }
        }
        else { return }
    }
    else { Write-Step "Database $Database exists: upgrading in place." }

    $level = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT compatibility_level FROM sys.databases WHERE name = @d' -Parameters @{ '@d' = $Database })
    if ($level -lt 130) { throw "$Database is at compatibility level $level; 130 or higher is needed. ALTER DATABASE $(ConvertTo-SqlName $Database) SET COMPATIBILITY_LEVEL = 140;" }

    $lock = [System.Data.SqlClient.SqlConnection]::new((New-InstallConnectionString -Catalog $Database -Unpooled))
    try {
        $lock.Open()
        $cmd = $lock.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        if ([int] $cmd.ExecuteScalar() -lt 0) {
            throw "A load or the pipeline is using $Database now. Nothing was changed. Run this again when it has finished. $(Get-RunLockHolder $lock.ConnectionString)"
        }

        # New: the record table is not there yet, so there is nothing to rebuild and the split costs nothing. Asked
        # before the scripts run, which create it. A database that has it is in use, and is left as it is.
        $new = [int] (Invoke-InstallSql -Scalar -Sql "SELECT CASE WHEN OBJECT_ID(N'audit.AuditRecord', N'U') IS NULL THEN 1 ELSE 0 END") -eq 1

        foreach ($name in $script:SqlScripts) {
            $path = Join-Path $PSScriptRoot 'sql' $name
            if (-not (Test-Path -LiteralPath $path)) { throw "Missing script: $path. Copy the whole release folder." }
            if ($PSCmdlet.ShouldProcess($Database, "Run $name")) { Write-Step "Running $name"; Invoke-SqlFile -Path $path }
        }

        if ($ReportingTimeZone) {
            $ok = Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.time_zone_info WHERE name = @z' -Parameters @{ '@z' = $ReportingTimeZone }
            if ([int] $ok -eq 0) { throw "'$ReportingTimeZone' is not a time zone SQL Server knows. Use a Windows zone name, as in: SELECT name FROM sys.time_zone_info." }
        }
        $days = Set-InstallSetting -Name 'RetentionDays' -Given $intake.RetentionDays -Default $intake.RetentionDefault
        $zone = Set-InstallSetting -Name 'ReportingTimeZone' -Given $ReportingTimeZone -Default 'UTC'
        Write-Step "Records are kept $days day(s). Times are shown in $zone."
        if ($null -ne $intake.FirstLoadDays) {
            [void] (Set-InstallSetting -Name 'FirstLoadDays' -Given ([string] $intake.FirstLoadDays) -Default '0')
            Write-Step $(if ($intake.FirstLoadDays -gt 0) { "A source never loaded starts $($intake.FirstLoadDays) day(s) back; records build up to $days day(s) from there." } else { 'A source never loaded starts at the retention boundary.' })
        }
        # After the scripts, which make the access log, and after the values are stored: what is logged is what was done.
        foreach ($what in $intake.Over) {
            if ($PSCmdlet.ShouldProcess("$Database app.AccessLog", "Log the intake override: $what")) { Write-IntakeOverride -What $what -Reason $OverrideReason }
        }

        if ($script:Given.ContainsKey('DatabaseMaxDop')) {
            if ($PSCmdlet.ShouldProcess($Database, "Set the database's MAXDOP to $DatabaseMaxDop")) {
                Invoke-InstallSql -Sql "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = $([int] $DatabaseMaxDop);"
            }
        }
        $cores = Get-DatabaseMaxDop
        Write-Step $cores.Text

        $files = @(Get-DatabaseFile)
        foreach ($line in @($files | ForEach-Object { Get-FileGrowthAdvice -Name $_.Name -Type $_.Type -SizeMB $_.SizeMB -GrowthMB $_.GrowthMB -GrowthPercent $_.GrowthPercent -Database $Database } | Where-Object { $_ })) { Write-Step $line }
        # A log file left very large by a first load, and almost empty since: said, with the commands, never done.
        $logs = @($files | Where-Object { $_.Type -eq 'LOG' })
        if (@($logs | Where-Object { $_.SizeMB -gt 51200 }).Count -gt 0) {
            $logUse = Get-LogUse
            $logTotal = [long] ($logs | Measure-Object -Property SizeMB -Sum).Sum
            # What is in use is known for the log as a whole: each file is given its share by size.
            foreach ($f in $logs) {
                $line = Get-LogShrinkAdvice -Name $f.Name -SizeMB $f.SizeMB -UsedMB $(if ($logUse.UsedMB -lt 0) { -1 } else { $logUse.UsedMB * $f.SizeMB / $logTotal }) -Database $Database -RecoveryModel $logUse.RecoveryModel
                if ($line) { Write-Step $line }
            }
        }

        Set-StatisticsRefresh

        $byDay = [int] (Invoke-InstallSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay'")
        if ($PartitionByDay) {
            if ($PSCmdlet.ShouldProcess($Database, 'Split the record table and the field tables by day (cannot be undone)')) {
                Write-Step 'Splitting the records by day (-PartitionByDay). Run again if it is stopped: it carries on.'
                Invoke-InstallSql -Sql 'EXEC audit.usp_PartitionByDay;'
            }
        }
        elseif ($new -and -not $NoPartitionByDay) {
            if ($PSCmdlet.ShouldProcess($Database, 'Split the new record table by day')) {
                # Not worth failing a new install over: unsplit, everything works, and the purge deletes in batches.
                try {
                    Write-Step 'A new database: its records are split by day, so the purge empties whole days at once (-NoPartitionByDay leaves it unsplit).'
                    Invoke-InstallSql -Sql 'EXEC audit.usp_PartitionByDay;'
                }
                catch { Write-Step "The records could not be split by day ($($_.Exception.GetBaseException().Message)). The database works unsplit; tools\Convert-AuditSearchToDaily.ps1 can split it later." }
            }
        }
        elseif ($byDay -gt 0) { Write-Step 'Records are split by day: the purge empties whole days at once.' }
        elseif ($new) { Write-Step 'Records are not split by day (-NoPartitionByDay): the purge deletes rows in batches.' }
        else { Write-Step 'Records are not split by day: the purge deletes rows in batches. tools\Convert-AuditSearchToDaily.ps1 reports what splitting this database would take.' }

        # The scheduled load runs the schema scripts at every start and bulk loads: it owns the build.
        if ($ServiceAccount) { Grant-DatabaseAccess -Account $ServiceAccount -Role 'db_owner' }
        if ($WebAppAccount)  { Grant-DatabaseAccess -Account $WebAppAccount -Role 'AuditSearchWebApp' }
    }
    finally { $lock.Dispose() }

    Enable-RowVersioning

    Write-Step 'Done. Next: tools\Install-AuditSearchJobServer.ps1 on the job server, then web\Install-AuditSearchSite.ps1 on the web server.'
}

# The script's own parameters: inside Invoke-Main, $PSBoundParameters is the function's, which has none.
$script:Given = @{} + $PSBoundParameters
if ($MyInvocation.InvocationName -ne '.') { Invoke-Main }
