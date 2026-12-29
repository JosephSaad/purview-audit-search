#Requires -Version 7.2
<#
.SYNOPSIS
    Loads Microsoft Purview audit records for SharePoint and Power Platform into SQL Server, one source at a time.

.DESCRIPTION
    For each enabled row of audit.Source, in order:

      1. Opens a load from where that source's data ends, less a lookback over what Purview may have delivered
         late, up to the start of the current hour. A source never loaded starts at the retention boundary
         (180 days back unless set), or FirstLoadDays back when that setting is set and is later. A long range
         is loaded oldest first as several loads of about -TargetRecordsPerLoad records each, one a source in
         turn, so no merge is unbounded and no source waits behind another. A load a previous run left
         unfinished is resumed first, whichever source it belongs to.
      2. Runs the engine (AuditSearchEngine.cs): audit searches sized to stay under the per-search record cap,
         adaptive download streams, parallel bulk load into audit.LoadStage. Every window's state is a row in
         audit.LoadWindow, so a stop, a crash or a reboot loses only what was in flight.
      3. Merges the load (audit.usp_MergeAuditSearchLoad): one row per RecordId, nothing stored twice, OneDrive and
         the exclusion rules left out and counted, nothing older than the retention boundary.

    Run the same command again after any failure: it resumes. A source that fails does not stop the others; the
    script then exits 1, so a scheduled run never finishes clean with a hole.

    Sign-in is app-only by certificate when -ClientId, -TenantId and -CertificateThumbprint are given (the
    scheduled run), else interactive. The app needs the application permission AuditLogsQuery.Read.All; an
    interactive account needs the delegated permission and a Purview audit role as well.

    Taken from copilot-audit-backfill 3.9.16 (Invoke-CopilotAuditBackfill.ps1, the -Incremental path).

.PARAMETER Source
    Load only these sources (SourceKey). Default: every enabled source.

.PARAMETER Status
    Show each source's position and the load in progress, and change nothing.

.EXAMPLE
    ./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -TenantId contoso.onmicrosoft.com

.EXAMPLE
    ./Invoke-AuditSearchLoad.ps1 -SqlServer sql01 -Database PurviewAuditSearch -Status
#>
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
    [Parameter(ParameterSetName = 'Server')] [string] $SqlServer,
    [Parameter(ParameterSetName = 'Server')] [string] $Database,
    [Parameter(ParameterSetName = 'Server')] [pscredential] $SqlCredential,
    [Parameter(ParameterSetName = 'Server')] [switch] $TrustServerCertificate,
    [Parameter(ParameterSetName = 'ConnStr')] [string] $ConnectionString,

    [string[]] $Source,
    [switch]   $Status,
    # Asks the run that is going to stop at its next safe point, and returns: at once while it downloads (the
    # searches that have finished are kept), after the merge while it merges. Start-AuditSearch.ps1 -Stop does this.
    [switch]   $RequestStop,

    [string]   $TenantId,
    [ValidateSet('Browser', 'DeviceCode')]
    [string]   $AuthMode = 'Browser',
    [string]   $ClientId,
    [string]   $CertificateThumbprint,

    [ValidateRange(0, 168)]        [int]    $LookbackHours          = 24,
    # Each search's records come down one page after another, so the streams are what make a big load fast.
    # Graph's throttling is followed (429, Retry-After): streams drop and rise again by themselves.
    [ValidateRange(1, 32)]         [int]    $MaxDownloadStreams     = 16,
    [ValidateRange(1, 32)]         [int]    $InitialDownloadStreams = 8,
    # Microsoft allows at least 50 searches queued or running in a tenant; 12 leaves the rest to other tools.
    [ValidateRange(1, 40)]         [int]    $MaxQueriesInFlight     = 12,
    # Tenant-wide, and shared with every other tool that searches the audit log (copilot-audit-backfill among
    # them): Microsoft allows about 200 submissions in any 24 hours. 100 leaves the rest to them.
    [ValidateRange(1, 200)]        [int]    $MaxSubmissionsPer24h   = 100,
    [ValidateRange(30, 1440)]      [int]    $QueryTimeoutMinutes    = 240,
    # Records one audit search is sized for. Each search downloads on one stream, so smaller searches download side by
    # side, but each is one of the day's searches, and the day's searches are what a big first load waits for:
    # 1,000,000 is a source of 4 million records in 4 searches. The pipeline passes its RecordsPerSearch setting.
    [ValidateRange(10000, 5000000)][long]   $TargetRecordsPerWindow = 1000000,
    # The load chooses the size of a search itself, for each load, in place of TargetRecordsPerWindow: about 12
    # searches a load where the day's searches allow it, fewer and fuller where they do not, and never under
    # 100,000 or over 1,000,000 records a search. The pipeline asks for this when RecordsPerSearch is not set.
    [switch]   $AutoRecordsPerSearch,
    # A load is one merge. Past this many records a long range is loaded as several loads, oldest first, each
    # sized from what the source's last load held: a 180-day first load of a busy source is never one transaction.
    [ValidateRange(100000, 100000000)][long] $TargetRecordsPerLoad  = 5000000,
    # Stop starting new loads after this long (0: no limit). The load in hand is finished; the next run carries on.
    [ValidateRange(0, 168)]        [double] $MaxRunHours            = 0,
    # The first search of a source never loaded, which measures it before the rest are sized: short, so a busy
    # source (300,000 records an hour) does not open over the record cap.
    [ValidateRange(0.25, 168)]     [double] $InitialWindowHours     = 2,
    # A big load of a source that lists record types searches each type on its own, with windows sized for its own
    # volume (Auto). Off: one search covers every type, as before.
    [ValidateSet('Auto', 'Off')]   [string] $WindowPerRecordType    = 'Auto',
    [ValidateRange(1, 16)]         [int]    $SqlWriters             = 4,
    [ValidateRange(100, 50000)]    [int]    $BatchRows              = 2000,
    [ValidateRange(10, 1000)]      [int]    $PageSize               = 1000,

    # For the tests: another Graph endpoint, and a token given instead of a sign-in.
    [string]   $GraphBaseUrl,
    [string]   $AccessToken,

    [string]   $LogPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A 'Modules' folder next to this script takes precedence over the machine's module paths: that is how a server
# with no PSGallery access gets Microsoft.Graph.Authentication (Save-Module on a machine that can reach the gallery).
$script:BundledModules = Join-Path $PSScriptRoot 'Modules'
if (Test-Path -LiteralPath $script:BundledModules -PathType Container) {
    $sep = [System.IO.Path]::PathSeparator
    $existing = ($env:PSModulePath -split [regex]::Escape($sep)) | Where-Object { $_ -ne $script:BundledModules }
    $env:PSModulePath = (@($script:BundledModules) + $existing) -join $sep
}

. (Join-Path $PSScriptRoot 'Import-AuditSearchEngine.ps1')
. (Join-Path $PSScriptRoot 'tools' 'RunLock.ps1')

# ===========================================================================
# Logging
# ===========================================================================

$script:LogFile = $null
$script:StopNow = $false                       # a stop was asked for (audit.PipelineSetting StopRequested = 1)
$script:StopChecked = [datetime]::MinValue

function Write-LogLine {
    param([string] $Line)
    $color = if ($Line -match '\[ERROR\]') { 'Red' } elseif ($Line -match '\[WARN') { 'Yellow' } else { $null }
    if ($Line -match '\[DEBUG\]') { Write-Verbose $Line }
    elseif ($color) { Write-Host $Line -ForegroundColor $color }
    else { Write-Host $Line }
    if ($script:LogFile) { [System.IO.File]::AppendAllText($script:LogFile, $Line + [Environment]::NewLine) }
}

function Write-Log {
    param([Parameter(Mandatory)][string] $Message, [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string] $Level = 'INFO')
    Write-LogLine ('{0:yyyy-MM-dd HH:mm:ss}Z [{1,-5}] {2}' -f [datetime]::UtcNow, $Level, $Message)
}

# ===========================================================================
# SQL helpers
# ===========================================================================

function New-SqlConnectionString {
    # Built from the string, not assigned afterwards: PowerShell routes $b.ConnectionString = x through the
    # builder's keyword indexer, which rejects it. The constructor overload is the only form that works.
    $csb = if ($ConnectionString) { [System.Data.SqlClient.SqlConnectionStringBuilder]::new($ConnectionString) }
           else { [System.Data.SqlClient.SqlConnectionStringBuilder]::new() }
    if (-not $ConnectionString) {
        if (-not $SqlServer -or -not $Database) { throw 'Specify -SqlServer and -Database (or -ConnectionString).' }
        $csb['Data Source'] = $SqlServer
        $csb['Initial Catalog'] = $Database
        if ($SqlCredential) {
            $csb['User ID'] = $SqlCredential.UserName
            $csb['Password'] = $SqlCredential.GetNetworkCredential().Password
        }
        else { $csb['Integrated Security'] = $true }
        $csb['Encrypt'] = $true
        $csb['TrustServerCertificate'] = [bool] $TrustServerCertificate
    }
    $csb['Application Name'] = 'AuditSearchLoad'
    if ($csb['Max Pool Size'] -lt ($SqlWriters * 2 + 10)) { $csb['Max Pool Size'] = $SqlWriters * 2 + 10 }
    return $csb.ConnectionString
}

function Invoke-Sql {
    <# Runs one batch. -As NonQuery | Scalar | Table. PRINT / RAISERROR(0) messages are logged live. #>
    param(
        [Parameter(Mandatory)][string] $Sql,
        [ValidateSet('NonQuery', 'Scalar', 'Table')][string] $As = 'NonQuery',
        [hashtable] $Parameters = @{},
        [int] $TimeoutSeconds = 120
    )
    $conn = [System.Data.SqlClient.SqlConnection]::new($script:SqlConnStr)
    $conn.add_InfoMessage({ param($source, $e) foreach ($m in $e.Errors) { Write-Log ('SQL: ' + $m.Message) } })
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Sql
        $cmd.CommandTimeout = $TimeoutSeconds
        foreach ($k in $Parameters.Keys) {
            $v = $Parameters[$k]
            [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $v) { [DBNull]::Value } else { $v }))
        }
        switch ($As) {
            'Scalar' { return $cmd.ExecuteScalar() }
            'Table'  {
                $dt = [System.Data.DataTable]::new()
                $reader = $cmd.ExecuteReader()
                try { $dt.Load($reader) } finally { $reader.Dispose() }
                return ,$dt
            }
            default  { [void] $cmd.ExecuteNonQuery() }
        }
    }
    finally { $conn.Dispose() }
}

function Test-StopRequested {
    <#
        Whether someone asked the run to stop at its next safe point: the row StopRequested = 1 in
        audit.PipelineSetting, written by -RequestStop. Read every 10 seconds at most; once seen it stays seen.
    #>
    if ($script:StopNow) { return $true }
    if (-not $script:SqlConnStr -or ([datetime]::UtcNow - $script:StopChecked).TotalSeconds -lt 10) { return $false }
    $script:StopChecked = [datetime]::UtcNow
    try {
        $v = Invoke-Sql -As Scalar -TimeoutSeconds 5 -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'StopRequested'"
        if ("$v" -eq '1') { $script:StopNow = $true }
    }
    catch { Write-Verbose "The stop request could not be read: $($_.Exception.Message)" }
    return $script:StopNow
}

function Clear-StopRequest {
    <# Takes the stop request away: when a run has stopped for it, and at the start of a run (one left from before would stop a run nobody asked to stop). #>
    param([switch] $AtStart)
    try {
        $n = [int] (Invoke-Sql -As Scalar -Sql "DELETE FROM audit.PipelineSetting WHERE Name = N'StopRequested'; SELECT @@ROWCOUNT;")
        if ($n -gt 0 -and $AtStart) { Write-Log 'A stop request left from before this run was cleared: it was for a run that had already ended.' }
    }
    catch { Write-Verbose "The stop request could not be cleared: $($_.Exception.Message)" }
    if ($AtStart) { $script:StopNow = $false; $script:StopChecked = [datetime]::MinValue }
}

function Send-StopRequest {
    <# -RequestStop: writes the row the running load looks for, and says what happens next. #>
    Invoke-Sql -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t USING (SELECT N'StopRequested' AS Name, N'1' AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@
    Write-Log 'Stop requested. A run that is downloading stops within about a minute: the searches that have finished are kept, and one part-way is downloaded again next time.'
    Write-Log 'A run that is merging finishes that merge first, then stops: nothing of the merge is lost. Its console says when it has stopped.'
    Write-Log 'If no run is going, nothing happens: the next run clears the request and runs as usual.'
}

function Invoke-SqlScript {
    <# Runs a script file with GO batch separators, split the way sqlcmd does: GO alone on a line (CRLF or LF). #>
    param([Parameter(Mandatory)][string] $Path, [int] $TimeoutSeconds = 3600)
    $text = Get-Content -LiteralPath $Path -Raw
    foreach ($batch in [regex]::Split($text, '(?im)^[ \t]*GO[ \t]*(?:--[^\r\n]*)?\r?$')) {
        if (-not [string]::IsNullOrWhiteSpace($batch)) { Invoke-Sql -Sql $batch -TimeoutSeconds $TimeoutSeconds }
    }
}

function Initialize-AuditSearchDatabase {
    try { Invoke-Sql -Sql 'SELECT 1' -As Scalar | Out-Null }
    catch {
        $m = $_.Exception.GetBaseException().Message
        if ($m -match 'certificate') { throw "Could not connect to SQL Server: $m`nIf the instance uses a self-signed certificate, add -TrustServerCertificate." }
        throw "Could not connect to SQL Server: $m"
    }
    # Run at every start, so the loader works against a database the installer has not touched since an upgrade.
    # No time limit for the schema: on an upgraded database it builds the search columnstore once, which takes
    # minutes on a large table (the installer does it first when run as the upgrade steps say).
    Invoke-SqlScript -Path (Join-Path $PSScriptRoot 'sql' 'Create-AuditSearchSchema.sql') -TimeoutSeconds 0
    # The shred procedures too, in the installer's order: the merge and the work during the download call them.
    Invoke-SqlScript -Path (Join-Path $PSScriptRoot 'sql' 'Create-AuditSearchShredProcedure.sql') -TimeoutSeconds 0
    Invoke-SqlScript -Path (Join-Path $PSScriptRoot 'sql' 'Create-AuditSearchLoadProcedure.sql')
}

function Enter-RunLock {
    <#
        Holds the database for this run alone, as the pipeline and the installer do: an exclusive application lock
        on a connection of its own, kept open to the end of the run. As one of the pipeline's own steps, the
        pipeline holds it already (AuditSearchRunLock). Returns the connection, or nothing under the pipeline's lock.
    #>
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($script:SqlConnStr)
    if ($env:AuditSearchRunLock -eq "$($b['Data Source'])/$($b['Initial Catalog'])") { return $null }
    $b['Pooling'] = $false   # closing a pooled connection keeps its session, and the session's lock with it
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        $granted = [int] $cmd.ExecuteScalar() -ge 0
    }
    catch { $c.Dispose(); throw }
    if (-not $granted) {
        $c.Dispose()
        throw "Another run is using $($b['Initial Catalog']) now: the pipeline, the installer or another load. Nothing was loaded. $(Get-RunLockHolder $b.ConnectionString)"
    }
    $c
}

# ===========================================================================
# Sources and load ranges
# ===========================================================================

function ConvertTo-FilterList {
    <# 'a, b,,c' -> a, b, c. Empty or NULL -> an empty array. #>
    param($Value)
    if ($null -eq $Value -or $Value -is [DBNull]) { return ,@() }
    return ,@(([string] $Value) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-SourceFilterText {
    <# A source's filter as one line, kept with each load: what was asked for, for anyone reading the load later. #>
    param([Parameter(Mandatory)] $SourceRow)
    $parts = @()
    foreach ($name in 'Services', 'RecordTypes', 'Operations') {
        $list = ConvertTo-FilterList $SourceRow.$name
        if ($list.Count -gt 0) { $parts += ('{0}={1}' -f $name, ($list -join ',')) }
    }
    return ($parts -join '; ')
}

function Get-LoadSpan {
    <#
        How many hours the next load of a source may cover, from what its last merged load held: enough hours to
        hold about TargetRecords, between MinHours and MaxHours, in whole hours. A source never loaded starts with
        FirstHours. A last load of ReliableRecords or more measured the source's volume well enough to size the next
        load from it straight away; a smaller one (a quiet source, an empty load) lets it grow sixteenfold. Each load
        waits for its own audit searches, so fewer, fuller loads finish a first load hours sooner: a source of 4
        million records over 180 days is two loads, not six. Pure, for the tests.
    #>
    param(
        [Nullable[double]] $LastHours,
        [Nullable[long]] $LastRecords,
        [long] $TargetRecords = 5000000,
        [double] $FirstHours = 24, [double] $MinHours = 6, [double] $MaxHours = 4320, [long] $ReliableRecords = 10000
    )
    if ($null -eq $LastHours -or $LastHours -le 0) { return $FirstHours }
    $grow = [double] $LastHours * 16
    $records = if ($null -eq $LastRecords) { 0 } else { [long] $LastRecords }
    $sized = if ($records -gt 0) { [double] $TargetRecords / ([double] $records / [double] $LastHours) } else { $grow }
    $hours = if ($records -ge $ReliableRecords) { $sized } else { [Math]::Min($grow, $sized) }
    return [Math]::Floor([Math]::Max($MinHours, [Math]::Min($MaxHours, $hours)))
}

function Get-LoadLane {
    <#
        The record types a load searches each on its own, or none (one search covers every type). Pure.
        Auto: when the source lists two or more record types and the load is expected to need more than two searches
        (ExpectedRecords at least twice TargetRecords), or nothing is known of it yet. A small load stays one search,
        so an hourly run spends one search a source, not one a type. A source that lists no record types (one that
        filters by service) is never split: Purview has no "every type but these" filter, so a type left off the
        list would go unsearched.
    #>
    param([string[]] $RecordTypes, [Nullable[double]] $ExpectedRecords, [long] $TargetRecords = 1000000, [string] $Mode = 'Auto',
          [double] $SpanHours = 0, [double] $MaxWindowHours = 168, [int] $Budget = 100)
    $types = @($RecordTypes | Where-Object { $_ } | Select-Object -Unique)
    if ($Mode -eq 'Off' -or $types.Count -lt 2) { return ,[string[]] @() }
    if ($null -ne $ExpectedRecords -and $ExpectedRecords -lt 2 * $TargetRecords) { return ,[string[]] @() }
    # Each type needs a search for each longest window of the span, and one to measure it, however quiet. When that
    # would take more than half the day's searches, the load stays one search a window: a load of many quiet types
    # over months would otherwise wait a day for its budget, with every other source behind it.
    $least = $types.Count * ([Math]::Ceiling($SpanHours / [Math]::Max(1, $MaxWindowHours)) + 1)
    if ($least -gt $Budget / 2) { return ,[string[]] @() }
    return ,[string[]] $types
}

function Get-FirstWindowSpan {
    <#
        The size of a load's first audit search, from what the source's last load held: sized for TargetRecords
        like every later one, so a busy source does not open each load with a search over the record cap that
        has to be split and asked again. A source with no history, or an empty last load, takes Default.
        Pure, for the tests.
    #>
    param([Nullable[double]] $LastHours, [Nullable[long]] $LastRecords, [long] $TargetRecords = 1000000, [double] $Default = 2)
    if ($null -eq $LastHours -or $LastHours -le 0 -or $null -eq $LastRecords -or $LastRecords -le 0) { return $Default }
    $hours = [Math]::Max([double] 0.25, [Math]::Min([double] 168, [double] $TargetRecords / ([double] $LastRecords / [double] $LastHours)))
    if ($hours -ge 1) { return [Math]::Floor($hours) }
    return [Math]::Round($hours * 4) / 4
}

function Get-BusiestRate {
    <#
        Records an hour in the busiest of a source's recent loads, for sizing the next load's searches: each of
        Loads has Hours (its range) and Records (what it staged). $null when none held a record. The last load
        alone misleads after a quiet day: sized from a Sunday, Monday morning's searches each held ten times what
        they were sized for. Sizing from the busiest costs a few more searches in quiet hours. One freak load must
        not size two weeks of loads, so the busiest counts for no more than three times the second busiest. Pure,
        for the tests.
    #>
    param([object[]] $Loads)
    $rates = [System.Collections.Generic.List[double]]::new()
    foreach ($l in @($Loads)) {
        if ($null -eq $l -or $null -eq $l.Hours -or $l.Hours -is [DBNull] -or $null -eq $l.Records -or $l.Records -is [DBNull]) { continue }
        $h = [double] $l.Hours; $r = [double] $l.Records
        if ($h -le 0 -or $r -le 0) { continue }
        $rates.Add($r / $h)
    }
    if ($rates.Count -eq 0) { return $null }
    $rates.Sort()
    if ($rates.Count -eq 1) { return $rates[0] }
    return [Math]::Min($rates[$rates.Count - 1], 3 * $rates[$rates.Count - 2])
}

function Get-AutoSearchSize {
    <#
        The records a search is sized for when the load chooses (-AutoRecordsPerSearch). A load downloads fastest
        as about a dozen searches side by side: one search is one stream of pages, and a load of millions of
        records as a single search ran at half the pace. But each search is one of the day's, so a load may spend
        only its share of them: half of what the day allows for the hours the load adds (NewHours of 24), shared among
        the sources that are on (Sources), and never more than half of what is left of the day's searches now. ExpectedRecords is what the load is expected to
        hold, as Microsoft counts it. Between Min and Max; Max when nothing is known of the source. Pure.
    #>
    param([Nullable[double]] $ExpectedRecords, [double] $NewHours = 24, [int] $Budget = 100, [int] $Used = 0,
          [int] $Lanes = 12, [long] $Min = 100000, [long] $Max = 1000000, [int] $Sources = 1)
    if ($null -eq $ExpectedRecords -or $ExpectedRecords -le 0) { return $Max }
    $share = [double] $Budget * [Math]::Max(1.0, [Math]::Min(24.0, $NewHours)) / 24 / 2 / [Math]::Max(1, $Sources)
    $left = [Math]::Max(0, $Budget - $Used) / 2
    $searches = [Math]::Max(1, [Math]::Min($Lanes, [Math]::Floor([Math]::Min($share, $left))))
    $size = [Math]::Ceiling([double] $ExpectedRecords / $searches / 10000) * 10000
    return [long] [Math]::Max($Min, [Math]::Min($Max, $size))
}

function Resolve-LoadRange {
    <#
        The next load's range for one source. A source with no data starts at the retention boundary, or
        FirstLoadDays before the current hour when that is later (0: the boundary). One with data starts where it
        ends, less a lookback, never before the boundary. The range ends at the start of the
        current hour (a whole hour, so a load never catches an hour half-delivered and misses its tail), or
        MaxLoadHours after its start when that is sooner: a long range is loaded oldest first, a piece at a time.

        The lookback is for records Purview delivers late: an event can arrive up to LookbackHours after it
        happened. What the last load could have missed is therefore only the events less than LookbackHours old
        when it ran (BaseLoadedUtc). A load that ran yesterday over yesterday's data is re-read in full; a load
        that ran today over data five months old missed nothing, and is not re-read at all. Without
        BaseLoadedUtc the whole lookback is taken.

        ExpiryMarginHours: how long the load is expected to take. The boundary moves on while it runs, and a record
        past the boundary when the merge runs is left out, so a load starting at the boundary starts this much past
        it instead (the boundary plus the margin, cut to its hour): the hours it skips would be gone before they could
        be searched. Never more than 12 hours.

        NotBeforeUtc (audit.Source.SkipToUtc): the load starts no earlier than this, cut to its hour, whether the
        source has data or not: the time before it is skipped, and stays unloaded.
        Returns $null when there is nothing to load. Pure, for the tests.
    #>
    param(
        [Nullable[datetime]] $BaseEndUtc,
        [Parameter(Mandatory)][datetime] $NowUtc,
        [Parameter(Mandatory)][datetime] $RetentionCutoffUtc,
        [int] $LookbackHours = 24,
        [Nullable[datetime]] $BaseLoadedUtc,
        [double] $MaxLoadHours = 0,
        [int] $FirstLoadDays = 0,
        [double] $ExpiryMarginHours = 0,
        [Nullable[datetime]] $NotBeforeUtc
    )
    $end = [datetime]::new($NowUtc.Year, $NowUtc.Month, $NowUtc.Day, $NowUtc.Hour, 0, 0, [DateTimeKind]::Utc)
    $c = $RetentionCutoffUtc.AddHours([Math]::Min(12, [Math]::Max(0, $ExpiryMarginHours)))
    # The boundary cut to its hour, so windows start on whole hours.
    $floor = [datetime]::new($c.Year, $c.Month, $c.Day, $c.Hour, 0, 0, [DateTimeKind]::Utc)
    if ($null -eq $BaseEndUtc) {
        $start = $floor
        if ($FirstLoadDays -gt 0 -and $end.AddDays(-$FirstLoadDays) -gt $start) { $start = $end.AddDays(-$FirstLoadDays) }
    }
    else {
        $base = [datetime]::SpecifyKind([datetime] $BaseEndUtc, [DateTimeKind]::Utc)
        if ($end -le $base) { return $null }
        $back = [double] $LookbackHours
        if ($null -ne $BaseLoadedUtc) {
            $age = ([datetime]::SpecifyKind([datetime] $BaseLoadedUtc, [DateTimeKind]::Utc) - $base).TotalHours
            $back = [Math]::Ceiling([Math]::Max([double] 0, [Math]::Min([double] $LookbackHours, [double] $LookbackHours - $age)))
        }
        $start = $base.AddHours(-$back)
        if ($start -lt $floor) { $start = $floor }
    }
    if ($null -ne $NotBeforeUtc) {
        $nb = [datetime]::SpecifyKind([datetime] $NotBeforeUtc, [DateTimeKind]::Utc)
        $nb = [datetime]::new($nb.Year, $nb.Month, $nb.Day, $nb.Hour, 0, 0, [DateTimeKind]::Utc)
        if ($nb -gt $start) { $start = $nb }
    }
    if ($MaxLoadHours -gt 0 -and $start.AddHours($MaxLoadHours) -lt $end) { $end = $start.AddHours($MaxLoadHours) }
    if ($end -le $start) { return $null }
    return [pscustomobject]@{ Start = $start; End = $end }
}

function Get-SourceLookback {
    <#
        The hours a source's next load reads back, for records Purview delivers late. A busy source, whose last
        load averaged BusyRecordsPerDay or more, reads back BusyLookbackHours instead of LookbackHours, when that
        is shorter: re-reading 24 hours of a source of millions of records a day, at every run, read five days of
        records a day to keep one. A source never loaded, or quiet, keeps LookbackHours. Pure, for the tests.
    #>
    param([int] $LookbackHours = 24, [int] $BusyLookbackHours = 6, [long] $BusyRecordsPerDay = 1000000,
          [Nullable[double]] $LastHours, [Nullable[long]] $LastRecords)
    if ($null -eq $LastHours -or $LastHours -le 0 -or $null -eq $LastRecords -or $BusyRecordsPerDay -le 0) { return $LookbackHours }
    $perDay = [double] $LastRecords / [double] $LastHours * 24
    if ($perDay -ge $BusyRecordsPerDay -and $BusyLookbackHours -lt $LookbackHours) { return $BusyLookbackHours }
    return $LookbackHours
}

function Get-BusySetting {
    <# BusyLookbackHours (0 to 168, default 6) and BusyRecordsPerDay (0 turns it off, default 1,000,000) from audit.PipelineSetting. #>
    $h = Invoke-Sql -As Scalar -Sql "SELECT audit.SettingInt(N'BusyLookbackHours', 6)"
    $r = Invoke-Sql -As Scalar -Sql "SELECT audit.SettingInt(N'BusyRecordsPerDay', 1000000)"
    $hours = if ($null -eq $h -or $h -is [DBNull] -or [int] $h -lt 0 -or [int] $h -gt 168) { 6 } else { [int] $h }
    $records = if ($null -eq $r -or $r -is [DBNull] -or [long] $r -lt 0) { 1000000 } else { [long] $r }
    return [pscustomobject]@{ Hours = $hours; RecordsPerDay = $records }
}

function Get-FirstLoadSetting {
    <# FirstLoadDays from audit.PipelineSetting: 1 to 180, else 0 (a first load starts at the retention boundary). #>
    $d = Invoke-Sql -As Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)"
    $n = if ($null -eq $d -or $d -is [DBNull]) { 0 } else { [int] $d }
    if ($n -lt 1 -or $n -gt 180) { return 0 }
    return $n
}

function Get-EnabledSource {
    $rows = Invoke-Sql -As Table -Sql 'SELECT SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, Enabled, SkipToUtc FROM audit.Source ORDER BY SortOrder, SourceKey'
    $all = @($rows.Rows)
    if ($Source) {
        foreach ($s in $Source) {
            if (-not ($all | Where-Object { $_.SourceKey -eq $s })) { throw "No source named '$s' in audit.Source. Sources: $(($all | ForEach-Object SourceKey) -join ', ')." }
        }
        return @($all | Where-Object { $Source -contains $_.SourceKey })
    }
    return @($all | Where-Object { $_.Enabled })
}

function Assert-SourceFilter {
    <# Refuses a source the engine cannot search as written, before a search is spent on it. #>
    param([Parameter(Mandatory)] $SourceRow)
    $services = ConvertTo-FilterList $SourceRow.Services
    $types = ConvertTo-FilterList $SourceRow.RecordTypes
    $ops = ConvertTo-FilterList $SourceRow.Operations
    if ($services.Count + $types.Count + $ops.Count -eq 0) {
        throw "Source $($SourceRow.SourceKey) names no service, record type or operation: it would ask for every audit record in the tenant."
    }
    if ($types.Count -gt 0 -and $services.Count -gt 1) {
        throw "Source $($SourceRow.SourceKey) names record types and $($services.Count) services. A search by record type takes one service: split it into one source per service."
    }
}

function Show-LoadState {
    $t = Invoke-Sql -As Table -Sql @'
SELECT s.SourceKey, s.Enabled,
       (SELECT MAX(l.RangeEndUtc) FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey AND l.MergedUtc IS NOT NULL) AS DataEndsUtc,
       (SELECT MAX(l.MergedUtc)   FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey) AS LastMergedUtc,
       (SELECT SUM(l.RowsAdded)   FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey) AS RowsAdded
FROM audit.Source AS s ORDER BY s.SortOrder, s.SourceKey
'@
    foreach ($r in $t.Rows) {
        $ends = if ($r.DataEndsUtc -is [DBNull]) { 'never loaded' } else { '{0:yyyy-MM-dd HH:mm}Z' -f $r.DataEndsUtc }
        Write-Log ('{0,-14} {1,-8} data ends {2}; {3:N0} record(s) added in the loads kept.' -f $r.SourceKey, $(if ($r.Enabled) { 'enabled' } else { 'off' }), $ends,
                   $(if ($r.RowsAdded -is [DBNull]) { 0 } else { $r.RowsAdded }))
    }
    $p = Invoke-Sql -As Table -Sql 'SELECT TOP (1) LoadId, SourceKey, RangeStartUtc, RangeEndUtc, DownloadedUtc FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId'
    if ($p.Rows.Count -gt 0) {
        $w = Invoke-Sql -As Table -Sql 'SELECT Status, COUNT(*) AS N FROM audit.LoadWindow GROUP BY Status'
        $states = (@($w.Rows) | ForEach-Object { '{0} {1}' -f $_.N, $_.Status }) -join ', '
        Write-Log ('Load {0} ({1}) is in progress: {2:yyyy-MM-dd HH:mm}Z -> {3:yyyy-MM-dd HH:mm}Z; windows: {4}.' -f $p.Rows[0].LoadId, $p.Rows[0].SourceKey,
                   $p.Rows[0].RangeStartUtc, $p.Rows[0].RangeEndUtc, $(if ($states) { $states } else { 'none planned yet' }))
    }
    else { Write-Log 'No load is in progress.' }
    $cut = Invoke-Sql -As Scalar -Sql 'SELECT audit.RetentionCutoffUtc()'
    $used = Invoke-Sql -As Scalar -Sql 'SELECT COUNT(*) FROM audit.SearchSubmission WHERE SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME())'
    $first = Get-FirstLoadSetting
    Write-Log $(if ($first -gt 0) { "A source never loaded starts $first day(s) back (FirstLoadDays), or at the retention boundary if that is later." } else { 'A source never loaded starts at the retention boundary.' })
    Write-Log ('Retention boundary: {0:yyyy-MM-dd HH:mm}Z. Searches submitted by merged loads in the last 24 hours: {1} of {2}.' -f $cut, $used, $MaxSubmissionsPer24h)
}

# ===========================================================================
# Graph sign-in and token hand-off
# ===========================================================================

$script:GraphScope = 'AuditLogsQuery.Read.All'
$script:CurrentGraphToken = $null
$script:SignedIn = $false

function Connect-AuditGraph {
    foreach ($cmd in 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Get-MgContext') {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
            throw "$cmd not found. Install it first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser. On a server with no gallery access, save the module into a Modules folder next to this script (Save-Module on a machine that can reach the gallery)."
        }
    }
    if ($CertificateThumbprint) {
        # App-only: no prompt, so a scheduled run can sign in by itself.
        if (-not $ClientId -or -not $TenantId) { throw '-CertificateThumbprint needs -ClientId and -TenantId.' }
        Connect-MgGraph -ClientId $ClientId -TenantId $TenantId -CertificateThumbprint $CertificateThumbprint -NoWelcome
        $ctx = Get-MgContext
        if (-not $ctx) { throw 'App-only sign-in did not complete.' }
        if (@($ctx.Scopes).Count -gt 0 -and $ctx.Scopes -notcontains $script:GraphScope) {
            throw "App $ClientId signed in, but its token lacks the application permission $($script:GraphScope). Add it under API permissions (Application, not Delegated) and grant admin consent."
        }
        Write-Log "Signed in app-only as app $ClientId (tenant $($ctx.TenantId))."
        return
    }
    $connect = @{ Scopes = $script:GraphScope; NoWelcome = $true }
    if ($TenantId) { $connect['TenantId'] = $TenantId }
    if ($ClientId) { $connect['ClientId'] = $ClientId }
    if ($AuthMode -eq 'DeviceCode') {
        $connect['UseDeviceAuthentication'] = $true
        Write-Log 'Signing in with a device code - follow the prompt below.'
    }
    else {
        try { Set-MgGraphOption -DisableLoginByWAM $true -ErrorAction Stop } catch { Write-Verbose "Older Graph SDK without the WAM option: $($_.Exception.Message)" }
        Write-Log 'Signing in - a browser window will open.'
    }
    Connect-MgGraph @connect
    $ctx = Get-MgContext
    if (-not $ctx) { throw 'Sign-in did not complete.' }
    if ($ctx.Scopes -notcontains $script:GraphScope) {
        throw "Signed in as $($ctx.Account), but the token lacks $($script:GraphScope). An administrator must grant consent for it on app $($ctx.ClientId)."
    }
    Write-Log "Signed in as $($ctx.Account) (tenant $($ctx.TenantId))."
}

function Get-GraphAccessToken {
    <#
        The engine makes its own HTTP calls, so it needs the bearer token the Graph SDK holds. Any SDK request
        carries it on the request message; a cheap call exposes it. The SDK refreshes it through its token cache.
    #>
    if ($AccessToken) { return $AccessToken }
    $resp = Invoke-MgGraphRequest -Method GET -Uri '/v1.0/security/auditLog/queries?$top=1' -OutputType HttpResponseMessage -SkipHttpErrorCheck
    try {
        $auth = $resp.RequestMessage.Headers.Authorization
        if ($auth -and $auth.Scheme -eq 'Bearer' -and $auth.Parameter) { return $auth.Parameter }
    }
    finally { $resp.Dispose() }
    throw 'Could not read the access token from the Graph session. Update Microsoft.Graph.Authentication and retry.'
}

function Initialize-GraphSession {
    if ($script:SignedIn) { return }
    if (-not $AccessToken) {
        if (-not $TenantId) { Write-Log 'No -TenantId given; sign-in will use the account''s home tenant. Pass -TenantId to pin it.' -Level WARN }
        Connect-AuditGraph
    }
    $script:CurrentGraphToken = Get-GraphAccessToken
    $script:SignedIn = $true
}

# ===========================================================================
# Monitor loop
# ===========================================================================

function Format-Duration {
    param([timespan] $Span)
    if ($Span.TotalHours -ge 1) { return '{0}h{1:D2}m' -f [int][math]::Floor($Span.TotalHours), $Span.Minutes }
    return '{0}m{1:D2}s' -f $Span.Minutes, $Span.Seconds
}

function Format-LoadProgress {
    <#
        One progress line, in words: how much of the load is done, what it is waiting for (Purview still searching,
        and for how long, or the download), and the time left to download what the finished searches found, from the
        rate since the first row arrived. Pure, for the tests: the status and the times are given.
    #>
    param([Parameter(Mandatory)] $EngineStatus, [Parameter(Mandatory)][datetime] $NowUtc, [double] $RecentRate = 0,
          [Nullable[datetime]] $FirstRowUtc, [string] $Label = '')
    $s = $EngineStatus
    $cov = if ($s.HoursTotal -gt 0) { $s.HoursLoaded / $s.HoursTotal } else { 0 }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add(('{0}{1:P0} of the range loaded' -f $(if ($Label) { "$Label " } else { '' }), $cov))
    if ($s.QueriesInFlight -gt 0) {
        $wait = if ($s.OldestSearchSubmittedUtc) { ', the longest for ' + (Format-Duration ($NowUtc - [datetime] $s.OldestSearchSubmittedUtc)) } else { '' }
        $parts.Add(('Purview is running {0} search(es){1}' -f $s.QueriesInFlight, $wait))
    }
    if ($null -ne $s.CursorUtc -and $s.CursorUtc -gt $s.RangeStartUtc) {
        $lanes = if ($s.PSObject.Properties['Lanes'] -and $s.Lanes -gt 1) { [int] $s.Lanes } else { 1 }
        $parts.Add(('{0:N0} h not searched yet{1}' -f ([datetime] $s.CursorUtc - [datetime] $s.RangeStartUtc).TotalHours,
                    $(if ($lanes -gt 1) { " in the record type furthest behind (of $lanes searched each on its own)" } else { '' })))
    }
    <# Written counts this run only; a load that was resumed had searches downloaded before it, and "found" counts
       those too. Both are shown for the whole load; the time left is what this run still has to write, at its own pace. #>
    $before = if ($s.PSObject.Properties['RowsLoadedBefore']) { [long] $s.RowsLoadedBefore } else { [long] 0 }
    $written = [long] $s.RowsWritten + $before
    $found = [long] $s.RowsExpected
    $left = [Math]::Max([long] 0, $found - $written)
    $avg = if ($FirstRowUtc -and ($NowUtc - [datetime] $FirstRowUtc).TotalSeconds -ge 1) { $s.RowsWritten / ($NowUtc - [datetime] $FirstRowUtc).TotalSeconds } else { 0 }
    $dl = '{0:N0} of ~{1:N0} records found so far written ({2:N0}/s now)' -f $written, [Math]::Max($found, $written), $RecentRate
    if ($left -gt 0 -and $avg -gt 0) { $dl += ', ~' + (Format-Duration ([timespan]::FromSeconds($left / $avg))) + ' to download them' }
    $parts.Add($dl)
    $parts.Add(('{0} search(es) done, {1} downloading on {2} stream(s)' -f $s.SearchesDone, ($s.ReadyToDownload + $s.Downloading), $s.DownloadStreams))
    $parts.Add(('{0} of the day''s searches used' -f $s.SubmissionsLast24h))
    $throttled = $s.PageThrottles + $s.SubmitThrottles
    if ($throttled -gt 0) { $parts.Add("$throttled throttled request(s)") }
    if ($s.PausedUntilUtc -gt $NowUtc) { $parts.Add(('throttled, resuming in {0:N0}s' -f ($s.PausedUntilUtc - $NowUtc).TotalSeconds)) }
    if ($s.SubmitBlockedUntilUtc -gt $NowUtc) { $parts.Add(('daily search budget reached, next search at {0:HH:mm}Z' -f $s.SubmitBlockedUntilUtc)) }
    return ($parts -join ' | ')
}

function Write-LoadProgress {
    param([Parameter(Mandatory)] $EngineStatus, [Parameter(Mandatory)] [hashtable] $Tracker)
    $now = [datetime]::UtcNow
    $dt = ($now - $Tracker.Time).TotalSeconds
    $rate = if ($dt -gt 0) { ($EngineStatus.RowsWritten - $Tracker.Rows) / $dt } else { 0 }
    if (-not $Tracker.FirstRow -and $EngineStatus.RowsWritten -gt 0) { $Tracker.FirstRow = $Tracker.Time }
    Write-Log (Format-LoadProgress -EngineStatus $EngineStatus -NowUtc $now -RecentRate $rate -FirstRowUtc $Tracker.FirstRow -Label $Tracker.Label)
    $Tracker.Time = $now
    $Tracker.Rows = $EngineStatus.RowsWritten
}

function Get-ReportedCountRatio {
    <#
        The share of Microsoft's record counts that the source's downloads came to in its last load, from
        audit.PipelineSetting (ReportedCountRatio.<source>): 0 when none is kept, or what is kept is not a share.
        Never throws: without it a load judges each download by the count itself, as it always did, and downloads
        one search before it sends the rest.
    #>
    param([Parameter(Mandatory)][string] $SourceKey)
    try {
        $v = Invoke-Sql -As Scalar -Parameters @{ '@n' = "ReportedCountRatio.$SourceKey" } -Sql 'SELECT Value FROM audit.PipelineSetting WHERE Name = @n'
        $r = 0.0
        if ($null -ne $v -and $v -isnot [DBNull] -and [double]::TryParse([string] $v, [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref] $r) -and $r -ge 0.4 -and $r -le 1) { return $r }
    }
    catch { Write-Log "The source's usual share of Microsoft's record count could not be read ($($_.Exception.Message)); the count is taken as it is." -Level WARN }
    return 0.0
}

function Save-ReportedCountRatio {
    <# Keeps what a load found for the source's next one. 0 (too few records to tell) keeps what is there. Never throws. #>
    param([Parameter(Mandatory)][string] $SourceKey, [double] $Ratio)
    if ($Ratio -lt 0.4 -or $Ratio -gt 1) { return }
    try {
        Invoke-Sql -Parameters @{ '@n' = "ReportedCountRatio.$SourceKey"; '@v' = $Ratio.ToString('0.###', [cultureinfo]::InvariantCulture) } -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
USING (SELECT @n AS Name, @v AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@
    }
    catch { Write-Log "The source's usual share of Microsoft's record count could not be kept ($($_.Exception.Message)); the next load learns it again." -Level WARN }
}

function Wait-LoadEngine {
    <# Runs the engine to completion: drains its log, keeps its token fresh, prints progress. Ctrl+C stops it cleanly. #>
    param(
        [Parameter(Mandatory)] $Engine,
        [Parameter(Mandatory)] [scriptblock] $GetToken,
        [scriptblock] $Reauthenticate,
        [int] $ProgressSeconds = 15,
        [string] $Label = '',
        [int] $PollMilliseconds = 500,
        [scriptblock] $OnTick
    )
    $task = $Engine.Start()
    $stopping = $false
    $tracker = @{ Time = [datetime]::UtcNow; Rows = 0; FirstRow = $null; Label = $Label }
    $lastProgress = [datetime]::UtcNow
    $lastTokenAttempt = [datetime]::MinValue
    $staleWhileRequested = 0
    $current = $script:CurrentGraphToken
    try {
        while (-not $task.IsCompleted) {
            Start-Sleep -Milliseconds $PollMilliseconds
            foreach ($line in $Engine.DrainLog()) { Write-LogLine $line }
            $now = [datetime]::UtcNow
            $requested = $Engine.TokenRefreshRequested
            $expiring = $now -gt $Engine.TokenExpiresUtc.AddMinutes(-4)
            $minGap = if ($requested) { 5 } else { 30 }
            if (($requested -or $expiring) -and ($now - $lastTokenAttempt).TotalSeconds -ge $minGap) {
                $lastTokenAttempt = $now
                try {
                    $token = & $GetToken
                    if ($requested -and $token -eq $current) {
                        # Graph rejected a token the cache still considers valid: a revoked session or a sign-in-frequency policy.
                        if (++$staleWhileRequested -ge 2 -and $Reauthenticate) {
                            Write-Log 'Graph keeps rejecting the cached token - signing in again.' -Level WARN
                            & $Reauthenticate
                            $token = & $GetToken
                            $staleWhileRequested = 0
                        }
                    }
                    if ($token -ne $current -or $requested) { $Engine.SetAccessToken($token); $current = $token }
                }
                catch { Write-Log ('Token refresh failed: ' + $_.Exception.Message) -Level WARN }
            }
            if (($now - $lastProgress).TotalSeconds -ge $ProgressSeconds) {
                Write-LoadProgress -EngineStatus $Engine.GetStatus() -Tracker $tracker
                $lastProgress = $now
            }
            if ($OnTick) { & $OnTick }
            if (-not $stopping -and (Test-StopRequested)) {
                $stopping = $true
                Write-Log 'Stop requested: stopping the download. The searches that have finished are kept; the next run resumes this load.' -Level WARN
                $Engine.RequestStop()
            }
        }
    }
    finally {
        if (-not $task.IsCompleted) {
            Write-Log 'Stopping - letting in-flight SQL batches finish. Progress is saved; run the same command to resume.' -Level WARN
            $Engine.RequestStop()
            try { [void] $task.Wait([timespan]::FromSeconds(90)) } catch { Write-Verbose "The engine stopped with: $($_.Exception.Message)" }
        }
        foreach ($line in $Engine.DrainLog()) { Write-LogLine $line }
        $script:CurrentGraphToken = $current
    }
    if ($task.IsFaulted -and -not $stopping) {
        $ex = $task.Exception.GetBaseException()
        if ($ex.InnerException) { $ex = $ex.InnerException }
        throw $ex
    }
    return $Engine.GetStatus()
}

# ===========================================================================
# One source's load
# ===========================================================================

function Invoke-SourceDownload {
    param([Parameter(Mandatory)] $SourceRow, [Parameter(Mandatory)][datetime] $Start, [Parameter(Mandatory)][datetime] $End, [string[]] $Lanes, [int] $LoadId)
    $o = [AuditSearch.EngineOptions]::new()
    if ($GraphBaseUrl) { $o.GraphBaseUrl = $GraphBaseUrl }
    $o.RangeStartUtc          = $Start
    $o.RangeEndUtc            = $End
    $o.Services               = [string[]] (ConvertTo-FilterList $SourceRow.Services)
    $o.RecordTypes            = [string[]] (ConvertTo-FilterList $SourceRow.RecordTypes)
    $o.Operations             = [string[]] (ConvertTo-FilterList $SourceRow.Operations)
    $o.SearchNamePrefix       = 'AuditSearch ' + $SourceRow.SourceKey
    if ($Lanes -and $Lanes.Count -gt 0) { $o.LaneRecordTypes = [string[]] $Lanes }
    # The source's merged loads of the 14 days before this load's own range, newest first: the busiest of them sizes
    # this load's searches. Counted from the range, not from today, so each piece of a long first load is sized
    # from the pieces before it. None there (a source switched on again after weeks): its latest merged load.
    $prev = Invoke-Sql -As Table -Parameters @{ '@s' = $SourceRow.SourceKey; '@e' = $End } -Sql @'
SELECT DATEDIFF(MINUTE, RangeStartUtc, RangeEndUtc) / 60.0 AS Hours, RowsStaged AS Records, RangeEndUtc
FROM audit.Load
WHERE SourceKey = @s AND MergedUtc IS NOT NULL AND RowsStaged IS NOT NULL AND RangeEndUtc >= DATEADD(DAY, -14, @e) AND RangeEndUtc <= @e
ORDER BY RangeEndUtc DESC;
'@
    if ($prev.Rows.Count -eq 0) {
        $prev = Invoke-Sql -As Table -Parameters @{ '@s' = $SourceRow.SourceKey } -Sql @'
SELECT TOP (1) DATEDIFF(MINUTE, RangeStartUtc, RangeEndUtc) / 60.0 AS Hours, RowsStaged AS Records, RangeEndUtc
FROM audit.Load
WHERE SourceKey = @s AND MergedUtc IS NOT NULL AND RowsStaged IS NOT NULL
ORDER BY RangeEndUtc DESC;
'@
    }
    $ratio = Get-ReportedCountRatio -SourceKey $SourceRow.SourceKey
    # Records an hour as Microsoft counts them, which is what a search is sized by: a source whose downloads come
    # to two thirds of the count is searched in windows two thirds as long.
    $rate = Get-BusiestRate -Loads @($prev.Rows)
    if ($null -ne $rate -and $ratio -gt 0) { $rate = $rate / $ratio }
    $target = $TargetRecordsPerWindow
    if ($AutoRecordsPerSearch) {
        $rangeHours = ($End - $Start).TotalHours
        $newHours = if ($prev.Rows.Count -gt 0) { [Math]::Max(1.0, ($End - [datetime] $prev.Rows[0].RangeEndUtc).TotalHours) } else { $rangeHours }
        $used = [int] (Invoke-Sql -As Scalar -Sql 'SELECT COUNT(*) FROM audit.SearchSubmission WHERE SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME())')
        $sources = [int] (Invoke-Sql -As Scalar -Sql 'SELECT COUNT(*) FROM audit.Source WHERE Enabled = 1')
        $expected = if ($null -ne $rate) { $rate * $rangeHours } else { $null }
        $target = Get-AutoSearchSize -ExpectedRecords $expected -NewHours $newHours -Budget $MaxSubmissionsPer24h -Used $used -Lanes $MaxQueriesInFlight -Sources $sources
        Write-Log ('{0}: a search is sized for {1:N0} records, chosen by the load (RecordsPerSearch is not set): {2}, {3} of the day''s {4} searches used.' -f
                   $SourceRow.SourceKey, $target, $(if ($null -ne $expected) { 'about {0:N0} records expected by Microsoft''s count' -f $expected } else { 'nothing known of the source yet' }), $used, $MaxSubmissionsPer24h)
    }
    $first = $InitialWindowHours
    if ($null -ne $rate) {
        $first = Get-FirstWindowSpan -LastHours 1 -LastRecords ([long] [Math]::Ceiling($rate)) -TargetRecords $target -Default $InitialWindowHours
        $o.SeedRecordsPerHour = $rate
    }
    $o.InitialWindowHours     = $first
    $o.ReportedCountRatio     = $ratio
    $o.TargetRecordsPerWindow = $target
    $o.MaxQueriesInFlight     = $MaxQueriesInFlight
    $o.MaxSubmissionsPer24h   = $MaxSubmissionsPer24h
    $o.QueryTimeoutMinutes    = $QueryTimeoutMinutes
    $o.InitialDownloadStreams = [math]::Min($InitialDownloadStreams, $MaxDownloadStreams)
    $o.MaxDownloadStreams     = $MaxDownloadStreams
    $o.SqlWriters             = $SqlWriters
    $o.BatchRows              = $BatchRows
    $o.PageSize               = $PageSize
    # The searches earlier loads submitted in the last 24 hours: their windows are gone, the budget is not.
    $prior = Invoke-Sql -As Table -Sql 'SELECT SubmittedUtc FROM audit.SearchSubmission WHERE SubmittedUtc >= DATEADD(HOUR, -24, SYSUTCDATETIME())'
    $o.PriorSubmissionsUtc = [datetime[]] @($prior.Rows | ForEach-Object { [datetime]::SpecifyKind($_.SubmittedUtc, [DateTimeKind]::Utc) })

    $store = [AuditSearch.SqlWindowStore]::new($script:SqlConnStr, '[audit].[LoadWindow]')
    $store.FieldPathTable = '[audit].[LoadFieldPath]'
    $sink  = [AuditSearch.SqlBatchSink]::new($script:SqlConnStr, '[audit].[LoadStage]')
    $engine = [AuditSearch.BackfillEngine]::new($o, $store, $sink, $null)
    $engine.SetAccessToken($script:CurrentGraphToken)

    $started = [datetime]::UtcNow
    $scan = New-FieldScan -SourceKey $SourceRow.SourceKey -LoadId $LoadId
    try { $final = Wait-LoadEngine -Engine $engine -Label ($SourceRow.SourceKey + ':') -GetToken { Get-GraphAccessToken } -Reauthenticate { if (-not $AccessToken) { Connect-AuditGraph } } -OnTick { Step-FieldScan -Scan $scan } }
    finally { $engine.Dispose(); Stop-FieldScan -Scan $scan }

    # Kept when the download is whole. A stopped load is resumed and counts its searches again from the start: kept
    # now, they would count twice.
    if (-not $script:StopNow) { Save-ReportedCountRatio -SourceKey $SourceRow.SourceKey -Ratio $final.ReportedCountRatio }

    $elapsed = [datetime]::UtcNow - $started
    Write-Log ('{0}: download {6} {1}: {2:N0} rows written ({3:N0}/s), {4:N0} searches, {5} throttled requests.' -f $SourceRow.SourceKey,
               (Format-Duration $elapsed), $final.RowsWritten, ($final.RowsWritten / [math]::Max(1, $elapsed.TotalSeconds)),
               $final.Submissions, ($final.PageThrottles + $final.SubmitThrottles), $(if ($script:StopNow) { 'stopped as asked after' } else { 'finished in' }))
    if ($final.TruncatedValues -gt 0) { Write-Log "$($final.TruncatedValues) oversized field value(s) were cut to fit their columns. The raw JSON keeps them whole." -Level WARN }
    if ($final.SkippedRecords -gt 0)  { Write-Log "$($final.SkippedRecords) record(s) had no id or no time and were skipped." -Level WARN }
    return $final
}

function Test-WindowMergeDue {
    <# Whether the windows that have landed and wait to be merged are worth a round now: enough records, or waiting long enough. Pure, for the tests. #>
    param([long] $Rows, [int] $Windows, [int] $WaitedSeconds, [long] $MinRows = 100000, [int] $MaxWaitSeconds = 60)
    if ($Windows -le 0) { return $false }
    return ($Rows -ge $MinRows) -or ($WaitedSeconds -ge $MaxWaitSeconds)
}

function New-FieldScan {
    <#
        The work done on the load's windows while the rest still download, on a connection of its own, one job at
        a time: each window that has landed is looked through for new fields (audit.usp_DiscoverShredField
        @WindowId, which reads the fields the engine counted and adds a column for a new one), and the windows
        looked through are merged into the record table in rounds (audit.usp_MergeAuditSearchLoad @Partial = 1).
        The load's own merge then has only the last windows left. A failure is logged and leaves the rest to that
        merge, which does all of it, as it always did.

        Off without row versioning (read committed snapshot): the jobs read the stage table the download is
        writing, and would wait on its writers and they on the jobs. The installer turns row versioning on.
        The setting MergeDuringDownload = 0 keeps the field scan and leaves the merging to the end.
    #>
    param([Parameter(Mandatory)][string] $SourceKey, [int] $LoadId, [int] $IdleSeconds = 5)
    $scan = @{ SourceKey = $SourceKey; LoadId = $LoadId; Run = $null; Kind = $null; Window = $null; Next = [datetime]::MinValue; IdleSeconds = $IdleSeconds
               Off = $false; Merge = $true; Scanned = 0; Records = 0L; Rounds = 0; Deadlocks = 0 }
    try {
        $rcsi = [int] (Invoke-Sql -As Scalar -Sql 'SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE database_id = DB_ID()')
        if ($rcsi -ne 1) {
            $scan.Off = $true
            Write-Log 'Row versioning is off in this database, so the windows are scanned and merged when the download ends, not during it. Install-AuditSearch.ps1 turns it on (run it while no load runs).' -Level WARN
        }
        elseif ([int] (Invoke-Sql -As Scalar -Sql "SELECT audit.SettingInt(N'MergeDuringDownload', 1)") -eq 0) {
            $scan.Merge = $false
            Write-Log 'MergeDuringDownload is 0: the windows are merged when the download ends.'
        }
    }
    catch { $scan.Off = $true; Write-Log ('The work during the download is off, left to the merge: ' + $_.Exception.Message) -Level WARN }
    return $scan
}

function Step-FieldScan {
    <# One look: a finished job is reported, and the next started (a window to scan first, else a round to merge). #>
    param([Parameter(Mandatory)][hashtable] $Scan)
    if ($Scan.Off) { return }
    if ($Scan.Run) {
        foreach ($m in $Scan.Run.Drain()) { Write-Log ('SQL: ' + $m) -Level $(if ($m -like 'Window merge:*') { 'INFO' } else { 'DEBUG' }) }
        if (-not $Scan.Run.Task.IsCompleted) { return }
        if ($Scan.Run.Task.IsFaulted) {
            $what = if ($Scan.Kind -eq 'scan') { 'Field scan of window {0}' -f $Scan.Window.WindowId } else { 'Merging windows during the download' }
            $ex = $Scan.Run.Task.Exception.GetBaseException()
            if ((Test-DeadlockError $ex) -and $Scan.Deadlocks -lt 3) {
                # A deadlock's victim left nothing behind: the same window or round is picked up again by the next look.
                $Scan.Deadlocks++
                Write-Log ('{0} was stopped by SQL Server as the victim of a deadlock ({1} of 3 allowed in this load); it is done again. {2}' -f $what, $Scan.Deadlocks, $ex.Message) -Level WARN
            }
            else {
                Write-Log ('{0} failed, left to the merge at the end: {1}' -f $what, $ex.Message) -Level WARN
                $Scan.Off = $true
            }
        }
        elseif ($Scan.Kind -eq 'scan') {
            $Scan.Scanned++; $Scan.Records += $Scan.Window.Rows
            Write-Log ('Fields of window {0} ({1:N0} records) scanned in {2}, during the download: {3} window(s) so far.' -f $Scan.Window.WindowId, $Scan.Window.Rows, (Format-Duration ([datetime]::UtcNow - $Scan.Run.StartedUtc)), $Scan.Scanned) -Level DEBUG
        }
        else { $Scan.Rounds++ }
        $Scan.Run = $null
        $Scan.Next = [datetime]::UtcNow     # a job has just ended: look for the next at once, not after the idle wait
        return
    }
    if ([datetime]::UtcNow -lt $Scan.Next) { return }
    $Scan.Next = [datetime]::UtcNow.AddSeconds($Scan.IdleSeconds)
    try {
        $t = Invoke-Sql -As Table -Sql @'
SELECT TOP (1) w.WindowId, ISNULL(w.RowsLoaded, 0) AS Rows
FROM audit.LoadWindow AS w
WHERE w.Status = 'Loaded'
  AND NOT EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = w.WindowId AND f.Attempt = w.Attempts)
ORDER BY w.WindowId;
'@
        if ($t.Rows.Count -gt 0) {
            $Scan.Window = @{ WindowId = [long] $t.Rows[0].WindowId; Rows = [long] $t.Rows[0].Rows }
            $key = $Scan.SourceKey.Replace("'", "''")
            $load = if ($Scan.LoadId) { [string] $Scan.LoadId } else { 'NULL' }
            $Scan.Kind = 'scan'
            $Scan.Run = [AuditSearch.SqlProgressRun]::Start($script:SqlConnStr, ("EXEC audit.usp_DiscoverShredField @SourceKey = '{0}', @LoadId = {1}, @WindowId = {2};" -f $key, $load, $Scan.Window.WindowId), 0)
            return
        }
        if (-not $Scan.Merge) { return }
        $w = Invoke-Sql -As Table -Sql @'
SELECT COUNT(*) AS Windows, ISNULL(SUM(ISNULL(w.RowsLoaded, 0)), 0) AS Rows,
       ISNULL(DATEDIFF(SECOND, MIN(ISNULL(w.CompletedUtc, w.UpdatedUtc)), SYSUTCDATETIME()), 0) AS Waited
FROM audit.LoadWindow AS w
WHERE w.Status = 'Loaded' AND (w.MergedAttempt IS NULL OR w.MergedAttempt <> w.Attempts)
  AND EXISTS (SELECT 1 FROM audit.LoadFieldScan AS f WHERE f.WindowId = w.WindowId AND f.Attempt = w.Attempts);
'@
        if (Test-WindowMergeDue -Rows ([long] $w.Rows[0].Rows) -Windows ([int] $w.Rows[0].Windows) -WaitedSeconds ([int] $w.Rows[0].Waited)) {
            $Scan.Kind = 'merge'
            $Scan.Run = [AuditSearch.SqlProgressRun]::Start($script:SqlConnStr, 'EXEC audit.usp_MergeAuditSearchLoad @Partial = 1;', 0)
        }
    }
    catch { Write-Log ('The work during the download stopped, left to the merge at the end: ' + $_.Exception.Message) -Level WARN; $Scan.Off = $true }
}

function Stop-FieldScan {
    <# At the download's end: the job that is running is let finish (its messages logged); the load's merge does the rest. #>
    param([Parameter(Mandatory)][hashtable] $Scan)
    if ($Scan.Run) {
        if ($Scan.Kind -eq 'merge') { Write-Log 'Waiting for the round of windows being merged to finish...' }
        while (-not $Scan.Run.Task.IsCompleted) { Start-Sleep -Milliseconds 500; foreach ($m in $Scan.Run.Drain()) { Write-Log ('SQL: ' + $m) -Level $(if ($m -like 'Window merge:*') { 'INFO' } else { 'DEBUG' }) } }
        Step-FieldScan -Scan $Scan
    }
    if ($Scan.Scanned -gt 0) { Write-Log ('{0:N0} record(s) of {1} window(s) scanned for new fields, and {2} round(s) of windows merged, during the download; the merge does the rest.' -f $Scan.Records, $Scan.Scanned, $Scan.Rounds) }
}

function Complete-Load {
    <# Downloads what is left of a load and merges it. Throws when a window failed: the load stays for the next run. #>
    param([Parameter(Mandatory)] $SourceRow, [Parameter(Mandatory)] $Load)
    if (-not $Load.Downloaded) {
        Initialize-GraphSession
        $final = Invoke-SourceDownload -SourceRow $SourceRow -Start $Load.Start -End $Load.End -Lanes $Load.Lanes -LoadId $Load.LoadId
        if ($script:StopNow) {
            Write-Log ('Load {0} ({1}) is stopped part-way through its download, as asked. The next run resumes it.' -f $Load.LoadId, $SourceRow.SourceKey) -Level WARN
            return
        }
        if ($final.WindowsFailed -gt 0) {
            throw "$($final.WindowsFailed) window(s) of load $($Load.LoadId) ($($SourceRow.SourceKey)) failed after retries. The next run resumes this load and retries them."
        }
        Invoke-Sql -Sql 'UPDATE audit.Load SET DownloadedUtc = SYSUTCDATETIME() WHERE LoadId = @id' -Parameters @{ '@id' = $Load.LoadId }
    }
    Invoke-MergeWithProgress -LoadId $Load.LoadId
    Invoke-SearchIndexCompress
}

function Invoke-SearchIndexCompress {
    <#
        After a merge: the records it added are compressed in the search columnstore now, not when SQL Server's
        background task gets to them, since every search reads that index first. Online, and never the reason a
        load fails: an error is logged and the run goes on.
    #>
    try { Invoke-Sql -TimeoutSeconds 0 -Sql "IF OBJECT_ID(N'audit.usp_CompressSearchIndex', N'P') IS NOT NULL EXEC audit.usp_CompressSearchIndex;" }
    catch { Write-Log ('The search index was not compressed after this load (searches work, more slowly, until SQL Server compresses it itself): ' + $_.Exception.GetBaseException().Message) -Level WARN }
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

function Write-MergeCoreCount {
    <# How many cores the merge may use, in the log: a merge on one core (a server kept at MAXDOP 1) is slow for that reason. #>
    try {
        $row = [string] (Invoke-Sql -As Scalar -Sql @'
DECLARE @cpus INT = 0;   -- needs VIEW SERVER STATE; 0 when the account cannot see it
BEGIN TRY SELECT @cpus = cpu_count FROM sys.dm_os_sys_info; END TRY BEGIN CATCH END CATCH;
SELECT CONCAT(CAST((SELECT value FROM sys.database_scoped_configurations WHERE name = N'MAXDOP') AS INT), N'|',
              CAST((SELECT value_in_use FROM sys.configurations WHERE name = N'max degree of parallelism') AS INT), N'|', @cpus);
'@)
        $db, $server, $cpus = $row.Split('|') | ForEach-Object { [int] $_ }
        $text = Format-MaxDop -Database $db -Server $server -Cpus $cpus
        Write-Log $text -Level $(if ($text -match 'one core') { 'WARN' } else { 'INFO' })
    }
    catch { Write-Log ('Could not read how many cores the merge may use: ' + $_.Exception.Message) -Level DEBUG }
}

function Invoke-MergeWithProgress {
    <#
        The merge, with its steps logged as it reaches them and a line every HeartbeatSeconds while one runs, so a
        merge of millions of records never looks like a hung run. Each step is also written to the load's row for
        Admin > Health. Its errors are thrown as Invoke-Sql throws them.

        A merge that SQL Server stops as the victim of a deadlock is run again, up to MaxAttempts times in all:
        the merge is one transaction, so a stopped one has left nothing behind. It is run again on one core
        (the database's MAXDOP set to 1 for that merge, and put back after it): a deadlock that names
        "communication buffer" is between the threads of one query, comes back at the same place however often
        the merge is repeated, and cannot happen on one core.
    #>
    param([int] $LoadId = 0, [int] $HeartbeatSeconds = 15, [int] $MaxAttempts = 4, [int] $RetryWaitSeconds = 30,
          [string] $Sql = 'EXEC audit.usp_MergeAuditSearchLoad;')
    Write-Log 'Merging the load into the record table...'
    Write-Log 'Ctrl+C during a merge throws the merge away. To stop without losing it, run Start-AuditSearch.ps1 -Stop in another window: the run stops when this merge is done.'
    Write-MergeCoreCount
    $serial = $false
    try {
        for ($attempt = 1; ; $attempt++) {
            $ex = Invoke-MergeAttempt -LoadId $LoadId -HeartbeatSeconds $HeartbeatSeconds -Sql $Sql
            if (-not $ex) { return }
            if ($attempt -ge $MaxAttempts -or -not (Test-DeadlockError $ex)) { throw $ex }
            $wait = $RetryWaitSeconds * $attempt
            Write-Log ('The merge was stopped by SQL Server as the victim of a deadlock (attempt {0} of {1}); nothing of it was kept. Running it again on one core in {2} s. {3}' -f $attempt, $MaxAttempts, $wait, $ex.Message) -Level WARN
            Start-Sleep -Seconds $wait
            if (-not $serial) { $serial = Enter-SerialMerge }
        }
    }
    finally { if ($serial) { Restore-DatabaseMaxDop } }
}

function Enter-SerialMerge {
    <#
        Sets the database's MAXDOP to 1 for a merge run again after a deadlock, and notes the value to put back in
        audit.PipelineSetting (MaxDopToRestore) first, so a run that is killed meanwhile has it put back by the
        next. True when the database is now at 1 by this call. Never throws: an account that may not change the
        setting has the merge run again as it was.
    #>
    try {
        $now = [int] (Invoke-Sql -As Scalar -Sql "SELECT CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'MAXDOP'")
        if ($now -eq 1) { Write-Log 'The database is at MAXDOP 1 already: the merge is run again as it is.'; return $false }
        Invoke-Sql -Sql @'
MERGE audit.PipelineSetting AS t USING (SELECT N'MaxDopToRestore' AS Name, @v AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@ -Parameters @{ '@v' = [string] $now }
        Invoke-Sql -Sql 'ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;'
        Write-Log ("The database's MAXDOP is set to 1 for this merge (it was $now) and is put back when the merge ends. Searches run on one core meanwhile.") -Level WARN
        return $true
    }
    catch {
        Write-Log ('The database''s MAXDOP could not be set to 1, so the merge is run again as it was: ' + $_.Exception.GetBaseException().Message) -Level WARN
        try { Invoke-Sql -Sql "DELETE FROM audit.PipelineSetting WHERE Name = N'MaxDopToRestore';" } catch { Write-Verbose $_.Exception.Message }
        return $false
    }
}

function Restore-DatabaseMaxDop {
    <#
        Puts back the database's MAXDOP noted by Enter-SerialMerge, at the merge's end and at the start of every
        run (for a run that was killed during such a merge). Nothing to do when nothing is noted. Never throws.
    #>
    try {
        $v = Invoke-Sql -As Scalar -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'MaxDopToRestore'"
        if ($null -eq $v -or $v -is [DBNull]) { return }
        $n = 0
        if ([int]::TryParse([string] $v, [ref] $n) -and $n -ge 0 -and $n -le 64) {
            Invoke-Sql -Sql "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = $n;"
            Write-Log "The database's MAXDOP is put back to $n."
        }
        Invoke-Sql -Sql "DELETE FROM audit.PipelineSetting WHERE Name = N'MaxDopToRestore';"
    }
    catch { Write-Log ('The database''s MAXDOP could not be put back; it stays at 1 until the next run, or Install-AuditSearch.ps1 -DatabaseMaxDop: ' + $_.Exception.GetBaseException().Message) -Level ERROR }
}

function Test-DeadlockError {
    <# True for SQL Server's error 1205, the deadlock victim, as itself or as the cause of another error. Pure. #>
    param($Exception)
    for ($e = $Exception; $e; $e = $e.InnerException) {
        if ($e.PSObject.Properties['Number'] -and $e.Number -eq 1205) { return $true }
        if ("$($e.Message)" -match 'chosen as the deadlock victim') { return $true }
    }
    return $false
}

function Invoke-MergeAttempt {
    <# One run of the merge with its progress logged. Returns the error it ended with, or nothing when it finished. #>
    param([int] $LoadId = 0, [int] $HeartbeatSeconds = 15, [Parameter(Mandatory)][string] $Sql)
    $run = [AuditSearch.SqlProgressRun]::Start($script:SqlConnStr, $Sql, 0)
    $step = 'starting'
    $stepAt = $run.StartedUtc
    $rows0 = Get-MergeRowCount     # before the merge writes: what it adds is counted from here
    $adding = 0L
    if ($LoadId) { Set-MergeStep -LoadId $LoadId -Step $step -Started }
    $last = [datetime]::UtcNow
    $told = $script:StopNow
    # Polled, not waited on: Task.Wait throws on a fault, which would skip the last messages and wrap the error.
    while (-not $run.Task.IsCompleted) {
        Start-Sleep -Milliseconds 1000
        if (-not $told -and (Test-StopRequested)) {
            $told = $true
            Write-Log 'Stop requested: this merge finishes first (stopping it now would throw it away), then the run stops.' -Level WARN
        }
        foreach ($m in $run.Drain()) {
            Write-Log ('SQL: ' + $m)
            if ($m -like 'Merge step*' -or $m -like 'Merge waiting*') {
                $step = $m; $stepAt = [datetime]::UtcNow
                if ($m -match '^Merge step 4 of 5: adding ([\d,]+) new record') { $adding = [long] ($Matches[1] -replace ',', '') }
                if ($LoadId) { Set-MergeStep -LoadId $LoadId -Step $m }
            }
        }
        if (([datetime]::UtcNow - $last).TotalSeconds -ge $HeartbeatSeconds) {
            $written = if ($rows0 -and $step -match '^Merge step [45] of 5') { Format-MergeWritten -Step $step -Before $rows0 -Now (Get-MergeRowCount) -Adding $adding } else { $null }
            Write-Log (Format-MergeHeartbeat -Elapsed ([datetime]::UtcNow - $run.StartedUtc) -InStep ([datetime]::UtcNow - $stepAt) -Step $step -Written $written)
            $last = [datetime]::UtcNow
        }
    }
    foreach ($m in $run.Drain()) { Write-Log ('SQL: ' + $m) }
    if ($run.Task.IsFaulted) { return $run.Task.Exception.GetBaseException() }
    Write-Log ('Merge finished in {0}.' -f (Format-Duration ([datetime]::UtcNow - $run.StartedUtc)))
}

function Format-MergeHeartbeat {
    <# The merge's line every few seconds: how long it has run, and how long it has been on the step it is on. Pure. #>
    param([Parameter(Mandatory)][timespan] $Elapsed, [Parameter(Mandatory)][timespan] $InStep, [string] $Step, [string] $Written)
    $at = if ($Step -match '^Merge (step \d+ of \d+)') { $Matches[1] } elseif ($Step -like 'Merge waiting*') { 'waiting for another merge' } else { 'starting' }
    $what = if ($Step -match '^Merge step \d+ of \d+: (.+?)(?: \(\d+ s so far\))?\.?$') { ' (' + $Matches[1] + ')' } else { '' }
    $tail = if ($Written) { $Written } else { 'each step prints its counts when it ends' }
    return 'Merge running for {0} | {1}{2} for {3} | {4}' -f (Format-Duration $Elapsed), $at, $what, (Format-Duration $InStep), $tail
}

function Get-MergeRowCount {
    <#
        Rows in the record table and in the sources' field tables as SQL Server counts them now, the merge's
        uncommitted rows included, on a connection of its own. $null when it cannot be read (the account lacks
        VIEW DATABASE STATE, or the merge holds a table's definition): the heartbeat then says what it always said.
    #>
    try {
        $t = Invoke-Sql -As Table -TimeoutSeconds 5 -Sql @'
SET LOCK_TIMEOUT 1000; SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SELECT ISNULL(SUM(CASE WHEN s.name = N'audit' THEN ps.row_count END), 0) AS Records,
       ISNULL(SUM(CASE WHEN s.name = N'shred' AND t.name NOT LIKE N'%[_][_]%' THEN ps.row_count END), 0) AS Fields,
       ISNULL(SUM(CASE WHEN s.name = N'shred' AND t.name LIKE N'%[_][_]%' THEN ps.row_count END), 0) AS Lists
FROM sys.dm_db_partition_stats AS ps
JOIN sys.tables AS t ON t.object_id = ps.object_id
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
WHERE ps.index_id IN (0, 1) AND ((s.name = N'audit' AND t.name = N'AuditRecord') OR s.name = N'shred');
'@
        $r = $t.Rows[0]
        return @{ Records = [long] $r.Records; Fields = [long] $r.Fields; Lists = [long] $r.Lists }
    }
    catch { return $null }
}

function Format-MergeWritten {
    <# What the merge has written so far in the step it is on, from two row counts. $null when there is nothing to say. Pure. #>
    param([string] $Step, [hashtable] $Before, [hashtable] $Now, [long] $Adding = 0)
    if (-not $Before -or -not $Now) { return $null }
    $of = if ($Adding -gt 0) { ' of {0:N0}' -f $Adding } else { '' }
    if ($Step -match '^Merge step 4 of 5') {
        return ('{0:N0}{1} record(s) written so far' -f [Math]::Max(0L, $Now.Records - $Before.Records), $of)
    }
    if ($Step -match '^Merge step 5 of 5') {
        return ('{0:N0} list row(s), then {1:N0}{2} record(s) made searchable so far' -f [Math]::Max(0L, $Now.Lists - $Before.Lists), [Math]::Max(0L, $Now.Fields - $Before.Fields), $of)
    }
    return $null
}

function Set-MergeStep {
    <#
        The merge's step on the load's row, for Admin > Health, on a connection of its own (the merge's writes are not
        seen until it commits). Never stops the merge: a row the merge has locked at its end is left as it was.
    #>
    param([Parameter(Mandatory)][int] $LoadId, [Parameter(Mandatory)][string] $Step, [switch] $Started)
    try {
        Invoke-Sql -TimeoutSeconds 10 -Sql @'
SET LOCK_TIMEOUT 2000;
UPDATE audit.Load SET MergeStep = LEFT(@step, 400), MergeStepUtc = SYSUTCDATETIME(),
                      MergeStartedUtc = CASE WHEN @started = 1 THEN SYSUTCDATETIME() ELSE MergeStartedUtc END
WHERE LoadId = @id AND MergedUtc IS NULL;
'@ -Parameters @{ '@step' = $Step; '@id' = $LoadId; '@started' = [int] [bool] $Started }
    }
    catch { Write-Log ('Health was not told the merge''s step: ' + $_.Exception.Message) -Level WARN }
}

function Get-PendingLoad {
    $pending = Invoke-Sql -As Table -Sql 'SELECT TOP (1) LoadId, SourceKey, RangeStartUtc, RangeEndUtc, DownloadedUtc, Lanes FROM audit.Load WHERE MergedUtc IS NULL ORDER BY LoadId'
    if ($pending.Rows.Count -eq 0) { return $null }
    $p = $pending.Rows[0]
    return [pscustomobject]@{
        LoadId = [int] $p.LoadId; SourceKey = [string] $p.SourceKey
        Start = [datetime]::SpecifyKind($p.RangeStartUtc, [DateTimeKind]::Utc)
        End = [datetime]::SpecifyKind($p.RangeEndUtc, [DateTimeKind]::Utc)
        Downloaded = $p.DownloadedUtc -isnot [DBNull]
        Lanes = if ($p.Lanes -is [DBNull]) { [string[]] @() } else { [string[]] @(ConvertTo-FilterList $p.Lanes) }   # resumed with the types it started with
    }
}

function New-SourceLoad {
    param([Parameter(Mandatory)] $SourceRow, [Parameter(Mandatory)][datetime] $NowUtc)
    $last = Invoke-Sql -As Table -Parameters @{ '@s' = $SourceRow.SourceKey } -Sql @'
SELECT TOP (1) RangeStartUtc, RangeEndUtc, StartedUtc, MergedUtc, RowsStaged
FROM audit.Load WHERE SourceKey = @s AND MergedUtc IS NOT NULL ORDER BY RangeEndUtc DESC;
'@
    $cutoff = [datetime]::SpecifyKind((Invoke-Sql -As Scalar -Sql 'SELECT audit.RetentionCutoffUtc()'), [DateTimeKind]::Utc)
    $base = $null; $loaded = $null; $lastHours = $null; $lastRecords = $null; $took = 0.0
    if ($last.Rows.Count -gt 0) {
        $l = $last.Rows[0]
        $base = [datetime] $l.RangeEndUtc; $loaded = [datetime] $l.StartedUtc
        $took = ([datetime] $l.MergedUtc - [datetime] $l.StartedUtc).TotalHours   # what the next load is expected to take
        $lastHours = ([datetime] $l.RangeEndUtc - [datetime] $l.RangeStartUtc).TotalHours
        $lastRecords = if ($l.RowsStaged -is [DBNull]) { 0 } else { [long] $l.RowsStaged }
    }
    $chunk = Get-LoadSpan -LastHours $lastHours -LastRecords $lastRecords -TargetRecords $TargetRecordsPerLoad
    $firstDays = Get-FirstLoadSetting
    $busy = Get-BusySetting
    $back = Get-SourceLookback -LookbackHours $LookbackHours -BusyLookbackHours $busy.Hours -BusyRecordsPerDay $busy.RecordsPerDay -LastHours $lastHours -LastRecords $lastRecords
    if ($back -ne $LookbackHours) {
        Write-Log ('{0}: a busy source (~{1:N0} records a day in its last load): reads back {2} h for late records, not {3} h (BusyLookbackHours).' -f
                   $SourceRow.SourceKey, ([double] $lastRecords / $lastHours * 24), $back, $LookbackHours)
    }
    $skipTo = if ($SourceRow.SkipToUtc -is [DBNull] -or $null -eq $SourceRow.SkipToUtc) { $null } else { [datetime] $SourceRow.SkipToUtc }
    $range = Resolve-LoadRange -BaseEndUtc $base -NowUtc $NowUtc -RetentionCutoffUtc $cutoff -LookbackHours $back -BaseLoadedUtc $loaded -MaxLoadHours $chunk -FirstLoadDays $firstDays -ExpiryMarginHours $took -NotBeforeUtc $skipTo
    $atBoundary = Resolve-LoadRange -BaseEndUtc $base -NowUtc $NowUtc -RetentionCutoffUtc $cutoff -LookbackHours $back -BaseLoadedUtc $loaded -MaxLoadHours $chunk -FirstLoadDays $firstDays -NotBeforeUtc $skipTo
    $unskipped = Resolve-LoadRange -BaseEndUtc $base -NowUtc $NowUtc -RetentionCutoffUtc $cutoff -LookbackHours $back -BaseLoadedUtc $loaded -MaxLoadHours $chunk -FirstLoadDays $firstDays -ExpiryMarginHours $took
    if ($range -and $unskipped -and $range.Start -gt $unskipped.Start) {
        Write-Log ('{0}: skips ahead to {1:yyyy-MM-dd HH:mm}Z (set with Set-AuditSearchSource.ps1 -StartDaysBack): {2:N0} h before it are left unloaded.' -f
                   $SourceRow.SourceKey, $range.Start, ($range.Start - $unskipped.Start).TotalHours) -Level WARN
    }
    if ($range -and $atBoundary -and $range.Start -gt $atBoundary.Start) {
        Write-Log ('{0}: starts at {1:yyyy-MM-dd HH:mm}Z, {2:N0} h past the retention boundary: the last load took {3}, and the hours before would be past the boundary by the time this one merges.' -f
                   $SourceRow.SourceKey, $range.Start, ($range.Start - $atBoundary.Start).TotalHours, (Format-Duration ([timespan]::FromHours($took))))
    }
    if (-not $range) {
        Write-Log ('{0}: nothing more to load, the data reaches {1:yyyy-MM-dd HH:mm}Z.' -f $SourceRow.SourceKey, $base)
        return $null
    }
    # Each record type on its own for a big load: expected from the last load's records an hour, unknown on a first.
    $hours = ($range.End - $range.Start).TotalHours
    $expected = if ($lastHours -gt 0) { [double] $lastRecords / $lastHours * $hours } else { $null }
    $types = [string[]] @(ConvertTo-FilterList $SourceRow.RecordTypes)
    $lanes = Get-LoadLane -RecordTypes $types -ExpectedRecords $expected -TargetRecords $TargetRecordsPerWindow -Mode $WindowPerRecordType -SpanHours $hours -Budget $MaxSubmissionsPer24h
    if ($lanes.Count -eq 0 -and $types.Count -eq 0 -and $WindowPerRecordType -eq 'Auto' -and ($null -eq $expected -or $expected -ge 2 * $TargetRecordsPerWindow)) {
        Write-SourceTypeHint -SourceRow $SourceRow
    }
    # Leftovers from a load whose merge committed but whose clean-up did not.
    Invoke-Sql -Sql 'TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow; TRUNCATE TABLE audit.LoadFieldScan; TRUNCATE TABLE audit.LoadFieldPath;'
    $laneText = if ($lanes.Count -gt 0) { $lanes -join ',' } else { [DBNull]::Value }
    $id = Invoke-Sql -As Scalar -Parameters @{ '@k' = $SourceRow.SourceKey; '@s' = $range.Start; '@e' = $range.End; '@f' = (Get-SourceFilterText $SourceRow); '@l' = $laneText } -Sql @'
INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter, Lanes) OUTPUT INSERTED.LoadId VALUES (@k, @s, @e, @f, @l);
'@
    $behind = ($NowUtc - $range.End).TotalHours
    if ($null -eq $base -and $behind -ge 1) {
        Write-Log ('{0}: first load, in pieces sized from what each piece finds; the first is {1:N0} h, to measure the source.' -f $SourceRow.SourceKey, ($range.End - $range.Start).TotalHours)
    }
    $note = if ($null -eq $base) { if ($firstDays -gt 0) { ", the first load, from $firstDays day(s) back at most (FirstLoadDays)" } else { ', the first load' } } elseif ($range.Start -lt $base) { ', the first {0:N0} h a lookback over data already loaded' -f ($base - $range.Start).TotalHours } else { '' }
    if ($behind -ge 1) { $note += ', {0:N0} h more behind it' -f $behind }
    Write-Log ('{0}: new load {1}: {2:yyyy-MM-dd HH:mm}Z -> {3:yyyy-MM-dd HH:mm}Z ({4:N0} h{5}).' -f $SourceRow.SourceKey, $id, $range.Start, $range.End,
               ($range.End - $range.Start).TotalHours, $note)
    if ($lanes.Count -gt 0) { Write-Log ('{0}: {1} record types, each searched on its own with windows sized for its own volume.' -f $SourceRow.SourceKey, $lanes.Count) }
    return [pscustomobject]@{ LoadId = [int] $id; SourceKey = [string] $SourceRow.SourceKey; Start = $range.Start; End = $range.End; Downloaded = $false; Lanes = $lanes }
}

function Write-SourceTypeHint {
    <#
        A big load of a source that filters by service only is one search for all its record types. It can be split
        by type once the source lists them: said here once a run, with the types its records of the last 90 days hold
        and the command that lists them. Not done for it, because a type the list leaves out would not be searched.
    #>
    param([Parameter(Mandatory)] $SourceRow)
    if (-not (Get-Variable -Name TypeHinted -Scope Script -ErrorAction SilentlyContinue)) { $script:TypeHinted = @{} }
    if ($script:TypeHinted[$SourceRow.SourceKey]) { return }
    $script:TypeHinted[$SourceRow.SourceKey] = $true
    $seen = Invoke-Sql -As Table -Parameters @{ '@s' = $SourceRow.SourceKey } -Sql @'
SELECT RecordType, COUNT_BIG(*) AS N FROM audit.AuditRecord
WHERE SourceKey = @s AND CreatedUtc >= DATEADD(DAY, -90, SYSUTCDATETIME()) AND RecordType IS NOT NULL
GROUP BY RecordType ORDER BY N DESC;
'@
    if ($seen.Rows.Count -lt 2) { return }
    $list = @($seen.Rows | ForEach-Object { [string] $_.RecordType }) -join ','
    Write-Log (('{0}: filters by service only, so a big load is one search for every record type. To search each type on its own, ' +
               'list the types (these are the ones its records of the last 90 days hold; a type not listed is no longer loaded): ' +
               'tools\Set-AuditSearchSource.ps1 -SqlServer <server> -SourceKey {0} -RecordTypes "{1}"') -f $SourceRow.SourceKey, $list)
}

# ===========================================================================
# Main
# ===========================================================================

function Invoke-Run {
    $sources = Get-EnabledSource
    $allRows = @((Invoke-Sql -As Table -Sql 'SELECT SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, Enabled, SkipToUtc FROM audit.Source').Rows)
    $failed = [System.Collections.Generic.List[string]]::new()
    # One "now" for the whole run: a source is done when it reaches this hour, however long the run takes.
    $runStart = [datetime]::UtcNow
    $deadline = if ($MaxRunHours -gt 0) { $runStart.AddHours($MaxRunHours) } else { $null }

    # A load a previous run left unfinished goes first, whichever source it is of: the window and stage tables
    # hold its rows, and no other load can start until it is merged.
    $pending = Get-PendingLoad
    if ($pending) {
        # A load not yet downloaded whose whole range lies before the point its source now skips to is dropped, not
        # finished: its searches and merge would be spent on time the source is leaving out. What its rounds
        # already merged stays.
        $skipRow = $allRows | Where-Object { $_.SourceKey -eq $pending.SourceKey } | Select-Object -First 1
        if ($skipRow -and -not $pending.Downloaded -and $skipRow.SkipToUtc -isnot [DBNull] -and $null -ne $skipRow.SkipToUtc -and $pending.End -le [datetime] $skipRow.SkipToUtc) {
            Write-Log ('Load {0} ({1}) of {2:yyyy-MM-dd HH:mm}Z -> {3:yyyy-MM-dd HH:mm}Z was not finished and lies before {4:yyyy-MM-dd HH:mm}Z, where the source now starts (-StartDaysBack): dropped.' -f
                       $pending.LoadId, $pending.SourceKey, $pending.Start, $pending.End, ([datetime] $skipRow.SkipToUtc)) -Level WARN
            Invoke-Sql -Parameters @{ '@id' = $pending.LoadId } -Sql @'
DELETE FROM audit.Load WHERE LoadId = @id AND MergedUtc IS NULL;
TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow; TRUNCATE TABLE audit.LoadFieldScan; TRUNCATE TABLE audit.LoadFieldPath;
'@
            $pending = $null
        }
    }
    if ($pending) {
        $row = $allRows | Where-Object { $_.SourceKey -eq $pending.SourceKey } | Select-Object -First 1
        if (-not $row) { throw "Load $($pending.LoadId) is of source '$($pending.SourceKey)', which audit.Source no longer has. Put the source back, or delete the load row and empty audit.LoadWindow and audit.LoadStage." }
        Write-Log ('Resuming load {0} ({1}): {2:yyyy-MM-dd HH:mm}Z -> {3:yyyy-MM-dd HH:mm}Z{4}.' -f $pending.LoadId, $pending.SourceKey, $pending.Start, $pending.End,
                   $(if ($pending.Downloaded) { ', already downloaded - merging' } else { '' }))
        if ($script:StopNow -or (Test-StopRequested)) { Write-Log 'Stopped as asked, before the unfinished load was taken up again.' -Level WARN; Clear-StopRequest; return }
        try { Complete-Load -SourceRow $row -Load $pending }
        catch {
            # Nothing else can load while this one holds the tables: stop here, loudly.
            throw "Load $($pending.LoadId) ($($pending.SourceKey)) did not finish: $($_.Exception.Message) No other source was loaded, because the unfinished load holds the load tables. Run the same command again."
        }
    }

    if ($sources.Count -eq 0) { Write-Log 'No source is enabled in audit.Source: nothing to load.' -Level WARN; return }
    # One load a source, in turn, until every source reaches this hour. A source far behind (the first load, or
    # after days off) is brought up oldest first in loads of bounded size, and the others are not kept waiting
    # behind it: each gets its turn every round.
    $todo = [System.Collections.ArrayList]::new(); [void] $todo.AddRange(@($sources))
    $outOfTime = $false; $blocked = $false; $stopped = [bool] $script:StopNow
    while ($todo.Count -gt 0 -and -not $outOfTime -and -not $blocked -and -not $stopped) {
        foreach ($s in @($todo)) {
            # Between loads is the safe place to stop: nothing is part-way.
            $script:StopChecked = [datetime]::MinValue
            if (Test-StopRequested) { $stopped = $true; break }
            if ($deadline -and [datetime]::UtcNow -ge $deadline) { $outOfTime = $true; break }
            try {
                Assert-SourceFilter -SourceRow $s
                $load = New-SourceLoad -SourceRow $s -NowUtc $runStart
                if (-not $load) { $todo.Remove($s); continue }
                Complete-Load -SourceRow $s -Load $load
            }
            catch {
                $failed.Add($s.SourceKey)
                $todo.Remove($s)
                Write-Log ('{0}: {1}' -f $s.SourceKey, $_.Exception.Message) -Level ERROR
                # Its unfinished load holds the load tables: the other sources wait for the next run.
                if (Get-PendingLoad) {
                    $waiting = @($todo | ForEach-Object SourceKey)
                    if ($waiting.Count -gt 0) { Write-Log ("Not finished this run, behind the unfinished load: $($waiting -join ', ').") -Level WARN }
                    $blocked = $true; break
                }
            }
        }
    }
    if ($outOfTime) {
        Write-Log ("The run's time limit ($MaxRunHours h) is reached with more to load for: $(@($todo | ForEach-Object SourceKey) -join ', '). The next run carries on from where each ends.") -Level WARN
    }
    if ($script:StopNow) { $stopped = $true }
    if ($stopped) { Clear-StopRequest }
    Show-LoadState
    if ($failed.Count -gt 0) { throw "These sources did not load: $($failed -join ', '). Run the same command again; it resumes." }
    if ($stopped) { Write-Log 'Stopped as asked. Nothing was lost: run the same command again and it carries on from here.' -Level WARN }
    else { Write-Log 'Load complete.' }
}

function Invoke-Main {
    if (-not $LogPath) { $LogPath = Join-Path (Get-Location) ('AuditSearchLoad_{0:yyyyMMdd_HHmmss}.log' -f [datetime]::UtcNow) }
    $script:LogFile = $LogPath
    Write-Log "Log file: $LogPath"

    Import-AuditSearchEngine 3>$null
    $script:SqlConnStr = New-SqlConnectionString
    if ($Status) {
        # Reads only: no schema run, no lock.
        try { Show-LoadState } catch { throw "Could not read the load state: $($_.Exception.GetBaseException().Message)" }
        return
    }
    if ($RequestStop) { Send-StopRequest; return }   # one row written: no lock, so it gets through while a run holds it
    # One run at a time: held to the end of the run, and let go in the finally below.
    $runLock = Enter-RunLock
    try {
        Initialize-AuditSearchDatabase
        Restore-DatabaseMaxDop
        Clear-StopRequest -AtStart
        Invoke-Run
    }
    finally { if ($runLock) { $runLock.Dispose() } }
}

# Dot-sourcing (tests) loads the functions without running anything.
if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-Main }
    catch {
        Write-Log $_.Exception.Message -Level ERROR
        exit 1
    }
}
