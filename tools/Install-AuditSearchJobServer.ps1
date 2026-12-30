#Requires -Version 7.2
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Sets up the server that runs the scheduled load: stores the sign-in settings and registers the task.

.DESCRIPTION
    Safe to run again: a setting not given keeps its value, and the task is replaced, not duplicated.

      1. Stores TenantId, ClientId, CertificateThumbprint and the load's limits in audit.PipelineSetting.
      2. Lets -ServiceAccount read the certificate's private key (LocalMachine\My).
      3. Registers the scheduled task "Purview Audit Search load", which runs Invoke-AuditSearchPipeline.ps1 every
         -EveryHours hours as -ServiceAccount. A gMSA (name ending in $) needs no password; the task for any other
         account is registered for you to set its password in Task Scheduler.

    Every run costs at least one audit search per enabled source. Microsoft allows about 200 submissions in any 24
    hours for the whole tenant, shared with every other tool that searches the audit log. Five sources every 6
    hours is 20 a day before any window is split; lower -EveryHours only with that sum in mind.

    The app registration needs one Microsoft Graph application permission, AuditLogsQuery.Read.All, with admin
    consent, and the certificate's public key uploaded. docs\DEPLOYMENT.md has the steps.

.EXAMPLE
    ./Install-AuditSearchJobServer.ps1 -SqlServer sql01 -TenantId contoso.onmicrosoft.com -ClientId 00000000-0000-0000-0000-000000000000 `
        -CertificateThumbprint 0123456789ABCDEF0123456789ABCDEF01234567 -ServiceAccount 'CONTOSO\svc-auditsearch$'
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = 'PurviewAuditSearch',
    [switch] $TrustServerCertificate,
    [string] $TenantId,
    [string] $ClientId,
    [string] $CertificateThumbprint,
    [string] $ServiceAccount,
    [ValidateRange(1, 24)]  [int] $EveryHours = 6,
    [ValidateRange(0, 168)] [int] $LookbackHours,
    # A busy source (BusyRecordsPerDay or more in its last load, 1,000,000 unless set; 0 turns it off) reads back
    # this many hours instead, when shorter. 6 unless set.
    [ValidateRange(0, 168)] [int] $BusyLookbackHours,
    [ValidateRange(0, 1000000000)] [long] $BusyRecordsPerDay,
    [ValidateRange(1, 200)] [int] $MaxSubmissionsPer24h,
    # Records each audit search is sized to hold, 10,000 to 5,000,000, or 0 for the load to choose for each load
    # from how busy the source has been and how many of the day's searches are left (the setting then reads Auto;
    # a new installation starts that way). Smaller means more searches of the day's allowance for the same
    # records; larger risks searches over Microsoft's record limit, which are searched again.
    [ValidateScript({ if ($_ -eq 0 -or ($_ -ge 10000 -and $_ -le 5000000)) { $true } else { throw '-RecordsPerSearch takes 0 (the load chooses) or 10000 to 5000000.' } })]
    [long] $RecordsPerSearch,
    [ValidateRange(0, 168)] [double] $MaxRunHours,
    # The one mail server the run may sign in to, as -ServiceAccount, to send its alerts: needed only for a server
    # that refuses mail without a sign-in. It is used when it is also the Mail server of Admin > Load settings and
    # the connection is encrypted there; in every other case mail is sent without signing in. None turns it off,
    # as it is unless set. It is set here and not on the site, so that whoever may change the site's settings
    # cannot have the account sign in to a server of their own.
    [ValidateScript({ if ($_ -match '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$') { $true } else { throw '-AlertMailSignInServer takes one server name, such as smtp.contoso.com, or None.' } })]
    [string] $AlertMailSignInServer,
    [string] $TaskName = 'Purview Audit Search load'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

function Invoke-JobSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [switch] $Scalar)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        if ($Scalar) { return $cmd.ExecuteScalar() }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}

function Set-JobSetting {
    <# Given now, else what is there, else the default (none: left unset). Returns the value in force. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Name, $Given, [string] $Default)
    $current = Invoke-JobSql -Scalar -Sql 'SELECT Value FROM audit.PipelineSetting WHERE Name = @n' -Parameters @{ '@n' = $Name }
    $has = $null -ne $current -and $current -isnot [DBNull] -and "$current" -ne ''
    if ($null -ne $Given -and "$Given" -ne '') { $value = [string] $Given }
    elseif ($has) { return [string] $current }
    elseif ($Default) { $value = $Default }
    else { return $null }
    if ($PSCmdlet.ShouldProcess("$Database audit.PipelineSetting", "Set $Name")) {
        Invoke-JobSql -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
USING (SELECT @n AS Name, @v AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@ -Parameters @{ '@n' = $Name; '@v' = $value }
    }
    return $value
}

if ($null -eq (Invoke-JobSql -Scalar -Sql "SELECT OBJECT_ID(N'audit.PipelineSetting', N'U')") -or
    (Invoke-JobSql -Scalar -Sql "SELECT OBJECT_ID(N'audit.PipelineSetting', N'U')") -is [DBNull]) {
    throw "$Database has no audit.PipelineSetting yet. Run Install-AuditSearch.ps1 first."
}

# The certificate is checked before anything is saved: a renewal with a mistyped or badly pasted thumbprint replaced
# the working one, and the next night's load failed. The certificate dialog copies an invisible mark in front.
if ($CertificateThumbprint) {
    $CertificateThumbprint = ($CertificateThumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if (-not (Get-ChildItem -Path Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq $CertificateThumbprint })) {
        throw "No certificate with thumbprint $CertificateThumbprint in LocalMachine\My on this server. Import the app's certificate with its private key, then run this again. Nothing was changed."
    }
}

$tenant = Set-JobSetting -Name 'TenantId' -Given $TenantId
$client = Set-JobSetting -Name 'ClientId' -Given $ClientId
$thumb  = Set-JobSetting -Name 'CertificateThumbprint' -Given $CertificateThumbprint
[void] (Set-JobSetting -Name 'LookbackHours' -Given $(if ($PSBoundParameters.ContainsKey('LookbackHours')) { $LookbackHours }) -Default '24')
[void] (Set-JobSetting -Name 'BusyLookbackHours' -Given $(if ($PSBoundParameters.ContainsKey('BusyLookbackHours')) { $BusyLookbackHours }) -Default '6')
[void] (Set-JobSetting -Name 'BusyRecordsPerDay' -Given $(if ($PSBoundParameters.ContainsKey('BusyRecordsPerDay')) { $BusyRecordsPerDay }) -Default '1000000')
[void] (Set-JobSetting -Name 'MaxSubmissionsPer24h' -Given $(if ($PSBoundParameters.ContainsKey('MaxSubmissionsPer24h')) { $MaxSubmissionsPer24h }) -Default '100')
[void] (Set-JobSetting -Name 'RecordsPerSearch' -Given $(if ($PSBoundParameters.ContainsKey('RecordsPerSearch')) { if ($RecordsPerSearch -eq 0) { 'Auto' } else { $RecordsPerSearch } }) -Default 'Auto')
[void] (Set-JobSetting -Name 'MaxRunHours' -Given $(if ($PSBoundParameters.ContainsKey('MaxRunHours')) { $MaxRunHours }) -Default '5')
if ($PSBoundParameters.ContainsKey('AlertMailSignInServer')) {
    $signIn = Set-JobSetting -Name 'AlertSmtpSignInServer' -Given $(if ($AlertMailSignInServer -ieq 'none') { 'None' } else { $AlertMailSignInServer })
    if ($signIn -eq 'None') { Write-Host 'Alerts are mailed without signing in to the mail server.' }
    else { Write-Host "Alerts are mailed signed in as the service account when they go through $signIn, encrypted. Admin > Load settings shows whether both hold." }
}
$account = Set-JobSetting -Name 'ServiceAccount' -Given $ServiceAccount
foreach ($pair in @(@('TenantId', $tenant), @('ClientId', $client), @('CertificateThumbprint', $thumb), @('ServiceAccount', $account))) {
    if (-not $pair[1]) { throw "-$($pair[0]) has never been given for $Database. Pass it this time; later runs keep it." }
}

# The certificate, and the service account's right to its private key.
$cert = Get-ChildItem -Path Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq $thumb } | Select-Object -First 1
if (-not $cert) { throw "No certificate with thumbprint $thumb in LocalMachine\My on this server. Import the app's certificate with its private key, then run this again." }
if (-not $cert.HasPrivateKey) { throw "The certificate $thumb has no private key here. Import the .pfx, not the .cer." }
if ($cert.NotAfter -lt (Get-Date).AddDays(30)) { Write-Warning "The certificate expires on $($cert.NotAfter.ToString('yyyy-MM-dd')). Renew it before then: the load stops when it expires." }
$rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
if ($rsa -is [System.Security.Cryptography.RSACng]) {
    $keyPath = Join-Path $env:ProgramData ('Microsoft\Crypto\Keys\' + $rsa.Key.UniqueName)
    if (-not (Test-Path -LiteralPath $keyPath)) { $keyPath = Join-Path $env:ProgramData ('Microsoft\Crypto\RSA\MachineKeys\' + $rsa.Key.UniqueName) }
    if ((Test-Path -LiteralPath $keyPath) -and $PSCmdlet.ShouldProcess($keyPath, "Let $account read the private key")) {
        $acl = Get-Acl -LiteralPath $keyPath
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($account, 'Read', 'Allow'))
        Set-Acl -LiteralPath $keyPath -AclObject $acl -ErrorAction Stop
        Write-Host "$account can read the certificate's private key."
    }
}
else { Write-Warning "The private key is not a CNG key: give $account Read on it by hand (certlm.msc > the certificate > All Tasks > Manage Private Keys)." }

# The task. StartWhenAvailable: a run missed while the server was off runs when it is back. IgnoreNew: a run still
# going when the next is due is left alone (the run lock would refuse the second anyway).
$pwsh = (Get-Process -Id $PID).Path
$script = Join-Path $root 'Invoke-AuditSearchPipeline.ps1'
$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" -SqlServer `"$SqlServer`" -Database `"$Database`""
if ($TrustServerCertificate) { $arguments += ' -TrustServerCertificate' }
$action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory $root
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(20) -RepetitionInterval (New-TimeSpan -Hours $EveryHours)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 20)
$isGmsa = $account.EndsWith('$')
$principal = if ($isGmsa) { New-ScheduledTaskPrincipal -UserId $account -LogonType Password -RunLevel Limited }
             else { New-ScheduledTaskPrincipal -UserId $account -LogonType S4U -RunLevel Limited }
if ($PSCmdlet.ShouldProcess($TaskName, 'Register the scheduled task')) {
    # -ErrorAction Stop, and the task read back after: a refused registration went on, in one PowerShell 7 install,
    # to say the task was registered, and an older task of the same name could pass for this one.
    try {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force -ErrorAction Stop | Out-Null
    }
    catch {
        $owner = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $why = if ($owner) { "A task named '$TaskName' already exists and this account may not replace it (it runs as $($owner.Principal.UserId)): delete it in Task Scheduler, or run this as its owner, then run this again." }
               else { "Check that $account is a valid account that may run tasks on this server (Log on as a batch job)." }
        throw "The scheduled task was not registered: $($_.Exception.Message) $why The settings above are stored; running this again is safe."
    }
    $got = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $runsAs = if ($got) { [string] $got.Principal.UserId } else { '' }
    if (-not $got -or $runsAs.Split('\')[-1] -ne $account.Split('\')[-1] -or @($got.Actions | Where-Object { $_.Arguments -eq $arguments }).Count -ne 1) {
        $there = if ($got) { " (the task there runs as '$runsAs')" } else { '' }
        throw "The scheduled task '$TaskName' was not registered as asked$there. If a task of that name belongs to another account, delete it in Task Scheduler first. The settings above are stored; running this again is safe."
    }
    Write-Host "Task '$TaskName' runs every $EveryHours hour(s) as $account."
    if (-not $isGmsa) { Write-Warning "$account is not a gMSA. The task is registered to run without a stored password (S4U), which cannot reach SQL Server on another machine: open the task and set the account's password, or use a gMSA." }
}
Write-Host 'Done. Run the task once from Task Scheduler and read logs\ beside the scripts, or Admin > Health on the site.'
