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

    At the end it can send an alert, to a webhook (AlertWebhookUrl) and by mail (AlertSmtpServer, AlertSmtpFrom,
    AlertSmtpTo), when the run failed, when a source's data ends more than AlertBehindHours back, or when a
    database file is nearly full and cannot grow. Off until one of those settings is in audit.PipelineSetting.
    The same standing condition is not sent again within AlertRepeatHours (24). An alert that cannot be sent is
    logged and never fails the run. It is sent after the run lock is released, within 30 seconds or not at all, so
    an address that does not answer never keeps the next run out. Ids, thumbprints, addresses, account names and
    paths are masked in the error that is sent; this run's own log keeps them.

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

function Get-PipelineTable {
    <# A query's rows. #>
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [int] $TimeoutSeconds = 60)
    $c = [System.Data.SqlClient.SqlConnection]::new((New-PipelineConnectionString))
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $TimeoutSeconds
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        $t = [System.Data.DataTable]::new()
        $r = $cmd.ExecuteReader()
        try { $t.Load($r) } finally { $r.Dispose() }
        return ,$t
    }
    finally { $c.Dispose() }
}

# ---------------------------------------------------------------------------
# Alerts
# ---------------------------------------------------------------------------

function ConvertTo-AlertSetting {
    <#
        The alert settings from the rows of audit.PipelineSetting whose names start with Alert (a hashtable of name
        and value), each held to what it can be. Enabled says whether any channel is set. Pure, for the tests.
    #>
    param([hashtable] $Rows = @{})
    $text = { param($n) if ($Rows.ContainsKey($n) -and $null -ne $Rows[$n]) { ([string] $Rows[$n]).Trim() } else { '' } }
    $number = { param($n, $default, $min, $max) (Resolve-SettingNumber -Name $n -Value (& $text $n) -Default $default -Min $min -Max $max).Value }
    $url = & $text 'AlertWebhookUrl'
    $uri = $null
    $notes = [System.Collections.Generic.List[string]]::new()
    # https only: the address works as a password, and http would send it, and the alert, in the clear.
    if ($url -and -not ([uri]::TryCreate($url, [UriKind]::Absolute, [ref] $uri) -and $uri.Scheme -eq 'https')) {
        $url = ''; $uri = $null
        $notes.Add('AlertWebhookUrl is not a whole web address starting with https://: nothing is posted.')
    }
    # The job's account signs in only to the server an administrator named on the job server, and only when it is
    # the one mail is sent through and the connection is encrypted. The mail server itself can be changed on the
    # site: without this, whoever may do that could have the account sign in to a machine of their own.
    $server = & $text 'AlertSmtpServer'
    $tls = (& $text 'AlertSmtpTls') -eq '1'
    $named = & $text 'AlertSmtpSignInServer'
    if ($named -ieq 'none') { $named = '' }
    $signIn = [bool] ($named -and $named -ieq $server -and $tls)
    if ($named -and $server -and -not $signIn) {
        $notes.Add(('Mail is sent without signing in: the server the account may sign in to is {0}, and {1}.' -f $named, $(if ($named -ine $server) { "mail goes through $server" } else { 'the connection to it is not encrypted (AlertSmtpTls)' })))
    }
    $to = @((& $text 'AlertSmtpTo') -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $s = [pscustomobject]@{
        WebhookUrl     = $url
        WebhookHost    = if ($uri) { $uri.Host } else { '' }
        WebhookFormat  = if ((& $text 'AlertWebhookFormat') -ieq 'card') { 'card' } else { 'text' }
        SmtpServer     = $server
        SmtpPort       = [int] (& $number 'AlertSmtpPort' 25 1 65535)
        SmtpFrom       = & $text 'AlertSmtpFrom'
        SmtpTo         = $to
        SmtpTls        = $tls
        SmtpWindowsSignIn = $signIn
        Notes          = $notes.ToArray()
        BehindHours    = [double] (& $number 'AlertBehindHours' 48 0 8760)
        FileFullPercent = [double] (& $number 'AlertFileFullPercent' 90 0 100)
        DiskFreeGB     = [double] (& $number 'AlertDiskFreeGB' 10 0 100000)
        RepeatHours    = [double] (& $number 'AlertRepeatHours' 24 0 8760)
        Mail           = $false
        Enabled        = $false
    }
    $s.Mail = [bool] ($s.SmtpServer -and $s.SmtpFrom -and $s.SmtpTo.Count -gt 0)
    $s.Enabled = [bool] ($s.WebhookUrl -or $s.Mail)
    return $s
}

function Get-AlertKey {
    <#
        A condition's key, short enough that the row that keeps when it was sent (AlertSent.<key>) fits the 128
        characters of a setting's name: a longer one is cut, and told from others cut alike by a hash. Pure.
    #>
    param([Parameter(Mandatory)][string] $Key)
    $most = 128 - 'AlertSent.'.Length
    if ($Key.Length -le $most) { return $Key }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Key))).Substring(0, 16)
    return $Key.Substring(0, $most - 17) + '#' + $hash
}

function Hide-AlertDetail {
    <#
        An error's text without what names a tenant, an account, a machine's folders or a record's own value, for
        the text that leaves this server. Where it is not clear how far a name or a path goes, more is hidden, not
        less. The words around them stay, and the run's log keeps the whole. Pure, for the tests.
    #>
    param([AllowNull()][AllowEmptyString()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    # Values SQL Server quotes: a record's own (a file, a person), or the key of a row.
    $t = $t -replace "(?i)(truncated value:\s*)'.*'", '$1(value)'
    $t = $t -replace '(?i)(duplicate key value is\s*)\(.*\)', '$1(value)'
    $t = $t -replace "(?i)(converting [^']{0,60}value\s+)'.*'", '$1(value)'
    # A web address keeps its host; what follows a ? can hold a key.
    $t = $t -replace '(?i)(https?://[^\s?"''<>]+)\?[^\s"''<>]*', '$1?(hidden)'
    # Paths: a share or a drive, through folders with spaces in their names.
    $t = $t -replace '\\\\[^\\\s"''<>|]+\\(?:[^\\/:*?"''<>|\r\n]+\\)*[^\\/:*?"''<>|\s,;)]*', '(path)'
    $t = $t -replace '(?<![A-Za-z])[A-Za-z]:[\\/](?!/)(?:[^\\/:*?"''<>|\r\n]+[\\/])*[^\\/:*?"''<>|\s,;)]*', '(path)'
    # Ids and thumbprints.
    $t = $t -replace '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', '(id)'
    $t = $t -replace '(?i)(?<![0-9a-z])[0-9a-f]{32,}(?![0-9a-z])', '(id)'
    # Mail addresses and user names of that form, tenants, network addresses.
    $t = $t -replace '\w[\w.!#$%&''*+/=?^{}~-]*@\w[\w-]*(?:\.[\w-]+)*', '(address)'
    $t = $t -replace '(?i)[\w-]+\.onmicrosoft\.(?:com|us|cn|de)', '(tenant)'
    $t = $t -replace '(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?![\d.])', '(address)'
    # Accounts: what an error calls a user or a login, and DOMAIN\name. This product's own folders are not one.
    $t = $t -replace "(?i)\b(user|login|account|principal|owner)(\s+|\s*[:=]\s*)'[^'\r\n]*'", '$1$2(account)'
    $t = $t -replace '(?i)\b(user|login|account|principal|owner)(\s+|\s*[:=]\s*)"[^"\r\n]*"', '$1$2(account)'
    $t = $t -replace '(?i)(?<![\w.\\-])(?!(?:tools|sql|docs|logs|web|LocalMachine|CurrentUser)\\)[\w.-]+\\[\w.$-]+', '(account)'
    return $t
}

function Get-AlertCondition {
    <#
        What is wrong now, as a list of conditions, each with a Key (what it is about, for not saying it twice) and
        the Text to send. Pure, for the tests.

          RunFailed.<step>     a step failed: which, and why (the start of what it said, masked by Hide-AlertDetail).
                               One for each step that failed, so that a purge that begins to fail while the load
                               goes on failing is sent.
          Behind.<source>      the source's loaded data ends more than BehindHours before now (0: not checked).
          FileFull.<file>      a database file that cannot grow further (growth off, or at its size limit) is
                               FileFullPercent or more in use (0: not checked). Not while another file of its
                               filegroup has room: SQL Server writes to that one, and nothing stops.
          DiskShort.<volume>   a database file that can still grow, up to a limit or without one, is on a volume
                               with under DiskFreeGB free (0: not checked).

        Sources: SourceKey and LoadedToUtc (the end of the source's last merged load; none yet, no condition: a
        source just turned on is not behind). Files: Name, Kind (ROWS or LOG), SizeMB, UsedMB, CanGrow, LimitMB
        (what it can reach; 0 when nothing but the disk limits it), FileGroup (absent: not known), Volume and
        VolumeFreeMB (-1: not known). Failures: Step and Detail of each step that failed; else FailedStep and
        FailedDetail are the one. Text is what is sent; Whole, on a failed step, is the same unmasked, for the log.
    #>
    param([bool] $RunFailed, [string] $FailedStep, [string] $FailedDetail, [object[]] $Failures = @(), [object[]] $Sources = @(), [object[]] $Files = @(),
          [Parameter(Mandatory)] $Setting, [Parameter(Mandatory)][datetime] $NowUtc)
    $list = [System.Collections.Generic.List[object]]::new()
    if ($RunFailed) {
        $steps = @($Failures | Where-Object { $null -ne $_ })
        if ($steps.Count -eq 0) { $steps = @([pscustomobject]@{ Step = $(if ($FailedStep) { $FailedStep } else { 'Pipeline' }); Detail = $FailedDetail }) }
        foreach ($s in $steps) {
            $say = {
                param([string] $detail)
                $detail = $detail.Trim()
                if ($detail.Length -gt 1500) { $detail = $detail.Substring(0, 1500) + '...' }
                'The run failed at the step {0}.{1}' -f $s.Step, $(if ($detail) { "`n$detail" } else { '' })
            }
            # Masked before it is cut: half an id would no longer be known for one.
            $list.Add([pscustomobject]@{ Key = (Get-AlertKey "RunFailed.$($s.Step)"); Text = (& $say (Hide-AlertDetail ([string] $s.Detail))); Whole = (& $say ([string] $s.Detail)) })
        }
    }
    if ($Setting.BehindHours -gt 0) {
        foreach ($s in @($Sources)) {
            if ($null -eq $s -or $null -eq $s.LoadedToUtc -or $s.LoadedToUtc -is [DBNull]) { continue }
            $behind = ($NowUtc - [datetime] $s.LoadedToUtc).TotalHours
            if ($behind -gt $Setting.BehindHours) {
                $list.Add([pscustomobject]@{ Key = "Behind.$($s.SourceKey)"; Text = ('{0} is behind: its data ends {1:yyyy-MM-dd HH:mm} UTC, {2:N0} h ago (the alert is set at {3:N0} h).' -f $s.SourceKey, ([datetime] $s.LoadedToUtc), $behind, $Setting.BehindHours) })
            }
        }
    }
    $volumes = @{}
    # The filegroups a load can still write to: one with a file that grows, or that is under the percent.
    $room = @{}
    foreach ($f in @($Files)) {
        if ($null -eq $f -or -not $f.PSObject.Properties['FileGroup'] -or "$($f.FileGroup)" -eq '') { continue }
        $limit = if (-not $f.CanGrow) { [double] $f.SizeMB } else { [double] $f.LimitMB }
        if ($limit -le 0 -or 100.0 * [double] $f.UsedMB / $limit -lt $Setting.FileFullPercent) { $room["$($f.FileGroup)"] = $true }
    }
    foreach ($f in @($Files)) {
        if ($null -eq $f) { continue }
        $elsewhere = $f.PSObject.Properties['FileGroup'] -and $room.ContainsKey("$($f.FileGroup)")
        $limit = if (-not $f.CanGrow) { [double] $f.SizeMB } elseif ([double] $f.LimitMB -gt 0) { [double] $f.LimitMB } else { 0.0 }
        $what = if ($f.Kind -eq 'LOG') { 'log file' } else { 'data file' }
        if ($limit -gt 0) {
            $pct = 100.0 * [double] $f.UsedMB / $limit
            if ($Setting.FileFullPercent -gt 0 -and $pct -ge $Setting.FileFullPercent -and -not $elsewhere) {
                $list.Add([pscustomobject]@{ Key = (Get-AlertKey "FileFull.$($f.Name)"); Text = ('The {0} {1} is {2:N0}% full ({3:N0} of {4:N0} MB) and {5}. A load stops when it is full.' -f
                    $what, $f.Name, $pct, $f.UsedMB, $limit, $(if ($f.CanGrow) { 'is at the size it is limited to' } else { 'does not grow (autogrowth is off)' })) })
            }
        }
        # A size limit says nothing of the disk: a file far under its limit stops growing when the disk is full.
        if ($f.CanGrow -and $Setting.DiskFreeGB -gt 0 -and [double] $f.VolumeFreeMB -ge 0 -and ([double] $f.VolumeFreeMB / 1024) -lt $Setting.DiskFreeGB -and -not $volumes.ContainsKey([string] $f.Volume)) {
            $volumes[[string] $f.Volume] = $true
            $list.Add([pscustomobject]@{ Key = (Get-AlertKey "DiskShort.$($f.Volume)"); Text = ('The volume {0}, which holds the {1} {2}, has {3:N1} GB free (the alert is set at {4:N0} GB).' -f $f.Volume, $what, $f.Name, ([double] $f.VolumeFreeMB / 1024), $Setting.DiskFreeGB) })
        }
    }
    return ,$list.ToArray()
}

function Select-AlertDue {
    <#
        The conditions to send now: those not sent within RepeatHours. Sent holds, by key, when each was last sent.
        RepeatHours 0 sends every time. A time still to come (the server's clock was set back) says nothing of when
        it was sent: the condition is due. Pure, for the tests.
    #>
    param([object[]] $Condition = @(), [hashtable] $Sent = @{}, [Parameter(Mandatory)][datetime] $NowUtc, [double] $RepeatHours = 24)
    return ,@(@($Condition) | Where-Object {
        if ($null -eq $_) { return $false }
        if (-not $Sent.ContainsKey($_.Key) -or $RepeatHours -le 0) { return $true }
        $since = ($NowUtc - [datetime] $Sent[$_.Key]).TotalHours
        $since -ge $RepeatHours -or $since -lt 0
    })
}

function Format-AlertText {
    <# The alert as plain text: a first line that says where, then one paragraph for each condition. Pure. #>
    param([Parameter(Mandatory)][object[]] $Condition, [string] $Server, [string] $DatabaseName, [int] $RunId)
    $head = 'Purview Audit Search: {0} on {1}{2}' -f $DatabaseName, $Server, $(if ($RunId) { ", run $RunId" } else { '' })
    return (@($head) + @($Condition | ForEach-Object { $_.Text })) -join "`n`n"
}

function ConvertTo-AlertWebhookBody {
    <#
        The JSON a webhook is sent. Format text: one field, text, which Slack and a Teams incoming webhook take as it
        is. Format card: the same text as an Adaptive Card in a message, which a Teams workflow webhook takes. Pure.
    #>
    param([Parameter(Mandatory)][string] $Text, [string] $Format = 'text')
    if ($Format -eq 'card') {
        $card = @{ type = 'message'; attachments = @(@{ contentType = 'application/vnd.microsoft.card.adaptive'; contentUrl = $null
                   content = @{ '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; type = 'AdaptiveCard'; version = '1.4'
                                body = @(@{ type = 'TextBlock'; text = $Text; wrap = $true }) } }) }
        return ($card | ConvertTo-Json -Depth 8 -Compress)
    }
    return (@{ text = $Text } | ConvertTo-Json -Compress)
}

function Send-AlertWebhook {
    <#
        Posts the alert to the webhook. Throws when the address does not take it. TimeoutSeconds covers the whole of
        it, the connection to the answer's first lines; the answer's body is not read. Invoke-RestMethod's own limit
        ends when the answer begins, and an address that began one and went silent held the run, and its lock, for
        as long as it liked. A redirect is a failure: the alert goes to the address that was set, and no other.
    #>
    param([Parameter(Mandatory)][string] $Url, [Parameter(Mandatory)][string] $Text, [string] $Format = 'text', [int] $TimeoutSeconds = 30)
    $body = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-AlertWebhookBody -Text $Text -Format $Format))
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan   # the limit is the token's
    $limit = [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($TimeoutSeconds))
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $Url)
    $answer = $null
    try {
        $request.Content = [System.Net.Http.ByteArrayContent]::new($body)
        $request.Content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
        $sending = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $limit.Token)
        # A few seconds more than the token has, in case something under the call does not heed it.
        if (-not (Wait-AlertTask -Task $sending -Seconds ($TimeoutSeconds + 5)) -or $sending.IsCanceled) { throw "no answer within $TimeoutSeconds seconds" }
        if ($sending.IsFaulted) { throw $sending.Exception.GetBaseException().Message }
        $answer = $sending.Result
        if (-not $answer.IsSuccessStatusCode) { throw "it answered $([int] $answer.StatusCode)" }
    }
    finally {
        if ($answer) { $answer.Dispose() }
        $request.Dispose(); $client.Dispose(); $limit.Dispose()
    }
}

function Wait-AlertTask {
    <# Waits for a task, for so long at most; whether it ended, well or not. Its own error is left to the caller. #>
    param([Parameter(Mandatory)][System.Threading.Tasks.Task] $Task, [Parameter(Mandatory)][double] $Seconds)
    try { return $Task.Wait([timespan]::FromSeconds($Seconds)) } catch { return $true }
}

function Send-AlertMail {
    <#
        Sends the alert by mail. No password is kept anywhere: the server is used without a sign-in (a relay that
        takes mail from this machine), or as the account the run is under where an administrator allowed that for
        this server (AlertSmtpSignInServer, see ConvertTo-AlertSetting). TimeoutSeconds covers the whole of it.
    #>
    param([Parameter(Mandatory)] $Setting, [Parameter(Mandatory)][string] $Subject, [Parameter(Mandatory)][string] $Text, [int] $TimeoutSeconds = 30)
    $mail = [System.Net.Mail.MailMessage]::new()
    $client = [System.Net.Mail.SmtpClient]::new($Setting.SmtpServer, $Setting.SmtpPort)
    $limit = [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($TimeoutSeconds))
    try {
        $mail.From = [System.Net.Mail.MailAddress]::new($Setting.SmtpFrom)
        foreach ($t in $Setting.SmtpTo) { $mail.To.Add($t) }
        $mail.Subject = $Subject
        $mail.Body = $Text
        $client.EnableSsl = [bool] $Setting.SmtpTls
        $client.UseDefaultCredentials = [bool] $Setting.SmtpWindowsSignIn
        $sending = $client.SendMailAsync($mail, $limit.Token)
        if (-not (Wait-AlertTask -Task $sending -Seconds ($TimeoutSeconds + 5)) -or $sending.IsCanceled) { throw "no answer within $TimeoutSeconds seconds" }
        if ($sending.IsFaulted) { throw $sending.Exception.GetBaseException().Message }
    }
    finally { $mail.Dispose(); $client.Dispose(); $limit.Dispose() }
}

function Get-AlertFile {
    <#
        The database's files as Get-AlertCondition takes them. The free space of a file's volume needs a server
        permission the run's account may not hold: without it the files are still given, with the space not known.
    #>
    $files = Get-PipelineTable -Sql @'
SELECT f.file_id AS FileId, f.name AS Name, f.type_desc AS Kind, f.data_space_id AS FileGroup,
       CAST(f.size / 128.0 AS FLOAT) AS SizeMB,
       CAST(ISNULL(FILEPROPERTY(f.name, 'SpaceUsed'), 0) / 128.0 AS FLOAT) AS UsedMB,
       CAST(CASE WHEN f.growth = 0 OR (f.max_size > 0 AND f.size >= f.max_size) THEN 0 ELSE 1 END AS BIT) AS CanGrow,
       CAST(CASE WHEN f.max_size > 0 AND f.max_size < 268435456 THEN f.max_size / 128.0 ELSE 0 END AS FLOAT) AS LimitMB
FROM sys.database_files AS f
WHERE f.type IN (0, 1);
'@
    $space = @{}
    try {
        $v = Get-PipelineTable -Sql 'SELECT f.file_id AS FileId, v.volume_mount_point AS Volume, CAST(v.available_bytes / 1048576.0 AS FLOAT) AS FreeMB FROM sys.database_files AS f CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) AS v WHERE f.type IN (0, 1);'
        foreach ($r in $v.Rows) { $space[[int] $r.FileId] = $r }
    }
    catch { Write-Log "The free space of the database's volumes could not be read ($($_.Exception.GetBaseException().Message)): the alert for a volume short of space is not checked. The account needs VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE from SQL Server 2022)." }
    return @(foreach ($f in $files.Rows) {
        $s = $space[[int] $f.FileId]
        [pscustomobject]@{ Name = [string] $f.Name; Kind = [string] $f.Kind; FileGroup = [string] $f.FileGroup; SizeMB = [double] $f.SizeMB; UsedMB = [double] $f.UsedMB; CanGrow = [bool] $f.CanGrow; LimitMB = [double] $f.LimitMB
                           Volume = $(if ($s) { [string] $s.Volume } else { '' }); VolumeFreeMB = $(if ($s) { [double] $s.FreeMB } else { -1.0 }) }
    })
}

function Invoke-PipelineAlert {
    <#
        Looks at what is wrong at the end of a run and sends what is due, to each channel that is set. What was
        sent is kept in audit.PipelineSetting (a row AlertSent.<condition> with the time), so the same standing
        condition is not sent again within AlertRepeatHours; the row goes when the condition does, so its next
        time is sent at once. Never throws: a run does not fail because its alert could not be sent.
        Failures: each step that failed (Step, Detail); FailedStep and FailedDetail are for a run that failed
        outright. Returns the conditions it sent, for the tests.
    #>
    param([bool] $RunFailed, [string] $FailedStep, [string] $FailedDetail, [object[]] $Failures = @())
    try {
        $rows = @{}
        $t = Get-PipelineTable -Sql "IF OBJECT_ID(N'audit.PipelineSetting', N'U') IS NOT NULL SELECT Name, Value FROM audit.PipelineSetting WHERE Name LIKE N'Alert%';"
        foreach ($r in $t.Rows) { $rows[[string] $r.Name] = $(if ($r.Value -is [DBNull]) { $null } else { [string] $r.Value }) }
        $setting = ConvertTo-AlertSetting -Rows $rows
        foreach ($n in $setting.Notes) { Write-Log "Alerts: $n" -Level WARN }
        if (-not $setting.Enabled) { return ,@() }

        $now = [datetime]::UtcNow
        $sources = @(); $files = @()
        $unknown = [System.Collections.Generic.List[string]]::new()   # what could not be looked at: it is not over, for all this run knows
        try {
            $st = Get-PipelineTable -Sql @'
SELECT s.SourceKey AS SourceKey,
       (SELECT MAX(l.RangeEndUtc) FROM audit.Load AS l WHERE l.SourceKey = s.SourceKey AND l.MergedUtc IS NOT NULL) AS LoadedToUtc
FROM audit.Source AS s
WHERE s.Enabled = 1;
'@
            $sources = @($st.Rows | ForEach-Object { [pscustomobject]@{ SourceKey = [string] $_.SourceKey; LoadedToUtc = $(if ($_.LoadedToUtc -is [DBNull]) { $null } else { [datetime] $_.LoadedToUtc }) } })
        }
        catch { $unknown.Add('Behind.*'); Write-Log "Alerts: how far each source is loaded could not be read ($($_.Exception.GetBaseException().Message))." -Level WARN }
        try { $files = @(Get-AlertFile) }
        catch { $unknown.Add('FileFull.*'); $unknown.Add('DiskShort.*'); Write-Log "Alerts: the database's files could not be read ($($_.Exception.GetBaseException().Message))." -Level WARN }
        # A run that failed outright did not get to every step: a step that failed before is not known to be well.
        if ($RunFailed -and $FailedStep -eq 'Pipeline') { $unknown.Add('RunFailed.*') }

        $conditions = Get-AlertCondition -RunFailed $RunFailed -FailedStep $FailedStep -FailedDetail $FailedDetail -Failures $Failures -Sources $sources -Files $files -Setting $setting -NowUtc $now
        $sent = @{}
        foreach ($name in $rows.Keys) {
            if ($name -notlike 'AlertSent.*') { continue }
            $key = $name.Substring('AlertSent.'.Length)
            $when = [datetime]::MinValue
            if ([datetime]::TryParse($rows[$name], [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref] $when)) { $sent[$key] = $when }
        }
        # A condition that has gone: its row goes, so the next time it happens is sent at once.
        $standing = @{}; foreach ($c in $conditions) { $standing[$c.Key] = $true }
        foreach ($key in @($sent.Keys)) {
            if (-not $standing.ContainsKey($key) -and @($unknown | Where-Object { $key -like $_ }).Count -eq 0) { Invoke-PipelineSql -Sql 'DELETE FROM audit.PipelineSetting WHERE Name = @n' -Parameters @{ '@n' = "AlertSent.$key" } }
        }
        if ($conditions.Count -eq 0) { return ,@() }
        $due = Select-AlertDue -Condition $conditions -Sent $sent -NowUtc $now -RepeatHours $setting.RepeatHours
        if ($due.Count -eq 0) {
            Write-Log ('Alerts: {0} condition(s) stand ({1}), each already sent within the last {2:N0} h: nothing is sent now.' -f $conditions.Count, (($conditions | ForEach-Object { $_.Key }) -join ', '), $setting.RepeatHours)
            return ,@()
        }
        $text = Format-AlertText -Condition $due -Server $SqlServer -DatabaseName $Database -RunId $script:RunId
        $delivered = $false
        if ($setting.WebhookUrl) {
            try { Send-AlertWebhook -Url $setting.WebhookUrl -Text $text -Format $setting.WebhookFormat; $delivered = $true; Write-Log "Alerts: sent to the webhook at $($setting.WebhookHost)." }
            catch { Write-Log "Alerts: the webhook at $($setting.WebhookHost) did not take the alert: $($_.Exception.Message)" -Level WARN }
        }
        if ($setting.Mail) {
            try {
                Send-AlertMail -Setting $setting -Subject ('Purview Audit Search: {0}' -f $(if ($RunFailed) { 'the run failed' } else { 'needs attention' })) -Text $text
                $delivered = $true; Write-Log "Alerts: sent by mail through $($setting.SmtpServer) to $($setting.SmtpTo.Count) address(es)."
            }
            catch { Write-Log "Alerts: the mail server $($setting.SmtpServer) did not take the alert: $($_.Exception.GetBaseException().Message)" -Level WARN }
        }
        foreach ($c in $due) { Write-Log ('Alert{0}: {1}' -f $(if ($delivered) { '' } else { ' (not sent)' }), ($(if ($c.PSObject.Properties['Whole']) { $c.Whole } else { $c.Text }) -replace '\s*\r?\n\s*', ' | ')) -Level WARN }
        if (-not $delivered) { return ,@() }
        foreach ($c in $due) {
            # Each on its own: one that cannot be kept is sent again, and must not have the others sent again too.
            try {
                Invoke-PipelineSql -Parameters @{ '@n' = "AlertSent.$($c.Key)"; '@v' = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) } -Sql @'
MERGE audit.PipelineSetting WITH (HOLDLOCK) AS t
USING (SELECT @n AS Name, @v AS Value) AS s ON t.Name = s.Name
WHEN MATCHED THEN UPDATE SET Value = s.Value, UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = SUSER_SNAME()
WHEN NOT MATCHED THEN INSERT (Name, Value) VALUES (s.Name, s.Value);
'@
            }
            catch { Write-Log "Alerts: when $($c.Key) was sent could not be kept, so it is sent again at the next run: $($_.Exception.GetBaseException().Message)" -Level WARN }
        }
        return ,$due
    }
    catch {
        try { Write-Log "Alerts could not be worked out or sent: $($_.Exception.GetBaseException().Message)" -Level WARN } catch { Write-Verbose 'The alert failure could not be logged.' }
        return ,@()
    }
}

function Get-LogTail {
    param([string] $Path, [int] $Lines = 12)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $text = (Get-Content -LiteralPath $Path -Tail $Lines) -join "`n"
    if ($text.Length -gt 3900) { $text = $text.Substring($text.Length - 3900) }
    $text
}

function Get-LoadFailure {
    <#
        Why the load failed, from its log: its last error, which says what did not load and why and stands on its
        own, then up to three errors before it that say more (a search given up, say). The log's last lines are not
        that: they end with a table of every source, which pushed the reason out as sources were added. A log with
        no error in it gives its last lines. At most Most characters, and whole errors first.
    #>
    param([string] $Path, [int] $Most = 3800)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $errors = [System.Collections.Generic.List[string]]::new(); $in = $false
    foreach ($line in [System.IO.File]::ReadLines($Path)) {
        if ($line -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\dZ \[(\w+) *\] ?(.*)$') {
            $in = $Matches[1] -eq 'ERROR'
            if ($in) { $errors.Add($Matches[2]) }
        }
        elseif ($in) { $errors[$errors.Count - 1] += "`n" + $line }   # a message of several lines
        if ($errors.Count -gt 200) { $errors.RemoveAt(0) }
    }
    if ($errors.Count -eq 0) { return (Get-LogTail $Path) }
    $last = $errors[$errors.Count - 1].Trim()
    $said = $last -replace '\s+', ' '
    $more = [System.Collections.Generic.List[string]]::new()
    for ($i = $errors.Count - 2; $i -ge 0 -and $more.Count -lt 3; $i--) {
        $e = ($errors[$i] -replace '\s+', ' ').Trim()
        $core = $e -replace '^[\w-]+: ', ''
        if ($said.Contains($core.Substring(0, [Math]::Min(100, $core.Length)))) { continue }   # said in the last one already
        if ($e.Length -gt 400) { $e = $e.Substring(0, 400) + '...' }
        if (-not $more.Contains($e)) { $more.Insert(0, $e) }
    }
    $all = $last + $(if ($more.Count -gt 0) { "`nBefore it:`n" + ($more -join "`n") } else { '' })
    return $(if ($all.Length -gt $Most) { $all.Substring(0, $Most) + '...' } else { $all })
}

$script:RunId = 0
$script:StepNo = 0
$script:FailedStep = $null
$script:FailedDetail = $null
$script:StepFailures = [System.Collections.Generic.List[object]]::new()   # every step that failed, for the alert
$script:LockRefused = $false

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
    if ($code -ne 0) { $script:StepFailures.Add([pscustomobject]@{ Step = $Name; Detail = "$detail" }) }
    if ($code -ne 0 -and -not $script:FailedStep) { $script:FailedStep = $Name; $script:FailedDetail = "$detail" }
    return ($code -eq 0)
}

function Open-RunLock {
    <# Asks for the run lock on a connection of its own. Result under 0: another session holds it. The caller closes Connection, which lets the lock go. #>
    $c = [System.Data.SqlClient.SqlConnection]::new((New-PipelineConnectionString -Unpooled))
    try {
        $c.Open()
        $cmd = $c.CreateCommand()
        $cmd.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        return [pscustomobject]@{ Connection = $c; Result = [int] $cmd.ExecuteScalar() }
    }
    catch { $c.Dispose(); throw }
}

function Invoke-Main {
    Write-Log "Log file: $script:LogFile"

    # One run at a time, held on a connection of its own to the end of the run.
    $asked = Open-RunLock
    $lock = $asked.Connection
    try {
        if ($asked.Result -lt 0) {
            $script:LockRefused = $true   # the run that holds the lock says how it went: this one sends no alert
            throw "Another run is using $Database now: a pipeline run, the installer or a manual load. Nothing was changed. $(Get-RunLockHolder $lock.ConnectionString)"
        }
        $cmd = $lock.CreateCommand()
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
            $out = [System.Collections.Generic.Queue[string]]::new()   # its last lines, for a load that ended before it had a log
            & (Get-Process -Id $PID).Path @argList 2>&1 | ForEach-Object { Write-Host $_; $out.Enqueue("$_"); if ($out.Count -gt 12) { [void] $out.Dequeue() } }
            if ($LASTEXITCODE -ne 0) {
                $code = $LASTEXITCODE
                $why = Get-LoadFailure $loadLog
                throw ("The load exited $code.`n" + $(if ($why) { $why } else { $out -join "`n" }))
            }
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

function Invoke-PipelineRun {
    <#
        The run, then its alert, in that order: the run lock is let go before anything is sent, so a webhook or a
        mail server that does not answer never keeps the next run out. Returns the exit code.
    #>
    try {
        $code = Invoke-Main
        [void] (Invoke-PipelineAlert -RunFailed ([bool] $script:FailedStep) -Failures $script:StepFailures.ToArray())
        return $code
    }
    catch {
        Write-Log $_.Exception.Message -Level ERROR
        if ($script:RunId) {
            try {
                Invoke-PipelineSql -Sql "UPDATE audit.PipelineRun SET EndedUtc = SYSUTCDATETIME(), Status = 'Failed', FailedStep = COALESCE(FailedStep, N'Pipeline'), Detail = @d WHERE RunId = @r AND EndedUtc IS NULL" `
                    -Parameters @{ '@d' = $_.Exception.Message; '@r' = $script:RunId }
            } catch { Write-Log "The run record could not be closed: $($_.Exception.Message)" -Level WARN }
        }
        if (-not $script:LockRefused) {
            $failed = @($script:StepFailures.ToArray()) + @([pscustomobject]@{ Step = 'Pipeline'; Detail = $_.Exception.Message })
            [void] (Invoke-PipelineAlert -RunFailed $true -FailedStep 'Pipeline' -Failures $failed)
        }
        return 1
    }
}

if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-PipelineRun) }
