#Requires -Version 7.2
<#
.SYNOPSIS
    Reports what keeping one field table as a columnstore would save, and converts it, or converts it back.
    Lists and drops the copy a stopped conversion left.

.DESCRIPTION
    Each source has a field table (shred.<source>, and one for each list): a row a record, hundreds of columns,
    most of them empty in any one row. Kept as a clustered columnstore such a table is stored a column at a
    time and takes a fraction of the room. It is a choice, one table at a time: nothing converts a table by
    itself, and a table that was converted stays so through installs, upgrades, loads and purges.

    With no -Table it lists the field tables with their form, rows and size, and any copy that a stopped
    conversion left. With -Table and without -Convert it changes nothing: it copies the table's first rows
    (-SampleRows) to tempdb in the other form and reports the size now, the size expected, the room the
    conversion needs and what stands in its way.

    With -Convert it converts (audit.usp_ConvertFieldTable): the table is copied a day of records at a time into
    a new table beside it, then the two change places in one short transaction and the old one is dropped. Room
    for the new table is needed beside the old until then. It holds the run lock, so no load or pipeline run
    starts meanwhile, and refuses while a load is unfinished or a purge runs. Searches go on.

    Stopped part-way, it leaves the table as it was, with the copy beside it (shred.<table>__build). Run it again
    to carry on, though loads and purges ran in between: it first compares the days already copied with the table and
    copies again those that changed. Or drop the copy with -Discard: it takes room in the data file until then.

    -To Rowstore converts a columnstore table back the same way.

    What changes with a columnstore: the table is smaller, and a search on one of its fields over a long range
    reads less. The merge's write to it was faster and the purge's deletes by batch a little slower
    where measured, on a small table; where the records are split by day the purge empties whole days as before.

.EXAMPLE
    ./tools/Convert-AuditSearchFieldTable.ps1 -SqlServer sql01
.EXAMPLE
    ./tools/Convert-AuditSearchFieldTable.ps1 -SqlServer sql01 -Table SharePoint
.EXAMPLE
    ./tools/Convert-AuditSearchFieldTable.ps1 -SqlServer sql01 -Table SharePoint -Convert
.EXAMPLE
    ./tools/Convert-AuditSearchFieldTable.ps1 -SqlServer sql01 -Table SharePoint -Discard
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    # The field table, as Admin > Fields names it: SharePoint, or PowerPlatform__PropertyCollection. With or without "shred.".
    [string] $Table,
    [ValidateSet('Columnstore', 'Rowstore')] [string] $To = 'Columnstore',
    # Convert. Without it nothing is changed.
    [switch] $Convert,
    # Drop the copy that a stopped conversion of -Table left, when it is not to be carried on. The table itself is not touched.
    [switch] $Discard,
    # Rows copied to tempdb to work out the size afterwards.
    [ValidateRange(1000, 5000000)] [int] $SampleRows = 200000
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'RunLock.ps1')

function New-FieldToolConnectionString {
    param([switch] $Unpooled)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearchFieldTable'
    if ($Unpooled) { $b['Pooling'] = $false }
    return $b.ConnectionString
}

function Invoke-FieldToolSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{})
    $c = [System.Data.SqlClient.SqlConnection]::new((New-FieldToolConnectionString))
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 0
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $Parameters[$k]) }
        $t = [System.Data.DataTable]::new()
        [void] ([System.Data.SqlClient.SqlDataAdapter]::new($cmd)).Fill($t)
        return , @($t.Rows)
    }
    finally { $c.Dispose() }
}

function Format-FieldTableEstimate {
    <# The what-if row of audit.usp_ConvertFieldTable in sentences. Pure, for the tests. #>
    param([Parameter(Mandatory)] $Row, [double] $DataFreeMB = -1)
    $gb = { param($v) if ($null -eq $v -or $v -is [DBNull]) { $null } else { [double] $v / 1024 } }
    $now = & $gb $Row.SizeNowMB; $after = & $gb $Row.EstimatedSizeAfterMB; $room = & $gb $Row.RoomNeededMB
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add(('shred.{0} is a {1}: {2:N0} row(s), {3:N1} GB.' -f $Row.TableName, ([string] $Row.FormNow).ToLowerInvariant(), [long] $Row.FieldRows, $now))
    if ($null -ne $after) {
        $lines.Add(('As a {0} it would take about {1:N1} GB ({2:P0} of what it takes now), going by its first {3:N0} row(s).' -f ([string] $Row.FormAsked).ToLowerInvariant(),
                    $after, $(if ($now -gt 0) { $after / $now } else { 0 }), [long] $Row.RowsSampled))
        $lines.Add(('The conversion needs about {0:N1} GB of room in the data file beside the table as it is, until the two change places.' -f $room))
        if ($DataFreeMB -ge 0) {
            $lines.Add(('The data files have {0:N1} GB unused{1}.' -f ($DataFreeMB / 1024), $(if ($DataFreeMB / 1024 -lt $room) { ': they would grow, if they may and the disk has the room' } else { '' })))
        }
    }
    $lines.Add([string] $Row.Standing)
    return , $lines.ToArray()
}

function Invoke-FieldToolProgress {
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

if ([int] (Invoke-FieldToolSql -Sql "SELECT CASE WHEN OBJECT_ID(N'audit.usp_ConvertFieldTable', N'P') IS NULL OR OBJECT_ID(N'audit.usp_DiscardFieldTableCopy', N'P') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has -eq 0) {
    throw "The database $Database is older than this tool. Run Install-AuditSearch.ps1 against it first. Nothing was changed."
}

if ($Discard -and $Convert) { throw '-Discard drops what a stopped conversion left, -Convert carries on from it: give one of them. Nothing was changed.' }
if ($Discard -and -not $Table) { throw '-Discard needs -Table, the field table whose copy is to be dropped. Without either, the tool lists the copies there are. Nothing was changed.' }

if (-not $Table) {
    $rows = Invoke-FieldToolSql -Sql @'
SELECT t.TableName, t.SourceKey,
       CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i WHERE i.object_id = o.object_id AND i.type IN (5, 6)) THEN 'Columnstore' ELSE 'Rowstore' END AS Form,
       CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i WHERE i.object_id = o.object_id AND i.type IN (5, 6))
            THEN ISNULL((SELECT SUM(g.total_rows - ISNULL(g.deleted_rows, 0)) FROM sys.column_store_row_groups AS g WITH (NOLOCK) WHERE g.object_id = o.object_id AND g.state <> 4), 0)
            ELSE ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WITH (NOLOCK) WHERE p.object_id = o.object_id AND p.index_id IN (0, 1)), 0) END AS FieldRows,
       ISNULL((SELECT SUM(a.total_pages) / 128.0 FROM sys.partitions AS p WITH (NOLOCK) JOIN sys.allocation_units AS a WITH (NOLOCK) ON a.container_id = p.partition_id WHERE p.object_id = o.object_id), 0) AS SizeMB
FROM audit.ShredTable AS t
JOIN sys.tables AS o ON o.schema_id = SCHEMA_ID(N'shred') AND o.name = t.TableName
WHERE t.Status = 'Table'
ORDER BY SizeMB DESC, t.TableName;
'@
    Write-Host "The field tables in $Database on ${SqlServer}, largest first:"
    foreach ($r in $rows) { Write-Host ('  {0,-60} {1,-12} {2,15:N0} row(s) {3,10:N1} GB' -f $r.TableName, $r.Form, [long] $r.FieldRows, ([double] $r.SizeMB / 1024)) }
    $copies = Invoke-FieldToolSql -Sql @'
SELECT t.TableName, o.name AS CopyName,
       ISNULL((SELECT SUM(p.rows) FROM sys.partitions AS p WITH (NOLOCK) WHERE p.object_id = o.object_id AND p.index_id IN (0, 1)), 0) AS CopyRows,
       ISNULL((SELECT SUM(a.total_pages) / 128.0 FROM sys.partitions AS p WITH (NOLOCK) JOIN sys.allocation_units AS a WITH (NOLOCK) ON a.container_id = p.partition_id WHERE p.object_id = o.object_id), 0) AS SizeMB,
       CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Convert', N'Shared', N'Session') = 0 THEN 1 ELSE 0 END AS Converting
FROM audit.ShredTable AS t
JOIN sys.tables AS o ON o.schema_id = SCHEMA_ID(N'shred') AND o.name = audit.FieldTableCopyName(t.TableName)
WHERE t.Status = 'Table'
ORDER BY t.TableName;
'@
    if ($copies.Count -gt 0) {
        Write-Host $(if ([int] $copies[0].Converting -eq 1) { 'A conversion is running now. Copies beside their tables, its own among them:' } else { 'Copies left by a conversion that was stopped:' })
        foreach ($r in $copies) { Write-Host ('  {0,-60} of {1}: about {2:N0} row(s), {3:N1} GB' -f $r.CopyName, $r.TableName, [long] $r.CopyRows, ([double] $r.SizeMB / 1024)) }
        Write-Host '  -Table <name> -Convert carries on from one; -Table <name> -Discard drops it. The table itself is whole either way.'
    }
    Write-Host 'Nothing was changed. -Table <name> reports what converting one would save; with -Convert it converts.'
    return
}
$name = $Table -replace '^\[?shred\]?\.', '' -replace '^\[|\]$', ''

if (-not $Discard) {
    $what = Invoke-FieldToolSql -Sql 'EXEC audit.usp_ConvertFieldTable @TableName = @t, @To = @to, @WhatIf = 1, @SampleRows = @n;' -Parameters @{ '@t' = $name; '@to' = $To; '@n' = $SampleRows }
    $free = [double] (Invoke-FieldToolSql -Sql "SELECT ISNULL(SUM(CAST(size AS BIGINT) - CAST(FILEPROPERTY(name, 'SpaceUsed') AS BIGINT)) / 128.0, -1) AS FreeMB FROM sys.database_files WHERE type = 0;")[0].FreeMB
    foreach ($l in (Format-FieldTableEstimate -Row $what[0] -DataFreeMB $free)) { Write-Host $l }
    if (-not $Convert) {
        Write-Host 'Nothing was changed. Run it again with -Convert to convert the table.'
        return
    }
    if ([string] $what[0].FormNow -eq $To) { return }
    if ([bool] $what[0].LoadUnfinished) { throw 'The table was not converted, and nothing was changed: a load is unfinished. Let it finish, with the scheduled task disabled so that no other starts, then run this again.' }
    if (-not $PSCmdlet.ShouldProcess("shred.$name in $Database on $SqlServer", "Convert to a $($To.ToLowerInvariant())")) { return }
}
elseif (-not $PSCmdlet.ShouldProcess("the copy a stopped conversion left of shred.$name in $Database on $SqlServer", 'Drop')) { return }

# On the connection that holds the run lock, so no load or pipeline run starts while the table is copied.
$c = [System.Data.SqlClient.SqlConnection]::new((New-FieldToolConnectionString -Unpooled))
try {
    $c.Open()
    $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 0
    $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
    if ([int] $cmd.ExecuteScalar() -lt 0) { throw "A load, the pipeline or the installer is running. Nothing was changed. $(Get-RunLockHolder $c.ConnectionString)" }
    [void] $cmd.Parameters.AddWithValue('@t', $name)
    if ($Discard) { $cmd.CommandText = 'EXEC audit.usp_DiscardFieldTableCopy @TableName = @t;' }
    else {
        $cmd.CommandText = 'EXEC audit.usp_ConvertFieldTable @TableName = @t, @To = @to, @WhatIf = 0;'
        [void] $cmd.Parameters.AddWithValue('@to', $To)
    }
    Invoke-FieldToolProgress $cmd
}
finally { $c.Dispose() }
Write-Host 'Done.'
