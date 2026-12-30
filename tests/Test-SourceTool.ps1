#Requires -Version 7.2
<#
.SYNOPSIS
    The rules of tools\Set-AuditSearchSource.ps1, as pure functions: a change keeps what it is not given, and a
    source the load would refuse is refused before it is saved. Runs anywhere; it does not touch SQL Server.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools' 'Set-AuditSearchSource.ps1') -SqlServer 'none' -List
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }
function Refused([scriptblock] $Do, [string] $Like) { try { & $Do | Out-Null; return $false } catch { return $_.Exception.Message -like $Like } }

Check ((ConvertTo-SourceList ' a, b,,A ,c ') -eq 'a,b,c') 'a filter is trimmed, its blanks and repeats dropped'
Check ($null -eq (ConvertTo-SourceList '') -and $null -eq (ConvertTo-SourceList ' , ')) 'an empty filter is none'

$r = Resolve-SourceChange -SourceKey 'Teams' -Existing $null -Given @{ Services = 'MicrosoftTeams' }
Check ($r.DisplayName -eq 'Teams' -and $r.Services -eq 'MicrosoftTeams' -and $r.Enabled -and $r.SortOrder -eq 100 -and $null -eq $r.RecordTypes) 'a new source takes the defaults for what is not given'

$sp = @{ DisplayName = 'SharePoint'; Services = 'SharePoint'; RecordTypes = $null; Operations = $null; RequiredService = 'SharePoint'; Note = 'n'; SortOrder = 10; Enabled = $true }
$r = Resolve-SourceChange -SourceKey 'SharePoint' -Existing $sp -Given @{ Enabled = $false }
Check (-not $r.Enabled -and $r.Services -eq 'SharePoint' -and $r.RequiredService -eq 'SharePoint' -and $r.SortOrder -eq 10 -and $r.Note -eq 'n') 'a change keeps everything it is not given'
$r = Resolve-SourceChange -SourceKey 'SharePoint' -Existing $sp -Given @{ Operations = 'FileDownloaded, FileUploaded' }
Check ($r.Operations -eq 'FileDownloaded,FileUploaded' -and $r.Services -eq 'SharePoint') 'operations added to a source narrow it and leave its service'
$r = Resolve-SourceChange -SourceKey 'SharePoint' -Existing $sp -Given @{ RequiredService = '' }
Check ($null -eq $r.RequiredService) "a value given as '' is emptied"

Check (Refused { Resolve-SourceChange -SourceKey 'SharePoint' -Existing $sp -Given @{ Services = '' } } '*every audit record in the tenant*') 'a source left with no filter is refused'
Check (Refused { Resolve-SourceChange -SourceKey 'Share__Point' -Existing $null -Given @{ Services = 'SharePoint' } } '*single underscores*') 'a key with two underscores is refused: it could take a list table''s name'
Check (Refused { Resolve-SourceChange -SourceKey 'Share_' -Existing $null -Given @{ Services = 'SharePoint' } } '*must not end with an underscore*') 'a new key ending in an underscore is refused: its list tables would read as another source''s'
Check ((Resolve-SourceChange -SourceKey 'Share_' -Existing $sp -Given @{ Enabled = $false }).SourceKey -eq 'Share_') 'a source that has such a key already can still be changed'
Check (Refused { Resolve-SourceChange -SourceKey 'X' -Existing $null -Given @{ Services = 'A,B'; RecordTypes = 'T' } } '*one service*') 'record types with two services is refused'
Check (Refused { Resolve-SourceChange -SourceKey 'bad key' -Existing $null -Given @{ Services = 'A' } } '*letters, digits and single underscores*') 'a key that cannot name a table is refused'
Check (Refused { Resolve-SourceChange -SourceKey '1st' -Existing $null -Given @{ Services = 'A' } } '*start with a letter*') 'so is one starting with a digit'
Check (Refused { Resolve-SourceChange -SourceKey 'X' -Existing $null -Given @{ Operations = ('Op,' * 600) + 'Z' + ('a' * 2100) } } '*Split it into two sources*') 'a filter too long for the table is refused, not cut'

# The intake rules: a first load of 7 days at most and retention of 30 at most, unless overridden, and an override gives a line to log.
Check ($null -eq (Test-IntakeLimit -Rule FirstLoad -Days 7 -SourceKey 'Teams') -and $null -eq (Test-IntakeLimit -Rule Retention -Days 30 -SourceKey 'Teams')) 'a first load of 7 days and retention of 30 are within the intake rules'
Check (Refused { Test-IntakeLimit -Rule FirstLoad -Days 8 -SourceKey 'Teams' } '*over the intake limit of 7 day(s)*-OverrideIntakeLimit*') 'a first load of 8 days is refused, and the refusal names the override'
Check (Refused { Test-IntakeLimit -Rule Retention -Days 31 -SourceKey 'Teams' } '*over the intake limit of 30 day(s)*Nothing was changed*') 'retention of 31 days is refused'
$line = Test-IntakeLimit -Rule Retention -Days 90 -SourceKey 'Entra' -Override $true -Reason ' quarterly review '
Check ($line -like '*Entra*90 day(s)*limit of 30*Reason: quarterly review') 'with the override, retention of 90 days gives a line to log that carries the reason'
Check ((Test-IntakeLimit -Rule FirstLoad -Days 25 -SourceKey 'Teams' -Override $true) -like '*25 day(s) back*no reason given') 'an override with no reason says so in its line'

$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $true -Given $null -BoundaryDays 180
Check ($f.Days -eq 7 -and $f.Auto -and $null -eq $f.Log) 'a source added or switched on, never loaded, starts 7 days back where the boundary is further'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $true -Given $null -BoundaryDays 5
Check ($null -eq $f.Days -and $null -eq $f.Log) 'where the boundary is nearer than 7 days the source is left to it'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given $null -BoundaryDays 180
Check ($null -eq $f.Days) 'a source not being switched on is left alone: one waiting for a 25-day first load keeps it'
$f = Resolve-FirstLoadStart -SourceKey 'SharePoint' -NeverLoaded $false -Enabling $true -Given $null -BoundaryDays 180
Check ($null -eq $f.Days) 'a source that has data and is switched back on is not a first load'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $true -Given $null -BoundaryDays 180 -Override $true -Reason 'migration'
Check ($null -eq $f.Days -and $f.Log -like '*180 day(s) back*Reason: migration') 'with the override and no days, the first load is left at the boundary, and logged'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 5 -BoundaryDays 180
Check ($f.Days -eq 5 -and -not $f.Auto -and $null -eq $f.Log) '-StartDaysBack 5 on a source never loaded is taken'
Check (Refused { Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 25 -BoundaryDays 180 } '*25 day(s) back*intake limit of 7*') '-StartDaysBack 25 on a source never loaded is refused'
Check (Refused { Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 0 -BoundaryDays 180 } '*180 day(s) back*intake limit of 7*') 'so is -StartDaysBack 0 there: no skip is a first load from the boundary'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 0 -BoundaryDays 7
Check ($f.Days -eq 0 -and $null -eq $f.Log) '-StartDaysBack 0 is taken where the boundary is within 7 days'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 25 -BoundaryDays 180 -Override $true -Reason 'audit'
Check ($f.Days -eq 25 -and $f.Log -like '*25 day(s) back*Reason: audit') 'with the override -StartDaysBack 25 is taken, and logged'
$f = Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 25 -BoundaryDays 6
Check ($f.Days -eq 25 -and $null -eq $f.Log) '-StartDaysBack past a boundary of 6 days reaches 6: within the rule'
Check (Refused { Resolve-FirstLoadStart -SourceKey 'Teams' -NeverLoaded $true -Enabling $false -Given 25 -BoundaryDays 7 -KeptDays 30 } '*25 day(s) back*intake limit of 7*') 'where FirstLoadDays is 7 as well: the start given would stand in its place'
$f = Resolve-FirstLoadStart -SourceKey 'SharePoint' -NeverLoaded $false -Enabling $false -Given 20 -BoundaryDays 180
Check ($f.Days -eq 20 -and $null -eq $f.Log) '-StartDaysBack 20 on a source that has data skips ahead as before, with no limit'

# A shorter retention deletes records: refused with the count until confirmed, and every change gives a line to log.
$cut = [datetime] '2026-01-02 03:04'
Check (Refused { Resolve-RetentionChange -SourceKey 'Teams' -OwnDays $null -Days 20 -DatabaseDays 180 -Records 1234567 -Cutoff $cut } '*kept 180 day(s) now, and with 20 the next purge deletes for good about 1,234,567 record(s) older than 2026-01-02 03:04Z. Nothing was changed.*-DeleteOlderRecords*') 'a shorter retention is refused, saying about how many records it deletes, older than when, and the switch'
Check (Refused { Resolve-RetentionChange -SourceKey 'Teams' -OwnDays 30 -Days 29 -DatabaseDays 180 -Records $null } '*kept 30 day(s) now*could not be counted*-DeleteOlderRecords*') 'so is one shorter than the source''s own by a day, also where the records could not be counted'
$c = Resolve-RetentionChange -SourceKey 'Teams' -OwnDays $null -Days 20 -DatabaseDays 180 -Records 1234567 -Cutoff $cut -Confirmed $true
Check ($c.Shorter -and $c.Log -eq "Source Teams: RetentionDays (the database's) -> 20. Confirmed: about 1,234,567 record(s) older than 2026-01-02 03:04Z to be deleted") 'confirmed, it is taken, and the line to log has the old value, the new one and the count'
$c = Resolve-RetentionChange -SourceKey 'Teams' -OwnDays 20 -Days 0 -DatabaseDays 180
Check (-not $c.Shorter -and $c.Longer -and $c.Log -eq "Source Teams: RetentionDays 20 -> (the database's)") 'a longer retention needs no confirmation, and is logged too'
$c = Resolve-RetentionChange -SourceKey 'Teams' -OwnDays 90 -Days 60 -DatabaseDays 30
Check (-not $c.Shorter -and -not $c.Longer -and $c.Log) 'a value past the database''s days changes nothing that is kept: no confirmation'
Check ($null -eq (Resolve-RetentionChange -SourceKey 'Teams' -OwnDays 20 -Days 20 -DatabaseDays 180).Log) 'the same value again logs nothing'

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
