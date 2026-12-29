<#
    Measure-LoadLog.ps1

    Reads the load's log files (AuditSearchLoad_*.log) and shows, for each load in them, where the time went:
    how long Microsoft took to run the searches, how long the download took, how many rounds were merged during
    the download, and how long each of the merge's five steps took. It only reads the log files. It shows
    numbers and source names only: no account, tenant or search id from the log is printed, so the result can
    be shared.

    Works in PowerShell 7 and Windows PowerShell 5.1. Times are UTC, as in the log.

      .\Measure-LoadLog.ps1                               the 3 newest logs in .\logs
      .\Measure-LoadLog.ps1 -Path D:\AuditSearch\logs -Last 10
      .\Measure-LoadLog.ps1 -Path .\logs\AuditSearchLoad_20261225_012924.log
      .\Measure-LoadLog.ps1 -Searches                     one row for each search, not for each load
      .\Measure-LoadLog.ps1 -Warnings                     the warnings and errors, counted
      .\Measure-LoadLog.ps1 -Last 20 | Export-Csv loads.csv -NoTypeInformation

    Columns for a load:
      Searches, SearchMinAvg, SearchMinMax   how many searches, and how long Microsoft took to run one
      FetchMinAvg                            from "search complete" to "loaded": the download of one search
      DownloadMin, Rows, RowsPerSec          the download as the load reports it
      Throttled                              requests Microsoft asked to slow down
      RoundsMerged                           rounds merged while the download ran
      Step1Min .. Step5Min, MergeMin         the merge after the download, step by step
      Warnings, Errors                       lines of each kind while the load ran
#>
[CmdletBinding()]
param(
    [string] $Path = (Join-Path (Get-Location) 'logs'),
    [ValidateRange(1, 1000)][int] $Last = 3,
    [switch] $Searches,
    [switch] $Warnings
)
$ErrorActionPreference = 'Stop'

function ConvertTo-Minute {
    param($From, $To)
    if ($null -eq $From -or $null -eq $To) { return $null }
    return [math]::Round(($To - $From).TotalMinutes, 1)
}
function ConvertTo-Number { param([string] $Text) return [long] ($Text -replace '[^\d]', '') }

if (-not (Test-Path -LiteralPath $Path)) { throw "Not found: $Path" }
$item = Get-Item -LiteralPath $Path
$files = if ($item.PSIsContainer) {
    @(Get-ChildItem -LiteralPath $Path -Filter 'AuditSearchLoad_*.log' | Sort-Object Name | Select-Object -Last $Last)
} else { @($item) }
if ($files.Count -eq 0) { throw "No AuditSearchLoad_*.log file in $Path" }

$lineRx = [regex] '^(?<t>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)Z \[(?<lvl>\w+)\s*\] (?<m>.*)$'
$loads = New-Object System.Collections.Generic.List[object]
$searchRows = New-Object System.Collections.Generic.List[object]
$notes = @{}

foreach ($file in $files) {
    $cur = $null
    $windows = @{}
    foreach ($line in [System.IO.File]::ReadLines($file.FullName)) {
        $x = $lineRx.Match($line)
        if (-not $x.Success) { continue }
        $t = [datetime]::ParseExact($x.Groups['t'].Value, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
        $lvl = $x.Groups['lvl'].Value
        $m = $x.Groups['m'].Value

        if ($m -match '^(?<s>\w+): new load (?<id>\d+): ' -or $m -match '^Resuming load (?<id>\d+) \((?<s>\w+)\)') {
            $cur = [ordered] @{
                Log = $file.Name; Load = [int] $Matches['id']; Source = $Matches['s']; Resumed = ($m -like 'Resuming*'); StartedUtc = $t
                Searches = 0; SearchMinAvg = $null; SearchMinMax = $null; FetchMinAvg = $null
                DownloadMin = $null; Rows = $null; RowsPerSec = $null; Throttled = $null; RoundsMerged = 0
                Step1Min = $null; Step2Min = $null; Step3Min = $null; Step4Min = $null; Step5Min = $null; MergeMin = $null
                Warnings = 0; Errors = 0
                _download = $null; _steps = @{}; _mergeEnd = $null; _search = (New-Object System.Collections.Generic.List[double]); _fetch = (New-Object System.Collections.Generic.List[double])
            }
            $loads.Add($cur); $windows = @{}
        }
        if ($lvl -like 'WARN*' -or $lvl -eq 'ERROR') {
            # Numbers, ids and quoted values are blanked so that the same warning counts as one, and nothing private is shown.
            $key = $lvl.Trim() + ': ' + (($m -replace '[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}', '<id>' -replace '\S+@\S+', '<account>' -replace '\d[\d,.:]*', '#') -replace '\s+', ' ')
            if ($key.Length -gt 160) { $key = $key.Substring(0, 160) + '...' }
            $notes[$key] = 1 + [int] $notes[$key]
            if ($cur) { if ($lvl -eq 'ERROR') { $cur.Errors++ } else { $cur.Warnings++ } }
        }
        if (-not $cur) { continue }

        if ($m -match '^#(?<w>\d+) (?<r>\S+ \S+->\S+ \S+): submitted') {
            $windows[$Matches['w']] = @{ Range = $Matches['r']; Submitted = $t; Complete = $null }
        }
        elseif ($m -match '^#(?<w>\d+) .*: search complete, ~(?<n>[\d,]+) records') {
            $w = $windows[$Matches['w']]
            if ($w) { $w.Complete = $t; $w.Approx = ConvertTo-Number $Matches['n'] }
        }
        elseif ($m -match '^#(?<w>\d+) .*: loaded (?<n>[\d,]+) rows') {
            $w = $windows[$Matches['w']]
            if ($w -and $w.Complete) {
                $searchMin = ($w.Complete - $w.Submitted).TotalMinutes; $fetchMin = ($t - $w.Complete).TotalMinutes
                $cur._search.Add($searchMin); $cur._fetch.Add($fetchMin)
                $searchRows.Add([pscustomobject] @{ Log = $file.Name; Load = $cur.Load; Source = $cur.Source; Search = [int] $Matches['w']; Range = $w.Range
                    SubmittedUtc = $w.Submitted; SearchMin = [math]::Round($searchMin, 1); FetchMin = [math]::Round($fetchMin, 1)
                    ApproxRecords = $w.Approx; Rows = (ConvertTo-Number $Matches['n']) })
            }
        }
        elseif ($m -match ': download (?:finished in|stopped as asked after) .+?: (?<n>[\d,]+) rows written \((?<r>[\d,]+)/s\), (?<s>[\d,]+) searches, (?<th>[\d,]+) throttled') {
            $cur._download = $t
            $cur.DownloadMin = ConvertTo-Minute $cur.StartedUtc $t
            $cur.Rows = ConvertTo-Number $Matches['n']; $cur.RowsPerSec = ConvertTo-Number $Matches['r']; $cur.Throttled = ConvertTo-Number $Matches['th']
        }
        elseif ($m -like 'SQL: Window merge:*') { $cur.RoundsMerged++ }
        elseif ($m -match '^SQL: Merge step (?<n>[1-5]) of 5') {
            if (-not $cur._steps.ContainsKey($Matches['n'])) { $cur._steps[$Matches['n']] = $t }
        }
        elseif ($m -like 'Merge finished in*' -or $m -match '^SQL: Load \d+ \(\w+\) merged:') {
            if (-not $cur._mergeEnd) { $cur._mergeEnd = $t }
        }
    }
}

foreach ($l in $loads) {
    $l.Searches = $l._search.Count
    if ($l._search.Count -gt 0) {
        $l.SearchMinAvg = [math]::Round(($l._search | Measure-Object -Average).Average, 1)
        $l.SearchMinMax = [math]::Round(($l._search | Measure-Object -Maximum).Maximum, 1)
        $l.FetchMinAvg  = [math]::Round(($l._fetch  | Measure-Object -Average).Average, 1)
    }
    $firstStep = $null
    foreach ($n in 1..5) {
        $from = $l._steps["$n"]
        if (-not $from) { continue }
        if (-not $firstStep) { $firstStep = $from }
        $to = $null
        foreach ($k in ($n + 1)..6) { if ($k -le 5 -and $l._steps["$k"]) { $to = $l._steps["$k"]; break } }
        if (-not $to) { $to = $l._mergeEnd }
        $l["Step${n}Min"] = ConvertTo-Minute $from $to
    }
    $mergeFrom = if ($firstStep) { $firstStep } else { $l._download }
    $l.MergeMin = ConvertTo-Minute $mergeFrom $l._mergeEnd
}

if ($Warnings) {
    $notes.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { [pscustomobject] @{ Times = $_.Value; Line = $_.Key } }
}
elseif ($Searches) { $searchRows }
else {
    foreach ($l in $loads) {
        $o = [ordered] @{}
        foreach ($k in $l.Keys) { if ($k -notlike '_*') { $o[$k] = $l[$k] } }
        [pscustomobject] $o
    }
}
