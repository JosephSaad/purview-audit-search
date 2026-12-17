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

    -RequiredService keeps only the records whose own service is exactly this, checked when the load is merged.
    It is what keeps OneDrive out of the SharePoint source: a service filter alone is not an exact test.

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
    foreach ($s in $rows) {
        Write-Host ''
        Write-Host ("{0}  ({1}){2}" -f $s.SourceKey, $s.DisplayName, $(if ($s.Enabled) { '' } else { '  OFF' }))
        foreach ($name in 'Services', 'RecordTypes', 'Operations', 'RequiredService') {
            if ($s.$name -isnot [DBNull] -and $s.$name) { Write-Host ("    {0,-16} {1}" -f $name, (([string] $s.$name) -replace ',', ', ')) }
        }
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

if ($given.Count -eq 0) { Show-Source -Key $SourceKey; return }

$new = Resolve-SourceChange -SourceKey $SourceKey -Existing $existing -Given $given
$what = if ($existing) { "Change source $SourceKey" } else { "Add source $SourceKey" }
if ($PSCmdlet.ShouldProcess("$Database on $SqlServer", $what)) {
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
    Show-Source -Key $SourceKey
}
