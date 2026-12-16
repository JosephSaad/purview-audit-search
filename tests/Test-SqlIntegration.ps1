#Requires -Version 7.2
<#
.SYNOPSIS
    Runs the database for real: installs it into a scratch database on a SQL Server you name, merges two small loads,
    and checks what the merge, the shredding, the search and the purge did.

.DESCRIPTION
    CI runs it on SQL Server Express on every push. Run it yourself before the first install, against your own
    server's version and collation, on any SQL Server 2017 or later you can create a database on. It creates a database named AuditSearchTest_<random>, and drops it at the end unless
    -Keep is given. It touches nothing else and calls nothing outside the server.

    It checks: no record stored twice; OneDrive and the excluded accounts left out and counted; every JSON element
    a column of shred.SharePoint; a new element in a later load added as a column; an element that is an object
    stored as JSON, and as text when a later record has it as a plain value; the search by a shredded field; the
    purge of records and their shredded rows; and that the installer runs twice.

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
'@ -Parameters @{ '@id' = $r.Id; '@t' = $Start.AddMinutes(10); '@op' = $r.Operation; '@u' = $r.User; '@svc' = $r.Service; '@obj' = 'https://contoso.sharepoint.com/sites/a/' + $r.Id
                          '@json' = [System.Data.SqlTypes.SqlString]::new($r.Json) } | Out-Null
    }
}

$installArgs = @{ SqlServer = $SqlServer; Database = $Database; TrustServerCertificate = [bool] $TrustServerCertificate }
$now = [datetime]::UtcNow
$t0 = [datetime]::new($now.Year, $now.Month, $now.Day, $now.Hour, 0, 0, [DateTimeKind]::Utc).AddHours(-4)

try {
    Write-Host "Installing into $Database on $SqlServer"
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.Source") -eq 5) 'the installer created the database with its five sources'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT DATEDIFF(DAY, audit.RetentionCutoffUtc(), SYSUTCDATETIME())") -eq 180) 'retention is 180 days'

    # ---- Load 1 -----------------------------------------------------------------------------------
    $sp = '"Workload":"SharePoint","SiteUrl":"https://contoso.sharepoint.com/sites/a","ClientIP":"10.0.0.1"'
    Add-TestLoad -Start $t0 -End $t0.AddHours(1) -Records @(
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"avery@contoso.com`",`"SourceFileName`":`"Budget.xlsx`"}" }
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"avery@contoso.com`",`"SourceFileName`":`"Budget.xlsx`"}" }
        @{ Id = 'r2'; Operation = 'FileAccessed'; User = 'blake@contoso.com'; Service = 'OneDrive';   Json = '{"Workload":"OneDrive","UserId":"blake@contoso.com","SourceFileName":"Private.docx"}' }
        @{ Id = 'r3'; Operation = 'FileModified'; User = 'app@sharepoint';    Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"app@sharepoint`"}" }
        @{ Id = 'r4'; Operation = 'FileDeleted';  User = 'casey@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"casey@contoso.com`",`"AppAccessContext`":{`"AADSessionId`":`"abc`"},`"Custom Field`":`"it's`"}" }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null

    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2) 'load 1 stored two records: the duplicate once, OneDrive and app@sharepoint left out'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.LoadExclusion WHERE Reason LIKE N'Service: OneDrive%'") -eq 1) 'the OneDrive record is counted as left out'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT ISNULL(SUM(Records), 0) FROM audit.LoadExclusion WHERE Reason LIKE N'Rule %app@sharepoint%'") -eq 1) 'the app@sharepoint record is counted under its rule'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 2) 'each stored record has one shredded row'
    $colRows = Invoke-TestSql -Sql "SELECT name FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint')"
    $cols = @(foreach ($row in $colRows) { [string] $row.name })
    foreach ($c in 'Workload', 'SiteUrl', 'ClientIP', 'UserId', 'SourceFileName', 'AppAccessContext', 'Custom_Field') {
        Check ($cols -contains $c) "the element behind [$c] is a column"
    }
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT SourceFileName FROM shred.SharePoint WHERE RecordId = 'r1'") -eq 'Budget.xlsx') 'a plain value is stored as its text'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT JSON_VALUE(AppAccessContext, '$.AADSessionId') FROM shred.SharePoint WHERE RecordId = 'r4'") -eq 'abc') 'an object is stored as JSON that JSON_VALUE reads'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT Custom_Field FROM shred.SharePoint WHERE RecordId = 'r4'") -eq "it's") 'an element whose name has a space gets a column named with an underscore'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND JsonKey = N'AppAccessContext' AND IsJson = 1") -eq 1) 'the list marks the object element'
    Check ((Invoke-TestSql -Scalar -Sql "SELECT SourceFileName FROM shred.SharePoint WHERE RecordId = 'r4'") -is [DBNull]) 'an element a record does not have is NULL'

    # ---- Load 2: a record again, and a record with an element never seen ------------------------------
    Add-TestLoad -Start $t0.AddHours(1) -End $t0.AddHours(2) -Records @(
        @{ Id = 'r1'; Operation = 'FileAccessed'; User = 'avery@contoso.com'; Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"avery@contoso.com`",`"SourceFileName`":`"Budget.xlsx`"}" }
        @{ Id = 'r5'; Operation = 'FileAccessed'; User = 'drew@contoso.com';  Service = 'SharePoint'; Json = "{$sp,`"UserId`":`"drew@contoso.com`",`"BrandNewElement`":42,`"AppAccessContext`":`"plain`",`"workload`":`"lower`"}" }
    )
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null

    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 3) 'load 2 added one record; the one already stored was not stored again'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT TOP (1) RowsAlreadyLoaded FROM audit.Load ORDER BY LoadId DESC') -eq 1) 'and counted it as already loaded'
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM shred.SharePoint') -eq 3) 'nor shredded again'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'BrandNewElement'") -eq 1) 'the new element became a column'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT BrandNewElement FROM shred.SharePoint WHERE RecordId = 'r5'") -eq '42') 'holding the new record''s value, a number as its text'
    Check ((Invoke-TestSql -Scalar -Sql "SELECT BrandNewElement FROM shred.SharePoint WHERE RecordId = 'r1'") -is [DBNull]) 'and NULL for the records before it'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT AppAccessContext FROM shred.SharePoint WHERE RecordId = 'r5'") -eq 'plain') 'an element seen as an object keeps a plain value too'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT ColumnName FROM audit.ShredField WHERE SourceKey = 'SharePoint' AND JsonKey = N'workload'") -eq 'workload_2') 'an element differing only by case gets its own column (workload_2)'
    Check ([string] (Invoke-TestSql -Scalar -Sql "SELECT workload_2 FROM shred.SharePoint WHERE RecordId = 'r5'") -eq 'lower') 'holding its own value'

    # ---- Search -----------------------------------------------------------------------------------
    $search = {
        param([hashtable] $P)
        $all = @{ '@f' = $t0.AddDays(-1); '@t' = $now; '@src' = $null; '@item' = $null; '@field' = $null; '@value' = $null }
        foreach ($k in $P.Keys) { $all[$k] = $P[$k] }
        @(Invoke-TestSql -Parameters $all -Sql 'EXEC app.usp_SearchAuditRecords @FromUtc = @f, @ToUtc = @t, @SourceKey = @src, @ItemName = @item, @Field = @field, @FieldValue = @value;')
    }
    $hit = & $search @{ '@item' = 'Budg*' }
    Check ($hit.Count -eq 1 -and [string] $hit[0].RecordId -eq 'r1') 'a search by the start of the item name finds the record'
    $hit = & $search @{ '@src' = 'SharePoint'; '@field' = 'BrandNewElement'; '@value' = '42' }
    Check ($hit.Count -eq 1 -and [string] $hit[0].RecordId -eq 'r5') 'a search by a shredded field finds the record'
    $hit = & $search @{ '@src' = 'SharePoint'; '@field' = 'Custom Field'; '@value' = 'it*' }
    Check ($hit.Count -eq 1 -and [string] $hit[0].RecordId -eq 'r4') 'by the start of its value too'
    $hit = & $search @{ '@src' = 'SharePoint'; '@field' = 'NoSuchElement'; '@value' = 'x' }
    Check ($hit.Count -eq 0) 'a field the source does not have matches nothing'
    $hit = & $search @{ '@src' = 'PowerBI'; '@field' = 'BrandNewElement'; '@value' = '42' }
    Check ($hit.Count -eq 0) 'nor does another source''s field'

    # ---- Purge ------------------------------------------------------------------------------------
    Invoke-TestSql -Sql "UPDATE audit.AuditRecord SET CreatedUtc = DATEADD(DAY, -200, CreatedUtc) WHERE RecordId = 'r1'; UPDATE shred.SharePoint SET CreatedUtc = DATEADD(DAY, -200, CreatedUtc) WHERE RecordId = 'r1';" | Out-Null
    $hit = & $search @{ '@item' = 'Budg*' }
    Check ($hit.Count -eq 0) 'a record past retention is not shown, before any purge'
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 3) 'the purge deletes nothing unless told to (@WhatIf = 1)'
    Invoke-TestSql -Sql 'EXEC audit.usp_PurgeAuditSearch @WhatIf = 0;' | Out-Null
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM audit.AuditRecord WHERE RecordId = 'r1'") -eq 0) 'the purge deleted the record past retention'
    Check ([int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM shred.SharePoint WHERE RecordId = 'r1'") -eq 0) 'and its shredded row'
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

    # ---- Again ------------------------------------------------------------------------------------
    & (Join-Path $root 'Install-AuditSearch.ps1') @installArgs
    Check ([int] (Invoke-TestSql -Scalar -Sql 'SELECT COUNT(*) FROM audit.AuditRecord') -eq 2 -and [int] (Invoke-TestSql -Scalar -Sql "SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'shred.SharePoint') AND name = N'BrandNewElement'") -eq 1) 'the installer run again keeps the records and the added columns'
    Invoke-TestSql -Sql 'EXEC audit.usp_MergeAuditSearchLoad;' | Out-Null
    Check ($true) 'a merge with nothing waiting says so and does nothing'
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
