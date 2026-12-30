#Requires -Version 7.2
<#
.SYNOPSIS
    tools\measure\Measure-ServiceBySite.ps1: its count of records by service and place, on records made up here,
    and the whole script against a small stand-in for Microsoft Graph that runs inside this test (one search,
    pages, one "slow down" answer, a search whose answer is lost). Runs anywhere: it calls no tenant and touches no database.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$tool = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools' 'measure' 'Measure-ServiceBySite.ps1'
. $tool
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

# ---- Where a record sits ---------------------------------------------------------------------------------
Check ((Get-RecordPlace -SiteUrl 'https://contoso.sharepoint.com/sites/finance/' -ObjectId $null) -eq 'SharePoint site') 'a team site is a SharePoint site'
Check ((Get-RecordPlace -SiteUrl 'https://contoso-my.sharepoint.com/personal/avery_contoso_com/' -ObjectId $null) -eq 'Personal (OneDrive) site') 'a -my.sharepoint host is a personal site'
Check ((Get-RecordPlace -SiteUrl 'https://contoso-my.sharepoint-mil.us/personal/avery/' -ObjectId $null) -eq 'Personal (OneDrive) site') 'so is one in another cloud (-my.sharepoint-mil.us)'
Check ((Get-RecordPlace -SiteUrl '' -ObjectId 'https://contoso-my.sharepoint.com/personal/avery_contoso_com/Documents/a.docx') -eq 'Personal (OneDrive) site') 'with no site, the item''s address decides'
Check ((Get-RecordPlace -SiteUrl 'https://contoso.sharepoint.com/sites/finance/' -ObjectId 'https://contoso-my.sharepoint.com/personal/avery/a.docx') -eq 'SharePoint site') 'the site is read before the item'
Check ((Get-RecordPlace -SiteUrl 'https://contoso.sharepoint.com/sites/about-my.sharepoint.site/' -ObjectId $null) -eq 'SharePoint site') '-my.sharepoint later in the address, not in the host, is not a personal site'
Check ((Get-RecordPlace -SiteUrl $null -ObjectId $null) -eq 'No site address') 'no address at all is no site address'
Check ((Get-RecordPlace -SiteUrl $null -ObjectId 'avery@contoso.com\Inbox') -eq 'No site address') 'an item that is not a SharePoint address is no site address'
Check ((Get-RecordPlace -SiteUrl 'http://contoso-my.sharepoint.com/personal/avery/' -ObjectId $null) -eq 'No site address') 'an address that is not https is not counted as a site, as the merge reads it'

# ---- The count -------------------------------------------------------------------------------------------
function New-TestRecord([string] $Workload, [string] $SiteUrl, [string] $ObjectId, [string] $Service) {
    $data = @{}
    if ($Workload) { $data['Workload'] = $Workload }
    if ($SiteUrl) { $data['SiteUrl'] = $SiteUrl }
    if ($ObjectId) { $data['ObjectId'] = $ObjectId }
    $r = @{ id = [guid]::NewGuid().ToString(); auditData = $data }
    if ($Service) { $r['service'] = $Service }
    return $r
}
$site = 'https://contoso.sharepoint.com/sites/finance/'
$mine = 'https://contoso-my.sharepoint.com/personal/avery_contoso_com/'
$t = New-ServiceBySiteTally
1..40 | ForEach-Object { Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'SharePoint' $site) }
Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'SharePoint' $mine)                              # labeled SharePoint, on a personal site
1..5 | ForEach-Object { Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'OneDrive' $mine) }
Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'OneDrive' '' ($mine + 'Documents/b.xlsx'))      # no site: judged by its item
1..3 | ForEach-Object { Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'MicrosoftTeams' $site) } # another service, on a SharePoint site
1..7 | ForEach-Object { Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord 'Exchange' '' 'avery@contoso.com\Inbox') }
Add-ServiceBySiteRecord -Tally $t -Record (New-TestRecord '' '' '' 'AzureActiveDirectory')                 # no Workload: the record's own service
Add-ServiceBySiteRecord -Tally $t -Record @{ id = 'x'; auditData = '{"Workload":"SharePoint","SiteUrl":"https://contoso.sharepoint.com/sites/hr/","UserUPN":"a","UserUpn":"a"}' }   # auditData as text, with two names that differ by case
Add-ServiceBySiteRecord -Tally $t -Record ([pscustomobject]@{ id = 'y'; auditData = [pscustomobject]@{ Workload = 'SharePoint'; ObjectId = $site + 'Shared Documents/c.docx' } })     # an object, not a hashtable
Add-ServiceBySiteRecord -Tally $t -Record @{ id = 'z' }                                                    # nothing at all
$rep = Get-ServiceBySiteReport -Tally $t
$by = @{}; foreach ($row in $rep.Rows) { $by[$row.Service] = $row }
Check ($rep.Records -eq 61 -and ($rep.Rows | Measure-Object Records -Sum).Sum -eq 61) 'every record is counted once (61)'
Check ($by['SharePoint'].Records -eq 43 -and $by['SharePoint'].OnSharePointSite -eq 42 -and $by['SharePoint'].OnPersonalSite -eq 1 -and $by['SharePoint'].NoSiteAddress -eq 0) 'SharePoint: 42 on a site and 1 on a personal site, read from a hashtable, an object and JSON text'
Check ($by['OneDrive'].Records -eq 6 -and $by['OneDrive'].OnPersonalSite -eq 6) 'OneDrive: 6, all on a personal site, one of them judged by its item'
Check ($by['MicrosoftTeams'].OnSharePointSite -eq 3 -and $by['Exchange'].NoSiteAddress -eq 7) 'Teams on a SharePoint site and Exchange with no site are told apart'
Check ($by['AzureActiveDirectory'].Records -eq 1 -and $by['(none)'].Records -eq 1) 'a record with no Workload takes its own service, and one with neither is counted as (none)'
Check ($rep.Rows[0].Service -eq 'SharePoint' -and $rep.Rows[1].Service -eq 'Exchange') 'the busiest service is first'
Check ($rep.OtherServiceOnSharePointSite -eq 3 -and $rep.Verdict[0] -eq 'Records on a SharePoint site with a service other than SharePoint: 3') 'the verdict counts the records on a SharePoint site under another service (3)'
Check ($rep.Verdict[1] -eq ('Records labeled SharePoint on a personal (OneDrive) site: 1 of 43 ({0:N1}%)' -f (100.0 / 43))) 'and the SharePoint records on a personal site (1 of 43)'
Check ($rep.Verdict[2] -eq 'Records labeled OneDrive that are not on a personal site: 0 of 6') 'and the OneDrive records elsewhere (none)'
$empty = Get-ServiceBySiteReport -Tally (New-ServiceBySiteTally)
Check ($empty.Records -eq 0 -and $empty.Rows.Count -eq 0 -and $empty.Verdict[0] -like '*: 0') 'no records gives no rows and a verdict of 0'

# ---- The whole script against a stand-in for Microsoft Graph --------------------------------------------
# One search that is "running" at its first status and "succeeded" at its second; three pages of records, the
# second refused once with 429 and Retry-After; the beta status says the search was over the record limit.
$probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $probe.Start()
$port = $probe.LocalEndpoint.Port; $probe.Stop()
$base = "http://127.0.0.1:$port"
$seen = [hashtable]::Synchronized(@{ Posts = 0; PostBody = ''; Status = 0; Pages = 0; Throttled = 0; BadToken = 0; Other = 0; Fail = ''; Lists = 0; Name = ''; Made = 0 })
$records = @(
    1..25 | ForEach-Object { @{ id = "s$_"; service = 'SharePoint'; auditData = @{ Workload = 'SharePoint'; SiteUrl = $site } } }
    1..4 | ForEach-Object { @{ id = "o$_"; service = 'OneDrive'; auditData = @{ Workload = 'OneDrive'; SiteUrl = $mine } } }
    @{ id = 'p1'; service = 'SharePoint'; auditData = @{ Workload = 'SharePoint'; SiteUrl = $mine } }
    1..2 | ForEach-Object { @{ id = "t$_"; service = 'MicrosoftTeams'; auditData = @{ Workload = 'MicrosoftTeams'; SiteUrl = $site } } }
)
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("$base/")
$listener.Start()
$serve = {
    param($listener, $seen, $records, $base)
    function Send($ctx, [int] $code, $obj, $retryAfter) {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
        $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = 'application/json'
        if ($retryAfter) { $ctx.Response.AddHeader('Retry-After', "$retryAfter") }
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
    }
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        $req = $ctx.Request; $path = $req.Url.AbsolutePath
        if ($req.Headers['Authorization'] -ne 'Bearer test-token') { $seen.BadToken++; Send $ctx 401 @{ error = @{ code = 'InvalidAuthenticationToken' } }; continue }
        if ($req.HttpMethod -eq 'POST' -and $path -eq '/v1.0/security/auditLog/queries') {
            $seen.Posts++; $seen.PostBody = [System.IO.StreamReader]::new($req.InputStream).ReadToEnd()
            $seen.Name = ($seen.PostBody | ConvertFrom-Json).displayName
            # Lost: created, and the answer does not arrive. Never: not created, and nobody can say so.
            if ($seen.Fail -eq 'Refused') { $seen.Fail = ''; Send $ctx 429 @{ error = @{ code = 'TooManyRequests' } } 1; continue }
            if ($seen.Fail -ne 'Never' -and $seen.Fail -ne 'NoList') { $seen.Made++ }
            if ($seen.Fail -eq 'Lost502' -or $seen.Fail -eq 'Never' -or $seen.Fail -eq 'NoList') { Send $ctx 502 @{ error = @{ code = 'BadGateway' } }; continue }
            if ($seen.Fail -eq 'LostNoAnswer') { $ctx.Response.Abort(); continue }
            if ($seen.Fail -eq 'LostId') { Send $ctx 201 @{ status = 'notStarted' }; continue }
            Send $ctx 201 @{ id = 'q1'; status = 'notStarted' }
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/v1.0/security/auditLog/queries') {
            # Two pages; the search made last is on the second, and only from the second look on. Another run's is on the first.
            $seen.Lists++
            if ($seen.Fail -eq 'NoList') { Send $ctx 403 @{ error = @{ code = 'Forbidden' } }; continue }
            if (-not $req.QueryString['$skiptoken']) { Send $ctx 200 @{ value = @(@{ id = 'other'; displayName = $seen.Name.Substring(0, $seen.Name.Length - 8) + '00000000'; status = 'succeeded' }); '@odata.nextLink' = "$base/v1.0/security/auditLog/queries?`$skiptoken=1" } }
            else { Send $ctx 200 @{ value = @(if ($seen.Fail -like 'Lost*' -and $seen.Lists -ge 4) { @{ id = 'q1'; displayName = $seen.Name; status = 'running' } }) } }
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/v1.0/security/auditLog/queries/q1') {
            $seen.Status++; Send $ctx 200 @{ id = 'q1'; status = $(if ($seen.Status -ge 2) { 'succeeded' } else { 'running' }) }
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/beta/security/auditLog/queries/q1') {
            Send $ctx 200 @{ id = 'q1'; status = 'succeeded'; isRecordCountLimitExceeded = $true; recordCountLimit = 32 }
        }
        elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/v1.0/security/auditLog/queries/q1/records') {
            $top = [int] $req.QueryString['$top']; $skip = [int] ('0' + $req.QueryString['$skiptoken'])
            if ($skip -eq $top -and $seen.Throttled -eq 0) { $seen.Throttled++; Send $ctx 429 @{ error = @{ code = 'TooManyRequests' } } 1; continue }
            $seen.Pages++
            $out = @{ value = @($records | Select-Object -Skip $skip -First $top) }
            if ($skip + $top -lt $records.Count) { $out['@odata.nextLink'] = "$base/v1.0/security/auditLog/queries/q1/records?`$top=$top&`$skiptoken=$($skip + $top)" }
            Send $ctx 200 $out
        }
        else { $seen.Other++; Send $ctx 404 @{ error = @{ code = 'NotFound' } } }
    }
}
$server = Start-ThreadJob -ScriptBlock $serve -ArgumentList $listener, $seen, $records, $base
try {
    $before = [datetime]::UtcNow
    $out = & $tool -GraphBaseUrl $base -AccessToken 'test-token' -Days 3 -PollSeconds 0 -PageSize 12 3>&1 6>&1
    $rows = @($out | Where-Object { $_.PSObject.Properties['OnSharePointSite'] })
    $text = (@($out | Where-Object { -not $_.PSObject.Properties['OnSharePointSite'] }) | ForEach-Object { "$_" }) -join "`n"
    $asked = $seen.PostBody | ConvertFrom-Json -AsHashtable
    Check ($seen.Posts -eq 1) 'the script submits one audit search, and only one'
    Check (@($asked.Keys | Where-Object { $_ -match 'Filters?$' }).Count -eq 0 -and $asked.Contains('filterStartDateTime') -and $asked.Contains('filterEndDateTime')) 'with a time range and no service, record type or operation filter'
    # ConvertFrom-Json reads the two times as dates.
    $span = [datetime] $asked['filterEndDateTime'] - [datetime] $asked['filterStartDateTime']
    Check ($span.TotalDays -eq 3 -and ([datetime] $asked['filterEndDateTime']).ToUniversalTime() -le $before) 'over the days asked for (3), ending no later than now'
    Check ($seen.Status -eq 2) 'it waits for the search to finish before it reads'
    Check ($seen.Pages -eq 3 -and $seen.Throttled -eq 1) 'it follows the next-page links to the last page (3), and asks again after a "slow down" answer'
    Check ($seen.BadToken -eq 0 -and $seen.Other -eq 0) 'every request carries the token, and none goes anywhere else'
    $got = @{}; foreach ($row in $rows) { $got[$row.Service] = $row }
    Check ($rows.Count -eq 3 -and $got['SharePoint'].Records -eq 26 -and $got['SharePoint'].OnPersonalSite -eq 1 -and $got['OneDrive'].OnPersonalSite -eq 4 -and $got['MicrosoftTeams'].OnSharePointSite -eq 2) 'the rows count all 32 records by service and place'
    Check ($text -match '(?m)^Records on a SharePoint site with a service other than SharePoint: 2\s*$' -and $text -match '(?m)^32 records read') 'the verdict line is printed (2)'
    Check ($text -match 'more records than Microsoft returns for one search') 'a search over Microsoft''s record limit is said to be partial'
    Check ($text.Length -gt 100 -and $text -notmatch 'contoso') 'no site or account name is printed'

    $posts = $seen.Posts
    $out = & $tool -GraphBaseUrl $base -AccessToken 'test-token' -PollSeconds 0 -PageSize 12 -MaxRecords 10 3>&1 6>&1
    $text = (@($out | Where-Object { -not $_.PSObject.Properties['OnSharePointSite'] }) | ForEach-Object { "$_" }) -join "`n"
    Check ($seen.Posts -eq $posts + 1 -and $text -match '10 records read' -and $text -match 'stopped at -MaxRecords') '-MaxRecords stops the reading and says the counts are partial'
    $asked = $seen.PostBody | ConvertFrom-Json -AsHashtable
    Check ($seen.PostBody -match '"filterEndDateTime":"[^"]*T\d\d:00:00Z"' -and ([datetime] $asked['filterEndDateTime'] - [datetime] $asked['filterStartDateTime']).TotalDays -eq 7) 'the range ends on a whole hour, and is 7 days when -Days is not given'

    # The answer to the request that creates the search is lost: it is looked for, never asked for again.
    foreach ($case in @(@('Lost502', 'a 502'), @('LostNoAnswer', 'a dropped connection'), @('LostId', 'an answer with no id'))) {
        $posts = $seen.Posts; $made = $seen.Made; $seen.Lists = 0; $seen.Fail = $case[0]
        $out = & $tool -GraphBaseUrl $base -AccessToken 'test-token' -PollSeconds 0 -PageSize 12 3>&1 6>&1
        $text = ($out | ForEach-Object { "$_" }) -join "`n"
        Check ($seen.Posts -eq $posts + 1 -and $seen.Made -eq $made + 1 -and $seen.Lists -eq 4 -and $text -match 'looking for it, not asking again' -and $text -match '(?m)^32 records read') "after $($case[1]) the script finds the search it had made, by its name, and reads that one: one request, one search"
    }
    foreach ($case in @(@('Never', 'no search named', 'is not in the list'), @('NoList', 'could not be read', 'cannot be looked for'))) {
        $posts = $seen.Posts; $seen.Lists = 0; $seen.Fail = $case[0]; $said = ''
        try { & $tool -GraphBaseUrl $base -AccessToken 'test-token' -PollSeconds 0 3>$null 6>$null | Out-Null } catch { $said = $_.Exception.Message }
        Check ($seen.Posts -eq $posts + 1 -and $said -match 'Whether the audit search was created is not known' -and $said -match $case[1] -and $said.Contains($seen.Name)) "a search that $($case[2]) stops the script, which says so and names it, and does not ask for another"
    }
    $posts = $seen.Posts; $made = $seen.Made; $seen.Lists = 0; $seen.Fail = 'Refused'
    $out = & $tool -GraphBaseUrl $base -AccessToken 'test-token' -PollSeconds 0 -PageSize 12 3>&1 6>&1
    Check ($seen.Posts -eq $posts + 2 -and $seen.Made -eq $made + 1 -and $seen.Lists -eq 0) 'a request refused with 429 made no search, so it is sent again'
    $seen.Fail = ''

    $refused = $false
    try { & $tool -GraphBaseUrl $base -AccessToken 'wrong-token' -PollSeconds 0 6>$null | Out-Null } catch { $refused = $_.Exception.Message -like '*HTTP 401*' }
    Check $refused 'a refused token stops the script with Microsoft''s answer, not a count of nothing'
}
finally {
    $listener.Stop(); $listener.Close()
    $server | Wait-Job -Timeout 5 | Out-Null
    $server | Remove-Job -Force
}

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
