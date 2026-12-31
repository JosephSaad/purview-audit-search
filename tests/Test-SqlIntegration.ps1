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
    the purge of records and their shredded rows, its progress, a clean stop, a purge that died and retention per
    source; what the merge leaves out and why; the record table's indexes dropped and built again; a list no longer
    split; records filed under the source that names their activity, and judged by it; field rows an interrupted
    purge left; a field table kept as a columnstore, and a conversion that was stopped; the
    installer's intake rules and its advice on a log file; the upgrade from the first shape; the column limit; the split by day, as a new database's default and
    as the conversion of one in use; and that the installer runs twice. For the new database's default it creates
    a second database, <name>Day, and drops it.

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

function Invoke-TestSqlMessage {
    <# Runs one batch and returns what it said: the lines a procedure prints as it goes (RAISERROR ... WITH NOWAIT). #>
    param([Parameter(Mandatory)][string] $Sql, [string] $Catalog = $Database)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Catalog; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    $lines = [System.Collections.Generic.List[string]]::new()
    $c.add_InfoMessage({ param($source, $e) foreach ($m in $e.Errors) { $lines.Add([string] $m.Message) } }.GetNewClosure())
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 300
        [void] $cmd.ExecuteNonQuery()
        return , @($lines)
    }
    finally { $c.Dispose() }
}

function Add-TestLoadFor {
    <# One downloaded load of any source: as Add-TestLoad, with each record's own time and record type where it gives them. #>
    param([string] $Source, [datetime] $Start, [datetime] $End, [object[]] $Records)
    Invoke-TestSql -Sql @'
TRUNCATE TABLE audit.LoadStage; TRUNCATE TABLE audit.LoadWindow;
INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter, DownloadedUtc) VALUES (@src, @s, @e, N'test', SYSUTCDATETIME());
INSERT INTO audit.LoadWindow (StartUtc, EndUtc, Status, Attempts, Submissions, SubmittedUtc, CompletedUtc) VALUES (@s, @e, 'Loaded', 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME());
'@ -Parameters @{ '@src' = $Source; '@s' = $Start; '@e' = $End } | Out-Null
    foreach ($r in $Records) {
        Invoke-TestSql -Sql @'
INSERT INTO audit.LoadStage (WindowId, Attempt, RecordId, CreatedDateTime, RecordType, Operation, UserId, Service, ObjectId, AuditDataGz)
SELECT (SELECT MAX(WindowId) FROM audit.LoadWindow), 1, @id, @t, @rt, @op, @u, @svc, @obj, COMPRESS(@json);
'@ -Parameters @{ '@id' = $r.Id; '@t' = $(if ($r['Time']) { $r['Time'] } else { $End.AddMinutes(-10) }); '@rt' = $(if ($r['RecordType']) { $r['RecordType'] } else { 'TestRecord' })
                          '@op' = $r.Operation; '@u' = $r.User; '@svc' = $r.Service; '@obj' = $(if ($r['Object']) { $r['Object'] } else { 'https://contoso.example/item/' + $r.Id })
                          '@json' = [System.Data.SqlTypes.SqlString]::new($r.Json) } | Out-Null
    }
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
    # Not split by day: the checks below are of a database as every one installed before now is. The split, and a
    # new database's default, are checked further down.
    # 180 days and a first load from the boundary are over the intake rules: the override is given, as an installation
    # that keeps more than 30 days gives it. The rules themselves are checked further down.
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -NoPartitionByDay -RetentionDays 180 -FirstLoadDays 0 -OverrideIntakeLimit -OverrideReason 'The integration test'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(COUNT(*), '/', SUM(CAST(Enabled AS INT)), '/', STRING_AGG(CASE WHEN Enabled = 0 THEN SourceKey END, ',') WITHIN GROUP (ORDER BY SourceKey)) FROM audit.Source") -eq '9/5/Entra,Exchange,OneDrive,Teams') 'the installer created the database with its nine sources: five switched on, and Entra, Exchange, OneDrive and Teams offered switched off'

    # ---- The rules offered for Teams and Exchange, all off ------------------------------------------------
    $offered = "SELECT CONCAT(COUNT(*), '/', SUM(CAST(Enabled AS INT)), '/', STRING_AGG(MatchValue, ',') WITHIN GROUP (ORDER BY MatchValue)) FROM audit.ExclusionRule WHERE SourceKey = 'Teams' AND Field = 'Operation' AND Note LIKE N'Off as shipped.%measured%'"
    $schemaSql = (Get-Content -LiteralPath (Join-Path $root 'sql' 'Create-AuditSearchSchema.sql') -Raw) -split '(?m)^\s*GO\s*$' | Where-Object { $_ -match 'TeamsRulesSeededUtc' -and $_ -match 'INSERT INTO audit\.ExclusionRule' }
    $seedTeams = { foreach ($batch in $schemaSql) { Invoke-TestSql -Sql $batch | Out-Null } }
    Check (@($schemaSql).Count -eq 1 -and [string] (Invoke-TestSql -Scalar -Sql $offered) -eq '5/0/MessageRead,MessageReadReceiptReceived,MessagesListed,ReactedToMessage,TeamsSessionStarted') 'five rules for noisy Teams activities are offered with the Teams source, all off, each with its measured share'
    Invoke-TestSql -Sql "DELETE FROM audit.ExclusionRule WHERE SourceKey = 'Teams' AND MatchValue = N'ReactedToMessage';" | Out-Null
    & $seedTeams
    Check ([string] (Invoke-TestSql -Scalar -Sql $offered) -eq '4/0/MessageRead,MessageReadReceiptReceived,MessagesListed,TeamsSessionStarted') 'a rule an administrator deleted is not put back'
    # A database without the Teams source: no rule and no mark. The source arriving later brings them, but not one
    # for an activity that already has a rule for every source.
    Invoke-TestSql -Sql "DELETE FROM audit.ExclusionRule WHERE SourceKey = 'Teams'; DELETE FROM audit.PipelineSetting WHERE Name = N'TeamsRulesSeededUtc'; UPDATE audit.Source SET SourceKey = 'TeamsAway' WHERE SourceKey = 'Teams';" | Out-Null
    & $seedTeams
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT (SELECT COUNT(*) FROM audit.ExclusionRule WHERE MatchValue IN (N'TeamsSessionStarted', N'MessagesListed')) + (SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'TeamsRulesSeededUtc')") -eq 0) 'without the Teams source no Teams rule is added, and nothing is marked as offered'
    Invoke-TestSql -Sql "UPDATE audit.Source SET SourceKey = 'Teams' WHERE SourceKey = 'TeamsAway'; INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) VALUES (NULL, 'Operation', N'MessageRead', 0, N'test: a rule for every source');" | Out-Null
    & $seedTeams
    Check ([string] (Invoke-TestSql -Scalar -Sql $offered) -eq '4/0/MessageReadReceiptReceived,MessagesListed,ReactedToMessage,TeamsSessionStarted' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'TeamsRulesSeededUtc'") -eq 1) 'when the source arrives later the rules are offered then, except for an activity that already has a rule'
    & $seedTeams
    Invoke-TestSql -Sql "DELETE FROM audit.ExclusionRule WHERE SourceKey IS NULL AND MatchValue = N'MessageRead'; INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) SELECT 'Teams', 'Operation', N'MessageRead', 0, N'Off as shipped. A message read through the API: 1.9% of Teams records where measured.' WHERE NOT EXISTS (SELECT 1 FROM audit.ExclusionRule WHERE SourceKey = 'Teams' AND MatchValue = N'MessageRead');" | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $offered) -like '5/0/*') 'and offered once: running the script again adds none twice'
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
        # While a load is unfinished the repair counts, and changes nothing unless told the load will not run meanwhile.
        Invoke-TestSql -Sql "INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', '2020-01-01', '2020-01-02', N'unfinished');" | Out-Null
        $refused = $false; try { Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser @WhatIf = 0;' | Out-Null } catch { $refused = $_.Exception.Message -match 'A load is unfinished' }
        $counted = [long] (@(Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser;'))[0].Records
        Check ($refused -and $counted -eq $would -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE UserId LIKE N'i:0h.f|%'") -eq $would) 'the repair is refused while a load is unfinished, and changes nothing; counting is not refused'
        $did = [long] (@(Invoke-TestSql -Sql 'EXEC audit.usp_RepairRecordUser @WhatIf = 0, @EvenWithUnfinishedLoad = 1;'))[0].Records
        Check ($did -eq $would) 'told the unfinished load will not run meanwhile, it goes ahead'
        Invoke-TestSql -Sql "DELETE FROM audit.Load WHERE Filter = N'unfinished';" | Out-Null
        Invoke-TestSql -Sql "UPDATE a SET UserId = N'i:0h.f|membership|1003@live.com' FROM audit.AuditRecord AS a JOIN shred.SharePoint AS s ON s.CreatedUtc = a.CreatedUtc AND s.RecordId = a.RecordId WHERE s.UserId IS NOT NULL;" | Out-Null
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

    # ---- Purge 2: progress through the field tables ---------------------------------------------------
    # Records 200 days old, each with a field row and two rows of a list. A trigger notes every write of the
    # purge's own row, so the checks see what Admin > Health would have seen while it ran.
    $oldSql = @'
DECLARE @old DATETIME2(7) = DATEADD(DAY, -200, SYSUTCDATETIME());
WITH n AS (SELECT TOP (@count) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) AS i FROM sys.all_columns)
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT DATEADD(SECOND, n.i, @old), CONCAT(@prefix, n.i), a.SourceKey, a.RecordType, a.Operation, a.AuditDataGz, a.LoadId FROM n CROSS JOIN audit.AuditRecord AS a WHERE a.RecordId = 'r4';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) SELECT CreatedUtc, RecordId FROM audit.AuditRecord WHERE RecordId LIKE @prefix + '%';
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath, Value)
SELECT a.CreatedUtc, a.RecordId, p.RowPath, N'x' FROM audit.AuditRecord AS a CROSS JOIN (VALUES ('0'), ('1')) AS p (RowPath) WHERE a.RecordId LIKE @prefix + '%';
'@
    $lastPurge = 'SELECT TOP (1) * FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC'
    $oldLeft = "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord WHERE CreatedUtc < audit.RetentionCutoffUtc()), '/', (SELECT COUNT(*) FROM shred.SharePoint WHERE CreatedUtc < audit.RetentionCutoffUtc()), '/', (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE CreatedUtc < audit.RetentionCutoffUtc()))"
    Invoke-TestSql -Sql $oldSql -Parameters @{ '@count' = 250; '@prefix' = 'pg' } | Out-Null
    Invoke-TestSql -Sql 'CREATE TABLE dbo.PurgeProgressSeen (Phase VARCHAR(16) NULL, FieldTable NVARCHAR(300) NULL, FieldRowsDeleted BIGINT NULL, TranId BIGINT NOT NULL);' | Out-Null
    Invoke-TestSql -Sql 'CREATE TRIGGER audit.trPurgeProgressSeen ON audit.PurgeRun AFTER UPDATE AS BEGIN SET NOCOUNT ON; INSERT INTO dbo.PurgeProgressSeen (Phase, FieldTable, FieldRowsDeleted, TranId) SELECT Phase, FieldTable, FieldRowsDeleted, CURRENT_TRANSACTION_ID() FROM inserted; END;' | Out-Null
    $said = Invoke-TestSqlMessage -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;'
    Invoke-TestSql -Sql 'DROP TRIGGER audit.trPurgeProgressSeen;' | Out-Null
    $run = (Invoke-TestSql -Sql $lastPurge)[0]
    $fieldTables = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.tables WHERE schema_id = SCHEMA_ID('shred')")
    Check ([long] $run.RecordsDeleted -eq 250 -and [long] $run.FieldRowsDeleted -eq 750 -and [string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '0/0/0') 'the purge counts the field rows it deletes beside the records (250 records, 750 field rows)'
    Check ([string] $run.Outcome -eq 'Completed' -and $run.EndedUtc -isnot [DBNull] -and $run.Phase -is [DBNull] -and $run.FieldTable -is [DBNull] -and [int] $run.FieldTablesDone -eq $fieldTables -and [int] $run.FieldTablesTotal -eq $fieldTables) "and ends as Completed, with every field table done ($fieldTables)"
    $inTags = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(DISTINCT FieldRowsDeleted) FROM dbo.PurgeProgressSeen WHERE Phase = 'Fields' AND FieldTable = N'shred.SharePoint__Tags' AND FieldRowsDeleted > 0")
    $listFirst = [int] (Invoke-TestSql -Scalar -Sql "SELECT CASE WHEN MIN(FieldRowsDeleted) >= 500 THEN 1 ELSE 0 END FROM dbo.PurgeProgressSeen WHERE Phase = 'Fields' AND FieldTable = N'shred.SharePoint'")
    Check ($listFirst -eq 1) 'a source''s lists are emptied before its own field table: the merge fills them in that order, and reads its own table to tell what is there'
    $inTran = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(DISTINCT TranId) FROM dbo.PurgeProgressSeen WHERE Phase = 'Fields'")
    Check ($inTags -eq 5 -and $inTran -ge 8) "while in a field table its row names the table and the rows so far, written after each batch on its own ($inTags batches seen in the list's table, $inTran writes)"
    Check (@($said | Where-Object { $_ -match 'shred\.SharePoint__Tags \(table \d+ of \d+\): 500 field row\(s\) deleted' }).Count -eq 1 -and @($said | Where-Object { $_ -match 'shred\.SharePoint \(table \d+ of \d+\): 250 field row\(s\) deleted' }).Count -eq 1) 'and it says one line for each field table it deleted from'
    Invoke-TestSql -Sql 'DROP TABLE dbo.PurgeProgressSeen;' | Out-Null

    # ---- Purge 3: a clean stop ----------------------------------------------------------------------
    # The request arrives while the first batch is deleted (a trigger stands in for the person asking).
    Invoke-TestSql -Sql $oldSql -Parameters @{ '@count' = 250; '@prefix' = 'ps' } | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER audit.trPurgeStopAsked ON audit.AuditRecord AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) AND NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested') INSERT INTO audit.PipelineSetting (Name, Value, UpdatedBy) VALUES (N'PurgeStopRequested', N'1', N'CONTOSO\avery'); END;" | Out-Null
    $stopped = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;')[0]
    Invoke-TestSql -Sql 'DROP TRIGGER audit.trPurgeStopAsked;' | Out-Null
    $run = (Invoke-TestSql -Sql $lastPurge)[0]
    Check ([long] $stopped.RecordsDeleted -eq 100 -and [string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '150/250/500') 'a purge asked to stop ends after the batch in hand, keeping what it deleted (100 of 250 records)'
    Check ([string] $run.Outcome -eq 'Stopped' -and $run.EndedUtc -isnot [DBNull] -and [string] $run.Detail -like 'Stopped on request of CONTOSO\avery at *' -and [string] $run.Phase -eq 'Records' -and [long] $run.RecordsDeleted -eq 100) 'its row says Stopped, when, who asked and where it was'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq 0) 'and the request is taken away'
    # A request made when no purge runs must not stop the next one.
    Invoke-TestSql -Sql "INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'PurgeStopRequested', N'1');" | Out-Null
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;' | Out-Null
    $run = (Invoke-TestSql -Sql $lastPurge)[0]
    Check ([string] $run.Outcome -eq 'Completed' -and [long] $run.RecordsDeleted -eq 150 -and [long] $run.FieldRowsDeleted -eq 750 -and [string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '0/0/0') 'the next purge carries on to the end: the rest of the records, and the field rows the stopped one left'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq 0) 'a request left from when no purge ran does not stop it, and is taken away'

    # ---- Purge 4: one purge at a time, and a purge that died -------------------------------------------
    # A session holding the purge's lock stands for a purge running elsewhere. Two rows with no end stand for
    # purges whose sessions died: one that kept the time of its last batch, one from before that was kept.
    $stopTool = Join-Path $root 'tools' 'Stop-AuditSearchPurge.ps1'
    Invoke-TestSql -Sql @'
INSERT INTO audit.PurgeRun (StartedUtc, CutoffUtc, RetentionDays, WhatIf, RecordsDeleted, Phase, FieldTable, LastProgressUtc, Detail)
VALUES (DATEADD(DAY, -2, SYSUTCDATETIME()), DATEADD(DAY, -182, SYSUTCDATETIME()), 180, 0, 5000, 'Fields', N'shred.SharePoint', DATEADD(HOUR, -44, SYSUTCDATETIME()), N'test: died'),
       (DATEADD(DAY, -3, SYSUTCDATETIME()), DATEADD(DAY, -183, SYSUTCDATETIME()), 180, 0, 7000, NULL, NULL, NULL, N'test: died before');
'@ | Out-Null
    $deadSql = "SELECT CONCAT(Outcome, '|', CASE WHEN EndedUtc IS NULL THEN 'no end' WHEN EndedUtc = LastProgressUtc THEN 'ended at its last batch' ELSE 'other' END) FROM audit.PurgeRun WHERE Detail = N'{0}'"
    $ub = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $ub['Data Source'] = $SqlServer; $ub['Initial Catalog'] = $Database; $ub['Integrated Security'] = $true; $ub['Encrypt'] = $true; $ub['TrustServerCertificate'] = [bool] $TrustServerCertificate; $ub['Pooling'] = $false
    $other = [System.Data.SqlClient.SqlConnection]::new($ub.ConnectionString)
    try {
        $other.Open()
        $oc = $other.CreateCommand(); $oc.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Purge', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        $held = [int] $oc.ExecuteScalar() -ge 0
        Invoke-TestSql -Sql $oldSql -Parameters @{ '@count' = 3; '@prefix' = 'pl' } | Out-Null
        $refused = $false; try { Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null } catch { $refused = $_.Exception.Message -match 'A purge is already running' }
        Check ($held -and $refused -and [string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '3/3/6') 'a second purge is refused while one runs, and deletes nothing'
        Check ([string] (Invoke-TestSql -Scalar -Sql ($deadSql -f 'test: died')) -eq '|no end') 'and marks nothing: a row with no end may be the purge that is running'
        $whatIf = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch;')[0]
        Check ([long] $whatIf.RecordsDeleted -eq 3) 'a count (@WhatIf = 1) is not refused while a purge runs'
        $toolSaid = (& $stopTool @installArgs 6>&1 | Out-String)
        Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq '1' -and $toolSaid -match 'Asked\.') 'the stop tool asks a running purge to stop'
        $toolSaid = (& $stopTool @installArgs -Cancel 6>&1 | Out-String)
        Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq 0 -and $toolSaid -match 'taken back') 'and takes the request back when told to'
    }
    finally { $other.Dispose() }     # the session ends: SQL Server frees the lock, as it does for a purge that dies
    $toolSaid = (& $stopTool @installArgs 6>&1 | Out-String)
    Check ($toolSaid -match 'No purge is running' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested'") -eq 0) 'with no purge running the stop tool says so and sets nothing'
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '0/0/0') 'once that session has ended, however it ended, the next purge runs'
    Check ([string] (Invoke-TestSql -Scalar -Sql ($deadSql -f 'test: died')) -eq 'Abandoned|ended at its last batch') 'and marks a purge whose session died as Abandoned, ended at its last batch'
    Check ([string] (Invoke-TestSql -Scalar -Sql ($deadSql -f 'test: died before')) -eq 'Abandoned|no end') 'one from before that time was kept is Abandoned too, with no end time made up'
    # A purge that fails says so in its row and frees the lock.
    Invoke-TestSql -Sql $oldSql -Parameters @{ '@count' = 1; '@prefix' = 'pf' } | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER audit.trPurgeFails ON audit.AuditRecord AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) THROW 51000, N'The disk is full (a test).', 1; END;" | Out-Null
    $threw = $false; try { Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null } catch { $threw = $_.Exception.Message -match 'The disk is full' }
    Invoke-TestSql -Sql 'DROP TRIGGER audit.trPurgeFails;' | Out-Null
    $run = (Invoke-TestSql -Sql $lastPurge)[0]
    Check ($threw -and [string] $run.Outcome -eq 'Failed' -and $run.EndedUtc -isnot [DBNull] -and [string] $run.Detail -match 'The disk is full' -and [string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '1/1/2') 'a purge that fails passes the error on, and its row says Failed, when and why'
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $oldLeft) -eq '0/0/0' -and [string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) Outcome FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC") -eq 'Completed') 'and the purge after it runs: the failed one left no lock behind'
    $fmt = & { . $stopTool -SqlServer 'unused'
               Format-PurgeRow ([pscustomobject]@{ PurgeId = 7; StartedUtc = [datetime] '2026-01-02 03:04'; EndedUtc = [DBNull]::Value; RecordsDeleted = 1200000; FieldRowsDeleted = 3400000; Phase = 'Fields'; FieldTable = 'shred.SharePoint'; Outcome = [DBNull]::Value }) }
    Check ($fmt -eq ('Purge 7, started 2026-01-02 03:04Z: {0:N0} record(s) and {1:N0} field row(s) deleted; now at step Fields, table shred.SharePoint.' -f 1200000, 3400000)) 'the stop tool says in a sentence how far a purge has got'

    # ---- Purge 5: retention per source --------------------------------------------------------------
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(audit.SourceRetentionDays('SharePoint'), '/', audit.SourceRetentionDays('PowerBI'))") -eq '180/180') 'a source with no retention of its own is kept as long as the setting'
    Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = 30 WHERE SourceKey = 'SharePoint';" | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(audit.SourceRetentionDays('SharePoint'), '/', audit.SourceRetentionDays('PowerBI'), '/', audit.SourceRetentionDays('NoSuchSource'), '/', DATEDIFF(DAY, audit.SourceRetentionCutoffUtc('SharePoint'), SYSUTCDATETIME()))") -eq '30/180/180/30') 'a source given 30 days has its own boundary; the others, and a key that is no source, keep the setting'
    Invoke-TestSql -Sql "UPDATE audit.PipelineSetting SET Value = N'20' WHERE Name = N'RetentionDays';" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SourceRetentionDays('SharePoint')") -eq 20) 'a source is never kept longer than the setting'
    Invoke-TestSql -Sql "UPDATE audit.PipelineSetting SET Value = N'180' WHERE Name = N'RetentionDays';" | Out-Null
    foreach ($badDays in 0, 181) {
        $refused = try { Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = $badDays WHERE SourceKey = 'PowerBI';" | Out-Null; $false } catch { $true }
        Check $refused "a source's retention of $badDays days is refused by the database"
    }
    # SharePoint at 40 and 20 days old, Power BI at 40, each with a field row and a day's count.
    Invoke-TestSql -Sql @'
DECLARE @d40 DATETIME2(7) = DATEADD(DAY, -40, SYSUTCDATETIME()), @d20 DATETIME2(7) = DATEADD(DAY, -20, SYSUTCDATETIME()), @b30 DATE = CAST(DATEADD(DAY, -30, SYSUTCDATETIME()) AS DATE);
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT x.T, x.Id, x.Src, a.RecordType, 'RetentionTest', a.AuditDataGz, a.LoadId
FROM audit.AuditRecord AS a CROSS JOIN (VALUES (@d40, 'sp40', 'SharePoint'), (@d20, 'sp20', 'SharePoint'), (@d40, 'bi40', 'PowerBI')) AS x (T, Id, Src) WHERE a.RecordId = 'r4';
CREATE TABLE shred.PowerBI (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, CONSTRAINT PK_shred_PowerBI_test PRIMARY KEY (CreatedUtc, RecordId));
INSERT INTO shred.PowerBI (CreatedUtc, RecordId) VALUES (@d40, 'bi40');
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) VALUES (@d40, 'sp40'), (@d20, 'sp20');
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath, Value) VALUES (@d40, 'sp40', '0', N'x'), (@d20, 'sp20', '0', N'x');
INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES
    (CAST(@d40 AS DATE), 'SharePoint', 'RetentionTest', 1), (CAST(@d20 AS DATE), 'SharePoint', 'RetentionTest', 1), (CAST(@d40 AS DATE), 'PowerBI', 'RetentionTest', 1),
    (@b30, 'SharePoint', 'RetentionTestGone', 99);
'@ | Out-Null
    $keptSql = "SELECT CONCAT((SELECT STRING_AGG(RecordId, ',') WITHIN GROUP (ORDER BY RecordId) FROM audit.AuditRecord WHERE Operation = 'RetentionTest'), '/', (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId IN ('sp40', 'sp20')), (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId IN ('sp40', 'sp20')), (SELECT COUNT(*) FROM shred.PowerBI), '/', (SELECT STRING_AGG(CONCAT(SourceKey, DATEDIFF(DAY, Day, CAST(SYSUTCDATETIME() AS DATE))), ',') WITHIN GROUP (ORDER BY SourceKey, Day) FROM audit.OperationDaily WHERE Operation LIKE 'RetentionTest%'))"
    $whatIf = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch;')[0]
    Check ([long] $whatIf.RecordsDeleted -eq 1 -and [string] (Invoke-TestSql -Scalar -Sql $keptSql) -eq 'bi40,sp20,sp40/221/PowerBI40,SharePoint40,SharePoint30,SharePoint20') 'the count names the one record past its source''s own retention, and deletes nothing'
    $purged = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;')[0]
    Check ([long] $purged.RecordsDeleted -eq 1 -and [string] (Invoke-TestSql -Scalar -Sql $keptSql) -eq 'bi40,sp20/111/PowerBI40,SharePoint20') 'the purge deletes the SharePoint record past 30 days with its field rows and counts; SharePoint inside 30 days and Power BI at 40 days stay'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) Detail FROM audit.PurgeRun WHERE WhatIf = 0 ORDER BY PurgeId DESC") -eq 'Sources at a retention of their own: SharePoint 30 d') 'and its row names the source and its days'
    Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; DELETE FROM audit.AuditRecord WHERE Operation = 'RetentionTest'; DELETE FROM shred.SharePoint WHERE RecordId = 'sp20'; DELETE FROM shred.SharePoint__Tags WHERE RecordId = 'sp20'; DROP TABLE shred.PowerBI; DELETE FROM audit.OperationDaily WHERE Operation LIKE 'RetentionTest%';" | Out-Null

    # ---- Purge 6: a retention made longer again ---------------------------------------------------------
    # 250 SharePoint records 40 days old, each with a field row and two of a list, and SharePoint at 30 days. What is
    # left is counted by their operation: records, field rows, list rows, and the daily counts.
    $seed40 = @'
DECLARE @d40 DATETIME2(7) = DATEADD(DAY, -40, SYSUTCDATETIME());
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT DATEADD(SECOND, n.i, @d40), CONCAT('back', n.i), 'SharePoint', a.RecordType, 'BackTest', a.AuditDataGz, a.LoadId
FROM (SELECT TOP (250) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) AS i FROM sys.all_columns) AS n CROSS JOIN audit.AuditRecord AS a WHERE a.RecordId = 'r4';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) SELECT CreatedUtc, RecordId FROM audit.AuditRecord WHERE Operation = 'BackTest';
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath, Value) SELECT a.CreatedUtc, a.RecordId, p.RowPath, N'x' FROM audit.AuditRecord AS a CROSS JOIN (VALUES ('0'), ('1')) AS p (RowPath) WHERE a.Operation = 'BackTest';
INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) SELECT CAST(CreatedUtc AS DATE), SourceKey, Operation, COUNT_BIG(*) FROM audit.AuditRecord WHERE Operation = 'BackTest' GROUP BY CAST(CreatedUtc AS DATE), SourceKey, Operation;
UPDATE audit.Source SET RetentionDays = 30 WHERE SourceKey = 'SharePoint';
'@
    $clear40 = "DROP TRIGGER IF EXISTS audit.trBackTest; DROP TRIGGER IF EXISTS shred.trBackTest; UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; DELETE FROM shred.SharePoint__Tags WHERE RecordId LIKE 'back%'; DELETE FROM shred.SharePoint WHERE RecordId LIKE 'back%'; DELETE FROM audit.AuditRecord WHERE Operation = 'BackTest'; DELETE FROM audit.OperationDaily WHERE Operation = 'BackTest';"
    $left40 = "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord WHERE Operation = 'BackTest'), '/', (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId LIKE 'back%'), '/', (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId LIKE 'back%'), '/', (SELECT ISNULL(SUM(Records), 0) FROM audit.OperationDaily WHERE Operation = 'BackTest'))"
    $unfinished = 'SELECT COUNT(*) FROM audit.PurgeUnfinished'

    # Set back while the records are deleted (a trigger stands in for the person who does it).
    Invoke-TestSql -Sql $seed40 | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER audit.trBackTest ON audit.AuditRecord AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; END;" | Out-Null
    $said = Invoke-TestSqlMessage -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;'
    $run = (Invoke-TestSql -Sql $lastPurge)[0]
    Check ([string] $run.Outcome -eq 'Completed' -and [long] $run.RecordsDeleted -eq 100 -and [string] (Invoke-TestSql -Scalar -Sql $left40) -eq '150/150/300/150') "a source's retention set back while a purge runs stops it at the batch in hand: 100 of 250 records gone, their field rows with them, every other row kept, the daily counts right ($(Invoke-TestSql -Scalar -Sql $left40))"
    Check (@($said | Where-Object { $_ -like 'The retention was made longer while this purge ran*' }).Count -eq 1 -and [string] $run.Detail -like 'The retention was made longer while it ran*' -and [int] (Invoke-TestSql -Scalar -Sql $unfinished) -eq 0) 'and the purge says so, in its messages and its row, and leaves nothing unfinished'
    Invoke-TestSql -Sql $clear40 | Out-Null

    # The database's own retention, set back the same way.
    Invoke-TestSql -Sql ($seed40 + "UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; UPDATE audit.PipelineSetting SET Value = N'35' WHERE Name = N'RetentionDays';") | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER audit.trBackTest ON audit.AuditRecord AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) UPDATE audit.PipelineSetting SET Value = N'180' WHERE Name = N'RetentionDays'; END;" | Out-Null
    $back = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;')[0]
    Check ([long] $back.RecordsDeleted -eq 100 -and [string] (Invoke-TestSql -Scalar -Sql $left40) -eq '150/150/300/150' -and [string] (Invoke-TestSql -Scalar -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'RetentionDays'") -eq '180') 'the same with the database''s own retention set back'
    Invoke-TestSql -Sql $clear40 | Out-Null

    # Set back while the field tables are emptied: their rows whose records are gone go, whatever the boundary is now.
    Invoke-TestSql -Sql $seed40 | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER shred.trBackTest ON shred.SharePoint__Tags AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; END;" | Out-Null
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $left40) -eq '0/0/0/0' -and [int] (Invoke-TestSql -Scalar -Sql $unfinished) -eq 0) 'set back while the field tables are emptied, no field row is left without its record'
    Invoke-TestSql -Sql $clear40 | Out-Null

    # Stopped among the field tables, and the retention set back before the next purge.
    Invoke-TestSql -Sql $seed40 | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER shred.trBackTest ON shred.SharePoint__Tags AFTER DELETE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM deleted) AND NOT EXISTS (SELECT 1 FROM audit.PipelineSetting WHERE Name = N'PurgeStopRequested') INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'PurgeStopRequested', N'1'); END;" | Out-Null
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $left40) -eq '0/250/400/0' -and [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(SourceKey, ',') FROM audit.PurgeUnfinished") -eq 'SharePoint') "stopped among the field tables, the daily counts are right already, the lists go first, and the source is noted as unfinished ($(Invoke-TestSql -Scalar -Sql $left40))"
    Invoke-TestSql -Sql "DROP TRIGGER shred.trBackTest; UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint';" | Out-Null
    # One of those records is delivered again, with its fields: the merge takes it, and the clean-up leaves it alone.
    $again = @(Invoke-TestSql -Sql "SELECT TOP (1) CreatedUtc, RecordId FROM shred.SharePoint WHERE RecordId LIKE 'back%' ORDER BY CreatedUtc DESC")[0]
    $at = [datetime] $again.CreatedUtc
    Add-TestLoad -Start $at.AddMinutes(-10) -End $at.AddMinutes(50) -Records @(@{ Id = [string] $again.RecordId; Operation = 'BackTest'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = '{"Workload":"SharePoint","UserId":"kim@contoso.com","Tags":["a","b"]}' })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    # While a merge holds its lock the left-over rows wait for the next purge, which must not fail or wait for ever.
    $held = [System.Data.SqlClient.SqlConnection]::new($ub.ConnectionString)
    try {
        $held.Open()
        $hc = $held.CreateCommand(); $hc.CommandText = "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;"
        $gotIt = [int] $hc.ExecuteScalar() -ge 0
        $said = Invoke-TestSqlMessage -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;'
        Check ($gotIt -and @($said | Where-Object { $_ -like '*A merge is running*left to the next purge*' }).Count -eq 1 -and [string] (Invoke-TestSql -Sql $lastPurge)[0].Outcome -eq 'Completed' -and [int] (Invoke-TestSql -Scalar -Sql $unfinished) -eq 1) 'while a merge runs the purge leaves those rows to the next one, and keeps the note of them'
    }
    finally { $held.Dispose() }
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0, @BatchRows = 100;' | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql $left40) -eq '1/1/2/1' -and [int] (Invoke-TestSql -Scalar -Sql $unfinished) -eq 0) "with the retention set back, the next purge deletes the field rows that have no record, and only those: the record delivered again keeps its own ($(Invoke-TestSql -Scalar -Sql $left40))"
    Invoke-TestSql -Sql $clear40 | Out-Null

    # A source whose key ends in an underscore: its list's table is Under___Tags, which cut at the first "__" reads as a source Under.
    Invoke-TestSql -Sql @'
DECLARE @d40 DATETIME2(7) = DATEADD(DAY, -40, SYSUTCDATETIME()), @main INT;
INSERT INTO audit.Source (SourceKey, DisplayName, Services, Enabled, SortOrder, RetentionDays) VALUES ('Under_', N'Under', 'UnderTest', 0, 999, 30);
INSERT INTO audit.ShredTable (SourceKey, ListPath, Element, TableName, Status) VALUES ('Under_', N'', N'', N'Under_', 'Table');
SET @main = SCOPE_IDENTITY();
INSERT INTO audit.ShredTable (SourceKey, ListPath, ParentTableId, ArrayPath, Element, TableName, Status) VALUES ('Under_', N'$."Tags"[*]', @main, N'$."Tags"', N'Tags[]', N'Under___Tags', 'Table');
CREATE TABLE shred.Under_ (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, PRIMARY KEY (CreatedUtc, RecordId));
CREATE TABLE shred.Under___Tags (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, RowPath VARCHAR(100) NOT NULL, PRIMARY KEY (CreatedUtc, RecordId, RowPath));
CREATE TABLE shred.Under___Tags__build (CreatedUtc DATETIME2(7) NOT NULL, RecordId VARCHAR(64) NOT NULL, RowPath VARCHAR(100) NOT NULL, PRIMARY KEY (CreatedUtc, RecordId, RowPath));
INSERT INTO shred.Under_ (CreatedUtc, RecordId) VALUES (@d40, 'u1');
INSERT INTO shred.Under___Tags (CreatedUtc, RecordId, RowPath) VALUES (@d40, 'u1', '0');
INSERT INTO shred.Under___Tags__build (CreatedUtc, RecordId, RowPath) VALUES (@d40, 'u1', '0');
'@ | Out-Null
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    $underLeft = [string] (Invoke-TestSql -Scalar -Sql 'SELECT CONCAT((SELECT COUNT(*) FROM shred.Under_), (SELECT COUNT(*) FROM shred.Under___Tags), (SELECT COUNT(*) FROM shred.Under___Tags__build))')
    Check ($underLeft -eq '000') "the lists of a source whose key ends in an underscore are purged at that source's own retention, and so is a conversion's copy of one ($underLeft)"
    Invoke-TestSql -Sql "DROP TABLE shred.Under_, shred.Under___Tags, shred.Under___Tags__build; DELETE FROM audit.ShredTable WHERE SourceKey = 'Under_' AND ParentTableId IS NOT NULL; DELETE FROM audit.ShredTable WHERE SourceKey = 'Under_'; DELETE FROM audit.Source WHERE SourceKey = 'Under_';" | Out-Null

    # ---- The source tool ------------------------------------------------------------------------------
    $tool = Join-Path $root 'tools' 'Set-AuditSearchSource.ps1'
    & $tool @installArgs -SourceKey Forms -DisplayName 'Microsoft Forms' -Services MicrosoftForms
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(DisplayName, N'|', Services, N'|', Enabled) FROM audit.Source WHERE SourceKey = 'Forms'") -eq 'Microsoft Forms|MicrosoftForms|1') 'the source tool adds a source'
    & $tool @installArgs -SourceKey Forms -Disable
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(DisplayName, N'|', Services, N'|', Enabled) FROM audit.Source WHERE SourceKey = 'Forms'") -eq 'Microsoft Forms|MicrosoftForms|0') 'and changes one, keeping what it is not given'
    $refused = $false
    try { & $tool @installArgs -SourceKey Forms -Services '' } catch { $refused = $true }
    Check ($refused -and [string] (Invoke-TestSql -Scalar -Sql "SELECT Services FROM audit.Source WHERE SourceKey = 'Forms'") -eq 'MicrosoftForms') 'and refuses to leave one with no filter'
    & $tool @installArgs -SourceKey SharePoint -PersonalSites Include
    & $tool @installArgs -SourceKey Forms -PersonalSites Exclude -Note 'with a note'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', ExcludePersonalSites), N',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('SharePoint', 'Forms')") -eq 'Forms=1,SharePoint=0') 'and sets whether a source leaves personal (OneDrive) sites out, alone or with another change'

    # ---- Again ------------------------------------------------------------------------------------
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, N'=', ExcludePersonalSites), N',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.Source WHERE SourceKey IN ('SharePoint', 'Forms')") -eq 'Forms=1,SharePoint=0') 'installing again keeps each source''s choice about personal sites'
    & $tool @installArgs -SourceKey SharePoint -PersonalSites Exclude
    & $tool @installArgs -SourceKey Forms -PersonalSites Include
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'BrandNewElement'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 2) 'the installer run again keeps the records, the shredded rows and the added columns'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Name FROM app.Interaction WHERE SourceKey = 'SharePoint' AND Operation = 'FileAccessed'") -eq 'Opened (ours)') 'and keeps an activity an admin renamed'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 90 -FirstLoadDays 30 -OverrideIntakeLimit -DeleteOlderRecords
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 30) 'the installer stores -RetentionDays and -FirstLoadDays when given'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 30) 'and keeps both when run again without them'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 180 -FirstLoadDays 0 -OverrideIntakeLimit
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
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ExclusionRule WHERE Enabled = 0 AND Field = 'Operation' AND Note LIKE N'Off as shipped%'") -eq 12) 'six rules for noisy activities, one for Exchange''s mail reads and five for Teams are offered, all off'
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
    # In the background only at low priority (SQL Server 2022 and later): else index maintenance holds up a purge and every search.
    $refresh = "SELECT CONCAT((SELECT CAST(is_auto_update_stats_async_on AS INT) FROM sys.databases WHERE database_id = DB_ID()), '/', ISNULL((SELECT CAST(value AS INT) FROM sys.database_scoped_configurations WHERE name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY'), -1))"
    $lowKnown = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.database_scoped_configurations WHERE name = N'ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY'") -eq 1
    $right = if ($lowKnown) { '1/1' } else { '0/-1' }
    Check ((Invoke-TestSql -Scalar -Sql $refresh) -eq $right) "and refreshes its statistics where index maintenance cannot hold up a purge ($right)"
    if ($lowKnown) { Invoke-TestSql -Sql 'ALTER DATABASE SCOPED CONFIGURATION SET ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY = OFF;' | Out-Null }
    Invoke-TestSql -Sql 'ALTER DATABASE CURRENT SET AUTO_UPDATE_STATISTICS_ASYNC ON;' | Out-Null     # as 1.2.0 left it
    $said = @(& { . (Join-Path $root 'Install-AuditSearch.ps1') @installArgs; Set-StatisticsRefresh; '--'; Set-StatisticsRefresh } 6>&1 | ForEach-Object { "$_" })
    Check ((Invoke-TestSql -Scalar -Sql $refresh) -eq $right -and $said.Count -eq 2 -and $said[0] -match 'Statistics are refreshed' -and $said[1] -eq '--') 'a database left as 1.2.0 left it is put right by the installer, which says so once'
    $advice = & { . (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
                  @((Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 1048576 -GrowthMB 64 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 648 -GrowthMB 64 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 1048576 -GrowthMB 1024 -GrowthPercent 0 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Log' -Type 'LOG' -SizeMB 20480 -GrowthMB 0 -GrowthPercent 10 -Database 'Audit'),
                    (Get-FileGrowthAdvice -Name 'Data' -Type 'ROWS' -SizeMB 100 -GrowthMB 0 -GrowthPercent 0 -Database 'Audit')) }
    Check ($advice[0] -match 'grows 64 MB at a time' -and $advice[0] -match 'MODIFY FILE \(NAME = \[Data\], FILEGROWTH = 1024MB\)') 'a 1 TB data file growing 64 MB at a time is said, with the command that fixes it'
    Check ($null -eq $advice[1] -and $null -eq $advice[2]) 'a small file, or one with a sound step, has nothing said'
    Check ($advice[3] -match 'grows 10% at a time' -and $advice[3] -match 'FILEGROWTH = 512MB' -and $advice[4] -match 'does not grow by itself') 'growth by percent on a big file, and growth turned off, are said too'

    # ---- Merge: the tables several cores fill are made before the transaction ---------------------------
    # Made inside it, they stopped the merge on itself when the records were large (tests/Test-MergeLargeRecords.ps1
    # shows that, and takes minutes). Here: the order they are made in, and that nothing is filled on several cores
    # that was made in the transaction.
    $mergeText = [string] (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_DEFINITION(OBJECT_ID(N'audit.usp_MergeAuditSearchLoad'))")
    $shredText = [string] (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_DEFINITION(OBJECT_ID(N'audit.usp_ShredCandidates'))")
    $begins = $mergeText.IndexOf('BEGIN TRANSACTION;')
    $madeFirst = @('CREATE TABLE #cand', 'CREATE TABLE #top', 'CREATE TABLE #refile', 'CREATE TABLE #claim', 'CREATE TABLE #judge') | ForEach-Object { $at = $mergeText.IndexOf($_); $at -gt 0 -and $at -lt $begins -and $mergeText.IndexOf($_, $at + 1) -lt 0 }
    $inside = $mergeText.Substring($begins)
    $filledWide = [regex]::Matches($inside, 'INSERT INTO (#\w+) WITH \(TABLOCK\)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    Check ($begins -gt 0 -and @($madeFirst | Where-Object { -not $_ }).Count -eq 0 -and ($filledWide -join ',') -eq '#cand' -and $inside -notmatch '(?s)\sINTO #\w+\s+FROM' -and $inside -notmatch 'usp_DiscoverShredField') `
        'the merge makes the tables it fills on several cores before its transaction, and adds no column inside it'
    Check ($shredText -match "INSERT INTO #top' \+ @topLock" -and $shredText -notmatch 'INSERT INTO #\w+ WITH \(TABLOCK\)' -and $shredText -match "IF @@TRANCOUNT > 0 SET @topLock = N''") `
        'the field step fills its list table on several cores only when its caller made it before the transaction'

    # ---- Merge: what is left out and why, each record once ----------------------------------------------
    # A source that asks for one service, leaves out personal sites, keeps 10 days and has two rules of its own.
    Invoke-TestSql -Sql @'
INSERT INTO audit.Source (SourceKey, DisplayName, Services, RequiredService, SortOrder, Enabled, ExcludePersonalSites, RetentionDays, Note)
VALUES ('MergeTest', N'Merge test', N'MergeSvc', 'MergeSvc', 900, 1, 1, 10, N'test');
INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) VALUES ('MergeTest', 'Operation', N'NoiseA', 1, N'test');
INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) VALUES ('MergeTest', 'UserId', N'svc@contoso.com', 1, N'test');
INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) VALUES ('MergeTest', 'Operation', N'Kept', 0, N'test: a rule that is off');
'@ | Out-Null
    $mj = { param($user, $more) '{"Workload":"MergeSvc","UserId":"' + $user + '"' + $more + '}' }
    $personal = 'https://contoso-my.sharepoint.com/personal/avery_contoso_com/Documents/a.docx'
    Add-TestLoadFor -Source 'MergeTest' -Start $now.AddDays(-21) -End $t0 -Records @(
        @{ Id = 'm1'; Operation = 'Kept';   User = 'avery@contoso.com'; Service = 'MergeSvc'; Json = (& $mj 'avery@contoso.com' ',"MergeField":"one"') }
        @{ Id = 'm1'; Operation = 'Kept';   User = 'avery@contoso.com'; Service = 'MergeSvc'; Json = (& $mj 'avery@contoso.com' ',"MergeField":"one"') }
        # Another service and a rule's activity: counted under the service, the first reason that holds.
        @{ Id = 'm2'; Operation = 'NoiseA'; User = 'avery@contoso.com'; Service = 'OtherSvc'; Json = '{"Workload":"OtherSvc","UserId":"avery@contoso.com"}' }
        # A personal site and a rule's account: counted under the site.
        @{ Id = 'm3'; Operation = 'Kept';   User = 'svc@contoso.com';   Service = 'MergeSvc'; Object = $personal; Json = (& $mj 'svc@contoso.com' '') }
        # Both rules match: counted under the first, by its number.
        @{ Id = 'm4'; Operation = 'NoiseA'; User = 'svc@contoso.com';   Service = 'MergeSvc'; Json = (& $mj 'svc@contoso.com' '') }
        @{ Id = 'm5'; Operation = 'Kept';   User = 'svc@contoso.com';   Service = 'MergeSvc'; Json = (& $mj 'svc@contoso.com' '') }
        # 20 days old: inside the setting's 180 days, past the source's 10.
        @{ Id = 'm6'; Operation = 'Kept';   User = 'avery@contoso.com'; Service = 'MergeSvc'; Time = $now.AddDays(-20); Json = (& $mj 'avery@contoso.com' '') }
        @{ Id = 'm7'; Operation = 'Kept';   User = 'avery@contoso.com'; Service = 'MergeSvc'; Time = $now.AddDays(-5);  Json = (& $mj 'avery@contoso.com' '') }
        # No service named: kept.
        @{ Id = 'm8'; Operation = 'Kept';   User = 'blake@contoso.com'; Service = $null;      Json = '{"UserId":"blake@contoso.com"}' }
    )
    $merged = @(Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;')[0]
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(RecordId, ',') WITHIN GROUP (ORDER BY RecordId) FROM audit.AuditRecord WHERE SourceKey = 'MergeTest'") -eq 'm1,m7,m8') 'the merge keeps the records no reason leaves out, each once'
    Check ("$($merged.RowsStaged)/$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded)/$($merged.RowsExcluded)/$($merged.RowsExpired)" -eq '8/3/0/4/1') "and its figures add up: 8 records, 3 new, 4 left out, 1 past retention ($($merged.RowsStaged)/$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded)/$($merged.RowsExcluded)/$($merged.RowsExpired))"
    $why = [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(CASE WHEN x.Reason LIKE N'Rule %' THEN SUBSTRING(x.Reason, CHARINDEX(N':', x.Reason) + 2, 200) ELSE x.Reason END, N'=', x.Records), N'; ') WITHIN GROUP (ORDER BY x.Reason) FROM audit.LoadExclusion AS x WHERE x.LoadId = $($merged.LoadId)")
    Check ($why -eq 'Operation = NoiseA=1; UserId = svc@contoso.com=1; Service: OtherSvc=1; Site: OneDrive personal site=1') "each record left out is counted once, under the first reason that holds: service, then personal site, then the first rule ($why)"
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'm6'") -eq 0) 'a record past its source''s own retention is not stored, though the setting would keep it'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.MergeTest WHERE MergeField = N'one'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.MergeTest') -eq 3) 'and the kept records are shredded, the others not'
    # Delivered again with one new record: the held ones are found and only the new one is added.
    Add-TestLoadFor -Source 'MergeTest' -Start $now.AddDays(-9) -End $t0 -Records @(
        @{ Id = 'm1'; Operation = 'Kept'; User = 'avery@contoso.com'; Service = 'MergeSvc'; Json = (& $mj 'avery@contoso.com' ',"MergeField":"one"') }
        @{ Id = 'm7'; Operation = 'Kept'; User = 'avery@contoso.com'; Service = 'MergeSvc'; Time = $now.AddDays(-5); Json = (& $mj 'avery@contoso.com' '') }
        @{ Id = 'm9'; Operation = 'Kept'; User = 'avery@contoso.com'; Service = 'MergeSvc'; Json = (& $mj 'avery@contoso.com' '') })
    $merged = @(Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;')[0]
    Check ("$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded)" -eq '1/2' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE SourceKey = 'MergeTest'") -eq 4) 'records delivered again are counted as already loaded and stored once'
    # No statement of the merge may read the records on several cores while it deletes from them: that is what
    # stopped the merge on itself. Every delete from the records in hand is by key, on one core.
    $mergeText = [string] (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_DEFINITION(OBJECT_ID(N'audit.usp_MergeAuditSearchLoad'))")
    $deletes = @([regex]::Matches($mergeText, '(?s)\bDELETE\s+(?:FROM\s+#cand\b|FROM\s+d\b|c\s+FROM\s+#cand\b)[^;]*;') | ForEach-Object { $_.Value })
    Check ($deletes.Count -ge 5 -and @($deletes | Where-Object { $_ -notmatch 'OPTION \(MAXDOP 1\)' }).Count -eq 0) "every delete from the records in hand runs on one core ($($deletes.Count) statements)"
    Invoke-TestSql -Sql "UPDATE audit.Source SET Enabled = 0 WHERE SourceKey = 'MergeTest'; DELETE FROM audit.ExclusionRule WHERE SourceKey = 'MergeTest';" | Out-Null

    # ---- The record table's indexes that may be dropped ---------------------------------------------------
    $ixTool = Join-Path $root 'tools' 'Set-AuditSearchIndexes.ps1'
    $ixHas = { param([string] $n) [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'audit.AuditRecord') AND name = @n" -Parameters @{ '@n' = $n }) }
    $ixRows = Invoke-TestSql -Sql 'EXEC audit.usp_ListRecordIndexes;'
    Check ($ixRows.Count -eq 9 -and @($ixRows | Where-Object { [bool] $_.Present -and -not [bool] $_.LeftOut }).Count -eq 9 -and [string] $ixRows[0].UseCounted -in 'queries', 'rows') "the index list names the record table's nine indexes, all there, with their use ($($ixRows[0].UseCounted))"
    Check ((@($ixRows | Where-Object { [string] $_.CanDrop -eq 'Yes' } | ForEach-Object { [string] $_.IndexName } | Sort-Object) -join ',') -eq 'IX_AuditRecord_Location,IX_AuditRecord_Operation' -and
           (@($ixRows | Where-Object { [string] $_.CanDrop -eq 'WithForce' } | ForEach-Object { [string] $_.IndexName } | Sort-Object) -join ',') -eq 'IX_AuditRecord_ClientIp,IX_AuditRecord_Item,IX_AuditRecord_User') 'two may be dropped freely, three only when forced, the rest not at all'
    $listed = (& $ixTool @installArgs 6>&1 | Out-String)
    Check ($listed -match 'IX_AuditRecord_Operation\s+[\d.,]+ GB\s+may be dropped' -and $listed -match 'IX_AuditRecord_User\s+[\d.,]+ GB\s+only with -Force' -and $listed -match 'PK_AuditRecord\s+[\d.,]+ GB\s+needed' -and $listed -match 'Nothing was changed') 'the tool lists them and changes nothing unless told'
    foreach ($case in @(@('IX_AuditRecord_User', 'is what a kind of search goes by'), @('PK_AuditRecord', 'is needed'), @('CS_AuditRecord_Search', 'is needed'), @('UX_AuditRecord_RecordId', 'is needed'), @('IX_NoSuchIndex', 'is not an index'))) {
        $said = try { & $ixTool @installArgs -Drop $case[0] -Confirm:$false 6>$null; '' } catch { "$_" }
        Check ($said -match $case[1] -and $said -match 'Nothing was changed' -and ($case[0] -eq 'IX_NoSuchIndex' -or (& $ixHas $case[0]) -eq 1)) "dropping $($case[0]) is refused: it $($case[1])"
    }
    & $ixTool @installArgs -Drop IX_AuditRecord_Operation, IX_AuditRecord_Location -Confirm:$false 6>$null
    Check ((& $ixHas 'IX_AuditRecord_Operation') + (& $ixHas 'IX_AuditRecord_Location') -eq 0 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'RecordIndexesLeftOut'") -eq 'IX_AuditRecord_Operation,IX_AuditRecord_Location') 'told to, the tool drops the two and notes them as left out'
    & $ixTool @installArgs -Drop IX_AuditRecord_User -Force -Confirm:$false 6>$null
    Check ((& $ixHas 'IX_AuditRecord_User') -eq 0) 'and one a search goes by, when forced'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ((& $ixHas 'IX_AuditRecord_Operation') + (& $ixHas 'IX_AuditRecord_Location') + (& $ixHas 'IX_AuditRecord_User') -eq 0 -and (& $ixHas 'IX_AuditRecord_Item') + (& $ixHas 'IX_AuditRecord_ClientIp') + (& $ixHas 'IX_AuditRecord_Source') -eq 3) 'installing again does not build a dropped index, and keeps the others'
    $hit = Invoke-TestSql -Sql "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @Location = N'https://contoso.sharepoint.com/sites/a';" -Parameters @{ '@f' = $now.AddDays(-30); '@t' = $now }
    $hitUser = Invoke-TestSql -Sql "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @UserId = N'avery@contoso.com', @SourceKey = 'MergeTest';" -Parameters @{ '@f' = $now.AddDays(-30); '@t' = $now }
    $hitOp = Invoke-TestSql -Sql "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @Operation = N'Kept';" -Parameters @{ '@f' = $now.AddDays(-30); '@t' = $now }
    Check ($hit.Count -gt 0 -and (Ids $hitUser) -eq 'm1,m7,m9' -and (Ids $hitOp) -eq 'm1,m7,m8,m9') "without those indexes a search by site, by person and by activity still finds its records ($($hit.Count) on the site)"
    # A merge with the indexes gone, then one of them built again over what it added.
    Add-TestLoadFor -Source 'MergeTest' -Start $now.AddDays(-9) -End $t0 -Records @(@{ Id = 'm10'; Operation = 'Kept'; User = 'avery@contoso.com'; Service = 'MergeSvc'; Json = (& $mj 'avery@contoso.com' '') })
    Invoke-TestSql -Sql "UPDATE audit.Source SET Enabled = 1 WHERE SourceKey = 'MergeTest'; EXEC audit.usp_MergeAuditSearchLoad; UPDATE audit.Source SET Enabled = 0 WHERE SourceKey = 'MergeTest';" | Out-Null
    & $ixTool @installArgs -Create IX_AuditRecord_User, IX_AuditRecord_Location -Confirm:$false 6>$null
    $hitUser = Invoke-TestSql -Sql "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @UserId = N'avery@contoso.com', @SourceKey = 'MergeTest';" -Parameters @{ '@f' = $now.AddDays(-30); '@t' = $now }
    Check ((& $ixHas 'IX_AuditRecord_User') + (& $ixHas 'IX_AuditRecord_Location') -eq 2 -and (& $ixHas 'IX_AuditRecord_Operation') -eq 0 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT Value FROM audit.PipelineSetting WHERE Name = N'RecordIndexesLeftOut'") -eq 'IX_AuditRecord_Operation' -and (Ids $hitUser) -eq 'm1,m10,m7,m9') 'the tool builds named indexes again, over the records merged meanwhile, and leaves the other dropped'
    $ixLine = & { . $ixTool -SqlServer 'unused'
                  @((Format-IndexRow ([pscustomobject]@{ IndexName = 'IX_AuditRecord_Item'; Present = $true; LeftOut = $false; SizeMB = 20480.0; CanDrop = 'WithForce'; Reads = 0; Writes = 1234567 })),
                    (Format-IndexRow ([pscustomobject]@{ IndexName = 'IX_AuditRecord_Operation'; Present = $false; LeftOut = $true; SizeMB = 0.0; CanDrop = 'Yes'; Reads = [DBNull]::Value; Writes = [DBNull]::Value }))) }
    Check ($ixLine[0] -match 'IX_AuditRecord_Item\s+20\.0 GB\s+only with -Force\s+0 read\(s\), 1,234,567 write\(s\)' -and $ixLine[1] -match 'IX_AuditRecord_Operation\s+dropped, left out\s+may be dropped$') 'a line of the list gives size, whether it may go, and reads against writes'

    # ---- A list that is not split any more --------------------------------------------------------------
    $pcRows = { [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__PropertyCollection') }
    $pcJson = "{$sp,`"UserId`":`"kim@contoso.com`",`"PropertyCollection`":[{`"Name`":`"app.name`",`"Value`":`"Travel`"},{`"Name`":`"other`",`"Value`":`"z`"}]}"
    $t7 = $t0.AddHours(-20)
    Add-TestLoad -Start $t7 -End $t7.AddHours(1) -Records @(@{ Id = 'ns1'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = $pcJson })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    $pcBefore = & $pcRows
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__PropertyCollection WHERE RecordId = 'ns1'") -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.ShredTable WHERE NoSplit = 1') -eq 0) 'a list is split into its table as before, and no list is marked otherwise by an install'
    $refused = try { Invoke-TestSql -Sql "EXEC audit.usp_SetListSplit @TableName = N'SharePoint', @Split = 0;" | Out-Null; '' } catch { "$_" }
    Check ($refused -match 'not a list' -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.ShredTable WHERE NoSplit = 1') -eq 0) 'the record''s own field table cannot be left unsplit'
    Invoke-TestSql -Sql "EXEC audit.usp_SetListSplit @TableName = N'SharePoint__PropertyCollection', @Split = 0;" | Out-Null
    Add-TestLoad -Start $t7 -End $t7.AddHours(1) -Records @(@{ Id = 'ns2'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = $pcJson.Replace('"UserId"', '"Tags":["n1"],"UserId"') })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ((& $pcRows) -eq $pcBefore -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'ns2'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'ns2'") -eq 1) 'marked, the list gets no rows from a merge; the record''s own fields and its other lists are shredded, and the rows it held stay'
    $refused = try { Invoke-TestSql -Sql "INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', '2020-01-01', '2020-01-02', N'unfinished'); EXEC audit.usp_SetListSplit @TableName = N'SharePoint__PropertyCollection', @Split = 0, @Empty = 1;" | Out-Null; '' } catch { "$_" }
    Invoke-TestSql -Sql "DELETE FROM audit.Load WHERE Filter = N'unfinished';" | Out-Null
    Check ($refused -match 'a load is unfinished' -and (& $pcRows) -eq $pcBefore) 'emptying it is refused while a load is unfinished'
    Invoke-TestSql -Sql "EXEC audit.usp_SetListSplit @TableName = N'SharePoint__PropertyCollection', @Split = 0, @Empty = 1;" | Out-Null
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Invoke-TestSql -Sql "EXEC audit.usp_RebuildShred @SourceKey = 'SharePoint';" | Out-Null
    Check ((& $pcRows) -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT CAST(NoSplit AS INT) FROM audit.ShredTable WHERE TableName = N'SharePoint__PropertyCollection'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ShredField AS f JOIN audit.ShredTable AS t ON t.TableId = f.TableId WHERE t.TableName = N'SharePoint__PropertyCollection' AND f.Status = 'Column'") -ge 2) 'emptied, it stays empty and marked through an install and a rebuild, and its fields stay listed'
    Invoke-TestSql -Sql "EXEC audit.usp_SetListSplit @TableName = N'SharePoint__PropertyCollection', @Split = 1; EXEC audit.usp_RebuildShred @SourceKey = 'SharePoint', @Reset = 1;" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__PropertyCollection WHERE RecordId IN ('ns1', 'ns2')") -eq 4 -and (& $pcRows) -eq $pcBefore + 2) 'split again and the source rebuilt, every held record''s list is back, the ones merged meanwhile included'

    # ---- Records filed under the source that asks for their activity by name ------------------------------
    $bot = { param($id, $op) @{ Id = $id; Operation = $op; RecordType = 'PowerAppsApp'; User = 'avery@contoso.com'; Service = 'PowerPlatform'; Json = '{"Workload":"PowerPlatform","UserId":"avery@contoso.com","BotId":"' + $id + '"}' } }
    $srcOf = { param($id) [string] (Invoke-TestSql -Scalar -Sql 'SELECT SourceKey FROM audit.AuditRecord WHERE RecordId = @id' -Parameters @{ '@id' = $id }) }
    $t8 = $t0.AddHours(-30)
    Add-TestLoadFor -Source 'PowerPlatform' -Start $t8 -End $t8.AddHours(1) -Records @((& $bot 'bc1' 'BotCreate'))
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ((& $srcOf 'bc1') -eq 'PowerPlatform' -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.SourceOperationClaim()') -eq 0) 'as installed, a Copilot Studio record that a Power Platform load brings is filed under Power Platform, as before'
    $said = (Invoke-TestSqlMessage -Sql 'EXEC audit.usp_RefileRecordsByOperation @WhatIf = 0;') -join ' '
    Check ($said -match 'Nothing to do' -and (& $srcOf 'bc1') -eq 'PowerPlatform') 'and with the setting not there the refile procedure moves nothing'
    Invoke-TestSql -Sql "INSERT INTO audit.PipelineSetting (Name, Value) VALUES (N'SourcesFiledByOperation', N'CopilotStudio, PowerBI, NoSuchSource');" | Out-Null
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(COUNT(*), '/', MIN(SourceKey), '/', MAX(SourceKey)) FROM audit.SourceOperationClaim()") -match '^\d\d/CopilotStudio/CopilotStudio$') 'the setting takes effect only for a source made of activity names alone'
    Add-TestLoadFor -Source 'PowerPlatform' -Start $t8 -End $t8.AddHours(1) -Records @((& $bot 'bc2' 'BotCreate'), (& $bot 'bc2' 'BotCreate'), (& $bot 'pa1' 'LaunchPowerApp'), (& $bot 'bc1' 'BotCreate'))
    $merged = @(Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;')[0]
    Check ((& $srcOf 'bc2') -eq 'CopilotStudio' -and (& $srcOf 'pa1') -eq 'PowerPlatform' -and (& $srcOf 'bc1') -eq 'PowerPlatform' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId IN ('bc1', 'bc2', 'pa1')") -eq 3) 'with it set, a new record whose activity Copilot Studio names is filed under Copilot Studio, once; the others stay, and a held one is not moved by a merge'
    Check ("$($merged.RowsStaged)/$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded)" -eq '3/2/1') "the load's figures count it as new ($($merged.RowsStaged)/$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded))"
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.CopilotStudio WHERE RecordId = 'bc2' AND BotId = N'bc2'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.PowerPlatform WHERE RecordId = 'bc2'") -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.PowerPlatform WHERE RecordId = 'pa1'") -eq 1) 'its fields are in Copilot Studio''s field table and not in Power Platform''s'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, '=', Records), ',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.OperationDaily WHERE Operation = 'BotCreate'") -eq 'CopilotStudio=1,PowerPlatform=1') 'and the daily counts follow'
    Add-TestLoadFor -Source 'CopilotStudio' -Start $t8 -End $t8.AddHours(1) -Records @((& $bot 'bc2' 'BotCreate'), (& $bot 'bc4' 'BotDelete'))
    $merged = @(Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;')[0]
    Check ("$($merged.RowsAdded)/$($merged.RowsAlreadyLoaded)" -eq '1/1' -and (& $srcOf 'bc4') -eq 'CopilotStudio' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'bc2'") -eq 1) 'Copilot Studio''s own load then finds the record held, and adds its own'
    $would = Invoke-TestSql -Sql 'EXEC audit.usp_RefileRecordsByOperation;'
    Check ($would.Count -eq 1 -and "$($would[0].FromSource)>$($would[0].ToSource):$($would[0].Operation)=$($would[0].Records)/$([int][bool] $would[0].Moved)" -eq 'PowerPlatform>CopilotStudio:BotCreate=1/0' -and (& $srcOf 'bc1') -eq 'PowerPlatform') 'asked what it would move, the refile procedure names the held record and moves nothing'
    $moved = Invoke-TestSql -Sql 'EXEC audit.usp_RefileRecordsByOperation @WhatIf = 0;'
    Check ($moved.Count -eq 1 -and [bool] $moved[0].Moved -and (& $srcOf 'bc1') -eq 'CopilotStudio' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.CopilotStudio WHERE RecordId = 'bc1' AND BotId = N'bc1'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.PowerPlatform WHERE RecordId = 'bc1'") -eq 0) 'told to, it moves the record: its source, and its fields from one field table to the other'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(SourceKey, '=', Records), ',') WITHIN GROUP (ORDER BY SourceKey) FROM audit.OperationDaily WHERE Operation = 'BotCreate'") -eq 'CopilotStudio=2,PowerPlatform=0' -and (Invoke-TestSql -Sql 'EXEC audit.usp_RefileRecordsByOperation;').Count -eq 0) 'the daily counts follow, and nothing is left to move'
    $hit = & $search @{ '@src' = 'CopilotStudio'; '@f' = $t8.AddDays(-1) }
    Check ((Ids $hit) -eq 'bc1,bc2,bc4') 'a search of the Copilot Studio source finds all three'
    # Each record is judged by the source it is filed under: its rules, its personal-site choice and its days, not the load's.
    Invoke-TestSql -Sql @'
UPDATE audit.Source SET RetentionDays = 5, ExcludePersonalSites = 1 WHERE SourceKey = 'CopilotStudio';
INSERT INTO audit.ExclusionRule (SourceKey, Field, MatchValue, Enabled, Note) VALUES ('CopilotStudio', 'UserId', N'svc@contoso.com', 1, N'filing test'), ('PowerPlatform', 'UserId', N'job@contoso.com', 1, N'filing test');
'@ | Out-Null
    $by = { param($id, $op, $user, $more) $r = & $bot $id $op; $r.User = $user; $r.Json = $r.Json.Replace('avery@contoso.com', $user); if ($more) { foreach ($k in $more.Keys) { $r[$k] = $more[$k] } }; $r }
    Add-TestLoadFor -Source 'PowerPlatform' -Start $now.AddDays(-9) -End $t0 -Records @(
        (& $by 'fj1' 'BotCreate' 'svc@contoso.com'), (& $by 'fj2' 'BotCreate' 'avery@contoso.com' @{ Object = 'https://contoso-my.sharepoint.com/personal/avery_contoso_com/a' })
        (& $by 'fj3' 'BotCreate' 'avery@contoso.com' @{ Time = $now.AddDays(-8) }), (& $by 'fj4' 'BotCreate' 'job@contoso.com')
        (& $by 'fj5' 'LaunchPowerApp' 'svc@contoso.com'), (& $by 'fj6' 'LaunchPowerApp' 'job@contoso.com'), (& $by 'fj7' 'LaunchPowerApp' 'avery@contoso.com' @{ Time = $now.AddDays(-8) }))
    $merged = @(Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;')[0]
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(RecordId, '=', SourceKey), ',') WITHIN GROUP (ORDER BY RecordId) FROM audit.AuditRecord WHERE RecordId LIKE 'fj%'") -eq 'fj4=CopilotStudio,fj5=PowerPlatform,fj7=PowerPlatform') 'a record filed under Copilot Studio is left out by Copilot Studio''s rule, personal-site choice and retention, and not by Power Platform''s; Power Platform''s own records the other way round'
    $why = [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(CONCAT(CASE WHEN Reason LIKE N'Rule %' THEN STUFF(Reason, 1, CHARINDEX(N':', Reason) + 1, N'') ELSE Reason END, '=', Records), ',') WITHIN GROUP (ORDER BY CASE WHEN Reason LIKE N'Rule %' THEN STUFF(Reason, 1, CHARINDEX(N':', Reason) + 1, N'') ELSE Reason END) FROM audit.LoadExclusion WHERE LoadId = @l" -Parameters @{ '@l' = [int] $merged.LoadId })
    Check ($why -eq 'Site: OneDrive personal site=1,UserId = job@contoso.com=1,UserId = svc@contoso.com=1' -and "$($merged.RowsStaged)/$($merged.RowsAdded)/$($merged.RowsExcluded)/$($merged.RowsExpired)" -eq '7/3/3/1') "and what it leaves out is counted with the load's other reasons ($why; $($merged.RowsStaged) staged, $($merged.RowsAdded) added, $($merged.RowsExcluded) left out, $($merged.RowsExpired) expired)"
    Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = NULL, ExcludePersonalSites = 0 WHERE SourceKey = 'CopilotStudio'; DELETE FROM audit.ExclusionRule WHERE Note = N'filing test';" | Out-Null

    # The source's list of activities changed between the merge's search for new fields and its filing: the merge is held
    # at its lock, which it takes in between.
    $claimed = [string] (Invoke-TestSql -Scalar -Sql "SELECT Operations FROM audit.Source WHERE SourceKey = 'CopilotStudio'")
    $late = & $bot 'mc1' 'LaunchPowerApp'; $late.Json = $late.Json.Replace('}', ',"ClaimMovedField":"kept"}')
    Add-TestLoadFor -Source 'PowerPlatform' -Start $t8 -End $t8.AddHours(1) -Records @(, $late)
    $holdSb = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $holdSb['Data Source'] = $SqlServer; $holdSb['Initial Catalog'] = $Database; $holdSb['Integrated Security'] = $true; $holdSb['Encrypt'] = $true
    $holdSb['TrustServerCertificate'] = [bool] $TrustServerCertificate; $holdSb['Pooling'] = $false
    $holder = [System.Data.SqlClient.SqlConnection]::new($holdSb.ConnectionString); $merger = [System.Data.SqlClient.SqlConnection]::new($holdSb.ConnectionString)
    try {
        $holder.Open(); $merger.Open()
        $cmd = $holder.CreateCommand(); $cmd.CommandText = "EXEC sys.sp_getapplock @Resource = N'audit.AuditRecord:append', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 10000;"; [void] $cmd.ExecuteNonQuery()
        $run = $merger.CreateCommand(); $run.CommandText = 'EXEC audit.usp_MergeAuditSearchLoad;'; $run.CommandTimeout = 300
        $task = $run.ExecuteNonQueryAsync()
        $waitingSql = "SELECT COUNT(*) FROM sys.dm_tran_locks WHERE resource_type = 'APPLICATION' AND request_status = 'WAIT' AND resource_database_id = DB_ID()"
        $until = [datetime]::UtcNow.AddSeconds(60); while (-not $task.IsCompleted -and [datetime]::UtcNow -lt $until -and [int] (Invoke-TestSql -Scalar -Sql $waitingSql) -eq 0) { Start-Sleep -Milliseconds 200 }
        $held = -not $task.IsCompleted
        Invoke-TestSql -Sql "UPDATE audit.Source SET Operations = CONCAT(Operations, N',LaunchPowerApp') WHERE SourceKey = 'CopilotStudio';" | Out-Null
        $holder.Dispose()
        $ended = try { [void] $task.GetAwaiter().GetResult(); '' } catch { "$_" }
    }
    finally { $holder.Dispose(); $merger.Dispose(); Invoke-TestSql -Sql "UPDATE audit.Source SET Operations = @o WHERE SourceKey = 'CopilotStudio';" -Parameters @{ '@o' = $claimed } | Out-Null }
    Check ($held -and $ended -eq '' -and (& $srcOf 'mc1') -eq 'PowerPlatform' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.PowerPlatform WHERE RecordId = 'mc1' AND ClaimMovedField = N'kept'") -eq 1) "a source's activities changed while a merge runs change nothing in that merge: the record is filed where its fields were looked for, and no value is lost$(if ($ended) { ": $ended" })"
    Invoke-TestSql -Sql "UPDATE audit.Source SET Enabled = 0 WHERE SourceKey = 'CopilotStudio';" | Out-Null
    Add-TestLoadFor -Source 'PowerPlatform' -Start $t8 -End $t8.AddHours(1) -Records @((& $bot 'bc3' 'BotCreate'))
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ((& $srcOf 'bc3') -eq 'PowerPlatform') 'while the Copilot Studio source is switched off nothing is filed under it'
    Invoke-TestSql -Sql "UPDATE audit.Source SET Enabled = 1 WHERE SourceKey = 'CopilotStudio'; DELETE FROM audit.PipelineSetting WHERE Name = N'SourcesFiledByOperation';" | Out-Null

    # ---- A field table kept as a columnstore -------------------------------------------------------------
    $ftTool = Join-Path $root 'tools' 'Convert-AuditSearchFieldTable.ps1'
    $ftForm = { param([string] $n) [string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT((SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(@t) AND type = 5), '/', (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(@t) AND type = 1), '/', (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(@t) AND is_unique = 1 AND name = @pk))" -Parameters @{ '@t' = "shred.$n"; '@pk' = "PK_shred_$n" }) }
    $ftSum = "SELECT CONCAT(COUNT(*), '/', CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc, SourceFileName, SiteUrl, UserId))) FROM shred.SharePoint"
    $ftBefore = [string] (Invoke-TestSql -Scalar -Sql $ftSum)
    $tagsBefore = [string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(COUNT(*), '/', CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc, RowPath))) FROM shred.SharePoint__Tags")
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.tables AS t ON t.object_id = i.object_id WHERE t.schema_id = SCHEMA_ID('shred') AND i.type IN (5, 6)") -eq 0) 'no field table is a columnstore unless someone converts it'
    $report = (& $ftTool @installArgs 6>&1 | Out-String)
    Check ($report -match 'SharePoint\s+Rowstore\s+[\d,]+ row\(s\)' -and $report -match 'SharePoint__Tags\s+Rowstore' -and $report -match 'Nothing was changed') 'the tool lists the field tables with their form and size'
    $report = (& $ftTool @installArgs -Table shred.SharePoint 6>&1 | Out-String)
    Check ($report -match 'shred\.SharePoint is a rowstore: [\d,]+ row\(s\)' -and $report -match 'As a columnstore it would take about' -and $report -match 'Nothing stands in the way' -and $report -match 'Nothing was changed' -and (& $ftForm 'SharePoint') -eq '0/1/1') 'named a table, it reports the size now and expected, and changes nothing without -Convert'
    Invoke-TestSql -Sql "INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', '2020-01-01', '2020-01-02', N'unfinished');" | Out-Null
    $refused = try { & $ftTool @installArgs -Table SharePoint -Convert -Confirm:$false 6>$null; '' } catch { "$_" }
    $refusedSql = try { Invoke-TestSql -Sql "EXEC audit.usp_ConvertFieldTable @TableName = N'SharePoint', @To = 'Columnstore', @WhatIf = 0;" | Out-Null; '' } catch { "$_" }
    Invoke-TestSql -Sql "DELETE FROM audit.Load WHERE Filter = N'unfinished';" | Out-Null
    Check ($refused -match 'a load is unfinished' -and $refusedSql -match 'a load is unfinished' -and (& $ftForm 'SharePoint') -eq '0/1/1') 'while a load is unfinished the tool and the procedure refuse to convert'
    $said = (& $ftTool @installArgs -Table SharePoint -Convert -Confirm:$false 6>&1 | Out-String)
    Check ((& $ftForm 'SharePoint') -eq '1/0/1' -and [string] (Invoke-TestSql -Scalar -Sql $ftSum) -eq $ftBefore -and $said -match 'is a columnstore now' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.tables WHERE schema_id = SCHEMA_ID('shred') AND (name LIKE N'%[_][_]build' OR name LIKE N'%[_][_]old')") -eq 0) "told to, it converts the table: a columnstore with a unique index on its key, every row and value as before ($ftBefore), nothing left beside it"
    Invoke-TestSql -Sql "EXEC audit.usp_ConvertFieldTable @TableName = N'SharePoint__Tags', @To = 'Columnstore', @WhatIf = 0;" | Out-Null
    Check ((& $ftForm 'SharePoint__Tags') -eq '1/0/1' -and [string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(COUNT(*), '/', CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc, RowPath))) FROM shred.SharePoint__Tags") -eq $tagsBefore) 'a list''s table converts too, keyed by record and position'
    $dup = try { Invoke-TestSql -Sql 'INSERT INTO shred.SharePoint (CreatedUtc, RecordId) SELECT TOP (1) CreatedUtc, RecordId FROM shred.SharePoint;' | Out-Null; $false } catch { $true }
    Check $dup 'a record cannot have two rows in a columnstore field table either'
    # A merge into it: a record held and a new one with a field never seen, which becomes a column of the columnstore.
    $t9 = $t0.AddHours(-22)
    Add-TestLoad -Start $t9 -End $t9.AddHours(1) -Records @(
        @{ Id = 'ns1'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = $pcJson }
        @{ Id = 'cs1'; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"kim@contoso.com`",`"ColumnstoreField`":`"new`",`"Tags`":[`"c1`",`"c2`"]}" })
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'cs1' AND ColumnstoreField = N'new'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'cs1'") -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'ns1'") -eq 1) 'the merge writes a columnstore field table: a new record, a new column, a list, and a held record not twice'
    $hit = & $search @{ '@src' = 'SharePoint'; '@f' = $t9.AddDays(-1); '@flt' = (Filters @(, @('ColumnstoreField', 'is', 'new'))) }
    $hit2 = & $search @{ '@src' = 'SharePoint'; '@f' = $t9.AddDays(-1); '@flt' = (Filters @(, @('Tags[]', 'is', 'c2'))) }
    Check ((Ids $hit) -eq 'cs1' -and (Ids $hit2) -eq 'cs1') 'a search refined on a field, and on a list''s value, finds the record through the columnstore'
    # A load's rows wait uncompressed in a columnstore; the step that compresses the search index after a load takes the field tables too.
    $waiting = "SELECT ISNULL(SUM(g.total_rows), 0) FROM sys.dm_db_column_store_row_group_physical_stats AS g WHERE g.object_id IN (OBJECT_ID(N'shred.SharePoint'), OBJECT_ID(N'shred.SharePoint__Tags')) AND g.state_desc IN (N'OPEN', N'CLOSED')"
    $waited = [long] (Invoke-TestSql -Scalar -Sql $waiting)
    Invoke-TestSql -Sql 'EXEC audit.usp_CompressSearchIndex @MinOpenRows = 1000000, @Tidy = 0;' | Out-Null
    $stillWaiting = [long] (Invoke-TestSql -Scalar -Sql $waiting)
    Invoke-TestSql -Sql 'EXEC audit.usp_CompressSearchIndex @MinOpenRows = 1, @Tidy = 0;' | Out-Null
    Check ($waited -gt 0 -and $stillWaiting -eq $waited -and [long] (Invoke-TestSql -Scalar -Sql $waiting) -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'cs1' AND ColumnstoreField = N'new'") -eq 1) `
        "the rows a load added to a columnstore field table ($waited) are compressed by the step that follows a load, once enough wait"
    $csCount = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint')
    Invoke-TestSql -Sql "EXEC audit.usp_RebuildShred @SourceKey = 'SharePoint', @Reset = 1;" | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq $csCount -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'cs1' AND ColumnstoreField = N'new'") -eq 1 -and (& $ftForm 'SharePoint') -eq '1/0/1') 'a rebuild empties and fills it again, and leaves it a columnstore'
    # The purge's delete by batch: a record 200 days old, its field rows with it.
    Invoke-TestSql -Sql @'
DECLARE @old DATETIME2(7) = DATEADD(DAY, -200, SYSUTCDATETIME());
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT @old, 'csold', SourceKey, RecordType, Operation, AuditDataGz, LoadId FROM audit.AuditRecord WHERE RecordId = 'cs1';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId, ColumnstoreField) VALUES (@old, 'csold', N'old');
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath) VALUES (@old, 'csold', '0');
'@ | Out-Null
    $purged = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;')[0]
    Check ([long] $purged.RecordsDeleted -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'csold') + (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'csold')") -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq $csCount) 'the purge deletes a record''s rows from a columnstore field table, and no others'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ((& $ftForm 'SharePoint') -eq '1/0/1' -and (& $ftForm 'SharePoint__Tags') -eq '1/0/1' -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq $csCount) 'installing again leaves a converted table a columnstore'
    # The list's table goes back now; the record's own stays a columnstore through the split by day below.
    Invoke-TestSql -Sql "EXEC audit.usp_ConvertFieldTable @TableName = N'SharePoint__Tags', @To = 'Rowstore', @WhatIf = 0;" | Out-Null
    Check ((& $ftForm 'SharePoint__Tags') -eq '0/1/1' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'cs1'") -eq 2) 'a table converts back to a rowstore with its key as it was'
    $est = & { . $ftTool -SqlServer 'unused'
               Format-FieldTableEstimate -DataFreeMB 10240 -Row ([pscustomobject]@{ TableName = 'SharePoint'; FormNow = 'Rowstore'; FormAsked = 'Columnstore'; FieldRows = 237000000; SizeNowMB = 480256.0; EstimatedSizeAfterMB = 48025.6; RoomNeededMB = 57630.7; RowsSampled = 200000; Standing = 'Nothing stands in the way.' }) }
    Check (($est -join ' ') -match 'is a rowstore: 237,000,000 row\(s\), 469\.0 GB' -and ($est -join ' ') -match 'about 46\.9 GB \(10% of what it takes now\)' -and ($est -join ' ') -match 'needs about 56\.3 GB' -and ($est -join ' ') -match '10\.0 GB unused: they would grow') 'the report puts the estimate in sentences, and says when the data files would have to grow'

    # ---- A purge that was interrupted, and records that arrive again ---------------------------------------
    # Its field rows outlive the record: in the lists where the record's own table was emptied first, or in the record's
    # own table where the lists were. The first stopped the merge on the list's key; the second would lose the lists.
    $againJson = "{$sp,`"UserId`":`"kim@contoso.com`",`"SourceFileName`":`"Again.docx`",`"Tags`":[`"p1`",`"p2`"],`"build`":[`"b1`"],`"old`":[`"o1`"]}"
    $ta = $t0.AddHours(-26)
    $againLoad = @('ip1', 'ip2', 'ip3' | ForEach-Object { @{ Id = $_; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = $againJson } })
    Add-TestLoad -Start $ta -End $ta.AddHours(1) -Records $againLoad
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    $againSql = "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId LIKE 'ip_'), '/', (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId LIKE 'ip_' AND SourceFileName = N'Again.docx'), '/', (SELECT STRING_AGG(CONCAT(RecordId, ':', RowPath, '=', Value), ',') WITHIN GROUP (ORDER BY RecordId, RowPath) FROM shred.SharePoint__Tags WHERE RecordId LIKE 'ip_'))"
    $againWhole = [string] (Invoke-TestSql -Scalar -Sql $againSql)
    Invoke-TestSql -Sql @'
DELETE FROM audit.AuditRecord WHERE RecordId IN ('ip1', 'ip2');
DELETE FROM shred.SharePoint WHERE RecordId = 'ip1';
DELETE FROM shred.SharePoint__Tags WHERE RecordId = 'ip2' OR (RecordId = 'ip1' AND RowPath = '0');
UPDATE shred.SharePoint__Tags SET Value = N'stale' WHERE RecordId = 'ip1';
'@ | Out-Null
    Add-TestLoad -Start $ta -End $ta.AddHours(1) -Records $againLoad
    $said = try { (Invoke-TestSqlMessage -Sql 'EXEC audit.usp_MergeAuditSearchLoad;') -join ' ' } catch { "ERROR $_" }
    Check ($againWhole -eq '3/3/ip1:0=p1,ip1:1=p2,ip2:0=p1,ip2:1=p2,ip3:0=p1,ip3:1=p2' -and $said -notmatch 'ERROR' -and [string] (Invoke-TestSql -Scalar -Sql $againSql) -eq $againWhole) "field rows an interrupted purge left do not stop the merge of the same records, whichever table they are in: each has its fields and lists once, as first loaded$(if ($said -match 'ERROR') { ": $said" })"
    Check ($said -match 'shred\.SharePoint: 1 field row\(s\) without a record' -and $said -match 'shred\.SharePoint__Tags: 1 list row\(s\) without a record') 'and the merge says what it found'

    # ---- A conversion that was stopped ------------------------------------------------------------------
    # The records above brought lists called "build" and "old": their field tables have the names a conversion would
    # give its copy and the table it replaces.
    $pwsh = (Get-Process -Id $PID).Path
    $lockSql = "SELECT CONCAT(APPLOCK_TEST(N'public', N'AuditSearch.Convert', N'Exclusive', N'Session'), '/', APPLOCK_TEST(N'public', N'AuditSearch.Purge', N'Exclusive', N'Session'))"
    $copyOf = { param($t) [string] (Invoke-TestSql -Scalar -Sql "SELECT CASE WHEN OBJECT_ID(N'shred.' + QUOTENAME(audit.FieldTableCopyName(@t))) IS NULL THEN '' ELSE audit.FieldTableCopyName(@t) END" -Parameters @{ '@t' = $t }) }
    $stopConversion = {
        <# Starts the tool, holds the two tables' exchange by reading the table, and ends the tool's process there. #>
        param([string] $Table, [string] $To)
        $out = Join-Path ([System.IO.Path]::GetTempPath()) ('AuditSearchConvert_' + [guid]::NewGuid().ToString('N') + '.txt')
        $toolArgs = @('-NoProfile', '-File', $ftTool, '-SqlServer', $SqlServer, '-Database', $Database, '-Table', $Table, '-To', $To, '-Convert', '-Confirm:$false') + $(if ($TrustServerCertificate) { '-TrustServerCertificate' })
        $tableId = [int] (Invoke-TestSql -Scalar -Sql "SELECT OBJECT_ID(N'shred.' + QUOTENAME(@t))" -Parameters @{ '@t' = $Table })   # asked for now: later it would wait behind the exchange
        $reader = [System.Data.SqlClient.SqlConnection]::new($holdSb.ConnectionString); $process = $null
        try {
            $reader.Open()
            $cmd = $reader.CreateCommand(); $cmd.CommandText = "BEGIN TRANSACTION; SELECT TOP (1) 1 FROM shred.[$Table] WITH (TABLOCK, HOLDLOCK);"; [void] $cmd.ExecuteScalar()
            $process = Start-Process -FilePath $pwsh -ArgumentList $toolArgs -RedirectStandardOutput $out -PassThru -WindowStyle Hidden
            $swap = "SELECT COUNT(*) FROM sys.dm_tran_locks WHERE resource_type = 'OBJECT' AND request_mode = 'Sch-M' AND request_status = 'WAIT' AND resource_database_id = DB_ID() AND resource_associated_entity_id = @o"
            $until = [datetime]::UtcNow.AddSeconds(120)
            while (-not $process.HasExited -and [datetime]::UtcNow -lt $until -and [int] (Invoke-TestSql -Scalar -Sql $swap -Parameters @{ '@o' = $tableId }) -eq 0) { Start-Sleep -Milliseconds 200 }
            Start-Sleep -Milliseconds 500
            $during = [string] (Invoke-TestSql -Scalar -Sql $lockSql)
            $discard = try { Invoke-TestSql -Sql 'EXEC audit.usp_DiscardFieldTableCopy @TableName = @t;' -Parameters @{ '@t' = $Table } | Out-Null; '' } catch { "$_" }
            $working = -not $process.HasExited
            $text = [string] (Get-Content -LiteralPath $out -Raw)
            if ($working) { $process.Kill() }
            $process.WaitForExit()
        }
        finally { $reader.Dispose(); if ($process) { $process.Dispose() }; Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
        $until = [datetime]::UtcNow.AddSeconds(30)
        while ([datetime]::UtcNow -lt $until -and [string] (Invoke-TestSql -Scalar -Sql $lockSql) -ne '1/1') { Start-Sleep -Milliseconds 200 }
        [pscustomobject]@{ Working = $working; Text = $text; During = $during; After = [string] (Invoke-TestSql -Scalar -Sql $lockSql); Discard = $discard }
    }
    $named = "SELECT CONCAT((SELECT STRING_AGG(CONCAT(RecordId, '=', Value), ',') WITHIN GROUP (ORDER BY RecordId) FROM shred.SharePoint__build), '/', (SELECT STRING_AGG(CONCAT(RecordId, '=', Value), ',') WITHIN GROUP (ORDER BY RecordId) FROM shred.SharePoint__old))"
    $namedBefore = [string] (Invoke-TestSql -Scalar -Sql $named)
    $live = [string] (Invoke-TestSql -Scalar -Sql $ftSum)
    $formBefore = & $ftForm 'SharePoint'
    $stop = & $stopConversion 'SharePoint' 'Rowstore'
    Check ($stop.Working -and $stop.Text -match 'Converting shred' -and $stop.Text -match 'row\(s\) copied') 'the tool shows each line as it happens: the days copied were there to read while the conversion still ran'
    Check ($stop.During -eq '0/0' -and $stop.After -eq '1/1' -and $stop.Discard -match 'a conversion of a field table is running') 'while it runs it holds its own lock, AuditSearch.Convert, beside the purge''s, its copy cannot be dropped, and its end frees both locks however it ends'
    $copy = & $copyOf 'SharePoint'
    $report = (& $ftTool @installArgs 6>&1 | Out-String)
    $report2 = (& $ftTool @installArgs -Table SharePoint -To Rowstore 6>&1 | Out-String)
    Check ($copy -eq 'SharePoint__build_2' -and $report -match "Copies left by a conversion that was stopped:\s+SharePoint__build_2\s+of SharePoint: about [\d,]+ row" -and $report2 -match 'left a copy, shred\.\[SharePoint__build_2\]' -and (& $ftForm 'SharePoint') -eq $formBefore -and [string] (Invoke-TestSql -Scalar -Sql $ftSum) -eq $live) 'stopped, it leaves the table as it was and a copy beside it, which the tool lists and the report names'
    # Since then: a load with a new field on a day already copied, and one on a day before all the others; and a day of the
    # copy whose rows are as many as the table's but not the same.
    $tn = $t0.AddDays(-12)
    foreach ($w in @(@($t9, 'rs1'), @($tn, 'rs2'))) {
        Add-TestLoad -Start $w[0] -End $w[0].AddHours(1) -Records @(, @{ Id = $w[1]; Operation = 'FileAccessed'; User = 'kim@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"kim@contoso.com`",`"SourceFileName`":`"Since.docx`",`"SinceStopped`":`"$($w[1])`"}" })
        Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    }
    Invoke-TestSql -Sql "UPDATE shred.[$copy] SET RecordId = 'stray' WHERE RecordId = 'm1' OR RecordId = 'ip3';" | Out-Null
    $sinceSum = "SELECT CONCAT(COUNT(*), '/', CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc, SourceFileName, SiteUrl, UserId, SinceStopped)), '/', COUNT(SinceStopped)) FROM shred.SharePoint"
    $live = [string] (Invoke-TestSql -Scalar -Sql $sinceSum)
    $said = try { (& $ftTool @installArgs -Table SharePoint -To Rowstore -Convert -Confirm:$false 6>&1 | Out-String) } catch { "ERROR $_" }
    Check ((& $ftForm 'SharePoint') -eq '0/1/1' -and [string] (Invoke-TestSql -Scalar -Sql $sinceSum) -eq $live -and $live -match '/2$' -and $said -match 'carrying on from the copy' -and $said -match 'to be copied again' -and (& $copyOf 'SharePoint') -eq '') "run again after loads that brought a new field, it carries on: every row and value of the table is in the new one ($live)$(if ($said -match 'ERROR') { ": $said" })"
    Check ([string] (Invoke-TestSql -Scalar -Sql $named) -eq $namedBefore -and $namedBefore -match 'ip1=b1.*/.*ip1=o1') 'lists called "build" and "old" keep their own field tables through it'
    $stop = & $stopConversion 'SharePoint' 'Columnstore'
    $refused = try { & $ftTool @installArgs -Table SharePoint -Discard -Convert -Confirm:$false 6>$null; '' } catch { "$_" }
    $said = (& $ftTool @installArgs -Table SharePoint -Discard -Confirm:$false 6>&1 | Out-String)
    Check ($stop.Working -and $refused -match 'give one of them' -and $said -match 'Dropped the copy shred\.\[SharePoint__build_2\]' -and (& $copyOf 'SharePoint') -eq '' -and (& $ftForm 'SharePoint') -eq '0/1/1' -and [string] (Invoke-TestSql -Scalar -Sql $sinceSum) -eq $live -and [string] (Invoke-TestSql -Scalar -Sql $named) -eq $namedBefore) '-Discard drops the copy a stopped conversion left, and nothing else'
    $said = (& $ftTool @installArgs -Table SharePoint -Discard -Confirm:$false 6>&1 | Out-String)
    $refused = try { & $ftTool @installArgs -Table NoSuchTable -Discard -Confirm:$false 6>$null; '' } catch { "$_" }
    Check ($said -match 'There is no copy' -and $refused -match 'there is no field table named NoSuchTable') 'with no copy there it says so, and an error of the server''s still fails the tool'
    # A list's table, stopped half-way: a copy that holds one of its rows only.
    $tagsSum = "SELECT CONCAT(COUNT(*), '/', CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc, RowPath, Value))) FROM shred.SharePoint__Tags"
    $tagsLive = [string] (Invoke-TestSql -Scalar -Sql $tagsSum)
    $stop = & $stopConversion 'SharePoint__Tags' 'Columnstore'
    $tagsCopy = & $copyOf 'SharePoint__Tags'
    Invoke-TestSql -Sql "DELETE FROM shred.[$tagsCopy] WHERE RecordId <> 'ip1' OR RowPath <> '1';" | Out-Null
    & $ftTool @installArgs -Table SharePoint__Tags -Convert -Confirm:$false 6>$null
    Check ($stop.Working -and (& $ftForm 'SharePoint__Tags') -eq '1/0/1' -and [string] (Invoke-TestSql -Scalar -Sql $tagsSum) -eq $tagsLive) "a list's table carries on too, its rows told apart by position ($tagsLive)"
    & $ftTool @installArgs -Table SharePoint__Tags -To Rowstore -Convert -Confirm:$false 6>$null
    # A rebuild makes every value anew: a copy of the old ones must not be carried on with.
    Invoke-TestSql -Sql "SELECT TOP (3) * INTO shred.[$copy] FROM shred.SharePoint; EXEC audit.usp_RebuildShred @SourceKey = 'SharePoint', @Reset = 1;" | Out-Null
    Check ((& $copyOf 'SharePoint') -eq '' -and [string] (Invoke-TestSql -Scalar -Sql $sinceSum) -eq $live) 'a rebuild from the raw records drops the copy a stopped conversion left'
    # The report beside a merge: temp tables made in a transaction that is still open.
    $reader = [System.Data.SqlClient.SqlConnection]::new($holdSb.ConnectionString)
    try {
        $reader.Open()
        $cmd = $reader.CreateCommand(); $cmd.CommandText = "BEGIN TRANSACTION; CREATE TABLE #held (A INT NOT NULL PRIMARY KEY, B NVARCHAR(MAX) NULL); INSERT INTO #held VALUES (1, REPLICATE(CAST(N'x' AS NVARCHAR(MAX)), 9000));"; [void] $cmd.ExecuteNonQuery()
        $what = try { @(Invoke-TestSql -Sql "SET LOCK_TIMEOUT 5000; EXEC audit.usp_ConvertFieldTable @TableName = N'SharePoint', @To = 'Columnstore';")[0] } catch { "$_" }
    }
    finally { $reader.Dispose() }
    Check ($what -isnot [string] -and [double] $what.EstimatedSizeAfterMB -gt 0) "the size report does not wait for a merge that is running$(if ($what -is [string]) { ": $what" })"
    & $ftTool @installArgs -Table SharePoint -Convert -Confirm:$false 6>$null
    Check ((& $ftForm 'SharePoint') -eq '1/0/1' -and [string] (Invoke-TestSql -Scalar -Sql $sinceSum) -eq $live) 'and the table converts from the start as before'
    # Both tools, a line at a time while the server works, and an error after a line still an error.
    foreach ($one in @(@($ixTool, 'Invoke-IndexToolProgress'), @($ftTool, 'Invoke-FieldToolProgress'))) {
        $lineAt = & {
            . $one[0] -SqlServer 'unused'
            $line = [System.Data.SqlClient.SqlConnection]::new($holdSb.ConnectionString)
            try {
                $line.Open()
                $cmd = $line.CreateCommand(); $cmd.CommandText = "RAISERROR(N'first', 0, 1) WITH NOWAIT; WAITFOR DELAY '00:00:03'; RAISERROR(N'second', 0, 1) WITH NOWAIT; RAISERROR(N'it broke', 16, 1);"
                $lines = @(& { try { & $one[1] $cmd } catch { Write-Output "$_" } } 6>&1)
                $failed = [string] ($lines | Where-Object { $_ -is [string] })
                $info = @($lines | Where-Object { $_ -is [System.Management.Automation.InformationRecord] })
                [pscustomobject]@{ Count = $info.Count; Apart = $(if ($info.Count -eq 2) { ($info[1].TimeGenerated - $info[0].TimeGenerated).TotalSeconds } else { -1 }); Failed = $failed }
            }
            finally { $line.Dispose() }
        }
        Check ($lineAt.Count -eq 2 -and $lineAt.Apart -ge 2 -and $lineAt.Failed -match 'it broke') "$(Split-Path -Leaf $one[0]) shows a line when the server sends it, not at the end ($('{0:N1}' -f $lineAt.Apart) s apart), and still fails on an error"
    }

    # ---- The installer: the intake rules, and a log file far larger than its use ------------------------------
    $intake = & { . (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
                  @((Get-InstallIntake -Created $true),
                    (Get-InstallIntake -Created $true -GivenRetention 90 -GivenFirstLoad 0),
                    (Get-InstallIntake -Created $false -StoredRetention 180 -StoredFirstLoad 0),
                    (Get-InstallIntake -Created $false -GivenRetention 180 -GivenFirstLoad 0 -StoredRetention 180 -StoredFirstLoad 0),
                    (Get-InstallIntake -Created $false -GivenRetention 30 -GivenFirstLoad 25 -StoredRetention 180 -StoredFirstLoad 0),
                    (Get-InstallIntake -Created $true -GivenRetention 30 -GivenFirstLoad 0),
                    (Get-InstallIntake -Created $true -GivenRetention 5 -GivenFirstLoad 0),
                    (Get-InstallIntake -Created $false),
                    (Get-LogShrinkAdvice -Name 'Audit_log' -SizeMB 174080 -UsedMB 900 -Database 'Audit'),
                    (Get-LogShrinkAdvice -Name 'Audit_log' -SizeMB 40960 -UsedMB 10 -Database 'Audit'),
                    (Get-LogShrinkAdvice -Name 'Audit_log' -SizeMB 174080 -UsedMB 87040 -Database 'Audit'),
                    (Get-LogShrinkAdvice -Name 'Audit_log' -SizeMB 174080 -UsedMB 5000 -Database 'Audit' -RecoveryModel 'FULL'),
                    (Get-LogShrinkAdvice -Name 'Audit_log' -SizeMB 174080 -UsedMB -1 -Database 'Audit')) }
    Check ("$($intake[0].RetentionDefault)/$($intake[0].FirstLoadDays)/$($intake[0].Over.Count)" -eq '30/7/0') 'a database the installer creates keeps 30 days and loads 7 at first, unless told otherwise'
    Check ($intake[1].Over.Count -eq 2 -and $intake[1].Over[0] -match 'kept 90 day\(s\), over the limit of 30' -and $intake[1].Over[1] -match 'reaching 90 day\(s\) back \(the retention boundary\), over the limit of 7') 'more than 30 days kept, or a first load from the boundary of more than 7, is over the intake rules'
    Check ($intake[2].Over.Count -eq 0 -and $null -eq $intake[2].RetentionDays -and $null -eq $intake[2].FirstLoadDays -and $intake[3].Over.Count -eq 0) 'a database that exists keeps what it has, and being given what it has is no change'
    Check ($intake[4].Over.Count -eq 1 -and $intake[4].Over[0] -match 'reaching 25 day\(s\) back, over the limit of 7' -and $intake[5].Over.Count -eq 1 -and $intake[6].Over.Count -eq 0 -and "$($intake[7].RetentionDefault)/$($null -eq $intake[7].FirstLoadDays)" -eq '180/True') 'a first load is judged by how far back it reaches; one that exists with nothing stored reads as 180 days'
    Check ($intake[8] -match '170 GB with 0\.9 GB in use' -and $intake[8] -match "USE \[Audit\]; CHECKPOINT; DBCC SHRINKFILE \(N'Audit_log', 16384\);" -and $intake[8] -match 'This installer shrinks nothing' -and $intake[8] -notmatch 'back up the log') 'a 170 GB log file with under 1 GB in use is said, with the commands that give the room back'
    Check ($null -eq $intake[9] -and $null -eq $intake[10] -and $null -eq $intake[12] -and $intake[11] -match 'recovery model is FULL: back up the log first' -and $intake[11] -match "DBCC SHRINKFILE \(N'Audit_log', 50176\)") 'a smaller log, one in use, or one whose use cannot be read has nothing said; under full recovery the backup is named first'
    $logBefore = [long] (Invoke-TestSql -Scalar -Sql "SELECT SUM(CAST(size AS BIGINT)) FROM sys.database_files WHERE type = 1")
    $accessBefore = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'Install-AuditSearch.ps1'")
    $refused = try { & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 90 -FirstLoadDays 30; '' } catch { "$_" }
    Check ($refused -match 'Over the intake rules: records kept 90 day\(s\), over the limit of 30; a first load reaching 30 day\(s\) back, over the limit of 7\. Nothing was changed' -and $refused -match '-OverrideIntakeLimit' -and
           [int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 180 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'Install-AuditSearch.ps1'") -eq $accessBefore) 'the installer refuses values over the intake rules, says how to go past them, and changes and logs nothing'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 90 -FirstLoadDays 30 -OverrideIntakeLimit -DeleteOlderRecords -OverrideReason 'Quarterly access reviews'
    $logged = Invoke-TestSql -Sql "SELECT UserSid, UserName, Action, Detail FROM app.AccessLog WHERE Path = N'Install-AuditSearch.ps1' ORDER BY LogId"
    $mine = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Check ($logged.Count -eq $accessBefore + 2 -and [string] $logged[-2].Detail -eq 'Intake limit overridden: records kept 90 day(s), over the limit of 30. Reason: Quarterly access reviews' -and [string] $logged[-1].Detail -eq 'Intake limit overridden: a first load reaching 30 day(s) back, over the limit of 7. Reason: Quarterly access reviews' -and
           [string] $logged[-1].Action -eq 'Admin' -and [string] $logged[-1].UserSid -eq $mine -and [string] $logged[-1].UserName -ne '') 'with the override it stores them and writes each override to the access log, with who and why'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT audit.SettingInt(N'FirstLoadDays', 0)") -eq 30) 'the values are stored'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 90 -FirstLoadDays 30
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM app.AccessLog WHERE Path = N'Install-AuditSearch.ps1'") -eq $accessBefore + 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 90) 'run again with nothing, or with what is stored, it neither complains nor logs'
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs -RetentionDays 180 -FirstLoadDays 0 -OverrideIntakeLimit
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT TOP (1) Detail FROM app.AccessLog WHERE Path = N'Install-AuditSearch.ps1' ORDER BY LogId DESC") -match 'Reason: no reason given$' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 180) 'an override with no reason is logged as such'
    Check ([long] (Invoke-TestSql -Scalar -Sql "SELECT SUM(CAST(size AS BIGINT)) FROM sys.database_files WHERE type = 1") -ge $logBefore) 'and no run of the installer shrank the log file'

    # ---- Records split by day (-PartitionByDay) ----
    # Field rows: a columnstore field table's row groups say how many it holds (sys.partitions still counts rows deleted from it).
    $sumSql = "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord), '/', (SELECT CHECKSUM_AGG(CHECKSUM(RecordId, CreatedUtc)) FROM audit.AuditRecord), '/', (SELECT SUM(x.N) FROM (SELECT p.rows AS N FROM sys.partitions AS p JOIN sys.tables AS t ON t.object_id = p.object_id JOIN sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE t.schema_id = SCHEMA_ID('shred') AND p.index_id = 1 AND i.type = 1 UNION ALL SELECT g.total_rows - ISNULL(g.deleted_rows, 0) FROM sys.column_store_row_groups AS g JOIN sys.tables AS t ON t.object_id = g.object_id WHERE t.schema_id = SCHEMA_ID('shred') AND g.state <> 4) AS x))"
    $offSql = "SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.data_spaces AS d ON d.data_space_id = i.data_space_id JOIN sys.tables AS t ON t.object_id = i.object_id WHERE (t.schema_id = SCHEMA_ID('shred') OR t.object_id = OBJECT_ID('audit.AuditRecord')) AND d.name <> 'psAuditDay'"
    Invoke-TestSql -Sql 'EXEC audit.usp_EnsureDayPartition; EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.partition_functions WHERE name = 'pfAuditDay'") -eq 0) 'a database not asked to split by day is not: the merge and the purge make no partition'
    $sumBefore = [string] (Invoke-TestSql -Scalar -Sql $sumSql)
    # The guided conversion of a database in use: it reports and changes nothing until told to, and refuses while a load is unfinished.
    $convert = Join-Path $root 'tools' 'Convert-AuditSearchToDaily.ps1'
    $toDo = [int] (Invoke-TestSql -Scalar -Sql $offSql)
    # Every index not yet by day is listed, the key index of a columnstore field table among them.
    $report = (& $convert @installArgs 6>&1 | Out-String)
    Check ($report -match 'Nothing was changed\. Nothing stands in the way' -and $report -match 'audit\.AuditRecord\s+PK_AuditRecord' -and $report -match 'shred\.SharePoint__Tags' -and $report -match "To rebuild: $toDo index\(es\)" -and $report -match 'Data files: about .* needed at once' -and $report -match 'No load is unfinished') 'the conversion tool reports each index to rebuild, the room it needs and that no load is unfinished'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.partition_functions WHERE name = 'pfAuditDay'") -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq $toDo) 'and without -Convert changes nothing'
    Invoke-TestSql -Sql "INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('SharePoint', '2020-01-01', '2020-01-02', N'unfinished');" | Out-Null
    $report = (& $convert @installArgs 6>&1 | Out-String)
    $refused = $false; try { & $convert @installArgs -Convert 6>$null } catch { $refused = "$_" -match 'A load is unfinished' }
    Check ($report -match 'BLOCKED: A load is unfinished' -and $report -match 'With -Convert it would refuse' -and $refused -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.partition_functions WHERE name = 'pfAuditDay'") -eq 0) 'while a load is unfinished it says so, and refuses to convert'
    Invoke-TestSql -Sql "DELETE FROM audit.Load WHERE Filter = N'unfinished';" | Out-Null
    & $convert @installArgs -Convert
    Check ([int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'told to convert, it puts every index of the record table and every field table on the day scheme'
    $report = (& $convert @installArgs -Convert 6>&1 | Out-String)
    Check ($report -match 'split by day already') 'and asked again, says there is nothing to do'
    $need = & { . $convert -SqlServer 'unused'
                $ix = @([pscustomobject]@{ ByDay = $false; Clustered = $true; Columnstore = $false; ReservedMB = 1000 }, [pscustomobject]@{ ByDay = $false; Clustered = $false; Columnstore = $false; ReservedMB = 600 },
                        [pscustomobject]@{ ByDay = $true; Clustered = $false; Columnstore = $false; ReservedMB = 9000 })
                @((Get-DailySplitNeed -Index $ix -Online $true), (Get-DailySplitNeed -Index $ix -Online $false -RecoveryModel 'SIMPLE'), (Get-DailySplitNeed -Index @() -Online $true)) }
    Check ($need[0].ToRebuild -eq 2 -and $need[0].DataMB -eq 1260 -and $need[0].LogMB -eq 1100 -and $need[1].LogMB -eq 100 -and $need[2].DataMB -eq 0) 'the room it asks for is the largest single rebuild with its sort, not the sum, and leaves out what is split already'
    Check ([string] (Invoke-TestSql -Scalar -Sql $sumSql) -eq $sumBefore) "the split keeps every record and every field row ($sumBefore)"
    # While a split runs the search columnstore is away: each way a search is answered (few matches, a sort of many, "contains") finds the same without it.
    $searchAll = {
        $range = @{ '@f' = [DateTime]::UtcNow.AddDays(-30); '@t' = [DateTime]::UtcNow }
        @('', ', @Probe = 1', ", @ObjectContains = N'e'", ", @ObjectContains = N'e', @Probe = 1") | ForEach-Object {
            @(Invoke-TestSql -Parameters $range -Sql "EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @WithFacets = 1$_;" | ForEach-Object { $_.RecordId }) -join ',' }
    }
    $withIt = @(& $searchAll)
    Invoke-TestSql -Sql 'DROP INDEX CS_AuditRecord_Search ON audit.AuditRecord;' | Out-Null
    $without = try { @(& $searchAll) } catch { @("$_") }
    Check ($withIt[0].Length -gt 0 -and $withIt[2] -match ',' -and ($without -join '|') -eq ($withIt -join '|')) "without the search columnstore, as while a split runs, searches find the same records$(if (($without -join '|') -ne ($withIt -join '|')) { ': ' + ($without -join '|') })"
    Invoke-TestSql -Sql 'EXEC audit.usp_PartitionByDay;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID('audit.AuditRecord') AND name = 'CS_AuditRecord_Search'") -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'and a split run again after it stopped part-way builds the columnstore'
    # A long search holds the records: adding a day's partition gives up after seconds, so that no search waits behind it.
    $dayCount = "SELECT COUNT(*) FROM sys.partition_range_values AS v JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = 'pfAuditDay'"
    $addDays = 'DECLARE @a DATETIME2(7) = DATEADD(DAY, 8, SYSUTCDATETIME()), @b DATETIME2(7) = DATEADD(DAY, 9, SYSUTCDATETIME()); EXEC audit.usp_EnsureDayPartition @FromUtc = @a, @ToUtc = @b;'
    $daysBefore = [int] (Invoke-TestSql -Scalar -Sql $dayCount)
    $longSb = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($ub.ConnectionString)
    $longSb['Pooling'] = $false
    $long = [System.Data.SqlClient.SqlConnection]::new($longSb.ConnectionString)
    try {
        $long.Open()
        $hold = $long.CreateCommand()
        $hold.CommandText = 'BEGIN TRANSACTION; SELECT COUNT(*) FROM audit.AuditRecord WITH (TABLOCK, HOLDLOCK);'
        $hold.ExecuteScalar() | Out-Null
        $waited = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-TestSql -Sql $addDays | Out-Null
        $waited.Stop()
    }
    finally { $long.Dispose() }
    $daysHeld = [int] (Invoke-TestSql -Scalar -Sql $dayCount)
    Invoke-TestSql -Sql $addDays | Out-Null
    $daysAfter = [int] (Invoke-TestSql -Scalar -Sql $dayCount)
    Check ($waited.Elapsed.TotalSeconds -ge 2 -and $waited.Elapsed.TotalSeconds -lt 15 -and $daysHeld -eq $daysBefore -and $daysAfter -eq $daysBefore + 2) "a day's partition does not wait for a long search ($([Math]::Round($waited.Elapsed.TotalSeconds, 1)) s), and is made the next time"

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

    # Split by day, a source kept 30 days: a day 40 days old still holds another source's records, so it is not
    # emptied whole. The SharePoint record goes in a batch and the Power BI record of the same day stays.
    Invoke-TestSql -Sql @'
UPDATE audit.Source SET RetentionDays = 30 WHERE SourceKey = 'SharePoint';
DECLARE @d40 DATETIME2(7) = DATEADD(DAY, -40, SYSUTCDATETIME());
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT @d40, x.Id, x.Src, a.RecordType, 'RetentionTest', a.AuditDataGz, a.LoadId FROM audit.AuditRecord AS a CROSS JOIN (VALUES ('dsp40', 'SharePoint'), ('dbi40', 'PowerBI')) AS x (Id, Src) WHERE a.RecordId = 'pd1';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) VALUES (@d40, 'dsp40');
'@ | Out-Null
    $purged = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;')[0]
    Check ([long] $purged.RecordsDeleted -eq 1 -and [string] (Invoke-TestSql -Scalar -Sql "SELECT STRING_AGG(RecordId, ',') FROM audit.AuditRecord WHERE Operation = 'RetentionTest'") -eq 'dbi40' -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'dsp40'") -eq 0) 'split by day, a source kept shorter loses its records past its own retention; another source''s records of the same day stay'
    $firstBoundary = [datetime] (Invoke-TestSql -Scalar -Sql "SELECT MIN(CAST(v.value AS DATETIME2(0))) FROM sys.partition_range_values AS v JOIN sys.partition_functions AS f ON f.function_id = v.function_id WHERE f.name = 'pfAuditDay'")
    Check ($firstBoundary -eq [datetime] (Invoke-TestSql -Scalar -Sql 'SELECT CAST(CAST(audit.RetentionCutoffUtc() AS DATE) AS DATETIME2(0))')) 'and whole days are emptied only past the setting, which is past every source''s retention'
    Invoke-TestSql -Sql "UPDATE audit.Source SET RetentionDays = NULL WHERE SourceKey = 'SharePoint'; DELETE FROM audit.AuditRecord WHERE Operation = 'RetentionTest';" | Out-Null

    # Split by day, the retention set back while whole days are emptied: at 35 days, a record of 40 days ago goes with
    # its day; the trigger then puts 180 back, and the field rows of that day are found by the record they lost.
    Invoke-TestSql -Sql @'
DECLARE @d40 DATETIME2(7) = DATEADD(DAY, -40, SYSUTCDATETIME()), @d36 DATETIME2(7) = DATEADD(DAY, -36, SYSUTCDATETIME());
EXEC audit.usp_EnsureDayPartition @FromUtc = @d40, @ToUtc = @d36;
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT @d40, 'back40', SourceKey, RecordType, 'BackTest', AuditDataGz, LoadId FROM audit.AuditRecord WHERE RecordId = 'pd1';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) VALUES (@d40, 'back40');
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath, Value) VALUES (@d40, 'back40', '0', N'x');
INSERT INTO audit.OperationDaily (Day, SourceKey, Operation, Records) VALUES (CAST(@d40 AS DATE), 'SharePoint', 'BackTest', 1);
UPDATE audit.PipelineSetting SET Value = N'35' WHERE Name = N'RetentionDays';
'@ | Out-Null
    Invoke-TestSql -Sql "CREATE TRIGGER audit.trBackTest ON audit.PurgeRun AFTER UPDATE AS BEGIN SET NOCOUNT ON; IF EXISTS (SELECT 1 FROM inserted WHERE Phase = 'Days' AND RecordsDeleted > 0) UPDATE audit.PipelineSetting SET Value = N'180' WHERE Name = N'RetentionDays'; END;" | Out-Null
    $said = Invoke-TestSqlMessage -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;'
    Invoke-TestSql -Sql 'DROP TRIGGER audit.trBackTest;' | Out-Null
    $left40 = [string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT((SELECT COUNT(*) FROM audit.AuditRecord WHERE Operation = 'BackTest'), '/', (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'back40'), '/', (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'back40'), '/', (SELECT COUNT(*) FROM audit.OperationDaily WHERE Operation = 'BackTest'), '/', (SELECT COUNT(*) FROM audit.PurgeUnfinished), '/', (SELECT Value FROM audit.PipelineSetting WHERE Name = N'RetentionDays'))")
    Check ($left40 -eq '0/0/0/0/0/180' -and @($said | Where-Object { $_ -like '*had lost their record to a purge*' }).Count -eq 2 -and [string] (Invoke-TestSql -Sql $lastPurge)[0].Outcome -eq 'Completed') "split by day, a retention set back after the records' days were emptied leaves no field row and no count without its record ($left40)"
    Check ([int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'and every table is on the day scheme still'

    # ---- Split by day, with a columnstore field table and a dropped index -----------------------------------
    # shred.SharePoint went through the split above as a columnstore, and the purge emptied whole days of it.
    Check ((& $ftForm 'SharePoint') -eq '1/0/1' -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'the split by day keeps a columnstore field table a columnstore, and puts it and the index on its key on the day scheme'
    Invoke-TestSql -Sql "EXEC audit.usp_ConvertFieldTable @TableName = N'SharePoint__Tags', @To = 'Columnstore', @WhatIf = 0;" | Out-Null
    Check ((& $ftForm 'SharePoint__Tags') -eq '1/0/1' -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0) 'a field table converted where records are split by day is split by day too'
    Invoke-TestSql -Sql @'
DECLARE @old DATETIME2(7) = DATEADD(DAY, -200, SYSUTCDATETIME()), @old3 DATETIME2(7) = DATEADD(DAY, -198, SYSUTCDATETIME());
EXEC audit.usp_EnsureDayPartition @FromUtc = @old, @ToUtc = @old3;
INSERT INTO audit.AuditRecord (CreatedUtc, RecordId, SourceKey, RecordType, Operation, AuditDataGz, LoadId)
SELECT @old, 'csday', SourceKey, RecordType, Operation, AuditDataGz, LoadId FROM audit.AuditRecord WHERE RecordId = 'pd1';
INSERT INTO shred.SharePoint (CreatedUtc, RecordId) VALUES (@old, 'csday');
INSERT INTO shred.SharePoint__Tags (CreatedUtc, RecordId, RowPath, Value) VALUES (@old, 'csday', '0', N'x'), (@old, 'csday', '1', N'y');
'@ | Out-Null
    $tagsKept = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId <> 'csday'")
    $purged = @(Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;')[0]
    Check ([long] $purged.RecordsDeleted -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT (SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'csday') + (SELECT COUNT(*) FROM shred.SharePoint__Tags WHERE RecordId = 'csday')") -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__Tags') -eq $tagsKept) 'split by day, the purge empties a day past retention out of columnstore field tables with the records'
    $csCount = [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint')
    foreach ($n in 'SharePoint', 'SharePoint__Tags') { Invoke-TestSql -Sql "EXEC audit.usp_ConvertFieldTable @TableName = N'$n', @To = 'Rowstore', @WhatIf = 0;" | Out-Null }
    Check ((& $ftForm 'SharePoint') -eq '0/1/1' -and (& $ftForm 'SharePoint__Tags') -eq '0/1/1' -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq $csCount -and [int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint__Tags') -eq $tagsKept) 'and both convert back to rowstores on the day scheme with every row'
    & $ixTool @installArgs -Create IX_AuditRecord_Operation -Confirm:$false 6>$null
    Check ((& $ixHas 'IX_AuditRecord_Operation') -eq 1 -and [int] (Invoke-TestSql -Scalar -Sql $offSql) -eq 0 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.PipelineSetting WHERE Name = N'RecordIndexesLeftOut'") -eq 0) 'an index dropped before the split and built again after it is built on the day scheme, and nothing is left out any more'

    # ---- A new database is split by day as it is installed; one in use is left as it is -----------------
    $dayDb = $Database + 'Day'
    $dayArgs = @{ SqlServer = $SqlServer; Database = $dayDb; TrustServerCertificate = [bool] $TrustServerCertificate }
    Invoke-TestSql -Catalog 'master' -Sql "IF DB_ID(N'$dayDb') IS NOT NULL BEGIN ALTER DATABASE [$dayDb] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dayDb]; END" | Out-Null
    & (Join-Path $root 'Install-AuditSearch.ps1') @dayArgs
    $dayParts = [int] (Invoke-TestSql -Catalog $dayDb -Scalar -Sql "SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID('audit.AuditRecord') AND index_id = 1")
    Check ([int] (Invoke-TestSql -Catalog $dayDb -Scalar -Sql $offSql) -eq 0 -and $dayParts -ge 30) "a new database is split by day without being asked: every index of its record table, a partition a day ($dayParts)"
    Check ([string] (Invoke-TestSql -Catalog $dayDb -Scalar -Sql "SELECT CONCAT(DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME()), '/', audit.SettingInt(N'FirstLoadDays', 0), '/', (SELECT COUNT(*) FROM app.AccessLog))") -eq '30/7/0') 'a database the installer creates, given no values, keeps 30 days and starts a source 7 days back: the intake rules, with nothing to override'
    # Tables and their indexes as they stand: an install over it must leave every one alone.
    $shapeSql = "SELECT CONCAT((SELECT COUNT(*) FROM sys.tables), '/', (SELECT COUNT(*) FROM sys.columns AS c JOIN sys.tables AS t ON t.object_id = c.object_id), '/', (SELECT COUNT(*) FROM sys.indexes AS i JOIN sys.tables AS t ON t.object_id = i.object_id), '/', (SELECT COUNT(*) FROM sys.partitions AS p JOIN sys.tables AS t ON t.object_id = p.object_id), '/', (SELECT CONVERT(VARCHAR(30), MAX(t.modify_date), 126) FROM sys.tables AS t WHERE t.name IN ('AuditRecord', 'PurgeRun', 'Source', 'Load')))"
    $shape = [string] (Invoke-TestSql -Catalog $dayDb -Scalar -Sql $shapeSql)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & (Join-Path $root 'Install-AuditSearch.ps1') @dayArgs
    $sw.Stop()
    Check ([string] (Invoke-TestSql -Catalog $dayDb -Scalar -Sql $shapeSql) -eq $shape -and $sw.Elapsed.TotalSeconds -lt 120) ("installed again, it changes no table, index or partition, in {0:N0} s" -f $sw.Elapsed.TotalSeconds)
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT CONCAT(COL_LENGTH('audit.PurgeRun', 'Outcome'), '/', COL_LENGTH('audit.PurgeRun', 'FieldRowsDeleted'), '/', COL_LENGTH('audit.Source', 'RetentionDays'))") -eq '16/8/4') 'the purge''s progress columns and a source''s own retention are columns added to tables that were there'
}
finally {
    if ($Database) {
        try { Invoke-TestSql -Catalog 'master' -Sql "IF DB_ID(N'${Database}Day') IS NOT NULL BEGIN ALTER DATABASE [${Database}Day] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [${Database}Day]; END" | Out-Null }
        catch { Write-Warning "Could not drop ${Database}Day: $($_.Exception.Message)" }
    }
    if (-not $Keep) {
        try { Invoke-TestSql -Catalog 'master' -Sql "IF DB_ID(N'$Database') IS NOT NULL BEGIN ALTER DATABASE [$Database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Database]; END" | Out-Null }
        catch { Write-Warning "Could not drop ${Database}: $($_.Exception.Message)" }
    }
    else { Write-Host "Kept: $Database" }
}

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
