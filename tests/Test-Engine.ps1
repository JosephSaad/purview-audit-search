#Requires -Version 7.2
<#
    The load engine against the mock Graph server, with in-memory stand-ins for SQL Server. No SQL Server and no
    tenant needed: python3 and PowerShell 7 only.

      A. A service-only source searches v1.0 with serviceFilters; every record lands exactly once.
      B. A record-type source searches beta, with serviceFilter (one service) when the source names one.
      C. A run stopped part-way resumes from its window table and finishes with no record lost or doubled.
      D. Searches submitted by earlier loads count toward the 24-hour budget.
      E. The loader's own rules: load ranges, filter lists, the filters it refuses.

    Exit code 1 when any assertion fails.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $root 'Import-AuditSearchEngine.ps1')
Import-AuditSearchEngine -ExtraSource (Join-Path $PSScriptRoot 'TestDoubles.cs') 3>$null

$start = [datetime]::new(2026, 8, 1, 0, 0, 0, [DateTimeKind]::Utc)
$mockConfig = @{ days = 6; first_day_count = 3000; last_day_count = 9000; cap = 20000; fail_first_query_covering = '2026-08-03T12:00:00Z' }
$end = $start.AddDays(6)
$overrides = @{ InitialWindowHours = 24; TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000 }

# ---------------------------------------------------------------------------
Write-Host "`nA. A service-only source: v1.0, serviceFilters" -ForegroundColor Cyan
$mock = Start-MockGraph $mockConfig
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o.Services = [string[]] @('SharePoint')
    $o.SearchNamePrefix = 'AuditSearch SharePoint'
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    Assert-That (-not $run.Task.IsFaulted) 'the run finished without a fault'
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label 'A')
    $f = @((Get-MockStatistic $mock).filters)
    Assert-That ($f.Count -gt 0 -and @($f | Where-Object { $_.version -ne 'v1.0' }).Count -eq 0) "every search went to v1.0 ($($f.Count) searches)"
    Assert-That (@($f | Where-Object { -not ($_.PSObject.Properties.Name -contains 'serviceFilters') -or (@($_.serviceFilters) -join ',') -ne 'SharePoint' }).Count -eq 0) 'every search asked serviceFilters = [SharePoint]'
    Assert-That (@($f | Where-Object { $_.PSObject.Properties.Name -contains 'operationFilters' -or $_.PSObject.Properties.Name -contains 'recordTypeFilters' }).Count -eq 0) 'no operation or record-type filter was sent for a source that names none'
    Assert-That (@($f | Where-Object { $_.displayName -notlike 'AuditSearch SharePoint *' }).Count -eq 0) 'each search is named for its source'
    Assert-That ($sink.AuditPayloadsVerified -gt 0 -and $sink.Violations.Count -eq 0) "the raw JSON decompresses as SQL Server's DECOMPRESS would read it ($($sink.AuditPayloadsVerified) checked)"
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nB. A record-type source: beta, serviceFilter" -ForegroundColor Cyan
$mock = Start-MockGraph $mockConfig
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o.RecordTypes = [string[]] @('PowerBIAudit', 'PowerBIDlp')
    $o.Services = [string[]] @('PowerBI')
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label 'B')
    $f = @((Get-MockStatistic $mock).filters)
    Assert-That (@($f | Where-Object { $_.version -ne 'beta' }).Count -eq 0) 'a record-type search goes to beta'
    Assert-That (@($f | Where-Object { (@($_.recordTypeFilters) -join ',') -ne 'PowerBIAudit,PowerBIDlp' }).Count -eq 0) 'with its record types'
    Assert-That (@($f | Where-Object { -not ($_.PSObject.Properties.Name -contains 'serviceFilter') -or $_.serviceFilter -ne 'PowerBI' -or $_.PSObject.Properties.Name -contains 'serviceFilters' }).Count -eq 0) 'and one service, as beta names it (serviceFilter)'
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nC. Stopped part-way, then resumed" -ForegroundColor Cyan
$mock = Start-MockGraph $mockConfig
try {
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $sink.DelayMs = 20
    $log = [System.Collections.Generic.List[string]]::new()
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o.Services = [string[]] @('SharePoint')
    $script:stopRequested = $false
    $first = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log -OnTick {
        param($engine)
        if (-not $script:stopRequested -and $engine.GetStatus().RowsWritten -gt 6000) { $script:stopRequested = $true; $engine.RequestStop() }
    }
    $stopped = [bool] $script:stopRequested
    $unfinished = @($store.Snapshot() | Where-Object { $_.Status -notin 'Loaded', 'Split' }).Count
    Assert-That $stopped 'the first run was stopped after some rows were written'
    Assert-That ($unfinished -gt 0) "it left $unfinished window(s) unfinished in the window table"
    $sink.DelayMs = 0
    $o2 = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o2.Services = [string[]] @('SharePoint')
    $second = Invoke-EngineRun -Mock $mock -Options $o2 -Store $store -Sink $sink -Log $log
    Assert-That (-not $second.Task.IsFaulted) 'the second run finished'
    $r = Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label 'C'
    Write-Host ("        {0:N0} rows of abandoned attempts are in the stage and ignored by the final-attempt rule." -f $r.Abandoned)
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nD. Earlier loads' searches count toward the 24-hour budget" -ForegroundColor Cyan
$mock = Start-MockGraph (@{ days = 2; first_day_count = 500; last_day_count = 500; cap = 20000; fail_first_query_covering = '2020-01-01T00:00:00Z' })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(2) -Overrides @{ InitialWindowHours = 48; TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000 }
    $o.Services = [string[]] @('SharePoint')
    $now = [datetime]::UtcNow
    $o.PriorSubmissionsUtc = [datetime[]] @($now.AddHours(-1), $now.AddHours(-2), $now.AddHours(-3), $now.AddHours(-30))
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    $own = [int] $run.Status.Submissions
    Assert-That ($run.Status.SubmissionsLast24h -eq $own + 3) "the count is this run's $own plus the 3 earlier ones inside 24 hours; the one 30 hours old is not counted (got $($run.Status.SubmissionsLast24h))"
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nE. The loader's rules" -ForegroundColor Cyan
. (Join-Path $root 'Invoke-AuditSearchLoad.ps1')
$nowUtc = [datetime]::new(2026, 12, 16, 14, 37, 12, [DateTimeKind]::Utc)
$cut = [datetime]::new(2026, 11, 16, 14, 37, 12, [DateTimeKind]::Utc)

$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 16, 14, 0, 0, [DateTimeKind]::Utc) -and $r.End -eq [datetime]::new(2026, 12, 16, 14, 0, 0, [DateTimeKind]::Utc)) 'a first load runs from the retention boundary (its hour) to the start of the current hour'

$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 16, 8, 0, 0)) -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24
Assert-That ($r.Start -eq [datetime]::new(2026, 12, 15, 8, 0, 0, [DateTimeKind]::Utc) -and $r.End.Hour -eq 14) 'a later load starts the lookback before where the data ends'

$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 16, 14, 0, 0)) -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24
Assert-That ($null -eq $r) 'nothing to load inside the hour already loaded'

$cutFull = [datetime]::new(2026, 6, 19, 14, 37, 12, [DateTimeKind]::Utc)
$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cutFull -LookbackHours 24 -FirstLoadDays 30
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 16, 14, 0, 0, [DateTimeKind]::Utc) -and $r.End -eq [datetime]::new(2026, 12, 16, 14, 0, 0, [DateTimeKind]::Utc)) 'FirstLoadDays 30: a first load starts 30 days before the current hour, not at the 180-day boundary'

$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24 -FirstLoadDays 90
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 16, 14, 0, 0, [DateTimeKind]::Utc)) 'FirstLoadDays past the retention boundary: the first load still starts at the boundary'

$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 16, 8, 0, 0)) -NowUtc $nowUtc -RetentionCutoffUtc $cutFull -LookbackHours 24 -FirstLoadDays 1
Assert-That ($r.Start -eq [datetime]::new(2026, 12, 15, 8, 0, 0, [DateTimeKind]::Utc)) 'FirstLoadDays does not touch a source already loaded'

$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 10, 1, 0, 0, 0)) -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 16, 14, 0, 0, [DateTimeKind]::Utc)) 'a source off for longer than retention starts at the boundary, not where it stopped'

# --- A long range is loaded oldest first, in pieces; the lookback is only over what could have been missed ---
$U = { param($y, $mo, $d, $h) [datetime]::new($y, $mo, $d, $h, 0, 0, [DateTimeKind]::Utc) }
$cut180 = [datetime]::new(2026, 6, 19, 14, 37, 12, [DateTimeKind]::Utc)

$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 24
Assert-That ($r.Start -eq (& $U 2026 6 19 14) -and $r.End -eq (& $U 2026 6 20 14)) 'a first load of 180 days takes the oldest piece first, not the whole range'

$r = Resolve-LoadRange -BaseEndUtc (& $U 2026 6 20 14) -BaseLoadedUtc (& $U 2026 12 16 9) -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 48
Assert-That ($r.Start -eq (& $U 2026 6 20 14) -and $r.End -eq (& $U 2026 6 22 14)) 'the next piece starts where the last ended: old data loaded today is not re-read'

$r = Resolve-LoadRange -BaseEndUtc (& $U 2026 12 16 8) -BaseLoadedUtc ([datetime]::new(2026, 12, 16, 8, 20, 0, [DateTimeKind]::Utc)) -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 720
Assert-That ($r.Start -eq (& $U 2026 12 15 8) -and $r.End -eq (& $U 2026 12 16 14)) 'data loaded as it happened gets the whole lookback'

$r = Resolve-LoadRange -BaseEndUtc (& $U 2026 12 13 8) -BaseLoadedUtc ([datetime]::new(2026, 12, 13, 8, 20, 0, [DateTimeKind]::Utc)) -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 720
Assert-That ($r.Start -eq (& $U 2026 12 12 8)) 'after three days off the lookback is still taken: the last load ran as its data happened'

$r = Resolve-LoadRange -BaseEndUtc (& $U 2026 12 15 20) -BaseLoadedUtc (& $U 2026 12 16 6) -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 720
Assert-That ($r.Start -eq (& $U 2026 12 15 6)) 'data 10 hours old when loaded is re-read for the 14 hours it could still have been late'

$r = Resolve-LoadRange -BaseEndUtc (& $U 2026 12 15 20) -BaseLoadedUtc ([datetime]::new(2026, 12, 16, 6, 36, 0, [DateTimeKind]::Utc)) -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours 720
Assert-That ($r.Start -eq (& $U 2026 12 15 6)) 'a part hour of lookback is taken as a whole hour, never rounded away (13.4 h is 14)'

Assert-That ((Get-LoadSpan -LastHours $null -LastRecords $null) -eq 24) 'a source never loaded starts with one day'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 3000000 -TargetRecords 5000000) -eq 40) 'a busy source: 3 million a day gives loads of 40 hours for 5 million records'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 60000000 -TargetRecords 5000000) -eq 6) 'a very busy source is cut to the 6-hour minimum'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 1000 -TargetRecords 5000000) -eq 96) 'a quiet source grows fourfold a load'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 0) -eq 96 -and (Get-LoadSpan -LastHours 400 -LastRecords 0) -eq 720) 'an empty load grows too, up to 30 days'

Assert-That ((Get-FirstWindowSpan -LastHours $null -LastRecords $null) -eq 6) 'with no history the first search covers 6 hours'
Assert-That ((Get-FirstWindowSpan -LastHours 40 -LastRecords 5000000 -TargetRecords 600000) -eq 4) 'a busy source opens with a search sized for its volume (125,000 an hour: 4 hours)'
Assert-That ((Get-FirstWindowSpan -LastHours 6 -LastRecords 12000000 -TargetRecords 600000) -eq 0.25) 'a source too busy for an hour opens with quarter hours'
Assert-That ((Get-FirstWindowSpan -LastHours 720 -LastRecords 7200 -TargetRecords 600000) -eq 168) 'a quiet source opens with a week'

# The whole backfill, as the loader walks it: every hour of 180 days covered once, in order, and it ends.
function Step-Backfill([long] $PerHour) {
    $base = $null; $lastHours = $null; $lastRecords = $null; $loads = 0; $covered = 0.0; $reread = 0.0; $ok = $true
    while ($true) {
        $chunk = Get-LoadSpan -LastHours $lastHours -LastRecords $lastRecords -TargetRecords 5000000
        $r = Resolve-LoadRange -BaseEndUtc $base -BaseLoadedUtc $nowUtc -NowUtc $nowUtc -RetentionCutoffUtc $cut180 -LookbackHours 24 -MaxLoadHours $chunk
        if (-not $r) { break }
        # No gap ever; an overlap only as a lookback, over the last day.
        if ($null -ne $base -and ($r.Start -gt $base -or ($r.Start -lt $base -and $r.Start -lt $nowUtc.AddHours(-49)))) { $ok = $false }
        $lastHours = ($r.End - $r.Start).TotalHours; $lastRecords = [long] ($lastHours * $PerHour)
        if ($null -ne $base) { $reread += ($base - $r.Start).TotalHours }
        $covered += ($r.End - $(if ($null -eq $base) { $r.Start } else { $base })).TotalHours; $base = $r.End
        if (++$loads -gt 2000) { $ok = $false; break }
    }
    [pscustomobject]@{ Loads = $loads; Hours = $covered; Reread = $reread; End = $base; Contiguous = $ok }
}
$busy = Step-Backfill 125000      # 3 million a day: 540 million in 180 days
Assert-That ($busy.Contiguous -and $busy.Hours -eq 180 * 24 -and $busy.End -eq (& $U 2026 12 16 14)) "a 540-million-record backfill covers every hour with no gap, oldest first ($($busy.Loads) loads)"
Assert-That ($busy.Reread -le 24) "and re-reads only the last day's data, which could still have been late ($($busy.Reread) h of 4,320)"
Assert-That ($busy.Loads -ge 100 -and $busy.Loads -le 120) 'in loads of about 5 million records'
$quiet = Step-Backfill 10
Assert-That ($quiet.Contiguous -and $quiet.Hours -eq 180 * 24 -and $quiet.Loads -le 10) "a quiet source crosses 180 days in a handful of loads ($($quiet.Loads))"

Assert-That (((ConvertTo-FilterList ' a, b,,c ') -join '|') -eq 'a|b|c') 'a filter list is trimmed and its blanks dropped'
Assert-That ((ConvertTo-FilterList ([DBNull]::Value)).Count -eq 0 -and (ConvertTo-FilterList $null).Count -eq 0) 'NULL is an empty list'

$src = [pscustomobject]@{ SourceKey = 'X'; Services = [DBNull]::Value; RecordTypes = ''; Operations = $null }
$refused = $false; try { Assert-SourceFilter -SourceRow $src } catch { $refused = $_.Exception.Message -match 'every audit record' }
Assert-That $refused 'a source with no filter is refused: it would ask for the whole tenant'
$src = [pscustomobject]@{ SourceKey = 'X'; Services = 'A,B'; RecordTypes = 'T'; Operations = $null }
$refused = $false; try { Assert-SourceFilter -SourceRow $src } catch { $refused = $_.Exception.Message -match 'one service' }
Assert-That $refused 'record types with two services is refused, not sent with one service dropped'
$src = [pscustomobject]@{ SourceKey = 'SharePoint'; Services = 'SharePoint'; RecordTypes = [DBNull]::Value; Operations = [DBNull]::Value }
$ok = $true; try { Assert-SourceFilter -SourceRow $src } catch { $ok = $false }
Assert-That ($ok -and (Get-SourceFilterText $src) -eq 'Services=SharePoint') 'the SharePoint source passes, and its filter is written as one line'

Write-Host ''
if ($script:Failures.Count -gt 0) { Write-Host "$($script:Failures.Count) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All passed.' -ForegroundColor Green
