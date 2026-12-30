#Requires -Version 7.2
<#
.SYNOPSIS
    Adds a source, or changes one: which audit records the load asks Microsoft Purview for.

.DESCRIPTION
    A source is one row of audit.Source and one audit-search filter. This adds the row when -SourceKey is new and
    changes it when it exists. Safe to run again: a value not given keeps what the source has. With no change to
    make it shows the source and stops. -List shows every source and changes nothing.

    A source is a filter on at least one of:
      -Services      the workload the record names, such as Exchange or MicrosoftTeams
      -RecordTypes   Microsoft's record types (auditLogRecordType), such as ExchangeItem
      -Operations    exact operation names, such as FileDownloaded
    Record types and operations narrow a search; several values of one kind widen it. A source with record types
    takes one service at most. To empty a filter the source has, give it as '' (-Operations '').

    -StartDaysBack makes the source's next load start that many days back, skipping what lies before: for a
    source that is far behind, when the older days are not worth the searches. The skipped time stays unloaded;
    what is already loaded stays; a load of that source left part-way before that point is dropped at the next
    run. 0 takes the skip away. It has no effect once the source's data is past that point.

    -RequiredService keeps only the records whose own service is exactly this, checked when the load is merged.
    A service filter alone is not an exact test.

    -PersonalSites Exclude leaves out the records of personal (OneDrive) sites, those whose address is on the
    tenant's -my.sharepoint host, when the load is merged. Some activity on personal sites comes labelled with
    the SharePoint service, so the service alone cannot tell them apart. The SharePoint source has it on as installed.
    -PersonalSites Include keeps them. Either applies from the source's next load; records already held stay
    until audit.usp_RemoveLeftOutRecords is run.

    The intake rules. A source's first load reaches back 7 days at most, and a source keeps its records 30 days
    at most, unless -OverrideIntakeLimit is given. A source added here, or switched on here before it has ever
    been loaded, starts 7 days back (or where the installer's -FirstLoadDays or the retention boundary puts it,
    when that is nearer). -StartDaysBack on a source never loaded takes 1 to 7; more, or 0 where that reaches
    further back than 7 days, needs -OverrideIntakeLimit. A source that has data is not a first load: there
    -StartDaysBack takes any value, as before. The rules limit what this tool accepts; they change nothing a
    source already holds. Each override is written to the site's access log (Admin > Log, action Admin, path
    tools/Set-AuditSearchSource.ps1) with the account, what was asked and -OverrideReason, before it is applied.

    -RetentionDays keeps this source's records that many days, where that is shorter than the database's
    RetentionDays: 1 to 30, or up to 180 with -OverrideIntakeLimit. The database's RetentionDays stays the outer
    boundary: a source's value above it is read as the database's. 0 takes the source's own value away, and it
    follows the database's again. It needs a database that has the per-source retention column: run
    Install-AuditSearch.ps1 first.

    A -RetentionDays shorter than the source is kept now deletes records: the next purge, at the end of the next
    pipeline run, deletes for good every one older than that. So it is refused, with nothing changed, until
    -DeleteOlderRecords is given too; the refusal says about how many records that is and older than which time
    (from the daily counts, not the records). A longer one needs no switch, and brings nothing back; a purge that
    is running reads it before its next batch and then deletes nothing it keeps. Each change of -RetentionDays is
    written to the site's access log, as an override is.

    A new source takes its share of the tenant's audit searches: add sources one at a time. A changed filter
    applies from the source's next load; it does not go back for records the old filter left out, and does not
    remove records already loaded.
    Each source's JSON elements become columns of its own table, shred.<SourceKey>, as its records arrive.

.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -List
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Teams -DisplayName 'Microsoft Teams' -Services MicrosoftTeams
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey CopilotStudio -Operations 'BotCreate,BotDelete,BotSessionStart'
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Dataverse -Disable
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -StartDaysBack 20
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey SharePoint -PersonalSites Include
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Teams -Enable
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Teams -RetentionDays 20 -DeleteOlderRecords
.EXAMPLE
    ./tools/Set-AuditSearchSource.ps1 -SqlServer sql01 -SourceKey Entra -RetentionDays 90 -OverrideIntakeLimit -OverrideReason 'Sign-in reviews need a quarter'
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Set')]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [Parameter(ParameterSetName = 'List')] [switch] $List,
    [Parameter(ParameterSetName = 'Set', Mandatory)] [string] $SourceKey,
    [Parameter(ParameterSetName = 'Set')] [string] $DisplayName,
    [Parameter(ParameterSetName = 'Set')] [AllowEmptyString()] [string] $Services,
    [Parameter(ParameterSetName = 'Set')] [AllowEmptyString()] [string] $RecordTypes,
    [Parameter(ParameterSetName = 'Set')] [AllowEmptyString()] [string] $Operations,
    [Parameter(ParameterSetName = 'Set')] [AllowEmptyString()] [string] $RequiredService,
    [Parameter(ParameterSetName = 'Set')] [AllowEmptyString()] [string] $Note,
    [Parameter(ParameterSetName = 'Set')] [int] $SortOrder,
    [Parameter(ParameterSetName = 'Set')] [ValidateRange(0, 180)] [int] $StartDaysBack,
    [Parameter(ParameterSetName = 'Set')] [ValidateSet('Include', 'Exclude')] [string] $PersonalSites,
    # Days this source keeps its records, where shorter than the database's RetentionDays; 0 takes the source's own value away.
    [Parameter(ParameterSetName = 'Set')] [ValidateRange(0, 180)] [int] $RetentionDays,
    # Needed where -RetentionDays is shorter than the source is kept now: the next purge deletes its older records for good.
    [Parameter(ParameterSetName = 'Set')] [switch] $DeleteOlderRecords,
    # Lets -StartDaysBack reach past 7 days on a source never loaded, and -RetentionDays past 30. Logged.
    [Parameter(ParameterSetName = 'Set')] [switch] $OverrideIntakeLimit,
    [Parameter(ParameterSetName = 'Set')] [ValidateLength(0, 400)] [string] $OverrideReason,
    [Parameter(ParameterSetName = 'Set')] [switch] $Enable,
    [Parameter(ParameterSetName = 'Set')] [switch] $Disable
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-SourceList {
    <# A filter as the table keeps it: trimmed, blanks and repeats dropped, comma-separated; $null when empty. Pure, for the tests. #>
    param([AllowNull()][string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $items = foreach ($v in $Value.Split(',')) { $t = $v.Trim(); if ($t -and $seen.Add($t)) { $t } }
    if (-not $items) { return $null }
    return (@($items) -join ',')
}

function Resolve-SourceChange {
    <#
        The source as it will be: each value given now, else what it has, else the default. Throws, naming the
        reason, when the result is a source the load would refuse. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][string] $SourceKey, [hashtable] $Existing, [Parameter(Mandatory)][hashtable] $Given)
    if ($SourceKey -cnotmatch '^[A-Za-z][A-Za-z0-9_]{0,31}$' -or $SourceKey.Contains('__')) {
        throw "-SourceKey '$SourceKey' must start with a letter and hold only letters, digits and single underscores, 32 at most: it names the source's tables (shred.$SourceKey, and shred.${SourceKey}__<list> for each list)."
    }
    # A source already there keeps its key: its tables have it, and the purge reads a table's source from audit.ShredTable.
    if (-not $Existing -and $SourceKey.EndsWith('_')) {
        throw "-SourceKey '$SourceKey' must not end with an underscore: its list tables (shred.${SourceKey}__<list>) would read as another source's."
    }
    $pick = { param($name, $default) if ($Given.ContainsKey($name)) { $Given[$name] } elseif ($Existing) { $Existing[$name] } else { $default } }
    $r = [ordered]@{
        SourceKey       = $SourceKey
        DisplayName     = & $pick 'DisplayName' $SourceKey
        Services        = ConvertTo-SourceList (& $pick 'Services' $null)
        RecordTypes     = ConvertTo-SourceList (& $pick 'RecordTypes' $null)
        Operations      = ConvertTo-SourceList (& $pick 'Operations' $null)
        RequiredService = & $pick 'RequiredService' $null
        Note            = & $pick 'Note' $null
        SortOrder       = [int] (& $pick 'SortOrder' 100)
        Enabled         = [bool] (& $pick 'Enabled' $true)
    }
    if ([string]::IsNullOrWhiteSpace($r.DisplayName)) { $r.DisplayName = $SourceKey }
    if ([string]::IsNullOrWhiteSpace($r.RequiredService)) { $r.RequiredService = $null } else { $r.RequiredService = ([string] $r.RequiredService).Trim() }
    if ([string]::IsNullOrWhiteSpace($r.Note)) { $r.Note = $null }
    $count = { param($list) if ($list) { @($list.Split(',')).Count } else { 0 } }
    if (-not $r.Services -and -not $r.RecordTypes -and -not $r.Operations) {
        throw "Source $SourceKey would name no service, record type or operation: it would ask for every audit record in the tenant. Give -Services, -RecordTypes or -Operations."
    }
    if ($r.RecordTypes -and (& $count $r.Services) -gt 1) {
        throw "Source $SourceKey would name record types and $(& $count $r.Services) services. A search by record type takes one service: make one source per service."
    }
    foreach ($name in 'Services', 'RecordTypes', 'Operations') {
        $max = if ($name -eq 'Services') { 400 } else { 2000 }
        if ($r[$name] -and $r[$name].Length -gt $max) { throw "-$name is $($r[$name].Length) characters; the most a source holds is $max. Split it into two sources." }
    }
    return $r
}

# The intake rules: the most this tool accepts without -OverrideIntakeLimit.
$script:IntakeFirstLoadDays = 7
$script:IntakeRetentionDays = 30

function Test-IntakeLimit {
    <#
        One value against its intake rule. Nothing when it is within the rule; the line to log when it is over
        and the override was given; throws, saying how to override, when it was not. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][ValidateSet('FirstLoad', 'Retention')][string] $Rule, [Parameter(Mandatory)][int] $Days,
          [Parameter(Mandatory)][string] $SourceKey, [bool] $Override, [string] $Reason)
    $limit = if ($Rule -eq 'FirstLoad') { $script:IntakeFirstLoadDays } else { $script:IntakeRetentionDays }
    if ($Days -le $limit) { return $null }
    $what = if ($Rule -eq 'FirstLoad') { "a first load reaching $Days day(s) back" } else { "keeping records $Days day(s)" }
    if (-not $Override) {
        throw "Source ${SourceKey}: $what is over the intake limit of $limit day(s). Nothing was changed. To go past the limit give -OverrideIntakeLimit, with -OverrideReason saying why: the override is logged."
    }
    $why = if ([string]::IsNullOrWhiteSpace($Reason)) { 'no reason given' } else { $Reason.Trim() }
    return "Intake limit overridden for source ${SourceKey}: $what, over the limit of $limit day(s). Reason: $why"
}

function Resolve-RetentionChange {
    <#
        What -RetentionDays does to a source that is there: Shorter says whether it keeps less than now, Log is the
        line for the access log, $null where nothing changes. OwnDays is the source's own value now ($null: none),
        Days the value given (0: none), DatabaseDays the setting, the outer boundary of both. A shorter one is
        refused unless Confirmed; Records is about how many it would delete ($null: not counted). Pure, for the tests.
    #>
    param([Parameter(Mandatory)][string] $SourceKey, [Nullable[int]] $OwnDays, [Parameter(Mandatory)][int] $Days, [Parameter(Mandatory)][int] $DatabaseDays,
          [bool] $Confirmed, [Nullable[long]] $Records, [datetime] $Cutoff = [datetime]::UtcNow.AddDays(-$Days))
    $kept = if ($null -ne $OwnDays) { [Math]::Min([int] $OwnDays, $DatabaseDays) } else { $DatabaseDays }
    $keeps = if ($Days -gt 0) { [Math]::Min($Days, $DatabaseDays) } else { $DatabaseDays }
    $invariant = [cultureinfo]::InvariantCulture
    $older = "$(if ($null -ne $Records) { "about $($Records.ToString('N0', $invariant)) record(s)" } else { 'records (they could not be counted just now)' }) older than $($Cutoff.ToString('yyyy-MM-dd HH:mm', $invariant))Z"
    if ($keeps -lt $kept -and -not $Confirmed) {
        throw "Source ${SourceKey}: it is kept $kept day(s) now, and with $keeps the next purge deletes for good $older. Nothing was changed. To go ahead, run the same command with -DeleteOlderRecords."
    }
    $log = $null
    if ($(if ($null -ne $OwnDays) { [int] $OwnDays } else { 0 }) -ne $Days) {
        $name = { param($d) if ($d) { [string] $d } else { "(the database's)" } }
        $log = "Source ${SourceKey}: RetentionDays $(& $name $OwnDays) -> $(& $name $Days)$(if ($keeps -lt $kept) { ". Confirmed: $older to be deleted" })"
    }
    return [pscustomobject]@{ Shorter = $keeps -lt $kept; Longer = $keeps -gt $kept; Older = $older; Log = $log }
}

function Resolve-FirstLoadStart {
    <#
        Where the first load of a source starts, as days back for audit.Source.SkipToUtc. Days is $null to leave
        the source as it is, 0 to take a skip away, else the days back; Auto says the tool chose it (a later skip
        the source already has is then kept); Log is the override line to write, if any.

        A source that has data is not a first load: -StartDaysBack is taken as given. For a source never loaded,
        -StartDaysBack is held to the intake rule (0 counts as BoundaryDays, where the load would start with no
        skip). With no -StartDaysBack a source added or switched on now starts at the intake limit when the
        boundary is further back; with the override it is left at the boundary. A start given here stands in place
        of FirstLoadDays, so it is judged against KeptDays, how long records are kept. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][string] $SourceKey, [bool] $NeverLoaded, [bool] $Enabling, [Nullable[int]] $Given,
          [Parameter(Mandatory)][int] $BoundaryDays, [bool] $Override, [string] $Reason, [int] $KeptDays = $BoundaryDays)
    $leave = [pscustomobject]@{ Days = $null; Auto = $false; Log = $null }
    if ($null -ne $Given) {
        $log = $null
        if ($NeverLoaded) {
            $reach = if ($Given -gt 0) { [Math]::Min([int] $Given, $KeptDays) } else { $BoundaryDays }
            $log = Test-IntakeLimit -Rule FirstLoad -Days $reach -SourceKey $SourceKey -Override $Override -Reason $Reason
        }
        return [pscustomobject]@{ Days = [int] $Given; Auto = $false; Log = $log }
    }
    if (-not $NeverLoaded -or -not $Enabling -or $BoundaryDays -le $script:IntakeFirstLoadDays) { return $leave }
    if ($Override) {
        return [pscustomobject]@{ Days = $null; Auto = $false; Log = (Test-IntakeLimit -Rule FirstLoad -Days $BoundaryDays -SourceKey $SourceKey -Override $true -Reason $Reason) }
    }
    return [pscustomobject]@{ Days = $script:IntakeFirstLoadDays; Auto = $true; Log = $null }
}

# Dot-sourced by the tests for the functions above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

function Invoke-SourceSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{})
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Application Name'] = 'AuditSearchSource'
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

function Show-Source {
    param([string] $Key)
    $rows = Invoke-SourceSql -Sql 'SELECT SourceKey, DisplayName, Enabled, Services, RecordTypes, Operations, RequiredService FROM audit.Source WHERE @k IS NULL OR SourceKey = @k ORDER BY SortOrder, SourceKey' -Parameters @{ '@k' = $(if ($Key) { $Key } else { $null }) }
    $personal = @(if (Test-PersonalSitesColumn) { foreach ($x in (Invoke-SourceSql -Sql 'SELECT SourceKey FROM audit.Source WHERE ExcludePersonalSites = 1')) { [string] $x.SourceKey } })
    $keeps = @{}
    if (Test-RetentionColumn) { foreach ($x in (Invoke-SourceSql -Sql 'SELECT SourceKey, RetentionDays FROM audit.Source WHERE RetentionDays IS NOT NULL')) { $keeps[[string] $x.SourceKey] = [int] $x.RetentionDays } }
    foreach ($s in $rows) {
        Write-Host ''
        Write-Host ("{0}  ({1}){2}" -f $s.SourceKey, $s.DisplayName, $(if ($s.Enabled) { '' } else { '  OFF' }))
        foreach ($name in 'Services', 'RecordTypes', 'Operations', 'RequiredService') {
            if ($s.$name -isnot [DBNull] -and $s.$name) { Write-Host ("    {0,-16} {1}" -f $name, (([string] $s.$name) -replace ',', ', ')) }
        }
        if ($personal -contains [string] $s.SourceKey) { Write-Host ("    {0,-16} {1}" -f 'PersonalSites', 'left out (OneDrive)') }
        if ($keeps.ContainsKey([string] $s.SourceKey)) { Write-Host ("    {0,-16} {1} day(s), its own" -f 'RetentionDays', $keeps[[string] $s.SourceKey]) }
    }
}

function Test-PersonalSitesColumn { [bool] (Invoke-SourceSql -Sql "SELECT CASE WHEN COL_LENGTH(N'audit.Source', N'ExcludePersonalSites') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has }

# The per-source retention column comes with the database's own upgrade; a database without it still takes every other change.
function Test-RetentionColumn { [bool] (Invoke-SourceSql -Sql "SELECT CASE WHEN COL_LENGTH(N'audit.Source', N'RetentionDays') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has }

function Get-RecordsPast {
    <#
        About how many of a source's records are older than a number of days, and the time that is. From the daily
        counts, never the records: the days before the boundary's day whole, that day by the share of it that is
        past. NOLOCK, so a running merge is not waited for. Records is $null where they cannot be read.
    #>
    param([Parameter(Mandatory)][string] $Key, [Parameter(Mandatory)][int] $Days)
    try {
        $r = (Invoke-SourceSql -Parameters @{ '@k' = $Key; '@d' = $Days } -Sql @'
DECLARE @cut DATETIME2(0) = DATEADD(DAY, -@d, SYSUTCDATETIME());
SELECT @cut AS Cutoff, CAST(CEILING(ISNULL(SUM(CASE WHEN Day < CAST(@cut AS DATE) THEN CAST(Records AS FLOAT)
                                                    ELSE Records * (DATEDIFF(SECOND, CAST(@cut AS DATE), @cut) / 86400.0) END), 0)) AS BIGINT) AS Records
FROM audit.OperationDaily WITH (NOLOCK) WHERE SourceKey = @k AND Day <= CAST(@cut AS DATE);
'@)[0]
        return [pscustomobject]@{ Records = [long] $r.Records; Cutoff = [datetime] $r.Cutoff }
    }
    catch {
        Write-Verbose "The daily counts could not be read: $($_.Exception.Message)"
        return [pscustomobject]@{ Records = $null; Cutoff = [datetime]::UtcNow.AddDays(-$Days) }
    }
}

function Write-SourceLog {
    <#
        Records a change where an administrator reads changes: the site's access log (app.AccessLog, action Admin),
        or, in a database that has no access log, the setting named. Written before the change, so an override of an
        intake rule, or a retention, is never applied unlogged.
    #>
    param([Parameter(Mandatory)][string] $Line, [ValidateSet('LastIntakeOverride', 'LastRetentionChange')][string] $Setting = 'LastIntakeOverride')
    $sid = try { [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { 'unknown' }
    [void] (Invoke-SourceSql -Parameters @{ '@sid' = $sid; '@d' = $Line; '@n' = $Setting } -Sql @'
IF OBJECT_ID(N'app.AccessLog', N'U') IS NOT NULL
    INSERT INTO app.AccessLog (UserSid, UserName, Action, Path, Detail) VALUES (@sid, SUSER_SNAME(), 'Admin', N'tools/Set-AuditSearchSource.ps1', @d);
ELSE
    MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
    USING (SELECT CAST(@n AS NVARCHAR(100)) AS Name, LEFT(@d, 400) AS Value) AS s ON t.Name = s.Name
    WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
    WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@)
    Write-Warning "$Line (logged)"
}

function Set-PersonalSite {
    <# Sets whether the source leaves personal (OneDrive) sites out. The column comes with the database's own upgrade. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Key, [Parameter(Mandatory)][string] $Choice)
    if (-not (Test-PersonalSitesColumn)) { throw 'This database is older than the tool: run Install-AuditSearch.ps1 against it first, then set -PersonalSites.' }
    $on = $Choice -eq 'Exclude'
    if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", "Source ${Key}: $($Choice.ToLowerInvariant()) personal (OneDrive) sites")) {
        [void] (Invoke-SourceSql -Parameters @{ '@k' = $Key; '@x' = $on } -Sql 'UPDATE audit.Source SET ExcludePersonalSites = @x, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME() WHERE SourceKey = @k;')
        if ($on) { Write-Host "Source ${Key}: records of personal (OneDrive) sites are left out from its next load. Those already held stay until audit.usp_RemoveLeftOutRecords is run." }
        else { Write-Host "Source ${Key}: records of personal (OneDrive) sites are kept from its next load. It does not go back for the ones left out before." }
    }
}

if ($List) { Show-Source; return }
if ($Enable -and $Disable) { throw 'Give -Enable or -Disable, not both.' }

$given = @{}
foreach ($name in 'DisplayName', 'Services', 'RecordTypes', 'Operations', 'RequiredService', 'Note', 'SortOrder') {
    if ($PSBoundParameters.ContainsKey($name)) { $given[$name] = $PSBoundParameters[$name] }
}
if ($Enable) { $given['Enabled'] = $true }
if ($Disable) { $given['Enabled'] = $false }

$existing = $null
$found = Invoke-SourceSql -Sql 'SELECT SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, Note, SortOrder, Enabled FROM audit.Source WHERE SourceKey = @k' -Parameters @{ '@k' = $SourceKey }
if ($found.Count -gt 0) {
    $existing = @{}
    foreach ($col in 'DisplayName', 'Services', 'RecordTypes', 'Operations', 'RequiredService', 'Note', 'SortOrder', 'Enabled') {
        $existing[$col] = if ($found[0].$col -is [DBNull]) { $null } else { $found[0].$col }
    }
    $SourceKey = [string] $found[0].SourceKey     # as the table spells it
}
elseif ($given.Count -eq 0) { throw "There is no source '$SourceKey'. To add it, give at least one of -Services, -RecordTypes, -Operations. -List shows the sources there are." }

# Everything is checked before anything is written: a refused value leaves the source as it was.
$new = if ($given.Count -gt 0) { Resolve-SourceChange -SourceKey $SourceKey -Existing $existing -Given $given } else { $null }
if ($PersonalSites -and -not (Test-PersonalSitesColumn)) { throw 'This database is older than the tool: it has no personal-sites choice. Run Install-AuditSearch.ps1 against it first. Nothing was changed.' }
$overrides = [System.Collections.Generic.List[string]]::new()

$setRetention = $PSBoundParameters.ContainsKey('RetentionDays')
if ($setRetention) {
    if (-not (Test-RetentionColumn)) { throw 'This database is older than the tool: a source cannot keep its records a time of its own yet. Run Install-AuditSearch.ps1 against it first, then set -RetentionDays. Nothing was changed.' }
    $line = Test-IntakeLimit -Rule Retention -Days $RetentionDays -SourceKey $SourceKey -Override ([bool] $OverrideIntakeLimit) -Reason $OverrideReason
    if ($line) { $overrides.Add($line) }
}
elseif ($DeleteOlderRecords) { throw '-DeleteOlderRecords goes with -RetentionDays: it confirms a shorter one. Nothing was changed.' }

# Where the first load starts. Never loaded: no load of the source has been merged. The boundary is where a load
# with no skip would start: FirstLoadDays back when that setting is set and nearer, else the retention boundary.
$facts = (Invoke-SourceSql -Parameters @{ '@k' = $SourceKey } -Sql @'
SELECT CASE WHEN EXISTS (SELECT 1 FROM audit.Load AS l WHERE l.SourceKey = @k AND l.MergedUtc IS NOT NULL) THEN 0 ELSE 1 END AS NeverLoaded,
       DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME()) AS RetentionDays, audit.SettingInt(N'FirstLoadDays', 0) AS FirstLoadDays;
'@)[0]
$boundary = [int] $facts.RetentionDays
if ([int] $facts.FirstLoadDays -ge 1 -and [int] $facts.FirstLoadDays -lt $boundary) { $boundary = [int] $facts.FirstLoadDays }
$wasOn = [bool] ($existing -and $existing['Enabled'])
$willBeOn = if ($new) { [bool] $new.Enabled } else { $wasOn }
$first = Resolve-FirstLoadStart -SourceKey $SourceKey -NeverLoaded ([bool] $facts.NeverLoaded) -Enabling ($willBeOn -and -not $wasOn) `
    -Given $(if ($PSBoundParameters.ContainsKey('StartDaysBack')) { $StartDaysBack }) -BoundaryDays $boundary -KeptDays ([int] $facts.RetentionDays) -Override ([bool] $OverrideIntakeLimit) -Reason $OverrideReason
if ($first.Log) { $overrides.Add($first.Log) }

# A shorter retention is refused here, before anything is written, unless it was confirmed. A source added now holds nothing.
$retention = $null
if ($setRetention) {
    $own = $null
    if ($existing) {
        $ownNow = (Invoke-SourceSql -Parameters @{ '@k' = $SourceKey } -Sql 'SELECT RetentionDays FROM audit.Source WHERE SourceKey = @k')[0].RetentionDays
        if ($ownNow -isnot [DBNull]) { $own = [int] $ownNow }
    }
    $past = if ($existing -and $RetentionDays -gt 0) { Get-RecordsPast -Key $SourceKey -Days $RetentionDays } else { [pscustomobject]@{ Records = [long] 0; Cutoff = [datetime]::UtcNow.AddDays(-$RetentionDays) } }
    $retention = Resolve-RetentionChange -SourceKey $SourceKey -OwnDays $own -Days $RetentionDays -DatabaseDays ([int] $facts.RetentionDays) `
        -Confirmed ([bool] $DeleteOlderRecords -or -not $existing) -Records $past.Records -Cutoff $past.Cutoff
}

if ($null -eq $new -and $null -eq $first.Days -and -not $setRetention -and -not $PersonalSites) { Show-Source -Key $SourceKey; return }

$what = if (-not $existing) { "Add source $SourceKey" } elseif ($new) { "Change source $SourceKey" } else { "Set source $SourceKey" }
if (-not $PSCmdlet.ShouldProcess("$Database on $SqlServer", $what)) { return }
foreach ($line in $overrides) { Write-SourceLog -Line $line }
if ($retention -and $retention.Log) { Write-SourceLog -Line $retention.Log -Setting LastRetentionChange }

if ($new) {
    [void] (Invoke-SourceSql -Parameters @{ '@k' = $new.SourceKey; '@d' = $new.DisplayName; '@s' = $new.Services; '@t' = $new.RecordTypes; '@o' = $new.Operations
                                             '@r' = $new.RequiredService; '@n' = $new.Note; '@so' = $new.SortOrder; '@e' = $new.Enabled } -Sql @'
MERGE audit.Source WITH (HOLDLOCK) AS t
USING (SELECT @k AS SourceKey) AS s ON t.SourceKey = s.SourceKey
WHEN MATCHED THEN UPDATE SET DisplayName = @d, Services = @s, RecordTypes = @t, Operations = @o, RequiredService = @r, Note = @n,
                             SortOrder = @so, Enabled = @e, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, Note, SortOrder, Enabled)
                      VALUES (@k, @d, @s, @t, @o, @r, @n, @so, @e);
'@)
    Write-Host $(if ($existing) { "Source $SourceKey changed. The change applies from its next load." } else { "Source $SourceKey added. Its first load is at the next run." })
}

if ($null -ne $first.Days) {
    # A skip the tool chose never moves a later one the source already has back; one asked for is set as asked.
    $r = Invoke-SourceSql -Parameters @{ '@k' = $SourceKey; '@d' = [int] $first.Days; '@auto' = [bool] $first.Auto } -Sql @'
DECLARE @to DATETIME2(0) = CASE WHEN @d > 0 THEN DATEADD(DAY, -@d, DATEADD(HOUR, DATEDIFF(HOUR, 0, SYSUTCDATETIME()), 0)) END;
UPDATE audit.Source
SET SkipToUtc = CASE WHEN @auto = 1 AND SkipToUtc > @to THEN SkipToUtc ELSE @to END,
    UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHERE SourceKey = @k;
SELECT s.SkipToUtc, (SELECT MAX(l.RangeEndUtc) FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey AND l.MergedUtc IS NOT NULL) AS DataEndUtc
FROM audit.Source AS s WHERE s.SourceKey = @k;
'@
    if ($first.Auto) {
        Write-Host ("Source {0}: its first load starts at {1:yyyy-MM-dd HH:mm}Z, {2} days back at most (the intake rule). -StartDaysBack with -OverrideIntakeLimit reaches further." -f $SourceKey, [datetime] $r[0].SkipToUtc, $script:IntakeFirstLoadDays)
    }
    elseif ($first.Days -eq 0) { Write-Host "Source $SourceKey skips nothing: its next load carries on from where its data ends, or for a source never loaded starts $boundary day(s) back." }
    elseif ($r[0].DataEndUtc -isnot [DBNull] -and [datetime] $r[0].DataEndUtc -ge [datetime] $r[0].SkipToUtc) {
        Write-Host ("Source {0}: its data already reaches {1:yyyy-MM-dd HH:mm}Z, past {2:yyyy-MM-dd HH:mm}Z. Nothing is skipped." -f $SourceKey, [datetime] $r[0].DataEndUtc, [datetime] $r[0].SkipToUtc)
    }
    else {
        Write-Host ("Source {0}: its next load starts at {1:yyyy-MM-dd HH:mm}Z ({2} days back). What lies before stays unloaded; what is loaded stays." -f $SourceKey, [datetime] $r[0].SkipToUtc, $first.Days)
    }
}

if ($setRetention) {
    [void] (Invoke-SourceSql -Parameters @{ '@k' = $SourceKey; '@d' = $(if ($RetentionDays -gt 0) { $RetentionDays } else { $null }) } -Sql 'UPDATE audit.Source SET RetentionDays = @d, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME() WHERE SourceKey = @k;')
    if ($RetentionDays -eq 0) { Write-Host "Source ${SourceKey}: its records are kept as long as the database's RetentionDays says." }
    elseif ($RetentionDays -ge [int] $facts.RetentionDays) { Write-Warning "Source ${SourceKey}: $RetentionDays day(s) is not shorter than the database's RetentionDays ($([int] $facts.RetentionDays)), which is the outer boundary: its records are kept $([int] $facts.RetentionDays) day(s) until that is raised." }
    else { Write-Host "Source ${SourceKey}: its records are kept $RetentionDays day(s), the other sources' as long as the database's RetentionDays says ($([int] $facts.RetentionDays))." }
    if ($retention.Shorter -and $existing) { Write-Host "Source ${SourceKey}: the next purge deletes for good $($retention.Older)." }
    elseif ($retention.Longer) { Write-Host "Source ${SourceKey}: records already deleted do not come back. A purge that is running reads this before its next batch, and from then on deletes nothing this keeps." }
}
if ($PersonalSites) { Set-PersonalSite -Key $SourceKey -Choice $PersonalSites }
Show-Source -Key $SourceKey
