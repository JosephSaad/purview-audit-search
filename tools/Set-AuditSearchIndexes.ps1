#Requires -Version 7.2
<#
.SYNOPSIS
    Lists the record table's indexes with their size and use, and drops or puts back the ones named.

.DESCRIPTION
    Every new record is written to audit.AuditRecord and to each of its indexes, and on a busy installation some
    of those indexes are hardly ever read. With no -Drop and no -Create this changes nothing: it lists each index
    with its size, how often it was read and written since SQL Server last started, whether it may be dropped,
    and which search is slower without it.

    -Drop drops the indexes named and marks them as left out (RecordIndexesLeftOut in audit.PipelineSetting), so
    that no install, upgrade or load builds them again. -Create builds them again and takes the mark away. Both
    are audit.usp_SetRecordIndex, which a database owner can also run in SSMS.

      IX_AuditRecord_Operation   may be dropped: no search needs it.
      IX_AuditRecord_Location    may be dropped: a search for one site alone then takes seconds, not a
                                 fraction of one.
      IX_AuditRecord_User, IX_AuditRecord_Item, IX_AuditRecord_ClientIp
                                 only with -Force: without its index a search by person, by item name or by
                                 IP address reads the whole time range, through the columnstore.
      The others                 are needed and are refused.

    Read the use figures over a period that covers how the site is really used: they start again whenever SQL
    Server restarts (the list says since when). Dropping is quick but waits for a merge or a long search to let
    go of the table, at most 30 seconds. Building takes about 3 minutes for each 25 million records. This holds
    the run lock while it changes anything, so no load or pipeline run starts meanwhile, and refuses while one
    runs.

.EXAMPLE
    ./tools/Set-AuditSearchIndexes.ps1 -SqlServer sql01
.EXAMPLE
    ./tools/Set-AuditSearchIndexes.ps1 -SqlServer sql01 -Drop IX_AuditRecord_Operation, IX_AuditRecord_Location
.EXAMPLE
    ./tools/Set-AuditSearchIndexes.ps1 -SqlServer sql01 -Create IX_AuditRecord_Location
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    # Indexes to drop and leave out from now on.
    [string[]] $Drop = @(),
    # Indexes to build again.
    [string[]] $Create = @(),
    # Also drop an index that a kind of search is slow without.
    [switch] $Force
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'RunLock.ps1')

function New-IndexToolConnectionString {
    param([switch] $Unpooled)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearchIndexes'
    if ($Unpooled) { $b['Pooling'] = $false }
    return $b.ConnectionString
}

function Invoke-IndexToolSql {
    param([Parameter(Mandatory)][string] $Sql)
    $c = [System.Data.SqlClient.SqlConnection]::new((New-IndexToolConnectionString))
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 300
        $t = [System.Data.DataTable]::new()
        [void] ([System.Data.SqlClient.SqlDataAdapter]::new($cmd)).Fill($t)
        return , @($t.Rows)
    }
    finally { $c.Dispose() }
}

function Format-IndexRow {
    <# One row of audit.usp_ListRecordIndexes as a line of the list. Pure, for the tests. #>
    param([Parameter(Mandatory)] $Row)
    $num = { param($v) if ($null -eq $v -or $v -is [DBNull]) { $null } else { [long] $v } }
    $reads = & $num $Row.Reads; $writes = & $num $Row.Writes
    $state = if (-not [bool] $Row.Present) { if ([bool] $Row.LeftOut) { 'dropped, left out' } else { 'not there' } }
             else { '{0,10:N1} GB' -f ([double] $Row.SizeMB / 1024) }
    $use = if (-not [bool] $Row.Present) { '' }
           elseif ($null -eq $reads) { 'use not visible to this account' }
           else { '{0:N0} read(s), {1:N0} write(s)' -f $reads, $writes }
    $may = switch ([string] $Row.CanDrop) { 'Yes' { 'may be dropped' } 'WithForce' { 'only with -Force' } default { 'needed' } }
    return ('  {0,-26} {1,-18} {2,-17} {3}' -f $Row.IndexName, $state, $may, $use).TrimEnd()
}

function Invoke-IndexToolProgress {
    <#
        Runs the command and shows each line the server sends as it is sent. SqlClient hands lines over during the
        call only while FireInfoMessageEventOnUserErrors is on; without it they all came at the end, and hours of
        work looked like a hang. With it on, an error does not throw by itself either: errors (severity 11 and
        above) are gathered here and thrown when the call has returned.
    #>
    param([Parameter(Mandatory)] [System.Data.SqlClient.SqlCommand] $Command)
    $errors = [System.Collections.Generic.List[string]]::new()
    $show = [System.Data.SqlClient.SqlInfoMessageEventHandler] {
        param($source, $e)
        foreach ($m in $e.Errors) { if ($m.Class -ge 11) { $errors.Add([string] $m.Message) } else { Write-Host ('  ' + $m.Message) } }
    }.GetNewClosure()
    $connection = $Command.Connection
    $connection.add_InfoMessage($show)
    $connection.FireInfoMessageEventOnUserErrors = $true
    try { [void] $Command.ExecuteNonQuery() }
    finally {
        $connection.FireInfoMessageEventOnUserErrors = $false
        $connection.remove_InfoMessage($show)
    }
    if ($errors.Count -gt 0) { throw ($errors -join ' ') }
}

# Dot-sourced by the tests for the functions above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

if ([int] (Invoke-IndexToolSql -Sql "SELECT CASE WHEN OBJECT_ID(N'audit.usp_SetRecordIndex', N'P') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has -eq 0) {
    throw "The database $Database is older than this tool. Run Install-AuditSearch.ps1 against it first. Nothing was changed."
}
$both = @($Drop | Where-Object { $Create -contains $_ })
if ($both.Count -gt 0) { throw "Named under both -Drop and -Create: $($both -join ', '). Nothing was changed." }

function Show-IndexList {
    $rows = Invoke-IndexToolSql -Sql 'EXEC audit.usp_ListRecordIndexes;'
    Write-Host "The record table's indexes in $Database on ${SqlServer}:"
    foreach ($r in $rows) { Write-Host (Format-IndexRow $r) }
    if ($rows.Count -gt 0) {
        $first = $rows[0]
        switch ([string] $first.UseCounted) {
            'queries' { Write-Host ('  Reads are queries that used the index since SQL Server started, {0:yyyy-MM-dd HH:mm}.' -f [datetime] $first.CountingSince) }
            'rows'    { Write-Host ('  This account may not see the count of queries (VIEW SERVER STATE): reads are lookups and ranges read since the table was last opened, at the earliest {0:yyyy-MM-dd HH:mm}.' -f [datetime] $first.CountingSince) }
            default   { Write-Host '  This account may not see how the indexes are used (VIEW DATABASE STATE): sizes only.' }
        }
        foreach ($r in $rows | Where-Object { [string] $_.CanDrop -ne 'No' }) { Write-Host ('  {0}: {1}' -f $r.IndexName, $r.Purpose) }
    }
}

if ($Drop.Count -eq 0 -and $Create.Count -eq 0) {
    Show-IndexList
    Write-Host 'Nothing was changed. -Drop <names> drops indexes and leaves them out from now on; -Create <names> builds them again.'
    return
}

# On the connection that holds the run lock, so no load or pipeline run starts meanwhile.
$c = [System.Data.SqlClient.SqlConnection]::new((New-IndexToolConnectionString -Unpooled))
try {
    $c.Open()
    $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 0
    $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
    if ([int] $cmd.ExecuteScalar() -lt 0) { throw "A load, the pipeline or the installer is running. Nothing was changed. $(Get-RunLockHolder $c.ConnectionString)" }
    foreach ($name in $Drop) {
        if (-not $PSCmdlet.ShouldProcess("$name on audit.AuditRecord in $Database", 'Drop the index and leave it out from now on')) { continue }
        $cmd.Parameters.Clear()
        $cmd.CommandText = "EXEC audit.usp_SetRecordIndex @IndexName = @n, @Action = 'Drop', @Force = @f;"
        [void] $cmd.Parameters.AddWithValue('@n', $name); [void] $cmd.Parameters.AddWithValue('@f', [bool] $Force)
        Invoke-IndexToolProgress $cmd
    }
    foreach ($name in $Create) {
        if (-not $PSCmdlet.ShouldProcess("$name on audit.AuditRecord in $Database", 'Build the index')) { continue }
        $cmd.Parameters.Clear()
        $cmd.CommandText = "EXEC audit.usp_SetRecordIndex @IndexName = @n, @Action = 'Create';"
        [void] $cmd.Parameters.AddWithValue('@n', $name)
        Invoke-IndexToolProgress $cmd
    }
}
finally { $c.Dispose() }
Show-IndexList
