#Requires -Version 7.2
<#
.SYNOPSIS
    Says what splitting an existing database's records by day would take, and makes the split when told to.

.DESCRIPTION
    A database split by day keeps one partition for each day of records, in the record table and in every field
    table, so the purge empties whole days in moments in place of deleting their rows in batches for hours. A new
    database is split as it is installed. One that already holds records is never split by an upgrade, because the
    split rebuilds every index of the record table and the key of every field table once: this tool is the way.

    Without -Convert it changes nothing. It reports:
      - whether this SQL Server can partition a table, and whether it rebuilds online (searches go on) or offline;
      - each index to rebuild, with its rows and size, and which are split already;
      - the room the rebuild needs in the data files and the log, against the room there is;
      - whether a load is unfinished, a load or the pipeline is running, or a purge is running.

    With -Convert it makes the split (audit.usp_PartitionByDay), holding the run lock so no load starts meanwhile.
    It refuses while a load is unfinished or anything else is running, and when the room looks short
    (-IgnoreSpaceCheck goes on anyway: the figures are estimates). One way: there is no tool to undo it. If it
    is stopped part-way, run it again: indexes already split stay split and it carries on with the rest. Until
    the search columnstore has been rebuilt, which is the last step, searches read the table and its other indexes:
    slower, and one over many records can time out.

    After the split a record is its RecordId at its time: see docs/DECISIONS.md.

.EXAMPLE
    ./tools/Convert-AuditSearchToDaily.ps1 -SqlServer sql01
.EXAMPLE
    ./tools/Convert-AuditSearchToDaily.ps1 -SqlServer sql01 -Convert
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    # Make the split. Without it the tool only reports.
    [switch] $Convert,
    # Convert even when the room in the files looks short of the estimate.
    [switch] $IgnoreSpaceCheck
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'RunLock.ps1')

function Get-DailySplitNeed {
    <#
        The room a split needs, in MB, from the indexes still to rebuild. Each index is rebuilt alone and the old
        copy goes when the new one is whole, so the need is the largest single rebuild, not the sum: the new copy
        beside the old, and for an index not in the order of the record's time, about as much again to sort it.
        Online, the rebuild is logged in full: the log needs about the largest index at once. Offline under SIMPLE
        or BULK_LOGGED recovery it is logged lightly, taken here as a tenth. Estimates. Pure, for the tests.
    #>
    param([object[]] $Index = @(), [bool] $Online, [string] $RecoveryModel = 'SIMPLE')
    $todo = @($Index | Where-Object { -not $_.ByDay })
    $data = 0.0; $largest = 0.0
    foreach ($i in $todo) {
        $size = [double] $i.ReservedMB
        $need = if ($i.Clustered -or $i.Columnstore) { $size * 1.1 } else { $size * 2.1 }
        if ($need -gt $data) { $data = $need }
        if ($size -gt $largest) { $largest = $size }
    }
    $log = if ($Online -or $RecoveryModel -eq 'FULL') { $largest * 1.1 } else { $largest * 0.1 }
    return [pscustomobject]@{ ToRebuild = $todo.Count; LargestMB = [long] [Math]::Ceiling($largest); DataMB = [long] [Math]::Ceiling($data); LogMB = [long] [Math]::Ceiling($log) }
}

function Format-Size {
    <# MB as MB or GB. Pure. #>
    param([double] $MB)
    if ($MB -ge 1024) { return '{0:N1} GB' -f ($MB / 1024) }
    return '{0:N0} MB' -f $MB
}

# Dot-sourced by the tests for the functions above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

function New-ConvertConnectionString {
    param([switch] $Unpooled)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearchConvertToDaily'
    if ($Unpooled) { $b['Pooling'] = $false }
    $b.ConnectionString
}

function Invoke-ConvertSql {
    param([Parameter(Mandatory)][string] $Sql, [int] $TimeoutSeconds = 300)
    $c = [System.Data.SqlClient.SqlConnection]::new((New-ConvertConnectionString))
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $TimeoutSeconds
        $t = [System.Data.DataTable]::new()
        [void] ([System.Data.SqlClient.SqlDataAdapter]::new($cmd)).Fill($t)
        return @($t.Rows)     # each row on its own: a caller that wants a list wraps the call in @()
    }
    finally { $c.Dispose() }
}

function Write-Line { param([string] $Text = '') Write-Host $Text }

# ---- What is there ------------------------------------------------------------------------------------
if ([int] @(Invoke-ConvertSql -Sql "SELECT CASE WHEN OBJECT_ID(N'audit.AuditRecord', N'U') IS NULL OR OBJECT_ID(N'audit.usp_PartitionByDay', N'P') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has -eq 0) {
    throw "$Database on $SqlServer has no record table, or is older than this tool. Run Install-AuditSearch.ps1 against it first: a new database is split by day as it is installed."
}

$server = @(Invoke-ConvertSql -Sql @'
SELECT CAST(SERVERPROPERTY('EngineEdition') AS INT) AS EngineEdition, CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) AS Major,
       CAST(SERVERPROPERTY('ProductLevel') AS NVARCHAR(40)) AS Level, CAST(SERVERPROPERTY('Edition') AS NVARCHAR(128)) AS Edition,
       CAST(DATABASEPROPERTYEX(DB_NAME(), 'Recovery') AS NVARCHAR(20)) AS Recovery;
'@)[0]
# Table partitioning is in every edition from SQL Server 2016 SP1, and before that in Enterprise and Developer.
# This product needs 2017 anyway; the check is here for the message, should it ever meet an older server.
$online = [int] $server.EngineEdition -in 3, 5, 8
$canPartition = $online -or [int] $server.Major -ge 14 -or ([int] $server.Major -eq 13 -and [string] $server.Level -ne 'RTM')

$indexes = @(Invoke-ConvertSql -Sql @'
SELECT SCHEMA_NAME(t.schema_id) + N'.' + t.name AS TableName, ISNULL(i.name, N'(heap)') AS IndexName,
       CAST(CASE WHEN i.index_id <= 1 THEN 1 ELSE 0 END AS BIT) AS IsClustered,
       CAST(CASE WHEN i.type IN (5, 6) THEN 1 ELSE 0 END AS BIT) AS IsColumnstore,
       CAST(CASE WHEN d.name = N'psAuditDay' THEN 1 ELSE 0 END AS BIT) AS IsByDay,
       ISNULL(SUM(ps.row_count), 0) AS RecordRows, ISNULL(SUM(ps.reserved_page_count), 0) / 128 AS ReservedMB
FROM sys.tables AS t
JOIN sys.indexes AS i ON i.object_id = t.object_id
JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id
LEFT JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
WHERE t.object_id = OBJECT_ID(N'audit.AuditRecord')
   OR (t.schema_id = SCHEMA_ID(N'shred') AND (i.index_id = 1 OR i.is_unique = 1)
       AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = t.object_id AND c.name = N'CreatedUtc'))
GROUP BY t.schema_id, t.name, t.object_id, i.name, i.index_id, i.type, d.name
ORDER BY CASE WHEN t.object_id = OBJECT_ID(N'audit.AuditRecord') THEN 0 ELSE 1 END, t.name, i.index_id;
'@ | ForEach-Object {
    [pscustomobject]@{ TableName = [string] $_.TableName; IndexName = [string] $_.IndexName; Clustered = [bool] $_.IsClustered; Columnstore = [bool] $_.IsColumnstore
                       ByDay = [bool] $_.IsByDay; Rows = [long] $_.RecordRows; ReservedMB = [long] $_.ReservedMB }
})

$files = @(Invoke-ConvertSql -Sql @'
SELECT f.type_desc AS Kind, f.name AS Name, CAST(f.size AS BIGINT) / 128 AS SizeMB,
       CAST(ISNULL(FILEPROPERTY(f.name, 'SpaceUsed'), 0) AS BIGINT) / 128 AS UsedMB,
       CAST(CASE WHEN f.growth = 0 THEN 0 ELSE 1 END AS BIT) AS Grows,
       CASE WHEN f.max_size IN (-1, 268435456) THEN CAST(-1 AS BIGINT) ELSE CAST(f.max_size AS BIGINT) / 128 END AS MaxMB
FROM sys.database_files AS f WHERE f.type_desc IN (N'ROWS', N'LOG') ORDER BY f.file_id;
'@)
# The room left on each file's disk needs VIEW SERVER STATE; without it the report says what it could not see.
$volumes = $null
try {
    $volumes = @(Invoke-ConvertSql -Sql @'
SELECT f.type_desc AS Kind, v.volume_mount_point AS Mount, MAX(CAST(v.available_bytes AS BIGINT)) / 1048576 AS FreeMB
FROM sys.database_files AS f CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) AS v
WHERE f.type_desc IN (N'ROWS', N'LOG') GROUP BY f.type_desc, v.volume_mount_point;
'@)
}
catch { $volumes = $null }

$room = {
    param([string] $Kind)
    $inside = 0L; $grow = $false
    foreach ($f in $files | Where-Object { $_.Kind -eq $Kind }) {
        $inside += [long] $f.SizeMB - [long] $f.UsedMB
        if ([bool] $f.Grows) { $grow = $true }
    }
    $disk = $null
    if ($grow -and $null -ne $volumes) { $disk = [long] (@($volumes | Where-Object { $_.Kind -eq $Kind } | ForEach-Object { [long] $_.FreeMB }) | Measure-Object -Sum).Sum }
    [pscustomobject]@{ InsideMB = $inside; Grows = $grow; DiskMB = $disk; KnownMB = $inside + $(if ($null -ne $disk) { $disk } else { 0 }) }
}
$dataRoom = & $room 'ROWS'
$logRoom = & $room 'LOG'
# The log's used space is not in FILEPROPERTY for every version: ask the log itself.
try {
    $logUse = @(Invoke-ConvertSql -Sql 'SELECT CAST(total_log_size_in_bytes AS BIGINT) / 1048576 AS SizeMB, CAST(used_log_space_in_bytes AS BIGINT) / 1048576 AS UsedMB FROM sys.dm_db_log_space_usage;')[0]
    $logRoom.InsideMB = [long] $logUse.SizeMB - [long] $logUse.UsedMB
    $logRoom.KnownMB = $logRoom.InsideMB + $(if ($null -ne $logRoom.DiskMB) { $logRoom.DiskMB } else { 0 })
}
catch { Write-Verbose "The log's use could not be read: $($_.Exception.Message)" }

$loads = @(Invoke-ConvertSql -Sql 'SELECT LoadId, SourceKey, RangeStartUtc, RangeEndUtc, StartedUtc, DownloadedUtc FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId')
$busy = @(Invoke-ConvertSql -Sql @'
SELECT CAST(CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Run', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END AS BIT) AS RunLocked,
       CAST(CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END AS BIT) AS PurgeRunning;
'@)[0]

$need = Get-DailySplitNeed -Index $indexes -Online $online -RecoveryModel ([string] $server.Recovery)
$todo = @($indexes | Where-Object { -not $_.ByDay })
$records = [long] (@($indexes | Where-Object { $_.TableName -eq 'audit.AuditRecord' -and $_.Clustered } | ForEach-Object { $_.Rows }) | Measure-Object -Sum).Sum

# ---- The report ---------------------------------------------------------------------------------------
Write-Line "$Database on $SqlServer"
Write-Line ("  SQL Server {0} ({1}), {2} recovery. {3}" -f $server.Major, $server.Edition, $server.Recovery,
            $(if (-not $canPartition) { 'This server cannot partition a table: SQL Server 2016 SP1 or later is needed, or Enterprise or Developer edition.' }
              elseif ($online) { 'Indexes are rebuilt online: searches go on, slower until the search columnstore is rebuilt, last; one over many records can time out.' }
              else { 'This edition rebuilds offline: searches of the record table wait while each of its indexes is rebuilt.' }))
Write-Line ("  Records held: {0:N0}." -f $records)
Write-Line ''
Write-Line ('  {0,-44} {1,-44} {2,14} {3,10}  {4}' -f 'Table', 'Index', 'Rows', 'Size', 'By day')
foreach ($i in $indexes) {
    Write-Line ('  {0,-44} {1,-44} {2,14:N0} {3,10}  {4}' -f $i.TableName, $i.IndexName, $i.Rows, (Format-Size $i.ReservedMB), $(if ($i.ByDay) { 'yes' } else { 'no' }))
}
Write-Line ''

if ($todo.Count -eq 0) {
    Write-Line 'The records are split by day already: the record table and every field table. Nothing to do.'
    return
}

Write-Line ("  To rebuild: {0} index(es), {1} in all, the largest {2}." -f $need.ToRebuild, (Format-Size ((@($todo | ForEach-Object { $_.ReservedMB }) | Measure-Object -Sum).Sum)), (Format-Size $need.LargestMB))
$say = {
    param([string] $What, [long] $NeedMB, $Room)
    $have = if ($null -ne $Room.DiskMB) { '{0} free in the file(s) and {1} on the disk they can grow into' -f (Format-Size $Room.InsideMB), (Format-Size $Room.DiskMB) }
            elseif ($Room.Grows) { '{0} free in the file(s); the room on their disk could not be read (it needs VIEW SERVER STATE), so look at it yourself' -f (Format-Size $Room.InsideMB) }
            else { '{0} free in the file(s), which do not grow' -f (Format-Size $Room.InsideMB) }
    Write-Line ("  {0}: about {1} needed at once; {2}." -f $What, (Format-Size $NeedMB), $have)
}
& $say 'Data files' $need.DataMB $dataRoom
& $say 'Log' $need.LogMB $logRoom
Write-Line '  Each index is rebuilt alone, and its old copy goes when the new one is whole: the need is the largest rebuild, not the sum. These are estimates.'
# Short for sure only when the disk was read, or the files cannot grow: otherwise the room is not known.
$dataShort = $need.DataMB -gt $dataRoom.KnownMB -and ($null -ne $dataRoom.DiskMB -or -not $dataRoom.Grows)
$logShort = $need.LogMB -gt $logRoom.KnownMB -and ($null -ne $logRoom.DiskMB -or -not $logRoom.Grows)
if ($dataShort) { Write-Line '  NOT ENOUGH ROOM in the data files by this estimate.' }
if ($logShort) { Write-Line '  NOT ENOUGH ROOM in the log by this estimate.' }
Write-Line ''

$blocks = [System.Collections.Generic.List[string]]::new()
if (-not $canPartition) { $blocks.Add('This SQL Server cannot partition a table.') }
if ($loads.Count -gt 0) {
    foreach ($l in $loads) {
        Write-Line ("  Load {0} ({1}) is unfinished: {2:yyyy-MM-dd HH:mm}Z to {3:yyyy-MM-dd HH:mm}Z, started {4:yyyy-MM-dd HH:mm}Z, {5}." -f $l.LoadId, $l.SourceKey,
                    [datetime] $l.RangeStartUtc, [datetime] $l.RangeEndUtc, [datetime] $l.StartedUtc, $(if ($l.DownloadedUtc -is [DBNull]) { 'still downloading' } else { 'downloaded, not merged' }))
    }
    $blocks.Add("A load is unfinished ($($loads.Count)). Let it finish, with the scheduled task disabled so that no other starts, then run this again.")
}
else { Write-Line '  No load is unfinished.' }
if ([bool] $busy.RunLocked) { $blocks.Add("A load, the pipeline or the installer is running now. $(Get-RunLockHolder (New-ConvertConnectionString))") }
if ([bool] $busy.PurgeRunning) { $blocks.Add('A purge is running now. Let it finish, or stop it with tools\Stop-AuditSearchPurge.ps1.') }
if (($dataShort -or $logShort) -and -not $IgnoreSpaceCheck) { $blocks.Add('The room looks short of the estimate. Make room, or pass -IgnoreSpaceCheck to go on anyway: a rebuild that runs out of room fails and is undone, that index only.') }
foreach ($b in $blocks) { Write-Line "  BLOCKED: $b" }
if ($blocks.Count -gt 0) { Write-Line '' }

if (-not $Convert) {
    Write-Line $(if ($blocks.Count -eq 0) { 'Nothing was changed. Nothing stands in the way: run it again with -Convert to split the records by day. It cannot be undone.' }
                 else { 'Nothing was changed. With -Convert it would refuse, for the reason(s) above.' })
    return
}
if ($blocks.Count -gt 0) { throw "The records were not split by day, and nothing was changed: $($blocks -join ' ')" }

# ---- The split ----------------------------------------------------------------------------------------
# On the connection that holds the run lock, so no load or pipeline run starts while the indexes are rebuilt.
$c = [System.Data.SqlClient.SqlConnection]::new((New-ConvertConnectionString -Unpooled))
$c.add_InfoMessage({ param($source, $e) foreach ($m in $e.Errors) { Write-Host ('  ' + $m.Message) } })
try {
    $c.Open()
    $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 0
    $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
    if ([int] $cmd.ExecuteScalar() -lt 0) { throw "A load or the pipeline started just now. Nothing was changed. $(Get-RunLockHolder $c.ConnectionString)" }
    $cmd.CommandText = "SELECT (SELECT COUNT(*) FROM audit.Load WHERE MergedUtc IS NULL) + CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END;"
    if ([int] $cmd.ExecuteScalar() -gt 0) { throw 'A load or a purge started just now. Nothing was changed. Run this again when it has finished.' }
    Write-Line 'Splitting the records by day. If it is stopped, run this again: it carries on.'
    $cmd.CommandText = 'EXEC audit.usp_PartitionByDay;'
    [void] $cmd.ExecuteNonQuery()
}
finally { $c.Dispose() }

$left = [int] @(Invoke-ConvertSql -Sql @'
SELECT COUNT(*) AS N FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id JOIN sys.tables AS t ON t.object_id = i.object_id
WHERE d.name <> N'psAuditDay' AND (t.object_id = OBJECT_ID(N'audit.AuditRecord') OR (t.schema_id = SCHEMA_ID(N'shred') AND (i.index_id = 1 OR i.is_unique = 1)
      AND EXISTS (SELECT 1 FROM sys.columns AS c WHERE c.object_id = t.object_id AND c.name = N'CreatedUtc')));
'@)[0].N
if ($left -gt 0) { throw "$left index(es) are still not split by day. Run this again; if the figure stays, an index that was added by hand is among them and has to be rebuilt on psAuditDay (CreatedUtc) by hand." }
Write-Line 'Done. The records are split by day: the next purge empties whole days at once.'
