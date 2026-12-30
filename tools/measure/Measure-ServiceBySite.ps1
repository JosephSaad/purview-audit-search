#Requires -Version 7.2
<#
    Measure-ServiceBySite.ps1

    Which service Microsoft files each audit record under, against where the record sits: on a SharePoint site,
    on a personal (OneDrive) site, or at no site address at all. It answers two questions for a tenant:
      - do records on a SharePoint site come under a service other than SharePoint? The SharePoint source keeps
        only the service SharePoint, so those would be missed by it;
      - how many records labeled SharePoint sit on a personal site, and are the records labeled OneDrive all on
        personal sites? The SharePoint source leaves personal sites out, and the OneDrive source takes the
        service OneDrive.

    It runs ONE audit search over the last -Days days (7 unless given) with no service, record type or operation
    filter, reads every record it finds, and counts. It reads only: it creates that one audit search in Microsoft
    Purview and changes nothing else, in the tenant or in any database (it needs none).

    The search is one of the day's audit searches: Microsoft allows about 200 submissions in any 24 hours for
    the whole tenant, shared with the scheduled load. Run it once, not on a schedule.

    The request that creates the search is never sent again when its answer is lost (no answer in time, or a
    gateway error): Microsoft may have created the search all the same. The script then looks for it by its name,
    which is different at every run, and goes on with it. When it does not find it, it stops and says so.

    A search with no filter over a busy tenant can hold more records than Microsoft returns for one search. The
    script says so when Microsoft reports it, and the counts are then of the records returned, not of all: run
    it again with fewer -Days. -MaxRecords stops reading after that many records, for a first look.

    Where a record sits is judged by the record's own SiteUrl, and with none by its ObjectId: an address whose
    host holds -my.sharepoint (as contoso-my.sharepoint.com) is a personal site, another sharepoint host a
    SharePoint site, anything else no site address. The service is the record's Workload, as the load reads it.

    Sign-in is the load's: a browser or a device code for a person (delegated, AuditLogsQuery.Read.All), or
    app-only with -ClientId, -TenantId and -CertificateThumbprint. It needs the Microsoft.Graph.Authentication
    module. It prints service names and counts only: no account, site or tenant name, so the result can be shared.

      .\Measure-ServiceBySite.ps1 -TenantId contoso.onmicrosoft.com
      .\Measure-ServiceBySite.ps1 -TenantId contoso.onmicrosoft.com -Days 1
      .\Measure-ServiceBySite.ps1 -TenantId contoso.onmicrosoft.com -AuthMode DeviceCode | Export-Csv servicebysite.csv -NoTypeInformation
      .\Measure-ServiceBySite.ps1 -TenantId contoso.onmicrosoft.com -ClientId 00000000-0000-0000-0000-000000000000 -CertificateThumbprint 0123456789ABCDEF0123456789ABCDEF01234567

    One row for each service, busiest first:
      Service            the record's service (Workload); "(none)" when the record names none
      Records            records of that service
      OnSharePointSite   of them, on a SharePoint site
      OnPersonalSite     of them, on a personal (OneDrive) site
      NoSiteAddress      of them, with no site address
    Then the verdict lines, the first of which is
      Records on a SharePoint site with a service other than SharePoint: N
#>
[CmdletBinding()]
param(
    [string] $TenantId,
    [ValidateSet('Browser', 'DeviceCode')] [string] $AuthMode = 'Browser',
    [string] $ClientId,
    [string] $CertificateThumbprint,
    [ValidateRange(1, 180)] [int] $Days = 7,
    # Stop reading after this many records (0: read them all).
    [ValidateRange(0, 2000000000)] [long] $MaxRecords = 0,
    [ValidateRange(1, 1440)] [int] $TimeoutMinutes = 240,
    [ValidateRange(0, 600)] [int] $PollSeconds = 30,
    [ValidateRange(10, 1000)] [int] $PageSize = 1000,

    # For the tests: another Graph endpoint, and a token given instead of a sign-in.
    [string] $GraphBaseUrl,
    [string] $AccessToken
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:PlaceSharePoint = 'SharePoint site'
$script:PlacePersonal = 'Personal (OneDrive) site'
$script:PlaceNone = 'No site address'

function Get-RecordPlace {
    <#
        Where a record sits, by its site address, or with none by its item's address. The personal-site test is
        the merge's: https, and -my.sharepoint in the host, followed by a dot or a hyphen. Pure, for the tests.
    #>
    param([AllowNull()][string] $SiteUrl, [AllowNull()][string] $ObjectId)
    $address = if (-not [string]::IsNullOrWhiteSpace($SiteUrl)) { $SiteUrl } else { $ObjectId }
    if ([string]::IsNullOrWhiteSpace($address)) { return $script:PlaceNone }
    if ($address -match '^https://[^/]*-my\.sharepoint[.-]') { return $script:PlacePersonal }
    if ($address -match '^https://[^/]*\.sharepoint[.-]') { return $script:PlaceSharePoint }
    return $script:PlaceNone
}

function Get-RecordValue {
    <# One value of a record or of its auditData, by exact name; $null when it is not there. Takes a hashtable or an object. #>
    param($From, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $From) { return $null }
    if ($From -is [System.Collections.IDictionary]) { if ($From.Contains($Name)) { return $From[$Name] } else { return $null } }
    $p = $From.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function New-ServiceBySiteTally {
    <# An empty count: records by service and place. #>
    return @{ Records = [long] 0; ByService = [System.Collections.Generic.Dictionary[string, hashtable]]::new([StringComparer]::Ordinal) }
}

function Add-ServiceBySiteRecord {
    <#
        Counts one audit record, as Microsoft Graph returns it (service, objectId, auditData). The service is
        auditData.Workload, else the record's service; the place is auditData.SiteUrl, else auditData.ObjectId,
        else the record's objectId. auditData may be an object or its JSON text. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][hashtable] $Tally, [Parameter(Mandatory)] $Record)
    $data = Get-RecordValue $Record 'auditData'
    if ($data -is [string]) { try { $data = ConvertFrom-Json -InputObject $data -AsHashtable } catch { $data = $null } }
    $service = [string] (Get-RecordValue $data 'Workload')
    if ([string]::IsNullOrWhiteSpace($service)) { $service = [string] (Get-RecordValue $Record 'service') }
    if ([string]::IsNullOrWhiteSpace($service)) { $service = '(none)' }
    $object = [string] (Get-RecordValue $data 'ObjectId')
    if ([string]::IsNullOrWhiteSpace($object)) { $object = [string] (Get-RecordValue $Record 'objectId') }
    $place = Get-RecordPlace -SiteUrl ([string] (Get-RecordValue $data 'SiteUrl')) -ObjectId $object
    if (-not $Tally.ByService.ContainsKey($service)) {
        $Tally.ByService[$service] = @{ $script:PlaceSharePoint = [long] 0; $script:PlacePersonal = [long] 0; $script:PlaceNone = [long] 0 }
    }
    $Tally.ByService[$service][$place]++
    $Tally.Records++
}

function Get-ServiceBySiteReport {
    <#
        The count as rows, busiest service first, and the verdict lines. The first verdict is the number of
        records on a SharePoint site that carry a service other than SharePoint. Pure, for the tests.
    #>
    param([Parameter(Mandatory)][hashtable] $Tally)
    $rows = foreach ($service in $Tally.ByService.Keys) {
        $c = $Tally.ByService[$service]
        [pscustomobject]@{
            Service          = $service
            Records          = [long] ($c[$script:PlaceSharePoint] + $c[$script:PlacePersonal] + $c[$script:PlaceNone])
            OnSharePointSite = [long] $c[$script:PlaceSharePoint]
            OnPersonalSite   = [long] $c[$script:PlacePersonal]
            NoSiteAddress    = [long] $c[$script:PlaceNone]
        }
    }
    $rows = @($rows | Sort-Object -Property @{ Expression = 'Records'; Descending = $true }, Service)
    $sum = { param($Property, [scriptblock] $Where) [long] (@($rows | Where-Object $Where | ForEach-Object { $_.$Property }) | Measure-Object -Sum).Sum }
    $otherOnSite = & $sum 'OnSharePointSite' { $_.Service -ne 'SharePoint' }
    $sharePoint = & $sum 'Records' { $_.Service -eq 'SharePoint' }
    $sharePointPersonal = & $sum 'OnPersonalSite' { $_.Service -eq 'SharePoint' }
    $oneDrive = & $sum 'Records' { $_.Service -eq 'OneDrive' }
    $oneDriveElsewhere = $oneDrive - (& $sum 'OnPersonalSite' { $_.Service -eq 'OneDrive' })
    $share = if ($sharePoint -gt 0) { ' ({0:N1}%)' -f (100.0 * $sharePointPersonal / $sharePoint) } else { '' }
    $verdict = @(
        ('Records on a SharePoint site with a service other than SharePoint: {0:N0}' -f $otherOnSite)
        ('Records labeled SharePoint on a personal (OneDrive) site: {0:N0} of {1:N0}{2}' -f $sharePointPersonal, $sharePoint, $share)
        ('Records labeled OneDrive that are not on a personal site: {0:N0} of {1:N0}' -f $oneDriveElsewhere, $oneDrive)
    )
    return [pscustomobject]@{ Rows = $rows; Verdict = $verdict; Records = [long] $Tally.Records; OtherServiceOnSharePointSite = $otherOnSite }
}

# Dot-sourced by the tests for the functions above: nothing below runs.
if ($MyInvocation.InvocationName -eq '.') { return }

$script:GraphScope = 'AuditLogsQuery.Read.All'
$script:Base = if ($GraphBaseUrl) { $GraphBaseUrl.TrimEnd('/') } else { 'https://graph.microsoft.com' }
$script:Token = $null

function Write-Note { param([string] $Text) Write-Host ('{0:HH:mm:ss}  {1}' -f (Get-Date), $Text) }

function Connect-MeasureGraph {
    # The load's sign-in: app-only by certificate when a thumbprint is given, else a person by browser or device code.
    foreach ($cmd in 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Get-MgContext') {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
            throw "$cmd not found. Install it first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser."
        }
    }
    if ($CertificateThumbprint) {
        if (-not $ClientId -or -not $TenantId) { throw '-CertificateThumbprint needs -ClientId and -TenantId.' }
        # The certificate dialog shows a thumbprint with spaces, and the module takes it without.
        Connect-MgGraph -ClientId $ClientId -TenantId $TenantId -CertificateThumbprint ($CertificateThumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant() -NoWelcome
        if (-not (Get-MgContext)) { throw 'App-only sign-in did not complete.' }
        Write-Note 'Signed in app-only.'
        return
    }
    $connect = @{ Scopes = $script:GraphScope; NoWelcome = $true }
    if ($TenantId) { $connect['TenantId'] = $TenantId }
    if ($ClientId) { $connect['ClientId'] = $ClientId }
    if ($AuthMode -eq 'DeviceCode') { $connect['UseDeviceAuthentication'] = $true; Write-Note 'Signing in with a device code - follow the prompt below.' }
    else {
        try { Set-MgGraphOption -DisableLoginByWAM $true -ErrorAction Stop } catch { Write-Verbose "Older Graph SDK without the WAM option: $($_.Exception.Message)" }
        Write-Note 'Signing in - a browser window will open.'
    }
    Connect-MgGraph @connect
    $ctx = Get-MgContext
    if (-not $ctx) { throw 'Sign-in did not complete.' }
    if ($ctx.Scopes -notcontains $script:GraphScope) { throw "Signed in, but the token lacks $($script:GraphScope). An administrator must grant consent for it." }
    Write-Note 'Signed in.'
}

function Get-MeasureToken {
    # The bearer token the Graph SDK holds, read from a cheap request it sends; the SDK refreshes it from its cache.
    if ($AccessToken) { return $AccessToken }
    $resp = Invoke-MgGraphRequest -Method GET -Uri '/v1.0/security/auditLog/queries?$top=1' -OutputType HttpResponseMessage -SkipHttpErrorCheck
    try {
        $auth = $resp.RequestMessage.Headers.Authorization
        if ($auth -and $auth.Scheme -eq 'Bearer' -and $auth.Parameter) { return $auth.Parameter }
    }
    finally { $resp.Dispose() }
    throw 'Could not read the access token from the Graph session. Update Microsoft.Graph.Authentication and retry.'
}

function Invoke-MeasureGraph {
    <#
        One Graph request, as a hashtable. Throttling is followed: on 429, 502, 503 and 504 it waits as long as
        Retry-After asks (else longer each time, 5 minutes at most) and asks again, ten times at most. A 401
        takes a fresh token once. Anything else stops the script with Microsoft's message.

        With -Once, for a request that creates something, only an answer that says it was refused (429, 401) is
        followed by another try. No answer, or a 5xx, leaves open whether it was done: it returns nothing, and
        $script:Lost says why.
    #>
    param([Parameter(Mandatory)][string] $Method, [Parameter(Mandatory)][string] $Uri, [string] $Body, [switch] $Once)
    $renewed = $false
    for ($try = 1; ; $try++) {
        $call = @{ Method = $Method; Uri = $Uri; Headers = @{ Authorization = "Bearer $($script:Token)" }; SkipHttpErrorCheck = $true; TimeoutSec = 300 }
        if ($Body) { $call['Body'] = $Body; $call['ContentType'] = 'application/json' }
        $resp = $null; $failure = $null
        try { $resp = Invoke-WebRequest @call } catch { $failure = $_.Exception.Message }
        $status = if ($resp) { [int] $resp.StatusCode } else { 0 }
        if ($status -ge 200 -and $status -lt 300) {
            try { return (ConvertFrom-Json -InputObject ([string] $resp.Content) -AsHashtable) }
            catch { if (-not $Once) { throw }; $script:Lost = "an answer that could not be read (HTTP $status)"; return $null }
        }
        if ($Once -and ($status -eq 0 -or $status -ge 500)) {
            $script:Lost = if ($status) { "HTTP $status" } else { "no answer ($failure)" }
            return $null
        }
        if ($status -eq 401 -and -not $renewed -and -not $AccessToken) { $renewed = $true; $script:Token = Get-MeasureToken; continue }
        if (($status -in 0, 429, 502, 503, 504) -and $try -lt 10) {
            $wait = [Math]::Min(300, 5 * [Math]::Pow(2, $try - 1))
            if ($resp -and $resp.Headers.ContainsKey('Retry-After')) {
                $asked = 0
                if ([int]::TryParse([string] (@($resp.Headers['Retry-After'])[0]), [ref] $asked) -and $asked -ge 0) { $wait = [Math]::Min(900, $asked) }
            }
            $script:Waits++
            Write-Verbose ("HTTP {0} from {1}: waiting {2:N0} s (attempt {3})." -f $status, $Method, $wait, $try)
            Start-Sleep -Seconds $wait
            continue
        }
        $said = if ($resp) { ([string] $resp.Content) } else { $failure }
        if ($said -and $said.Length -gt 600) { $said = $said.Substring(0, 600) }
        throw "Microsoft Graph answered HTTP $status to $Method $(($Uri -split '\?')[0]): $said"
    }
}

function Find-MeasureSearch {
    <#
        The audit search with this name, or nothing. Looks a few times, -PollSeconds apart: a search just created
        can take a moment to be listed. Reads the whole list, 500 pages at most.
    #>
    param([Parameter(Mandatory)][string] $Name)
    for ($look = 1; $look -le 4; $look++) {
        Start-Sleep -Seconds $PollSeconds
        $next = "$($script:Base)/v1.0/security/auditLog/queries"
        for ($n = 1; $next -and $n -le 500; $n++) {
            $page = Invoke-MeasureGraph -Method GET -Uri $next
            foreach ($q in @($page['value'])) { if ($null -ne $q -and [string] (Get-RecordValue $q 'displayName') -ceq $Name) { return $q } }
            $next = if ($page.Contains('@odata.nextLink')) { [string] $page['@odata.nextLink'] } else { $null }
        }
    }
    return $null
}

$script:Waits = 0; $script:Lost = ''
if (-not $AccessToken) {
    if (-not $TenantId) { Write-Warning 'No -TenantId given: sign-in uses the account''s home tenant. Pass -TenantId to pin it.' }
    Connect-MeasureGraph
}
$script:Token = Get-MeasureToken

# Whole hours, ending at the start of this hour, as the load's searches do.
$now = [datetime]::UtcNow
$end = [datetime]::new($now.Year, $now.Month, $now.Day, $now.Hour, 0, 0, [DateTimeKind]::Utc)
$start = $end.AddDays(-$Days)
$stamp = "yyyy-MM-dd'T'HH:mm:ss'Z'"
# The end of the name is made up for this run, so that a search whose answer was lost can be told from any other.
$name = 'Service by site (measure) ' + $end.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) + 'Z ' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$body = [ordered]@{
    displayName         = $name
    filterStartDateTime = $start.ToString($stamp, [cultureinfo]::InvariantCulture)
    filterEndDateTime   = $end.ToString($stamp, [cultureinfo]::InvariantCulture)
} | ConvertTo-Json -Compress
$query = Invoke-MeasureGraph -Method POST -Uri "$($script:Base)/v1.0/security/auditLog/queries" -Body $body -Once
$queryId = if ($query) { [string] $query['id'] } else { '' }
if (-not $queryId) {
    # Sent again, the request could make a second search. Only the list says whether the first was made.
    if (-not $script:Lost) { $script:Lost = 'an answer without the search''s id' }
    Write-Warning "Microsoft Graph gave $($script:Lost) when asked to create the audit search. It may have created it: looking for it, not asking again."
    $query = $null; $unread = ''
    try { $query = Find-MeasureSearch -Name $name } catch { $unread = " The list of searches could not be read: $($_.Exception.Message)" }
    $queryId = if ($query) { [string] $query['id'] } else { '' }
    if (-not $queryId) { throw "Whether the audit search was created is not known: Microsoft Graph gave $($script:Lost), and no search named '$name' was found.$unread Nothing was counted. Look for that name among the tenant's audit searches before you run this again: another run creates another search, one more of the day's." }
    Write-Note 'It had created the search. Going on with it.'
}
Write-Note ("One audit search submitted, with no filter, over {0:yyyy-MM-dd HH:mm}Z to {1:yyyy-MM-dd HH:mm}Z ({2} day(s)). It is one of the day's searches." -f $start, $end, $Days)

# Microsoft runs the search; a wide one takes minutes to hours.
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$state = [string] $query['status']
while ($state -notin 'succeeded', 'failed', 'cancelled') {
    if ((Get-Date) -gt $deadline) { throw "The audit search did not finish in $TimeoutMinutes minutes (its state is '$state'). It is still Microsoft's to run: nothing was read. Run this again later with fewer -Days." }
    Start-Sleep -Seconds $PollSeconds
    $state = [string] (Invoke-MeasureGraph -Method GET -Uri "$($script:Base)/v1.0/security/auditLog/queries/$queryId")['status']
    Write-Verbose "The search is $state."
}
if ($state -ne 'succeeded') { throw "Microsoft ended the audit search as '$state'. Nothing was read. Run this again; a search that fails again may be too wide: give fewer -Days." }
Write-Note 'The search has finished. Reading its records.'

# Whether the search held more than Microsoft returns for one search: only the beta status says, where it answers.
$over = $false; $limit = $null
try {
    $beta = Invoke-MeasureGraph -Method GET -Uri "$($script:Base)/beta/security/auditLog/queries/$queryId"
    if ($beta.Contains('isRecordCountLimitExceeded') -and $beta['isRecordCountLimitExceeded']) { $over = $true }
    if ($beta.Contains('recordCountLimit')) { $limit = $beta['recordCountLimit'] }
}
catch { Write-Verbose "The beta status did not answer: $($_.Exception.Message)" }

$tally = New-ServiceBySiteTally
$next = "$($script:Base)/v1.0/security/auditLog/queries/$queryId/records?`$top=$PageSize"
$pages = 0; $stopped = $false
while ($next) {
    $page = Invoke-MeasureGraph -Method GET -Uri $next
    $pages++
    foreach ($record in @($page['value'])) {
        if ($null -eq $record) { continue }
        Add-ServiceBySiteRecord -Tally $tally -Record $record
        if ($MaxRecords -gt 0 -and $tally.Records -ge $MaxRecords) { $stopped = $true; break }
    }
    if ($stopped) { break }
    $next = if ($page.Contains('@odata.nextLink')) { [string] $page['@odata.nextLink'] } else { $null }
    if ($pages % 50 -eq 0) { Write-Note ("{0:N0} records read." -f $tally.Records) }
}

$report = Get-ServiceBySiteReport -Tally $tally
$report.Rows
Write-Host ''
Write-Host ("{0:N0} records read, over {1} day(s), in {2:N0} page(s){3}." -f $report.Records, $Days, $pages, $(if ($script:Waits) { ", after $($script:Waits) wait(s) Microsoft asked for" } else { '' }))
if ($stopped) { Write-Warning ("Reading stopped at -MaxRecords {0:N0}: the counts are of the first records returned, not of all." -f $MaxRecords) }
if ($over) { Write-Warning ("The search held more records than Microsoft returns for one search{0}: the counts are of the records returned, not of all. Run it again with fewer -Days." -f $(if ($limit) { " ($('{0:N0}' -f $limit))" } else { '' })) }
foreach ($line in $report.Verdict) { Write-Host $line }
