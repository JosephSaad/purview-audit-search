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
      J. A download is held against the share of Microsoft's count that its own hours of the day come to.
      K. The newest two searches sent first, the rest of the range planned from what they find.
         With one that hangs, the rest is sent all the same.
      L. More searches than streams: the streams go to the searches furthest along, which land one after another.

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
Write-Host "`nJ. The share of Microsoft's count by hour of the day" -ForegroundColor Cyan
$sh = [AuditSearch.BackfillEngine]::HourShares($start.AddHours(22.5), $start.AddHours(25))
Assert-That ([math]::Abs($sh[22] - 0.2) -lt 1e-9 -and [math]::Abs($sh[23] - 0.4) -lt 1e-9 -and [math]::Abs($sh[0] - 0.4) -lt 1e-9 -and [math]::Abs(($sh | Measure-Object -Sum).Sum - 1) -lt 1e-9) 'a search from 22:30 to 01:00 is 20% hour 22 and 40% each of hours 23 and 0'
$quietHours = 18..23
$kr = [long[]]::new(24); $kw = [long[]]::new(24)
for ($h = 0; $h -lt 24; $h++) { $kr[$h] = 2000000; $kw[$h] = if ($h -in $quietHours) { 2000000 } else { 1250000 } }
$u = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(18), $start.AddHours(24), 0.63, $kr, $kw, $null, $null)
Assert-That ([math]::Abs($u - 0.926) -lt 0.001) "quiet hours kept at 100% of their count, in a source at 63%: a search of those hours is held against 93% ($u)"
$u = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(8), $start.AddHours(12), 0.80, $kr, $kw, $null, $null)
Assert-That ([math]::Abs($u - 0.66) -lt 0.001) "busy hours kept at 62.5%, in a source whose one share has drifted to 80%: held against 66% ($u)"
$u = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(8), $start.AddHours(12), 0.63, $null, $null, $null, $null)
Assert-That ($u -eq 0.63) 'nothing kept by hour: the source''s one share stands'
$few = [long[]]::new(24); $fewRows = [long[]]::new(24); $few[9] = 20000; $fewRows[9] = 20000
$u = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(9), $start.AddHours(10), 0.63, $few, $fewRows, $null, $null)
Assert-That ($u -lt 0.65) "an hour with 20,000 records counted moves little from the source's share ($u)"
$u = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(9), $start.AddHours(10), 0.63, $few, [long[]]::new(24), $null, $null)
Assert-That ($u -gt 0.60) "even when none of them was downloaded ($u)"

# Quiet hours (18 to 24) report their true count; the other hours report 1.6 times it. The first search, of quiet
# hours, stops at 70% of its records.
$inflate = @(for ($h = 0; $h -lt 24; $h++) { if ($h -in $quietHours) { 1.0 } else { 1.6 } })
$hourMock = @{ days = 1; first_day_count = 300000; last_day_count = 300000; cap = 1000000; fail_first_query_covering = '2020-01-01T00:00:00Z'
               inflate_by_hour = $inflate; short_first_query_covering = '2026-08-01T20:00:00Z'; short_keep = 0.7 }
$hourOverrides = @{ InitialWindowHours = 6; TargetRecordsPerWindow = 80000; AssumedRecordCap = 1000000; MinWindowHours = 0.5 }
foreach ($byHour in $true, $false) {
    $mock = Start-MockGraph $hourMock
    try {
        $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(1) -Overrides $hourOverrides
        $o.Services = [string[]] @('SharePoint')
        $o.ReportedCountRatio = 0.63
        if ($byHour) { $o.HourCountReported = $kr; $o.HourCountRows = $kw }
        $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
        $log = [System.Collections.Generic.List[string]]::new()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
        $splits = @($store.Snapshot() | Where-Object { $_.Status -eq 'Split' -and $_.LastError -like 'fewer records downloaded*' })
        if ($byHour) {
            [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(1) -Label 'J, by hour')
            Assert-That ($splits.Count -eq 1 -and $splits[0].StartUtc -eq $start.AddHours(18)) "held against its own hours, the quiet search that stopped at 70% is searched again, and no busy one at 62.5% is ($($splits.Count) searched again)"
            $hr = $run.Status.HourCountReported; $hw = $run.Status.HourCountRows
            Assert-That ($hr[20] -gt 0 -and [math]::Abs($hw[20] / $hr[20] - 1) -lt 0.2 -and $hr[10] -gt 0 -and [math]::Abs($hw[10] / $hr[10] - 0.625) -lt 0.02) "the status gives what the load counted by hour: hour 10 at $([math]::Round(100 * $hw[10] / [math]::Max(1, $hr[10])))%, hour 20 near all"
        }
        else {
            $got = [System.Collections.Generic.HashSet[string]]::new(); foreach ($r in $sink.Rows) { [void] $got.Add($r.RecordId) }
            $want = (Get-ExpectedId $mock).Count
            Assert-That ($splits.Count -eq 0 -and $got.Count -lt $want) "held against the source's one share of 63%, the same search passes and its records are missed ($($want - $got.Count) of $want): what the hours are kept for"
        }
    }
    finally { Stop-MockGraph $mock }
}

# Every hour reports 1.6 times its records; the source's one share has drifted up to 80%.
$busyMock = @{ days = 1; first_day_count = 300000; last_day_count = 300000; cap = 1000000; fail_first_query_covering = '2020-01-01T00:00:00Z'; inflate_by_hour = @(1..24 | ForEach-Object { 1.6 }) }
$busyKept = [long[]]::new(24); for ($h = 0; $h -lt 24; $h++) { $busyKept[$h] = 1250000 }
foreach ($byHour in $true, $false) {
    $mock = Start-MockGraph $busyMock
    try {
        $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(1) -Overrides $hourOverrides
        $o.Services = [string[]] @('SharePoint')
        $o.ReportedCountRatio = 0.80
        if ($byHour) { $o.HourCountReported = $kr; $o.HourCountRows = $busyKept }
        $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
        $log = [System.Collections.Generic.List[string]]::new()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
        [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(1) -Label "J, busy hours$(if ($byHour) { ', by hour' })")
        $splits = @($store.Snapshot() | Where-Object Status -eq 'Split')
        $n = @((Get-MockStatistic $mock).filters).Count
        if ($byHour) { Assert-That ($splits.Count -eq 0) "busy hours at 62.5%, held against their own share: nothing is searched twice ($n searches)"; $withHours = $n }
        else { Assert-That ($splits.Count -ge 1 -and $n -gt $withHours) "the same load held against the one share of 80% searches hours twice ($($splits.Count) time(s), $n searches against $withHours)" }
    }
    finally { Stop-MockGraph $mock }
}

# A search over quiet and busy hours. The quiet ones are kept at all of their count, the busy ones at 62.5%, and nearly
# all of its records lie in the busy ones: here every record is counted 1.6 times, as if all of them did.
$long = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(12), $start.AddHours(24), 0.63, $kr, $kw, $null, $null)
Assert-That ($long -eq 0.63) "a search of 12 hours, 6 quiet and 6 busy, is held to the source's 63%, not to the 78% its hours come to by the clock ($long)"
$long = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(12), $start.AddHours(24), 0.45, $kr, $kw, $null, $null)
Assert-That ([math]::Abs($long - 0.59) -lt 0.001) "but never to less than the lowest of its own hours ($long, for a source at 45%)"
$long = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(18), $start.AddHours(24), 0.63, $kr, $kw, $null, $null)
Assert-That ($long -gt 0.92) 'and a long search of quiet hours only is still held to theirs'
$short4 = [AuditSearch.BackfillEngine]::UsualShareOf($start.AddHours(16), $start.AddHours(20), 0.63, $kr, $kw, $null, $null)
Assert-That ([math]::Abs($short4 - 0.776) -lt 0.002) "a search of 4 hours is held to its hours by the clock, as before ($short4)"
$mock = Start-MockGraph $busyMock
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(1) -Overrides @{ InitialWindowHours = 12; TargetRecordsPerWindow = 240000; AssumedRecordCap = 1000000; MinWindowHours = 0.5 }
    $o.Services = [string[]] @('SharePoint')
    $o.ReportedCountRatio = 0.63; $o.HourCountReported = $kr; $o.HourCountRows = $kw
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $start.AddDays(1) -Label 'J, across a change of volume')
    $w = @($store.Snapshot())
    Assert-That (@($w | Where-Object Status -eq 'Split').Count -eq 0 -and @($w | Where-Object { ($_.EndUtc - $_.StartUtc).TotalHours -gt 4 }).Count -ge 1) "a whole download of 12 hours is not searched again ($($w.Count) searches)"
    Assert-That (@($log | Where-Object { $_ -match '\[INFO *\].*Kept: it crosses quiet and busy hours' }).Count -ge 1) 'and the log says it was kept, with both shares'
}
finally { Stop-MockGraph $mock }

# Hours whose kept share has sunk far below the source's own: a download of 60% passes by them. It is kept, and said.
$sunk = [long[]]::new(24); for ($h = 0; $h -lt 24; $h++) { $sunk[$h] = 800000 }
$mock = Start-MockGraph (@{ days = 1; first_day_count = 300000; last_day_count = 300000; cap = 1000000; fail_first_query_covering = '2020-01-01T00:00:00Z'
                            short_first_query_covering = '2026-08-01T20:00:00Z'; short_keep = 0.6 })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(1) -Overrides $hourOverrides
    $o.Services = [string[]] @('SharePoint')
    $o.ReportedCountRatio = 0.95; $o.HourCountReported = $kr; $o.HourCountRows = $sunk
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    $said = @($log | Where-Object { $_ -match '\[WARN *\].*\(60%\)\. Kept, as searches of these hours usually come to \d+% of their count; the source as a whole comes to 9\d%' })
    Assert-That ($said.Count -eq 1) "a download under the source's own bar that passes by its hours' is a warning in the log, once ($($said.Count))"
    Assert-That (@($store.Snapshot() | Where-Object { $_.Status -eq 'Loaded' -and $_.LastError -match 'records reported, [\d,]+ downloaded' }).Count -eq 1) 'and its row keeps both numbers'
}
finally { Stop-MockGraph $mock }

# A search Microsoft marked failed that served a third of its records. The load is run again over the same windows, as
# when it is resumed: neither run takes that third for what those hours usually come to.
$mock = Start-MockGraph (@{ days = 1; first_day_count = 300000; last_day_count = 300000; cap = 1000000; fail_first_query_covering = '2026-08-01T20:00:00Z'; failed_with_records = $true
                            short_first_query_covering = '2026-08-01T20:00:00Z'; short_keep = 0.33 })
try {
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    foreach ($pass in 'the load', 'the load resumed') {
        $o = New-EngineOption -Mock $mock -Start $start -End $start.AddDays(1) -Overrides $hourOverrides
        $o.Services = [string[]] @('SharePoint')
        $o.ReportedCountRatio = 1.0
        $log = [System.Collections.Generic.List[string]]::new()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
        $noted = @($store.Snapshot() | Where-Object { $_.Status -eq 'Loaded' -and $_.LastError -like 'loaded from a search Microsoft marked failed*' })
        Assert-That ($noted.Count -eq 1 -and $noted[0].RowsLoaded -lt 0.4 * $noted[0].ApproxRecords) "${pass}: one window holds a third of its records, from a search marked failed"
        Assert-That ($run.Status.HourCountReported[20] -eq 0 -and $run.Status.HourCountReported[10] -gt 0) "${pass}: its hours learned nothing from it, the others did"
        Assert-That ($run.Status.ReportedCountRatio -gt 0.99) "${pass}: nor did the source's own share ($($run.Status.ReportedCountRatio))"
    }
}
finally { Stop-MockGraph $mock }

# ---------------------------------------------------------------------------
Write-Host "`nK. The newest two searches first, the rest planned from their counts" -ForegroundColor Cyan
# The source's recent loads say 700 records an hour; these days hold 1,250. Planned from the recent loads, every
# search sent at once is over the record limit and is searched again as halves.
$probeMock = @{ days = 6; first_day_count = 30000; last_day_count = 30000; cap = 20000; fail_first_query_covering = '2020-01-01T00:00:00Z' }
$searches = @{}; $over = @{}
foreach ($probes in 2, 0) {
    $mock = Start-MockGraph $probeMock
    try {
        $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides @{ TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000; SeedRecordsPerHour = 700; ReportedCountRatio = 1.0; ProbeSearches = $probes }
        $o.Services = [string[]] @('SharePoint')
        $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
        $log = [System.Collections.Generic.List[string]]::new()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
        [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label "K, $probes first")
        $searches[$probes] = @((Get-MockStatistic $mock).filters).Count
        $over[$probes] = @($store.Snapshot() | Where-Object Status -eq 'Split').Count
        if ($probes -gt 0) {
            Assert-That ($run.Status.ProbeSearches -eq 2 -and @($log | Where-Object { $_ -like '*searches sent first found*' }).Count -eq 1) 'two searches went first, and the log says what they found'
            $first = @($store.Snapshot() | Sort-Object WindowId | Select-Object -First 2)
            Assert-That ($first[0].EndUtc -eq $end -and $first[1].EndUtc -eq $first[0].StartUtc) 'they are the newest hours of the range'
        }
        else { Assert-That ($run.Status.ProbeSearches -eq 0) 'without the option no search goes first' }
    }
    finally { Stop-MockGraph $mock }
}
Assert-That ($over[2] -le 2 -and $over[0] -ge 5) "only the two sent first were over the record limit ($($over[2])); planned all at once, $($over[0]) were"
Assert-That ($searches[2] -lt $searches[0]) "and the load took fewer searches ($($searches[2]) against $($searches[0]))"

# The newest hours can be quiet ones: the rest is never planned for less than the source's recent loads say.
$mock = Start-MockGraph (@{ days = 6; first_day_count = 3000; last_day_count = 3000; cap = 20000; fail_first_query_covering = '2020-01-01T00:00:00Z' })
try {
    $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides @{ TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000; SeedRecordsPerHour = 700; ReportedCountRatio = 1.0; ProbeSearches = 2 }
    $o.Services = [string[]] @('SharePoint')
    $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
    $log = [System.Collections.Generic.List[string]]::new()
    $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log
    $third = @($store.Snapshot() | Sort-Object WindowId)[2]
    Assert-That ([math]::Abs(($third.EndUtc - $third.StartUtc).TotalHours - 12000 / 700) -lt 0.6) "two quiet searches first: the third is still sized from the recent loads ($([math]::Round(($third.EndUtc - $third.StartUtc).TotalHours, 1)) h)"
}
finally { Stop-MockGraph $mock }

# Searches that are not answered: the rest of the range waits for them so long and no longer.
$mock = Start-MockGraph (@{ days = 6; first_day_count = 30000; last_day_count = 30000; cap = 20000; fail_first_query_covering = '2020-01-01T00:00:00Z'; polls_to_succeed = 8 })
try {
    $sentWhileWaiting = @{}
    foreach ($minutes in 0.03, 0) {
        $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides @{ TargetRecordsPerWindow = 12000; AssumedRecordCap = 20000; SeedRecordsPerHour = 1250; ReportedCountRatio = 1.0; ProbeSearches = 2; ProbeWaitMinutes = $minutes }
        $o.Services = [string[]] @('SharePoint')
        $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
        $log = [System.Collections.Generic.List[string]]::new()
        $most = @{ N = 0 }
        $tick = { $s = @($store.Snapshot()); if (@($s | Where-Object { $_.Status -notin 'Pending', 'Submitted' }).Count -eq 0) { $most.N = [math]::Max($most.N, @($s | Where-Object Status -eq 'Submitted').Count) } }.GetNewClosure()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log -OnTick $tick
        [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label "K, unanswered, wait of $minutes min")
        $sentWhileWaiting[$minutes] = $most.N
        $released = @($log | Where-Object { $_ -like '*of the searches sent first still running after*' }).Count
        Assert-That ($released -eq $(if ($minutes -gt 0) { 1 } else { 0 })) $(if ($minutes -gt 0) { 'the log says, once, that the rest is not kept waiting' } else { 'with no limit set it waits as long as it takes' })
    }
    Assert-That ($sentWhileWaiting[0.03] -gt 2 -and $sentWhileWaiting[0] -eq 2) "past the limit the rest was sent before the first two were answered ($($sentWhileWaiting[0.03]) running); with no limit only the two were ($($sentWhileWaiting[0]))"
}
finally { Stop-MockGraph $mock }
Assert-That ([AuditSearch.EngineOptions]::new().ProbeWaitMinutes -eq 60) 'the limit is an hour unless given'

$favorList = $true, $false
# ---------------------------------------------------------------------------
Write-Host "`nL. More searches than streams: the streams go to the searches furthest along" -ForegroundColor Cyan
# Six searches of one size and two streams. Shared evenly, every search lands at the end together and nothing can be
# merged before then; given to the two furthest along, they land two at a time, in the same time over all.
$landMock = @{ days = 6; first_day_count = 20000; last_day_count = 20000; cap = 50000; fail_first_query_covering = '2020-01-01T00:00:00Z'; page_latency_ms = 200 }
$land = @{}
# Times on a busy machine vary: the pair is run up to three times and has to show it once. Every run has to be complete.
for ($round = 1; $round -le 3; $round++) {
foreach ($favor in $favorList) {
    $mock = Start-MockGraph $landMock
    try {
        $o = New-EngineOption -Mock $mock -Start $start -End $end -Overrides @{ TargetRecordsPerWindow = 20000; AssumedRecordCap = 50000; SeedRecordsPerHour = 20000 / 24; ReportedCountRatio = 1.0
            InitialDownloadStreams = 2; MaxDownloadStreams = 8; IncreaseAfterCleanPages = 1000000; FavorFurthestDownloads = $favor }
        $o.Services = [string[]] @('SharePoint')
        $store = [AuditSearch.Tests.MemoryWindowStore]::new(); $sink = [AuditSearch.Tests.MemorySink]::new()
        $log = [System.Collections.Generic.List[string]]::new()
        $clock = [System.Diagnostics.Stopwatch]::new()
        $seen = [System.Collections.Generic.List[object]]::new()
        $tick = {
            $snap = @($store.Snapshot())
            if (-not $clock.IsRunning) { if (@($snap | Where-Object Status -eq 'Downloading').Count -gt 0) { $clock.Start() } else { return } }
            $seen.Add([pscustomobject]@{ At = $clock.Elapsed.TotalSeconds; Loaded = @($snap | Where-Object Status -eq 'Loaded').Count })
        }.GetNewClosure()
        $run = Invoke-EngineRun -Mock $mock -Options $o -Store $store -Sink $sink -Log $log -OnTick $tick
        [void] (Test-FinalSet -Store $store -Sink $sink -ExpectedIds (Get-ExpectedId $mock) -Start $start -End $end -Label "L, $(if ($favor) { 'furthest first' } else { 'evenly' })")
        $total = $clock.Elapsed.TotalSeconds
        $firstAt = ($seen | Where-Object Loaded -ge 1 | Select-Object -First 1).At
        $half = @($seen | Where-Object { $_.At -le $total * 0.6 } | Select-Object -Last 1)
        $mean = 0.0; $prevN = 0
        foreach ($p in $seen) { if ($p.Loaded -gt $prevN) { $mean += ($p.Loaded - $prevN) * $p.At; $prevN = $p.Loaded } }
        $land[$favor] = [pscustomobject]@{ LastAt = ($seen | Where-Object Loaded -ge 6 | Select-Object -First 1).At; Total = $total; FirstAt = $firstAt; MeanAt = $mean / 6; LoadedBy60 = $(if ($half) { $half[0].Loaded } else { 0 }); Windows = @($store.Snapshot() | Where-Object Status -eq 'Loaded').Count }
    }
    finally { Stop-MockGraph $mock }
}
$a = $land[$true]; $e = $land[$false]
if ($a.FirstAt -lt 0.72 * $a.LastAt -and $e.FirstAt / $e.LastAt -ge $a.FirstAt / $a.LastAt + 0.1 -and $a.LastAt -le 1.35 * $e.LastAt) { break }
if ($round -lt 3) { Write-Host "      (times of run ${round}: first at $([math]::Round($a.FirstAt, 1)) of $([math]::Round($a.LastAt, 1)) s, evenly $([math]::Round($e.FirstAt, 1)) of $([math]::Round($e.LastAt, 1)) s; run again)" }
}
Assert-That ($land[$true].Windows -eq 6 -and $land[$false].Windows -eq 6) 'both loads took six searches'
Assert-That ($land[$true].FirstAt -lt 0.72 * $land[$true].LastAt) ("furthest first: the first search landed {0:N0}% of the way to the last ({1:N1} s of {2:N1} s), and can be merged from then" -f (100 * $land[$true].FirstAt / $land[$true].LastAt), $land[$true].FirstAt, $land[$true].LastAt)
Assert-That ($land[$false].FirstAt / $land[$false].LastAt -ge $land[$true].FirstAt / $land[$true].LastAt + 0.1) ("shared evenly: {0:N0}% of the way ({1:N1} s of {2:N1} s), with little time left to merge in" -f (100 * $land[$false].FirstAt / $land[$false].LastAt), $land[$false].FirstAt, $land[$false].LastAt)
Assert-That ($land[$true].LastAt -le 1.35 * $land[$false].LastAt) ("and the last search landed about as soon ({0:N1} s against {1:N1} s; the two differ from run to run by more than they differ from each other)" -f $land[$true].LastAt, $land[$false].LastAt)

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

$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cutFull -LookbackHours 24 -FirstLoadDays 7 -NotBeforeUtc $nowUtc.AddDays(-25)
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 21, 14, 0, 0, [DateTimeKind]::Utc)) 'a start set on the source itself stands in place of FirstLoadDays, further back too'
$r = Resolve-LoadRange -BaseEndUtc $null -NowUtc $nowUtc -RetentionCutoffUtc $cut -LookbackHours 24 -FirstLoadDays 7 -NotBeforeUtc $nowUtc.AddDays(-90)
Assert-That ($r.Start -eq [datetime]::new(2026, 11, 16, 14, 0, 0, [DateTimeKind]::Utc)) 'but never past the retention boundary'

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

# How the installer has statistics refreshed: in the background only where the refresh can wait at low priority.
# In a scope of its own: the installer has functions of the same names as the loader's.
$plan = & { . (Join-Path $root 'Install-AuditSearch.ps1') -SqlServer none -Database none
            @{ Was120 = Get-StatisticsRefreshPlan -Background $true -LowPriority 0; New = Get-StatisticsRefreshPlan -Background $false -LowPriority 0
               Old = Get-StatisticsRefreshPlan -Background $true -LowPriority -1; OldRight = Get-StatisticsRefreshPlan -Background $false -LowPriority -1
               Right = Get-StatisticsRefreshPlan -Background $true -LowPriority 1 } }
Assert-That ($plan.Was120.Sql.Count -eq 1 -and $plan.Was120.Sql[0] -match 'WAIT_AT_LOW_PRIORITY = ON' -and $plan.Was120.Text -match 'low priority') 'a database refreshed in the background, as 1.2.0 left it, gets the low priority'
Assert-That ($plan.New.Sql.Count -eq 2 -and $plan.New.Sql[0] -match 'WAIT_AT_LOW_PRIORITY = ON' -and $plan.New.Sql[1] -match 'STATISTICS_ASYNC ON') 'one that is not gets the low priority first, then the background'
Assert-That ($plan.Old.Sql.Count -eq 1 -and $plan.Old.Sql[0] -match 'STATISTICS_ASYNC OFF' -and $plan.Old.Text -match 'before SQL Server 2022') 'where SQL Server has no low priority, the background refresh is turned off'
Assert-That ($plan.OldRight.Sql.Count -eq 0 -and $plan.Right.Sql.Count -eq 0) 'and a database that is right already is left alone'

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
# The retry itself, with the merge and the database's setting replaced by stand-ins that count.
function Invoke-RetryTrial([int] $Deadlocks, [string] $Then) {
    $n = @{ Merges = 0; Serial = 0; Restored = 0; SerialAt = 0; Error = $null }
    & {
        function Write-Log { param([Parameter(Position = 0)] $Message, $Level) }
        function Write-MergeCoreCount { }
        function Enter-SerialMerge { $n.Serial++; $n.SerialAt = $n.Merges; return $true }
        function Restore-DatabaseMaxDop { $n.Restored++ }
        function Invoke-MergeAttempt {
            param([int] $LoadId, [int] $HeartbeatSeconds, [string] $Sql)
            $n.Merges++
            if ($n.Merges -le $Deadlocks) { return [Exception]::new('Transaction was deadlocked on lock | communication buffer resources and has been chosen as the deadlock victim.') }
            if ($Then) { return [Exception]::new($Then) }
        }
        try { Invoke-MergeWithProgress -RetryWaitSeconds 0 -MaxAttempts 4 } catch { $n.Error = $_.Exception.GetBaseException().Message }
    }
    return $n
}
$n = Invoke-RetryTrial 0
Assert-That ($n.Merges -eq 1 -and $n.Serial -eq 0 -and -not $n.Error) 'a merge that finishes is run once, on every core'
$n = Invoke-RetryTrial 2
Assert-That ($n.Merges -eq 3 -and $n.Serial -eq 1 -and $n.SerialAt -eq 1 -and $n.Restored -eq 1 -and -not $n.Error) "one stopped twice by a deadlock is run a third time, on one core from the second on, and MAXDOP is put back once ($($n.Merges) runs, $($n.Restored) put back)"
$n = Invoke-RetryTrial 9
Assert-That ($n.Merges -eq 4 -and $n.Restored -eq 1 -and $n.Error -match 'deadlock victim') "one that never gets through is given up after four, its error thrown and MAXDOP put back ($($n.Merges) runs)"
$n = Invoke-RetryTrial 0 'Merge refused.'
Assert-That ($n.Merges -eq 1 -and $n.Error -eq 'Merge refused.') 'and any other error is thrown at once'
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

# --- The day's searches shared by need ---
$need = @{ SharePoint = 9000000.0; Copilot = 250000.0; PowerPlatform = 250000.0; CopilotStudio = 250000.0; Fabric = 250000.0 }
Assert-That ([math]::Abs((Get-SourceNeedShare -RecordsPerDay $need -SourceKey 'SharePoint') - 0.55) -lt 1e-9) 'of five sources, the one that brings nine tenths of the records gets 55% of the day''s searches, not 20%'
Assert-That ([math]::Abs((Get-SourceNeedShare -RecordsPerDay $need -SourceKey 'Fabric') - 0.1125) -lt 1e-9) 'a small source keeps over half of an even part: it is never starved'
$sum = 0.0; foreach ($k in $need.Keys) { $sum += Get-SourceNeedShare -RecordsPerDay $need -SourceKey $k }
Assert-That ([math]::Abs($sum - 1) -lt 1e-9) 'the parts add up to the whole'
Assert-That ((Get-SourceNeedShare -RecordsPerDay @{ A = 0.0; B = 0.0 } -SourceKey 'A') -eq 0.5 -and (Get-SourceNeedShare -RecordsPerDay @{ A = 5.0 } -SourceKey 'A') -eq 1.0) 'nothing known of any source, or one source: an even part'
Assert-That ((Get-SourceNeedShare -RecordsPerDay @{ A = 100.0; B = 0.0 } -SourceKey 'B') -eq 0.25) 'a source that brought nothing still gets half an even part'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 11000000 -NewHours 24 -Budget 100 -Sources 5) -eq 1000000 -and (Get-AutoSearchSize -ExpectedRecords 11000000 -NewHours 24 -Budget 100 -Sources 5 -NeedShare 0.55) -eq 920000) 'a busy day of 11 million: 12 searches of 920,000 with its part by need, where an even part gave 10 searches that could not hold it'
Assert-That ((Get-AutoSearchSize -ExpectedRecords 3000000 -NewHours 24 -Budget 180 -Used 0 -Sources 30 -NeedShare 0) -eq 1000000) 'no part given: an even part among the sources, as before'
Assert-That ($loaderText -match 'Get-AutoSearchSize [^\r\n]*-NeedShare \$needShare') 'the load sizes its searches with the source''s part by need'

# --- The newest two searches first ---
Assert-That (Test-ProbeFirst -RangeHours 30 -HoursBehindNow 0.5 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 100000 -OlderRate 300000 -HasOlderLoads $true) 'a day''s load after two quiet weeks, where the weeks before were three times as busy: the newest two searches go first'
Assert-That (Test-ProbeFirst -RangeHours 30 -HoursBehindNow 0.5 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 100000 -OlderRate $null -HasOlderLoads $false) 'and for a source with under 14 days of loads'
Assert-That (-not (Test-ProbeFirst -RangeHours 30 -HoursBehindNow 0.5 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 300000 -OlderRate 310000 -HasOlderLoads $true)) 'an ordinary day, as busy as the weeks before: no search goes first'
Assert-That (-not (Test-ProbeFirst -RangeHours 7 -HoursBehindNow 0.5 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 1 -OlderRate 9 -HasOlderLoads $true)) 'a load of a few hours never waits'
Assert-That (-not (Test-ProbeFirst -RangeHours 48 -HoursBehindNow 0.5 -ExpectedRecords 2000000 -TargetRecords 840000 -RecentRate 1 -OlderRate 9 -HasOlderLoads $true)) 'nor one of under five searches'
Assert-That (-not (Test-ProbeFirst -RangeHours 48 -HoursBehindNow 30 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 1 -OlderRate 9 -HasOlderLoads $true)) 'nor a piece of a long catch-up, which does not reach the present'
Assert-That (-not (Test-ProbeFirst -RangeHours 48 -HoursBehindNow 0.5 -ExpectedRecords 9000000 -TargetRecords 840000 -RecentRate 1 -OlderRate 9 -HasOlderLoads $true -MinHours 0)) 'ProbeFirstHours 0 turns it off'
Assert-That ($loaderText -match '\$o\.ProbeSearches = 2') 'the load asks the engine for two searches first'

# --- Reading back fewer hours, from how late records arrive ---
$day0 = [datetime]::new(2026, 12, 16, 0, 0, 0, [DateTimeKind]::Utc)
$hist = @()
for ($d = 9; $d -ge 1; $d--) { $hist = Update-LateArrival -History $hist -DayUtc $day0.AddDays(-$d) -LateHours 2.4 -SpanHours 6 -Records 1200 }
$textLate = ConvertTo-LateArrivalText -History $hist
$back = ConvertFrom-LateArrivalText $textLate
Assert-That ($back.Count -eq 9 -and $back[0].LateHours -eq 2.4 -and $back[0].SpanHours -eq 6 -and $back[0].Records -eq 1200 -and $textLate.Length -lt 400) "the history is kept as text and read back the same ($($textLate.Length) characters for 9 days)"
Assert-That ((ConvertFrom-LateArrivalText 'x;1:2;9800:1.5:6:10;;9801:-1:6:1').Count -eq 1) 'an entry that does not read is dropped, the rest kept'
$a = Get-AdaptiveLookback -FullHours 6 -History $hist -Enabled $true -NowUtc $day0.AddHours(3)
Assert-That ($a.Hours -eq 6 -and $a.Would -eq 4) 'on, with the furthest late record 2.4 h back: the first load of the day still reads back the full 6 h'
$hist2 = Update-LateArrival -History $hist -DayUtc $day0.AddHours(3) -LateHours 1.2 -SpanHours 6 -Records 300
$a = Get-AdaptiveLookback -FullHours 6 -History $hist2 -Enabled $true -NowUtc $day0.AddHours(9)
Assert-That ($a.Hours -eq 4) "the loads after it that day read back 4 h: 2.4 rounded up, and 1 h of margin ($($a.Hours))"
$a = Get-AdaptiveLookback -FullHours 6 -History $hist2 -Enabled $false -NowUtc $day0.AddHours(9)
Assert-That ($a.Hours -eq 6 -and $a.Would -eq 4) 'off: the full 6 h, and what it would read back is still worked out for the log'
$quiet = @(); for ($d = 9; $d -ge 0; $d--) { $quiet = Update-LateArrival -History $quiet -DayUtc $day0.AddDays(-$d) -LateHours 0 -SpanHours 6 -Records 0 }
Assert-That ((Get-AdaptiveLookback -FullHours 6 -History $quiet -Enabled $true -NowUtc $day0.AddHours(9)).Hours -eq 2) 'no late record in two weeks: never under the floor of 2 h'
Assert-That ((Get-AdaptiveLookback -FullHours 6 -History $quiet -Enabled $true -NowUtc $day0.AddHours(9) -FloorHours 3 -MarginHours 0).Hours -eq 3) 'the floor is a setting'
$edge = Update-LateArrival -History $hist2 -DayUtc $day0.AddHours(4) -LateHours 168 -SpanHours 6 -Records 5
Assert-That ((Get-AdaptiveLookback -FullHours 6 -History $edge -Enabled $true -NowUtc $day0.AddHours(9)).Hours -eq 6) 'a late record in the oldest hour read (kept as 168 h): the full span, for the 14 days it stays in the history'
Assert-That ((Get-AdaptiveLookback -FullHours 6 -History @($hist2 | Select-Object -Last 5) -Enabled $true -NowUtc $day0.AddHours(9)).Hours -eq 6) 'under 7 days measured: the full span'
$short = @(); for ($d = 9; $d -ge 0; $d--) { $short = Update-LateArrival -History $short -DayUtc $day0.AddDays(-$d) -LateHours 1 -SpanHours 3 -Records 10 }
Assert-That ((Get-AdaptiveLookback -FullHours 6 -History $short -Enabled $true -NowUtc $day0.AddHours(9)).Hours -eq 6) 'days that only read back 3 h do not count as measured: the measure rests on full read-backs'
$kept = Update-LateArrival -History $hist -DayUtc $day0.AddDays(30) -LateHours 1 -SpanHours 6 -Records 1
Assert-That ($kept.Count -eq 1) 'days over two weeks old are dropped from the history'
$same = Update-LateArrival -History (Update-LateArrival -History @() -DayUtc $day0 -LateHours 1 -SpanHours 2 -Records 10) -DayUtc $day0.AddHours(5) -LateHours 3 -SpanHours 6 -Records 5
Assert-That ($same.Count -eq 1 -and $same[0].LateHours -eq 3 -and $same[0].SpanHours -eq 6 -and $same[0].Records -eq 15) 'a day keeps its latest arrival, its longest read-back and the sum of its records'
Assert-That ((Test-BusySource -BusyRecordsPerDay 1000000 -LastHours 24 -LastRecords 3000000) -and -not (Test-BusySource -BusyRecordsPerDay 1000000 -LastHours 24 -LastRecords 900000) -and -not (Test-BusySource -LastHours $null -LastRecords $null)) 'only a busy source is fitted: one whose last load averaged BusyRecordsPerDay'
Assert-That ((Get-Command Complete-Load).Definition -match 'Invoke-MergeWithProgress -LoadId \$Load\.LoadId\s+Measure-LateArrival -SourceKey \$SourceRow\.SourceKey -LoadId \$Load\.LoadId') 'every load measures what its read-back added, right after its merge, whether the setting is on or not'

# --- A shortened read-back that may have missed something: the next load starts where the full one would have ---
Assert-That ((Test-ReadBackEdge -LoadStartUtc $day0 -OldestUtc $day0.AddMinutes(20)) -and -not (Test-ReadBackEdge -LoadStartUtc $day0 -OldestUtc $day0.AddMinutes(60)) -and -not (Test-ReadBackEdge -LoadStartUtc $day0 -OldestUtc $null)) 'a late record in the oldest hour read is at the edge, however short the read-back; one after it, or none, is not'
Assert-That ((Test-ReadBackSettled -MarkUtc $day0 -LoadStartUtc $day0 -Edge $true) -and (Test-ReadBackSettled -MarkUtc $day0 -LoadStartUtc $day0.AddHours(3) -Edge $false) -and -not (Test-ReadBackSettled -MarkUtc $day0 -LoadStartUtc $day0.AddHours(3) -Edge $true)) 'the mark goes once a load has read from it, or found nothing at its own edge'
Assert-That ($null -eq (ConvertFrom-ReadBackMark $null) -and $null -eq (ConvertFrom-ReadBackMark ([DBNull]::Value)) -and $null -eq (ConvertFrom-ReadBackMark 'soon') -and (ConvertFrom-ReadBackMark '2026-12-16T02:00:00Z') -eq $day0.AddHours(2) -and (ConvertFrom-ReadBackMark '2026-12-16T02:00:00Z').Kind -eq 'Utc') 'the mark is kept as text and read back as the same UTC time'

function Invoke-ReadBackCase {
    <#
        Three loads in a row of one busy source, by the loader's own New-SourceLoad and Measure-LateArrival over a
        stand-in for the database: a full read-back, a shortened one, and the one after it. LateHours: how far
        before the data's end the oldest late record of the second load lies ($null: none; Fails: not measured).
        Returns where each load started, and whether the mark stood after each.
    #>
    param([Nullable[double]] $LateHours, [switch] $Fails, [int] $Floor = 2, [double] $CutoffDaysBack = 30)
    $db = @{ Setting = @{}; Loads = [System.Collections.Generic.List[object]]::new(); Now = $day0.AddHours(1); Late = $null; Fail = $false; Cutoff = $day0.AddDays(-$CutoffDaysBack) }
    $past = @(); for ($d = 9; $d -ge 1; $d--) { $past = Update-LateArrival -History $past -DayUtc $day0.AddDays(-$d) -LateHours 0 -SpanHours 6 -Records 0 }
    $db.Setting['LateArrival.S'] = ConvertTo-LateArrivalText -History $past
    $db.Loads.Add(@{ Id = 1; Start = $day0.AddHours(-7); End = $day0.AddHours(-1); Started = $day0.AddHours(-1) })
    function Write-Log { param($Message, $Level) }
    function Get-SourceCutoff { param($SourceKey) $db.Cutoff }
    function Get-FirstLoadSetting { 0 }
    function Get-BusySetting { [pscustomobject]@{ Hours = 6; RecordsPerDay = 1000000 } }
    function Get-AdaptiveSetting { [pscustomobject]@{ Enabled = $true; FloorHours = $Floor; MarginHours = 0 } }
    function Get-LoadLane { param($RecordTypes, $ExpectedRecords, $TargetRecords, $Mode, $SpanHours, $Budget) , [string[]] @() }
    function Write-SourceTypeHint { param($SourceRow) }
    function Invoke-Sql {
        param([string] $Sql, [string] $As, [hashtable] $Parameters = @{}, [int] $TimeoutSeconds)
        $t = [System.Data.DataTable]::new()
        $row = { param([System.Collections.Specialized.OrderedDictionary] $v) foreach ($k in $v.Keys) { [void] $t.Columns.Add($k, [object]) }; [void] $t.Rows.Add([object[]] @($v.Values | ForEach-Object { if ($null -eq $_) { [DBNull]::Value } else { $_ } })) }
        $l = $db.Loads[$db.Loads.Count - 1]
        switch -Regex ($Sql) {
            'ORDER BY RangeEndUtc DESC;$'       { & $row ([ordered]@{ RangeStartUtc = $l.Start; RangeEndUtc = $l.End; StartedUtc = $l.Started; MergedUtc = $l.Started; RowsStaged = [long] (300000 * ($l.End - $l.Start).TotalHours) }); return , $t }
            '^INSERT INTO audit\.Load '         { $db.Loads.Add(@{ Id = $db.Loads.Count + 1; Start = $Parameters['@s']; End = $Parameters['@e']; Started = $db.Now }); return $db.Loads.Count }
            '^SELECT Value FROM audit\.Pipe'    { return $db.Setting[$Parameters['@n']] }
            '^MERGE audit\.PipelineSetting'     { $db.Setting[$Parameters['@n']] = $Parameters['@v']; return }
            '^DELETE FROM audit\.PipelineSet'   { $db.Setting.Remove($Parameters['@n']); return }
            'AS HoursBack'                      {
                if ($db.Fail) { throw 'timeout' }
                $base = $db.Loads[$db.Loads.Count - 2].End
                & $row ([ordered]@{ RangeStartUtc = $l.Start; RangeEndUtc = $l.End; BaseUtc = $base; StartedUtc = $l.Started; HoursBack = $(if ($null -ne $db.Late) { [int] [math]::Floor($db.Late) }); Records = $(if ($null -ne $db.Late) { 5L }); Oldest = $(if ($null -ne $db.Late) { $base.AddHours(-$db.Late) }) })
                return , $t
            }
        }
    }
    $src = [pscustomobject]@{ SourceKey = 'S'; Services = 'SharePoint'; RecordTypes = [DBNull]::Value; Operations = [DBNull]::Value; SkipToUtc = [DBNull]::Value }
    $out = foreach ($n in 1..3) {
        $db.Now = $day0.AddHours(1 + 4 * ($n - 1)).AddMinutes(10)
        $db.Late = if ($n -eq 2) { $LateHours } else { $null }; $db.Fail = $n -eq 2 -and $Fails
        $load = New-SourceLoad -SourceRow $src -NowUtc $db.Now
        $stood = $db.Setting['ReadBackFrom.S']
        Measure-LateArrival -SourceKey 'S' -LoadId $load.LoadId
        [pscustomobject]@{ Start = $load.Start; End = $load.End; MarkSet = $stood; MarkAfter = $db.Setting['ReadBackFrom.S'] }
    }
    return , @($out)
}
# The loader takes today's date from the clock, so the case is played on the real one.
$day0 = [datetime]::UtcNow.Date
$case = Invoke-ReadBackCase -LateHours $null
Assert-That ($case[0].Start -eq $case[0].End.AddHours(-8) -and $case[1].Start -eq $case[0].End.AddHours(-2)) "the first load of the day reads back 6 h, the second 2 h (from $($case[1].Start.ToString('HH:mm')), data to $($case[0].End.ToString('HH:mm')))"
Assert-That ($case[1].MarkSet -and -not $case[1].MarkAfter -and $case[2].Start -eq $case[1].End.AddHours(-2)) 'nothing late at its edge: the mark goes, and the third load reads back 2 h again'
$case = Invoke-ReadBackCase -LateHours 1.5
Assert-That ($case[1].MarkAfter -and $case[2].Start -eq $case[0].End.AddHours(-6) -and $case[2].End -gt $case[1].End) "a late record in the oldest hour of the second: the third starts 6 h before where the second's data ended ($($case[2].Start.ToString('dd HH:mm'))), so nothing between is left unread, and still reaches the present"
Assert-That (-not $case[2].MarkAfter) 'and once it has, the mark goes'
$case = Invoke-ReadBackCase -LateHours 0.5 -Floor 1
Assert-That ($case[1].Start -eq $case[0].End.AddHours(-1) -and $case[2].Start -eq $case[0].End.AddHours(-6)) 'the same for a read-back of a single hour, where any late record is at the edge'
$case = Invoke-ReadBackCase -LateHours $null -Fails
Assert-That ($case[1].MarkAfter -and $case[2].Start -eq $case[0].End.AddHours(-6)) 'a shortened read-back that could not be measured is not taken for one that missed nothing'
$case = Invoke-ReadBackCase -LateHours 1.5 -CutoffDaysBack 0
Assert-That ($case[2].Start -ge $day0 -and -not $case[2].MarkAfter) 'never from before the retention boundary, and the mark does not stand for ever because of it'

# --- Why sources did not load, in the run's last error ---
$cert = "Certificate with thumbprint '0123' was not found."
$keys9 = 'SharePoint', 'PowerBI', 'Copilot', 'CopilotStudio', 'PowerPlatform', 'Teams', 'Exchange', 'EntraID', 'OneDrive'
$m = Format-LoadFailure -Failures @($keys9 | ForEach-Object { [pscustomobject]@{ Source = $_; Reason = $cert } })
Assert-That ($m -like 'These sources did not load: SharePoint, *OneDrive. Run the same command again; it resumes.*' -and @($m -split "`n").Count -eq 2 -and $m.Contains($cert)) 'nine sources with one reason: named together, with the reason once'
$m = Format-LoadFailure -Failures @($keys9 | ForEach-Object { [pscustomobject]@{ Source = $_; Reason = "$_ said`r`n" + ('x' * 900) } })
Assert-That (@($keys9 | Where-Object { -not $m.Contains("${_}: $_ said x") }).Count -eq 0 -and $m.Length -lt 1800) "nine reasons: each is there, cut to fit ($($m.Length) characters)"
Assert-That ((Get-Command Invoke-SourceDownload).Definition -match 'if \(-not \$script:StopNow -and \$final\.WindowsFailed -eq 0\) \{\s+Save-ReportedCountRatio') 'the shares of a load that a failed window leaves to be resumed are not kept: the resumed load counts them'
Assert-That ((Get-Command Invoke-SourceDownload).Definition -match 'if \(-not \$resumed -and \$null -ne \$rate') 'a resumed load does not say it sends the newest searches first: it does not'

# --- The share of Microsoft's count by hour, as the settings keep it ---
$hrRep = [long[]]::new(24); $hrRows = [long[]]::new(24)
for ($h = 0; $h -lt 24; $h++) { $hrRep[$h] = 1500000; $hrRows[$h] = if ($h -lt 6) { 1455000 } else { 945000 } }
$m = Merge-HourShare -Kept $null -Reported $hrRep -Rows $hrRows
$hourText = ConvertTo-HourShareText -Reported $m.Reported -Rows $m.Rows
$read = ConvertFrom-HourShareText $hourText
Assert-That ($hourText.Length -le 400 -and $read.Reported[3] -eq 1500000 -and [math]::Abs($read.Rows[3] / $read.Reported[3] - 0.97) -lt 0.001 -and [math]::Abs($read.Rows[12] / $read.Reported[12] - 0.63) -lt 0.001) "24 hours fit one setting ($($hourText.Length) characters) and read back the same: hour 3 at 97%, hour 12 at 63%"
$m2 = Merge-HourShare -Kept $read -Reported $hrRep -Rows $hrRep
Assert-That ($m2.Reported[12] -eq 2000000 -and [math]::Abs($m2.Rows[12] / $m2.Reported[12] - 0.815) -lt 0.001) 'an hour keeps at most 2,000,000 records of count: a new load is added and both numbers brought down together'
$one = [long[]]::new(24); $oneRows = [long[]]::new(24); $one[12] = 60000; $oneRows[12] = 60000
$m3 = Merge-HourShare -Kept $read -Reported $one -Rows $oneRows
Assert-That ([math]::Abs($m3.Rows[12] / $m3.Reported[12] - 0.63) -lt 0.02 -and $m3.Reported[3] -eq 1500000) 'one small search at all of its count moves a kept hour little, and leaves the other hours alone'
Assert-That ($null -eq (ConvertFrom-HourShareText '0.6:100,0.7:100') -and $null -eq (ConvertFrom-HourShareText (($hourText -split ',' | Select-Object -First 23) -join ',') ) -and $null -eq (ConvertFrom-HourShareText ($hourText -replace '^[^,]+', '1.7:100')) -and $null -eq (ConvertFrom-HourShareText '')) 'text that is not 24 shares with their counts is not used'
Assert-That ((Format-HourShare -Kept $read) -match '24 hour\(s\).*63% \(hour \d\d UTC\) to 97% \(hour 0\d UTC\)') 'the log says the lowest and the highest hour'
Assert-That ($loaderText -match '\$hourShare = if \(\$ratio -gt 0\) \{ Get-HourShare' -and $loaderText -match 'Save-HourShare -SourceKey \$SourceRow\.SourceKey -Kept \$hourShare -Reported \$final\.HourCountReported -Rows \$final\.HourCountRows') 'the load gives the engine the kept hours and keeps what it counted, only after a whole download'

# --- A source's own retention ---
Assert-That ((Get-Command New-SourceLoad).Definition -match '\$cutoff = Get-SourceCutoff -SourceKey \$SourceRow\.SourceKey' -and (Get-Command Get-SourceCutoff).Definition -match "IF OBJECT_ID\(N'audit\.SourceRetentionCutoffUtc'\) IS NOT NULL") 'a load starts from the source''s own retention boundary where the database has one, and from the setting''s where it has not'

Write-Host ''
if ($script:Failures.Count -gt 0) { Write-Host "$($script:Failures.Count) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All passed.' -ForegroundColor Green
exit 0   # said outright: a check above ends a child with 1 on purpose, and CI would take that for this script's result
