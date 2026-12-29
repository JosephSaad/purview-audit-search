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

    A new source's first load starts at the retention boundary (180 days back unless set) and takes its share of
    the tenant's audit searches: add sources one at a time. A changed filter applies from the source's next load;
    it does not go back for records the old filter left out, and does not remove records already loaded.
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
    foreach ($s in $rows) {
        Write-Host ''
        Write-Host ("{0}  ({1}){2}" -f $s.SourceKey, $s.DisplayName, $(if ($s.Enabled) { '' } else { '  OFF' }))
        foreach ($name in 'Services', 'RecordTypes', 'Operations', 'RequiredService') {
            if ($s.$name -isnot [DBNull] -and $s.$name) { Write-Host ("    {0,-16} {1}" -f $name, (([string] $s.$name) -replace ',', ', ')) }
        }
        if ($personal -contains [string] $s.SourceKey) { Write-Host ("    {0,-16} {1}" -f 'PersonalSites', 'left out (OneDrive)') }
    }
}

function Test-PersonalSitesColumn { [bool] (Invoke-SourceSql -Sql "SELECT CASE WHEN COL_LENGTH(N'audit.Source', N'ExcludePersonalSites') IS NULL THEN 0 ELSE 1 END AS Has")[0].Has }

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

if ($PSBoundParameters.ContainsKey('StartDaysBack')) {
    if (-not $existing) { throw "There is no source '$SourceKey' yet. Add it first; a new source's start is set by the installer's -FirstLoadDays." }
    $what = if ($StartDaysBack -gt 0) { "Start source $SourceKey's next load $StartDaysBack day(s) back" } else { "Take the skip off source $SourceKey" }
    if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", $what)) {
        $r = Invoke-SourceSql -Parameters @{ '@k' = $SourceKey; '@d' = $StartDaysBack } -Sql @'
UPDATE audit.Source
SET SkipToUtc = CASE WHEN @d > 0 THEN DATEADD(DAY, -@d, DATEADD(HOUR, DATEDIFF(HOUR, 0, SYSUTCDATETIME()), 0)) END,
    UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHERE SourceKey = @k;
SELECT s.SkipToUtc, (SELECT MAX(l.RangeEndUtc) FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey AND l.MergedUtc IS NOT NULL) AS DataEndUtc
FROM audit.Source AS s WHERE s.SourceKey = @k;
'@
        if ($StartDaysBack -eq 0) { Write-Host "Source $SourceKey skips nothing: its next load carries on from where its data ends." }
        elseif ($r[0].DataEndUtc -isnot [DBNull] -and [datetime] $r[0].DataEndUtc -ge [datetime] $r[0].SkipToUtc) {
            Write-Host ("Source {0}: its data already reaches {1:yyyy-MM-dd HH:mm}Z, past {2:yyyy-MM-dd HH:mm}Z. Nothing is skipped." -f $SourceKey, [datetime] $r[0].DataEndUtc, [datetime] $r[0].SkipToUtc)
        }
        else {
            Write-Host ("Source {0}: its next load starts at {1:yyyy-MM-dd HH:mm}Z ({2} days back). What lies before stays unloaded; what is loaded stays." -f $SourceKey, [datetime] $r[0].SkipToUtc, $StartDaysBack)
        }
    }
    if ($given.Count -eq 0 -and -not $PersonalSites) { return }
}
if ($given.Count -eq 0) {
    if ($PersonalSites) { Set-PersonalSite -Key $SourceKey -Choice $PersonalSites }
    Show-Source -Key $SourceKey; return
}

$new = Resolve-SourceChange -SourceKey $SourceKey -Existing $existing -Given $given
$what = if ($existing) { "Change source $SourceKey" } else { "Add source $SourceKey" }
if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", $what)) {
    if ($PersonalSites -and -not (Test-PersonalSitesColumn)) { throw 'This database is from before 1.1.17: it has no personal-sites choice. Run Install-AuditSearch.ps1 first. Nothing was changed.' }
    [void] (Invoke-SourceSql -Parameters @{ '@k' = $new.SourceKey; '@d' = $new.DisplayName; '@s' = $new.Services; '@t' = $new.RecordTypes; '@o' = $new.Operations
                                             '@r' = $new.RequiredService; '@n' = $new.Note; '@so' = $new.SortOrder; '@e' = $new.Enabled } -Sql @'
MERGE audit.Source WITH (HOLDLOCK) AS t
USING (SELECT @k AS SourceKey) AS s ON t.SourceKey = s.SourceKey
WHEN MATCHED THEN UPDATE SET DisplayName = @d, Services = @s, RecordTypes = @t, Operations = @o, RequiredService = @r, Note = @n,
                             SortOrder = @so, Enabled = @e, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (SourceKey, DisplayName, Services, RecordTypes, Operations, RequiredService, Note, SortOrder, Enabled)
                      VALUES (@k, @d, @s, @t, @o, @r, @n, @so, @e);
'@)
    Write-Host $(if ($existing) { "Source $SourceKey changed. The change applies from its next load." } else { "Source $SourceKey added. Its first load starts at the retention boundary, at the next run." })
    if ($PersonalSites) { Set-PersonalSite -Key $new.SourceKey -Choice $PersonalSites }
    Show-Source -Key $SourceKey
}
