#Requires -Version 7.2
<#
.SYNOPSIS
    A first load of a source whose records are large, merged on several cores, against a real SQL Server.

.DESCRIPTION
    The merge once stopped itself ("deadlocked on lock | communication buffer resources") on loads of large
    records: a table it made inside its transaction and then filled on several cores at once. Small records
    never showed it, so the other tests could not. This one stages records that are large (each compresses to
    more than a page, with a list of 150 long items and ten short lists), looks through them for fields as
    the loader does during a download, merges half in a round and the rest in the load's own merge, and checks
    that both end without an error, on several cores, with every record and every list row there.

    Give it a throwaway database: it adds a source and records. It refuses a database that holds records.
    It takes a few minutes. Where a query gets one core (a limit, or SQL Server Express) the records are still
    checked, but the deadlock cannot be shown, and the test says so.

    -ProcedureFile: SQL files run after the install, to try another build's procedures against the same records.
    -ShowShape: also runs the bare statement both ways (the table made inside the transaction, then before it)
    and prints what SQL Server did with each. It is printed, not checked: it describes SQL Server, not this code.

.EXAMPLE
    ./tests/Test-MergeLargeRecords.ps1 -SqlServer localhost -Database AuditSearchTest -TrustServerCertificate
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlServer,
    [Parameter(Mandatory)] [string] $Database,
    [switch] $TrustServerCertificate,
    [ValidateRange(1000, 1000000)] [int] $Records = 8000,
    [string[]] $ProcedureFile = @(),
    [switch] $ShowShape
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $root 'Install-AuditSearch.ps1'
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

function Invoke-TestSql {
    param([Parameter(Mandatory)][string] $Sql, [switch] $Scalar, [int] $Timeout = 1800)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $SqlServer; $b['Initial Catalog'] = $Database; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = [bool] $TrustServerCertificate; $b['Pooling'] = $false
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try {
        $c.Open()
        $cmd = $c.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = $Timeout
        if ($Scalar) { $v = $cmd.ExecuteScalar(); if ($v -is [DBNull]) { return $null } else { return $v } }
        [void] $cmd.ExecuteNonQuery()
    }
    finally { $c.Dispose() }
}
function Invoke-Try {
    <# Runs the SQL: '' when it ended well, the error's text when it did not. #>
    param([Parameter(Mandatory)][string] $Sql)
    try { Invoke-TestSql -Sql $Sql; return '' } catch { return [string] $_.Exception.Message }
}

$common = @{ SqlServer = $SqlServer; Database = $Database }
if ($TrustServerCertificate) { $common['TrustServerCertificate'] = $true }
& $installer @common 6>$null | Out-Null
foreach ($file in $ProcedureFile) {
    foreach ($batch in ([System.IO.File]::ReadAllText($file) -split '(?m)^\s*GO\s*$')) { if ($batch.Trim()) { Invoke-TestSql -Sql $batch } }
}
if ([long] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT_BIG(*) FROM audit.AuditRecord') -gt 0) { throw "$Database holds audit records: this test adds a source and records. Give it a throwaway database." }
if ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.Load WHERE MergedUtc IS NULL') -gt 0) { throw "$Database has a load waiting: give this test a throwaway database." }

# How many cores a query may use here: one on Express, else the database's own setting, else the server's, else every core.
$cores = [int] (Invoke-TestSql -Scalar -Sql @'
SELECT CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS INT) = 4 THEN 1 WHEN d.v > 0 THEN d.v WHEN s.v > 0 THEN s.v ELSE i.cpu_count END
FROM (SELECT CAST(value AS INT) AS v FROM sys.database_scoped_configurations WHERE name = N'MAXDOP') AS d
CROSS JOIN (SELECT CAST(value_in_use AS INT) AS v FROM sys.configurations WHERE name = N'max degree of parallelism') AS s
CROSS JOIN sys.dm_os_sys_info AS i;
'@)
if ($cores -lt 2) {
    Write-Host "NOTE: a query in $Database may use one core only, so the deadlock cannot be shown here. The records are checked all the same."
}

# ---- The records -----------------------------------------------------------------------------------------
# 500 different records, each used $Records / 500 times under its own RecordId. The long list's values are
# random, so a record still fills more than a page once compressed and is stored off its row.
Invoke-TestSql -Sql @'
IF NOT EXISTS (SELECT 1 FROM audit.Source WHERE SourceKey = 'LargeTest')
    INSERT INTO audit.Source (SourceKey, DisplayName, Services, RequiredService, SortOrder, Enabled, ExcludePersonalSites, Note)
    VALUES ('LargeTest', N'Large test', N'LargeSvc', 'LargeSvc', 910, 1, 0, N'test');
DROP TABLE IF EXISTS dbo.LargeTestRecord;
CREATE TABLE dbo.LargeTestRecord (k INT NOT NULL PRIMARY KEY, Gz VARBINARY(MAX) NOT NULL);
INSERT INTO dbo.LargeTestRecord (k, Gz)
SELECT n.k, COMPRESS(CONCAT(CAST(N'{"Workload":"LargeSvc","UserId":"user' AS NVARCHAR(MAX)), n.k % 50, N'@contoso.com","Field', n.k % 30, N'":"v', n.k,
       N'","Members":[', big.j, N'],"L1":["a","b"],"L2":[{"x":1}],"L3":[1,2,3],"L4":[{"y":"', n.k, N'"}],"L5":["q"],"L6":[{"z":2}],"L7":[7],"L8":["h"],"L9":[{"w":"', n.k * 3, N'"}],"L10":["end"]}'))
FROM (SELECT TOP (500) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) - 1 AS k FROM sys.all_columns) AS n
CROSS APPLY (SELECT STRING_AGG(CAST(m.o AS NVARCHAR(MAX)), N',') AS j
             FROM (SELECT TOP (150 + n.k % 20) CONCAT(N'{"Name":"member', ROW_NUMBER() OVER (ORDER BY (SELECT 1)), N'","Value":"', NEWID(), NEWID(), NEWID(), NEWID(), N'"}') AS o
                   FROM sys.all_columns) AS m) AS big;
'@
$smallest = [int] (Invoke-TestSql -Scalar -Sql 'SELECT MIN(DATALENGTH(Gz)) FROM dbo.LargeTestRecord')
Check ($smallest -gt 8000) "every test record is large: the smallest is $smallest bytes compressed, more than a page"

Invoke-TestSql -Sql @"
TRUNCATE TABLE audit.LoadStage;
DELETE FROM audit.LoadWindow;
DECLARE @s DATETIME2(0) = DATEADD(DAY, -3, CAST(CAST(SYSUTCDATETIME() AS DATE) AS DATETIME2(0)));
INSERT INTO audit.Load (SourceKey, RangeStartUtc, RangeEndUtc, Filter) VALUES ('LargeTest', @s, DATEADD(DAY, 2, @s), N'test');
INSERT INTO audit.LoadWindow (StartUtc, EndUtc, Status, Attempts, Submissions, SubmittedUtc, CompletedUtc, RowsLoaded)
SELECT DATEADD(HOUR, 6 * w, @s), DATEADD(HOUR, 6 * w + 6, @s), 'Loaded', 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME(), 0 FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7)) AS x (w);
DECLARE @w0 BIGINT = (SELECT MIN(WindowId) FROM audit.LoadWindow);
WITH n AS (SELECT TOP ($Records) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) - 1 AS i FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b)
INSERT INTO audit.LoadStage (WindowId, Attempt, RecordId, CreatedDateTime, RecordType, Operation, UserType, UserId, Service, ObjectId, AuditDataGz)
SELECT @w0 + n.i % 8, 1, CONCAT('large-', n.i), DATEADD(MILLISECOND, (CAST(n.i AS BIGINT) * 37) % 172800000, CAST(@s AS DATETIME2(7))),
       'LargeRecord', CASE WHEN n.i % 10 < 8 THEN 'ItemOpened' ELSE 'ItemChanged' END, 'Regular', CONCAT(N'user', n.i % 50, N'@contoso.com'),
       'LargeSvc', CONCAT(N'https://contoso.example/items/', n.i), g.Gz
FROM n
JOIN dbo.LargeTestRecord AS g ON g.k = n.i % 500;
UPDATE w SET RowsLoaded = (SELECT COUNT_BIG(*) FROM audit.LoadStage AS s WHERE s.WindowId = w.WindowId AND s.Attempt = w.Attempts) FROM audit.LoadWindow AS w;
"@

# ---- Optional: the bare statement, both ways -------------------------------------------------------------
if ($ShowShape) {
    $shape = @'
SET DEADLOCK_PRIORITY HIGH;
{0}
BEGIN TRANSACTION;
{1}
INSERT INTO #large WITH (TABLOCK) (RecordId, CreatedDateTime, AuditDataGz)
SELECT s.RecordId, s.CreatedDateTime, s.AuditDataGz
FROM audit.LoadStage AS s
OUTER APPLY audit.fnShredAuditRecord(s.AuditDataGz) AS x
OPTION (USE HINT('ENABLE_PARALLEL_PLAN_PREFERENCE'));
ROLLBACK;
'@
    $make = 'CREATE TABLE #large (RecordId VARCHAR(64) NOT NULL, CreatedDateTime DATETIME2(7) NOT NULL, AuditDataGz VARBINARY(MAX) NULL);'
    $inside = Invoke-Try -Sql ($shape -f '', $make)
    $before = Invoke-Try -Sql ($shape -f $make, '')
    Write-Host ('Shape, the table made inside the transaction: {0}' -f $(if ($inside) { $inside } else { 'ended without an error' }))
    Write-Host ('Shape, the table made before the transaction: {0}' -f $(if ($before) { $before } else { 'ended without an error' }))
}

# ---- 1. During the download: each window looked through for fields, then a round of about half ------------
$watch = [System.Diagnostics.Stopwatch]::StartNew()
$scan = Invoke-Try -Sql @'
DECLARE @w BIGINT, @load INT = (SELECT MAX(LoadId) FROM audit.Load);
DECLARE c CURSOR LOCAL STATIC FOR SELECT WindowId FROM audit.LoadWindow ORDER BY WindowId;
OPEN c; FETCH NEXT FROM c INTO @w;
WHILE @@FETCH_STATUS = 0 BEGIN EXEC audit.usp_DiscoverShredField @SourceKey = 'LargeTest', @LoadId = @load, @WindowId = @w; FETCH NEXT FROM c INTO @w; END;
'@
Check ($scan -eq '') "the staged records were looked through for fields ($([int] $watch.Elapsed.TotalSeconds) s)$(if ($scan) { ": $scan" })"
$lists = [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ShredTable WHERE SourceKey = 'LargeTest' AND ListPath <> N'' AND Status = 'Table'")
Check ($lists -eq 11) "the source is new: its 11 lists were made tables by this load ($lists)"

$watch.Restart()
$whole = [System.Diagnostics.Stopwatch]::StartNew()
$half = [int] ($Records / 2)
$round = Invoke-Try -Sql "EXEC audit.usp_MergeAuditSearchLoad @Partial = 1, @MaxRoundRows = $half;"
$afterRound = [long] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT_BIG(*) FROM audit.AuditRecord')
Check ($round -eq '' -and $afterRound -ge $half -and $afterRound -lt $Records) "a round during the download merged about half ($afterRound of $Records) without an error ($([int] $watch.Elapsed.TotalSeconds) s)$(if ($round) { ": $round" })"

# ---- 2. The load's own merge ---------------------------------------------------------------------------
$watch.Restart()
Invoke-TestSql -Sql 'UPDATE audit.Load SET DownloadedUtc = SYSUTCDATETIME() WHERE MergedUtc IS NULL;'
$merge = Invoke-Try -Sql 'EXEC audit.usp_MergeAuditSearchLoad;'
Check ($merge -eq '') "the load's own merge ended without an error ($([int] $watch.Elapsed.TotalSeconds) s)$(if ($merge) { ": $merge" })"

$held = [string] (Invoke-TestSql -Scalar -Sql @'
SELECT CONCAT((SELECT COUNT_BIG(*) FROM audit.AuditRecord WHERE SourceKey = 'LargeTest'), '/',
              (SELECT COUNT_BIG(*) FROM shred.LargeTest), '/',
              (SELECT COUNT_BIG(*) FROM shred.LargeTest__L3), '/',
              (SELECT COUNT_BIG(*) FROM shred.LargeTest__Members), '/',
              (SELECT COUNT(*) FROM audit.Load WHERE MergedUtc IS NULL));
'@)
$members = [long] (Invoke-TestSql -Scalar -Sql "SELECT SUM(CAST(150 + (n.i % 500) % 20 AS BIGINT)) FROM (SELECT TOP ($Records) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) - 1 AS i FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS n")
Check ($held -eq "$Records/$Records/$($Records * 3)/$members/0") "every record is held once, with its field row and every row of its lists ($held)"

# ---- 3. That it was shown: the statements ran on several cores -----------------------------------------
# From the plan cache, for statements run since this test's first merge. Another session, or a server short of
# memory, can empty the cache or drop one of the two: when it does not have both, the test says so.
$dop = [string] (Invoke-TestSql -Scalar -Sql (@'
DECLARE @seconds INT = {0};
SELECT CONCAT(ISNULL(MAX(CASE WHEN t.text LIKE N'%INSERT INTO #cand WITH (TABLOCK)%' THEN qs.last_dop END), 0), '/',
              ISNULL(MAX(CASE WHEN t.text LIKE N'%INSERT INTO #top%' THEN qs.last_dop END), 0))
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
WHERE qs.last_execution_time >= DATEADD(SECOND, -@seconds, SYSDATETIME())
  AND (SUBSTRING(t.text, qs.statement_start_offset / 2 + 1, 60) LIKE N'INSERT INTO #cand WITH (TABLOCK)%' OR SUBSTRING(t.text, qs.statement_start_offset / 2 + 1, 60) LIKE N'INSERT INTO #top%');
'@ -f ([int] $whole.Elapsed.TotalSeconds + 5)))
$candDop, $topDop = $dop -split '/' | ForEach-Object { [int] $_ }
if ($cores -lt 2) { Write-Host 'NOT SHOWN: queries here use one core, on which the deadlock cannot happen.' }
elseif ($candDop -eq 0 -or $topDop -eq 0) { Write-Host "NOT SHOWN: the plan cache no longer holds both of the merge's statements, so the cores they used are not known (reading the records: $candDop; reading their lists: $topDop; 0 is not known)." }
else { Check ($candDop -gt 1 -and $topDop -gt 1) "the two statements that fill a table on several cores did so (reading the records: $candDop core(s); reading their lists: $topDop)" }

if ($failed -gt 0) { Write-Host "$failed check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
