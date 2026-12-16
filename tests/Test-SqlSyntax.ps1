#Requires -Version 7.2
<#
.SYNOPSIS
    Parses every script in sql\ with Microsoft's T-SQL parser (ScriptDom, SQL Server 2022 grammar), and checks the
    installer runs every script that is there.

.DESCRIPTION
    A syntax check only: it does not create an object, resolve a name or run a statement. It needs
    Microsoft.SqlServer.TransactSql.ScriptDom.dll: -ScriptDomPath, or the NuGet cache (dotnet restore of any project
    that references Microsoft.Data.SqlClient puts it there). Without the DLL the syntax part is skipped, and says so.
#>
param([string] $ScriptDomPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$failed = 0
function Check([bool] $Ok, [string] $Text) { if ($Ok) { Write-Host "PASS  $Text" } else { Write-Host "FAIL  $Text" -ForegroundColor Red; $script:failed++ } }

# ---- The installer's list is the folder's contents ------------------------------------------------
$onDisk = @(Get-ChildItem (Join-Path $root 'sql') -Filter *.sql | ForEach-Object Name | Sort-Object)
$installer = Get-Content (Join-Path $root 'Install-AuditSearch.ps1') -Raw
$listed = @([regex]::Matches($installer, "'(Create-[A-Za-z]+\.sql)'") | ForEach-Object { $_.Groups[1].Value })
Check ($listed.Count -gt 0) "the installer lists its scripts ($($listed.Count))"
Check (-not (Compare-Object $onDisk ($listed | Sort-Object))) 'every script in sql\ is in the installer''s list, and every one listed exists'
Check ($listed[0] -eq 'Create-AuditSearchSchema.sql') 'the schema script runs first'

# ---- Syntax -----------------------------------------------------------------------------------
if (-not $ScriptDomPath) {
    $cache = Join-Path $HOME '.nuget/packages/microsoft.sqlserver.transactsql.scriptdom'
    if (Test-Path $cache) {
        $ScriptDomPath = Get-ChildItem $cache -Recurse -Filter Microsoft.SqlServer.TransactSql.ScriptDom.dll |
            Where-Object FullName -match 'net[0-9]+\.[0-9]+[\\/]' | Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
}
if (-not $ScriptDomPath -or -not (Test-Path $ScriptDomPath)) {
    Write-Host 'SKIP  syntax: Microsoft.SqlServer.TransactSql.ScriptDom.dll not found (give -ScriptDomPath)' -ForegroundColor Yellow
}
else {
    Add-Type -Path $ScriptDomPath
    foreach ($name in $onDisk) {
        $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        $reader = [IO.StreamReader]::new((Join-Path $root 'sql' $name))
        $errors = $null
        try { $null = $parser.Parse($reader, [ref] $errors) } finally { $reader.Dispose() }
        Check ($errors.Count -eq 0) "$name parses"
        foreach ($e in $errors | Select-Object -First 10) { Write-Host "        line $($e.Line), column $($e.Column): $($e.Message)" -ForegroundColor Red }
    }
}

if ($failed) { Write-Host "$failed check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASSED'
