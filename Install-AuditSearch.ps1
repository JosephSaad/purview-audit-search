#Requires -Version 7.2
<#
.SYNOPSIS
    Creates or upgrades the Purview Audit Search database.

.DESCRIPTION
    Safe to run again at any time: it creates what is missing, upgrades what is there, and keeps every setting it is
    not given. Run it once before the first load, and again after copying in a newer version.

      1. Creates the database when it does not exist (SIMPLE recovery: the bulk loads are minimally logged, and the
         data can be loaded again from Purview for as long as Purview keeps it).
      2. Runs every script in sql\ in order.
      3. Stores the settings given: -RetentionDays (180 unless set), -FirstLoadDays (0, the retention boundary,
         unless set) and -ReportingTimeZone (UTC unless set). -DatabaseMaxDop sets how many cores a query in this
         database may use, over the server's own setting (for a server kept at MAXDOP 1, as SharePoint asks).
         Without it the database is left as it is.
      4. Gives -ServiceAccount (the account the scheduled load runs as) ownership of the build, and adds
         -WebAppAccount (the site's application pool account) to the role AuditSearchWebApp, which can run the
         search procedures and cannot select the records.

    Holds the run lock (AuditSearch.Run): it stops at once if a load or the pipeline is running.

    The account running this needs to create the database (or be db_owner of one a DBA created) and, for the two
    accounts, to create logins (securityadmin), or pass -SkipLogins and have a DBA create them.

.EXAMPLE
    ./Install-AuditSearch.ps1 -SqlServer sql01 -ServiceAccount 'CONTOSO\svc-auditsearch$' -WebAppAccount 'CONTOSO\svc-auditweb$'

.EXAMPLE
    ./Install-AuditSearch.ps1 -SqlServer sql01 -RetentionDays 180 -ReportingTimeZone 'Eastern Standard Time'
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [string] $ServiceAccount,
    [string] $WebAppAccount,
    [switch] $SkipLogins,
    [ValidateRange(1, 180)] [int] $RetentionDays,
    # How far back a source never loaded starts: 1 to 180 days, or 0 for the retention boundary. Records then
    # build up to RetentionDays as the days pass. Kept as it is when not given.
    [ValidateRange(0, 180)] [int] $FirstLoadDays,
    [string] $ReportingTimeZone,
    # The cores one query in this database may use (ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP), over the
    # server's max degree of parallelism; 0 hands it back to the server. Only this database: a server kept at 1 for
    # SharePoint keeps its other databases at 1. Kept as it is when not given.
    [ValidateRange(0, 64)] [int] $DatabaseMaxDop,
    # Splits the record table and the field tables by the day of the record, once, so the purge empties whole days
    # at once in place of deleting their rows. For a database that takes in millions of records a day. One way:
    # there is no switch to undo it. Every index is rebuilt (online on Enterprise and Developer; elsewhere
    # searches wait). After it a record is its RecordId at its time: see docs/DECISIONS.md.
    [switch] $PartitionByDay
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

function Invoke-Main {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $version = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql "SELECT CAST(SERVERPROPERTY('ProductMajorVersion') AS INT)")
    if ($version -lt 14) { throw "SQL Server 2017 or later is needed; $SqlServer is version $version." }

    $exists = [int] (Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.databases WHERE name = @d' -Parameters @{ '@d' = $Database })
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

        foreach ($name in $script:SqlScripts) {
            $path = Join-Path $PSScriptRoot 'sql' $name
            if (-not (Test-Path -LiteralPath $path)) { throw "Missing script: $path. Copy the whole release folder." }
            if ($PSCmdlet.ShouldProcess($Database, "Run $name")) { Write-Step "Running $name"; Invoke-SqlFile -Path $path }
        }

        if ($ReportingTimeZone) {
            $ok = Invoke-InstallSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.time_zone_info WHERE name = @z' -Parameters @{ '@z' = $ReportingTimeZone }
            if ([int] $ok -eq 0) { throw "'$ReportingTimeZone' is not a time zone SQL Server knows. Use a Windows zone name, as in: SELECT name FROM sys.time_zone_info." }
        }
        $days = Set-InstallSetting -Name 'RetentionDays' -Given $(if ($script:Given.ContainsKey('RetentionDays')) { $RetentionDays }) -Default '180'
        $zone = Set-InstallSetting -Name 'ReportingTimeZone' -Given $ReportingTimeZone -Default 'UTC'
        Write-Step "Records are kept $days day(s). Times are shown in $zone."
        if ($script:Given.ContainsKey('FirstLoadDays')) {
            [void] (Set-InstallSetting -Name 'FirstLoadDays' -Given ([string] $FirstLoadDays) -Default '0')
            Write-Step $(if ($FirstLoadDays -gt 0) { "A source never loaded starts $FirstLoadDays day(s) back; records build up to $days day(s) from there." } else { 'A source never loaded starts at the retention boundary.' })
        }

        if ($script:Given.ContainsKey('DatabaseMaxDop')) {
            if ($PSCmdlet.ShouldProcess($Database, "Set the database's MAXDOP to $DatabaseMaxDop")) {
                Invoke-InstallSql -Sql "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = $([int] $DatabaseMaxDop);"
            }
        }
        $cores = Get-DatabaseMaxDop
        Write-Step $cores.Text

        foreach ($line in @(Get-DatabaseFile | ForEach-Object { Get-FileGrowthAdvice -Name $_.Name -Type $_.Type -SizeMB $_.SizeMB -GrowthMB $_.GrowthMB -GrowthPercent $_.GrowthPercent -Database $Database } | Where-Object { $_ })) { Write-Step $line }

        # A statistics refresh on a table of hundreds of millions of rows can take minutes; done in the background,
        # the merge or search that set it off does not wait for it.
        if ([int] (Invoke-InstallSql -Scalar -Sql 'SELECT CAST(is_auto_update_stats_async_on AS INT) FROM sys.databases WHERE database_id = DB_ID()') -eq 0) {
            if ($PSCmdlet.ShouldProcess($Database, 'Refresh statistics in the background (AUTO_UPDATE_STATISTICS_ASYNC ON)')) {
                try {
                    Invoke-InstallSql -Sql 'ALTER DATABASE CURRENT SET AUTO_UPDATE_STATISTICS_ASYNC ON;' -TimeoutSeconds 60
                    Write-Step 'Statistics are now refreshed in the background, so a merge or a search does not wait for a refresh.'
                }
                catch { Write-Step "Statistics could not be set to refresh in the background ($($_.Exception.GetBaseException().Message)). Not needed to run; a database owner can run: ALTER DATABASE $(ConvertTo-SqlName $Database) SET AUTO_UPDATE_STATISTICS_ASYNC ON;" }
            }
        }

        $byDay = [int] (Invoke-InstallSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id WHERE i.object_id = OBJECT_ID(N'audit.AuditRecord') AND i.index_id = 1 AND d.name = N'psAuditDay'")
        if ($PartitionByDay) {
            if ($PSCmdlet.ShouldProcess($Database, 'Split the record table and the field tables by day (cannot be undone)')) {
                Write-Step 'Splitting the records by day (-PartitionByDay). Run again if it is stopped: it carries on.'
                Invoke-InstallSql -Sql 'EXEC audit.usp_PartitionByDay;'
            }
        }
        elseif ($byDay -gt 0) { Write-Step 'Records are split by day: the purge empties whole days at once.' }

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
