<#
.SYNOPSIS
    Runs the real site against a real database with Windows sign-in, and opens every page. With -BaseUrl it tests a
    site already running, such as the one Install-AuditSearchSite.ps1 put on IIS.

.DESCRIPTION
    Builds the site, starts it on Kestrel (not IIS) with the given database, and requests each page as the account
    running this script, signed in by Windows (Negotiate). It checks what a person would see: the search page, a
    search that finds the database's records, a record, the CSV export, the six admin pages, that a request with no
    sign-in is refused, and that the access log holds a row for each search and record opened.

    CI runs it after Test-SqlIntegration.ps1 -Keep, against the records that test loaded. It needs Windows: Negotiate
    on Kestrel signs in only there.

.EXAMPLE
    ./tests/Test-SiteSmoke.ps1 -SqlServer 'localhost\SQLEXPRESS' -Database AuditSearchCi -TrustServerCertificate
#>
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [Parameter(Mandatory)] [string] $Database,
    [switch] $TrustServerCertificate,
    [int] $Port = 5280,
    # A site already running (under IIS, as Install-AuditSearchSite.ps1 left it): test it instead of starting one.
    [string] $BaseUrl
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$site = Join-Path $root 'web/AuditSearch'
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

$b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
$b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
$b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
$connection = $b.ConnectionString

function Invoke-Scalar([string] $Sql, [hashtable] $Parameters = @{}) {
    $c = [System.Data.SqlClient.SqlConnection]::new($connection)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $Parameters[$k]) }
        $cmd.ExecuteScalar()
    }
    finally { $c.Dispose() }
}

$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$base = if ($BaseUrl) { $BaseUrl.TrimEnd('/') } else { "http://localhost:$Port" }
$log = Join-Path ([System.IO.Path]::GetTempPath()) "auditsearch-smoke-$Port.log"
$proc = $null

if (-not $BaseUrl) {
    Write-Host 'Building the site'
    dotnet build $site -c Release --nologo -v q
    if ($LASTEXITCODE) { throw 'The site did not build.' }

    $env:ASPNETCORE_URLS = $base
    $env:ASPNETCORE_ENVIRONMENT = 'Production'
    $env:AuditSearch__ConnectionString = $connection
    $env:AuditSearch__BootstrapAdmins__0 = $me
    $proc = Start-Process dotnet -ArgumentList 'bin/Release/net10.0/AuditSearch.dll' -WorkingDirectory $site -PassThru -NoNewWindow -RedirectStandardOutput $log -RedirectStandardError "$log.err"
}
else { Write-Host "Testing the site at $base" }

function Get-Page([string] $Path, [switch] $Anonymous) {
    $req = @{ Uri = "$base$Path"; SkipHttpErrorCheck = $true; MaximumRedirection = 0; TimeoutSec = 60 }
    # The site listens on this machine's loopback address only, so the Windows sign-in never crosses a network.
    if (-not $Anonymous) { $req.UseDefaultCredentials = $true; $req.AllowUnencryptedAuthentication = $true }
    Invoke-WebRequest @req
}

try {
    $up = $false
    foreach ($i in 1..60) {
        try { $null = Get-Page '/' -Anonymous; $up = $true; break } catch { Start-Sleep -Seconds 1 }
    }
    if (-not $up) { throw "The site did not answer at $base.$(if ($proc) { " Its output:`n$(Get-Content $log -Raw)`n$(Get-Content "$log.err" -Raw)" })" }

    Write-Host "Signed in as $me"
    Check ((Get-Page '/' -Anonymous).StatusCode -eq 401) 'a request with no Windows sign-in is refused'

    $r = Get-Page '/'
    Check ($r.StatusCode -eq 200 -and $r.Content -match 'Start from a common question') 'the search page opens on the common questions, signed in by Windows'

    $held = [int] (Invoke-Scalar 'SELECT COUNT(*) FROM audit.AuditRecord WHERE CreatedUtc >= DATEADD(DAY, -7, SYSUTCDATETIME())')
    $r = Get-Page '/?run=1&Range=7d'
    Check ($r.StatusCode -eq 200 -and $r.Content -notmatch 'class="error"' -and $r.Content -match "\b$held records?\b") "a search over 7 days finds the $held records the database holds"
    Check ($r.Content -match 'Narrow to') 'and offers to narrow them'

    $r = Get-Page '/?run=1&Range=7d&Source=SharePoint&F%5B0%5D.Field=UserId&F%5B0%5D.Op=starts&F%5B0%5D.Value=drew'
    Check ($r.StatusCode -eq 200 -and $r.Content -notmatch 'class="error"' -and $r.Content -match 'drew@contoso\.com') 'a refine row runs against the shredded columns'

    $id = [string] (Invoke-Scalar 'SELECT TOP (1) RecordId FROM audit.AuditRecord ORDER BY CreatedUtc DESC')
    $r = Get-Page "/Record?id=$([uri]::EscapeDataString($id))"
    Check ($r.StatusCode -eq 200 -and $r.Content -match 'Everything the record says') 'a record opens with its values in words'

    $r = Get-Page '/?handler=Export&run=1&Range=7d'
    $type = ($r.Headers['Content-Type'] | Select-Object -First 1)
    $body = if ($r.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($r.Content) } else { [string] $r.Content }
    Check ($r.StatusCode -eq 200 -and $type -match 'text/csv' -and $body -match 'What happened') "the CSV export downloads with its plain-language columns ($($r.StatusCode), $type)"
    if ($body -notmatch 'What happened') { Write-Host ($body.Substring(0, [Math]::Min(600, $body.Length))) }

    foreach ($page in 'Health', 'Sources', 'Settings', 'Interactions', 'Fields', 'Access', 'Log') {
        $r = Get-Page "/Admin/$page"
        Check ($r.StatusCode -eq 200 -and $r.Content -notmatch 'An error occurred') "Admin > $page opens for a configured administrator"
        # Read as the site's own account: the loads' pace from audit.Load, the files from the database itself.
        if ($page -eq 'Health') { Check ($r.Content -match 'Load pace' -and $r.Content -match 'Records per hour of data' -and $r.Content -match 'Free inside the file' -and $r.Content -notmatch 'Not shown this time') 'Health shows the last loads'' pace and the database''s files' }
        if ($page -eq 'Sources') { Check ($r.Content -match 'Personal \(OneDrive\) sites' -and $r.Content -cmatch 'Left out\s*<form' -and $r.Content -match 'Keep them') 'Sources shows which source leaves personal (OneDrive) sites out' }
    }

    # A shorter retention through the site's own forms and the real daily counts: asked first, saved by the second post.
    # Only on the site this test started, whose database is a test's; the source is given back what it had.
    if ($proc) {
        $own = "SELECT ISNULL(CAST((SELECT RetentionDays FROM audit.Source WHERE SourceKey = 'SharePoint') AS INT), 0)"
        $was = [int] (Invoke-Scalar $own)
        $post = {
            param([hashtable] $Fields)
            $req = @{ UseDefaultCredentials = $true; AllowUnencryptedAuthentication = $true; TimeoutSec = 60 }     # loopback only, as in Get-Page
            $opened = Invoke-WebRequest @req -Uri "$base/Admin/Sources" -SessionVariable session
            $Fields['__RequestVerificationToken'] = [regex]::Match($opened.Content, 'name="__RequestVerificationToken" type="hidden" value="([^"]+)"').Groups[1].Value
            Invoke-WebRequest @req -Uri "$base/Admin/Sources?handler=SourceRetention" -Method Post -Body $Fields -WebSession $session -SkipHttpErrorCheck
        }
        $asked = & $post @{ key = 'SharePoint'; days = '1' }
        $hidden = @{}
        foreach ($m in [regex]::Matches($asked.Content, '<input type="hidden" name="(key|days|confirm|was)" value="([^"]*)" />')) { if ($m.Groups[1].Value -ne 'key' -or $m.Groups[2].Value -eq 'SharePoint') { $hidden[$m.Groups[1].Value] = $m.Groups[2].Value } }
        Check ($asked.Content -match 'Nothing is saved yet' -and $asked.Content -match '(?s)deletes for good every SharePoint record older than.*?(about [\d,]+</strong> held today|none is held today)' -and [int] (Invoke-Scalar $own) -eq $was) 'a shorter retention is not saved by the first post: the page says about how many records it deletes'
        $done = & $post $hidden
        Check ($done.Content -match 'is now kept 1 days' -and [int] (Invoke-Scalar $own) -eq 1) 'and is saved by the button that confirms it'
        $back = & $post @{ key = 'SharePoint'; days = $(if ($was) { "$was" } else { '' }) }
        Check ($back.Content -match 'Records already deleted do not come back' -and [int] (Invoke-Scalar $own) -eq $was) 'a longer one is saved at once'
    }

    $logged = [int] (Invoke-Scalar "SELECT COUNT(*) FROM app.AccessLog WHERE UserName = @me AND Action IN (N'Search', N'View', N'Export')" @{ '@me' = $me })
    Check ($logged -ge 4) "the access log holds each search, record and export, by the signed-in account ($logged rows)"

    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $bySid = [int] (Invoke-Scalar 'SELECT COUNT(*) FROM app.AccessLog WHERE UserSid = @sid' @{ '@sid' = $sid })
    Check ($bySid -ge 1) 'and records the account by its SID'
}
catch {
    Write-Host "FAIL  the smoke test stopped: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
    $failed++
}
finally {
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    Remove-Item Env:ASPNETCORE_URLS, Env:AuditSearch__ConnectionString, Env:AuditSearch__BootstrapAdmins__0 -ErrorAction SilentlyContinue
}

if ($failed) {
    Write-Host "$failed check(s) failed. The site's output:" -ForegroundColor Red
    Get-Content $log, "$log.err" -ErrorAction SilentlyContinue | Select-Object -Last 60
    exit 1
}
Write-Host 'ALL PASSED'
