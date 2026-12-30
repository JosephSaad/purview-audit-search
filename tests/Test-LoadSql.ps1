#Requires -Version 7.2
<#
    The load's own bookkeeping against a real SQL Server and the mock of the audit API: no tenant.

      A. Three loads of one source, the real loader end to end: what each read-back added is measured and kept,
         the share of Microsoft's count is kept by hour, the day's searches are shared by need, and with
         AdaptiveLookback on a load reads back fewer hours.
      B. A source's own retention boundary, on a database that has it and on one that has not.
      C. The run's alerts: sent once to a listener on this machine, not repeated, sent again after the condition
         went and came back; a webhook that is down does not fail anything.
      D. tools\Update-AuditSearchJobServer.ps1 refuses while the run lock is held, and refuses a database that is not
         an audit search database.

    Needs a database with the schema installed, which the test changes freely: give a throwaway one.
        Install-AuditSearch.ps1 -SqlServer localhost -Database AuditSearchLoadTest -TrustServerCertificate
        tests/Test-LoadSql.ps1 -SqlServer localhost -Database AuditSearchLoadTest -TrustServerCertificate

    Exit code 1 when any assertion fails.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [Parameter(Mandatory)] [string] $Database,
    [switch] $TrustServerCertificate,
    # A folder to copy the loads' logs to at the end, for looking into a failure.
    [string] $KeepLogs
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
if ($Database -in 'PurviewAuditSearch', 'master', 'msdb', 'model', 'tempdb') { throw "This test changes and deletes data: give it a throwaway database, not $Database." }

$b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
$b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
$b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearch load test'
$connStr = $b.ConnectionString

function Invoke-TestSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [switch] $Scalar, [switch] $Table)
    $c = [System.Data.SqlClient.SqlConnection]::new($connStr)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 300
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $Parameters[$k]) }
        if ($Scalar) { $v = $cmd.ExecuteScalar(); if ($v -is [DBNull]) { return $null }; return $v }
        if ($Table) { $t = [System.Data.DataTable]::new(); $r = $cmd.ExecuteReader(); try { $t.Load($r) } finally { $r.Dispose() }; return ,$t }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}
function Set-TestSetting {
    param([string] $Name, [AllowNull()][string] $Value)
    Invoke-TestSql -Sql 'DELETE FROM audit.PipelineSetting WHERE Name = @n' -Parameters @{ '@n' = $Name }
    if ($null -ne $Value) { Invoke-TestSql -Sql 'INSERT INTO audit.PipelineSetting (Name, Value) VALUES (@n, @v)' -Parameters @{ '@n' = $Name; '@v' = $Value } }
}
function Get-TestSetting { param([string] $Name) Invoke-TestSql -Scalar -Sql 'SELECT Value FROM audit.PipelineSetting WHERE Name = @n' -Parameters @{ '@n' = $Name } }

$pwsh = (Get-Process -Id $PID).Path
# The loader's own functions, for reading what it keeps. Dot-sourced with this test's own server and database:
# its parameters would otherwise empty the variables of the same names here.
. (Join-Path $root 'Invoke-AuditSearchLoad.ps1') -SqlServer $SqlServer -Database $Database -TrustServerCertificate:$TrustServerCertificate
$script:SqlConnStr = $connStr
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('AuditSearchLoadSql_' + [guid]::NewGuid().ToString('N'))
[void] (New-Item -ItemType Directory -Path $work)
$mock = $null

function Invoke-TestLoad {
    <# One run of the real loader against the mock, for SharePoint. Returns its log text; throws when it fails. #>
    param([string] $Name, [string[]] $More = @())
    $log = Join-Path $work "$Name.log"
    $loadArgs = @('-NoProfile', '-File', (Join-Path $root 'Invoke-AuditSearchLoad.ps1'), '-SqlServer', $SqlServer, '-Database', $Database, '-Source', 'SharePoint',
                  '-GraphBaseUrl', $mock.Base, '-AccessToken', (Get-MockToken $mock), '-LookbackHours', '24', '-InitialWindowHours', '5', '-LogPath', $log) + $More
    if ($TrustServerCertificate) { $loadArgs += '-TrustServerCertificate' }
    $out = & $pwsh @loadArgs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "The load '$Name' exited $LASTEXITCODE.`n$out" }
    return (Get-Content -LiteralPath $log -Raw)
}

try {
    # A clean start: nothing loaded, SharePoint and Power BI on, the settings this test sets gone.
    Invoke-TestSql -Sql @'
DELETE FROM audit.LoadWindow;
DELETE FROM audit.LoadStage;
DELETE FROM audit.LoadExclusion;
DELETE FROM audit.LoadFieldPath;
DELETE FROM audit.LoadFieldScan;
DELETE FROM audit.AuditRecord;
DELETE FROM audit.Load;
DELETE FROM audit.SearchSubmission;
UPDATE audit.Source SET Enabled = CASE WHEN SourceKey IN ('SharePoint', 'PowerBI') THEN 1 ELSE 0 END;
DELETE FROM audit.PipelineSetting WHERE Name LIKE N'Alert%' OR Name LIKE N'LateArrival.%' OR Name LIKE N'ReadBackFrom.%' OR Name LIKE N'ReportedCountRatio%' OR Name IN (N'AdaptiveLookback', N'FirstLoadDays', N'BusyRecordsPerDay', N'BusyLookbackHours', N'StaggerDownloads', N'ProbeFirstHours', N'SearchShareByNeed');
'@
    Set-TestSetting 'FirstLoadDays' '1'
    Set-TestSetting 'BusyRecordsPerDay' '1000'     # so the test's source counts as a busy one
    Set-TestSetting 'BusyLookbackHours' '6'

    # -----------------------------------------------------------------------
    Write-Host "`nA. Three loads of one source against the mock" -ForegroundColor Cyan
    $day = [datetime]::UtcNow.Date
    $mock = Start-MockGraph @{ range_start = $day.AddDays(-3).ToString('yyyy-MM-ddTHH:mm:ssZ'); days = 5; first_day_count = 120000; last_day_count = 120000; cap = 1000000
                               fail_first_query_covering = '2020-01-01T00:00:00Z'; page_503_rate = 0; inflate_by_hour = @(1..24 | ForEach-Object { 1.6 }) }

    $log1 = Invoke-TestLoad -Name 'load1' -More '-TargetRecordsPerWindow', '25000'
    $l1 = (Invoke-TestSql -Table -Sql "SELECT TOP (1) LoadId, RangeStartUtc, RangeEndUtc, RowsAdded, MergedUtc FROM audit.Load WHERE SourceKey = 'SharePoint' ORDER BY LoadId DESC").Rows[0]
    Assert-That ($l1.MergedUtc -isnot [DBNull] -and [long] $l1.RowsAdded -gt 50000) "the first load is merged: $($l1.RowsAdded) records of the last day"
    Assert-That ($null -eq (Get-TestSetting 'LateArrival.SharePoint')) 'a first load has no read-back to measure'
    $hours = [string] (Get-TestSetting 'ReportedCountRatioByHour.SharePoint')
    $kept = ConvertFrom-HourShareText $hours
    $withCount = @(0..23 | Where-Object { $kept.Reported[$_] -ge 5000 })
    $shares = @($withCount | ForEach-Object { $kept.Rows[$_] / $kept.Reported[$_] })
    Assert-That ($null -ne $kept -and $withCount.Count -ge 12 -and @($shares | Where-Object { $_ -lt 0.6 -or $_ -gt 0.66 }).Count -eq 0) "the share of Microsoft's count is kept by hour of the day: $($withCount.Count) hours, each near the 62.5% the mock serves"
    $ratio1 = [double] (Get-TestSetting 'ReportedCountRatio.SharePoint')
    Assert-That ([math]::Abs($ratio1 - 0.625) -lt 0.03) "beside the source's one share ($ratio1)"

    # Make the second load find late records: the first load is made to end 3 hours earlier than it did (and to
    # have run then, so the whole lookback is read), with its records of those hours gone, and so are its records
    # of the half hour that ends 2 hours before that.
    $end1 = [datetime] $l1.RangeEndUtc
    $countRange = "SELECT COUNT_BIG(*) FROM audit.AuditRecord WHERE SourceKey = 'SharePoint' AND CreatedUtc >= @s AND CreatedUtc < @e"
    $whole = [long] (Invoke-TestSql -Scalar -Sql $countRange -Parameters @{ '@s' = [datetime] $l1.RangeStartUtc; '@e' = $end1 })
    $base = $end1.AddHours(-3)
    $late = Invoke-TestSql -Scalar -Parameters @{ '@id' = [int] $l1.LoadId; '@b' = $base } -Sql @'
UPDATE audit.Load SET RangeEndUtc = @b, StartedUtc = @b WHERE LoadId = @id;
DELETE FROM audit.AuditRecord WHERE CreatedUtc >= @b;
DELETE FROM audit.AuditRecord WHERE CreatedUtc >= DATEADD(MINUTE, -150, @b) AND CreatedUtc < DATEADD(MINUTE, -120, @b);
SELECT @@ROWCOUNT;
'@
    Assert-That ($late -gt 1000) "set up: $late records of the half hour from 2.5 to 2 hours before the data's end are missing, as if they had arrived late"
    # Eight earlier days of history, each a full read-back that found its furthest late record 1.2 h back.
    $hist = @(); for ($d = 8; $d -ge 1; $d--) { $hist = Update-LateArrival -History $hist -DayUtc ([datetime]::UtcNow.AddDays(-$d)) -LateHours 1.2 -SpanHours 6 -Records 500 }
    Set-TestSetting 'LateArrival.SharePoint' (ConvertTo-LateArrivalText -History $hist)

    $log2 = Invoke-TestLoad -Name 'load2' -More '-AutoRecordsPerSearch'
    $l2 = (Invoke-TestSql -Table -Sql "SELECT TOP (1) LoadId, RangeStartUtc, RangeEndUtc, RowsAdded FROM audit.Load WHERE SourceKey = 'SharePoint' ORDER BY LoadId DESC").Rows[0]
    Assert-That ([int] $l2.LoadId -gt [int] $l1.LoadId -and ([datetime] $l2.RangeStartUtc) -eq $base.AddHours(-6)) "AdaptiveLookback not set: the second load reads back the full 6 h of a busy source, as before (from $(([datetime] $l2.RangeStartUtc).ToString('dd HH:mm')), data ended $($base.ToString('dd HH:mm')))"
    Assert-That ($log2 -match 'AdaptiveLookback is off\. On, this load would read back 3 h in place of 6 h') 'and its log says what it would read back with the setting on (1.2 h, rounded up, and 1 h of margin)'
    Assert-That ($log2 -match ('the 6 h read back added {0:N0} record\(s\) the load before had not seen \({0:N0} from 3 h back\); the oldest lies 2\.5 h before where the data ended' -f $late)) 'it measured what its read-back added: the late records, by the hour they lie in, and how far back the oldest lies'
    $history = ConvertFrom-LateArrivalText (Get-TestSetting 'LateArrival.SharePoint')
    $today = $history | Sort-Object Day | Select-Object -Last 1
    Assert-That ($history.Count -eq 9 -and $today.LateHours -eq 2.5 -and $today.SpanHours -eq 6 -and $today.Records -eq $late) 'and kept it as today''s entry in the history, with the setting off'
    $all = [long] (Invoke-TestSql -Scalar -Sql $countRange -Parameters @{ '@s' = [datetime] $l1.RangeStartUtc; '@e' = $end1 })
    Assert-That ($all -eq $whole) "every record the first load held is in the table once more ($all of $whole)"
    Assert-That ($log2 -match "75% of them this source's part by the records it brings \(an even part is 50%\)") 'the day''s searches are shared by need: of two sources, the one that brings every record gets 75%, the other keeps 25%'
    Assert-That ($log2 -notmatch 'newest two searches are sent first') 'an ordinary load sends no searches ahead of the rest'

    # The third load, with the setting on: today has had its full read-back, so this one reads back less.
    Set-TestSetting 'AdaptiveLookback' '1'
    $base3 = ([datetime] $l2.RangeEndUtc).AddHours(-2)
    Invoke-TestSql -Parameters @{ '@id' = [int] $l2.LoadId; '@b' = $base3 } -Sql 'UPDATE audit.Load SET RangeEndUtc = @b, StartedUtc = @b WHERE LoadId = @id; DELETE FROM audit.AuditRecord WHERE CreatedUtc >= @b;'
    $log3 = Invoke-TestLoad -Name 'load3' -More '-AutoRecordsPerSearch'
    $l3 = (Invoke-TestSql -Table -Sql "SELECT TOP (1) LoadId, RangeStartUtc, RangeEndUtc FROM audit.Load WHERE SourceKey = 'SharePoint' ORDER BY LoadId DESC").Rows[0]
    Assert-That ([int] $l3.LoadId -gt [int] $l2.LoadId -and ([datetime] $l3.RangeStartUtc) -eq $base3.AddHours(-4)) "AdaptiveLookback = 1: the third load reads back 4 h (2.5 rounded up, and 1 h), not 6 (from $(([datetime] $l3.RangeStartUtc).ToString('HH:mm')), data ended $($base3.ToString('HH:mm')))"
    Assert-That ($log3 -match 'reads back 4 h for late records, not 6 h \(AdaptiveLookback\)') 'and says so, with the reason'
    Assert-That ($log3 -match 'the 4 h read back added no record the load before had not seen') 'its own shorter read-back is measured too'
    $history = ConvertFrom-LateArrivalText (Get-TestSetting 'LateArrival.SharePoint')
    $today = $history | Sort-Object Day | Select-Object -Last 1
    Assert-That ($today.LateHours -eq 2.5 -and $today.SpanHours -eq 6) 'today''s entry still holds the full read-back and its furthest record'
    $all = [long] (Invoke-TestSql -Scalar -Sql $countRange -Parameters @{ '@s' = [datetime] $l1.RangeStartUtc; '@e' = $end1 })
    Assert-That ($all -eq $whole) "and no record is missing after it ($all of $whole)"
    Assert-That ($null -eq (Get-TestSetting 'ReadBackFrom.SharePoint')) 'and no later load has to start further back because of it'

    # The fourth load reads back 4 h of 6 and finds late records in the oldest of the four; others came late for the
    # hours before those, which it does not read. The fifth has to start where the full 6 h would have.
    $base4 = ([datetime] $l3.RangeEndUtc).AddHours(-2)
    $gone = [long] (Invoke-TestSql -Scalar -Parameters @{ '@id' = [int] $l3.LoadId; '@b' = $base4 } -Sql @'
UPDATE audit.Load SET RangeEndUtc = @b, StartedUtc = @b WHERE LoadId = @id;
DELETE FROM audit.AuditRecord WHERE CreatedUtc >= @b;
DELETE FROM audit.AuditRecord WHERE CreatedUtc >= DATEADD(MINUTE, -240, @b) AND CreatedUtc < DATEADD(MINUTE, -220, @b);
DELETE FROM audit.AuditRecord WHERE CreatedUtc >= DATEADD(MINUTE, -330, @b) AND CreatedUtc < DATEADD(MINUTE, -300, @b);
SELECT @@ROWCOUNT;
'@)
    $log4 = Invoke-TestLoad -Name 'load4' -More '-AutoRecordsPerSearch'
    $l4 = (Invoke-TestSql -Table -Sql "SELECT TOP (1) LoadId, RangeStartUtc, RangeEndUtc FROM audit.Load WHERE SourceKey = 'SharePoint' ORDER BY LoadId DESC").Rows[0]
    $all = [long] (Invoke-TestSql -Scalar -Sql $countRange -Parameters @{ '@s' = [datetime] $l1.RangeStartUtc; '@e' = $end1 })
    Assert-That ($gone -gt 500 -and ([datetime] $l4.RangeStartUtc) -eq $base4.AddHours(-4) -and $whole - $all -eq $gone) "set up: the fourth load read back 4 h, and $gone records of 5 to 5.5 h back are still missing"
    Assert-That ($log4 -match 'It lies in the oldest hour read' -and (Get-TestSetting 'ReadBackFrom.SharePoint') -eq $base4.AddHours(-6).ToString('yyyy-MM-ddTHH:mm:ssZ')) 'it found late records at the edge of what it read, and where the full 6 h would have started is kept'
    Invoke-TestSql -Parameters @{ '@id' = [int] $l4.LoadId; '@b' = ([datetime] $l4.RangeEndUtc).AddHours(-1) } -Sql 'UPDATE audit.Load SET RangeEndUtc = @b, StartedUtc = @b WHERE LoadId = @id; DELETE FROM audit.AuditRecord WHERE CreatedUtc >= @b;'
    $log5 = Invoke-TestLoad -Name 'load5' -More '-AutoRecordsPerSearch'
    $l5 = (Invoke-TestSql -Table -Sql "SELECT TOP (1) LoadId, RangeStartUtc, RangeEndUtc FROM audit.Load WHERE SourceKey = 'SharePoint' ORDER BY LoadId DESC").Rows[0]
    $all = [long] (Invoke-TestSql -Scalar -Sql $countRange -Parameters @{ '@s' = [datetime] $l1.RangeStartUtc; '@e' = $end1 })
    Assert-That (([datetime] $l5.RangeStartUtc) -eq $base4.AddHours(-6) -and $log5 -match 'late records may lie before where it began') "the fifth load starts there ($(([datetime] $l5.RangeStartUtc).ToString('dd HH:mm')))"
    Assert-That ($all -eq $whole -and $null -eq (Get-TestSetting 'ReadBackFrom.SharePoint')) "and every record is held again ($all of $whole)"
    Stop-MockGraph $mock; $mock = $null

    # -----------------------------------------------------------------------
    Write-Host "`nB. A source's own retention" -ForegroundColor Cyan
    $hasColumn = [int] (Invoke-TestSql -Scalar -Sql "SELECT CASE WHEN COL_LENGTH(N'audit.Source', N'RetentionDays') IS NOT NULL AND OBJECT_ID(N'audit.SourceRetentionCutoffUtc') IS NOT NULL THEN 1 ELSE 0 END")
    Assert-That ($hasColumn -eq 1) 'this database has audit.Source.RetentionDays and audit.SourceRetentionCutoffUtc'
    if ($hasColumn -eq 1) {
        Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = CASE WHEN SourceKey = 'PowerBI' THEN 10 ELSE NULL END;"   # under the 30 days a new database keeps, so the two boundaries differ
        $global = [datetime] (Invoke-TestSql -Scalar -Sql 'SELECT audit.RetentionCutoffUtc()')
        $own = Get-SourceCutoff -SourceKey 'PowerBI'
        $plain = Get-SourceCutoff -SourceKey 'SharePoint'
        Assert-That ([math]::Abs(($own - [datetime]::UtcNow.AddDays(-10)).TotalHours) -le 25 -and ($own - $global).TotalDays -gt 5 -and $own.Kind -eq 'Utc') "a source kept 10 days starts its loads 10 days back, not at the setting's boundary ($($own.ToString('yyyy-MM-dd')))"
        Assert-That ([math]::Abs(($plain - $global).TotalMinutes) -le 1) 'a source with no days of its own starts at the setting''s boundary'
        Invoke-TestSql -Sql 'UPDATE audit.Source SET RetentionDays = NULL;'
        # A database from before the column: the function is not there, and the load goes by the setting.
        $definition = [string] (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_DEFINITION(OBJECT_ID(N'audit.SourceRetentionCutoffUtc'))")
        try {
            Invoke-TestSql -Sql 'DROP FUNCTION audit.SourceRetentionCutoffUtc;'
            $old = Get-SourceCutoff -SourceKey 'PowerBI'
            Assert-That ([math]::Abs(($old - $global).TotalMinutes) -le 1) 'on a database without the function the load still works, from the setting''s boundary'
        }
        finally { if ($null -eq (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_ID(N'audit.SourceRetentionCutoffUtc')")) { Invoke-TestSql -Sql $definition } }
        Assert-That ($null -ne (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_ID(N'audit.SourceRetentionCutoffUtc')")) 'the function is back as it was'
    }

    # -----------------------------------------------------------------------
    Write-Host "`nC. Alerts at the end of a run" -ForegroundColor Cyan
    $pipelineArgs = @{ SqlServer = $SqlServer; Database = $Database; LogFolder = (Join-Path $work 'logs') }
    if ($TrustServerCertificate) { $pipelineArgs['TrustServerCertificate'] = $true }
    . (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') @pipelineArgs
    $files = @(Get-AlertFile)
    Assert-That ($files.Count -ge 2 -and @($files | Where-Object { $_.Kind -eq 'ROWS' -and $_.SizeMB -gt 0 -and $_.UsedMB -gt 0 }).Count -ge 1 -and @($files | Where-Object Kind -eq 'LOG').Count -ge 1) "the database's files are read with their size and use ($($files.Count) files)"
    Assert-That (@($files | Where-Object { $_.VolumeFreeMB -gt 0 -and $_.Volume }).Count -eq $files.Count) "and each with the free space of its volume, which the alert for a full disk goes by ($([string]::Join(', ', @($files | ForEach-Object { '{0} {1:N0} MB' -f $_.Volume, $_.VolumeFreeMB }))))"

    Assert-That ((Invoke-PipelineAlert -RunFailed $true -FailedStep 'Load' -FailedDetail 'x').Count -eq 0) 'no channel set: a failed run sends nothing'
    $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $tcp.Start(); $port = $tcp.LocalEndpoint.Port; $tcp.Stop()
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()
    $received = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $serve = {
        param($l, $q)
        while ($l.IsListening) {
            try { $ctx = $l.GetContext() } catch { break }
            $reader = [System.IO.StreamReader]::new($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
            $q.Enqueue($reader.ReadToEnd())
            $ctx.Response.StatusCode = 200
            $ctx.Response.Close()
        }
    }
    $job = Start-ThreadJob -ArgumentList $listener, $received -ScriptBlock $serve
    try {
        # Only an https address is taken as the setting; this listener has no certificate. So the setting is https, and
        # the real function does the sending, to the same address over http.
        Set-TestSetting 'AlertWebhookUrl' "http://localhost:$port/hook"
        Assert-That ((Invoke-PipelineAlert -RunFailed $true -FailedStep 'Load' -FailedDetail 'x').Count -eq 0 -and $received.Count -eq 0) 'an address that is not https is sent nothing'
        Set-TestSetting 'AlertWebhookUrl' "https://localhost:$port/hook"
        $sendForReal = ${function:Send-AlertWebhook}
        function Send-AlertWebhook {
            param([string] $Url, [string] $Text, [string] $Format = 'text')
            & $sendForReal -Url ($Url -replace '^https:', 'http:') -Text $Text -Format $Format
        }
        Set-TestSetting 'AlertBehindHours' '0'
        Set-TestSetting 'AlertFileFullPercent' '0'
        Set-TestSetting 'AlertDiskFreeGB' '0'
        $sent = Invoke-PipelineAlert -RunFailed $true -FailedStep 'Load' -FailedDetail 'The load exited 1.'
        $text = $null; [void] $received.TryDequeue([ref] $text)
        Assert-That ($sent.Count -eq 1 -and $sent[0].Key -eq 'RunFailed.Load' -and $text -and ($text | ConvertFrom-Json).text -match "(?s)Purview Audit Search: $Database on .*failed at the step Load") 'a failed run is sent to the webhook, naming the database and the step'
        Assert-That ($null -ne (Get-TestSetting 'AlertSent.RunFailed.Load')) 'and when it was sent is kept'
        $again = Invoke-PipelineAlert -RunFailed $true -FailedStep 'Load' -FailedDetail 'The load exited 1.'
        Assert-That ($again.Count -eq 0 -and $received.Count -eq 0) 'the next failed run, inside AlertRepeatHours, sends nothing more'
        [void] (Invoke-PipelineAlert -RunFailed $false)
        Assert-That ($null -eq (Get-TestSetting 'AlertSent.RunFailed.Load') -and $received.Count -eq 0) 'a run that succeeds sends nothing and forgets the failure'
        $third = Invoke-PipelineAlert -RunFailed $true -FailedStep 'Purge' -FailedDetail 'y'
        Assert-That ($third.Count -eq 1 -and $received.Count -eq 1) 'so the next failure after it is sent at once'
        [void] $received.TryDequeue([ref] $text)

        # A source behind, and a data file nearly full that cannot grow: both in one alert.
        Set-TestSetting 'AlertBehindHours' '1'
        Invoke-TestSql -Sql "UPDATE audit.Load SET RangeEndUtc = DATEADD(HOUR, -30, RangeEndUtc), RangeStartUtc = DATEADD(HOUR, -30, RangeStartUtc) WHERE SourceKey = 'SharePoint';"
        $behind = Invoke-PipelineAlert -RunFailed $false
        [void] $received.TryDequeue([ref] $text)
        Assert-That ((@($behind | ForEach-Object Key) -join ',') -eq 'Behind.SharePoint' -and ($text | ConvertFrom-Json).text -match 'SharePoint is behind: its data ends') 'a source whose data ends over the set hours back is sent, without a failed run'
        Assert-That (@($behind | ForEach-Object Key) -notcontains 'Behind.PowerBI') 'a source that is on and never loaded is not called behind'
        Set-TestSetting 'AlertFileFullPercent' '1'
        $growth = Invoke-TestSql -Table -Sql 'SELECT name, growth, is_percent_growth FROM sys.database_files WHERE type = 0 AND file_id = 1'
        $fileName = [string] $growth.Rows[0].name
        try {
            Invoke-TestSql -Sql "ALTER DATABASE CURRENT MODIFY FILE (NAME = N'$fileName', FILEGROWTH = 0);"
            $full = Invoke-PipelineAlert -RunFailed $false
            [void] $received.TryDequeue([ref] $text)
            Assert-That (@($full | ForEach-Object Key) -contains "FileFull.$fileName" -and @($full | ForEach-Object Key) -notcontains 'Behind.SharePoint' -and ($text | ConvertFrom-Json).text -match 'does not grow \(autogrowth is off\)') 'a data file past the set percentage with autogrowth off is sent; the source still behind is not sent again'
        }
        finally {
            $step = if ([bool] $growth.Rows[0].is_percent_growth) { "$([int] $growth.Rows[0].growth)%" } else { "$([int] $growth.Rows[0].growth * 8)KB" }
            Invoke-TestSql -Sql "ALTER DATABASE CURRENT MODIFY FILE (NAME = N'$fileName', FILEGROWTH = $step);"
        }
        Assert-That ([int] (Invoke-TestSql -Scalar -Sql 'SELECT growth FROM sys.database_files WHERE file_id = 1') -eq [int] $growth.Rows[0].growth) 'the file grows again as it did'
    }
    finally { $listener.Stop(); $listener.Close(); [void] ($job | Wait-Job -Timeout 10); Remove-Job $job -Force }

    # The webhook is down now: nothing is thrown, and nothing is marked as sent.
    Invoke-TestSql -Sql "DELETE FROM audit.PipelineSetting WHERE Name LIKE N'AlertSent.%';"
    $threw = $false; $down = $null
    try { $down = Invoke-PipelineAlert -RunFailed $true -FailedStep 'Load' -FailedDetail 'z' } catch { $threw = $true }
    Assert-That (-not $threw -and $down.Count -eq 0 -and $null -eq (Get-TestSetting 'AlertSent.RunFailed.Load')) 'a webhook that is down: no error reaches the run, and the alert is tried again next time'
    $pipelineLog = Get-ChildItem -LiteralPath (Join-Path $work 'logs') -Filter 'AuditSearchPipeline_*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
    Assert-That ((Get-Content -LiteralPath $pipelineLog.FullName -Raw) -match 'the webhook at localhost did not take the alert' -and (Get-Content -LiteralPath $pipelineLog.FullName -Raw) -match 'Alert \(not sent\): The run failed at the step Load') 'the run''s log says the alert could not be sent, and what it was'
    Assert-That ((Get-Content -LiteralPath $pipelineLog.FullName -Raw) -notmatch '/hook') 'the log names the webhook''s host only, never its address'
    Invoke-TestSql -Sql "DELETE FROM audit.PipelineSetting WHERE Name LIKE N'Alert%';"

    # A whole run whose load cannot sign in, with every source there is on: Admin > Health and the alert read why.
    Invoke-TestSql -Sql 'UPDATE audit.Source SET Enabled = 1;'
    $runArgs = @('-NoProfile', '-File', (Join-Path $root 'Invoke-AuditSearchPipeline.ps1'), '-SqlServer', $SqlServer, '-Database', $Database, '-LogFolder', (Join-Path $work 'runlogs'),
                 '-TenantId', '00000000-0000-0000-0000-000000000001', '-ClientId', '00000000-0000-0000-0000-000000000002', '-CertificateThumbprint', ('0' * 40))
    if ($TrustServerCertificate) { $runArgs += '-TrustServerCertificate' }
    [void] (& $pwsh @runArgs 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $run = (Invoke-TestSql -Table -Sql 'SELECT TOP (1) Status, FailedStep, Detail, EndedUtc FROM audit.PipelineRun ORDER BY RunId DESC').Rows[0]
    Assert-That ($code -eq 1 -and $run.Status -eq 'Failed' -and $run.FailedStep -eq 'Load' -and $run.EndedUtc -isnot [DBNull] -and [string] $run.Detail -match '(?i)certificate') "a run whose load fails keeps the reason, whatever the number of sources: $(([string] $run.Detail -replace '\s+', ' ').Substring(0, [math]::Min(220, ([string] $run.Detail).Length - 5)))"
    # Every source off and no load left unfinished: nothing to load, which is no failure. No request leaves the machine.
    Invoke-TestSql -Sql 'UPDATE audit.Source SET Enabled = 0; TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow; DELETE FROM audit.Load WHERE MergedUtc IS NULL;'
    $loadArgs = @('-NoProfile', '-File', (Join-Path $root 'Invoke-AuditSearchLoad.ps1'), '-SqlServer', $SqlServer, '-Database', $Database,
                  '-LogPath', (Join-Path $work 'runlogs/all-off.log'), '-AccessToken', 'none', '-GraphBaseUrl', 'http://127.0.0.1:9')
    if ($TrustServerCertificate) { $loadArgs += '-TrustServerCertificate' }
    $out = & $pwsh @loadArgs 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 0 -and $out -match 'No source is enabled' -and $out -notmatch 'cannot be found on this object') "with every source off a load says so and ends without an error$(if ($LASTEXITCODE -ne 0) { ': ' + $out.Substring([math]::Max(0, $out.Length - 400)) })"
    Invoke-TestSql -Sql 'UPDATE audit.Source SET Enabled = 1;'
    # The lock is another's: the run is refused, and leaves no row of its own.
    $before = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.PipelineRun')
    $hold = [System.Data.SqlClient.SqlConnection]::new($connStr + ';Pooling=false')
    $hold.Open()
    try {
        $cmd = $hold.CreateCommand()
        $cmd.CommandText = "EXEC sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;"
        [void] $cmd.ExecuteNonQuery()
        $out = & $pwsh @runArgs 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'Another run is using' -and $out -notmatch 'Alert' -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.PipelineRun') -eq $before) 'a run refused by the lock exits 1, says who holds it, and leaves neither a row nor an alert'
    }
    finally { $hold.Dispose() }

    # -----------------------------------------------------------------------
    Write-Host "`nD. The job server's upgrade refuses during a run" -ForegroundColor Cyan
    $installed = Join-Path $work 'installed'
    [void] (New-Item -ItemType Directory -Path $installed)
    Set-Content -LiteralPath (Join-Path $installed 'Invoke-AuditSearchLoad.ps1') -Value '# the old load'
    Set-Content -LiteralPath (Join-Path $installed 'production.settings.psd1') -Value ("@{{ SqlServer = '{0}'; Database = '{1}'; TrustServerCertificate = `${2} }}" -f $SqlServer, $Database, ([bool] $TrustServerCertificate).ToString().ToLowerInvariant())
    $update = Join-Path $root 'tools' 'Update-AuditSearchJobServer.ps1'
    $hold = [System.Data.SqlClient.SqlConnection]::new($connStr + ';Pooling=false')
    $hold.Open()
    try {
        $cmd = $hold.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        Assert-That ([int] $cmd.ExecuteScalar() -ge 0) 'set up: this test holds the run lock, as a run does'
        $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -ne 0 -and $out -match "A run is using $Database" -and (Get-Content -LiteralPath (Join-Path $installed 'Invoke-AuditSearchLoad.ps1') -Raw) -match 'the old load' -and -not (Test-Path -LiteralPath (Join-Path $installed 'AuditSearchEngine.cs'))) 'while the run lock is held the upgrade refuses, reading the database from the settings file, and changes no file'
    }
    finally { $hold.Dispose() }
    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 0 -and $out -match 'No run is in progress' -and (Test-Path -LiteralPath (Join-Path $installed 'AuditSearchEngine.cs')) -and (Get-Content -LiteralPath (Join-Path $installed 'production.settings.psd1') -Raw) -match 'SqlServer') 'with the lock free it upgrades, and the settings file is as it was'
    # The lock of a database that is not the audit search's says nothing about this job server's runs. tempdb is always there.
    Remove-Item -LiteralPath (Join-Path $installed 'production.settings.psd1')
    $toolArgs = @('-Source', $root, '-Destination', $installed, '-SqlServer', $SqlServer, '-Database', 'tempdb')
    if ($TrustServerCertificate) { $toolArgs += '-TrustServerCertificate' }
    $out = (& $pwsh -NoProfile -File $update @toolArgs 2>&1 | Out-String) -replace '\x1b\[[0-9;]*m', '' -replace '[\s|]+', ' '   # an error's lines are cut to the window's width
    Assert-That ($LASTEXITCODE -ne 0 -and $out -match 'tempdb on .* is not an audit search database' -and $out -notmatch 'No run is in progress') 'given a database that is not an audit search database it refuses, and does not say that no run is in progress'
}
finally {
    if ($mock) { Stop-MockGraph $mock }
    if ($KeepLogs) { [void] (New-Item -ItemType Directory -Path $KeepLogs -Force); Get-ChildItem -LiteralPath $work -Filter '*.log' -Recurse | Copy-Item -Destination $KeepLogs -Force }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:Failures.Count -gt 0) { Write-Host "$($script:Failures.Count) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All passed.' -ForegroundColor Green
exit 0
