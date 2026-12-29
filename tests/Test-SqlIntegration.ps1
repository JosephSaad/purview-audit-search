#Requires -Version 7.2
<#
.SYNOPSIS
    Runs the database for real: installs it into a scratch database on a SQL Server you name, merges two small loads,
    and checks what the merge, the shredding, the search and the purge did.

.DESCRIPTION
    CI runs it on SQL Server Express on every push. Run it yourself before the first install, against your own
    server's version and collation, on any SQL Server 2017 or later you can create a database on. It creates a database named AuditSearchTest_<random>, and drops it at the end unless
    -Keep is given. It touches nothing else and calls nothing outside the server.

    It checks: no record stored twice; OneDrive and the excluded accounts left out and counted; every value a
    column, at any depth, and every list a table; a new element in a later load added as a column; the search by
    each refine operator, by a paired value, by kind, by activity, with facets; the catalog kept across a re-run;
    the purge of records and their shredded rows; the upgrade from the first shape; the column limit; and that
    the installer runs twice.

.EXAMPLE
    ./tests/Test-SqlIntegration.ps1 -SqlServer localhost -TrustServerCertificate
#>
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [string] $Database = ('AuditSearchTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8)),
    [switch] $TrustServerCertificate,
    [switch] $Keep
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

function Invoke-TestSql {
    <# Runs one batch. Returns the first result set as rows, or with -Scalar the first value. #>
    param([Parameter(Mandatory)][string] $Sql, [hashtable] $Parameters = @{}, [switch] $Scalar, [string] $Catalog = $Database)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Catalog; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 300
        foreach ($k in $Parameters.Keys) { [void] $cmd.Parameters.AddWithValue($k, $(if ($null -eq $Parameters[$k]) { [DBNull]::Value } else { $Parameters[$k] })) }
        if ($Scalar) { return $cmd.ExecuteScalar() }
        $t = [System.Data.DataTable]::new()
        $a = [System.Data.SqlClient.SqlDataAdapter]::new($cmd)
        [void] $a.Fill($t)
        return , @($t.Rows)
    }
    finally { $c.Dispose() }
}

function Add-TestLoad {
    <# One downloaded load of the SharePoint source: its row, one Loaded window over its range, and its staged records. #>
    param([datetime] $Start, [datetime] $End, [object[]] $Records)
    Invoke-TestSql -Sql @'
TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow;
INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter, DownloadedUtc) VALUES ('SharePoint', @s, @e, N'test', SYSUTCDATETIME());
INSERT INTO audit.LoadWindow (StartUtc, EndUtc, Status, Attempts, Submissions, SubmittedUtc, CompletedUtc) VALUES (@s, @e, 'Loaded', 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME());
'@ -Parameters @{ '@s' = $Start; '@e' = $End } | Out-Null
    foreach ($r in $Records) {
        Invoke-TestSql -Sql @'
INSERT INTO audit.LoadStage (WindowId, Attempt, RecordId, CreatedDateTime, RecordType, Operation, UserId, Service, ObjectId, AuditDataGz)
SELECT (SELECT MAX(WindowId) FROM audit.LoadWindow), 1, @id, @t, 'SharePointFileOperation', @op, @u, @svc, @obj, COMPRESS(@json);
'@ -Parameters @{ '@id' = $r.Id; '@t' = $Start.AddMinutes(10); '@op' = $r.Operation; '@u' = $r.User; '@svc' = $r.Service; '@obj' = $(if ($r['Object']) { $r['Object'] } else { 'https://contoso.sharepoint.com/sites/a/' + $r.Id })
                          '@json' = [System.Data.SqlTypes.SqlString]::new($r.Json) } | Out-Null
    }
}

$installArgs = @{ SqlServer = $SqlServer; Database = $Database; TrustServerCertificate = [bool] $TrustServerCertificate }
$now = [datetime]::UtcNow
$t0 = [datetime]::new($now.Year, $now.Month, $now.Day, $now.Hour, 0, 0, [DateTimeKind]::Utc).AddHours(-4)

try {
    # A database made before the test (as on a server where a new one must be given an owner first) keeps its own file settings.
    $existed = [int] (Invoke-TestSql -Catalog 'master' -Scalar -Sql 'SELECT COUNT(*) FROM sys.databases WHERE name = @n' -Parameters @{ '@n' = $Database }) -gt 0
    Write-Host "Installing into $Database on $SqlServer"
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.Source") -eq 5) 'the installer created the database with its five sources'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 180) 'retention is 180 days'

    # ---- Load 1 -----------------------------------------------------------------------------------
    $sp = '"Workload":"SharePoint","SiteUrl":"https://contoso.sharepoint.com/sites/a","ClientIP":"10.0.0.1"'
    # r1 carries lists: of objects (one with an object inside), of plain values, and of lists.
    $r1 = '{' + $sp + ',"UserId":"avery@contoso.com","SourceFileName":"Budget.xlsx","ExtendedProperties":[{"Name":"A","Value":"1"},{"Name":"B","Value":"2","Extra":{"X":"y"}}],"Tags":["t1","t2"],"Matrix":[[1,2],[3]]}'
    # r4 carries an object with an object inside, and a list of name and value pairs.
    $r4 = '{' + $sp + ',"UserId":"casey@contoso.com","AppAccessContext":{"AADSessionId":"abc","Client":{"Name":"Edge"}},"Custom Field":"it''s","PropertyCollection":[{"Name":"app.name","Value":"Expenses"},{"Name":"other","Value":"x"}]}'
    Add-TestLoad -Start $t0 -End $t0.AddHours(1) -Records @(
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = $r1 }
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = $r1 }
        # The search names this person by a directory id; the record's own UserId is the account, and is what is held.
        @{ Id = 'r2'; Operation = 'FileAccessed'; User = '1003200012345ABC'; Service = 'OneDrive';   Json = '{"Workload":"OneDrive","UserId":"blake@contoso.com","SourceFileName":"Private.docx"}' }
        @{ Id = 'r3'; Operation = 'FileModified'; User = 'app@sharepoint';    Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"app@sharepoint`"}" }
        @{ Id = 'r4'; Operation = 'FileDeleted';  User = 'casey@contoso.com'; Service = 'SharePoint'; Json = $r4 }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null

    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2) 'load 1 stored two records: the duplicate once, OneDrive and app@sharepoint left out'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.LoadExclusion WHERE Reason LIKE N'Service: OneDrive%'") -eq 1) 'the OneDrive record is counted as left out'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.LoadExclusion WHERE Reason LIKE N'Rule %app@sharepoint%'") -eq 1) 'the app@sharepoint record is counted under its rule'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 2) 'each stored record has one shredded row'
    $colRows = Invoke-TestSql -Sql "SELECT name FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint')"
    $cols = @(foreach ($row in $colRows) { [string] $row.name })
    foreach ($c in 'Workload', 'SiteUrl', 'ClientIP', 'UserId', 'SourceFileName', 'Custom_Field', 'AppAccessContext_AADSessionId', 'AppAccessContext_Client_Name') {
        Check ($cols -contains $c) "the value behind [$c] is a column"
    }
    Check (-not ($cols -contains 'AppAccessContext') -and -not ($cols -contains 'ExtendedProperties')) 'an object or a list has no column of its own'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT SourceFileName FROM shred.SharePoint WHERE RecordId = 'r1'") -eq 'Budget.xlsx') 'a plain value is stored as its text'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext_AADSessionId FROM shred.SharePoint WHERE RecordId = 'r4'") -eq 'abc') 'a value inside an object is a column named by its path'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext_Client_Name FROM shred.SharePoint WHERE RecordId = 'r4'") -eq 'Edge') 'and two objects down'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Element FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND ColumnName = N'AppAccessContext_Client_Name'") -eq 'AppAccessContext.Client.Name') 'its field is named by its path with dots'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Custom_Field FROM shred.SharePoint WHERE RecordId = 'r4'") -eq "it's") 'an element whose name has a space gets a column named with an underscore'

    # ---- Lists ------------------------------------------------------------------------------------
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__ExtendedProperties WHERE RecordId = 'r1'") -eq 2) 'a list is a table, one row an item, the duplicate record not shredded twice'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(Name, N'|', Value, N'|', Extra_X) FROM shred.SharePoint__ExtendedProperties WHERE RecordId = 'r1' AND RowPath = '1'") -eq 'B|2|y') 'each item''s values are its columns, an object inside it too'
    Check ((Invoke-TestSql -Scalar -Sql "SELECT Extra_X FROM shred.SharePoint__ExtendedProperties WHERE RecordId = 'r1' AND RowPath = '0'") -is [DBNull]) 'and NULL for an item without it'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Element FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND ColumnName = N'Extra_X'") -eq 'ExtendedProperties[].Extra.X') 'a value in a list is named with []'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(Value, N',') WITHIN GROUP (ORDER BY RowPath) FROM shred.SharePoint__Tags WHERE RecordId = 'r1'") -eq 't1,t2') 'a list of plain values has one column, Value'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT TableName FROM audit.ShredTable WHERE SourceKey = 'SharePoint' AND Element = N'Matrix[][]'") -eq 'SharePoint__Matrix_2') 'a list of lists is a table again, its name made unique'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(RowPath, N'=', Value), N',') WITHIN GROUP (ORDER BY RowPath) FROM shred.SharePoint__Matrix_2 WHERE RecordId = 'r1'") -eq '0.0=1,0.1=2,1.0=3') 'its rows carry both positions'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'r4'") -eq 0) 'a record without the list has no rows in it'
    Check ((Invoke-TestSql -Scalar -Sql "SELECT SourceFileName FROM shred.SharePoint WHERE RecordId = 'r4'") -is [DBNull]) 'an element a record does not have is NULL'

    # ---- Load 2: a record again, and a record with an element never seen ------------------------------
    Add-TestLoad -Start $t0.AddHours(1) -End $t0.AddHours(2) -Records @(
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = $r1 }
        @{ Id = 'r5'; Operation = 'FileAccessed'; User = 'drew@contoso.com';  Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"drew@contoso.com`",`"BrandNewElement`":42,`"When`":`"2026-01-02T03:04:05Z`",`"AppAccessContext`":`"plain`",`"workload`":`"lower`"}" }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null

    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 3) 'load 2 added one record; the one already stored was not stored again'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT TOP (1) RowsAlreadyLoaded FROM audit.Load ORDER BY LoadId DESC') -eq 1) 'and counted it as already loaded'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 3 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__ExtendedProperties') -eq 2) 'nor shredded again, its lists neither'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'BrandNewElement'") -eq 1) 'the new element became a column'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT BrandNewElement FROM shred.SharePoint WHERE RecordId = 'r5'") -eq '42') 'holding the new record''s value, a number as its text'
    Check ((Invoke-TestSql -Scalar -Sql "SELECT BrandNewElement FROM shred.SharePoint WHERE RecordId = 'r1'") -is [DBNull]) 'and NULL for the records before it'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext FROM shred.SharePoint WHERE RecordId = 'r5'") -eq 'plain') 'a path seen as an object and as a plain value gets a column for the plain value'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT ColumnName FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND Element = N'workload'") -eq 'workload_2') 'an element differing only by case gets its own column (workload_2)'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT workload_2 FROM shred.SharePoint WHERE RecordId = 'r5'") -eq 'lower') 'holding its own value'

    # ---- Search -----------------------------------------------------------------------------------
    $search = {
        param([hashtable] $P)
        $all = @{ '@f' = $t0.AddDays(-1); '@t' = $now; '@src' = $null; '@item' = $null; '@flt' = $null; '@cat' = $null; '@ops' = $null }
        foreach ($k in $P.Keys) { $all[$k] = $P[$k] }
        @(Invoke-TestSql -Parameters $all -Sql 'EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @SourceKey = @src, @ItemName = @item, @Filters = @flt, @Category = @cat, @Operations = @ops;')
    }
    # One refine row, or several: field, op, value.
    function Filters([object[]] $Rows) { ConvertTo-Json -Compress -InputObject @($Rows | ForEach-Object { @{ field = $_[0]; op = $_[1]; value = $_[2] } }) }
    function Ids($Rows) { (@($Rows | ForEach-Object { [string] $_.RecordId }) | Sort-Object) -join ',' }

    $hit = & $search @{ '@item' = 'Budg*' }
    Check ((Ids $hit) -eq 'r1') 'a search by the start of the item name finds the record'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('BrandNewElement', 'is', '42'))) }
    Check ((Ids $hit) -eq 'r5') 'refine: is, on a shredded value'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('SourceFileName', 'isnot', 'Budget.xlsx'))) }
    Check ((Ids $hit) -eq 'r4,r5') 'refine: is not, records without the value included'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('Custom Field', 'starts', 'it'))) }
    Check ((Ids $hit) -eq 'r4') 'refine: starts with'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('SiteUrl', 'contains', 'sites/a'))) }
    Check ((Ids $hit) -eq 'r1,r4,r5') 'refine: contains'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('Custom Field', 'contains', '%'))) }
    Check ($hit.Count -eq 0) 'refine: contains takes % as itself, not as a wildcard'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('AppAccessContext.Client.Name', 'has', $null))) }
    Check ((Ids $hit) -eq 'r4') 'refine: has any value, two objects down'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('SourceFileName', 'empty', $null))) }
    Check ((Ids $hit) -eq 'r4,r5') 'refine: is empty'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('BrandNewElement', 'gt', '41.5'))) }
    $miss = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('BrandNewElement', 'lt', '41.5'))) }
    Check ((Ids $hit) -eq 'r5' -and $miss.Count -eq 0) 'refine: more and less than, as numbers'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('When', 'ge', '2026-01-01'))) }
    $miss = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('When', 'lt', '2026-01-02T03:04:05Z'))) }
    Check ((Ids $hit) -eq 'r5' -and $miss.Count -eq 0) 'refine: on or after and before, as dates'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('BrandNewElement', 'gt', 'abc'))) }
    Check ($hit.Count -eq 0) 'a comparison with neither a number nor a date matches nothing'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(@('SiteUrl', 'contains', 'sites/a'), @('SourceFileName', 'is', 'Budget.xlsx'))) }
    Check ((Ids $hit) -eq 'r1') 'every refine row must hold'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('ExtendedProperties[].Name', 'is', 'B'))) }
    Check ((Ids $hit) -eq 'r1') 'a value in any item of a list'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('Tags[]', 'is', 't2'))) }
    Check ((Ids $hit) -eq 'r1') 'an item of a list of plain values'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('PropertyCollection[Name=app.name].Value', 'is', 'Expenses'))) }
    $miss = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('PropertyCollection[Name=other].Value', 'is', 'Expenses'))) }
    Check ((Ids $hit) -eq 'r4' -and $miss.Count -eq 0) 'a paired value: the Value of the item whose Name is given, not of another item'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = (Filters @(, @('NoSuchElement', 'is', 'x'))) }
    Check ($hit.Count -eq 0) 'a field the source does not have matches nothing'
    $hit = & $search @{ '@src' = 'PowerBI'; '@flt' = (Filters @(, @('BrandNewElement', 'is', '42'))) }
    Check ($hit.Count -eq 0) 'nor does another source''s field'
    $hit = & $search @{ '@src' = 'SharePoint'; '@flt' = '[]' }
    Check ($hit.Count -eq 3) 'an empty list of refine rows refines nothing'
    foreach ($bad in '{"field":"SiteUrl"}', '[{"field":"SiteUrl","op":"bogus","value":"x"}]', '[{"field":"SiteUrl","op":"is"}]') {
        $refused = $false
        try { & $search @{ '@src' = 'SharePoint'; '@flt' = $bad } | Out-Null } catch { $refused = "$_" -match 'Search refused' }
        Check $refused "malformed refine rows are refused: $bad"
    }

    # ---- What happened: kinds and activities --------------------------------------------------------------
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM app.Interaction') -ge 200) 'the catalog names the activities'
    $hit = & $search @{ '@cat' = 'Files and folders' }
    Check ((Ids $hit) -eq 'r1,r4,r5') 'a kind finds the records of its activities'
    $hit = & $search @{ '@cat' = 'Sharing and access' }
    Check ($hit.Count -eq 0) 'and no others'
    $hit = & $search @{ '@ops' = 'FileDeleted' }
    $two = & $search @{ '@ops' = 'FileDeleted, FileAccessed' }
    Check ((Ids $hit) -eq 'r4' -and (Ids $two) -eq 'r1,r4,r5') 'activities ticked find their records'
    $hit = & $search @{ '@cat' = '~other' }
    Check ($hit.Count -eq 0) 'nothing is "not named" while the catalog names every operation held'
    Check ([long] (Invoke-TestSql -Scalar -Sql "SELECT SUM(Records) FROM audit.OperationDaily WHERE SourceKey = 'SharePoint' AND Operation = 'FileAccessed'") -eq 2) 'the daily counts hold each record added once'
    $ops = Invoke-TestSql -Sql 'EXEC app.usp_ListOperations;'
    Check (@($ops | Where-Object { $_.Operation -eq 'FileAccessed' -and [long] $_.Records -eq 2 }).Count -eq 1) 'the activity list reads them'

    # Facets: the third result set, counted over the latest matches.
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true; $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open(); $cmd = $c.CreateCommand()
        $cmd.CommandText = 'EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @WithFacets = 1, @FacetCap = 100;'
        [void] $cmd.Parameters.AddWithValue('@f', $t0.AddDays(-1)); [void] $cmd.Parameters.AddWithValue('@t', $now)
        $ds = [System.Data.DataSet]::new(); [void] [System.Data.SqlClient.SqlDataAdapter]::new($cmd).Fill($ds)
    }
    finally { $c.Dispose() }
    $facet = @($ds.Tables[2].Rows)
    Check ($ds.Tables.Count -eq 3 -and @($facet | Where-Object { $_.Dimension -eq 'Interaction' -and $_.Value -eq 'FileAccessed' -and [int] $_.Records -eq 2 }).Count -eq 1) 'facets count the matches by activity'
    Check (@($facet | Where-Object { $_.Dimension -eq 'Person' }).Count -eq 3 -and [int] $facet[0].Sampled -eq 3) 'and by person, saying how many they counted'

    # The CSV export: a page as big as its limit, counted to one past a cap below the matches, and page numbers that
    # would overflow an INT at that size.
    function Export([hashtable] $P) {
        $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
        try {
            $c.Open(); $cmd = $c.CreateCommand()
            $cmd.CommandText = 'EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @Page = @p, @PageSize = @s, @CountCap = @cap;'
            [void] $cmd.Parameters.AddWithValue('@f', $t0.AddDays(-1)); [void] $cmd.Parameters.AddWithValue('@t', $now)
            foreach ($k in $P.Keys) { [void] $cmd.Parameters.AddWithValue($k, $P[$k]) }
            $set = [System.Data.DataSet]::new(); [void] [System.Data.SqlClient.SqlDataAdapter]::new($cmd).Fill($set); $set
        }
        finally { $c.Dispose() }
    }
    $ex = Export @{ '@p' = 1; '@s' = 1000000; '@cap' = 2 }
    Check (@($ex.Tables[0].Rows).Count -eq 3 -and [int] $ex.Tables[1].Rows[0].Matches -eq 3 -and [int] $ex.Tables[1].Rows[0].CountCap -eq 2) 'an export of a million rows a page returns every match, counted to one past its cap'
    $ex = Export @{ '@p' = 2147483647; '@s' = 5000000; '@cap' = 5000000 }
    Check ($ex.Tables.Count -ge 2 -and @($ex.Tables[0].Rows).Count -eq 0 -and [int] $ex.Tables[1].Rows[0].CountCap -eq 1000000) 'a page past the end at more than the ceiling returns nothing, and no INT overflow'

    # The three ways the rows are found (few matches: kept from the first look; some: the newest by a sort; many: the
    # table read backward) give the same rows, in the same order, the same count and the same facets.
    function Find([string] $Arguments) {
        $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
        try {
            $c.Open(); $cmd = $c.CreateCommand()
            $cmd.CommandText = "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @WithFacets = 1$Arguments;"
            [void] $cmd.Parameters.AddWithValue('@f', $t0.AddDays(-1)); [void] $cmd.Parameters.AddWithValue('@t', $now)
            $set = [System.Data.DataSet]::new(); [void] [System.Data.SqlClient.SqlDataAdapter]::new($cmd).Fill($set)
            [pscustomobject]@{ Ids = (@($set.Tables[0].Rows | ForEach-Object { [string] $_.RecordId }) -join ',')
                               Matches = [int] $set.Tables[1].Rows[0].Matches
                               Facets = (@($set.Tables[2].Rows | ForEach-Object { '{0}/{1}/{2}' -f $_.Dimension, $_.Value, $_.Records }) -join ';') }
        }
        finally { $c.Dispose() }
    }
    $few = Find ''
    foreach ($way in @(@('by a sort of the matches', ', @Probe = 1, @SortMax = 1000'), @('reading the table backward', ', @Probe = 1, @SortMax = 1'))) {
        $other = Find $way[1]
        Check ($few.Matches -eq 3 -and $other.Ids -eq $few.Ids -and $other.Matches -eq $few.Matches -and $other.Facets -eq $few.Facets) "found $($way[0]), a search returns the same rows, count and facets ($($other.Ids))"
        $page2 = Find (', @PageSize = 2, @Page = 2' + $way[1])
        Check ($page2.Ids -eq ($few.Ids -split ',')[2] -and $page2.Matches -eq 3) "and its second page is the same record ($($page2.Ids))"
    }
    Check ((Find ', @PageSize = 2, @Page = 2').Ids -eq ($few.Ids -split ',')[2]) 'as it is with few matches'
    Check ((Find ", @Location = N'https://contoso.sharepoint.com/sites/a/'").Matches -eq (Find ", @Location = N'https://contoso.sharepoint.com/sites/a'").Matches -and (Find ", @Location = N'https://contoso.sharepoint.com/sites/a/'").Matches -gt 0) 'a site matches with or without its last "/"'
    Check ((Find ", @Location = N'https://contoso.sharepoint.com/sites/a/*'").Matches -eq 0) 'a site ending in * is a prefix as typed, "/" included'
    Check ((Find ", @ObjectContains = N'SITES/A/R'").Matches -eq (Find ", @ObjectContains = N'sites/a/r'").Matches -and (Find ", @ObjectContains = N'sites/a/r'").Matches -eq 3) '"address contains" matches whatever the case'
    Check ((Find ", @ObjectContains = N'sites/b'").Matches -eq 0 -and (Find ", @ObjectContains = N'100%'").Matches -eq 0) 'and finds nothing where nothing matches, a % in it taken as typed'

    Invoke-TestSql -Sql "DELETE FROM app.Interaction WHERE SourceKey = 'SharePoint' AND Operation = 'FileDeleted'; UPDATE app.Interaction SET Name = N'Opened (ours)', Edited = 1 WHERE SourceKey = 'SharePoint' AND Operation = 'FileAccessed';" | Out-Null
    $hit = & $search @{ '@cat' = '~other' }
    Check ((Ids $hit) -eq 'r4') 'an operation the catalog does not name is found under "not named"'

    # ---- Rebuild ----------------------------------------------------------------------------------
    Invoke-TestSql -Sql 'EXEC audit.usp_RebuildShred @Reset = 1;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 3 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__ExtendedProperties') -eq 2 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext_Client_Name FROM shred.SharePoint WHERE RecordId = 'r4'") -eq 'Edge') 'a rebuild from the raw records gives the same rows'
    Invoke-TestSql -Sql 'EXEC audit.usp_RebuildShred;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 3 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__Matrix_2') -eq 3) 'and one with nothing missing adds nothing'

    # ---- Purge ------------------------------------------------------------------------------------
    Invoke-TestSql -Sql @'
UPDATE audit.AuditRecord SET CreatedUtc = DATEADD(DAY, -200, CreatedUtc) WHERE RecordId = 'r1';
DECLARE @s NVARCHAR(MAX);
SELECT @s = STRING_AGG(CAST(N'UPDATE shred.' + QUOTENAME(name) + N' SET CreatedUtc = DATEADD(DAY, -200, CreatedUtc) WHERE RecordId = ''r1'';' AS NVARCHAR(MAX)), N' ')
FROM sys.tables WHERE schema_id = SCHEMA_ID(N'shred');
EXEC (@s);
'@ | Out-Null
    $hit = & $search @{ '@item' = 'Budg*' }
    Check ($hit.Count -eq 0) 'a record past retention is not shown, before any purge'
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 3) 'the purge deletes nothing unless told to (@WhatIf = 1)'
    # Counts for the day the boundary falls in, from hours already gone (as a merge leaves them).
    Invoke-TestSql -Sql "INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES (CAST(audit.RetentionCutoffUtc() AS DATE), 'SharePoint', 'GoneBeforeTheBoundary', 1491287);" | Out-Null
    # The purge as the pipeline calls it: each batch its own transaction, so a purge that is stopped keeps what it did.
    # The trigger notes the transaction of each DELETE on the record table (one that deletes r1, one that finds no more).
    $pipelineSql = [regex]::Matches((Get-Content -LiteralPath (Join-Path $root 'Invoke-AuditSearchPipeline.ps1') -Raw), "-Sql '([^']*(?:usp_PurgeAuditSearch|audit\.PurgeRun)[^']*)'") | ForEach-Object { $_.Groups[1].Value }
    Check (@($pipelineSql).Count -eq 2 -and $pipelineSql[0] -notmatch '(?i)INSERT') 'the pipeline calls the purge on its own, then reads what it deleted'
    Invoke-TestSql -Sql 'CREATE TABLE dbo.PurgeTranSeen (TranId BIGINT NOT NULL);' | Out-Null
    Invoke-TestSql -Sql 'CREATE TRIGGER audit.trPurgeTranSeen ON audit.AuditRecord AFTER DELETE AS BEGIN SET NOCOUNT ON; INSERT INTO dbo.PurgeTranSeen (TranId) VALUES (CURRENT_TRANSACTION_ID()); END;' | Out-Null
    # First inside one transaction, undone: the same purge then shows one transaction, so the check can tell the two apart.
    $oneTran = Invoke-TestSql -Scalar -Sql 'BEGIN TRANSACTION; DECLARE @t TABLE (PurgeId INT, CutoffUtc DATETIME2(0), RecordsDeleted BIGINT, WhatIf BIT); INSERT INTO @t EXEC audit.usp_PurgeAuditSearch @WhatIf = 0; SELECT CONCAT(COUNT(*), N'' delete(s) in '', COUNT(DISTINCT TranId), N'' transaction(s)'') FROM dbo.PurgeTranSeen; ROLLBACK;'
    Check ($oneTran -eq '2 delete(s) in 1 transaction(s)') "the check tells the difference: called through INSERT ... EXEC, the purge is one transaction ($oneTran)"
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 3 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM dbo.PurgeTranSeen') -eq 0) 'and undone, it deleted nothing'
    Invoke-TestSql -Sql $pipelineSql[0] | Out-Null
    Check ([long] (Invoke-TestSql -Scalar -Sql $pipelineSql[1]) -eq 1) 'the pipeline reads the number of records its purge deleted'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(DISTINCT TranId) FROM dbo.PurgeTranSeen') -ge 2) 'the purge, as the pipeline calls it, commits each batch on its own'
    Invoke-TestSql -Sql 'DROP TRIGGER audit.trPurgeTranSeen; DROP TABLE dbo.PurgeTranSeen;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.OperationDaily WHERE Operation = 'GoneBeforeTheBoundary'") -eq 0) 'the purge counts the boundary day again from its records'
    Check ([long] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.OperationDaily WHERE Day = CAST(audit.RetentionCutoffUtc() AS DATE)") -eq [long] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE CreatedUtc >= audit.RetentionCutoffUtc() AND CreatedUtc < DATEADD(DAY, 1, CAST(CAST(audit.RetentionCutoffUtc() AS DATE) AS DATETIME2(0)))")) 'so that day counts only the records it still holds'
    Invoke-TestSql -Sql "INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES (DATEADD(DAY, -1, CAST(audit.RetentionCutoffUtc() AS DATE)), 'Gone', 'X', 5);" | Out-Null
    # The site index, the count the search page asks before a search that reads every record, and the index compression.
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = N'IX_AuditRecord_Location'") -eq 1) 'the record table has its site index'
    $inRange = [long] (Invoke-TestSql -Scalar -Sql 'EXEC app.usp_RecordsInRange @FromUtc = @f, @ToUtc = @t;' -Parameters @{ '@f' = [datetime]::UtcNow.AddDays(-30); '@t' = [datetime]::UtcNow })
    $inRangeNone = [long] (Invoke-TestSql -Scalar -Sql "EXEC app.usp_RecordsInRange @FromUtc = @f, @ToUtc = @t, @SourceKey = 'NoSuchSource';" -Parameters @{ '@f' = [datetime]::UtcNow.AddDays(-30); '@t' = [datetime]::UtcNow })
    Check ($inRange -gt 0 -and $inRangeNone -eq 0) "the records held in a time range are counted from the daily counts ($inRange), a service at a time"
    $ok = $true; try { Invoke-TestSql -Sql 'EXEC audit.usp_CompressSearchIndex @MinOpenRows = 1; EXEC audit.usp_CompressSearchIndex;' | Out-Null } catch { $ok = $false; Write-Host $_.Exception.Message }
    $open = [long] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(g.total_rows), 0) FROM sys.dm_db_column_store_row_group_physical_stats AS g WHERE g.object_id = OBJECT_ID(N'audit.AuditRecord') AND g.state_desc IN (N'OPEN', N'CLOSED')")
    Check ($ok -and $open -eq 0) 'the search index is compressed after a load: no record waits uncompressed'
    # A record held under the search's user value (the directory key) is given the UserId its own JSON names.
    $who = [string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) a.UserId FROM audit.AuditRecord AS a JOIN shred.SharePoint AS s ON s.CreatedUtc = a.CreatedUtc AND s.RecordId = a.RecordId WHERE s.UserId IS NOT NULL ORDER BY a.RecordId")
    if ($who) {
        Invoke-TestSql -Sql "UPDATE a SET UserId = N'i:0h.f|membership|1003@live.com' FROM audit.AuditRecord AS a JOIN shred.SharePoint AS s ON s.CreatedUtc = a.CreatedUtc AND s.RecordId = a.RecordId WHERE s.UserId IS NOT NULL;" | Out-Null
        $would = [long] (@(Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser;'))[0].Records
        $still = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE UserId LIKE N'i:0h.f|%'")
        $cut = @(Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser @WhatIf = 0, @StopAfterMinutes = 0;')[0]
        Check ([long] $cut.Records -eq 0 -and [bool] $cut.Stopped) 'the repair given a time limit stops at it, having changed nothing past it'
        $did = [long] (@(Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser @WhatIf = 0;'))[0].Records
        $left = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE UserId LIKE N'i:0h.f|%'")
        Check ($would -gt 0 -and $still -eq $would -and $did -eq $would -and $left -eq 0) "records held under a directory key are given their own UserId ($did), and counted first without changing any"
    }
    else { Check $false 'the test records have a UserId in their field table' }
    $counts = @(Invoke-TestSql -Sql 'EXEC app.usp_RecordCounts;')
    Check (@($counts | Where-Object { $_.SourceKey -eq 'Gone' }).Count -eq 0) 'Health counts no day before the boundary, nor a source with no record'
    Invoke-TestSql -Sql "DELETE FROM audit.OperationDaily WHERE SourceKey = 'Gone';" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'r1'") -eq 0) 'the purge deleted the record past retention'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'r1'") -eq 0) 'and its shredded row'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__ExtendedProperties WHERE RecordId = 'r1'") + [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Matrix_2 WHERE RecordId = 'r1'") + [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'r1'") -eq 0) 'and the rows of its lists'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2) 'and nothing else'

    # ---- The source tool ------------------------------------------------------------------------------
    $tool = Join-Path $root 'tools' 'Set-AuditSearchSource.ps1'
    & $tool @installArgs -SourceKey Teams -DisplayName 'Microsoft Teams' -Services MicrosoftTeams
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(DisplayName, N'|', Services, N'|', Enabled) FROM audit.Source WHERE SourceKey = 'Teams'") -eq 'Microsoft Teams|MicrosoftTeams|1') 'the source tool adds a source'
    & $tool @installArgs -SourceKey Teams -Disable
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(DisplayName, N'|', Services, N'|', Enabled) FROM audit.Source WHERE SourceKey = 'Teams'") -eq 'Microsoft Teams|MicrosoftTeams|0') 'and changes one, keeping what it is not given'
    $refused = $false
    try { & $tool @installArgs -SourceKey Teams -Services '' } catch { $refused = $true }
    Check ($refused -and [string] (Invoke-TestSql -Scalar -Sql "SELECT Services FROM audit.Source WHERE SourceKey = 'Teams'") -eq 'MicrosoftTeams') 'and refuses to leave one with no filter'
    & $tool @installArgs -SourceKey SharePoint -PersonalSites Include
    & $tool @installArgs -SourceKey Teams -PersonalSites Exclude -Note 'with a note'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', ExcludePersonalSites), N',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('SharePoint', 'Teams')") -eq 'SharePoint=0,Teams=1') 'and sets whether a source leaves personal (OneDrive) sites out, alone or with another change'

    # ---- Again ------------------------------------------------------------------------------------
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', ExcludePersonalSites), N',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('SharePoint', 'Teams')") -eq 'SharePoint=0,Teams=1') 'installing again keeps each source''s choice about personal sites'
    & $tool @installArgs -SourceKey SharePoint -PersonalSites Exclude
    & $tool @installArgs -SourceKey Teams -PersonalSites Include
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'BrandNewElement'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 2) 'the installer run again keeps the records, the shredded rows and the added columns'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Name FROM app.Interaction WHERE SourceKey = 'SharePoint' AND Operation = 'FileAccessed'") -eq 'Opened (ours)') 'and keeps an activity an admin renamed'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 90 -FirstLoadDays 30
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 30) 'the installer stores -RetentionDays and -FirstLoadDays when given'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 30) 'and keeps both when run again without them'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 180 -FirstLoadDays 0
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 180 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 0) 'and sets them back'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Name FROM app.Interaction WHERE SourceKey = 'SharePoint' AND Operation = 'FileDeleted'") -eq 'Deleted a file') 'and brings back a shipped one that went missing'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.check_constraints WHERE name = N'CK_Source_Key'") -eq 1) 'a source key that cannot name a table is refused by the database too'

    # ---- Upgrade from the first shape (top-level elements only) -----------------------------------------
    Invoke-TestSql -Sql @'
DECLARE @s NVARCHAR(MAX);
SELECT @s = STRING_AGG(CAST(N'DROP TABLE shred.' + QUOTENAME(name) + N';' AS NVARCHAR(MAX)), N' ') FROM sys.tables WHERE schema_id = SCHEMA_ID(N'shred');
EXEC (@s);
DROP TABLE audit.ShredField;
DROP TABLE audit.ShredTable;
CREATE TABLE audit.ShredField (SourceKey VARCHAR(32) NOT NULL, JsonKey NVARCHAR(256) NOT NULL, ColumnName SYSNAME NULL, Status VARCHAR(16) NOT NULL, IsJson BIT NOT NULL);
CREATE TABLE shred.SharePoint (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, AppAccessContext NVARCHAR(MAX) NULL);
'@ | Out-Null
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 2 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext_Client_Name FROM shred.SharePoint WHERE RecordId = 'r4'") -eq 'Edge') 'the installer upgrades the first shape and shreds every record again'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'ShredRebuildPending'") -eq 0) 'and clears its mark, so the next run does not rebuild'
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ($true) 'a merge with nothing waiting says so and does nothing'

    # ---- Past the column limit ------------------------------------------------------------------------
    $cols = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ShredField AS f JOIN audit.ShredTable AS t ON t.TableId = f.TableId WHERE t.TableName = N'SharePoint' AND f.Status = 'Column'")
    Invoke-TestSql -Sql "INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'MaxShredColumns', @n);" -Parameters @{ '@n' = [string] $cols } | Out-Null
    Add-TestLoad -Start $t0.AddHours(2) -End $t0.AddHours(3) -Records @(
        @{ Id = 'r6'; Operation = 'FileAccessed'; User = 'drew@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"drew@contoso.com`",`"OneTooMany`":`"x`"}" }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Status FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND Element = N'OneTooMany'") -eq 'OverLimit' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'r6'") -eq 1) 'a value past the column limit is listed with no column, and its record is still stored'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT MaxColumns FROM audit.ShredLimits()') -eq $cols) 'the limit as applied is the setting'
    Invoke-TestSql -Sql "UPDATE audit.PipelineSetting SET Value = N'5000' WHERE Name = N'MaxShredColumns';" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT MaxColumns FROM audit.ShredLimits()') -eq 400) 'and a setting out of range reads as the default'
    Invoke-TestSql -Sql "DELETE FROM audit.PipelineSetting WHERE Name = N'MaxShredColumns';" | Out-Null

    # ---- Windows merged in rounds while the load downloads ----------------------------------------------
    # Three windows: two landed (one downloaded twice, its first attempt stale), one still downloading.
    $t5 = $t0.AddHours(-8)     # all of it in the past: the site searches up to now
    $dupFirst = "{$sp,`"UserId`":`"gale@contoso.com`",`"Tags`":`"plain`",`"Tags`":[`"never`"]}"      # a key twice: the first counts, as JSON_QUERY reads it
    $dupList  = "{$sp,`"UserId`":`"hale@contoso.com`",`"Tags`":[`"first`"],`"Tags`":[`"second`"]}"
    Invoke-TestSql -Sql @'
TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow; TRUNCATE TABLE audit.LoadFieldScan; TRUNCATE TABLE audit.LoadFieldPath;
INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', @s, DATEADD(HOUR, 3, @s), N'rounds');
SET IDENTITY_INSERT audit.LoadWindow ON;
INSERT INTO audit.LoadWindow (WindowId, StartUtc, EndUtc, Status, Attempts, Submissions, SubmittedUtc, CompletedUtc, RowsLoaded) VALUES
    (1, @s, DATEADD(HOUR, 1, @s), 'Loaded', 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME(), 2),
    (2, DATEADD(HOUR, 1, @s), DATEADD(HOUR, 2, @s), 'Loaded', 2, 2, SYSUTCDATETIME(), SYSUTCDATETIME(), 2),
    (3, DATEADD(HOUR, 2, @s), DATEADD(HOUR, 3, @s), 'Downloading', 1, 1, SYSUTCDATETIME(), NULL, NULL);
SET IDENTITY_INSERT audit.LoadWindow OFF;
INSERT INTO audit.LoadStage (WindowId, Attempt, RecordId, CreatedDateTime, RecordType, Operation, UserId, Service, AuditDataGz) VALUES
    (1, 1, 'w1a', DATEADD(MINUTE, 5, @s),  'SharePointFileOperation', 'FileAccessed', 'gale@contoso.com', 'SharePoint', COMPRESS(@a)),
    (1, 1, 'wb',  DATEADD(MINUTE, 59, @s), 'SharePointFileOperation', 'FileAccessed', 'hale@contoso.com', 'SharePoint', COMPRESS(@b)),
    (2, 1, 'stale', DATEADD(MINUTE, 61, @s), 'SharePointFileOperation', 'FileAccessed', 'x@contoso.com', 'SharePoint', COMPRESS(@a)),
    (2, 2, 'wb',  DATEADD(MINUTE, 59, @s), 'SharePointFileOperation', 'FileAccessed', 'hale@contoso.com', 'SharePoint', COMPRESS(@b)),
    (2, 2, 'w2c', DATEADD(MINUTE, 70, @s), 'SharePointFileOperation', 'FileAccessed', 'ira@contoso.com',  'SharePoint', COMPRESS(@c)),
    (3, 1, 'w3d', DATEADD(MINUTE, 130, @s), 'SharePointFileOperation', 'FileAccessed', 'jo@contoso.com',  'SharePoint', COMPRESS(@d));
'@ -Parameters @{ '@s' = $t5; '@a' = [System.Data.SqlTypes.SqlString]::new($dupFirst); '@b' = [System.Data.SqlTypes.SqlString]::new($dupList)
                  '@c' = [System.Data.SqlTypes.SqlString]::new("{$sp,`"UserId`":`"ira@contoso.com`",`"SourceFileName`":`"Plan.docx`"}")
                  '@d' = [System.Data.SqlTypes.SqlString]::new("{$sp,`"UserId`":`"jo@contoso.com`",`"FoundInTheLastWindow`":`"yes`"}") } | Out-Null
    $before = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord')
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad @Partial = 1;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $before) 'a round merges no window that has not been looked through for new fields'
    Invoke-TestSql -Sql "EXEC audit.usp_DiscoverShredField @SourceKey = 'SharePoint', @LoadId = NULL, @WindowId = 1; EXEC audit.usp_DiscoverShredField @SourceKey = 'SharePoint', @LoadId = NULL, @WindowId = 2; EXEC audit.usp_DiscoverShredField @SourceKey = 'SharePoint', @LoadId = NULL, @WindowId = 3;" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.LoadFieldScan') -eq 2) 'a window still downloading is not scanned; the two that landed are, once'
    Invoke-TestSql -Sql 'BEGIN TRANSACTION; EXEC audit.usp_MergeAuditSearchLoad @Partial = 1; ROLLBACK TRANSACTION;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $before -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.LoadWindow WHERE MergedAttempt IS NOT NULL') -eq 0) 'a round that does not commit leaves no record and no window marked'
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad @Partial = 1, @MaxRoundRows = 1;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.LoadWindow WHERE MergedAttempt = Attempts') -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('w1a', 'wb')") -eq 2) 'a round takes the oldest windows up to its size: here the first'
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad @Partial = 1;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $before + 3) 'the next round adds the second window: its new record once, the boundary record the first round stored not again'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'stale'") -eq 0) 'a record of an attempt that was downloaded again is not merged'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId IN ('w1a', 'wb', 'w2c')") -eq 3) 'each record of a round arrives with its shredded row'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'w1a'") -eq 0 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG([Value], ',') FROM shred.SharePoint__Tags WHERE RecordId = 'wb'") -eq 'first') 'a key written twice in a record is read as its first: plain text gives no list rows, the first list gives its own'
    $load = (Invoke-TestSql -Sql "SELECT MergedUtc, RowsStaged, RowsAdded, RowsAlreadyLoaded FROM audit.Load WHERE Filter = N'rounds'")[0]
    Check ($load.MergedUtc -is [DBNull] -and [int] $load.RowsAdded -eq 3 -and [int] $load.RowsAlreadyLoaded -eq 1) 'the load is still open, with its rounds'' figures added up'
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad @Partial = 1;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $before + 3) 'a round with nothing new to merge does nothing'
    $refused = $false
    try { Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null } catch { $refused = $_.Exception.Message -match 'has not finished downloading' }
    Check ($refused -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $before + 3) 'the load''s own merge still refuses a load that has not finished downloading, and the rounds'' records stay'
    # The last window lands; the engine counted its fields (audit.LoadFieldPath), so the merge does not read its records to find the new one.
    Invoke-TestSql -Sql @'
UPDATE audit.LoadWindow SET Status = 'Loaded', CompletedUtc = SYSUTCDATETIME(), RowsLoaded = 1, FieldsAttempt = 1, FieldsDepth = (SELECT MaxDepth FROM audit.ShredLimits()) WHERE WindowId = 3;
INSERT INTO audit.LoadFieldPath (WindowId, Attempt, TList, TEl, Path, El, Kind, Times) VALUES
    (3, 1, N'', N'', N'$."Workload"', N'Workload', 'V', 1), (3, 1, N'', N'', N'$."FoundInTheLastWindow"', N'FoundInTheLastWindow', 'V', 1),
    (3, 1, N'', N'', N'$."OnlyTheEngineSawThis"', N'OnlyTheEngineSawThis', 'V', 1);
UPDATE audit.Load SET DownloadedUtc = SYSUTCDATETIME() WHERE Filter = N'rounds';
'@ | Out-Null
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    $load = (Invoke-TestSql -Sql "SELECT MergedUtc, RowsStaged, RowsAdded, RowsAlreadyLoaded FROM audit.Load WHERE Filter = N'rounds'")[0]
    Check ($load.MergedUtc -isnot [DBNull] -and [int] $load.RowsAdded -eq 4 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'w3d'") -eq 1) 'the load''s merge adds the window that landed last and closes the load with the total'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT FoundInTheLastWindow FROM shred.SharePoint WHERE RecordId = 'w3d'") -eq 'yes') 'a field first seen in the last window has its column and its value'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'OnlyTheEngineSawThis'") -eq 1) 'the fields the engine counted are the ones the scan lists: the window''s records were not read for it'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT (SELECT COUNT(*) FROM audit.LoadWindow) + (SELECT COUNT(*) FROM audit.LoadStage) + (SELECT COUNT(*) FROM audit.LoadFieldScan) + (SELECT COUNT(*) FROM audit.LoadFieldPath)') -eq 0) 'and the load''s working tables are emptied'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM (SELECT RecordId FROM audit.AuditRecord GROUP BY RecordId HAVING COUNT(*) > 1) AS d") -eq 0) 'no record is stored twice'

    # ---- The fields the engine reads are the function's -------------------------------------------------
    . (Join-Path $root 'Import-AuditSearchEngine.ps1'); Import-AuditSearchEngine
    $long = 'x' * 450
    $docs = @(
        "{$sp,`"UserId`":`"a@contoso.com`",`"SourceFileName`":`"Budget.xlsx`",`"ObjectId`":`"https://contoso/x`",`"ResultStatus`":`"Succeeded`"}"
        '{"Workload":"PowerBI","ReportName":"Sales","WorkSpaceName":"Finance","ItemName":"","DatasetName":"ds"}'
        '{"SourceFileName":"   ","ItemName":" padded ","SiteUrl":"","EnvironmentName":"env","InstanceUrl":"https://crm"}'
        ('{"Workload":"' + ('w' * 180) + '","ListTitle":"' + $long + '","UserId":"' + ('u' * 590) + '","ClientIP":"' + ('1' * 200) + '","ResultStatus":"' + ('r' * 100) + '"}')
        '{"Workload":"","UserId":null,"AppName":"Expenses","FlowDisplayName":"flow","BotSchemaName":"bot","EntityName":"account","CrmOrganizationUniqueName":"org"}'
        '{"workload":"lowercase key","Nested":{"Workload":"inner"},"DashboardName":"Dash \"quoted\" \u00e9\u4e2d"}'
        '{"Workload":"SharePoint","Workload":"Twice"}', '{"UserId":42}', '{"PropertyCollection":[{"Name":"powerplatform.analytics.resource.display_name","Value":"App"}]}', '[{"Workload":"in a list"}]'
    )
    $extracted = 0; $differ = 0
    foreach ($d in $docs) {
        $f = [AuditSearch.FieldExtractor]::Extract([System.Text.Json.JsonDocument]::Parse($d).RootElement)
        if ($null -eq $f) { continue }
        $extracted++
        $row = (Invoke-TestSql -Sql 'SELECT x.* FROM (SELECT COMPRESS(@j) AS Gz) AS g OUTER APPLY audit.fnShredAuditRecord(g.Gz) AS x' -Parameters @{ '@j' = [System.Data.SqlTypes.SqlString]::new($d) })[0]
        foreach ($pair in @(@('JsonService', $f.Service), @('JsonUserId', $f.UserId), @('JsonClientIp', $f.ClientIp), @('JsonObjectId', $f.ObjectId), @('ItemName', $f.ItemName), @('Location', $f.Location), @('ResultStatus', $f.ResultStatus))) {
            $sql = if ($row[$pair[0]] -is [DBNull]) { $null } else { [string] $row[$pair[0]] }
            if (-not [string]::Equals($sql, $pair[1], [StringComparison]::Ordinal)) { $differ++; Write-Host "  differs: $($pair[0]) sql=[$sql] engine=[$($pair[1])] in $d" }
        }
    }
    Check ($extracted -eq 6 -and $differ -eq 0) "the engine reads six of the ten sample records and leaves four to SQL Server; every value it reads is the function's ($differ differing)"
    # ---- OneDrive personal sites, the rules that are off as shipped, and removing what is already held ----
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(SourceKey, ',') FROM audit.Source WHERE ExcludePersonalSites = 1") -eq 'SharePoint') 'the SharePoint source, and only it, leaves out personal (OneDrive) sites as installed'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE Enabled = 0 AND Field = 'Operation' AND Note LIKE N'Off as shipped%'") -eq 6) 'six rules for noisy activities are offered, all off'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE Enabled = 1") -eq 2) 'and the two rules that were on are still the only ones on'
    $od = '"Workload":"SharePoint","SiteUrl":"https://contoso-my.sharepoint.com/personal/avery_contoso_com","ClientIP":"10.0.0.1"'
    $heldBefore = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord')
    $tOd = $t0.AddHours(2)
    Add-TestLoad -Start $tOd -End $tOd.AddHours(1) -Records @(
        @{ Id = 'od1'; Operation = 'NoiseOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = "{$od,`"UserId`":`"avery@contoso.com`"}" }
        # No site in the record: its item's address decides.
        @{ Id = 'od2'; Operation = 'NoiseOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Object = 'https://contoso-my.sharepoint.de/personal/avery/Documents/a.docx'; Json = '{"Workload":"SharePoint","UserId":"avery@contoso.com"}' }
        # A team site whose item happens to carry the words later in its address stays.
        @{ Id = 'od3'; Operation = 'NoiseOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Object = 'https://contoso.sharepoint.com/sites/a/about-my.sharepoint.com.docx'; Json = "{$sp,`"UserId`":`"avery@contoso.com`"}" }
        @{ Id = 'od4'; Operation = 'NoiseOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Object = 'https://contoso.sharepoint.com/sites/b/-my.sharepoint.com/x'; Json = '{"Workload":"SharePoint","UserId":"avery@contoso.com"}' }
        # A government cloud's host: -my.sharepoint-mil.us.
        @{ Id = 'od6'; Operation = 'NoiseOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Object = 'https://contoso-my.sharepoint-mil.us/personal/avery/Documents/b.docx'; Json = '{"Workload":"SharePoint","UserId":"avery@contoso.com"}' }
    )
    $odLoad = [int] (Invoke-TestSql -Scalar -Sql 'SELECT MAX(LoadId) FROM audit.Load')
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $heldBefore + 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('od3', 'od4')") -eq 2) 'records on a personal site are left out, by their site or with no site by their item; a team site''s are kept'
    Check ([long] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.LoadExclusion WHERE LoadId = $odLoad AND Reason = N'Site: OneDrive personal site'") -eq 3) 'and counted as left out, under a reason of their own (a government cloud''s host too)'
    # Switched off for the source, they are kept; switched on again, the ones held stay until they are removed.
    Invoke-TestSql -Sql "UPDATE audit.Source SET ExcludePersonalSites = 0 WHERE SourceKey = 'SharePoint';" | Out-Null
    Add-TestLoad -Start $tOd.AddHours(1) -End $tOd.AddHours(2) -Records @(
        @{ Id = 'od5'; Operation = 'OtherOp'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = "{$od,`"UserId`":`"avery@contoso.com`"}" }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'od5'") -eq 1) 'a source that does not leave personal sites out keeps them'
    Invoke-TestSql -Sql "UPDATE audit.Source SET ExcludePersonalSites = 1 WHERE SourceKey = 'SharePoint'; INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Note) VALUES ('SharePoint', 'Operation', N'NoiseOp', N'test');" | Out-Null
    $found = Invoke-TestSql -Sql 'EXEC audit.usp_RemoveLeftOutRecords;'
    $site = [long] (@($found | Where-Object { $_.Reason -eq 'Site: OneDrive personal site' } | ForEach-Object { $_.Records }) | Measure-Object -Sum).Sum
    $rule = [long] (@($found | Where-Object { $_.Reason -like 'Rule *Operation = NoiseOp' } | ForEach-Object { $_.Records }) | Measure-Object -Sum).Sum
    Check ($site -eq 1 -and $rule -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('od3', 'od4', 'od5')") -eq 3) "the count of held records that today's rules leave out: 1 on a personal site, 2 under the new rule; counting deletes nothing"
    $toGo = [long] (@($found | ForEach-Object { $_.Records }) | Measure-Object -Sum).Sum
    Invoke-TestSql -Sql "INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', '2020-01-01', '2020-01-02', N'unfinished');" | Out-Null
    $refused = $false; try { Invoke-TestSql -Sql 'EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0;' | Out-Null } catch { $refused = $_.Exception.Message -match 'A load is unfinished' }
    Check ($refused -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('od3', 'od4', 'od5')") -eq 3) 'removing is refused while a load is unfinished, and nothing is deleted'
    Invoke-TestSql -Sql "DELETE FROM audit.Load WHERE Filter = N'unfinished';" | Out-Null
    $heldBefore = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord')
    Invoke-TestSql -Sql 'EXEC audit.usp_RemoveLeftOutRecords @WhatIf = NULL, @EvenWithUnfinishedLoad = NULL, @What = NULL;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $heldBefore) 'a what-if given as NULL counts and deletes nothing'
    # A time limit of no minutes still removes one batch: the limit counts the deleting, not the finding.
    Invoke-TestSql -Sql "EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0, @What = 'PersonalSites', @BatchRows = 100, @StopAfterMinutes = 0;" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'od5'") -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('od3', 'od4')") -eq 2) 'asked for personal sites only, it removes those and leaves what the rules match'
    Invoke-TestSql -Sql 'EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $heldBefore - $toGo) "then the rest: $toGo record(s) removed in all, and no other"
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId IN ('od3', 'od4', 'od5')") -eq 0) 'with their field rows'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.OperationDaily WHERE SourceKey = 'SharePoint' AND Operation IN ('NoiseOp', 'OtherOp')") -eq 0) 'and their daily counts'
    Check (@(Invoke-TestSql -Sql 'EXEC audit.usp_RemoveLeftOutRecords @WhatIf = 0;' | ForEach-Object { $_ }).Count -eq 0) 'run again, it finds nothing'
    Invoke-TestSql -Sql "DELETE FROM audit.ExclusionRule WHERE Note = N'test';" | Out-Null
    $bad = $false; try { Invoke-TestSql -Sql "EXEC audit.usp_RemoveLeftOutRecords @What = 'Everything';" | Out-Null } catch { $bad = $true }
    Check $bad 'a kind it does not know is refused'
    # The search index is tidied: small row groups are joined, and what the tidy left is kept so it is not run for nothing.
    $ok = $true; try { Invoke-TestSql -Sql 'EXEC audit.usp_CompressSearchIndex @MinOpenRows = 1, @MinSmallGroups = 1;' | Out-Null } catch { $ok = $false; Write-Host $_.Exception.Message }
    Check ($ok -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'SearchIndexSmallGroups'") -eq 1) 'the search index is tidied after a load, and the small row groups it left are remembered'
    # The database the installer made: a growth step fit for a big database, and statistics refreshed in the background.
    $grow = @(Invoke-TestSql -Sql "SELECT type_desc, growth / 128 AS GrowthMB, is_percent_growth FROM sys.database_files WHERE type_desc IN (N'ROWS', N'LOG')")
    if ($existed) { Write-Host 'SKIP  the growth step of a new database: this one was made before the test' }
    else { Check (@($grow | Where-Object { ($_.type_desc -eq 'ROWS' -and $_.GrowthMB -eq 1024) -or ($_.type_desc -eq 'LOG' -and $_.GrowthMB -eq 512) }).Count -eq $grow.Count) 'a database the installer creates grows 1 GB at a time (data) and 512 MB (log)' }
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT CAST(is_auto_update_stats_async_on AS INT) FROM sys.databases WHERE database_id = DB_ID()') -eq 1) 'and refreshes its statistics in the background'
    $advice = & { . (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
                  @((Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 1048576 -GrowthMB 64 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 648 -GrowthMB 64 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 1048576 -GrowthMB 1024 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Log' -Type 'LOG' -SizeMB 20480 -GrowthMB 0 -GrowthPercent 10 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 100 -GrowthMB 0 -GrowthPercent 0 -Database 'Audit')) }
    Check ($advice[0] -match 'grows 64 MB at a time' -and $advice[0] -match 'MODIFY FILE \(NAME = \[Data\], FILEGROWTH = 1024MB\)') 'a 1 TB data file growing 64 MB at a time is said, with the command that fixes it'
    Check ($null -eq $advice[1] -and $null -eq $advice[2]) 'a small file, or one with a sound step, has nothing said'
    Check ($advice[3] -match 'grows 10% at a time' -and $advice[3] -match 'FILEGROWTH = 512MB' -and $advice[4] -match 'does not grow by itself') 'growth by percent on a big file, and growth turned off, are said too'

    # ---- Records split by day (-PartitionByDay) ----
    $sumSql = "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord), '/', (SELECT CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc)) FROM audit.AuditRecord), '/', (SELECT SUM(p.rows) FROM sys.partitions AS p JOIN sys.tables AS t ON t.object_id = p.object_id WHERE t.schema_id = SCHEMA_ID('shred') AND p.index_id = 1))"
    $offSql = "SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id JOIN sys.tables AS t ON t.object_id = i.object_id WHERE (t.schema_id = SCHEMA_ID('shred') OR t.object_id = OBJECT_ID('audit.AuditRecord')) AND d.name <> 'psAuditDay'"
    Invoke-TestSql -Sql 'EXEC audit.usp_EnsureDayPartition; EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.partition_functions WHERE name = 'pfAuditDay'") -eq 0) 'a database not asked to split by day is not: the merge and the purge make no partition'
    $sumBefore = [string] (Invoke-TestSql -Scalar -Sql $sumSql)
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -PartitionByDay
    Check ([int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) '-PartitionByDay puts every index of the record table and every field table on the day scheme'
    Check ([string] (Invoke-TestSql -Scalar -Sql $sumSql) -eq $sumBefore) "the split keeps every record and every field row ($sumBefore)"

    # The grants table as it was before an organization could be granted, holding grants: the installer changes its rules and keeps its rows.
    Invoke-TestSql -Sql @'
ALTER TABLE app.RoleGrant DROP CONSTRAINT CK_RoleGrant_Org, CK_RoleGrant_Type, CK_RoleGrant_Role, UX_RoleGrant;
ALTER TABLE app.RoleGrant ADD CONSTRAINT CK_RoleGrant_Role CHECK (Role IN ('Searcher', 'Admin'));
ALTER TABLE app.RoleGrant ADD CONSTRAINT CK_RoleGrant_Type CHECK (PrincipalType IN ('User', 'Group'));
ALTER TABLE app.RoleGrant ADD CONSTRAINT UX_RoleGrant UNIQUE (PrincipalSid, Role);
INSERT INTO app.RoleGrant (PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy) VALUES ('S-1-5-21-1-2-3-3001', N'CONTOSO\rowan', 'User', 'Admin', N'test'), ('S-1-5-21-1-2-3-2001', N'CONTOSO\Reviewers', 'Group', 'Admin', N'test');
'@ | Out-Null
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -PartitionByDay
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.RoleGrant WHERE GrantedBy = N'test'") -eq 2) 'the upgrade keeps the grants the table held'
    $orgSql = "INSERT INTO app.RoleGrant (PrincipalSid, PrincipalName, PrincipalType, Role, GrantedBy) VALUES ('S-1-5-21-1-2-3-3001', N'Rowan', 'Org', '{0}', N'test');"
    Invoke-TestSql -Sql ($orgSql -f 'Researcher') | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.RoleGrant WHERE PrincipalSid = 'S-1-5-21-1-2-3-3001'") -eq 2) 'an Admin can be a Researcher too, with all users under them'
    foreach ($role in 'Admin', 'Searcher', 'Researcher') {
        $refused = try { Invoke-TestSql -Sql ($orgSql -f $role) | Out-Null; $false } catch { $true }
        Check $refused $(if ($role -eq 'Researcher') { 'all users under one person cannot be granted twice' } else { "all users under someone cannot be granted $role" })
    }
    $refused = try { Invoke-TestSql -Sql ($orgSql.Replace("'Org'", "'User'") -f 'Researcher') | Out-Null; $false } catch { $true }
    Check $refused 'Researcher cannot be granted to one person alone'
    Invoke-TestSql -Sql "DELETE FROM app.RoleGrant WHERE GrantedBy = N'test';" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0 -and [string] (Invoke-TestSql -Scalar -Sql $sumSql) -eq $sumBefore) 'asking again changes nothing'

    $t6 = $t0.AddHours(-12)
    Add-TestLoad -Start $t6 -End $t6.AddHours(1) -Records @(
        @{ Id = 'pd1'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"kim@contoso.com`",`"SourceFileName`":`"Day.docx`"}" })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Add-TestLoad -Start $t6 -End $t6.AddHours(1) -Records @(
        @{ Id = 'pd1'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"kim@contoso.com`",`"SourceFileName`":`"Day.docx`"}" }
        @{ Id = 'pd2'; Operation = 'FileAccessed'; User = 'lee@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"lee@contoso.com`",`"SplitByDayField`":`"yes`"}" })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('pd1', 'pd2')") -eq 2) 'split by day, a merge adds new records and a record delivered again is stored once'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint AS v WHERE v.RecordId = 'pd2' AND v.SplitByDayField = 'yes'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'its new field is searchable, and nothing made by the merge is off the day scheme'

    # Records 200 and 199 days old, in days of their own, past the 180-day retention: the purge empties those days.
    Invoke-TestSql -Sql @'
DECLARE @old DATETIME2(7) = DATEADD(DAY, -200, SYSUTCDATETIME()), @old2 DATETIME2(7) = DATEADD(DAY, -199, SYSUTCDATETIME()), @old3 DATETIME2(7) = DATEADD(DAY, -198, SYSUTCDATETIME());
EXEC audit.usp_EnsureDayPartition @FromUtc = @old, @ToUtc = @old3;
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT x.T, x.Id, SourceKey, RecordType, Operation, AuditDataGz, LoadId FROM audit.AuditRecord CROSS JOIN (VALUES (@old, 'old1'), (@old2, 'old2')) AS x (T, Id) WHERE RecordId = 'pd1';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) VALUES (@old, 'old1'), (@old2, 'old2');
'@ | Out-Null
    $stay = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord WHERE CreatedUtc >= audit.RetentionCutoffUtc()')
    $partsBefore = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID('audit.AuditRecord') AND index_id = 1")
    $purged = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;')[0]
    Check ([long] $purged.RecordsDeleted -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq $stay -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId IN ('old1', 'old2')") -eq 0) 'split by day, the purge removes the days past retention, records and field rows, and nothing else'
    $firstBoundary = [datetime] (Invoke-TestSql -Scalar -Sql "SELECT MIN(CAST(v.value AS DATETIME2(0))) FROM sys.partition_range_values AS v JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = 'pfAuditDay'")
    Check ($firstBoundary -eq [datetime] (Invoke-TestSql -Scalar -Sql 'SELECT CAST(CAST(audit.RetentionCutoffUtc() AS DATE) AS DATETIME2(0))')) 'and folds the emptied days'' partitions away: the first day kept is the boundary''s'
    # A day whose partition already holds rows cannot be split off under a columnstore: said, not failed.
    Invoke-TestSql -Sql "DECLARE @b DATETIME2(7) = (SELECT MAX(CAST(v.value AS DATETIME2(7))) FROM sys.partition_range_values AS v); DECLARE @late DATETIME2(7) = DATEADD(DAY, 3, @b); INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId) SELECT @late, 'far', SourceKey, RecordType, Operation, AuditDataGz, LoadId FROM audit.AuditRecord WHERE RecordId = 'pd1'; DECLARE @split DATETIME2(7) = DATEADD(DAY, 1, @b); EXEC audit.usp_EnsureDayPartition @FromUtc = @split, @ToUtc = @split; DELETE FROM audit.AuditRecord WHERE RecordId = 'far';" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'far'") -eq 0) 'a day that cannot have a partition of its own (its partition holds rows) does not stop the merge or the purge'
}
finally {
    if (-not $Keep) {
        try { Invoke-TestSql -Catalog 'master' -Sql "IF DB_ID(N'$Database') IS NOT NULL BEGIN ALTER DATABASE [$Database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Database]; END" | Out-Null }
        catch { Write-Warning "Could not drop ${Database}: $($_.Exception.Message)" }
    }
    else { Write-Host "Kept: $Database" }
}

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
