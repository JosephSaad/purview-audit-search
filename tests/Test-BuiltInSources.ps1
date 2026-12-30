#Requires -Version 7.2
<#
.SYNOPSIS
    The sources offered switched off (OneDrive, Teams, Exchange, Entra ID), the rule offered for Exchange, the
    activity the lists leave out, and the source tool's intake rules, against a real SQL Server.

.DESCRIPTION
    Runs Install-AuditSearch.ps1 against -Database several times and changes its sources between runs: it
    deletes source rows, adds sources by hand, and for one step takes a column away and puts it back. Give it a
    throwaway database. It refuses a database that holds audit records. It can be run again on the same database.

      1. The four sources are there, off, with the filters measured to work; the five first sources are untouched.
      2. A second install changes no source and no rule.
      3. A database that already has a source named Teams added by hand, or a source of another name that asks
         for Exchange, keeps them as they are and gets no twin.
      4. The Exchange rule is offered once: one an administrator deleted is not put back.
      5. The web-call activity of Power Platform is marked as left out of the lists, and a row an administrator
         edited keeps what they set.
      6. The source tool: a source switched on or added starts 7 days back; more needs the override, which is
         logged; retention of a source's own takes 30 days at most without it; a database without the
         retention column still takes every other change.

    -SeedFile: SQL files run after each install, for a build whose schema script does not hold the seed yet.

.EXAMPLE
    ./tests/Test-BuiltInSources.ps1 -SqlServer localhost -Database AuditSearchTest -TrustServerCertificate
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [Parameter(Mandatory)] [string] $Database,
    [switch] $TrustServerCertificate,
    [string[]] $SeedFile = @()
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $root 'Install-AuditSearch.ps1'
$tool = Join-Path $root 'tools' 'Set-AuditSearchSource.ps1'
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

function Invoke-TestSql {
    param([Parameter(Mandatory)][string] $Sql, [switch] $Scalar)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Pooling'] = $false
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 120
        if ($Scalar) { $v = $cmd.ExecuteScalar(); if ($v -is [DBNull]) { return $null } else { return $v } }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}

$common = @{ SqlServer = $SqlServer; Database = $Database }
if ($TrustServerCertificate) { $common['TrustServerCertificate'] = $true }

function Invoke-Install {
    & $installer @common 6>$null | Out-Null
    foreach ($file in $SeedFile) {
        foreach ($batch in ([System.IO.File]::ReadAllText($file) -split '(?m)^\s*GO\s*$')) { if ($batch.Trim()) { Invoke-TestSql -Sql $batch } }
    }
}
function Invoke-Tool {
    <# The source tool with these arguments: $true when it ran, the refusal's text when it refused. #>
    param([hashtable] $With)
    try { & $tool @common @With 3>$null 6>$null | Out-Null; return $true } catch { return $_.Exception.Message }
}
# Every column of every source, and of every rule, as one text: equal texts mean no row was changed, added or removed.
function Get-SourceText { [string] (Invoke-TestSql -Scalar -Sql 'SELECT (SELECT * FROM audit.Source ORDER BY SourceKey FOR JSON AUTO, INCLUDE_NULL_VALUES)') }
function Get-RuleText { [string] (Invoke-TestSql -Scalar -Sql 'SELECT (SELECT * FROM audit.ExclusionRule ORDER BY RuleId FOR JSON AUTO, INCLUDE_NULL_VALUES)') }
function Get-SourceRow([string] $Key) { [string] (Invoke-TestSql -Scalar -Sql "SELECT (SELECT * FROM audit.Source WHERE SourceKey = '$Key' FOR JSON AUTO, INCLUDE_NULL_VALUES)") }
function Get-DaysBack([string] $Key) { Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(HOUR, SkipToUtc, SYSUTCDATETIME()) / 24.0 FROM audit.Source WHERE SourceKey = '$Key'" }

Invoke-Install
if ([long] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT_BIG(*) FROM audit.AuditRecord') -gt 0) { throw "$Database holds audit records: this test changes and deletes source rows. Give it a throwaway database." }
# From the top again when run twice: the sources and rules an earlier run left are removed, and the install adds its own.
Invoke-TestSql -Sql @"
DELETE FROM audit.ExclusionRule WHERE SourceKey NOT IN ('SharePoint', 'PowerBI', 'PowerPlatform', 'Dataverse', 'CopilotStudio');
DELETE FROM audit.Source WHERE SourceKey NOT IN ('SharePoint', 'PowerBI', 'PowerPlatform', 'Dataverse', 'CopilotStudio');
DELETE FROM audit.PipelineSetting WHERE Name = N'ExchangeRulesSeededUtc';
"@
Invoke-Install

# ---- 1. The sources offered switched off ----------------------------------------------------------------
$offered = [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', DisplayName, N'|', Services, N'|', RequiredService, N'|', Enabled, N'|', ExcludePersonalSites, N'|', ISNULL(RecordTypes, N'-'), ISNULL(Operations, N'-')), N';') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('OneDrive', 'Teams', 'Exchange', 'Entra')")
Check ($offered -eq 'Entra=Microsoft Entra ID|AzureActiveDirectory|AzureActiveDirectory|0|0|--;Exchange=Exchange Online|Exchange|Exchange|0|0|--;OneDrive=OneDrive|OneDrive|OneDrive|0|0|--;Teams=Microsoft Teams|MicrosoftTeams|MicrosoftTeams|0|0|--') "Entra ID, Exchange, OneDrive and Teams are sources, off, each by its service, OneDrive keeping personal sites ($offered)"
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', Enabled, ExcludePersonalSites), N',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('SharePoint', 'PowerBI', 'PowerPlatform', 'Dataverse', 'CopilotStudio')") -eq 'CopilotStudio=10,Dataverse=10,PowerBI=10,PowerPlatform=10,SharePoint=11') 'the five first sources are on as before, SharePoint alone leaving personal sites out'
Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.Source') -eq 9) 'nine sources in all on a new database'
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(SourceKey, N'|', Field, N'|', Enabled) FROM audit.ExclusionRule WHERE MatchValue = N'MailItemsAccessed'") -eq 'Exchange|Operation|0') 'the rule for MailItemsAccessed is offered for Exchange, off'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE Enabled = 1 AND SourceKey IN ('OneDrive', 'Teams', 'Exchange', 'Entra')") -eq 0) 'no rule of the new sources is on'

# ---- 2. A second install changes nothing -----------------------------------------------------------------
$sources = Get-SourceText; $rules = Get-RuleText
Invoke-Install
Check ((Get-SourceText) -ceq $sources) 'a second install changes no source row, to its last column'
Check ((Get-RuleText) -ceq $rules) 'and no exclusion rule'

# ---- 3. Sources added by hand before this version -------------------------------------------------------
Invoke-TestSql -Sql @"
DELETE FROM audit.ExclusionRule WHERE SourceKey = 'Exchange';
DELETE FROM audit.PipelineSetting WHERE Name = N'ExchangeRulesSeededUtc';
DELETE FROM audit.Source WHERE SourceKey IN ('Teams', 'Exchange', 'OneDrive');
INSERT INTO audit.Source (SourceKey, DisplayName, Services, RequiredService, Enabled, SortOrder, Note, UpdatedUtc, UpdatedBy)
VALUES ('Teams', N'Our Teams', N'MicrosoftTeams,Yammer', NULL, 1, 5, N'added by hand', '2026-03-01', N'CONTOSO\avery'),
       ('Mail', N'Mail', N'Exchange', NULL, 1, 6, N'added by hand', '2026-03-01', N'CONTOSO\avery');
"@
$teams = Get-SourceRow 'Teams'; $mail = Get-SourceRow 'Mail'
Invoke-Install
Check ((Get-SourceRow 'Teams') -ceq $teams -and $teams -match 'Our Teams') 'a source named Teams that was added by hand is kept as it is: its name, its filter, on'
Check ((Get-SourceRow 'Mail') -ceq $mail) 'so is a source of another name that asks for Exchange'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.Source WHERE SourceKey = 'Exchange'") -eq 0) 'and it gets no twin: no second source for Exchange is added'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.Source WHERE Services LIKE N'%MicrosoftTeams%'") -eq 1) 'nor a second one for Teams'
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(Services, N'|', Enabled) FROM audit.Source WHERE SourceKey = 'OneDrive'") -eq 'OneDrive|0') 'a source that was missing (OneDrive) is added, off'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE MatchValue = N'MailItemsAccessed'") -eq 0) 'no rule is added to a source the installer did not add'

# ---- 4. The Exchange rule is offered once ---------------------------------------------------------------
Invoke-TestSql -Sql "DELETE FROM audit.Source WHERE SourceKey = 'Mail';"
Invoke-Install
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(s.Enabled, N'|', (SELECT COUNT(*) FROM audit.ExclusionRule AS r WHERE r.SourceKey = 'Exchange' AND r.MatchValue = N'MailItemsAccessed' AND r.Enabled = 0)) FROM audit.Source AS s WHERE s.SourceKey = 'Exchange'") -eq '0|1') 'when the Exchange source arrives later, it comes off and with its rule, off'
Invoke-TestSql -Sql "DELETE FROM audit.ExclusionRule WHERE SourceKey = 'Exchange';"
Invoke-Install
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE SourceKey = 'Exchange'") -eq 0) 'a rule an administrator deleted is not put back'
Invoke-TestSql -Sql "UPDATE audit.Source SET Enabled = 1, Note = N'ours' WHERE SourceKey = 'Entra';"
$entra = Get-SourceRow 'Entra'
Invoke-Install
Check ((Get-SourceRow 'Entra') -ceq $entra) 'a source an administrator switched on stays on, with their note'

# ---- 5. The activity the lists leave out ----------------------------------------------------------------
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(Category, N'|', Name, N'|', Hidden, Edited) FROM app.Interaction WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent'") -eq 'Web calls by connectors|Web call made by a connector|10') 'Power Platform''s web-call activity is named and marked as left out of the lists'
Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM app.Interaction WHERE Hidden = 1') -eq 1) 'and it is the only one'
Invoke-TestSql -Sql "UPDATE app.Interaction SET Hidden = 0, Edited = 1 WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent';"
Invoke-Install
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT CAST(Hidden AS INT) FROM app.Interaction WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent'") -eq 0) 'an administrator who offers it again keeps it offered after an install'
Invoke-TestSql -Sql "UPDATE app.Interaction SET Hidden = 0, Edited = 0 WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent';"
Invoke-Install
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT CAST(Hidden AS INT) FROM app.Interaction WHERE SourceKey = 'PowerPlatform' AND Operation = 'ApiEndpointCallEvent'") -eq 1) 'a row nobody edited is marked again'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.Interaction AS o WHERE o.SourceKey = 'OneDrive' AND EXISTS (SELECT 1 FROM app.Interaction AS s WHERE s.SourceKey = 'SharePoint' AND s.Operation = o.Operation AND s.Name = o.Name)") -ge 50 -and
       [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.Interaction WHERE SourceKey = 'OneDrive' AND Category IN (N'Lists', N'Pages and search', N'Sites and permissions')") -eq 0) 'OneDrive''s file, sharing, sync and label activities read as SharePoint''s do, without the site kinds'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(DISTINCT SourceKey) FROM app.Interaction WHERE SourceKey IN ('Teams', 'Exchange', 'Entra') AND Confirmed = 0") -eq 3) 'Teams, Exchange and Entra ID have names for their common activities, marked as not yet confirmed'

# ---- 6. The source tool's intake rules ------------------------------------------------------------------
Invoke-TestSql -Sql "DELETE FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1';"
Invoke-TestSql -Sql "UPDATE audit.PipelineSetting SET Value = N'180' WHERE Name = N'RetentionDays'; UPDATE audit.PipelineSetting SET Value = N'0' WHERE Name = N'FirstLoadDays';"   # a database the installer made keeps 30, and starts a source 7 days back
$global = [int] (Invoke-TestSql -Scalar -Sql 'SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())')
Check ($global -gt 30) "the database keeps records $global days: the limits below are the tool's, not the boundary's"

Check ((Invoke-Tool @{ SourceKey = 'OneDrive'; Enable = $true }) -eq $true -and [int] (Invoke-TestSql -Scalar -Sql "SELECT CAST(Enabled AS INT) FROM audit.Source WHERE SourceKey = 'OneDrive'") -eq 1) 'the tool switches a source on'
$back = Get-DaysBack 'OneDrive'
Check ($null -ne $back -and [double] $back -ge 6.9 -and [double] $back -le 7.1) "and a source switched on that was never loaded starts 7 days back ($back)"
Check ((Invoke-Tool @{ SourceKey = 'Forms'; DisplayName = 'Microsoft Forms'; Services = 'MicrosoftForms' }) -eq $true -and [double] (Get-DaysBack 'Forms') -ge 6.9 -and [double] (Get-DaysBack 'Forms') -le 7.1) 'a source added with the tool starts 7 days back too'
Check ((Invoke-Tool @{ SourceKey = 'PowerBI'; Note = 'a note' }) -eq $true -and $null -eq (Get-DaysBack 'PowerBI')) 'a source that was already on, waiting for its first load, is not moved by another change'

$said = Invoke-Tool @{ SourceKey = 'Planner'; Services = 'Planner'; StartDaysBack = 25 }
Check ($said -like '*25 day(s) back*intake limit of 7*' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.Source WHERE SourceKey = 'Planner'") -eq 0) 'a new source with a first load of 25 days is refused, and nothing is added'
$said = Invoke-Tool @{ SourceKey = 'Planner'; Services = 'Planner'; StartDaysBack = 0 }
Check ($said -like "*$global day(s) back*intake limit of 7*") 'so is one with no skip at all, which would start at the boundary'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1'") -eq 0) 'a refusal logs no override'
Check ((Invoke-Tool @{ SourceKey = 'Planner'; Services = 'Planner'; StartDaysBack = 25; OverrideIntakeLimit = $true; OverrideReason = 'a review of last month' }) -eq $true -and [double] (Get-DaysBack 'Planner') -ge 24.9 -and [double] (Get-DaysBack 'Planner') -le 25.1) 'with the override it is added, starting 25 days back'
$logged = [string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) CONCAT(Action, N'|', UserName, N'|', Detail) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1' ORDER BY LogId DESC")
Check ($logged -like 'Admin|?*|*Planner*25 day(s) back*limit of 7*Reason: a review of last month') 'and the override is in the access log with the account and the reason'
Check ((Invoke-Tool @{ SourceKey = 'Planner'; StartDaysBack = 3 }) -eq $true -and [double] (Get-DaysBack 'Planner') -le 3.1) '-StartDaysBack within 7 days needs no override'

# 7 records of 40 days ago and 5 of today, in the daily counts the tool reads.
Invoke-TestSql -Sql "INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES (DATEADD(DAY, -40, CAST(SYSUTCDATETIME() AS DATE)), 'Teams', 'RetentionTest', 7), (CAST(SYSUTCDATETIME() AS DATE), 'Teams', 'RetentionTest', 5);"
$lines = "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1'"
$before = [int] (Invoke-TestSql -Scalar -Sql $lines)
$said = Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 20; Note = 'not saved either' }
Check ($said -like '*about 7 record(s) older than *Z. Nothing was changed.*-DeleteOlderRecords*' -and [string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(RetentionDays, '/', Note) FROM audit.Source WHERE SourceKey = 'Teams'") -notmatch '20/|not saved' -and [int] (Invoke-TestSql -Scalar -Sql $lines) -eq $before) 'a shorter -RetentionDays is refused with the count of records it would delete, and nothing is changed or logged'
Check ((Invoke-Tool @{ SourceKey = 'Teams'; DeleteOlderRecords = $true }) -like '*goes with -RetentionDays*') 'the switch that confirms it does nothing by itself'
Check ((Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 20; DeleteOlderRecords = $true }) -eq $true -and [int] (Invoke-TestSql -Scalar -Sql "SELECT RetentionDays FROM audit.Source WHERE SourceKey = 'Teams'") -eq 20) '-RetentionDays 20 with -DeleteOlderRecords gives a source a retention of its own'
Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) CONCAT(Action, N'|', Detail) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1' ORDER BY LogId DESC") -like "Admin|Source Teams: RetentionDays (the database's) -> 20. Confirmed: about 7 record(s) older than *Z to be deleted") 'and the change is in the access log, with the count'
Invoke-TestSql -Sql "DELETE FROM audit.OperationDaily WHERE Operation = 'RetentionTest';"
Check ((Invoke-TestSql -Scalar -Sql "SELECT (SELECT * FROM audit.Source WHERE SourceKey = 'Teams' FOR JSON AUTO)") -match 'Our Teams.*MicrosoftTeams,Yammer') 'and leaves the rest of the source as it was'
$said = Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 45 }
Check ($said -like '*keeping records 45 day(s)*intake limit of 30*' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT RetentionDays FROM audit.Source WHERE SourceKey = 'Teams'") -eq 20) '-RetentionDays 45 is refused, and the 20 stays'
$before = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1'")
Check ((Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 45; OverrideIntakeLimit = $true }) -eq $true -and [int] (Invoke-TestSql -Scalar -Sql "SELECT RetentionDays FROM audit.Source WHERE SourceKey = 'Teams'") -eq 45) 'with the override it is taken'
Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1' AND Detail LIKE N'%Teams%45 day(s)%no reason given%'") -eq 1 -and
       [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1'") -eq $before + 2 -and
       [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'tools/Set-AuditSearchSource.ps1' AND Detail = N'Source Teams: RetentionDays 20 -> 45'") -eq 1) 'and the override logged once, saying no reason was given, beside the change; longer, it needs no other switch'
Check ((Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 0 }) -eq $true -and $null -eq (Invoke-TestSql -Scalar -Sql "SELECT RetentionDays FROM audit.Source WHERE SourceKey = 'Teams'")) '-RetentionDays 0 takes the source''s own retention away'
$said = Invoke-Tool @{ SourceKey = 'Nothing'; RetentionDays = 10 }
Check ($said -like "*There is no source 'Nothing'*") 'a retention for a source that does not exist is refused'

# The installer asks the same before it shortens the database's own retention, and counts the records themselves too.
function Invoke-InstallerRetention([hashtable] $With) { try { [void] (& $installer -SqlServer $SqlServer -Database $Database -TrustServerCertificate:$TrustServerCertificate @With 6>$null 3>$null); $true } catch { "$_" } }
$kept = "SELECT Value FROM audit.PipelineSetting WHERE Name = N'RetentionDays'"
Invoke-TestSql -Sql "INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES (DATEADD(DAY, -40, CAST(SYSUTCDATETIME() AS DATE)), 'Teams', 'RetentionTest', 1234), (CAST(SYSUTCDATETIME() AS DATE), 'Teams', 'RetentionTest', 5);"
$said = Invoke-InstallerRetention @{ RetentionDays = 30 }
Check ($said -like 'Records are kept 180 days now. With 30 the next purge deletes about 1*234 record(s) older than that, for good. Nothing was changed.*-DeleteOlderRecords*' -and [string] (Invoke-TestSql -Scalar -Sql $kept) -eq '180') 'the installer refuses a shorter -RetentionDays with the count of records it would delete'
Check ((Invoke-InstallerRetention @{ RetentionDays = 30; DeleteOlderRecords = $true }) -eq $true -and [string] (Invoke-TestSql -Scalar -Sql $kept) -eq '30') 'and takes it with -DeleteOlderRecords'
Invoke-TestSql -Sql "DELETE FROM audit.OperationDaily WHERE Operation = 'RetentionTest';"
Check ((Invoke-InstallerRetention @{ RetentionDays = 20 }) -eq $true -and [string] (Invoke-TestSql -Scalar -Sql $kept) -eq '20') 'where no record is that old there is nothing to confirm'
Invoke-TestSql -Sql "UPDATE audit.PipelineSetting SET Value = N'180' WHERE Name = N'RetentionDays';"

# The tool that stops a purge knows a conversion of a field table, which holds the purge's lock as well as its own.
$holder = [System.Data.SqlClient.SqlConnection]::new("Data Source=$SqlServer;Initial Catalog=$Database;Integrated Security=True;Encrypt=True;TrustServerCertificate=$([bool] $TrustServerCertificate);Pooling=False")
try {
    $holder.Open()
    $cmd = $holder.CreateCommand()
    $cmd.CommandText = "EXEC sp_getapplock N'AuditSearch.Purge', N'Exclusive', N'Session', 0; EXEC sp_getapplock N'AuditSearch.Convert', N'Exclusive', N'Session', 0;"
    [void] $cmd.ExecuteNonQuery()
    $said = & (Join-Path $root 'tools' 'Stop-AuditSearchPurge.ps1') -SqlServer $SqlServer -Database $Database -TrustServerCertificate:$TrustServerCertificate 6>&1 | Out-String
    Check ($said -match 'a field table is being converted' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq 0) 'the stop tool tells a conversion from a purge, and sets nothing'
}
finally { $holder.Dispose() }

# A database from before the per-source retention column: the tool still lists, switches and skips, and refuses only -RetentionDays.
Invoke-TestSql -Sql 'ALTER TABLE audit.Source DROP CONSTRAINT CK_Source_Retention; ALTER TABLE audit.Source DROP COLUMN RetentionDays;'
try {
    $said = Invoke-Tool @{ SourceKey = 'Teams'; RetentionDays = 20 }
    Check ($said -like '*older than the tool*Nothing was changed*') 'on a database without the retention column -RetentionDays is refused, saying to run the installer'
    Check ((Invoke-Tool @{ SourceKey = 'Teams'; Disable = $true }) -eq $true -and [int] (Invoke-TestSql -Scalar -Sql "SELECT CAST(Enabled AS INT) FROM audit.Source WHERE SourceKey = 'Teams'") -eq 0) 'and every other change still works there'
    Check ((Invoke-Tool @{ List = $true }) -eq $true) 'and so does -List'
}
finally { Invoke-Install }
Check ($null -ne (Invoke-TestSql -Scalar -Sql "SELECT COL_LENGTH(N'audit.Source', N'RetentionDays')")) 'the installer puts the column back'

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
