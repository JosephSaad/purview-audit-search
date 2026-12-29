#Requires -Version 7.2
<#
    The load engine against the mock Graph server, with in-memory stand-ins for SQL Server. No SQL Server and no
    tenant needed: python3 and PowerShell 7 only.

      A. A service-only source searches v1.0 with serviceFilters; every record lands exactly once.
      B. A record-type source searches beta, with serviceFilter (one service) when the source names one.
      C. A run stopped part-way resumes from its window table and finishes with no record lost or doubled.
      D. Searches submitted by earlier loads count toward the 24-hour budget.
      E. The loader's own rules: load ranges, filter lists, the filters it refuses.
      F. Each record type on its own: a lane each, sized for its own volume, every record once.
      G. A search that downloads far fewer records than it reported is searched again as two halves, once.
      H. A source never measured: one search first, the rest sized from it.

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
    $o.ReportedCountRatio = 1      # a source whose counts are known: its searches go out side by side, so a stop finds some unfinished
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
    $loadedBefore = [long] 0   # none, when the first run was stopped before any search had loaded
    foreach ($w in @($store.Snapshot() | Where-Object { $_.Status -eq 'Loaded' })) { $loadedBefore += [long] $w.RowsLoaded }
    $o2 = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o2.Services = [string[]] @('SharePoint')
    $second = Invoke-EngineRun -Mock $mock -Options $o2 -Store $store -Sink $sink -Log $log
    Assert-That (-not $second.Task.IsFaulted) 'the second run finished'
    # The progress line of a resumed load: what was loaded before this run is counted as written, and "found" is what the searches brought.
    $kept = [long] (@($store.Snapshot() | Where-Object { $_.Status -eq 'Loaded' }) | Measure-Object -Property RowsLoaded -Sum).Sum
    Assert-That ($second.Status.RowsLoadedBefore -eq $loadedBefore) "the resumed run knows what the load had already downloaded ($($second.Status.RowsLoadedBefore) records in the searches loaded before it)"
    Assert-That ($second.Status.RowsExpected -eq $kept) "and when it ends, the records found are the records its searches brought ($($second.Status.RowsExpected) of $kept)"
    Assert-That ($second.Status.RowsLoadedBefore + $second.Status.RowsWritten -ge $second.Status.RowsExpected) 'so written reaches found, where it stopped far short of it before'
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
Write-Host "`nF. Each record type searched on its own" -ForegroundColor Cyan
$mock = Start-MockGraph ($mockConfig.Clone() | ForEach-Object { $_.fail_first_query_covering = '2020-01-01T00:00:00Z'; $_ + @{ record_types = @('sharePointListOperation', 'sharePointFileOperation', 'sharePointSearch'); record_type_weights = @(16, 3, 1) } })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides $overrides
    $o.Services = [string[]] @('SharePoint')
    $o.RecordTypes = [string[]] @('sharePointListOperation', 'sharePointFileOperation', 'sharePointSearch')
    $o.LaneRecordTypes = $o.RecordTypes
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    Assert-That (-not $run.Task.IsFaulted) 'the run finished without a fault'
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label 'F')
    $f = @((Get-MockStatistic $mock).filters)
    Assert-That (@($f | Where-Object { @($_.recordTypeFilters).Count -ne 1 }).Count -eq 0) "every search asked for one record type ($($f.Count) searches)"
    $loadedW = @($store.Snapshot() | Where-Object Status -eq 'Loaded')
    $byLane = @{}; foreach ($g in ($loadedW | Group-Object Lane)) { $byLane[$g.Name] = $g.Count }
    Assert-That ($byLane.Count -eq 3) "each of the 3 record types has windows of its own ($(($byLane.Keys | Sort-Object) -join ', '))"
    Assert-That ($byLane['sharePointListOperation'] -gt $byLane['sharePointSearch']) "the busy type gets more, shorter windows than the quiet one ($($byLane['sharePointListOperation']) against $($byLane['sharePointSearch']))"
    Assert-That (@($f | Where-Object { $_.displayName -notmatch ' sharePoint(List|File)Operation$| sharePointSearch$' }).Count -eq 0) 'each search is named with its record type'
    Assert-That ($run.Status.Lanes -eq 3 -and $run.Status.HoursTotal -eq 3 * ($end - $start).TotalHours) 'the status counts the range once for each record type'
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nG. Fewer records downloaded than reported: searched again in halves, once" -ForegroundColor Cyan
$mock = Start-MockGraph (@{ days = 2; first_day_count = 120000; last_day_count = 120000; cap = 100000; fail_first_query_covering = '2020-01-01T00:00:00Z'; inflate_first_count = 1.5 })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(2) -Overrides @{ InitialWindowHours = 12; TargetRecordsPerWindow = 40000; AssumedRecordCap = 100000; MinWindowHours = 0.5 }
    $o.Services = [string[]] @('SharePoint')
    $o.RecordTypes = [string[]] @('sharePointFileOperation')
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    Assert-That (-not $run.Task.IsFaulted) 'the run finished without a fault'
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(2) -Label 'G')
    $splits = @($store.Snapshot() | Where-Object { $_.Status -eq 'Split' -and $_.LastError -like 'fewer records downloaded*' })
    Assert-That ($splits.Count -eq 1) "the one short download was searched again as two halves ($($splits.Count))"
    Assert-That (@($log | Where-Object { $_ -like '*records downloaded of ~*searching these hours again*' }).Count -eq 1) 'and the log says so, with both numbers'
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nI. A source whose counts run high: searched again in halves once, then its usual share is known" -ForegroundColor Cyan
$highCounts = @{ days = 4; first_day_count = 150000; last_day_count = 150000; cap = 1000000; fail_first_query_covering = '2020-01-01T00:00:00Z'; inflate_counts = 1.43 }
$mock = Start-MockGraph $highCounts
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(4) -Overrides @{ InitialWindowHours = 12; TargetRecordsPerWindow = 110000; AssumedRecordCap = 1000000; MinWindowHours = 0.5 }
    $o.Services = [string[]] @('SharePoint')
    $o.RecordTypes = [string[]] @('sharePointFileOperation')
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    Assert-That (-not $run.Task.IsFaulted) 'the run finished without a fault'
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(4) -Label 'I')
    $splits = @($store.Snapshot() | Where-Object { $_.Status -eq 'Split' -and $_.LastError -like 'fewer records downloaded*' })
    $loadedI = @($store.Snapshot() | Where-Object Status -eq 'Loaded')
    Assert-That ($splits.Count -eq 1) "only the first search, at 70% of its count, was searched again as two halves ($($splits.Count) of $($loadedI.Count + $splits.Count) searches)"
    Assert-That ($loadedI.Count -ge 5) "the searches after it were kept as they came ($($loadedI.Count) loaded)"
    Assert-That ([math]::Abs($run.Status.ReportedCountRatio - 0.7) -lt 0.02) "the status says what share of the counts was downloaded (got $($run.Status.ReportedCountRatio))"
    $learned = $run.Status.ReportedCountRatio
}
finally { Stop-MockGraph $mock }

$mock = Start-MockGraph $highCounts
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(4) -Overrides @{ InitialWindowHours = 12; TargetRecordsPerWindow = 110000; AssumedRecordCap = 1000000; MinWindowHours = 0.5 }
    $o.Services = [string[]] @('SharePoint')
    $o.RecordTypes = [string[]] @('sharePointFileOperation')
    $o.ReportedCountRatio = $learned
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(4) -Label 'I, next load')
    Assert-That (@($store.Snapshot() | Where-Object Status -eq 'Split').Count -eq 0) 'the next load, told the share, searches nothing twice'
    Assert-That (@($log | Where-Object { $_ -like "*record count runs high for this source*" }).Count -eq 1) 'and its log says the count runs high and what it is held against'
    Assert-That (@($log | Where-Object { $_ -like '*records reported,*downloaded*' }).Count -eq 0) 'with no warning for each search'
}
finally { Stop-MockGraph $mock }

# A load's first searches can come to nearly all of their count (quiet hours) where the source's usual share is two
# thirds: the share kept from earlier loads still stands, and the busy searches after them are not searched twice.
$mock = Start-MockGraph ($highCounts + @{ plain_first_counts = 2 })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(4) -Overrides @{ InitialWindowHours = 12; TargetRecordsPerWindow = 110000; AssumedRecordCap = 1000000; MinWindowHours = 0.5 }
    $o.Services = [string[]] @('SharePoint')
    $o.RecordTypes = [string[]] @('sharePointFileOperation')
    $o.ReportedCountRatio = $learned
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(4) -Label 'I, quiet hours first')
    $whole = @($store.Snapshot() | Where-Object { $_.Status -eq 'Loaded' -and $_.ApproxRecords -ge 20000 -and $_.RowsLoaded -ge 0.98 * $_.ApproxRecords })
    Assert-That ($whole.Count -ge 1) "some searches came to all of their count ($($whole.Count))"
    Assert-That (@($store.Snapshot() | Where-Object Status -eq 'Split').Count -eq 0) 'and the searches at the usual share after them were still kept as they came: nothing searched twice'
    Assert-That ($run.Status.ReportedCountRatio -gt 0.69 -and $run.Status.ReportedCountRatio -lt 0.75) "the share kept for the next load moved only a little (got $($run.Status.ReportedCountRatio))"
}
finally { Stop-MockGraph $mock }
Assert-That ([AuditSearch.BackfillEngine]::PriorCount -eq 2000000) 'the share from earlier loads weighs as 2,000,000 records already counted'

# ---------------------------------------------------------------------------
Write-Host "`nH. A source never measured: one search first" -ForegroundColor Cyan
$mock = Start-MockGraph (@{ days = 6; first_day_count = 1; last_day_count = 1; cap = 20000; fail_first_query_covering = '2020-01-01T00:00:00Z' })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides @{ InitialWindowHours = 2; TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000; MaxWindowHours = 720 }
    $o.Services = [string[]] @('SharePoint')
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    $n = @((Get-MockStatistic $mock).filters).Count
    Assert-That ($n -eq 3) "an empty source of 6 days takes 3 searches: one of 2 hours to measure it, then 16 and the rest ($n; planned blind it took one per window in flight)"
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
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 1000 -TargetRecords 5000000) -eq 384) 'a quiet source (too few records to measure it) grows sixteenfold a load'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 0) -eq 384 -and (Get-LoadSpan -LastHours 400 -LastRecords 0) -eq 4320) 'an empty load grows too, up to 180 days'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 20000 -TargetRecords 5000000) -eq 4320) 'a last load of 20,000 records measured the source: the next is sized from it at once, with no growth limit (4 million in 180 days is two loads)'
Assert-That ((Get-LoadSpan -LastHours 24 -LastRecords 533333 -TargetRecords 5000000) -eq 225) '533,333 records in the first day: the next loads are sized for 5 million each (225 hours) at once, not grown to it'

Assert-That ((Get-LoadLane -RecordTypes @('A', 'B') -ExpectedRecords $null -TargetRecords 500000).Count -eq 2) 'a first load of a source listing 2 record types searches each on its own'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B') -ExpectedRecords 2000000 -TargetRecords 500000).Count -eq 2) 'so does a big load'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B') -ExpectedRecords 900000 -TargetRecords 500000).Count -eq 0) 'a load of under two searches stays one search: an hourly run spends one search a source, not one a type'
Assert-That ((Get-LoadLane -RecordTypes @('A') -ExpectedRecords $null).Count -eq 0 -and (Get-LoadLane -RecordTypes @() -ExpectedRecords $null).Count -eq 0) 'one record type, or none (a source filtered by service), is never split'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B') -ExpectedRecords $null -Mode Off).Count -eq 0) '-WindowPerRecordType Off keeps one search'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B', 'C', 'D') -ExpectedRecords 5000000 -SpanHours 4320 -Budget 100).Count -eq 0) 'four types over 180 days would take over half the day''s searches (4 x 27): one search a window instead'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B', 'C', 'D') -ExpectedRecords 5000000 -SpanHours 225 -Budget 100).Count -eq 4) 'the same four over 225 hours split (4 x 3 searches at least)'

# The lookback: a busy source reads back less.
Assert-That ((Get-SourceLookback -LookbackHours 24 -LastHours 30 -LastRecords 5000000) -eq 6) 'a source of 4 million records a day reads back 6 h, not 24'
Assert-That ((Get-SourceLookback -LookbackHours 24 -LastHours 24 -LastRecords 999999) -eq 24) 'just under a million a day keeps 24 h'
Assert-That ((Get-SourceLookback -LookbackHours 24 -LastHours 24 -LastRecords 1000000) -eq 6) 'a million a day is busy'
Assert-That ((Get-SourceLookback -LookbackHours 24 -LastHours $null -LastRecords $null) -eq 24) 'a source never loaded keeps the full lookback'
Assert-That ((Get-SourceLookback -LookbackHours 4 -LastHours 24 -LastRecords 9000000) -eq 4) 'a lookback already shorter than the busy one is kept'
Assert-That ((Get-SourceLookback -LookbackHours 24 -BusyRecordsPerDay 0 -LastHours 24 -LastRecords 9000000) -eq 24) 'BusyRecordsPerDay 0 turns it off'
Assert-That ((Get-SourceLookback -LookbackHours 24 -BusyLookbackHours 12 -LastHours 24 -LastRecords 9000000) -eq 12) 'BusyLookbackHours sets how far a busy source reads back'

# A search is sized for a million records, and a whole download at the record limit is kept.
$engineText = Get-Content -LiteralPath (Join-Path $root 'AuditSearchEngine.cs') -Raw
$loaderText = Get-Content -LiteralPath (Join-Path $root 'Invoke-AuditSearchLoad.ps1') -Raw
$pipelineText = Get-Content -LiteralPath (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -Raw
Assert-That ([AuditSearch.EngineOptions]::new().TargetRecordsPerWindow -eq 1000000) 'the engine sizes a search for 1,000,000 records'
Assert-That ($loaderText -match '\$TargetRecordsPerWindow\s*=\s*1000000,') 'so does the loader, unless told otherwise'
Assert-That ($pipelineText -match "\`$loadArgs\['TargetRecordsPerWindow'\] = \[long\] \(Get-PipelineNumber -Name 'RecordsPerSearch' -Default 1000000 -Min 10000 -Max 5000000\)") 'the pipeline passes a RecordsPerSearch that is set, held to what the load takes'
Assert-That ($pipelineText -match "if \(Test-AutoSetting \(Get-PipelineSetting -Name 'RecordsPerSearch'\)\) \{ \`$loadArgs\['AutoRecordsPerSearch'\] = \`$true \}") 'and leaves the size to the load when it is not set'

# The size of a search, chosen by the load: about a dozen searches a load, within its share of the day's searches.
Assert-That ((Get-AutoSearchSize -ExpectedRecords 8000000 -NewHours 15 -Budget 180 -Used 20) -eq 670000) 'a catch-up load of 8 million records is 12 searches of about 670,000'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3000000 -NewHours 24 -Budget 180 -Used 0) -eq 250000) '3 million in a day: 12 searches of 250,000'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3500000 -NewHours 1 -Budget 180 -Used 0) -eq 1000000) 'an hourly load may spend 3 of the day''s 180 searches, and a search is never sized over 1,000,000'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3000000 -NewHours 24 -Budget 180 -Used 172) -eq 750000) 'with 8 of the day''s searches left, it spends 4 of them'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3000000 -NewHours 24 -Budget 180 -Used 180) -eq 1000000) 'with none left, one search as full as it may be'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 500 -NewHours 24 -Budget 180) -eq 100000) 'a quiet source stays one search: never sized under 100,000'
Assert-That ((Get-AutoSearchSize -ExpectedRecords $null) -eq 1000000) 'nothing known of the source: 1,000,000, as before'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3000000 -NewHours 24 -Budget 180 -Used 0 -Sources 30) -eq 1000000) 'the day''s searches are shared among the sources that are on: 30 sources, 3 searches each'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 8000000 -NewHours 15 -Budget 180 -Lanes 6) -eq 1000000) 'fewer searches side by side: fewer, fuller searches'
$auto = & { . (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -SqlServer none -Database none
            @((Test-AutoSetting $null), (Test-AutoSetting ''), (Test-AutoSetting '0'), (Test-AutoSetting ' Auto '), (Test-AutoSetting '250000'), (Test-AutoSetting 'lots'), (Test-AutoSetting '00'), (Test-AutoSetting '0.0'), (Test-AutoSetting '-0'), (Test-AutoSetting '10000')) }
Assert-That ($auto[0] -and $auto[1] -and $auto[2] -and $auto[3]) 'RecordsPerSearch not set, empty, 0 or Auto leaves the size to the load'
Assert-That (-not $auto[4] -and -not $auto[5]) 'a number is the size; anything else is read as a number and said'
Assert-That ($auto[6] -and $auto[7] -and $auto[8] -and -not $auto[9]) 'a zero however it is written leaves the size to the load'
Assert-That ((Get-Command (Join-Path $root 'Invoke-AuditSearchLoad.ps1')).Parameters.ContainsKey('AutoRecordsPerSearch')) 'the load takes -AutoRecordsPerSearch'

# A load's searches are sized from the busiest of the source's recent loads, not the last one.
$sunday = [pscustomobject]@{ Hours = 24.0; Records = 2400000 }; $weekday = [pscustomobject]@{ Hours = 24.0; Records = 12000000 }
Assert-That ((Get-BusiestRate -Loads @($sunday, $weekday, $weekday, $sunday)) -eq 500000) 'after a Sunday, the weekday before it still sizes the searches (500,000 an hour, not 100,000)'
Assert-That ((Get-BusiestRate -Loads @($sunday, $sunday, [pscustomobject]@{ Hours = 1.0; Records = 5000000 })) -eq 300000) 'one freak load counts for no more than three times the second busiest'
Assert-That ((Get-BusiestRate -Loads @($weekday)) -eq 500000) 'a single load sizes by itself'
Assert-That ($null -eq (Get-BusiestRate -Loads @())) 'no load in the last 14 days: nothing to size from'
Assert-That ($null -eq (Get-BusiestRate -Loads @([pscustomobject]@{ Hours = 6.0; Records = 0 }, [pscustomobject]@{ Hours = 0.0; Records = 5 }, [pscustomobject]@{ Hours = 6.0; Records = [DBNull]::Value }))) 'an empty load, or one with no hours, sizes nothing'
Assert-That ($loaderText -match "RangeEndUtc >= DATEADD\(DAY, -14, @e\) AND RangeEndUtc <= @e" -and $loaderText -match '\$rate = Get-BusiestRate -Loads @\(\$prev\.Rows\)') 'the loader reads the loads of the last 14 days for it'
Assert-That ($loaderText -match 'if \(\$null -ne \$rate -and \$ratio -gt 0\) \{ \$rate = \$rate / \$ratio \}') 'and counts as Microsoft does: a source whose downloads come to two thirds of the count is searched in shorter windows'

# A setting outside what the load takes is brought inside and said, not left to fail the run.
$num = & { . (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -SqlServer none -Database none
           @((Resolve-SettingNumber -Name RecordsPerSearch -Value '6000000' -Default 1000000 -Min 10000 -Max 5000000),
             (Resolve-SettingNumber -Name RecordsPerSearch -Value '2,000,000' -Default 1000000 -Min 10000 -Max 5000000),
             (Resolve-SettingNumber -Name RecordsPerSearch -Value 'lots' -Default 1000000 -Min 10000 -Max 5000000),
             (Resolve-SettingNumber -Name MaxSubmissionsPer24h -Value '0' -Default 100 -Min 1 -Max 200),
             (Resolve-SettingNumber -Name MaxRunHours -Value $null -Default 5 -Min 0 -Max 168)) }
Assert-That ($num[0].Value -eq 5000000 -and $num[0].Note -match 'RecordsPerSearch is 6,000,000 .* over the most the load takes: 5,000,000 is used') 'RecordsPerSearch 6,000,000 runs as 5,000,000, and the log says so'
Assert-That ($num[1].Value -eq 2000000 -and -not $num[1].Note) 'a value written with commas is read'
Assert-That ($num[2].Value -eq 1000000 -and $num[2].Note -match 'not a number') 'a value that is not a number runs as the default'
Assert-That ($num[3].Value -eq 1 -and $num[3].Note -match 'under the least') 'a value under the least runs as the least'
Assert-That ($num[4].Value -eq 5 -and -not $num[4].Note) 'a setting not stored is its default, with nothing to say'
$params = (Get-Command (Join-Path $root 'Invoke-AuditSearchLoad.ps1')).Parameters
foreach ($pair in @(@('LookbackHours', 0, 168), @('MaxSubmissionsPer24h', 1, 200), @('TargetRecordsPerWindow', 10000, 5000000), @('MaxRunHours', 0, 168))) {
    $range = $params[$pair[0]].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }
    Assert-That ([double] $range.MinRange -eq $pair[1] -and [double] $range.MaxRange -eq $pair[2]) "the pipeline's limits for $($pair[0]) are the load's own ($($pair[1]) to $($pair[2]))"
}

# A stop is asked for by a row, and looked for where stopping loses nothing.
Assert-That ($params.ContainsKey('RequestStop')) 'the load takes -RequestStop'
$pipelineText = Get-Content (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -Raw
# A procedure called through INSERT ... EXEC runs inside that statement's transaction: its own batches would not commit.
$insertExec = @('Invoke-AuditSearchPipeline.ps1', 'Invoke-AuditSearchLoad.ps1', 'Start-AuditSearch.ps1', 'AuditSearchEngine.cs') | Where-Object { (Get-Content (Join-Path $root $_) -Raw) -match '(?i)INSERT\s+(INTO\s+)?[@#\[]?\w[\w.\[\]]*\s*(\([^)]*\)\s*)?EXEC' }
Assert-That (@($insertExec).Count -eq 0) "no load script calls a procedure through INSERT ... EXEC ($($insertExec -join ', '))"
Assert-That ($pipelineText -match "Invoke-PipelineSql -TimeoutSeconds 0 -Sql 'EXEC audit\.usp_PurgeAuditSearch @WhatIf = 0;'") 'the pipeline calls the purge on its own, so each of its batches is kept'
Assert-That ($pipelineText -match 'is_read_committed_snapshot_on' -and $pipelineText -match 'SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE') 'the pipeline turns read-committed snapshot on at its start, under its run lock'
$loadSql = Get-Content (Join-Path $root 'sql/Create-AuditSearchLoadProcedure.sql') -Raw
Assert-That ($loadSql -match 'COALESCE\(NULLIF\(CASE WHEN s\.Extracted = 1 THEN s\.JsonUserId ELSE x\.JsonUserId END') 'the merge takes the person from the UserId inside the record first'
Assert-That ($loaderText -match "(?s)function Complete-Load.*?if \(\`$script:StopNow\) \{.*?return\s*\}.*?DownloadedUtc = SYSUTCDATETIME") 'a download stopped as asked is not marked downloaded, so it is not merged part-way'
Assert-That ($loaderText -match 'Clear-StopRequest -AtStart') 'a stop request left from before is cleared when a run starts'
$script:StopNow = $false; $script:SqlConnStr = $null
Assert-That (-not (Test-StopRequested)) 'with no database to ask, no stop is seen'
$script:StopNow = $true
Assert-That (Test-StopRequested) 'a stop once seen stays seen'
$script:StopNow = $false

# Start-AuditSearch.ps1 keeps the server's values in production.settings.psd1.
$startDir = Join-Path ([System.IO.Path]::GetTempPath()) ('auditsearch-start-' + [guid]::NewGuid().ToString('N'))
[void] (New-Item -ItemType Directory -Path $startDir)
try {
    Copy-Item -LiteralPath (Join-Path $root 'Start-AuditSearch.ps1') -Destination $startDir
    $start = Join-Path $startDir 'Start-AuditSearch.ps1'
    $pwsh = (Get-Process -Id $PID).Path
    & $pwsh -NoProfile -File $start *> $null
    Assert-That ($LASTEXITCODE -eq 1 -and -not (Test-Path (Join-Path $startDir 'production.settings.psd1'))) 'with no settings file and no values, the start script stops and writes nothing'
    & $pwsh -NoProfile -File $start -SqlServer "sql'01" -TrustServerCertificate -TenantId contoso.com -SaveOnly *> $null
    $kept = Import-PowerShellDataFile -LiteralPath (Join-Path $startDir 'production.settings.psd1')
    Assert-That ($LASTEXITCODE -eq 0 -and $kept.SqlServer -eq "sql'01" -and $kept.Database -eq 'PurviewAuditSearch' -and $kept.TrustServerCertificate -eq $true -and $kept.TenantId -eq 'contoso.com') 'given values once, it writes them to production.settings.psd1 (a quote in a name survives)'
    & $pwsh -NoProfile -File $start -Database Other -SaveOnly *> $null
    $kept = Import-PowerShellDataFile -LiteralPath (Join-Path $startDir 'production.settings.psd1')
    Assert-That ($kept.Database -eq 'Other' -and $kept.SqlServer -eq "sql'01" -and $kept.TenantId -eq 'contoso.com') 'a value given later replaces that one and keeps the rest'
    # -Stop and -Status end the load script without 'exit'. Stand-ins for it: one that ends so, and one that fails.
    $load = Join-Path $startDir 'Invoke-AuditSearchLoad.ps1'
    Set-Content -LiteralPath $load -Value 'param($SqlServer, $Database, [switch] $TrustServerCertificate, [switch] $RequestStop, [switch] $Status) Write-Host "asked: stop=$RequestStop status=$Status"'
    foreach ($ask in 'Stop', 'Status') {
        $said = (& $pwsh -NoProfile -File $start "-$ask" *>&1 | Out-String)
        Assert-That ($LASTEXITCODE -eq 0 -and $said -match "asked: .*$ask=True" -and $said -notmatch 'LASTEXITCODE') "-$ask in a new window ends well, with no error after its message"
    }
    $said = (& $pwsh -NoProfile -Command "cmd /c exit 5; & '$start' -Stop; exit `$LASTEXITCODE" *>&1 | Out-String)
    Assert-That ($LASTEXITCODE -eq 0) 'and an earlier command''s failure in the same window is not taken for its own'
    Set-Content -LiteralPath $load -Value 'param($SqlServer, $Database, [switch] $TrustServerCertificate, [switch] $RequestStop, [switch] $Status) exit 1'
    & $pwsh -NoProfile -File $start -Stop *> $null
    Assert-That ($LASTEXITCODE -eq 1) 'a stop that could not be asked for still ends as failed'
}
finally { Remove-Item -LiteralPath $startDir -Recurse -Force -ErrorAction SilentlyContinue }
Assert-That ((Get-FirstWindowSpan -LastHours 24 -LastRecords 4000000) -eq 6) 'a source of 4 million records a day opens with a 6-hour search: 4 searches a day, not 8'
Assert-That ((Get-LoadLane -RecordTypes @('A', 'B') -ExpectedRecords 1900000).Count -eq 0) 'a load of under two million records stays one search a window'
$atCap = [AuditSearch.BackfillEngine].GetMethod('IsAtCapUnreported', [System.Reflection.BindingFlags] 'NonPublic, Static')
function Test-AtCap { param($Approx, $Flag, [long] $Rows, [long] $Cap = 1000000)
    $w = [AuditSearch.AuditWindow]::new(); $w.ApproxRecords = $Approx
    [AuditSearch.AuditWindow].GetField('CapExceeded', [System.Reflection.BindingFlags] 'NonPublic, Instance').SetValue($w, $Flag)
    return [bool] $atCap.Invoke($null, @($w, $Rows, $Cap, [double] 1.0)) }
Assert-That ($null -ne $atCap) 'the engine has the check'
Assert-That (-not (Test-AtCap -Approx 1000000 -Flag $null -Rows 1000000)) 'a search that found 1,000,000 records and downloaded 1,000,000 is whole: not split'
Assert-That (-not (Test-AtCap -Approx 1004000 -Flag $null -Rows 998500)) 'nor one a few thousand either side of a million'
Assert-That (Test-AtCap -Approx $null -Flag $null -Rows 1000000) 'a download at the limit with no count and no flag from the service is still searched again as two'
Assert-That (Test-AtCap -Approx 0 -Flag $null -Rows 990000) 'a count of zero is no count'
Assert-That (Test-AtCap -Approx 1900000 -Flag $null -Rows 1000000) 'one cut off at the limit, of 1.9 million found, is too'
Assert-That (-not (Test-AtCap -Approx $null -Flag $false -Rows 1000000)) 'a search the service says is under its limit is kept'
Assert-That (-not (Test-AtCap -Approx $null -Flag $null -Rows 900000)) 'a download under the limit is kept'
Assert-That ($engineText -match 'if \(IsAtCapUnreported\(w, st\.Rows, cap, usual\) && w\.Hours > _o\.MinWindowHours \* 2\)') 'the download uses it'

# A download is held against the share of the count the source's downloads usually come to.
$short = [AuditSearch.BackfillEngine].GetMethod('IsShortDownload', [System.Reflection.BindingFlags] 'NonPublic, Static')
$clamp = [AuditSearch.BackfillEngine].GetMethod('ClampRatio', [System.Reflection.BindingFlags] 'NonPublic, Static')
$ratioOf = [AuditSearch.BackfillEngine].GetMethod('RatioOf', [System.Reflection.BindingFlags] 'NonPublic, Static')
function Test-Short { param([long] $Approx, [long] $Rows, [double] $Usual = 1.0)
    $w = [AuditSearch.AuditWindow]::new(); $w.ApproxRecords = $Approx
    return [bool] $short.Invoke($null, @($w, $Rows, $Usual)) }
Assert-That (Test-Short -Approx 126950 -Rows 86566) 'with nothing known of the source, 68% of the count is short'
Assert-That (-not (Test-Short -Approx 126950 -Rows 86566 -Usual 0.7)) 'for a source whose downloads come to 70% of the count, 68% is whole'
Assert-That (-not (Test-Short -Approx 142823 -Rows 105148 -Usual 0.7)) 'and so is 74%'
Assert-That (Test-Short -Approx 126950 -Rows 70000 -Usual 0.7) 'but 55% is short for it too (under 85% of its usual 70%)'
Assert-That (Test-Short -Approx 126950 -Rows 40000 -Usual 0.1) 'a usual share under 40% is not believed: 32% is short whatever the history'
Assert-That (-not (Test-Short -Approx 40000 -Rows 10000 -Usual 0.7)) 'a count under 50,000 is not judged, as before'
Assert-That ([double] $clamp.Invoke($null, @([double] 0)) -eq 1 -and [double] $clamp.Invoke($null, @([double]::NaN)) -eq 1 -and [double] $clamp.Invoke($null, @([double] 1.3)) -eq 1 -and [double] $clamp.Invoke($null, @([double] 0.2)) -eq 0.4) 'a share is kept between 40% and 100%; none is 100%'
Assert-That ([double] $ratioOf.Invoke($null, @([long] 700000, [long] 1000000)) -eq 0.7 -and [double] $ratioOf.Invoke($null, @([long] 100, [long] 200)) -eq 0) 'the share of a load is downloaded over reported, and nothing when too little was reported'
Assert-That ($loaderText -match '\$ratio = Get-ReportedCountRatio -SourceKey \$SourceRow\.SourceKey' -and $loaderText -match '\$o\.ReportedCountRatio\s*=\s*\$ratio') 'the loader tells the engine the share the source''s last load found'
Assert-That ($loaderText -match 'Save-ReportedCountRatio -SourceKey \$SourceRow\.SourceKey -Ratio \$final\.ReportedCountRatio') 'and keeps what this load found'

# A load at the boundary skips the hours that would be past it by the time it merges.
$cutX = [datetime]::new(2026, 11, 19, 22, 40, 0, [DateTimeKind]::Utc); $nowX = [datetime]::new(2026, 12, 19, 22, 40, 0, [DateTimeKind]::Utc)
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 11, 19, 22, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -MaxLoadHours 10 -ExpiryMarginHours 1.6
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 20, 0, 0, 0) -and $r.End -eq [datetime]::new(2026, 11, 20, 10, 0, 0)) "a load at the boundary that takes 1.6 h starts at the hour 1.6 h past it ($($r.Start) to $($r.End))"
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 11, 19, 22, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -MaxLoadHours 10
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 19, 22, 0, 0)) 'with no margin it starts at the boundary''s hour'
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 19, 18, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -ExpiryMarginHours 1.6
$r0 = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 19, 18, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2)
Assert-That ($r.Start -eq $r0.Start -and $r.End -eq $r0.End -and $r.Start -gt $cutX.AddDays(29)) "a source that is up to date is not moved by the margin ($($r.Start))"
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 11, 19, 22, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -MaxLoadHours 10 -ExpiryMarginHours 40
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 20, 10, 0, 0)) 'and the margin is never more than 12 hours'

# A source told to skip ahead starts there, loaded before or not.
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 11, 20, 8, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -MaxLoadHours 10 -NotBeforeUtc ([datetime]::new(2026, 11, 29, 22, 30, 0))
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 29, 22, 0, 0) -and $r.End -eq [datetime]::new(2026, 11, 30, 8, 0, 0)) "a source behind its skip point starts at that hour ($($r.Start) to $($r.End))"
$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -NotBeforeUtc ([datetime]::new(2026, 11, 29, 22, 0, 0))
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 29, 22, 0, 0)) 'so does a source never loaded'
$r = Resolve-LoadRange -BaseEndUtc ([datetime]::new(2026, 12, 10, 8, 0, 0)) -NowUtc $nowX -RetentionCutoffUtc $cutX -LookbackHours 6 -BaseLoadedUtc $nowX.AddHours(-2) -MaxLoadHours 10 -NotBeforeUtc ([datetime]::new(2026, 11, 29, 22, 0, 0))
Assert-That ($r.Start -eq [datetime]::new(2026, 12, 10, 8, 0, 0)) 'and a source whose data is past the skip point is not moved'

# How many cores a query in the database may use.
$t = Format-MaxDop -Database 0 -Server 1 -Cpus 16
Assert-That ($t -match 'use 1 of the server''s 16' -and $t -match 'one core' -and $t -match '-DatabaseMaxDop') "a server at MAXDOP 1 says one core and names the fix ($t)"
$t = Format-MaxDop -Database 8 -Server 1 -Cpus 16
Assert-That ($t -match 'use 8 of' -and $t -match "this database's MAXDOP 8" -and $t -notmatch 'one core') "the database's own MAXDOP wins ($t)"
$t = Format-MaxDop -Database 0 -Server 0 -Cpus 8
Assert-That ($t -match 'use 8 of the server''s 8' -and $t -match 'all of them') "MAXDOP 0 is every core ($t)"
$t = Format-MaxDop -Database 32 -Server 0 -Cpus 8
Assert-That ($t -match 'use 8 of') "never more than the server has ($t)"
$t = Format-MaxDop -Database 0 -Server 1 -Cpus 1
Assert-That ($t -notmatch 'one core') 'a one-core server is not told to raise it'
$t = Format-MaxDop -Database 0 -Server 1 -Cpus 0
Assert-That ($t -match 'up to 1 core' -and $t -match 'one core') "with the cores unknown, MAXDOP 1 still says one core ($t)"

# The fields the engine reads from a record as it downloads: the function's values, or nothing (left to SQL Server).
function Get-Extract([string] $Json) { $d = [System.Text.Json.JsonDocument]::Parse($Json); return [AuditSearch.FieldExtractor]::Extract($d.RootElement) }
$f = Get-Extract '{"Workload":"SharePoint","UserId":"a@contoso.com","ClientIP":"10.0.0.1","ObjectId":"https://c/x","ResultStatus":"Succeeded","SiteUrl":"https://c/sites/a","SourceFileName":"Budget.xlsx","ItemName":"other"}'
Assert-That ($f.Service -eq 'SharePoint' -and $f.UserId -eq 'a@contoso.com' -and $f.ClientIp -eq '10.0.0.1' -and $f.ObjectId -eq 'https://c/x' -and $f.ResultStatus -eq 'Succeeded' -and $f.Location -eq 'https://c/sites/a' -and $f.ItemName -eq 'Budget.xlsx') 'the engine reads the searchable fields of a record, the file name before the item name'
$f = Get-Extract '{"SourceFileName":"","ItemName":"   ","ReportName":"Sales","SiteUrl":null,"WorkSpaceName":"Finance"}'
Assert-That ($f.ItemName -eq 'Sales' -and $f.Location -eq 'Finance' -and $null -eq $f.Service) 'an empty or blank name is passed over for the next one, as SQL Server passes it over'
$f = Get-Extract ('{"Workload":"' + ('w' * 150) + '","ListTitle":"' + ('t' * 500) + '"}')
Assert-That ($f.Service.Length -eq 128 -and $f.ItemName.Length -eq 400) 'a value is cut to the column''s length'
Assert-That ($null -eq (Get-Extract '{"UserId":"a","UserId":"b"}')) 'a field written twice is left to SQL Server'
Assert-That ($null -eq (Get-Extract '{"Workload":5}')) 'a field that is not text is left to SQL Server'
Assert-That ($null -eq (Get-Extract '{"PropertyCollection":[{"Name":"n","Value":"v"}]}')) 'a record with a PropertyCollection is left to SQL Server'
Assert-That ($null -eq (Get-Extract '[{"Workload":"x"}]')) 'a document that is not an object is left to SQL Server'
Assert-That ($null -eq (Get-Extract ('{"UserId":"' + ('u' * 601) + '"}'))) 'text longer than the function''s column is left to SQL Server'
Assert-That ($null -eq (Get-Extract ('{"SourceFileName":"' + [char] 0x00AD + '"}'))) 'a name a collation might read as empty is left to SQL Server'
Assert-That ($null -ne (Get-Extract '{"workload":"lower","Other":{"Workload":"inner"}}') -and $null -eq (Get-Extract '{"workload":"lower"}').Service) 'names are matched exactly, at the top level only'

# The fields the engine counts for the new-field scan.
$walk = [AuditSearch.FieldWalk]::new()
foreach ($j in '{"a":1,"o":{"b":"x","l":[{"c":1},{"c":2,"d":null}]},"t":["p","q"]}', '{"a":2,"":1,"q\"x":2}', '[1]') { $walk.Add([System.Text.Json.JsonDocument]::Parse($j).RootElement) }
$p = @{}; foreach ($x in $walk.Paths()) { $p["$($x.TList)|$($x.Path)|$($x.Kind)"] = $x }
Assert-That ($p['|$."a"|V'].Times -eq 2 -and $p['|$."o"|O'].Times -eq 1 -and $p['|$."o"."b"|V'].El -eq 'o.b') 'the engine counts each value and object by its path'
Assert-That ($p['|$."o"."l"|A'].Times -eq 1 -and $p['$."o"."l"[*]|$."c"|V'].Times -eq 2 -and $p['$."o"."l"[*]|$."c"|V'].TEl -eq 'o.l[]' -and $p['$."t"[*]|$|V'].Times -eq 2) 'a list is a table of its own, its items counted in it'
Assert-That ($p['|$.""|K'].Times -eq 1 -and $p['|$."q"x"|K'].Times -eq 1) 'a name a JSON path cannot hold is counted as that'
$walk = [AuditSearch.FieldWalk]::new(); $walk.Add([System.Text.Json.JsonDocument]::Parse('{"' + [char] 0x4E2D + '":1}').RootElement)
Assert-That ($walk.Declined -and $null -eq $walk.Paths()) 'a name SQL Server''s collation might read differently stops the count: the procedure scans that window itself'
$deep = [System.Text.Json.JsonDocument]::Parse(('{"d":' * 20) + '1' + ('}' * 20)).RootElement
$walk = [AuditSearch.FieldWalk]::new(); $walk.Add($deep)
Assert-That (@($walk.Paths() | Where-Object Kind -eq 'D').Count -eq 1 -and @($walk.Paths() | Where-Object Kind -eq 'O').Count -eq 15) 'an object past the depth limit is counted and not followed'

# When landed windows are merged during the download.
Assert-That (-not (Test-WindowMergeDue -Rows 0 -Windows 0 -WaitedSeconds 900)) 'no window waiting: no round'
Assert-That (Test-WindowMergeDue -Rows 150000 -Windows 1 -WaitedSeconds 2) 'enough records waiting: a round now'
Assert-That (-not (Test-WindowMergeDue -Rows 5000 -Windows 2 -WaitedSeconds 20)) 'a few records, just landed: wait for more'
Assert-That (Test-WindowMergeDue -Rows 5000 -Windows 2 -WaitedSeconds 61) 'a few records waiting a minute: a round'

# The merge's line: the step it is on, in words, and for how long.
$hb = Format-MergeHeartbeat -Elapsed ([timespan]::FromSeconds(95)) -InStep ([timespan]::FromSeconds(80)) -Step 'Merge step 1 of 5: looking for new fields in 1,599,850 downloaded record(s).'
Assert-That ($hb -like 'Merge running for 1m35s | step 1 of 5 (looking for new fields in 1,599,850 downloaded record(s)) for 1m20s*') "the merge's line names its step and how long it has been on it ($hb)"
$hb = Format-MergeHeartbeat -Elapsed ([timespan]::FromSeconds(400)) -InStep ([timespan]::FromSeconds(200)) -Step 'Merge step 5 of 5: making every field of the new records searchable (210 s so far).'
Assert-That ($hb -like '*step 5 of 5 (making every field of the new records searchable) for 3m20s*') "and leaves out the step's own seconds ($hb)"
Assert-That ((Format-MergeHeartbeat -Elapsed ([timespan]::FromSeconds(30)) -InStep ([timespan]::FromSeconds(30)) -Step 'starting') -like '*| starting for 0m30s*') 'before its first step it says starting'
$w = Format-MergeWritten -Step 'Merge step 4 of 5: adding 1,029,024 new record(s) (0 already held; 5 s so far).' -Before @{ Records = 100; Fields = 100; Lists = 7 } -Now @{ Records = 412100; Fields = 100; Lists = 7 } -Adding 1029024
Assert-That ($w -eq '412,000 of 1,029,024 record(s) written so far') "while records are added the heartbeat counts them ($w)"
$w = Format-MergeWritten -Step 'Merge step 5 of 5: making every field of the new records searchable (102 s so far).' -Before @{ Records = 100; Fields = 100; Lists = 7 } -Now @{ Records = 1029124; Fields = 250100; Lists = 3007 } -Adding 1029024
Assert-That ($w -eq '3,000 list row(s), then 250,000 of 1,029,024 record(s) made searchable so far') "and counts the field rows of the last step ($w)"
Assert-That ($null -eq (Format-MergeWritten -Step 'Merge step 5 of 5: x' -Before $null -Now $null)) 'with no counts to read it says nothing'
$dead = [pscustomobject]@{ Number = 1205; Message = 'x'; InnerException = $null }
Assert-That (Test-DeadlockError $dead) 'SQL Server error 1205 is a deadlock the merge is run again after'
Assert-That (Test-DeadlockError ([Exception]::new('Transaction (Process ID 57) was deadlocked on lock | communication buffer resources with another process and has been chosen as the deadlock victim. Rerun the transaction.'))) 'so is its message, whatever carries it'
Assert-That (Test-DeadlockError ([Exception]::new('wrapped', [Exception]::new('... has been chosen as the deadlock victim. Rerun the transaction.')))) 'and a deadlock that is the cause of another error'
Assert-That (-not (Test-DeadlockError ([Exception]::new('Merge refused: the load was merged by another run meanwhile.')))) 'another error is not, and is thrown at once'
Assert-That (-not (Test-DeadlockError ([pscustomobject]@{ Number = 1222; Message = 'Lock request time out period exceeded.'; InnerException = $null }))) 'nor is a lock timeout'
Assert-That (-not (Test-DeadlockError $null)) 'nor is no error'
$mergeFn = (Get-Command Invoke-MergeWithProgress).Definition
Assert-That ($mergeFn -match 'Test-DeadlockError' -and $mergeFn -match 'MaxAttempts' -and $mergeFn -match 'Start-Sleep') 'the merge is run again after a deadlock, a limited number of times, after a wait'
Assert-That ($mergeFn -match 'Enter-SerialMerge' -and $mergeFn -match 'finally \{ if \(\$serial\) \{ Restore-DatabaseMaxDop \} \}') 'on one core, and the database gets its MAXDOP back however the merge ends'
$serialFn = (Get-Command Enter-SerialMerge).Definition
Assert-That ($serialFn.IndexOf('MaxDopToRestore') -ge 0 -and $serialFn.IndexOf('MaxDopToRestore') -lt $serialFn.IndexOf('SET MAXDOP = 1')) 'the value to put back is noted before MAXDOP is changed'
Assert-That ((Get-Command Invoke-Main).Definition -match 'Initialize-AuditSearchDatabase\s+Restore-DatabaseMaxDop') 'and every run starts by putting back what a killed run left'
Assert-That ((Get-Content -Raw (Join-Path $root 'sql/Create-AuditSearchLoadProcedure.sql')) -match 'SET DEADLOCK_PRIORITY HIGH;') 'the merge asks SQL Server to stop the other side of a deadlock first'
$sourceReads = @(Select-String -Path (Join-Path $root 'Invoke-AuditSearchLoad.ps1') -Pattern 'SELECT SourceKey, .* FROM audit\.Source\b')
Assert-That ($sourceReads.Count -ge 2 -and @($sourceReads | Where-Object { $_.Line -notmatch 'SkipToUtc' }).Count -eq 0) 'every read of the sources by the loader reads where a source skips to (a run with a load left unfinished failed without it)'
$hb = Format-MergeHeartbeat -Elapsed ([timespan]::FromSeconds(400)) -InStep ([timespan]::FromSeconds(200)) -Step 'Merge step 5 of 5: making every field of the new records searchable (210 s so far).' -Written $w
Assert-That ($hb -like '*| step 5 of 5 *| 3,000 list row(s), then 250,000 of 1,029,024 record(s) made searchable so far' -and $hb -notlike '*prints its counts*') "the counts take the place of the heartbeat's last part ($hb)"
Assert-That ((Format-MergeHeartbeat -Elapsed ([timespan]::FromSeconds(30)) -InStep ([timespan]::FromSeconds(10)) -Step 'Merge waiting: another merge holds the lock') -like '*| waiting for another merge for 0m10s*') 'and says when it waits for another merge'


$st = [pscustomobject]@{ HoursLoaded = 30; HoursTotal = 120; QueriesInFlight = 2; OldestSearchSubmittedUtc = $nowUtc.AddMinutes(-42); CursorUtc = $nowUtc.AddHours(-10); RangeStartUtc = $nowUtc.AddHours(-40)
         RowsExpected = 900000; RowsWritten = 300000; SearchesDone = 3; ReadyToDownload = 1; Downloading = 2; DownloadStreams = 8; SubmissionsLast24h = 14; PageThrottles = 0; SubmitThrottles = 0
         PausedUntilUtc = [datetime]::MinValue; SubmitBlockedUntilUtc = [datetime]::MinValue; Lanes = 3 }
$line = Format-LoadProgress -EngineStatus $st -NowUtc $nowUtc -RecentRate 1500 -FirstRowUtc $nowUtc.AddSeconds(-200) -Label 'SharePoint:'
$resumed = $st.PSObject.Copy(); $resumed | Add-Member -NotePropertyName RowsLoadedBefore -NotePropertyValue ([long] 450000)
$lineResumed = Format-LoadProgress -EngineStatus $resumed -NowUtc $nowUtc -RecentRate 1500 -FirstRowUtc $nowUtc.AddSeconds(-200) -Label 'SharePoint:'
Assert-That ($lineResumed -like '*750,000 of ~900,000 records found so far written (1,500/s now), ~1m40s*') "a resumed load counts what it had downloaded before as written, and times only what is left ($lineResumed)"
$expectedRows = [AuditSearch.BackfillEngine].GetMethod('ExpectedRows', [System.Reflection.BindingFlags] 'NonPublic, Static')
function Get-ExpectedRow { param([string] $Status, $Approx, $Loaded, [double] $Usual = 1.0)
    $w = [AuditSearch.AuditWindow]::new(); $w.Status = $Status
    if ($null -ne $Approx) { $w.ApproxRecords = [long] $Approx }; if ($null -ne $Loaded) { $w.RowsLoaded = [long] $Loaded }
    return [long] $expectedRows.Invoke($null, @($w, $Usual)) }
Assert-That ((Get-ExpectedRow -Status Loaded -Approx 342060 -Loaded 272150 -Usual 0.7) -eq 272150) 'a search that is loaded counts what it brought, not what Microsoft said it would'
Assert-That ((Get-ExpectedRow -Status Ready -Approx 1000000 -Usual 0.7) -eq 700000) 'one still to download counts the share of its count that the source usually brings'
Assert-That ((Get-ExpectedRow -Status Downloading -Approx 1000000) -eq 1000000 -and (Get-ExpectedRow -Status Submitted -Approx 1000000) -eq 0 -and (Get-ExpectedRow -Status Split -Approx 1000000 -Loaded 5) -eq 0) 'with nothing known the count stands; a search not answered yet, or split, counts nothing'
Assert-That ($line -like 'SharePoint: 25% of the range loaded | Purview is running 2 search(es), the longest for 42*') "the progress line leads with what is done and what Purview is still doing ($line)"
Assert-That ($line -like '*30 h not searched yet in the record type furthest behind (of 3 searched each on its own)*' -and $line -like '*300,000 of ~900,000 records found so far written (1,500/s now), ~6m*') 'and says what is left and how long the download of it takes'


Assert-That ((Get-FirstWindowSpan -LastHours $null -LastRecords $null) -eq 2) 'with no history the first search covers 2 hours, to measure the source before the rest are sized'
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
exit 0   # said outright: a check above ends a child with 1 on purpose, and CI would take that for this script's result
