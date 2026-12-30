#Requires -Version 7.2
<#
.SYNOPSIS
    Asks the purge that is running to stop after the batch in hand.

.DESCRIPTION
    The purge (audit.usp_PurgeAuditSearch, step 2 of the pipeline) deletes in batches and keeps each one. This sets
    PurgeStopRequested to 1 in audit.PipelineSetting, which the purge reads before every batch: it finishes the
    batch in hand, ends as Stopped in audit.PurgeRun with the time, and takes the request away so the next purge
    runs and carries on from there. Nothing is undone and no window has to be closed.

    With no purge running there is nothing to stop, and nothing is set. A purge that is emptying whole days (a
    database split by day) or counting at its end does not read the request: those steps take moments, and it
    finishes. -Wait stays until the purge has ended and says how. -Cancel takes back a request not yet acted on.

    The pipeline's purge step ends without an error when its purge is stopped this way, and the run goes on to its
    next step.

.EXAMPLE
    ./tools/Stop-AuditSearchPurge.ps1 -SqlServer sql01 -Wait
.EXAMPLE
    ./tools/Stop-AuditSearchPurge.ps1 -SqlServer sql01 -Cancel
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    # Stay until the purge has ended, at most -WaitMinutes.
    [switch] $Wait,
    [ValidateRange(1, 1440)] [int] $WaitMinutes = 30,
    # Take back a request the purge has not acted on yet.
    [switch] $Cancel
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-PurgeToolSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{})
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearchStopPurge'
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        $t = [System.Data.DataTable]::new()
        [void] ([System.Data.SqlClient.SqlDataAdapter]::new($cmd)).Fill($t)
        return , @($t.Rows)
    }
    finally { $c.Dispose() }
}

function Format-PurgeRow {
    <# One purge's row of audit.PurgeRun in a sentence. Pure, for the tests. #>
    param([Parameter(Mandatory)] $Row)
    $text = { param($v) if ($null -eq $v -or $v -is [DBNull]) { $null } else { $v } }
    $records = & $text $Row.RecordsDeleted; $fields = & $text $Row.FieldRowsDeleted
    $outcome = & $text $Row.Outcome; $phase = & $text $Row.Phase; $table = & $text $Row.FieldTable; $ended = & $text $Row.EndedUtc
    $s = 'Purge {0}, started {1:yyyy-MM-dd HH:mm}Z: {2:N0} record(s) and {3:N0} field row(s) deleted' -f $Row.PurgeId, [datetime] $Row.StartedUtc,
         $(if ($null -eq $records) { 0 } else { [long] $records }), $(if ($null -eq $fields) { 0 } else { [long] $fields })
    if ($outcome) { $s += '; {0}' -f ([string] $outcome).ToLowerInvariant() }
    if ($ended) { $s += ' at {0:yyyy-MM-dd HH:mm}Z' -f [datetime] $ended }
    if (-not $outcome -and $phase) { $s += '; now at step {0}' -f $phase }
    if ($table) { $s += ', table {0}' -f $table }
    return $s + '.'
}

# Dot-sourced by the tests for the function above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

if ([int] (Invoke-PurgeToolSql -Sql "SELECT CASE WHEN COL_LENGTH(N'audit.PurgeRun', N'Outcome') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has -eq 0) {
    throw "The purge in $Database is older than this tool and reads no request to stop. Run Install-AuditSearch.ps1 against the database first. Nothing was changed."
}
# The purge holds this application lock for as long as it runs; SQL Server frees it when its session ends.
$runningSql = "SELECT CAST(CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END AS BIT) AS Running"
# A conversion of a field table (tools\Convert-AuditSearchFieldTable.ps1) keeps purges out with the same lock, and
# holds one of its own to be told by. It reads no request to stop.
$convertSql = "SELECT CAST(CASE WHEN APPLOCK_TEST(N'public', N'AuditSearch.Convert', N'Exclusive', N'Session') = 0 THEN 1 ELSE 0 END AS BIT) AS Running"
$lastSql = 'SELECT TOP (1) PurgeId, StartedUtc, EndedUtc, RecordsDeleted, FieldRowsDeleted, Phase, FieldTable, Outcome FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC'
$running = [bool] (Invoke-PurgeToolSql -Sql $runningSql)[0].Running

if ($Cancel) {
    if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", 'Take back the request to stop the purge')) {
        $n = [int] (Invoke-PurgeToolSql -Sql "DELETE FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'; SELECT @@ROWCOUNT AS N;")[0].N
        Write-Host $(if ($n -gt 0) { 'The request to stop was taken back: the purge goes on.' } else { 'There was no request to take back.' })
    }
    return
}

if ($running -and [bool] (Invoke-PurgeToolSql -Sql $convertSql)[0].Running) {
    Write-Host 'No purge is running: a field table is being converted, which this does not stop. Nothing was set.'
    return
}
if (-not $running) {
    Write-Host 'No purge is running: there is nothing to stop, and nothing was set.'
    $last = Invoke-PurgeToolSql -Sql $lastSql
    if ($last.Count -gt 0) { Write-Host ('The last one: ' + (Format-PurgeRow $last[0])) }
    return
}

if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", 'Ask the running purge to stop after the batch in hand')) {
    [void] (Invoke-PurgeToolSql -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
USING (SELECT N'PurgeStopRequested' AS Name) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = N'1', UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, N'1');
'@)
    Write-Host 'Asked. The purge stops after the batch in hand and keeps what it has deleted; the next purge carries on.'
    $last = Invoke-PurgeToolSql -Sql $lastSql
    if ($last.Count -gt 0) { Write-Host (Format-PurgeRow $last[0]) }
    if (-not $Wait) { Write-Host 'Admin > Health and audit.PurgeRun show it as Stopped once it has. -Wait stays until then.'; return }

    $until = [datetime]::UtcNow.AddMinutes($WaitMinutes)
    while ([bool] (Invoke-PurgeToolSql -Sql $runningSql)[0].Running) {
        if ([datetime]::UtcNow -ge $until) { throw "The purge was still running after $WaitMinutes minute(s). The request stands: it stops after the batch it is in." }
        Start-Sleep -Seconds 2
    }
    $last = Invoke-PurgeToolSql -Sql $lastSql
    if ($last.Count -gt 0) { Write-Host ('It has ended. ' + (Format-PurgeRow $last[0])) }
}
