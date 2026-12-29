#Requires -Version 7.2
<#
.SYNOPSIS
    The scheduled run: loads every enabled source, then deletes what is older than the retention boundary.

.DESCRIPTION
    Steps, each recorded in audit.PipelineRun / audit.PipelineRunStep as it goes:

      1. Load    Invoke-AuditSearchLoad.ps1: every enabled source, resumed where a previous run stopped. It stops
                 starting new loads after MaxRunHours (5 unless set), so a long first load does not hold up
                 the purge; the next run carries on.
      2. Purge   audit.usp_PurgeAuditSearch @WhatIf = 0: records older than RetentionDays (180 unless set) go.
                 It runs even when the load failed: retention does not wait for a load to succeed.
      3. Access log   app.usp_PurgeAccessLog: the site's own log, past its own retention.

    Holds the run lock (AuditSearch.Run) for the whole run, so a second pipeline, a manual load or the installer
    stops at once and changes nothing. Exits 1 when any step failed.

    The sign-in settings (TenantId, ClientId, CertificateThumbprint) and the load's limits are read from
    audit.PipelineSetting, where tools\Install-AuditSearchJobServer.ps1 stores them; a parameter given here wins.

    Taken from copilot-audit-backfill 3.9.16 (Invoke-CopilotPipeline.ps1).

.EXAMPLE
    ./Invoke-AuditSearchPipeline.ps1 -SqlServer sql01 -Database PurviewAuditSearch
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [Parameter(Mandatory)] [string] $Database,
    [switch] $TrustServerCertificate,
    [string] $TenantId,
    [string] $ClientId,
    [string] $CertificateThumbprint,
    [string] $LogFolder
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'tools' 'RunLock.ps1')

if (-not $LogFolder) { $LogFolder = Join-Path $PSScriptRoot 'logs' }
[void] (New-Item -ItemType Directory -Path $LogFolder -Force)
$script:LogFile = Join-Path $LogFolder ('AuditSearchPipeline_{0:yyyyMMdd_HHmmss}.log' -f [datetime]::UtcNow)

function Write-Log {
    param([Parameter(Mandatory)][string] $Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string] $Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss}Z [{1,-5}] {2}' -f [datetime]::UtcNow, $Level, $Message
    $color = switch ($Level) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } default { $null } }
    if ($color) { Write-Host $line -ForegroundColor $color } else { Write-Host $line }
    [System.IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine)
}

function New-PipelineConnectionString {
    param([switch] $Unpooled)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $b['Application Name'] = 'AuditSearchPipeline'
    if ($Unpooled) { $b['Pooling'] = $false }
    $b.ConnectionString
}

function Invoke-PipelineSql {
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [switch] $Scalar, [int] $TimeoutSeconds = 120)
    $c = [System.Data.SqlClient.SqlConnection]::new((New-PipelineConnectionString))
    $c.add_InfoMessage({ param($source, $e) foreach ($m in $e.Errors) { Write-Log ('SQL: ' + $m.Message) } })
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $TimeoutSeconds
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        if ($Scalar) { return $cmd.ExecuteScalar() }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}

function Get-PipelineSetting {
    <# A setting's value: the parameter given now, else the row in audit.PipelineSetting, else the default. #>
    param([Parameter(Mandatory)][string] $Name, $Given, $Default)
    if ($null -ne $Given -and "$Given" -ne '') { return $Given }
    $v = Invoke-PipelineSql -Scalar -Sql "IF OBJECT_ID(N'audit.PipelineSetting', N'U') IS NOT NULL SELECT Value FROM audit.PipelineSetting WHERE Name = @n" -Parameters @{ '@n' = $Name }
    if ($null -eq $v -or $v -is [DBNull] -or "$v" -eq '') { return $Default }
    return [string] $v
}

function Resolve-SettingNumber {
    <#
        A numeric setting as the load can take it. A value that is not a number gives the default; one outside what
        the load allows gives the nearest allowed value. Note says so, for the log; it is empty when the value
        stands. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][string] $Name, $Value, [Parameter(Mandatory)][double] $Default, [Parameter(Mandatory)][double] $Min, [Parameter(Mandatory)][double] $Max)
    if ($null -eq $Value -or "$Value".Trim() -eq '') { return [pscustomobject]@{ Value = $Default; Note = $null } }
    $n = 0.0
    $styles = [Globalization.NumberStyles]::Float -bor [Globalization.NumberStyles]::AllowThousands
    if (-not [double]::TryParse("$Value".Trim(), $styles, [cultureinfo]::InvariantCulture, [ref] $n)) {
        return [pscustomobject]@{ Value = $Default; Note = ("{0} is '{1}' in audit.PipelineSetting, which is not a number: {2:N0} is used." -f $Name, $Value, $Default) }
    }
    if ($n -lt $Min) { return [pscustomobject]@{ Value = $Min; Note = ('{0} is {1:N0} in audit.PipelineSetting, under the least the load takes: {2:N0} is used.' -f $Name, $n, $Min) } }
    if ($n -gt $Max) { return [pscustomobject]@{ Value = $Max; Note = ('{0} is {1:N0} in audit.PipelineSetting, over the most the load takes: {2:N0} is used.' -f $Name, $n, $Max) } }
    return [pscustomobject]@{ Value = $n; Note = $null }
}

function Test-AutoSetting {
    <# A setting left to the load to choose: not set, empty, the word Auto, or a number of 0 or less (0, 00, 0.0). Pure. #>
    param([AllowNull()] $Value)
    $v = ([string] $Value).Trim()
    if ($v -eq '' -or $v -ieq 'auto') { return $true }
    $n = 0.0
    return ([double]::TryParse($v, [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref] $n) -and $n -le 0)
}

function Get-PipelineNumber {
    <# A numeric setting from audit.PipelineSetting, held to what the load allows; a value it had to change is logged, and the run goes on. #>
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][double] $Default, [Parameter(Mandatory)][double] $Min, [Parameter(Mandatory)][double] $Max)
    $r = Resolve-SettingNumber -Name $Name -Value (Get-PipelineSetting -Name $Name) -Default $Default -Min $Min -Max $Max
    if ($r.Note) { Write-Log $r.Note -Level WARN }
    return $r.Value
}

function Get-LogTail {
    param([string] $Path, [int] $Lines = 12)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $text = (Get-Content -LiteralPath $Path -Tail $Lines) -join "`n"
    if ($text.Length -gt 3900) { $text = $text.Substring($text.Length - 3900) }
    $text
}

$script:RunId = 0
$script:StepNo = 0
$script:FailedStep = $null
$script:FailedDetail = $null

function Invoke-PipelineStep {
    <# Runs one step, records it, and returns whether it succeeded. A failure is recorded and the run goes on. #>
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][scriptblock] $Body)
    $script:StepNo++
    $no = $script:StepNo
    Invoke-PipelineSql -Sql 'INSERT INTO audit.PipelineRunStep (RunId, StepNo, Name) VALUES (@r, @n, @name)' -Parameters @{ '@r' = $script:RunId; '@n' = $no; '@name' = $Name }
    Write-Log "Step $no - $Name"
    $code = 0; $detail = $null
    try { $detail = & $Body }
    catch { $code = 1; $detail = $_.Exception.Message; Write-Log "$Name failed: $detail" -Level ERROR }
    if ($detail -is [array]) { $detail = ($detail | ForEach-Object { "$_" }) -join "`n" }
    if ($detail -and "$detail".Length -gt 3900) { $detail = "$detail".Substring(0, 3900) }
    Invoke-PipelineSql -Sql 'UPDATE audit.PipelineRunStep SET EndedUtc = SYSUTCDATETIME(), ExitCode = @c, Detail = @d WHERE RunId = @r AND StepNo = @n' `
        -Parameters @{ '@c' = $code; '@d' = $(if ($detail) { "$detail" } else { $null }); '@r' = $script:RunId; '@n' = $no }
    if ($code -ne 0 -and -not $script:FailedStep) { $script:FailedStep = $Name; $script:FailedDetail = "$detail" }
    return ($code -eq 0)
}

function Invoke-Main {
    Write-Log "Log file: $script:LogFile"

    # One run at a time, held on a connection of its own to the end of the run.
    $lock = [System.Data.SqlClient.SqlConnection]::new((New-PipelineConnectionString -Unpooled))
    try {
        $lock.Open()
        $cmd = $lock.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        if ([int] $cmd.ExecuteScalar() -lt 0) {
            throw "Another run is using $Database now: a pipeline run, the installer or a manual load. Nothing was changed. $(Get-RunLockHolder $lock.ConnectionString)"
        }
        $env:AuditSearchRunLock = "$SqlServer/$Database"   # the load step runs under this lock and does not take its own

        # Searches and Admin > Health read the last committed records while a merge writes, but only with
        # read-committed snapshot on. The installer leaves it off when it is run during a load, and the site then
        # waits behind every merge. Here nothing else runs (this session holds the run lock), so it is turned on now.
        try {
            $cmd.CommandText = 'SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE database_id = DB_ID();'
            if ([int] $cmd.ExecuteScalar() -eq 0) {
                $cmd.CommandText = 'ALTER DATABASE CURRENT SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;'
                $cmd.CommandTimeout = 300
                [void] $cmd.ExecuteNonQuery()
                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                Write-Log 'Read-committed snapshot was off and is now on: the site no longer waits while a load merges. Other sessions were disconnected for a moment.'
            }
        }
        catch {
            Write-Log "Read-committed snapshot is off and could not be turned on ($($_.Exception.GetBaseException().Message)). The site waits, and can time out, while a load merges. With no load running, a database owner runs: ALTER DATABASE [$Database] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;" 'WARN'
        }
        finally { $cmd.CommandTimeout = 30 }

        $tenant = Get-PipelineSetting -Name 'TenantId' -Given $TenantId
        $client = Get-PipelineSetting -Name 'ClientId' -Given $ClientId
        $thumb  = Get-PipelineSetting -Name 'CertificateThumbprint' -Given $CertificateThumbprint
        if (-not $tenant -or -not $client -or -not $thumb) {
            throw 'TenantId, ClientId and CertificateThumbprint are not set. Run tools\Install-AuditSearchJobServer.ps1, or pass them: a scheduled run signs in app-only by certificate.'
        }

        $expires = $null
        $cert = Get-ChildItem -Path Cert:\LocalMachine\My, Cert:\CurrentUser\My -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $thumb } | Select-Object -First 1
        if ($cert) {
            $expires = $cert.NotAfter.ToUniversalTime()
            $daysLeft = [int] ($expires - [datetime]::UtcNow).TotalDays
            if ($daysLeft -le 30) { Write-Log "The app certificate $thumb expires in $daysLeft day(s), on $($expires.ToString('yyyy-MM-dd')). Renew it before then: the load stops when it expires." -Level WARN }
        }

        $script:RunId = [int] (Invoke-PipelineSql -Scalar -Sql 'INSERT INTO audit.PipelineRun (Host, RunAs, CertificateThumbprint, CertificateExpiresUtc) OUTPUT INSERTED.RunId VALUES (@h, @u, @t, @e)' `
            -Parameters @{ '@h' = [Environment]::MachineName; '@u' = [Environment]::UserName; '@t' = $thumb; '@e' = $expires })

        $loadLog = Join-Path $LogFolder ('AuditSearchLoad_{0:yyyyMMdd_HHmmss}.log' -f [datetime]::UtcNow)
        [void] (Invoke-PipelineStep -Name 'Load' -Body {
            $loadArgs = @{
                SqlServer = $SqlServer; Database = $Database; TrustServerCertificate = [bool] $TrustServerCertificate
                TenantId = $tenant; ClientId = $client; CertificateThumbprint = $thumb; LogPath = $loadLog
                # The limits are the load's own (its parameters' ranges): a row outside them is brought inside, not left to fail the run.
                LookbackHours = [int] (Get-PipelineNumber -Name 'LookbackHours' -Default 24 -Min 0 -Max 168)
                MaxSubmissionsPer24h = [int] (Get-PipelineNumber -Name 'MaxSubmissionsPer24h' -Default 100 -Min 1 -Max 200)
                MaxRunHours = [double] (Get-PipelineNumber -Name 'MaxRunHours' -Default 5 -Min 0 -Max 168)
            }
            # RecordsPerSearch not set, empty, 0 or "Auto": the load chooses the size of a search for each load.
            # A number is the size, held to what the load takes.
            if (Test-AutoSetting (Get-PipelineSetting -Name 'RecordsPerSearch')) { $loadArgs['AutoRecordsPerSearch'] = $true }
            else { $loadArgs['TargetRecordsPerWindow'] = [long] (Get-PipelineNumber -Name 'RecordsPerSearch' -Default 1000000 -Min 10000 -Max 5000000) }
            # A child process: the engine's compiled type and the Graph session stay out of this one, and its exit code is the step's.
            $argList = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'Invoke-AuditSearchLoad.ps1'))
            foreach ($k in $loadArgs.Keys) {
                if ($loadArgs[$k] -is [bool]) { if ($loadArgs[$k]) { $argList += "-$k" } }
                else { $argList += "-$k"; $argList += [string] $loadArgs[$k] }
            }
            & (Get-Process -Id $PID).Path @argList | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) { throw ("The load exited $LASTEXITCODE.`n" + (Get-LogTail $loadLog)) }
            Get-LogTail $loadLog 4
        })

        [void] (Invoke-PipelineStep -Name 'Purge' -Body {
            # Called on its own, never through INSERT ... EXEC: that would run the whole purge as one transaction, so a
            # purge that is stopped would undo every batch it had deleted and the log would hold them all until the end.
            Invoke-PipelineSql -TimeoutSeconds 0 -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;'
            $n = Invoke-PipelineSql -Scalar -Sql 'SELECT TOP (1) RecordsDeleted FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC;'
            "Deleted $n record(s) past retention."
        })

        [void] (Invoke-PipelineStep -Name 'Access log' -Body {
            Invoke-PipelineSql -TimeoutSeconds 600 -Sql "IF OBJECT_ID(N'app.usp_PurgeAccessLog', N'P') IS NOT NULL EXEC app.usp_PurgeAccessLog;"
        })

        $status = if ($script:FailedStep) { 'Failed' } else { 'Succeeded' }
        Invoke-PipelineSql -Sql 'UPDATE audit.PipelineRun SET EndedUtc = SYSUTCDATETIME(), Status = @s, FailedStep = @f, Detail = @d WHERE RunId = @r' `
            -Parameters @{ '@s' = $status; '@f' = $script:FailedStep; '@d' = $script:FailedDetail; '@r' = $script:RunId }
        Write-Log "Run $($script:RunId) $($status.ToLowerInvariant())$(if ($script:FailedStep) { " at $($script:FailedStep)" })."

        # Logs older than 30 days go, as the records do.
        Get-ChildItem -LiteralPath $LogFolder -Filter 'AuditSearch*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -lt [datetime]::UtcNow.AddDays(-30) } | Remove-Item -Force -ErrorAction SilentlyContinue
        return [int] [bool] $script:FailedStep
    }
    finally {
        $env:AuditSearchRunLock = $null
        $lock.Dispose()
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { exit (Invoke-Main) }
    catch {
        Write-Log $_.Exception.Message -Level ERROR
        if ($script:RunId) {
            try {
                Invoke-PipelineSql -Sql "UPDATE audit.PipelineRun SET EndedUtc = SYSUTCDATETIME(), Status = 'Failed', FailedStep = COALESCE(FailedStep, N'Pipeline'), Detail = @d WHERE RunId = @r AND EndedUtc IS NULL" `
                    -Parameters @{ '@d' = $_.Exception.Message; '@r' = $script:RunId }
            } catch { Write-Log "The run record could not be closed: $($_.Exception.Message)" -Level WARN }
        }
        exit 1
    }
}
