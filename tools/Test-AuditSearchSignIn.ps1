#Requires -Version 7.2
<#
.SYNOPSIS
    Checks the certificate sign-in a scheduled load uses, without loading anything.

.DESCRIPTION
    Run it on the job server as the account the scheduled task runs as (or as yourself, to check your own access
    to the certificate). It checks, in order, and stops at the first that fails:

      1. The certificate is in the machine's or the account's store (LocalMachine\My, CurrentUser\My).
      2. It has a private key, and this account can use it.
      3. It has not expired (a warning when under -WarnDays days are left, 30 unless given) and is already valid.
      4. Microsoft Graph takes the sign-in: Connect-MgGraph as the app, by the certificate.
      5. The app holds the application permission AuditLogsQuery.Read.All.
      6. The audit search service answers: one read of the list of searches, one entry at most. No search is
         created, so none of the day's searches is used, and nothing is written to the database.

    TenantId, ClientId and CertificateThumbprint are given here, or read from audit.PipelineSetting when
    -SqlServer and -Database are given (where tools\Install-AuditSearchJobServer.ps1 stores them). A thumbprint
    may be given as the certificate dialog shows it, with spaces.

    -SkipGraph stops after step 3: the certificate alone, with no call to Microsoft.

    Exits 0 when every check passed (warnings included), 1 when one failed. With -PassThru the checks are also
    returned as objects (Check, Result, Detail).

.EXAMPLE
    ./Test-AuditSearchSignIn.ps1 -SqlServer sql01 -Database PurviewAuditSearch

.EXAMPLE
    ./Test-AuditSearchSignIn.ps1 -TenantId contoso.onmicrosoft.com -ClientId 00000000-0000-0000-0000-000000000000 `
        -CertificateThumbprint 0123456789ABCDEF0123456789ABCDEF01234567
#>
[CmdletBinding()]
param(
    [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [string] $TenantId,
    [string] $ClientId,
    [string] $CertificateThumbprint,
    [ValidateRange(0, 3650)] [int] $WarnDays = 30,
    [switch] $SkipGraph,
    [switch] $PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Checks = [System.Collections.Generic.List[object]]::new()

function Add-Check {
    <# Records one check and prints it. Result is OK, WARN or FAIL. #>
    param([Parameter(Mandatory)][string] $Check, [Parameter(Mandatory)][ValidateSet('OK', 'WARN', 'FAIL')][string] $Result, [string] $Detail)
    $script:Checks.Add([pscustomobject]@{ Check = $Check; Result = $Result; Detail = $Detail })
    $color = switch ($Result) { 'OK' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
    Write-Host ('  {0,-4}  {1}: {2}' -f $Result, $Check, $Detail) -ForegroundColor $color
}

function ConvertTo-PlainThumbprint {
    <# A thumbprint as the store and Microsoft Graph's module take it: the certificate dialog shows it with spaces, and copies an invisible mark in front. #>
    param([AllowNull()][AllowEmptyString()][string] $Thumbprint)
    return ("$Thumbprint" -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
}

function Find-SignInCertificate {
    <# The certificate with this thumbprint, from the machine's store first, then the account's; nothing when it is in neither. #>
    param([Parameter(Mandatory)][string] $Thumbprint)
    $clean = ConvertTo-PlainThumbprint $Thumbprint
    foreach ($store in 'Cert:\LocalMachine\My', 'Cert:\CurrentUser\My') {
        $c = Get-ChildItem -Path $store -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $clean } | Select-Object -First 1
        if ($c) { return [pscustomobject]@{ Certificate = $c; Store = $store } }
    }
    return $null
}

function Test-SignInCertificate {
    <#
        The checks on the certificate itself (found, private key, dates). Returns $true when a sign-in can be
        tried with it. NowUtc is given by the tests.
    #>
    param([Parameter(Mandatory)][string] $Thumbprint, [int] $WarnDays = 30, [datetime] $NowUtc = [datetime]::UtcNow)
    $found = Find-SignInCertificate -Thumbprint $Thumbprint
    if (-not $found) {
        Add-Check -Check 'Certificate' -Result FAIL -Detail "no certificate with the thumbprint $Thumbprint is in LocalMachine\My or CurrentUser\My on $([Environment]::MachineName). Import it with its private key (docs\DEPLOYMENT.md)."
        return $false
    }
    $cert = $found.Certificate
    Add-Check -Check 'Certificate' -Result OK -Detail "found in $($found.Store -replace '^Cert:\\', ''): $($cert.Subject)"

    if (-not $cert.HasPrivateKey) {
        Add-Check -Check 'Private key' -Result FAIL -Detail 'the certificate is here without its private key (a .cer was imported, not the .pfx). The sign-in needs the key.'
        return $false
    }
    try {
        $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if (-not $key) { $key = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($cert) }
        if (-not $key) { throw 'the key is neither RSA nor ECDSA' }
        # Opening the key is not enough to know this account may use it: a signature is.
        $data = [byte[]] (1..32)
        if ($key -is [System.Security.Cryptography.RSA]) { [void] $key.SignData($data, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1) }
        else { [void] $key.SignData($data, [System.Security.Cryptography.HashAlgorithmName]::SHA256) }
        Add-Check -Check 'Private key' -Result OK -Detail "$([Environment]::UserName) can sign with it."
    }
    catch {
        Add-Check -Check 'Private key' -Result FAIL -Detail "$([Environment]::UserName) cannot use the private key ($($_.Exception.GetBaseException().Message)). Give the account read access to it: tools\Install-AuditSearchJobServer.ps1 -ServiceAccount does."
        return $false
    }

    $notAfter = $cert.NotAfter.ToUniversalTime(); $notBefore = $cert.NotBefore.ToUniversalTime()
    if ($NowUtc -lt $notBefore) {
        Add-Check -Check 'Dates' -Result FAIL -Detail ('the certificate is not valid until {0:yyyy-MM-dd HH:mm} UTC.' -f $notBefore)
        return $false
    }
    $days = [int] [Math]::Floor(($notAfter - $NowUtc).TotalDays)
    if ($NowUtc -ge $notAfter) {
        Add-Check -Check 'Dates' -Result FAIL -Detail ('the certificate expired on {0:yyyy-MM-dd}. Make a new one, upload its public key to the app registration and store its thumbprint (tools\Install-AuditSearchJobServer.ps1 -CertificateThumbprint).' -f $notAfter)
        return $false
    }
    if ($days -lt $WarnDays) { Add-Check -Check 'Dates' -Result WARN -Detail ('the certificate expires in {0} day(s), on {1:yyyy-MM-dd}. Renew it before then: the load stops when it expires.' -f $days, $notAfter) }
    else { Add-Check -Check 'Dates' -Result OK -Detail ('valid until {0:yyyy-MM-dd} ({1} days).' -f $notAfter, $days) }
    return $true
}

function Get-StoredSignIn {
    <# TenantId, ClientId and CertificateThumbprint from audit.PipelineSetting. #>
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $b['Application Name'] = 'AuditSearch sign-in check'
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    $found = @{}
    try {
        $c.Open()
        $cmd = $c.CreateCommand()
        $cmd.CommandText = "SELECT Name, Value FROM audit.PipelineSetting WHERE Name IN (N'TenantId', N'ClientId', N'CertificateThumbprint');"
        $r = $cmd.ExecuteReader()
        try { while ($r.Read()) { $found[[string] $r.GetValue(0)] = [string] $r.GetValue(1) } } finally { $r.Dispose() }
    }
    finally { $c.Dispose() }
    return $found
}

function Test-GraphSignIn {
    <# Steps 4 to 6: the sign-in, the permission, and one read of the audit search service. #>
    param([Parameter(Mandatory)][string] $TenantId, [Parameter(Mandatory)][string] $ClientId, [Parameter(Mandatory)][string] $Thumbprint)
    foreach ($cmd in 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Get-MgContext') {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
            Add-Check -Check 'Sign-in' -Result FAIL -Detail "$cmd was not found. Install the module the load uses: Install-Module Microsoft.Graph.Authentication."
            return
        }
    }
    try {
        Connect-MgGraph -ClientId $ClientId -TenantId $TenantId -CertificateThumbprint $Thumbprint -NoWelcome
        $ctx = Get-MgContext
        if (-not $ctx) { throw 'the sign-in did not complete.' }
        Add-Check -Check 'Sign-in' -Result OK -Detail "signed in as app $ClientId in tenant $($ctx.TenantId)."
    }
    catch {
        Add-Check -Check 'Sign-in' -Result FAIL -Detail "Microsoft did not take the sign-in: $($_.Exception.GetBaseException().Message) Check that the certificate's public key is uploaded to the app registration $ClientId and that the tenant is right."
        return
    }
    try {
        $scope = 'AuditLogsQuery.Read.All'
        if (@($ctx.Scopes).Count -gt 0 -and $ctx.Scopes -notcontains $scope) {
            Add-Check -Check 'Permission' -Result FAIL -Detail "the app's token lacks the application permission $scope. Add it under API permissions (Application, not Delegated) and grant admin consent."
            return
        }
        Add-Check -Check 'Permission' -Result OK -Detail $(if (@($ctx.Scopes).Count -gt 0) { "the token holds $scope." } else { 'the token lists no permissions to check; the next step shows whether it is enough.' })

        $resp = Invoke-MgGraphRequest -Method GET -Uri '/v1.0/security/auditLog/queries?$top=1' -OutputType HttpResponseMessage -SkipHttpErrorCheck
        try {
            $code = [int] $resp.StatusCode
            if ($code -ge 200 -and $code -lt 300) { Add-Check -Check 'Audit search' -Result OK -Detail "the service answered ($code). No search was created." }
            elseif ($code -in 401, 403) { Add-Check -Check 'Audit search' -Result FAIL -Detail "the service refused the app ($code): it lacks AuditLogsQuery.Read.All with admin consent, or the consent has not reached the service yet (it can take up to an hour)." }
            else { Add-Check -Check 'Audit search' -Result FAIL -Detail "the service answered $code. If it is 429 or 5xx, try again later; the sign-in itself worked." }
        }
        finally { $resp.Dispose() }
    }
    catch { Add-Check -Check 'Audit search' -Result FAIL -Detail "the service could not be reached: $($_.Exception.GetBaseException().Message)" }
    finally { try { [void] (Disconnect-MgGraph -ErrorAction SilentlyContinue) } catch { Write-Verbose "Sign-out: $($_.Exception.Message)" } }
}

function Invoke-SignInCheck {
    Write-Host "Checking the load's sign-in as $([Environment]::UserDomainName)\$([Environment]::UserName) on $([Environment]::MachineName)."
    $tenant = $TenantId; $client = $ClientId; $thumb = $CertificateThumbprint
    if ((-not $tenant -or -not $client -or -not $thumb) -and $SqlServer) {
        try {
            $stored = Get-StoredSignIn
            if (-not $tenant -and $stored.ContainsKey('TenantId')) { $tenant = $stored['TenantId'] }
            if (-not $client -and $stored.ContainsKey('ClientId')) { $client = $stored['ClientId'] }
            if (-not $thumb -and $stored.ContainsKey('CertificateThumbprint')) { $thumb = $stored['CertificateThumbprint'] }
        }
        catch { Add-Check -Check 'Settings' -Result FAIL -Detail "audit.PipelineSetting in $Database on $SqlServer could not be read: $($_.Exception.GetBaseException().Message)"; return 1 }
    }
    if (-not $thumb) { Add-Check -Check 'Settings' -Result FAIL -Detail 'no CertificateThumbprint: give -CertificateThumbprint, or -SqlServer and -Database to read the stored one.'; return 1 }
    if (-not $SkipGraph -and (-not $tenant -or -not $client)) { Add-Check -Check 'Settings' -Result FAIL -Detail 'TenantId and ClientId are needed for the sign-in: give them, or -SqlServer and -Database to read the stored ones, or -SkipGraph to check the certificate alone.'; return 1 }

    # Cleaned once, here: the store was searched for the cleaned one, but the sign-in was given it as typed.
    $typed = $thumb; $thumb = ConvertTo-PlainThumbprint $thumb
    if (-not $thumb) { Add-Check -Check 'Settings' -Result FAIL -Detail "'$typed' is not a certificate's thumbprint."; return 1 }
    if (-not $CertificateThumbprint -and $thumb -ne $typed) {
        Add-Check -Check 'Settings' -Result FAIL -Detail "the CertificateThumbprint stored in $Database holds spaces or other characters, and the scheduled load uses it as it is stored. Store it again: tools\Install-AuditSearchJobServer.ps1 -CertificateThumbprint $thumb. The checks below use it without them."
    }

    if (Test-SignInCertificate -Thumbprint $thumb -WarnDays $WarnDays) {
        if ($SkipGraph) { Write-Host '  The sign-in itself was not tried (-SkipGraph).' }
        else { Test-GraphSignIn -TenantId $tenant -ClientId $client -Thumbprint $thumb }
    }
    $failed = @($script:Checks | Where-Object Result -eq 'FAIL').Count
    $warned = @($script:Checks | Where-Object Result -eq 'WARN').Count
    if ($failed -gt 0) { Write-Host 'The sign-in would fail: see the line marked FAIL.' -ForegroundColor Red; return 1 }
    Write-Host $(if ($SkipGraph) { "The certificate is usable$(if ($warned) { ', with a warning' })." } else { "A scheduled load can sign in$(if ($warned) { ', with a warning' })." }) -ForegroundColor Green
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    $code = Invoke-SignInCheck
    if ($PassThru) { $script:Checks }
    exit $code
}
