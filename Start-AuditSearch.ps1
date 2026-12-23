#Requires -Version 7.2
<#
.SYNOPSIS
    Starts the pipeline on the job server with one short command, from a settings file it keeps.

.DESCRIPTION
    The first run is given the server's values and writes them to production.settings.psd1 next to this script.
    Every run after that reads the file, so nothing is typed again:

        ./Start-AuditSearch.ps1            starts a pipeline run (load, purge, access log)
        ./Start-AuditSearch.ps1 -Stop      asks the run that is going to stop at its next safe point
        ./Start-AuditSearch.ps1 -Status    shows where each source's load stands; changes nothing

    A value given on the command line is used for that run and written to the file. TenantId, ClientId and
    CertificateThumbprint may be left out when tools\Install-AuditSearchJobServer.ps1 stored them in the database.
    The file holds names and a certificate thumbprint, no password or secret; it is not part of the source.

.EXAMPLE
    ./Start-AuditSearch.ps1 -SqlServer sql01 -Database PurviewAuditSearch -TrustServerCertificate -SaveOnly
    Writes production.settings.psd1 and starts nothing.

.EXAMPLE
    ./Start-AuditSearch.ps1
    Starts a run with the values in production.settings.psd1.
#>
[CmdletBinding()]
param(
    [string] $SqlServer,
    [string] $Database,
    [switch] $TrustServerCertificate,
    [string] $TenantId,
    [string] $ClientId,
    [string] $CertificateThumbprint,
    [string] $LogFolder,
    # Another settings file than production.settings.psd1 next to this script.
    [string] $SettingsPath,
    # Write the settings file and start nothing.
    [switch] $SaveOnly,
    # Ask the run that is going to stop: at once while it downloads, after the merge while it merges.
    [switch] $Stop,
    # Show where each source's load stands.
    [switch] $Status
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Bound = $PSBoundParameters   # the script's own; inside a function the name means the function's
$script:SettingNames = 'SqlServer', 'Database', 'TrustServerCertificate', 'TenantId', 'ClientId', 'CertificateThumbprint', 'LogFolder'

function Read-StartSetting {
    <# The settings file as a hashtable; empty when there is none. Data only: nothing in the file is run. #>
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{} }
    try { return (Import-PowerShellDataFile -LiteralPath $Path) }
    catch { throw "The settings file $Path could not be read: $($_.Exception.Message) Delete it and give the values again." }
}

function Merge-StartSetting {
    <# What a run uses: the file's values, each replaced by the one given now. Pure, for the tests. #>
    param([hashtable] $Saved = @{}, [hashtable] $Given = @{})
    $all = @{}
    foreach ($n in $script:SettingNames) {
        if ($Given.ContainsKey($n)) { $all[$n] = $Given[$n] }
        elseif ($Saved.ContainsKey($n)) { $all[$n] = $Saved[$n] }
    }
    if (-not $all.ContainsKey('Database') -or -not $all['Database']) { $all['Database'] = 'PurviewAuditSearch' }
    $all['TrustServerCertificate'] = [bool] ($all.ContainsKey('TrustServerCertificate') -and $all['TrustServerCertificate'])
    return $all
}

function Format-StartSetting {
    <# The settings file's text. Pure, for the tests. #>
    param([Parameter(Mandatory)][hashtable] $Setting)
    $lines = @('# Purview Audit Search: this job server''s values, read by Start-AuditSearch.ps1.',
               '# Written by Start-AuditSearch.ps1; edit it by hand or run that script with a new value. No password belongs here.',
               '@{')
    foreach ($n in $script:SettingNames) {
        if (-not $Setting.ContainsKey($n)) { continue }
        $v = $Setting[$n]
        if ($v -is [bool]) { $lines += ('    {0,-22} = ${1}' -f $n, $v.ToString().ToLowerInvariant()) }
        elseif ($null -ne $v -and "$v" -ne '') { $lines += ("    {0,-22} = '{1}'" -f $n, ("$v" -replace "'", "''")) }
    }
    $lines += '}'
    return ($lines -join [Environment]::NewLine) + [Environment]::NewLine
}

function Invoke-Start {
    $path = if ($SettingsPath) { $SettingsPath } else { Join-Path $PSScriptRoot 'production.settings.psd1' }
    $given = @{}
    foreach ($n in $script:SettingNames) {
        if ($script:Bound.ContainsKey($n)) { $given[$n] = if ($n -eq 'TrustServerCertificate') { [bool] $TrustServerCertificate } else { $script:Bound[$n] } }
    }
    $saved = Read-StartSetting -Path $path
    $set = Merge-StartSetting -Saved $saved -Given $given
    if (-not $set.ContainsKey('SqlServer') -or -not $set['SqlServer']) {
        throw "There is no settings file yet ($path). Give the values once and they are kept: ./Start-AuditSearch.ps1 -SqlServer <server> -Database PurviewAuditSearch [-TrustServerCertificate] [-TenantId ... -ClientId ... -CertificateThumbprint ...]"
    }
    if ($given.Count -gt 0 -or $saved.Count -eq 0) {
        Set-Content -LiteralPath $path -Value (Format-StartSetting -Setting $set) -Encoding utf8 -NoNewline
        Write-Host "Settings written to $path. The next run needs no values: ./Start-AuditSearch.ps1"
    }
    else { Write-Host "Settings read from $path." }
    if ($SaveOnly) { return 0 }

    $con = @{ SqlServer = [string] $set['SqlServer']; Database = [string] $set['Database'] }
    if ($set['TrustServerCertificate']) { $con['TrustServerCertificate'] = $true }
    # A script that ends without 'exit' leaves this as it was: not set at all in a new window, or an earlier command's.
    $global:LASTEXITCODE = 0
    if ($Stop)   { & (Join-Path $PSScriptRoot 'Invoke-AuditSearchLoad.ps1') @con -RequestStop; return $LASTEXITCODE }
    if ($Status) { & (Join-Path $PSScriptRoot 'Invoke-AuditSearchLoad.ps1') @con -Status; return $LASTEXITCODE }
    foreach ($n in 'TenantId', 'ClientId', 'CertificateThumbprint', 'LogFolder') {
        if ($set.ContainsKey($n) -and $set[$n]) { $con[$n] = [string] $set[$n] }
    }
    & (Join-Path $PSScriptRoot 'Invoke-AuditSearchPipeline.ps1') @con
    return $LASTEXITCODE
}

# Dot-sourcing (tests) loads the functions without running anything.
if ($MyInvocation.InvocationName -ne '.') {
    try { exit ([int] (Invoke-Start)) }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
}
