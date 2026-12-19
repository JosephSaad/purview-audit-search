<#
.SYNOPSIS
    Installs or updates the Purview Audit Search site on IIS (Windows Server 2019 or later).

.DESCRIPTION
    Safe to run again: run it to update the site's files or to change a setting. A setting not given again keeps
    what the site has: the SQL Server, the database and TrustServerCertificate in the connection string, the
    bootstrap administrators, the app pool's account, the folder and the bindings.

      1. Installs the IIS role services the site needs (Windows authentication, static content, logging, request
         filtering, the management console).
      2. Checks for the ASP.NET Core 10 Hosting Bundle, installing it from -HostingBundlePath when given.
      3. Publishes the app (when -PackagePath is a folder holding AuditSearch.csproj, which needs the .NET 10 SDK)
         or copies a published folder or zip into -PhysicalPath, keeping appsettings.Production.json.
      4. Writes appsettings.Production.json: the connection string and the bootstrap administrators
         (-BootstrapAdmins), the first people who can open Admin and grant everyone else.
      5. Creates the app pool (no managed code, the given identity) and the site, with an HTTPS binding when
         -CertificateThumbprint is given.
      6. Turns Windows authentication on and anonymous authentication off.

    The site is offline from step 3 to step 6, and back online whether they succeed or fail. Every input is checked
    before it goes offline. -WhatIf checks the inputs, lists what would change, and changes nothing.

    The site reads the database Install-AuditSearch.ps1 creates. Its account needs to be in the database role
    AuditSearchWebApp: run Install-AuditSearch.ps1 -WebAppAccount with the same account as -AppPoolIdentity.

.PARAMETER PackagePath
    The app to install: a folder holding AuditSearch.csproj, a published folder, or a zip of one.
    Default: the AuditSearch folder beside this script.

.PARAMETER SqlServer
    The SQL Server instance. Needed the first time; omitted, the site keeps the one it has.

.PARAMETER BootstrapAdmins
    The first administrators, as DOMAIN\name (accounts, not groups). They hold Admin whatever the database says:
    keep the list short, and grant everyone else in Admin > Access. Omitted: the list the site has is kept.

.PARAMETER AppPoolIdentity
    The account the site runs as, and signs in to SQL Server as. A group managed service account (DOMAIN\name$, no
    password) is best. Omitted: the account the pool runs as already, or for a new pool its own identity, which
    reaches a remote SQL Server as the machine account (DOMAIN\HOST$). An empty value (-AppPoolIdentity '') goes
    back to the pool's own identity.

.EXAMPLE
    .\Install-AuditSearchSite.ps1 -SqlServer sql01 -BootstrapAdmins 'CONTOSO\avery.admin' `
        -AppPoolIdentity 'CONTOSO\svc-auditweb$' -HostName auditsearch.contoso.com -CertificateThumbprint 3F2A...
.EXAMPLE
    .\Install-AuditSearchSite.ps1      # an update: every setting is kept
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $PackagePath,
    [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [string[]] $BootstrapAdmins = @(),
    [string] $SiteName = 'AuditSearch',
    [string] $PhysicalPath = 'C:\inetpub\AuditSearch',
    [string] $HostName = '',
    [int] $Port = 0,
    [string] $CertificateThumbprint,
    [string] $AppPoolIdentity,
    [pscredential] $AppPoolCredential,
    [string] $HostingBundlePath,
    [switch] $SkipFeatureInstall
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-Step([string] $Text) { Write-Host "==> $Text" -ForegroundColor Cyan }

function ConvertTo-Thumbprint {
    <# A certificate thumbprint as the store names it: hex digits only, in capitals. The certificate dialog copies it
       with spaces and an invisible mark in front, which makes the lookup fail. Pure, for the tests. #>
    param([string] $Value)
    ($Value -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
}

function Resolve-SiteSetting {
    <#
        What this run installs with: each setting given now, else what the site has already, else the default.
        Pure, for the tests.
    #>
    param(
        [string[]] $Given,                 # the parameters given this time
        [string] $ConnectionString,        # the site's, from appsettings.Production.json; empty for a new site
        [string] $PoolIdentityType,        # the app pool's processModel.identityType; empty for a new pool
        [string] $PoolUserName,
        [bool] $SiteExists,
        [string] $SqlServer, [string] $Database, [bool] $TrustServerCertificate, [string] $AppPoolIdentity
    )
    $r = [ordered] @{ SqlServer = $SqlServer; Database = $Database; TrustServerCertificate = $TrustServerCertificate
                      AppPoolIdentity = $AppPoolIdentity; KeepPoolIdentity = $false; NewBinding = $true }
    if ($ConnectionString) {
        $b = New-Object System.Data.Common.DbConnectionStringBuilder
        $b.set_ConnectionString($ConnectionString)
        $had = { param($names) foreach ($n in $names) { if ($b.ContainsKey($n)) { return [string] $b[$n] } } '' }
        $server = & $had 'Server', 'Data Source'
        $db = & $had 'Database', 'Initial Catalog'
        $trust = & $had 'TrustServerCertificate', 'Trust Server Certificate'
        if ($Given -notcontains 'SqlServer' -and $server) { $r.SqlServer = $server }
        if ($Given -notcontains 'Database' -and $db) { $r.Database = $db }
        if ($Given -notcontains 'TrustServerCertificate' -and $trust) { $r.TrustServerCertificate = $trust -in 'true', 'yes' }
    }
    # The pool's own account when none is given; -AppPoolIdentity '' asks for the pool's own identity.
    if ($Given -notcontains 'AppPoolIdentity' -and "$PoolIdentityType" -in 'SpecificUser', '3' -and $PoolUserName) {
        $r.AppPoolIdentity = $PoolUserName
        $r.KeepPoolIdentity = $true
    }
    # A binding for a new site, or when one is asked for: a certificate, a host name or a port.
    $r.NewBinding = -not $SiteExists -or $Given -contains 'CertificateThumbprint' -or $Given -contains 'HostName' -or $Given -contains 'Port'
    [pscustomobject] $r
}

function Test-BootstrapAdmin {
    <# True when the value is DOMAIN\name. The site matches these on the sign-in name, so a group or a UPN never matches. Pure, for the tests. #>
    param([string] $Value)
    $Value -match '^[^\\/@\s][^\\/@]*\\[^\\/@]+$'
}

# Dot-sourced by the tests for the functions above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

if ($env:OS -ne 'Windows_NT') { throw 'This installer runs on Windows Server, on the web server itself.' }
# Under PowerShell 7 the WebAdministration module loads in a hidden Windows PowerShell session, and its IIS: drive
# is not visible here: the install would stop halfway, after the files were copied.
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this in Windows PowerShell 5.1 (powershell.exe), not PowerShell 7: the IIS provider it uses is not available there. Nothing was changed.' }
$me = [Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this from an elevated PowerShell (Run as administrator).' }

if (-not $PackagePath) { $PackagePath = Join-Path $PSScriptRoot 'AuditSearch' }
if (-not (Test-Path $PackagePath)) { throw "-PackagePath '$PackagePath' does not exist. Nothing was changed." }
foreach ($a in $BootstrapAdmins) {
    if (-not (Test-BootstrapAdmin $a)) { throw "-BootstrapAdmins '$a' is not DOMAIN\name. The site matches these on the sign-in name: a group or a UPN never matches. Grant groups in Admin > Access. Nothing was changed." }
}
if ($AppPoolCredential -and -not $AppPoolIdentity) { $AppPoolIdentity = $AppPoolCredential.UserName; $PSBoundParameters['AppPoolIdentity'] = $AppPoolIdentity }
if ($PSBoundParameters.ContainsKey('AppPoolIdentity') -and $AppPoolIdentity -and -not $AppPoolIdentity.EndsWith('$') -and -not $AppPoolCredential) {
    # Written without one, the pool's stored password became empty and the pool stopped starting.
    throw "-AppPoolIdentity '$AppPoolIdentity' is an ordinary account: give its password with -AppPoolCredential (Get-Credential), or use a gMSA (a name ending in `$). Nothing was changed."
}
if ($CertificateThumbprint) {
    $CertificateThumbprint = ConvertTo-Thumbprint $CertificateThumbprint
    if (-not (Test-Path "Cert:\LocalMachine\My\$CertificateThumbprint")) { throw "The certificate $CertificateThumbprint is not in Local Computer > Personal. Nothing was changed." }
}

# ---- 1. IIS -----------------------------------------------------------------------------------
if (-not $SkipFeatureInstall -and $PSCmdlet.ShouldProcess('IIS role services', 'Install')) {
    Write-Step 'IIS role services'
    $features = 'Web-Server', 'Web-Default-Doc', 'Web-Static-Content', 'Web-Http-Errors', 'Web-Http-Logging',
                'Web-Filtering', 'Web-Windows-Auth', 'Web-Mgmt-Console'
    $r = Install-WindowsFeature -Name $features
    if ($r.RestartNeeded -eq 'Yes') { Write-Warning 'Windows asks for a restart to finish installing IIS. Restart, then run this again.' }
}
Import-Module WebAdministration

# ---- What the site has, and the inputs, before anything changes --------------------------------
$siteBefore = Get-Website -Name $SiteName
$poolName = if ($siteBefore) { [string] $siteBefore.applicationPool } else { $SiteName }
$poolPath = "IIS:\AppPools\$poolName"
if ($siteBefore -and -not $PSBoundParameters.ContainsKey('PhysicalPath')) { $PhysicalPath = [Environment]::ExpandEnvironmentVariables($siteBefore.physicalPath) }
# The files are mirrored into the folder, which removes what else it holds: never a folder of something else.
$kept = 'logs', 'appsettings.Production.json', 'app_offline.htm'
if ((Test-Path $PhysicalPath) -and -not (Test-Path (Join-Path $PhysicalPath 'AuditSearch.dll')) -and
    @(Get-ChildItem -LiteralPath $PhysicalPath -Force | Where-Object Name -notin $kept).Count) {
    throw "$PhysicalPath holds files that are not this site's, which installing would remove: give -PhysicalPath an empty folder or the site's own. Nothing was changed."
}
$settingsPath = Join-Path $PhysicalPath 'appsettings.Production.json'
$settings = if (Test-Path $settingsPath) { Get-Content $settingsPath -Raw | ConvertFrom-Json } else { [pscustomobject] @{} }
$before = if ($settings.PSObject.Properties['AuditSearch'] -and $settings.AuditSearch.PSObject.Properties['ConnectionString']) { [string] $settings.AuditSearch.ConnectionString } else { '' }
$poolType = ''; $poolUser = ''
if (Test-Path $poolPath) {
    $pm = Get-ItemProperty $poolPath -Name processModel
    $poolType = [string] $pm.identityType; $poolUser = [string] $pm.userName
}
$site = Resolve-SiteSetting -Given @($PSBoundParameters.Keys) -ConnectionString $before -PoolIdentityType $poolType -PoolUserName $poolUser `
    -SiteExists ([bool] $siteBefore) -SqlServer $SqlServer -Database $Database -TrustServerCertificate ([bool] $TrustServerCertificate) -AppPoolIdentity $AppPoolIdentity
if (-not $site.SqlServer) { throw 'Give -SqlServer the first time: the site has no connection string yet. Nothing was changed.' }
$SqlServer = $site.SqlServer; $Database = $site.Database; $AppPoolIdentity = $site.AppPoolIdentity
$trust = if ($site.TrustServerCertificate) { 'true' } else { 'false' }
$hadAdmins = $settings.PSObject.Properties['AuditSearch'] -and $settings.AuditSearch.PSObject.Properties['BootstrapAdmins'] -and @($settings.AuditSearch.BootstrapAdmins).Count -gt 0
if ($BootstrapAdmins.Count -eq 0 -and -not $hadAdmins) {
    Write-Warning 'No -BootstrapAdmins: nobody can open the site until a grant exists, and only an administrator can make one. Run this again with -BootstrapAdmins.'
}

Write-Host "    site '$SiteName' in $PhysicalPath, app pool '$poolName' as $(if ($AppPoolIdentity) { $AppPoolIdentity } else { "IIS APPPOOL\$poolName" })"
Write-Host "    database $Database on $SqlServer (TrustServerCertificate=$trust)"
if (-not $PSCmdlet.ShouldProcess("site '$SiteName' in $PhysicalPath", 'Install or update')) { return }

# ---- 2. The Hosting Bundle --------------------------------------------------------------------
Write-Step 'ASP.NET Core 10 Hosting Bundle'
function Test-HostingBundle {
    $module = Join-Path $env:ProgramFiles 'IIS\Asp.Net Core Module\V2\aspnetcorev2.dll'
    $fw = Join-Path $env:ProgramFiles 'dotnet\shared\Microsoft.AspNetCore.App'
    (Test-Path $module) -and (Test-Path $fw) -and [bool] (Get-ChildItem $fw -Directory | Where-Object Name -like '10.*')
}
if (-not (Test-HostingBundle)) {
    if (-not $HostingBundlePath) {
        throw 'The ASP.NET Core 10 Hosting Bundle is not installed. Download "Hosting Bundle" for .NET 10 from https://dotnet.microsoft.com/download/dotnet/10.0 and pass it with -HostingBundlePath, or install it and run this again. Nothing was changed.'
    }
    $p = Start-Process -FilePath $HostingBundlePath -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "The Hosting Bundle installer failed with exit code $($p.ExitCode)." }
    if (-not (Test-HostingBundle)) { throw 'The Hosting Bundle installed, but the ASP.NET Core module or the 10.x runtime is still missing.' }
    & net stop was /y | Out-Null; & net start w3svc | Out-Null
}

# ---- 3. The files -----------------------------------------------------------------------------
Write-Step "Site files in $PhysicalPath"
$staging = Join-Path ([IO.Path]::GetTempPath()) ('AuditSearch-' + [guid]::NewGuid().ToString('N'))
$offline = Join-Path $PhysicalPath 'app_offline.htm'
New-Item -ItemType Directory -Force $staging | Out-Null
try {
    $src = (Resolve-Path $PackagePath).Path
    if ((Get-Item $src).PSIsContainer -and (Test-Path (Join-Path $src 'AuditSearch.csproj'))) {
        if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw 'Publishing from source needs the .NET 10 SDK; or pass a published folder or zip.' }
        & dotnet publish (Join-Path $src 'AuditSearch.csproj') -c Release -o $staging --nologo | Out-Host
        if ($LASTEXITCODE) { throw 'dotnet publish failed.' }
    }
    elseif ($src -like '*.zip') { Expand-Archive -Path $src -DestinationPath $staging -Force }
    else { Copy-Item -Path (Join-Path $src '*') -Destination $staging -Recurse -Force }
    if (-not (Test-Path (Join-Path $staging 'AuditSearch.dll'))) { throw "No AuditSearch.dll in ${PackagePath}: is it the published app?" }

    New-Item -ItemType Directory -Force $PhysicalPath, (Join-Path $PhysicalPath 'logs') | Out-Null
    # Stop the site while its files change: app_offline.htm makes the module unload the app.
    Set-Content $offline '<p>Purview Audit Search is being updated. Try again in a minute.</p>'
    Start-Sleep -Seconds 2
    & robocopy $staging $PhysicalPath /MIR /XF appsettings.Production.json app_offline.htm /XD logs /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying the site files failed (robocopy $LASTEXITCODE)." }
    # Robocopy's 1 to 7 mean files were copied: success. Left set, a caller reads the whole install as failed.
    $global:LASTEXITCODE = 0

    # ---- 4. appsettings.Production.json -------------------------------------------------------
    Write-Step 'Settings'
    function Set-Prop($Object, [string] $Name, $Value) {
        if ($Object.PSObject.Properties[$Name]) { $Object.$Name = $Value } else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    }
    if (-not $settings.PSObject.Properties['AuditSearch']) { Set-Prop $settings 'AuditSearch' ([pscustomobject] @{}) }
    Set-Prop $settings.AuditSearch 'ConnectionString' "Server=$SqlServer;Database=$Database;Integrated Security=true;Encrypt=true;TrustServerCertificate=$trust;Application Name=AuditSearch-Web"
    if ($BootstrapAdmins.Count -gt 0) { Set-Prop $settings.AuditSearch 'BootstrapAdmins' @($BootstrapAdmins) }
    $settings | ConvertTo-Json -Depth 5 | Set-Content $settingsPath -Encoding utf8
    # The site connects the same way, so a certificate SQL Server's clients do not trust shows here, not as an
    # error page later. Signed in as whoever runs this, so only the handshake is judged.
    $probe = New-Object System.Data.SqlClient.SqlConnection "Server=$SqlServer;Database=master;Integrated Security=true;Encrypt=true;TrustServerCertificate=$trust;Connect Timeout=15"
    try { $probe.Open() }
    catch {
        if ($_.Exception.Message -match 'certificate|SSL Provider|TLS|principal name') {
            Write-Warning "The encrypted connection to $SqlServer failed: $($_.Exception.GetBaseException().Message) The site would fail the same way. If SQL Server uses its own self-signed certificate, run this again with -TrustServerCertificate."
        }
    }
    finally { $probe.Dispose() }

    # ---- 5. App pool and site -----------------------------------------------------------------
    Write-Step "App pool '$poolName' and site '$SiteName'"
    if (-not (Test-Path $poolPath)) { New-WebAppPool -Name $poolName | Out-Null }
    Set-ItemProperty $poolPath -Name managedRuntimeVersion -Value ''
    Set-ItemProperty $poolPath -Name managedPipelineMode -Value 'Integrated'
    Set-ItemProperty $poolPath -Name processModel.loadUserProfile -Value $true
    # Kept running: background exports (My exports) run in the site, and an idle pool stopped after 20 minutes
    # left a queued export waiting for the next visitor.
    Set-ItemProperty $poolPath -Name processModel.idleTimeout -Value ([timespan]::Zero)
    Set-ItemProperty $poolPath -Name startMode -Value 'AlwaysRunning'
    if ($site.KeepPoolIdentity) { $poolAccount = $AppPoolIdentity }   # left as it is, its stored password with it
    elseif ($AppPoolIdentity) {
        $pw = if ($AppPoolCredential) { $AppPoolCredential.GetNetworkCredential().Password } else { '' }
        Set-ItemProperty $poolPath -Name processModel -Value @{ userName = $AppPoolIdentity; password = $pw; identityType = 3 }
        $poolAccount = $AppPoolIdentity
    }
    else {
        Set-ItemProperty $poolPath -Name processModel.identityType -Value 4   # ApplicationPoolIdentity
        $poolAccount = "IIS APPPOOL\$poolName"
    }

    $https = [bool] $CertificateThumbprint
    if (-not $Port) { $Port = if ($https) { 443 } else { 80 } }
    if (-not $siteBefore) {
        New-Website -Name $SiteName -PhysicalPath $PhysicalPath -ApplicationPool $poolName -Port $Port -HostHeader $HostName -Ssl:$https | Out-Null
    }
    else {
        Set-ItemProperty "IIS:\Sites\$SiteName" -Name physicalPath -Value $PhysicalPath
        Set-ItemProperty "IIS:\Sites\$SiteName" -Name applicationPool -Value $poolName
    }
    # Started with the pool, not at the first visit, so background exports run after a restart. Needs IIS's
    # Application Initialization feature; without it the site starts at its first visit, as before.
    try { Set-ItemProperty "IIS:\Sites\$SiteName" -Name applicationDefaults.preloadEnabled -Value $true -ErrorAction Stop }
    catch { Write-Warning "Application Initialization is not installed: the site, and its background exports, start at its first visit after a restart. Install-WindowsFeature Web-AppInit (or Enable-WindowsOptionalFeature IIS-ApplicationInit) adds it." }
    if ($https) {
        $proto = 'https'
        if (-not (Get-WebBinding -Name $SiteName -Protocol https -Port $Port -HostHeader $HostName)) {
            New-WebBinding -Name $SiteName -Protocol https -Port $Port -HostHeader $HostName -SslFlags $(if ($HostName) { 1 } else { 0 })
        }
        elseif ($HostName -and (Get-WebBinding -Name $SiteName -Protocol https -Port $Port -HostHeader $HostName).sslFlags -ne 1) {
            # New-Website -Ssl makes the binding without SNI; a host-name binding needs it to share port 443.
            Set-WebBinding -Name $SiteName -BindingInformation "*:${Port}:$HostName" -PropertyName sslFlags -Value 1
        }
        # A binding that has a certificate already refuses a second one ("file already exists"), which stopped a
        # rerun or a renewal half way: the old one is taken off first.
        $binding = Get-WebBinding -Name $SiteName -Protocol https -Port $Port -HostHeader $HostName
        if ("$($binding.certificateHash)" -ne $CertificateThumbprint) {
            if ($binding.certificateHash) { $binding.RemoveSslCertificate() }
            $binding.AddSslCertificate($CertificateThumbprint, 'My')
        }
        foreach ($plain in @(Get-WebBinding -Name $SiteName -Protocol http)) {
            Write-Warning "The site still answers on HTTP ($($plain.bindingInformation)), unencrypted. Remove that binding in IIS Manager if it is not needed."
        }
    }
    elseif ($site.NewBinding -and -not ($siteBefore -and (Get-WebBinding -Name $SiteName -Protocol https))) {
        $proto = 'http'
        if (-not (Get-WebBinding -Name $SiteName -Protocol http -Port $Port -HostHeader $HostName)) {
            New-WebBinding -Name $SiteName -Protocol http -Port $Port -HostHeader $HostName
        }
        Write-Warning 'No -CertificateThumbprint: the site answers on HTTP only. Windows authentication still protects it, but audit records then cross the network unencrypted: use HTTPS in production.'
    }
    else {
        # No binding asked for, or a new host name or port for an HTTPS site without its certificate: the site keeps
        # its own. An HTTP binding next to the HTTPS one would send audit records unencrypted.
        if ($site.NewBinding) { Write-Warning 'The site uses HTTPS: give -CertificateThumbprint with -HostName or -Port to change its binding. Its bindings were kept.' }
        $have = @(Get-WebBinding -Name $SiteName | Sort-Object { if ($_.protocol -eq 'https') { 0 } else { 1 } })
        $proto = 'http'
        if ($have) {
            $parts = ([string] $have[0].bindingInformation).Split(':')
            $proto = [string] $have[0].protocol; $Port = [int] $parts[1]; $HostName = $parts[2]
        }
        Write-Host "    bindings kept: $(($have | ForEach-Object { "$($_.protocol) $($_.bindingInformation)" }) -join ', ')"
    }

    # ---- 6. Authentication --------------------------------------------------------------------
    Write-Step 'Windows authentication on, anonymous off'
    Set-WebConfigurationProperty -PSPath 'IIS:\' -Location $SiteName -Filter 'system.webServer/security/authentication/anonymousAuthentication' -Name enabled -Value $false
    Set-WebConfigurationProperty -PSPath 'IIS:\' -Location $SiteName -Filter 'system.webServer/security/authentication/windowsAuthentication' -Name enabled -Value $true
    # Kerberos for a host name registered on the app-pool account (the SPN below) needs the pool's own credentials.
    Set-WebConfigurationProperty -PSPath 'IIS:\' -Location $SiteName -Filter 'system.webServer/security/authentication/windowsAuthentication' -Name useAppPoolCredentials -Value ([bool] $AppPoolIdentity -and [bool] $HostName)
    # Kerberos only: a host name's SPN is registered to the pool's account (setspn, below). Without a host name the
    # browser asks for HTTP/<server>, the computer's own SPN, which the pool's account cannot decrypt.

    # The app pool writes its logs and reads the rest; the settings file is not for other accounts on the server.
    $acl = Get-Acl (Join-Path $PhysicalPath 'logs')
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $poolAccount, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    Set-Acl (Join-Path $PhysicalPath 'logs') $acl
    $acl = Get-Acl $PhysicalPath
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $poolAccount, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    Set-Acl $PhysicalPath $acl
}
finally {
    # Back online whether the steps succeeded or failed: an offline site tells nobody what went wrong.
    if (Test-Path $offline) { Remove-Item $offline -Force }
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
}

if ((Get-WebAppPoolState -Name $poolName).Value -eq 'Started') { Restart-WebAppPool -Name $poolName } else { Start-WebAppPool -Name $poolName }
if ((Get-Website -Name $SiteName).State -ne 'Started') { Start-Website -Name $SiteName }

$address = "${proto}://$(if ($HostName) { $HostName } else { $env:COMPUTERNAME })$(if ($Port -notin 80, 443) { ":$Port" })/"
Write-Step "Done. Open $address"
Write-Host "    The site signs in to SQL Server as $(if ($AppPoolIdentity) { $AppPoolIdentity } else { "$env:USERDOMAIN\$env:COMPUTERNAME`$ (the machine account; IIS APPPOOL\$poolName when SQL Server is on this server)" })."
Write-Host "    If it is not yet in the database role AuditSearchWebApp, run on the database side:"
Write-Host "        ./Install-AuditSearch.ps1 -SqlServer $SqlServer -Database $Database -WebAppAccount '$(if ($AppPoolIdentity) { $AppPoolIdentity } else { "$env:USERDOMAIN\$env:COMPUTERNAME`$" })'"
if ($HostName -and $AppPoolIdentity) {
    Write-Host "    For Kerberos (single sign-on without a prompt), register the host name on the account, once, as a domain administrator:"
    Write-Host "        setspn -S HTTP/$HostName $AppPoolIdentity"
}
