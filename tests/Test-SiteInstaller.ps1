#Requires -Version 7.2
<#
.SYNOPSIS
    The site installer's decisions, as pure functions: a re-run keeps what it is not given.
    Runs anywhere; it does not touch IIS.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'web' 'Install-AuditSearchSite.ps1')
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

$had = 'Server=sql01;Database=AuditProd;Integrated Security=true;Encrypt=true;TrustServerCertificate=true;Application Name=AuditSearch-Web'

$r = Resolve-SiteSetting -Given @() -ConnectionString '' -PoolIdentityType '' -PoolUserName '' -SiteExists $false -SqlServer '' -Database 'PurviewAuditSearch' -TrustServerCertificate $false -AppPoolIdentity ''
Check (-not $r.SqlServer) 'a new site with no -SqlServer has none (the installer refuses)'
Check ($r.Database -eq 'PurviewAuditSearch' -and -not $r.TrustServerCertificate -and $r.NewBinding -and -not $r.KeepPoolIdentity) 'a new site takes the defaults and gets a binding'

$r = Resolve-SiteSetting -Given @() -ConnectionString $had -PoolIdentityType 'SpecificUser' -PoolUserName 'CONTOSO\svc-auditweb$' -SiteExists $true -SqlServer '' -Database 'PurviewAuditSearch' -TrustServerCertificate $false -AppPoolIdentity ''
Check ($r.SqlServer -eq 'sql01') 'a re-run keeps the SQL Server'
Check ($r.Database -eq 'AuditProd') 'a re-run keeps the database'
Check ($r.TrustServerCertificate -eq $true) 'a re-run keeps TrustServerCertificate'
Check ($r.AppPoolIdentity -eq 'CONTOSO\svc-auditweb$' -and $r.KeepPoolIdentity) 'a re-run keeps the app pool''s account'
Check (-not $r.NewBinding) 'a re-run adds no binding'

$r = Resolve-SiteSetting -Given 'SqlServer', 'Database', 'AppPoolIdentity', 'HostName' -ConnectionString $had -PoolIdentityType '3' -PoolUserName 'CONTOSO\old$' -SiteExists $true -SqlServer 'sql02' -Database 'Other' -TrustServerCertificate $false -AppPoolIdentity 'CONTOSO\new$'
Check ($r.SqlServer -eq 'sql02' -and $r.Database -eq 'Other') 'what is given now wins'
Check ($r.AppPoolIdentity -eq 'CONTOSO\new$' -and -not $r.KeepPoolIdentity) 'a given account replaces the pool''s'
Check ($r.TrustServerCertificate -eq $true) 'TrustServerCertificate not given is still kept'
Check ($r.NewBinding) 'a host name asks for a binding'

$r = Resolve-SiteSetting -Given 'AppPoolIdentity' -ConnectionString $had -PoolIdentityType 'SpecificUser' -PoolUserName 'CONTOSO\old$' -SiteExists $true -SqlServer '' -Database 'x' -TrustServerCertificate $false -AppPoolIdentity ''
Check (-not $r.AppPoolIdentity -and -not $r.KeepPoolIdentity) "-AppPoolIdentity '' goes back to the pool's own identity"

$r = Resolve-SiteSetting -Given @() -ConnectionString 'Data Source=sql03;Initial Catalog=Db3;Integrated Security=true' -PoolIdentityType 'ApplicationPoolIdentity' -PoolUserName '' -SiteExists $true -SqlServer '' -Database 'x' -TrustServerCertificate $true -AppPoolIdentity ''
Check ($r.SqlServer -eq 'sql03' -and $r.Database -eq 'Db3') 'a connection string written by hand (Data Source, Initial Catalog) is read'
Check ($r.TrustServerCertificate -eq $true) 'a connection string that does not say keeps the value given'

Check ((ConvertTo-Thumbprint ([char] 0x200E + '3f 2a 9c')) -eq '3F2A9C') 'a thumbprint loses its spaces and the invisible mark'
Check (Test-BootstrapAdmin 'CONTOSO\avery.admin') 'DOMAIN\name is a bootstrap administrator'
Check (-not (Test-BootstrapAdmin 'avery@contoso.com')) 'a UPN is refused'
Check (-not (Test-BootstrapAdmin 'avery')) 'a bare name is refused'
Check (-not (Test-BootstrapAdmin '')) 'an empty value is refused'

# The job server installer: a refused task registration stops it (module cmdlets ignore the script's
# ErrorActionPreference in every PowerShell 7), and the task is read back.
$job = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..' 'tools' 'Install-AuditSearchJobServer.ps1'), [ref] $null, [ref] $null)
$calls = $job.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
$reg = @($calls | Where-Object { $_.GetCommandName() -eq 'Register-ScheduledTask' })
Check ($reg.Count -eq 1 -and $reg[0].Extent.Text -match '-ErrorAction Stop') 'the task registration stops the installer when it is refused'
$text = $job.Extent.Text
Check ($text.Contains('$got = Get-ScheduledTask -TaskName $TaskName') -and $text.Contains('$_.Arguments -eq $arguments')) 'the task is read back and must run this script as the account given'

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
