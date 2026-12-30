#Requires -Version 7.2
<#
    The run's alerts and the job server's two tools, with no SQL Server and no tenant.

      A. Alerts: what counts as a condition, what is due, the text, and the webhook's body.
      B. The webhook is sent to a listener this test starts on the machine itself, and stops. One that redirects,
         says nothing, or begins an answer and stalls is a failed send, within the limit.
      C. tools\Test-AuditSearchSignIn.ps1 on certificates this test makes in the account's own store, and removes.
         The sign-in to Microsoft itself is not tried here: it needs a tenant. Its commands are stood in for.
      D. tools\Update-AuditSearchJobServer.ps1 between folders this test makes, and removes. The scheduled task it
         compares is made up; none on this machine is created, changed or run.

    Exit code 1 when any assertion fails.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('AuditSearchLoadTools_' + [guid]::NewGuid().ToString('N'))
[void] (New-Item -ItemType Directory -Path $work)
$pwsh = (Get-Process -Id $PID).Path

try {
    # -----------------------------------------------------------------------
    Write-Host "`nA. Alerts: conditions, what is due, the text" -ForegroundColor Cyan
    . (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -SqlServer 'sql01' -Database 'PurviewAuditSearch' -LogFolder (Join-Path $work 'logs')
    $now = [datetime]::new(2026, 12, 16, 14, 0, 0, [DateTimeKind]::Utc)

    $off = ConvertTo-AlertSetting -Rows @{ AlertBehindHours = '12' }
    Assert-That (-not $off.Enabled) 'no webhook and no mail server set: alerts are off'
    $set = ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'https://hooks.contoso.com/services/T000/B000'; AlertBehindHours = '12' }
    Assert-That ($set.Enabled -and $set.WebhookHost -eq 'hooks.contoso.com' -and $set.BehindHours -eq 12 -and $set.RepeatHours -eq 24 -and $set.FileFullPercent -eq 90 -and $set.DiskFreeGB -eq 10 -and $set.WebhookFormat -eq 'text') 'a webhook address turns them on; the rest take their defaults (repeat 24 h, file 90%, disk 10 GB)'
    Assert-That ((ConvertTo-AlertSetting -Rows @{}).BehindHours -eq 48) 'a source is behind after 48 h unless set'
    Assert-That (-not (ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'file://server/share' }).Enabled -and -not (ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'not an address' }).Enabled) 'an address that is not a web address is not used'
    $plain = ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'http://hooks.contoso.com/services/T000/B000' }
    Assert-That (-not $plain.Enabled -and $plain.Notes.Count -eq 1 -and $plain.Notes[0] -match 'https://' -and $plain.Notes[0] -notmatch 'contoso|T000') 'nor one that is http, not https: the log says so, without the address'
    $mail = ConvertTo-AlertSetting -Rows @{ AlertSmtpServer = 'smtp.contoso.com'; AlertSmtpFrom = 'auditsearch@contoso.com'; AlertSmtpTo = 'ops@contoso.com; dba@contoso.com,' }
    Assert-That ($mail.Enabled -and $mail.Mail -and $mail.SmtpTo.Count -eq 2 -and $mail.SmtpPort -eq 25 -and -not $mail.SmtpWindowsSignIn -and -not $mail.SmtpTls) 'mail needs a server, a sender and a recipient; port 25, no sign-in and no TLS unless set'
    # The job's account signs in only where an administrator named the server on the job server, and only encrypted.
    $mailRows = @{ AlertSmtpServer = 'smtp.contoso.com'; AlertSmtpFrom = 'auditsearch@contoso.com'; AlertSmtpTo = 'ops@contoso.com'; AlertSmtpTls = '1' }
    $signs = { param([hashtable] $more) $r = $mailRows.Clone(); foreach ($k in $more.Keys) { $r[$k] = $more[$k] }; ConvertTo-AlertSetting -Rows $r }
    Assert-That ((& $signs @{ AlertSmtpSignInServer = 'SMTP.contoso.com' }).SmtpWindowsSignIn) 'the named server is the mail server, over TLS: the run signs in'
    $s = & $signs @{ AlertSmtpSignInServer = 'smtp.contoso.com'; AlertSmtpServer = 'mail.example.com' }
    Assert-That (-not $s.SmtpWindowsSignIn -and $s.Mail -and $s.Notes.Count -eq 1 -and $s.Notes[0] -match 'without signing in') 'the mail server was changed to another: mail is sent without a sign-in, and the log says why'
    $s = & $signs @{ AlertSmtpSignInServer = 'smtp.contoso.com'; AlertSmtpTls = '0' }
    Assert-That (-not $s.SmtpWindowsSignIn -and $s.Notes[0] -match 'not encrypted') 'no TLS: no sign-in'
    Assert-That (-not (& $signs @{ AlertSmtpWindowsSignIn = '1' }).SmtpWindowsSignIn -and -not (& $signs @{ AlertSmtpSignInServer = 'None' }).SmtpWindowsSignIn -and (& $signs @{}).Notes.Count -eq 0) 'no server named, or None: no sign-in, whatever else is stored, and nothing to say'
    # The parameter that names the server, read without running the installer, which needs an administrator.
    $rule = (Get-Command (Join-Path $root 'tools' 'Install-AuditSearchJobServer.ps1')).Parameters['AlertMailSignInServer'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateScriptAttribute] }
    $takes = { param([string] $v) try { [bool] ($v | ForEach-Object $rule.ScriptBlock) } catch { $false } }
    Assert-That ((& $takes 'smtp.contoso.com') -and (& $takes 'None') -and -not (& $takes 'smtp.contoso.com:587') -and -not (& $takes 'https://smtp.contoso.com') -and -not (& $takes 'a b') -and -not (& $takes '')) 'the job server''s installer takes one server name, or None'
    Assert-That (-not (ConvertTo-AlertSetting -Rows @{ AlertSmtpServer = 'smtp.contoso.com'; AlertSmtpTo = 'ops@contoso.com' }).Enabled) 'a mail server without a sender is not a channel'
    Assert-That ((ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'https://hooks.contoso.com/x'; AlertBehindHours = 'soon'; AlertRepeatHours = '-5' }).BehindHours -eq 48) 'a value that is not a number takes the default'

    $sources = @(
        [pscustomobject]@{ SourceKey = 'SharePoint'; LoadedToUtc = $now.AddHours(-30) }
        [pscustomobject]@{ SourceKey = 'Copilot'; LoadedToUtc = $now.AddHours(-3) }
        [pscustomobject]@{ SourceKey = 'Fabric'; LoadedToUtc = $null })
    $files = @(
        [pscustomobject]@{ Name = 'AuditSearch_data'; Kind = 'ROWS'; SizeMB = 1000.0; UsedMB = 950.0; CanGrow = $false; LimitMB = 0.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 }
        [pscustomobject]@{ Name = 'AuditSearch_log'; Kind = 'LOG'; SizeMB = 1000.0; UsedMB = 10.0; CanGrow = $true; LimitMB = 0.0; Volume = 'L:\'; VolumeFreeMB = 4096.0 }
        [pscustomobject]@{ Name = 'AuditSearch_data2'; Kind = 'ROWS'; SizeMB = 500.0; UsedMB = 480.0; CanGrow = $true; LimitMB = 0.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 }
        [pscustomobject]@{ Name = 'AuditSearch_data3'; Kind = 'ROWS'; SizeMB = 500.0; UsedMB = 100.0; CanGrow = $true; LimitMB = 2000.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 })
    $c = Get-AlertCondition -RunFailed $true -FailedStep 'Load' -FailedDetail 'The load exited 1.' -Sources $sources -Files $files -Setting $set -NowUtc $now
    $keys = @($c | ForEach-Object Key)
    Assert-That (($keys -join ',') -eq 'RunFailed.Load,Behind.SharePoint,FileFull.AuditSearch_data,DiskShort.L:\') "a failed run, a source 30 h behind, a data file 95% full that cannot grow, a log volume with 4 GB free ($($keys -join ', '))"
    Assert-That ($keys -notcontains 'Behind.Fabric' -and $keys -notcontains 'Behind.Copilot') 'a source never loaded, or loaded 3 h ago, is not behind'
    Assert-That ($keys -notcontains 'FileFull.AuditSearch_data2' -and $keys -notcontains 'FileFull.AuditSearch_data3') 'a full file that grows on a disk with room, or one well under its size limit, is no condition'
    Assert-That (($c | Where-Object Key -eq 'RunFailed.Load').Text -match 'failed at the step Load' -and ($c | Where-Object Key -eq 'Behind.SharePoint').Text -match '30 h ago') 'each says what is wrong in a sentence'
    $none = Get-AlertCondition -RunFailed $false -Sources @($sources[1]) -Files @($files[2]) -Setting $set -NowUtc $now
    Assert-That ($none.Count -eq 0) 'a run that succeeded with every source up to date and room on disk: nothing'
    $capped = Get-AlertCondition -RunFailed $false -Files @([pscustomobject]@{ Name = 'f'; Kind = 'ROWS'; SizeMB = 1900.0; UsedMB = 1850.0; CanGrow = $true; LimitMB = 2000.0; Volume = 'D:\'; VolumeFreeMB = 1.0 }) -Setting $set -NowUtc $now
    Assert-That (@($capped | ForEach-Object Key) -contains 'FileFull.f') 'a file near the size it is limited to counts as nearly full'
    $capped = Get-AlertCondition -RunFailed $false -Files @([pscustomobject]@{ Name = 'f'; Kind = 'ROWS'; SizeMB = 1900.0; UsedMB = 1850.0; CanGrow = $true; LimitMB = 5000000.0; Volume = 'D:\'; VolumeFreeMB = 10.0 }) -Setting $set -NowUtc $now
    Assert-That ((@($capped | ForEach-Object Key) -join ',') -eq 'DiskShort.D:\') 'a file far under its size limit on a disk with 10 MB free: the disk is short'
    $two = { param([double] $used2, [bool] $grow2, [string] $group2) Get-AlertCondition -RunFailed $false -Setting $set -NowUtc $now -Files @(
        [pscustomobject]@{ Name = 'a'; Kind = 'ROWS'; FileGroup = '1'; SizeMB = 1000.0; UsedMB = 1000.0; CanGrow = $false; LimitMB = 0.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 }
        [pscustomobject]@{ Name = 'b'; Kind = 'ROWS'; FileGroup = $group2; SizeMB = 1000.0; UsedMB = $used2; CanGrow = $grow2; LimitMB = 0.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 }) }
    Assert-That ((& $two 100 $false '1').Count -eq 0 -and (& $two 1000 $true '1').Count -eq 0) 'a full file is no condition while another of its filegroup has room, or can grow'
    Assert-That ((@((& $two 950 $false '1') | ForEach-Object Key) -join ',') -eq 'FileFull.a,FileFull.b' -and (@((& $two 100 $true '2') | ForEach-Object Key) -join ',') -eq 'FileFull.a') 'it is when that one is nearly full too, or belongs to another filegroup'
    $longName = 'f' * 128
    $kLong = (Get-AlertCondition -RunFailed $false -Setting $set -NowUtc $now -Files @([pscustomobject]@{ Name = $longName; Kind = 'ROWS'; SizeMB = 10.0; UsedMB = 10.0; CanGrow = $false; LimitMB = 0.0; Volume = 'D:\'; VolumeFreeMB = 500000.0 }))[0].Key
    Assert-That ("AlertSent.$kLong".Length -eq 128 -and $kLong -ne (Get-AlertKey "FileFull.$('f' * 127)g") -and (Get-AlertKey 'FileFull.x') -eq 'FileFull.x') 'the row that keeps when an alert was sent fits a setting''s name, for a file name of 128 characters too'
    # Two steps failed: each is a condition of its own, so one that begins to fail while the other goes on is sent.
    $both = Get-AlertCondition -RunFailed $true -Failures @([pscustomobject]@{ Step = 'Load'; Detail = 'a' }, [pscustomobject]@{ Step = 'Purge'; Detail = 'b' }) -Setting $set -NowUtc $now
    $dueBoth = Select-AlertDue -Condition $both -Sent @{ 'RunFailed.Load' = $now.AddHours(-2) } -NowUtc $now -RepeatHours 24
    Assert-That ((@($both | ForEach-Object Key) -join ',') -eq 'RunFailed.Load,RunFailed.Purge' -and (@($dueBoth | ForEach-Object Key) -join ',') -eq 'RunFailed.Purge') 'the load was reported 2 h ago and the purge fails now too: the purge is sent'
    $unknownDisk = Get-AlertCondition -RunFailed $false -Files @([pscustomobject]@{ Name = 'f'; Kind = 'ROWS'; SizeMB = 10.0; UsedMB = 9.9; CanGrow = $true; LimitMB = 0.0; Volume = ''; VolumeFreeMB = -1.0 }) -Setting $set -NowUtc $now
    Assert-That ($unknownDisk.Count -eq 0) 'free space that could not be read is not taken for none'
    $zero = ConvertTo-AlertSetting -Rows @{ AlertWebhookUrl = 'https://hooks.contoso.com/x'; AlertBehindHours = '0'; AlertFileFullPercent = '0'; AlertDiskFreeGB = '0' }
    Assert-That ((Get-AlertCondition -RunFailed $false -Sources $sources -Files $files -Setting $zero -NowUtc $now).Count -eq 0) 'each check is turned off by setting it to 0'

    $due = Select-AlertDue -Condition $c -Sent @{ 'RunFailed.Load' = $now.AddHours(-2); 'Behind.SharePoint' = $now.AddHours(-25) } -NowUtc $now -RepeatHours 24
    Assert-That ((@($due | ForEach-Object Key) -join ',') -eq 'Behind.SharePoint,FileFull.AuditSearch_data,DiskShort.L:\') 'sent 2 h ago: not again; sent 25 h ago, or never: sent now'
    Assert-That ((Select-AlertDue -Condition $c -Sent @{ 'RunFailed.Load' = $now.AddMinutes(-1) } -NowUtc $now -RepeatHours 0).Count -eq 4) 'AlertRepeatHours 0 sends every time'
    Assert-That ((Select-AlertDue -Condition $c -Sent @{ 'RunFailed.Load' = $now.AddDays(400) } -NowUtc $now -RepeatHours 24).Count -eq 4) 'a time of sending that is still to come (the clock was set back) does not silence the alert until then'

    # What leaves the server: the error without ids, thumbprints, addresses, accounts, paths and a record's values.
    $raw = @(
        "Certificate with thumbprint '0123456789ABCDEF0123456789ABCDEF01234567' was not found."
        "AADSTS700016: Application with identifier '00000000-0000-0000-0000-00000000000a' was not found in the directory 'contoso.onmicrosoft.com'."
        "Login failed for user 'CONTOSO\svc-auditsearch$'. Login failed for user 'sa'."
        'The account CONTOSO\svc-auditsearch$ has no right to C:\Program Files\Audit Search\logs\load 1.log, or to \\fs01\share one\x.txt'
        "String or binary data would be truncated in table 'AuditSearch.audit.AuditRecord', column 'ItemName'. Truncated value: 'Ann's budget 2027.xlsx'."
        'Cannot insert duplicate key in object audit.X. The duplicate key value is (SharePoint, ann@contoso.com).'
        "Conversion failed when converting the nvarchar value 'Fabrikam plan' to data type int."
        'ann.o''brien_ext#EXT#@contoso.onmicrosoft.com called https://graph.microsoft.com/beta/security/x?key=abc123 from 10.0.0.5')
    $hidden = Hide-AlertDetail ($raw -join "`n")
    $left = @('0123456789', '00000000-', 'contoso', 'CONTOSO', 'svc-auditsearch', "'sa'", 'Program Files', 'Audit Search\', 'load 1', 'fs01', 'share one', 'budget', 'ann@', 'ann.o', 'Fabrikam', 'brien', 'abc123', '10.0.0.5' | Where-Object { $hidden -cmatch [regex]::Escape($_) })
    Assert-That ($left.Count -eq 0) "an error loses its ids, thumbprint, tenant, accounts, paths, addresses and quoted values ($(if ($left) { 'left: ' + ($left -join ', ') } else { 'none left' }))"
    Assert-That ($hidden -match "Certificate with thumbprint '\(id\)' was not found" -and $hidden -match 'AADSTS700016: Application with identifier' -and $hidden -match "column 'ItemName'\. Truncated value: \(value\)" -and $hidden -match 'https://graph\.microsoft\.com/beta/security/x') 'and keeps the words that say what went wrong'
    $keep = 'TenantId, ClientId and CertificateThumbprint are not set. Run tools\Install-AuditSearchJobServer.ps1. SharePoint: 3 window(s) of load 42 failed after retries, 1,234,567 records, 2026-12-16 14:00Z, HTTP 503.'
    Assert-That ((Hide-AlertDetail $keep) -eq $keep) 'a text with none of these is sent as it is'
    $failed = (Get-AlertCondition -RunFailed $true -FailedStep 'Load' -FailedDetail (('x' * 1490) + ' 00000000-0000-0000-0000-00000000000a') -Setting $set -NowUtc $now)[0]
    Assert-That ($failed.Text -notmatch '0000' -and $failed.Whole -match '0000' -and $failed.Text.Length -lt 1600) 'it is masked before it is cut, so no half of an id is left; the text for the log has it whole'

    # Why a load failed, from its log: the reason, not the table of sources the log ends with.
    $loadLog = Join-Path $work 'load.log'
    $stamp = '2026-12-16 14:00:00Z'
    $why = 'These sources did not load: SharePoint, PowerBI. Run the same command again; it resumes.'
    Set-Content -LiteralPath $loadLog -Value (@("$stamp [INFO ] start", "$stamp [ERROR] window 7: giving up after 4 submissions (audit search failed: tenant busy). Re-run to retry it.", "$stamp [ERROR] SharePoint: the certificate was not found, says the store", "$stamp [INFO ] next") +
        @(1..40 | ForEach-Object { "$stamp [INFO ] Source$_ : on, never loaded" }) + @("$stamp [ERROR] $why", 'SharePoint, PowerBI: the certificate was not found, says the store'))
    $d = Get-LoadFailure $loadLog
    Assert-That ($d.StartsWith($why + "`nSharePoint, PowerBI: the certificate was not found") -and $d -match 'Before it:\nwindow 7: giving up' -and $d -notmatch 'never loaded' -and @([regex]::Matches($d, 'says the store')).Count -eq 1) 'the reason comes first whatever the number of sources, then an earlier error that adds to it, nothing twice'
    Set-Content -LiteralPath $loadLog -Value @("$stamp [INFO ] a", "$stamp [INFO ] last words")
    Assert-That ((Get-LoadFailure $loadLog) -match 'last words' -and $null -eq (Get-LoadFailure (Join-Path $work 'none.log'))) 'a log with no error gives its last lines; no log, nothing'

    $text = Format-AlertText -Condition $c -Server 'sql01' -DatabaseName 'PurviewAuditSearch' -RunId 42
    Assert-That ($text -match '^Purview Audit Search: PurviewAuditSearch on sql01, run 42' -and $text -match 'SharePoint is behind') 'the text starts with where, then a paragraph for each condition'
    $body = ConvertTo-AlertWebhookBody -Text "line 1`n`"quoted`"" | ConvertFrom-Json
    Assert-That ($body.text -eq "line 1`n`"quoted`"" -and @($body.PSObject.Properties).Count -eq 1) 'the webhook body is JSON with the one field, text'
    $card = ConvertTo-AlertWebhookBody -Text 'hello' -Format card | ConvertFrom-Json
    Assert-That ($card.type -eq 'message' -and $card.attachments[0].contentType -eq 'application/vnd.microsoft.card.adaptive' -and $card.attachments[0].content.body[0].text -eq 'hello') 'AlertWebhookFormat card: the same text as an Adaptive Card in a message'

    # The run itself, its database played by stand-ins: when it alerts, and that the lock is let go before it does.
    $runCase = {
        param([int] $LockResult, [string] $FailsAt)
        $did = [System.Collections.Generic.List[string]]::new()
        function Write-Log { param($Message, $Level) }
        function Get-RunLockHolder { 'It is held by session 51.' }
        function Open-RunLock {
            $c = [pscustomobject]@{ ConnectionString = '' }; $seen = $did
            $c | Add-Member -MemberType ScriptMethod -Name CreateCommand -Value { $k = [pscustomobject]@{ CommandText = ''; CommandTimeout = 0 }; $k | Add-Member -MemberType ScriptMethod -Name ExecuteScalar -Value { 1 }; $k }
            $c | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $seen.Add('lock released') }.GetNewClosure()
            [pscustomobject]@{ Connection = $c; Result = $LockResult }
        }
        function Get-PipelineSetting { param($Name, $Given, $Default) if ($FailsAt -eq 'Settings') { return $null }; 'x' }
        function Invoke-PipelineSql { param($Sql, $Parameters, [switch] $Scalar, $TimeoutSeconds) if ($Sql -like '*OUTPUT INSERTED.RunId*') { return 42 } }
        function Invoke-PipelineStep {
            param($Name, $Body)
            $did.Add($Name)
            if ($FailsAt -split ',' -contains $Name) { $script:StepFailures.Add([pscustomobject]@{ Step = $Name; Detail = 'x' }); if (-not $script:FailedStep) { $script:FailedStep = $Name } }
        }
        function Invoke-PipelineAlert { param($RunFailed, $FailedStep, $FailedDetail, $Failures) $did.Add("alert $RunFailed $(@($Failures | ForEach-Object Step) -join '+')") }
        $script:RunId = 0; $script:FailedStep = $null; $script:FailedDetail = $null; $script:LockRefused = $false; $script:StepFailures.Clear()
        $code = Invoke-PipelineRun
        "$code | " + ($did -join ' > ')
    }
    $r = & $runCase -1 ''
    Assert-That ($r -eq '1 | lock released') "a run refused by the lock exits 1, does nothing and sends no alert: the run that holds it says how it went ($r)"
    $r = & $runCase 0 'Load,Purge'
    Assert-That ($r -eq '1 | Load > Purge > Access log > lock released > alert True Load+Purge') "a run with failed steps goes to its end, lets the lock go, and only then alerts, naming each ($r)"
    $r = & $runCase 0 ''
    Assert-That ($r -eq '0 | Load > Purge > Access log > lock released > alert False ') "a run that went well looks for standing conditions at its end too ($r)"
    $r = & $runCase 0 'Settings'
    Assert-That ($r -eq '1 | lock released > alert True Pipeline') "a run that failed outright alerts, after the lock is let go ($r)"
    Assert-That ((Get-Command Invoke-PipelineAlert).Definition -match '(?s)^\s*<#.*?#>\s*param\([^\r\n]*\)\s*try \{.*\}\s*catch \{.*return ,@\(\)\s*\}\s*$') 'everything the alert does is inside one try: it cannot fail the run'

    # -----------------------------------------------------------------------
    Write-Host "`nB. The webhook, against a listener on this machine" -ForegroundColor Cyan
    $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $tcp.Start(); $port = $tcp.LocalEndpoint.Port; $tcp.Stop()
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()
    try {
        $serve = {
            param($l, [int] $status)
            $ctx = $l.GetContext()
            $reader = [System.IO.StreamReader]::new($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
            $got = [pscustomobject]@{ Method = $ctx.Request.HttpMethod; Path = $ctx.Request.Url.AbsolutePath; ContentType = $ctx.Request.ContentType; Body = $reader.ReadToEnd() }
            $ctx.Response.StatusCode = $status
            $ctx.Response.Close()
            $got
        }
        $job = Start-ThreadJob -ScriptBlock $serve -ArgumentList $listener, 200
        Send-AlertWebhook -Url "http://localhost:$port/hook/abc" -Text $text
        $got = $job | Wait-Job -Timeout 30 | Receive-Job
        Remove-Job $job -Force
        $sentBody = $got.Body | ConvertFrom-Json
        Assert-That ($got.Method -eq 'POST' -and $got.Path -eq '/hook/abc' -and $got.ContentType -like 'application/json*') 'the alert is a POST of JSON to the address given'
        Assert-That ($sentBody.text -eq $text) 'and the listener received the text as it was written'

        $job = Start-ThreadJob -ScriptBlock $serve -ArgumentList $listener, 500
        $threw = $false
        try { Send-AlertWebhook -Url "http://localhost:$port/hook/abc" -Text 'x' } catch { $threw = $true }
        [void] ($job | Wait-Job -Timeout 30); Remove-Job $job -Force
        Assert-That $threw 'an address that answers 500 is a failed send, for the run to log and go on'
    }
    finally { $listener.Stop(); $listener.Close() }

    # Answers written by hand, byte by byte: what a listener that always finishes its answer cannot show.
    $raw = {
        param($server, [string] $say, [int] $holdSeconds, [int] $dripSeconds)
        $peer = $server.AcceptTcpClient()
        try {
            $s = $peer.GetStream(); $buf = [byte[]]::new(65536); [void] $s.Read($buf, 0, $buf.Length)
            if ($say) { $b = [System.Text.Encoding]::ASCII.GetBytes($say); $s.Write($b, 0, $b.Length); $s.Flush() }
            $end = [datetime]::UtcNow.AddSeconds($holdSeconds)
            while ([datetime]::UtcNow -lt $end) { Start-Sleep -Milliseconds 500; if ($dripSeconds) { try { $s.WriteByte(97); $s.Flush() } catch { break } } }
        }
        finally { $peer.Dispose() }
    }
    $ask = {
        param([string] $say, [int] $hold, [int] $drip, [scriptblock] $send)
        $server = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $server.Start()
        $job = Start-ThreadJob -ScriptBlock $raw -ArgumentList $server, $say, $hold, $drip
        $clock = [System.Diagnostics.Stopwatch]::StartNew(); $problem = ''
        try { & $send $server.LocalEndpoint.Port } catch { $problem = $_.Exception.Message }
        $took = $clock.Elapsed.TotalSeconds
        $server.Stop(); $job | Stop-Job -PassThru | Remove-Job -Force
        [pscustomobject]@{ Problem = $problem; Seconds = $took }
    }
    $post = { param($p) Send-AlertWebhook -Url "http://127.0.0.1:$p/hook" -Text 'x' -TimeoutSeconds 3 }
    $r = & $ask "HTTP/1.1 302 Found`r`nLocation: http://127.0.0.1:1/other`r`nContent-Length: 0`r`n`r`n" 1 0 $post
    Assert-That ($r.Problem -match '302') "a redirect is a failed send, and is not followed ($($r.Problem))"
    $r = & $ask '' 30 0 $post
    Assert-That ($r.Problem -match 'within 3 seconds' -and $r.Seconds -lt 15) ('a server that says nothing is given up at the limit ({0:N1} s for a limit of 3)' -f $r.Seconds)
    $r = & $ask "HTTP/1.1 200 OK`r`nContent-Length: 5000`r`n`r`nok" 30 0 $post
    Assert-That ($r.Problem -eq '' -and $r.Seconds -lt 15) ('one that takes the alert and never finishes its answer holds nobody: the alert was taken ({0:N1} s)' -f $r.Seconds)
    $r = & $ask "HTTP/1.1 200 OK`r`nX-Slow: " 30 1 $post
    Assert-That ($r.Problem -match 'within 3 seconds' -and $r.Seconds -lt 15) ('nor does one that sends a byte now and then and never ends its first lines ({0:N1} s)' -f $r.Seconds)
    $mailTo = { param([bool] $tls) { param($p) Send-AlertMail -Setting ([pscustomobject]@{ SmtpServer = '127.0.0.1'; SmtpPort = $p; SmtpFrom = 'auditsearch@contoso.com'; SmtpTo = @('ops@contoso.com'); SmtpTls = $tls; SmtpWindowsSignIn = $false }) -Subject 's' -Text 't' -TimeoutSeconds 3 }.GetNewClosure() }
    $r = & $ask '' 30 0 (& $mailTo $false)
    Assert-That ($r.Problem -ne '' -and $r.Seconds -lt 15) ('a mail server that says nothing is given up at the limit too ({0:N1} s: {1})' -f $r.Seconds, $r.Problem)
    $r = & $ask "220 mail.contoso.com ready`r`n250-mail.contoso.com`r`n250 STARTTLS`r`n220 go`r`n" 30 0 (& $mailTo $true)
    Assert-That ($r.Problem -ne '' -and $r.Seconds -lt 15) ('and one that stalls as the encryption begins ({0:N1} s)' -f $r.Seconds)

    $threw = $false
    try { Send-AlertWebhook -Url "http://localhost:$port/hook/abc" -Text 'x' -TimeoutSeconds 5 } catch { $threw = $true }
    Assert-That $threw 'so is an address nothing listens at'

    # -----------------------------------------------------------------------
    Write-Host "`nC. The sign-in check, on certificates made for this test" -ForegroundColor Cyan
    . (Join-Path $root 'tools' 'Test-AuditSearchSignIn.ps1') -SkipGraph
    function New-TestCertificate {
        <# A self-signed certificate in the account's own store, with or without its private key. Returns its thumbprint. #>
        param([datetime] $NotBefore, [datetime] $NotAfter, [switch] $PublicOnly)
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        try {
            $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=AuditSearch sign-in test (safe to delete)', $rsa,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $made = $req.CreateSelfSigned([System.DateTimeOffset] $NotBefore, [System.DateTimeOffset] $NotAfter)
            $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet
            $toStore = if ($PublicOnly) { [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($made.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)) }
                       else { [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($made.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx), '', $flags) }
            $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
            $store.Open('ReadWrite')
            try { $store.Add($toStore) } finally { $store.Close() }
            return $toStore.Thumbprint
        }
        finally { $rsa.Dispose() }
    }
    function Remove-TestCertificate {
        param([string[]] $Thumbprint)
        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
        $store.Open('ReadWrite')
        try {
            foreach ($t in $Thumbprint) {
                foreach ($found in @($store.Certificates.Find('FindByThumbprint', $t, $false))) {
                    # The key goes with the certificate: nothing of the test is left in the account's key store.
                    if ($found.HasPrivateKey) {
                        try {
                            $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($found)
                            if ($key -is [System.Security.Cryptography.RSACng]) { $key.Key.Delete() }
                        }
                        catch { Write-Verbose "The test key could not be deleted: $($_.Exception.Message)" }
                    }
                    $store.Remove($found)
                }
            }
        }
        finally { $store.Close() }
    }
    $today = [datetime]::UtcNow
    $made = [System.Collections.Generic.List[string]]::new()
    try {
        $good = New-TestCertificate -NotBefore $today.AddDays(-1) -NotAfter $today.AddDays(400); $made.Add($good)
        $soon = New-TestCertificate -NotBefore $today.AddDays(-300) -NotAfter $today.AddDays(10); $made.Add($soon)
        $expired = New-TestCertificate -NotBefore $today.AddDays(-400) -NotAfter $today.AddDays(-2); $made.Add($expired)
        $noKey = New-TestCertificate -NotBefore $today.AddDays(-1) -NotAfter $today.AddDays(400) -PublicOnly; $made.Add($noKey)

        $check = { param($thumb) $script:Checks.Clear(); $ok = Test-SignInCertificate -Thumbprint $thumb 6>$null; [pscustomobject]@{ Ok = $ok; Checks = @($script:Checks) } }
        $r = & $check $good
        Assert-That ($r.Ok -and @($r.Checks | Where-Object Result -ne 'OK').Count -eq 0 -and $r.Checks.Count -eq 3) 'a certificate with its key, valid for a year: found, key usable, dates good'
        $r = & $check $soon
        Assert-That ($r.Ok -and ($r.Checks | Where-Object Check -eq 'Dates').Result -eq 'WARN' -and ($r.Checks | Where-Object Check -eq 'Dates').Detail -match 'expires in (9|10) day') '10 days left: a warning, and the sign-in is still tried'
        $r = & $check $expired
        Assert-That (-not $r.Ok -and ($r.Checks | Where-Object Check -eq 'Dates').Result -eq 'FAIL') 'expired: fails at the dates'
        $r = & $check $noKey
        Assert-That (-not $r.Ok -and ($r.Checks | Where-Object Check -eq 'Private key').Result -eq 'FAIL' -and @($r.Checks | Where-Object Check -eq 'Dates').Count -eq 0) 'the certificate without its private key: fails there and goes no further'
        $r = & $check ('0' * 40)
        Assert-That (-not $r.Ok -and $r.Checks[0].Check -eq 'Certificate' -and $r.Checks[0].Result -eq 'FAIL') 'a thumbprint that is in no store: fails at the first check'
        $r = & $check ($good.ToLowerInvariant() -replace '(..)', '$1 ')
        Assert-That $r.Ok 'a thumbprint pasted in lower case with spaces is still found'

        # The sign-in's own commands are stood in for: what they are given is what is looked at, and nothing is called.
        $spaced = [char] 0x200E + ($good.ToLowerInvariant() -replace '(..)', '$1 ')
        $signIn = Join-Path $work 'signin.ps1'
        Set-Content -LiteralPath $signIn -Encoding utf8BOM -Value (@'
param($Tool, $Thumb)
function Connect-MgGraph { param($ClientId, $TenantId, $CertificateThumbprint, [switch] $NoWelcome) Write-Host "GIVEN<$CertificateThumbprint>" }
function Get-MgContext { [pscustomobject]@{ TenantId = 'contoso'; Scopes = @('AuditLogsQuery.Read.All') } }
function Invoke-MgGraphRequest { param($Method, $Uri, $OutputType, [switch] $SkipHttpErrorCheck) [System.Net.Http.HttpResponseMessage]::new(200) }
function Disconnect-MgGraph { param($ErrorAction) }
& $Tool -TenantId contoso.onmicrosoft.com -ClientId 00000000-0000-0000-0000-000000000000 -CertificateThumbprint $Thumb
'@)
        $out = & $pwsh -NoProfile -File $signIn -Tool (Join-Path $root 'tools' 'Test-AuditSearchSignIn.ps1') -Thumb $spaced 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 0 -and $out -match "GIVEN<$good>" -and $out -match 'A scheduled load can sign in') 'and the sign-in itself is given it without the spaces and the invisible mark in front'
        $out = & $pwsh -NoProfile -File (Join-Path $root 'tools' 'Test-AuditSearchSignIn.ps1') -CertificateThumbprint '-- --' -SkipGraph 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 1 -and $out -match "is not a certificate's thumbprint") 'a thumbprint with no letter or digit of one is said to be none'

        $tool = Join-Path $root 'tools' 'Test-AuditSearchSignIn.ps1'
        $out = & $pwsh -NoProfile -File $tool -CertificateThumbprint $good -SkipGraph 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 0 -and $out -match 'The certificate is usable') 'the tool itself exits 0 for the good certificate'
        $out = & $pwsh -NoProfile -File $tool -CertificateThumbprint $expired -SkipGraph 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'FAIL\s+Dates') 'and 1 for the expired one, naming the check'
        $out = & $pwsh -NoProfile -File $tool -CertificateThumbprint $good 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'TenantId and ClientId are needed') 'without a tenant and an app it says what is missing, and calls nothing'
    }
    finally {
        Remove-TestCertificate -Thumbprint $made.ToArray()
        $left = @(Get-ChildItem Cert:\CurrentUser\My | Where-Object { $made -contains $_.Thumbprint }).Count
        Assert-That ($left -eq 0) 'the test certificates are gone from the store'
    }

    # -----------------------------------------------------------------------
    Write-Host "`nD. The job server's upgrade, between two folders" -ForegroundColor Cyan
    $update = Join-Path $root 'tools' 'Update-AuditSearchJobServer.ps1'
    $installed = Join-Path $work 'installed'
    [void] (New-Item -ItemType Directory -Path (Join-Path $installed 'tools'), (Join-Path $installed 'sql'), (Join-Path $installed 'logs'))
    Set-Content -LiteralPath (Join-Path $installed 'Invoke-AuditSearchLoad.ps1') -Value '# the old load'
    Set-Content -LiteralPath (Join-Path $installed 'tools' 'RunLock.ps1') -Value '# the old lock tool'
    Copy-Item -LiteralPath (Join-Path $root 'AuditSearchEngine.cs') -Destination $installed
    Set-Content -LiteralPath (Join-Path $installed 'production.settings.psd1') -Value "@{ Note = 'the server''s own settings' }"
    Set-Content -LiteralPath (Join-Path $installed 'logs' 'AuditSearchPipeline_20260101_000000.log') -Value 'a log'
    Set-Content -LiteralPath (Join-Path $installed 'my-notes.txt') -Value 'something of the administrator''s'
    $before = Get-ChildItem -LiteralPath $installed -Recurse -File | ForEach-Object { '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName).Hash }

    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -ne 0 -and $out -match 'Which database to check for a run in progress is not known') 'with no database to ask and no -SkipRunCheck it refuses: it will not guess that no run is going'
    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed -SkipRunCheck -WhatIf 2>&1 | Out-String
    $after = Get-ChildItem -LiteralPath $installed -Recurse -File | ForEach-Object { '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName).Hash }
    Assert-That ($LASTEXITCODE -eq 0 -and -not (Compare-Object $before $after) -and $out -match 'changed\s+Invoke-AuditSearchLoad\.ps1' -and $out -match 'new\s+Invoke-AuditSearchPipeline\.ps1' -and $out -match 'same\s+AuditSearchEngine\.cs' -and $out -match 'Nothing was changed') '-WhatIf lists each file as new, changed or the same, and changes nothing'

    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed -SkipRunCheck 2>&1 | Out-String
    $same = { param($rel) (Get-FileHash -LiteralPath (Join-Path $root $rel)).Hash -eq (Get-FileHash -LiteralPath (Join-Path $installed $rel)).Hash }
    Assert-That ($LASTEXITCODE -eq 0 -and (& $same 'Invoke-AuditSearchLoad.ps1') -and (& $same 'Invoke-AuditSearchPipeline.ps1') -and (& $same 'Start-AuditSearch.ps1') -and (& $same 'Import-AuditSearchEngine.ps1') -and (& $same 'tools\RunLock.ps1') -and (& $same 'sql\Create-AuditSearchSchema.sql') -and (& $same 'tools\measure\Check-LoadPace.sql')) 'the load scripts, the engine, the sql folder and the tools are the release''s'
    $backupRoot = @(Get-ChildItem -LiteralPath (Join-Path $installed 'backup') -Directory)
    Assert-That ($backupRoot.Count -eq 1 -and (Get-Content -LiteralPath (Join-Path $backupRoot[0].FullName 'Invoke-AuditSearchLoad.ps1') -Raw) -match 'the old load' -and (Get-Content -LiteralPath (Join-Path $backupRoot[0].FullName 'tools' 'RunLock.ps1') -Raw) -match 'the old lock tool') 'each replaced file is in a dated backup folder as it was'
    Assert-That (@(Get-ChildItem -LiteralPath $backupRoot[0].FullName -Recurse -File).Count -eq 2) 'only the replaced files are backed up: not the new ones, not the ones that were the same'
    Assert-That ((Get-Content -LiteralPath (Join-Path $installed 'production.settings.psd1') -Raw) -match 'own settings' -and (Test-Path -LiteralPath (Join-Path $installed 'my-notes.txt')) -and (Test-Path -LiteralPath (Join-Path $installed 'logs' 'AuditSearchPipeline_20260101_000000.log'))) 'the settings file, the logs and a file of the administrator''s are as they were'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $installed 'tools' 'dev')) -and -not (Test-Path -LiteralPath (Join-Path $installed 'tests')) -and -not (Test-Path -LiteralPath (Join-Path $installed 'web'))) 'the developer tools, the tests and the site are not copied to a job server'
    Assert-That ($out -match 'file\(s\) replaced' -and $out -match 'The replaced files are in') 'it says what it did and where the old files are'

    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $installed -SkipRunCheck 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 0 -and $out -match 'Nothing to do' -and @(Get-ChildItem -LiteralPath (Join-Path $installed 'backup') -Directory).Count -eq 1) 'run again, it finds nothing to do and makes no second backup'

    $notRelease = Join-Path $work 'not-a-release'
    [void] (New-Item -ItemType Directory -Path $notRelease)
    Set-Content -LiteralPath (Join-Path $notRelease 'Invoke-AuditSearchLoad.ps1') -Value '# alone'
    $out = & $pwsh -NoProfile -File $update -Source $notRelease -Destination $installed -SkipRunCheck 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -ne 0 -and $out -match 'is not a release folder') 'a folder that lacks the engine or the tools is refused as a release'
    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $root -SkipRunCheck 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -ne 0 -and $out -match 'the same folder') 'and so is upgrading a folder from itself'
    $out = & $pwsh -NoProfile -File $update -Source $root -Destination $notRelease.Replace('not-a-release', 'nowhere') -SkipRunCheck 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -ne 0 -and $out -match 'was not found') 'and an installed folder that is not there'

    # Two small releases, and an installed copy of the first for each case. The tool runs in a process of its own,
    # after a line or two that stand in for a command: the failure is made there, and no scheduled task is read.
    $startScripts = 'Invoke-AuditSearchLoad.ps1', 'Install-AuditSearch.ps1', 'Invoke-AuditSearchPipeline.ps1'
    function New-TestRelease {
        param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $Version, [string[]] $Without = @())
        $files = $startScripts + 'Import-AuditSearchEngine.ps1', 'AuditSearchEngine.cs', 'tools\RunLock.ps1', 'tools\New-Tool.ps1', 'sql\Create-AuditSearchSchema.sql', 'sql\Create-AuditSearchLoadProcedure.sql'
        foreach ($rel in $files | Where-Object { $Without -notcontains $_ }) {
            $to = Join-Path $Folder $rel
            [void] (New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force)
            Set-Content -LiteralPath $to -Value "# $rel of $Version"
        }
        Set-Content -LiteralPath (Join-Path $Folder 'CHANGELOG.md') -Value "# Changelog", '', "## $Version - 2026-12-29"
    }
    function Get-FolderState {
        <# Each file of a folder with its content's hash, but for the backups. #>
        param([Parameter(Mandatory)][string] $Folder)
        (Get-ChildItem -LiteralPath $Folder -Recurse -File | Where-Object { $_.FullName -notlike "$Folder\backup\*" } | Sort-Object FullName |
            ForEach-Object { '{0}|{1}' -f [System.IO.Path]::GetRelativePath($Folder, $_.FullName), (Get-FileHash -LiteralPath $_.FullName).Hash }) -join "`n"
    }
    function Invoke-UpdateTool {
        <# Runs the tool in its own process after $Before. Returns its exit code and its text, on one line without color. #>
        param([Parameter(Mandatory)][string] $To, [string] $From = $release, [string] $Before = '', [string] $With = '-SkipRunCheck')
        $file = Join-Path $work ('run_' + [guid]::NewGuid().ToString('N') + '.ps1')
        Set-Content -LiteralPath $file -Encoding utf8 -Value ("function Get-ScheduledTask { param(`$ErrorAction) @() }`n$Before`ntry { & '$update' -Source '$From' -Destination '$To' $With; exit 0 } catch { Write-Host `$_.Exception.Message; exit 1 }")
        $text = & $pwsh -NoProfile -File $file 2>&1 | Out-String -Width 4000
        [pscustomobject]@{ Exit = $LASTEXITCODE; Text = ($text -replace '\x1b\[[0-9;]*m', '' -replace '\s+', ' ') }
    }
    $release = Join-Path $work 'rel-new'; New-TestRelease -Folder $release -Version '1.2.0'
    $oldRelease = Join-Path $work 'rel-old'; New-TestRelease -Folder $oldRelease -Version '1.1.19' -Without 'tools\New-Tool.ps1'
    $newState = Get-FolderState $release; $oldState = Get-FolderState $oldRelease
    $newInstall = { param($name) $f = Join-Path $work $name; Copy-Item -LiteralPath $oldRelease -Destination $f -Recurse; $f }
    $noteName = 'UPGRADE-NOT-FINISHED.txt'

    # A file held open, for real: the merge's own, then the last one copied.
    foreach ($held in 'sql\Create-AuditSearchLoadProcedure.sql', 'Invoke-AuditSearchPipeline.ps1', 'tools\RunLock.ps1') {
        $at = & $newInstall ('held-' + (Split-Path -Leaf $held))
        $hold = [System.IO.File]::Open((Join-Path $at $held), 'Open', 'Read', 'Read')
        try { $r = Invoke-UpdateTool -To $at } finally { $hold.Dispose() }
        Assert-That ($r.Exit -eq 1 -and (Get-FolderState $at) -eq $oldState) "with $held held open the upgrade fails and the folder is the old release again, file for file, with nothing added"
        Assert-That ($r.Text -match "failed at $([regex]::Escape($held))" -and $r.Text -match 'holds the old release \(1\.1\.19\), whole' -and $r.Text -match 'leave the scheduled task disabled until this upgrade succeeds') 'and it names the file, says the old release is back whole, and that a run of it puts the old merge back'
    }
    $r = Invoke-UpdateTool -To $at
    Assert-That ($r.Exit -eq 0 -and (Get-FolderState $at) -eq $newState) 'run again with the file free, it upgrades'

    # The backup fails: nothing is changed.
    $at = & $newInstall 'backup-fails'
    $r = Invoke-UpdateTool -To $at -Before "function Copy-Item { param(`$LiteralPath, `$Destination, [switch] `$Force) if (`$Destination -like '*RunLock.ps1') { throw 'no room on the disk' }; Microsoft.PowerShell.Management\Copy-Item -LiteralPath `$LiteralPath -Destination `$Destination -Force }"
    Assert-That ($r.Exit -eq 1 -and (Get-FolderState $at) -eq $oldState -and $r.Text -match 'The backup of the installed files failed' -and $r.Text -match 'No installed file was changed') 'a backup that fails stops the upgrade before any installed file is changed, and says so'

    # What is in the folder at each copy: the backup is whole before the first change, and no script that starts a run is there.
    $at = & $newInstall 'order'; $trace = Join-Path $work 'order.txt'
    $r = Invoke-UpdateTool -To $at -Before @"
function Copy-Item { param(`$LiteralPath, `$Destination, [switch] `$Force)
    if (`$Destination -notlike '*\backup\*') {
        `$there = @('Invoke-AuditSearchLoad.ps1', 'Install-AuditSearch.ps1', 'Invoke-AuditSearchPipeline.ps1' | Where-Object { Test-Path "$at\`$_" })
        Add-Content '$trace' ('{0}|{1}|{2}' -f `$Destination.Substring($($at.Length + 1)), (`$there -join ','), @(Get-ChildItem '$at\backup' -Recurse -File).Count)
    }
    Microsoft.PowerShell.Management\Copy-Item -LiteralPath `$LiteralPath -Destination `$Destination -Force }
"@
    $steps = @(Get-Content -LiteralPath $trace | ForEach-Object { $f = $_ -split '\|'; [pscustomobject]@{ File = $f[0]; There = $f[1]; Backup = [int] $f[2] } })
    $others = @($steps | Where-Object { $startScripts -notcontains $_.File })
    Assert-That ($r.Exit -eq 0 -and $steps.Count -eq 10 -and @($steps | Where-Object Backup -ne 9).Count -eq 0) 'all nine old files are in the backup before the first one is replaced'
    Assert-That (@($others | Where-Object There).Count -eq 0 -and $others[0].File -like 'sql\*' -and $others[1].File -like 'sql\*' -and (($steps | Select-Object -Last 3 | ForEach-Object File) -join ',') -eq ($startScripts -join ',')) 'the sql files go first, and the scripts that start a run are out of the folder until every other file is copied'

    # The process ends in the middle of the copy, as in a power cut: nothing is put back, and nothing can start.
    $at = & $newInstall 'cut'
    $r = Invoke-UpdateTool -To $at -Before "function Copy-Item { param(`$LiteralPath, `$Destination, [switch] `$Force) if (`$Destination -like '$at\AuditSearchEngine.cs') { [Environment]::Exit(9) }; Microsoft.PowerShell.Management\Copy-Item -LiteralPath `$LiteralPath -Destination `$Destination -Force }"
    $noteText = if (Test-Path -LiteralPath (Join-Path $at $noteName)) { Get-Content -LiteralPath (Join-Path $at $noteName) -Raw } else { '' }
    Assert-That ($r.Exit -eq 9 -and @($startScripts | Where-Object { Test-Path -LiteralPath (Join-Path $at $_) }).Count -eq 0) 'the process killed part-way: the scripts that start a run are not in the folder, so the next run cannot start on two releases'
    Assert-That ($noteText -match 'has not finished' -and $noteText -match 'Copy-Item -Path' -and $noteText -match 'Update-AuditSearchJobServer\.ps1 again') 'a note in the folder says what happened and what to do'
    $firstBackup = (Get-ChildItem -LiteralPath (Join-Path $at 'backup') -Directory).FullName
    $back = Join-Path $work 'cut-back'; Copy-Item -LiteralPath $at -Destination $back -Recurse

    # A second try that fails as well leaves it as it was, still unable to start a run.
    $stopped = Get-FolderState $at
    $hold = [System.IO.File]::Open((Join-Path $at 'tools\RunLock.ps1'), 'Open', 'Read', 'Read')
    try { $r = Invoke-UpdateTool -To $at } finally { $hold.Dispose() }
    Assert-That ($r.Exit -eq 1 -and (Get-FolderState $at) -eq $stopped -and $r.Text -match 'as it was before this run: part-way from the earlier upgrade' -and $r.Text.Contains($firstBackup)) 'a second try that fails puts back what it changed, and says the folder is still part-way and where the first backup is'
    $r = Invoke-UpdateTool -To $at
    Assert-That ($r.Exit -eq 0 -and (Get-FolderState $at) -eq $newState -and $r.Text.Contains($firstBackup)) 'the next one finishes the upgrade, removes the note, and names the first backup'
    # The other way out: the commands the note gives.
    $commands = ($noteText -split "`r?`n" | Where-Object { $_ -match '^\s+(Copy-Item|Remove-Item) ' }) -join "`n"
    & ([scriptblock]::Create($commands.Replace($at, $back)))
    Remove-Item -LiteralPath (Join-Path $back 'tools\New-Tool.ps1') -ErrorAction SilentlyContinue
    Assert-That ((Get-FolderState $back) -eq $oldState) 'the commands in the note bring the old release back whole'

    # Putting back fails too.
    $at = & $newInstall 'stuck'
    $r = Invoke-UpdateTool -To $at -Before "function Copy-Item { param(`$LiteralPath, `$Destination, [switch] `$Force) if (`$Destination -like '$at\AuditSearchEngine.cs' -or (`$LiteralPath -like '*\backup\*' -and `$Destination -like '*LoadProcedure.sql')) { throw 'the disk is gone' }; Microsoft.PowerShell.Management\Copy-Item -LiteralPath `$LiteralPath -Destination `$Destination -Force }"
    Assert-That ($r.Exit -eq 1 -and $r.Text -match 'HOLDS FILES OF TWO RELEASES' -and $r.Text -match 'Not put back: sql\\Create-AuditSearchLoadProcedure\.sql \(the disk is gone\)' -and $r.Text -match 'What to do: 1\.' -and $r.Text -match 'Copy-Item -Path') 'when putting back fails too it says so, names the file, and gives the steps'
    Assert-That (@($startScripts | Where-Object { Test-Path -LiteralPath (Join-Path $at $_) }).Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $at $noteName)) -and $r.Text -match 'no run can start from it') 'and the scripts that start a run stay out of the folder'

    # Ctrl+C in the middle of the copy: the same as a failure.
    $at = & $newInstall 'stopped'; $reached = Join-Path $work 'reached.txt'
    $shell = [powershell]::Create()
    try {
        [void] $shell.AddScript("function Copy-Item { param(`$LiteralPath, `$Destination, [switch] `$Force) if (`$Destination -like '$at\AuditSearchEngine.cs' -and `$LiteralPath -like '$release\*') { Set-Content '$reached' 'x'; Start-Sleep -Seconds 60 }; Microsoft.PowerShell.Management\Copy-Item -LiteralPath `$LiteralPath -Destination `$Destination -Force }; & '$update' -Source '$release' -Destination '$at' -SkipRunCheck")
        [void] $shell.BeginInvoke()
        for ($i = 0; $i -lt 300 -and -not (Test-Path -LiteralPath $reached); $i++) { Start-Sleep -Milliseconds 100 }
        $midway = Get-FolderState $at
        $shell.Stop()
    }
    finally { $shell.Dispose() }
    Assert-That ($midway -ne $oldState -and (Get-FolderState $at) -eq $oldState) 'stopped with Ctrl+C during the copy, it puts the old files back'

    # Older over newer.
    $at = Join-Path $work 'newer'; Copy-Item -LiteralPath $release -Destination $at -Recurse
    $r = Invoke-UpdateTool -To $at -From $oldRelease
    Assert-That ($r.Exit -eq 1 -and (Get-FolderState $at) -eq $newState -and $r.Text -match 'is 1\.1\.19, older than 1\.2\.0' -and $r.Text -match '-AllowOlder') 'an older release is not copied over a newer one'
    $r = Invoke-UpdateTool -To $at -From $oldRelease -With '-SkipRunCheck -AllowOlder'
    Assert-That ($r.Exit -eq 0 -and (Get-Content -LiteralPath (Join-Path $at 'Invoke-AuditSearchLoad.ps1') -Raw) -match '1\.1\.19' -and $r.Text -match 'Going back from 1\.2\.0 to 1\.1\.19') 'unless -AllowOlder says so, with a warning'

    # The same -BackupFolder twice.
    $at = & $newInstall 'twice'; $keep = Join-Path $work 'my-backups'
    $r1 = Invoke-UpdateTool -To $at -With "-SkipRunCheck -BackupFolder '$keep'"
    $r2 = Invoke-UpdateTool -To $at -From $oldRelease -With "-SkipRunCheck -AllowOlder -BackupFolder '$keep'"
    $kept = @(Get-ChildItem -LiteralPath $keep -Directory | Sort-Object Name | ForEach-Object { Get-Content -LiteralPath (Join-Path $_.FullName 'sql\Create-AuditSearchLoadProcedure.sql') })
    Assert-That ($r1.Exit -eq 0 -and $r2.Exit -eq 0 -and $kept.Count -eq 2 -and $kept[0] -match '1\.1\.19' -and $kept[1] -match '1\.2\.0') 'the same -BackupFolder used twice keeps both backups, each in its own dated folder'

    # Which database: the parameters, the settings file and the scheduled task. The task is one made up here.
    . $update -Source $release -Destination $oldRelease
    $a = ConvertFrom-TaskAction -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\Audit Search\Invoke-AuditSearchPipeline.ps1" -SqlServer "sql01" -Database "PurviewAuditSearch" -TrustServerCertificate'
    Assert-That ($a.Script -eq 'C:\Audit Search\Invoke-AuditSearchPipeline.ps1' -and $a.SqlServer -eq 'sql01' -and $a.Database -eq 'PurviewAuditSearch' -and $a.Trust) 'a task''s arguments as the job server''s installer writes them are read'
    $a = ConvertFrom-TaskAction -Argument "-Command `"& '.\Invoke-AuditSearchPipeline.ps1' -Database:Audit -SqlServer 'sql01\two' -TenantId x`"" -WorkingDirectory 'C:\AuditSearch'
    Assert-That ($a.Script -eq 'C:\AuditSearch\.\Invoke-AuditSearchPipeline.ps1' -and $a.SqlServer -eq 'sql01\two' -and $a.Database -eq 'Audit' -and -not $a.Trust) 'so are ones written by hand: a relative path, single quotes, another order'
    Assert-That ($null -eq (ConvertFrom-TaskAction -Argument '-File C:\Other\Backup.ps1 -SqlServer sql01 -Database x') -and $null -eq (ConvertFrom-TaskAction -Argument $null)) 'a task that runs something else is not one of them'

    $at = & $newInstall 'names'
    $task = { param($folder, $server, $db) "function Get-ScheduledTask { param(`$ErrorAction) [pscustomobject]@{ TaskName = 'Audit load'; Actions = @([pscustomobject]@{ Execute = 'pwsh.exe'; Arguments = '-File `"$folder\Invoke-AuditSearchPipeline.ps1`" -SqlServer `"$server`" -Database `"$db`"'; WorkingDirectory = '' }) } }" }
    Set-Content -LiteralPath (Join-Path $at 'production.settings.psd1') -Value "@{ SqlServer = 'sql01'; Database = 'AuditSearchTest' }"
    $r = Invoke-UpdateTool -To $at -With '-SqlServer sql01 -Database PurviewAuditSearch'
    Assert-That ($r.Exit -eq 1 -and $r.Text -match 'is not clear' -and $r.Text -match 'the parameters: PurviewAuditSearch on sql01' -and $r.Text -match 'production\.settings\.psd1: AuditSearchTest on sql01' -and $r.Text -notmatch 'No run is in progress') 'parameters and a settings file that name two databases: refused, with both named'
    $r = Invoke-UpdateTool -To $at -With '' -Before (& $task $at 'sql01' 'PurviewAuditSearch')
    Assert-That ($r.Exit -eq 1 -and $r.Text -match "the scheduled task 'Audit load': PurviewAuditSearch on sql01" -and $r.Text -match 'production\.settings\.psd1: AuditSearchTest') 'so is a settings file left at a test database while the scheduled task uses another'
    $r = Invoke-UpdateTool -To $at -With '' -Before (& $task $at '127.0.0.1,1' 'AuditSearchTest')
    Assert-That ($r.Exit -eq 1 -and $r.Text -match 'Whether the servers are the same one could not be asked') 'two spellings of a server that cannot be asked are not taken for one'
    Remove-Item -LiteralPath (Join-Path $at 'production.settings.psd1')
    $r = Invoke-UpdateTool -To $at -With '-WhatIf' -Before (& $task $at '127.0.0.1,1' 'Audit')
    Assert-That ($r.Exit -eq 1 -and $r.Text -match 'Audit on 127\.0\.0\.1,1 could not be opened') 'with no parameters and no settings file, the database is the scheduled task''s'
    $r = Invoke-UpdateTool -To $at -With '-SqlServer "127.0.0.1,1" -Database Audit' -Before (& $task 'C:\Elsewhere' 'sql09' 'Other')
    Assert-That ($r.Text -match 'No scheduled task that runs' -and $r.Text -match 'Audit on 127\.0\.0\.1,1 could not be opened') 'a task that runs another folder is not compared, and that none was found is a warning'
    $r = Invoke-UpdateTool -To $at -With '-SqlServer "127.0.0.1,1" -Database Audit' -Before "function Get-ScheduledTask { param(`$ErrorAction) throw 'Access is denied.' }"
    Assert-That ($r.Text -match 'WARNING: The scheduled tasks could not be read' -and $r.Text -match 'Audit on 127\.0\.0\.1,1 could not be opened') 'tasks that cannot be read are a warning, and the check goes on'
    Assert-That ((Get-FolderState $at) -eq $oldState) 'none of these changed a file'
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:Failures.Count -gt 0) { Write-Host "$($script:Failures.Count) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'All passed.' -ForegroundColor Green
exit 0
