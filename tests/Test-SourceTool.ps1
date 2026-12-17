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
Check (Refused { Resolve-SourceChange -SourceKey 'X' -Existing $null -Given @{ Services = 'A,B'; RecordTypes = 'T' } } '*one service*') 'record types with two services is refused'
Check (Refused { Resolve-SourceChange -SourceKey 'bad key' -Existing $null -Given @{ Services = 'A' } } '*letters, digits and single underscores*') 'a key that cannot name a table is refused'
Check (Refused { Resolve-SourceChange -SourceKey '1st' -Existing $null -Given @{ Services = 'A' } } '*start with a letter*') 'so is one starting with a digit'
Check (Refused { Resolve-SourceChange -SourceKey 'X' -Existing $null -Given @{ Operations = ('Op,' * 600) + 'Z' + ('a' * 2100) } } '*Split it into two sources*') 'a filter too long for the table is refused, not cut'

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
