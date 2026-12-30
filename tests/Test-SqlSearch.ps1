#Requires -Version 7.2
<#
.SYNOPSIS
    Checks the search procedure's filters against records it writes itself: several workloads, several users, record
    types and a keyword, each against a plain count of the same records, and each page against its export.

.DESCRIPTION
    Installs the database into a scratch database on a SQL Server you name, writes -Rows made-up records straight
    into audit.AuditRecord (people at contoso.com over the last 30 days; no load or merge is run, so nothing here
    tests those), and calls app.usp_SearchAuditRecords as the site does. It creates a database named
    AuditSearchTest_<random> and drops it at the end unless -Keep is given. A database that exists is used as it is
    when it holds no record, and refused when it holds any: the test never deletes a record it did not write.

    It checks: a search without the new parameters answers as before; several sources, several users (as a JSON list)
    and record types each find what a plain count finds, alone and together; a keyword finds text anywhere in the
    record's JSON in any letter case, takes %, _ and [ as themselves, and is refused under 3 characters or over a
    time range longer than its limit; every filter's export holds as many rows as its page counts; the three ways
    the procedure reads (few, some and many matches) all run with the new filters; app.usp_ListRecordTypes lists what
    is held; and the site's role may run it.

    -Timing adds measurements and checks nothing by them: an export by a user name's start of two and of six
    letters, a keyword search, and the list of record types. Give -Rows 2000000 or more for numbers that mean
    something; a user's start has to match over 500,000 records to be read the way a large result is.

.EXAMPLE
    ./tests/Test-SqlSearch.ps1 -SqlServer localhost -TrustServerCertificate

.EXAMPLE
    ./tests/Test-SqlSearch.ps1 -SqlServer localhost -TrustServerCertificate -Rows 4000000 -Timing
#>
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = ('AuditSearchTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8)),
    [switch] $TrustServerCertificate,
    [switch] $Keep,
    [ValidateRange(5000, 50000000)] [int] $Rows = 20000,
    [switch] $Timing
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

function Open-TestConnection([string] $Catalog = $Database) {
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Catalog; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    $c.Open()
    return $c
}

function Invoke-TestSql {
    <# Runs one batch. Returns the first result set as rows, or with -Scalar the first value. #>
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [switch] $Scalar, [string] $Catalog = $Database, [int] $Timeout = 1800)
    $c = Open-TestConnection $Catalog
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $Timeout
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        if ($Scalar) { return $cmd.ExecuteScalar() }
        $t = [System.Data.DataTable]::new()
        $a = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        [void] $a.Fill($t)
        return , @($t.Rows)
    }
    finally { $c.Dispose() }
}

function Invoke-Search {
    <#
        Calls app.usp_SearchAuditRecords with the parameters given, by name, as the site does. Returns the rows it
        sent (counted as they arrive, never held), the count it gave, and the seconds it took. -Export asks for the
        first million rows and a count to a million, as the CSV export does.
    #>
    param([hashtable] $With = @{}, [switch] $Export, [switch] $Raw)
    $c = Open-TestConnection
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandType = 'StoredProcedure'; $cmd.CommandText = 'app.usp_SearchAuditRecords'; $cmd.CommandTimeout = 3600
        $all = @{ FromUtc = $from; ToUtc = $to }
        foreach ($k in $With.Keys) { $all[$k] = $With[$k] }
        if ($Export) { $all.PageSize = 1000000; $all.CountCap = 1000000 }
        if ($Raw) { $all.IncludeRaw = $true }
        foreach ($k in $all.Keys) { [void] $cmd.Parameters.AddWithValue('@' + $k, $all[$k]) }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = $cmd.ExecuteReader()
        $n = 0
        while ($r.Read()) { $n++ }
        [void] $r.NextResult(); [void] $r.Read()
        $counted = [int] $r['Matches']
        $r.Dispose()
        return [pscustomobject]@{ Rows = $n; Matches = $counted; Seconds = $sw.Elapsed.TotalSeconds }
    }
    finally { $c.Dispose() }
}

function Get-Refusal {
    <# The message the procedure refuses a search with (error 50140), or $null when it runs. #>
    param([hashtable] $With)
    try { [void] (Invoke-Search -With $With); return $null }
    catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        if ($e -is [System.Data.SqlClient.SqlException] -and $e.Number -eq 50140) { return $e.Message }
        throw
    }
}

function Get-Count([string] $Where, [datetime] $From = $from) {
    <# A plain count of the records in the time range that a condition holds for: what a search is checked against. #>
    $c = Open-TestConnection
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 1800
        $cmd.CommandText = "SELECT COUNT(*) FROM audit.AuditRecord AS a WHERE a.CreatedUtc >= @f AND a.CreatedUtc < @t AND ($Where)"
        $cmd.Parameters.Add('@f', [System.Data.SqlDbType]::DateTime2, 0).Value = $From   # DATETIME2(0), as the procedure takes it
        $cmd.Parameters.Add('@t', [System.Data.SqlDbType]::DateTime2, 0).Value = $to
        $cmd.Parameters['@f'].Scale = 0; $cmd.Parameters['@t'].Scale = 0
        return [int] $cmd.ExecuteScalar()
    }
    finally { $c.Dispose() }
}

$now = [datetime]::UtcNow
$from = $now.AddDays(-30).AddHours(-1)
$to = $now.AddHours(1)
$created = $false

try {
    $existed = [int] (Invoke-TestSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.databases WHERE name = @n' -Parameters @{ '@n' = $Database }) -gt 0
    $created = -not $existed
    Write-Host "Installing into $Database on $SqlServer"
    & (Join-Path $root 'Install-AuditSearch.ps1') -SqlServer $SqlServer -Database $Database -TrustServerCertificate:$TrustServerCertificate -RetentionDays 180 -OverrideIntakeLimit -OverrideReason 'A test that writes 30 days of records'
    if ([long] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT_BIG(*) FROM audit.AuditRecord') -gt 0) {
        throw "Database $Database already holds audit records. This test writes its own and never deletes: give it a database with none, or no -Database for a new one."
    }

    # ---- The records --------------------------------------------------------------------------------------------
    # 2,000 people whose names start with one of five pairs of letters (a fifth of the records each: ab, cd, ...),
    # then one of ten fours (abcdef... is a fiftieth). Four workloads, eight record types. Each record's JSON holds
    # "needle<0-999>", a backslash (CONTOSO\svc<0-6>, written \\ as JSON does), and one in 5,000 "Zebra 100% Crossing".
    Write-Host ("Writing {0:N0} records" -f $Rows)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-TestSql -Parameters @{ '@total' = $Rows } -Sql @'
SET NOCOUNT ON;
DECLARE @batch INT = 250000, @base INT = 0, @now DATETIME2(0) = DATEADD(MINUTE, -5, SYSUTCDATETIME());
WHILE @base < @total
BEGIN
    ;WITH d AS (SELECT v FROM (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9)) AS x (v)),
    n AS (SELECT CAST(a.v + 10 * b.v + 100 * c.v + 1000 * d.v + 10000 * e.v + 100000 * f.v + @base AS BIGINT) AS i
          FROM d AS a CROSS JOIN d AS b CROSS JOIN d AS c CROSS JOIN d AS d CROSS JOIN d AS e CROSS JOIN d AS f
          WHERE a.v + 10 * b.v + 100 * c.v + 1000 * d.v + 10000 * e.v + 100000 * f.v < CASE WHEN @total - @base < @batch THEN @total - @base ELSE @batch END),
    h AS (SELECT i, (i * 7919) % 100 AS s, ((i / 7) * 104729) % 2000 AS u, ((i / 3) * 15485863) % 500 AS site, ((i / 13) * 32452843) % 1000 AS k,
                 DATEADD(MILLISECOND, CAST(i % 1000 AS INT), DATEADD(SECOND, -CAST((i * 2147483629) % 2592000 AS INT), @now)) AS t FROM n),
    r AS (SELECT h.*, CASE WHEN s < 70 THEN 'SharePoint' WHEN s < 85 THEN 'PowerBI' WHEN s < 93 THEN 'Dataverse' ELSE 'PowerPlatform' END AS src,
                 CONCAT(CHOOSE(u % 5 + 1, 'ab', 'cd', 'ef', 'gh', 'ij'), CHOOSE((u / 5) % 10 + 1, 'cdef', 'klmn', 'opqr', 'stuv', 'wxyz', 'bbbb', 'cccc', 'dddd', 'eeee', 'ffff'),
                        RIGHT(CONCAT('000', u), 4), '@contoso.com') AS usr
          FROM h)
    INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, Service, UserType, UserId, ObjectId, ClientIp, ItemName, Location, ResultStatus, AuditDataGz, LoadId)
    SELECT r.t, CONCAT('r', RIGHT(CONCAT('000000000', r.i), 10)), r.src, x.rt, x.op, r.src, 'Regular', r.usr, x.obj,
           CONCAT('10.1.', r.k % 250, '.', r.site % 250), CONCAT('File', r.k, '.docx'), x.loc, 'Succeeded',
           COMPRESS(CAST(CONCAT(N'{"CreationTime":"', CONVERT(VARCHAR(19), r.t, 126), N'","Id":"r', r.i, N'","Operation":"', x.op, N'","UserId":"', r.usr,
                    N'","Workload":"', r.src, N'","ObjectId":"', x.obj,
                    N'","UserAgent":"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36","Account":"CONTOSO\\svc', r.k % 7,
                    N'","Note":"needle', r.k, CASE WHEN r.i % 5000 = 7 THEN N' Zebra 100% Crossing' ELSE N'' END, N'"',
                    CASE WHEN r.src = 'Dataverse' THEN CONCAT(N',"InstanceUrl":"https://org', r.site % 3, N'.crm.dynamics.com/","CrmOrganizationUniqueName":"unqorg', r.site % 3, N'","EntityName":"account"') ELSE N'' END,
                    N'}') AS NVARCHAR(MAX))), 1
    FROM r
    CROSS APPLY (SELECT CASE r.src WHEN 'SharePoint' THEN CHOOSE(r.k % 10 + 1, 'SharePointFileOperation', 'SharePointFileOperation', 'SharePointFileOperation', 'SharePointFileOperation', 'SharePointFileOperation',
                                                                'SharePointFileOperation', 'SharePoint', 'SharePoint', 'SharePointSharingOperation', 'SharePointListOperation')
                                   WHEN 'PowerBI' THEN 'PowerBIAudit' WHEN 'Dataverse' THEN 'CRM' ELSE CHOOSE(r.k % 2 + 1, 'PowerAppsApp', 'MicrosoftFlow') END AS rt,
                        CASE r.src WHEN 'SharePoint' THEN CHOOSE(r.k % 6 + 1, 'FileAccessed', 'FileModified', 'FileDownloaded', 'PageViewed', 'SharingSet', 'FileUploaded')
                                   WHEN 'PowerBI' THEN CHOOSE(r.k % 3 + 1, 'ViewReport', 'ExportReport', 'ShareReport') WHEN 'Dataverse' THEN CHOOSE(r.k % 2 + 1, 'Update', 'Retrieve')
                                   ELSE CHOOSE(r.k % 2 + 1, 'LaunchPowerApp', 'EditFlow') END AS op,
                        CASE r.src WHEN 'SharePoint' THEN CONCAT('https://contoso.sharepoint.com/sites/site', r.site, '/') WHEN 'PowerBI' THEN CONCAT('Workspace ', r.site % 20)
                                   WHEN 'Dataverse' THEN CONCAT('unqorg', r.site % 3) ELSE 'Contoso (default)' END AS loc,
                        CASE r.src WHEN 'SharePoint' THEN CONCAT('https://contoso.sharepoint.com/sites/site', r.site, '/Shared Documents/File', r.k, '.docx') ELSE CONCAT('obj', r.k) END AS obj) AS x;
    SET @base += @batch;
END;
INSERT INTO audit.OperationDaily (SourceKey, Operation, Day, Records)
SELECT SourceKey, Operation, CAST(CreatedUtc AS DATE), COUNT(*) FROM audit.AuditRecord GROUP BY SourceKey, Operation, CAST(CreatedUtc AS DATE);
'@ | Out-Null
    $total = Get-Count '1 = 1'
    Check ($total -eq $Rows) ("{0:N0} records written in {1:N0} s, all inside the time range searched" -f $total, $sw.Elapsed.TotalSeconds)

    # ---- As before ----------------------------------------------------------------------------------------------
    $all = Invoke-Search
    Check ($all.Rows -eq 50 -and $all.Matches -eq [Math]::Min($total, 10001)) 'a search with none of the new parameters returns a page and a count, as before'
    $one = Invoke-Search -With @{ SourceKey = 'PowerBI'; UserId = 'abcdef0000@contoso.com' } -Export
    Check ($one.Rows -eq (Get-Count "a.SourceKey = 'PowerBI' AND a.UserId = N'abcdef0000@contoso.com'") -and $one.Rows -eq $one.Matches) 'one source and one user, as an older site sends them, find what a plain count finds'

    # ---- Several sources ----------------------------------------------------------------------------------------
    $want = Get-Count "a.SourceKey IN ('PowerBI', 'Dataverse')"
    $got = Invoke-Search -With @{ SourceKeys = 'PowerBI, Dataverse' } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("several sources: {0:N0} records, the export holds them all and the count agrees" -f $want)
    $page = Invoke-Search -With @{ SourceKeys = 'PowerBI,Dataverse'; CountCap = 1000000 }
    Check ($page.Matches -eq $want -and $page.Rows -eq [Math]::Min(50, $want)) 'several sources: the page counts what the export holds'
    Check ((Invoke-Search -With @{ SourceKeys = 'PowerBI,Dataverse'; SourceKey = 'SharePoint' } -Export).Rows -eq 0) 'a source and a list that leaves it out find nothing: both must hold'
    Check ((Invoke-Search -With @{ SourceKeys = 'Nowhere' } -Export).Rows -eq 0) 'a source that does not exist finds nothing'

    # ---- Several users ------------------------------------------------------------------------------------------
    $users = 'abcdef0000@contoso.com', 'CDKLMN0006@contoso.com', 'ijcdef0004@contoso.com'
    $want = Get-Count "a.UserId IN (N'abcdef0000@contoso.com', N'cdklmn0006@contoso.com', N'ijcdef0004@contoso.com')"
    $got = Invoke-Search -With @{ UserIds = ($users | ConvertTo-Json -Compress) } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("several users, in any letter case: {0:N0} records, the export holds them all and the count agrees" -f $want)
    $page = Invoke-Search -With @{ UserIds = ($users | ConvertTo-Json -Compress); CountCap = 1000000; WithFacets = $true }
    Check ($page.Matches -eq $want) 'several users: the page, with its counts beside it, counts what the export holds'
    $want2 = Get-Count "a.UserId IN (N'abcdef0000@contoso.com', N'cdklmn0006@contoso.com') AND a.SourceKey IN ('SharePoint', 'PowerBI') AND a.RecordType IN ('SharePoint', 'PowerBIAudit')"
    $got = Invoke-Search -With @{ UserIds = '["abcdef0000@contoso.com","cdklmn0006@contoso.com"," ",""]'; SourceKeys = 'SharePoint,PowerBI'; RecordTypes = 'SharePoint,PowerBIAudit' } -Export
    Check ($want2 -gt 0 -and $got.Rows -eq $want2 -and $got.Matches -eq $want2) ("several users, sources and record types together: {0:N0} records" -f $want2)
    Check ((Get-Refusal @{ UserIds = 'abcdef0000@contoso.com' }) -like '*JSON list*') 'users not given as a JSON list are refused with the reason'
    Check ((Get-Refusal @{ UserIds = ((0..200 | ForEach-Object { "u$_@contoso.com" }) | ConvertTo-Json -Compress) }) -like '*at most 200 users*') 'more than 200 users are refused with the reason'
    Check ((Invoke-Search -With @{ UserIds = '[]' }).Matches -eq $all.Matches) 'an empty list of users is no filter'
    $start = Invoke-Search -With @{ UserId = 'abcdef*' } -Export
    Check ($start.Rows -eq (Get-Count "a.UserId LIKE N'abcdef%'") -and $start.Rows -eq $start.Matches) ("the start of a user name (abcdef*): {0:N0} records, the export holds them all" -f $start.Rows)

    # ---- Record types -------------------------------------------------------------------------------------------
    $want = Get-Count "a.RecordType IN ('SharePointSharingOperation', 'CRM')"
    $got = Invoke-Search -With @{ RecordTypes = 'SharePointSharingOperation, crm' } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("record types: {0:N0} records, the export holds them all and the count agrees" -f $want)
    $want = Get-Count "a.RecordType = 'SharePointListOperation' AND a.Operation = 'FileModified'"
    $got = Invoke-Search -With @{ RecordTypes = 'SharePointListOperation'; SourceKey = 'SharePoint'; Operations = 'FileModified' } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("a record type with a source and an activity: {0:N0} records" -f $want)
    Check ((Invoke-Search -With @{ RecordTypes = 'CRM'; SourceKey = 'SharePoint' } -Export).Rows -eq 0) 'a record type of another source finds nothing'
    $listed = Invoke-TestSql -Sql 'EXEC app.usp_ListRecordTypes'
    $held = Invoke-TestSql -Sql 'SELECT SourceKey, RecordType, COUNT_BIG(*) AS Records FROM audit.AuditRecord GROUP BY SourceKey, RecordType ORDER BY SourceKey, RecordType'
    $same = $listed.Count -eq $held.Count -and $listed.Count -eq 8
    for ($i = 0; $same -and $i -lt $listed.Count; $i++) { $same = $listed[$i].SourceKey -eq $held[$i].SourceKey -and $listed[$i].RecordType -eq $held[$i].RecordType -and $listed[$i].Records -eq $held[$i].Records }
    Check $same 'app.usp_ListRecordTypes lists each source''s record types with the records held of each'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.database_permissions AS p WHERE p.major_id = OBJECT_ID(N'app.usp_ListRecordTypes') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'AuditSearchWebApp') AND p.permission_name = 'EXECUTE' AND p.state = 'G'") -eq 1) 'the site''s role may run app.usp_ListRecordTypes'

    # ---- Keyword ------------------------------------------------------------------------------------------------
    $json = "CAST(DECOMPRESS(a.AuditDataGz) AS NVARCHAR(MAX))"
    $want = Get-Count "$json LIKE N'%needle123""%'"
    $got = Invoke-Search -With @{ Keyword = 'NEEDLE123"' } -Export -Raw
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("a keyword, in any letter case: {0:N0} records, the export holds them all and the count agrees" -f $want)
    $want = Get-Count "$json LIKE N'%Zebra 100[%] Crossing%'"
    Check ($want -gt 0 -and (Invoke-Search -With @{ Keyword = ' zebra 100% crossing ' } -Export).Rows -eq $want) ("a keyword of several words with a % in it: {0:N0} records; % is itself, not 'anything'" -f $want)
    Check ((Invoke-Search -With @{ Keyword = 'zebra_100' } -Export).Rows -eq 0 -and (Invoke-Search -With @{ Keyword = 'needle[1-9]23' } -Export).Rows -eq 0) '_ and [ in a keyword are themselves too'
    $want = Get-Count "$json LIKE N'%CONTOSO\\svc3%'"
    Check ($want -gt 0 -and (Invoke-Search -With @{ Keyword = 'contoso\\svc3' } -Export).Rows -eq $want) ("a backslash, written as the JSON writes it (\\): {0:N0} records" -f $want)
    $want = Get-Count "$json LIKE N'%needle5%' AND a.SourceKey IN ('Dataverse', 'PowerBI') AND a.UserId LIKE N'ab%'"
    $got = Invoke-Search -With @{ Keyword = 'needle5'; SourceKeys = 'Dataverse,PowerBI'; UserId = 'ab*' } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("a keyword with sources and the start of a user name: {0:N0} records" -f $want)
    $want = Get-Count "$json LIKE N'%svc1%' AND a.UserId IN (N'abcdef0000@contoso.com', N'cdklmn0006@contoso.com', N'efopqr0012@contoso.com')"
    $got = Invoke-Search -With @{ Keyword = 'SVC1'; UserIds = '["abcdef0000@contoso.com","cdklmn0006@contoso.com","efopqr0012@contoso.com"]' } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Matches -eq $want) ("a keyword with several users: {0:N0} records" -f $want)
    Check ((Get-Refusal @{ Keyword = 'ab' }) -like '*at least 3 characters*') 'a keyword under 3 characters is refused with the reason'
    Check ((Get-Refusal @{ Keyword = 'needle'; KeywordMaxDays = 7 }) -like '*at most 7 days*') 'a keyword over a time range longer than its limit is refused with the reason'
    Check ($null -eq (Get-Refusal @{ Keyword = 'needle1'; KeywordMaxDays = 7; FromUtc = $now.AddDays(-6); ToUtc = $now.AddYears(5) })) 'a keyword''s time range is measured up to now, not to an End in the future'
    Check ((Get-Refusal @{ Keyword = 'needle1'; FromUtc = $now.AddDays(-40) }) -like '*at most 31 days*') 'the limit is 31 days when none is given'
    $want = Get-Count "$json LIKE N'%needle1%'" -From $now.AddDays(-6)
    $got = Invoke-Search -With @{ Keyword = 'needle1'; KeywordMaxDays = 7; FromUtc = $now.AddDays(-6) } -Export
    Check ($want -gt 0 -and $got.Rows -eq $want -and $got.Rows -eq $got.Matches) ("a keyword inside its limit runs: {0:N0} records" -f $got.Rows)

    # ---- The three ways the procedure reads ------------------------------------------------------------------------
    # Few (the first look holds every match), some (counted, then the newest by a sort) and many (the table read
    # backward) are chosen by how many match against @Probe and @SortMax: set small here to reach each.
    $want = Get-Count "a.SourceKey IN ('SharePoint', 'PowerBI') AND a.RecordType IN ('SharePointFileOperation', 'PowerBIAudit')"
    foreach ($way in @(@{ Name = 'few'; Probe = 1000000; SortMax = 1000000 }, @{ Name = 'some'; Probe = 100; SortMax = 1000000 }, @{ Name = 'many'; Probe = 100; SortMax = 100 })) {
        $got = Invoke-Search -With @{ SourceKeys = 'SharePoint,PowerBI'; RecordTypes = 'SharePointFileOperation,PowerBIAudit'; Probe = $way.Probe; SortMax = $way.SortMax; WithFacets = $true; PageSize = 1000000; CountCap = 1000000 }
        Check ($got.Rows -eq $want -and $got.Matches -eq $want) ("read as '{0}' matches: sources and record types return all {1:N0} records, with the counts beside them" -f $way.Name, $want)
    }
    $want = Get-Count "a.UserId IN (N'abcdef0000@contoso.com', N'cdklmn0006@contoso.com')"
    foreach ($way in @(@{ Name = 'few'; CountCap = 1000000 }, @{ Name = 'many'; CountCap = 1 })) {
        # A keyword keeps as many matches as its count goes to, so it is read as 'few', or past that as 'many'.
        $got = Invoke-Search -With @{ Keyword = 'needle'; UserIds = '["abcdef0000@contoso.com","cdklmn0006@contoso.com"]'; PageSize = 1000000; CountCap = $way.CountCap; Probe = 1; SortMax = 1 }
        Check ($want -gt 2 -and $got.Rows -eq $want) ("read as '{0}' matches: a keyword with several users returns all {1:N0} records" -f $way.Name, $want)
    }

    # ---- Measurements (nothing is checked by them) ----------------------------------------------------------------
    if ($Timing) {
        Write-Host ''
        Write-Host ("Measured on {0:N0} records, {1} core(s). Each is run twice; the second time is given." -f $total, [Environment]::ProcessorCount)
        function Measure-Search([string] $Name, [hashtable] $With, [switch] $Raw) {
            [void] (Invoke-Search -With $With -Export -Raw:$Raw)
            $r = Invoke-Search -With $With -Export -Raw:$Raw
            Write-Host ("  {0,-58} {1,9:N0} rows  {2,7:N1} s  {3,9:N0} rows/s" -f $Name, $r.Rows, $r.Seconds, ($r.Rows / [Math]::Max($r.Seconds, 0.001)))
        }
        Measure-Search 'export, user name starts with two letters (ab*)' @{ UserId = 'ab*' }
        Measure-Search 'export, user name starts with six letters (abcdef*)' @{ UserId = 'abcdef*' }
        Measure-Search 'export, one user' @{ UserId = 'abcdef0000@contoso.com' }
        Measure-Search 'export, three users' @{ UserIds = ($users | ConvertTo-Json -Compress) }
        Measure-Search 'export, two sources' @{ SourceKeys = 'PowerBI,Dataverse' }
        Measure-Search 'export, one record type' @{ RecordTypes = 'SharePointSharingOperation' }
        $read = Get-Count '1 = 1'
        [void] (Invoke-Search -With @{ Keyword = 'needle123"' } -Export)
        $k = Invoke-Search -With @{ Keyword = 'needle123"' } -Export
        Write-Host ("  {0,-58} {1,9:N0} rows  {2,7:N1} s  {3,9:N0} records read/s" -f 'keyword over every record of 30 days', $k.Rows, $k.Seconds, ($read / [Math]::Max($k.Seconds, 0.001)))
        $read = Get-Count "a.SourceKey = 'Dataverse'"
        $k = Invoke-Search -With @{ Keyword = 'needle123"'; SourceKey = 'Dataverse' } -Export
        Write-Host ("  {0,-58} {1,9:N0} rows  {2,7:N1} s  {3,9:N0} records read/s" -f 'keyword over one source of 30 days', $k.Rows, $k.Seconds, ($read / [Math]::Max($k.Seconds, 0.001)))
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        [void] (Invoke-TestSql -Sql 'EXEC app.usp_ListRecordTypes')
        Write-Host ("  {0,-58} {1,27:N2} s" -f 'the list of record types (app.usp_ListRecordTypes)', $sw.Elapsed.TotalSeconds)
    }
}
finally {
    if ($Keep -or -not $created) { Write-Host "Database $Database is left in place." }
    else {
        try { Invoke-TestSql -Catalog 'master' -Sql "IF DB_ID(N'$Database') IS NOT NULL BEGIN ALTER DATABASE [$Database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Database]; END" | Out-Null }
        catch { Write-Warning "Could not drop ${Database}: $($_.Exception.Message)" }
    }
}

if ($failed -gt 0) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.'
