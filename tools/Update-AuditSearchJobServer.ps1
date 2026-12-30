#Requires -Version 7.2
<#
.SYNOPSIS
    Upgrades the job server's scripts from a new release folder, in place of copying files by hand.

.DESCRIPTION
    Copies what a job server runs from the release folder (-Source) over the installed folder (-Destination):

      Invoke-AuditSearchPipeline.ps1, Invoke-AuditSearchLoad.ps1, Start-AuditSearch.ps1,
      Import-AuditSearchEngine.ps1, AuditSearchEngine.cs, Install-AuditSearch.ps1, CHANGELOG.md,
      the sql folder (the load runs three of its scripts at the start of each run) and the tools folder
      (tools\dev is left out).

    It refuses while a run is in progress: it takes the run lock (AuditSearch.Run) on the database, as a run
    does, and holds it until the files are copied. The server and database are the parameters, else what
    production.settings.psd1 in the installed folder names, else what the scheduled task that runs the folder
    gives its script. Where more than one of them names a database they must be the same one, and it must be an
    audit search database; otherwise the tool refuses, since the lock of another database says nothing about
    this job server's runs. A task that cannot be read is a warning: run this in an elevated window to see every
    task. -SkipRunCheck copies without the database, for a job server that cannot reach it now; make sure by
    hand that no run is going (Task Scheduler shows the task as Ready, not Running).

    It refuses to copy an older release over a newer one (by the first version in each CHANGELOG.md) unless
    -AllowOlder is given.

    Every file it replaces is copied first, all of them before anything is changed, to a new dated folder:
    <date>_<time> under -BackupFolder, or under backup in the installed folder. No backup is ever overwritten.
    Files that are the same are left alone.

    The folder never runs on two releases. While the files are copied, the scripts that start a run or install
    the database (Invoke-AuditSearchLoad.ps1, Install-AuditSearch.ps1, Invoke-AuditSearchPipeline.ps1) are out
    of the folder, and they go back in last. When anything fails, the old files are put back, the added ones are
    removed, and the message says what state the folder is in. If that fails too, or the server stops during the
    copy, those scripts stay out, so no run can start, and UPGRADE-NOT-FINISHED.txt in the folder says what to
    do. Running this tool again finishes the upgrade.

    To undo an upgrade that succeeded, copy the dated folder back over the installed folder. The settings file
    (production.settings.psd1), the logs, a Modules folder and anything else that is only in the installed
    folder stay as they are.

    It prints each file as new, changed or the same, and returns the same as objects (Path, Action). With
    -WhatIf it only says what it would do, and asks whether a run is in progress without taking the run lock. It
    changes nothing in the database and does not touch the scheduled task or the site: run the database
    installer first when the release notes say the database changes.

.EXAMPLE
    ./tools/Update-AuditSearchJobServer.ps1 -Source C:\Temp\purview-audit-search-new -Destination C:\AuditSearch -WhatIf

.EXAMPLE
    ./tools/Update-AuditSearchJobServer.ps1 -Source C:\Temp\purview-audit-search-new -Destination C:\AuditSearch -SqlServer sql01 -Database PurviewAuditSearch
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $Source,
    [Parameter(Mandatory)] [string] $Destination,
    [string] $SqlServer,
    [string] $Database,
    [switch] $TrustServerCertificate,
    # The folder the dated backup folder is made in (backup under the installed folder unless given).
    [string] $BackupFolder,
    [switch] $SkipRunCheck,
    # Copy a release over a newer one.
    [switch] $AllowOlder
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RootFiles = @('Invoke-AuditSearchPipeline.ps1', 'Invoke-AuditSearchLoad.ps1', 'Start-AuditSearch.ps1', 'Import-AuditSearchEngine.ps1', 'AuditSearchEngine.cs', 'Install-AuditSearch.ps1', 'CHANGELOG.md')
$script:RequiredFiles = @('Invoke-AuditSearchPipeline.ps1', 'Invoke-AuditSearchLoad.ps1', 'Import-AuditSearchEngine.ps1', 'AuditSearchEngine.cs', 'tools\RunLock.ps1', 'sql\Create-AuditSearchSchema.sql')
$script:KeptFiles = @('production.settings.psd1')
# The scripts that run the folder's sql scripts on the database. They are out of the folder while it is copied, and
# go back in this order, after every other file: a run started on a mix put an old merge back into an upgraded database.
$script:StartFiles = @('Invoke-AuditSearchLoad.ps1', 'Install-AuditSearch.ps1', 'Invoke-AuditSearchPipeline.ps1')
$script:NoteName = 'UPGRADE-NOT-FINISHED.txt'

function Get-ReleaseFile {
    <# The files a job server takes from a release folder, as paths relative to it. #>
    param([Parameter(Mandatory)][string] $Root)
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $script:RootFiles) { if (Test-Path -LiteralPath (Join-Path $Root $f) -PathType Leaf) { $list.Add($f) } }
    foreach ($folder in 'sql', 'tools') {
        $dir = Join-Path $Root $folder
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -File -Recurse) {
            $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName)
            if ($rel -like 'tools\dev\*' -or $rel -like 'tools/dev/*') { continue }
            $list.Add($rel)
        }
    }
    return ,@($list | Where-Object { $script:KeptFiles -notcontains (Split-Path -Leaf $_) })
}

function Get-UpgradePlan {
    <# Each release file with what the upgrade does to it: New, Changed or Same (by content). Pure but for reading the files. #>
    param([Parameter(Mandatory)][string] $SourceRoot, [Parameter(Mandatory)][string] $DestinationRoot)
    foreach ($rel in (Get-ReleaseFile -Root $SourceRoot)) {
        $to = Join-Path $DestinationRoot $rel
        $action = if (-not (Test-Path -LiteralPath $to -PathType Leaf)) { 'New' }
                  elseif ((Get-FileHash -LiteralPath (Join-Path $SourceRoot $rel) -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $to -Algorithm SHA256).Hash) { 'Same' }
                  else { 'Changed' }
        [pscustomobject]@{ Path = $rel; Action = $action }
    }
}

function Get-ReleaseVersion {
    <# The version of the release in a folder: the first one its CHANGELOG.md names. Nothing when it names none. #>
    param([Parameter(Mandatory)][string] $Root)
    $path = Join-Path $Root 'CHANGELOG.md'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    foreach ($line in Get-Content -LiteralPath $path) { if ($line -match '^##\s+\[?v?(\d+\.\d+\.\d+)') { return [version] $Matches[1] } }
    return $null
}

function New-DatabaseName {
    <# One place that names a database: what the place is called, and the server, database and trust it gives. #>
    param([Parameter(Mandatory)][string] $From, [string] $Server, [string] $DatabaseName, [bool] $Trust)
    [pscustomobject]@{ From = $From; SqlServer = $Server; Database = $DatabaseName; Trust = $Trust }
}

function Get-InstalledDatabase {
    <# The server and database the installed folder's settings file names; nothing when there is no file or it does not read. #>
    param([Parameter(Mandatory)][string] $Root)
    $path = Join-Path $Root 'production.settings.psd1'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $s = Import-PowerShellDataFile -LiteralPath $path
        if ($s.ContainsKey('SqlServer') -and $s['SqlServer']) {
            # Start-AuditSearch.ps1 takes this name when the file has none.
            $db = if ($s.ContainsKey('Database') -and $s['Database']) { [string] $s['Database'] } else { 'PurviewAuditSearch' }
            return New-DatabaseName -From 'production.settings.psd1' -Server ([string] $s['SqlServer']) -DatabaseName $db -Trust ([bool] ($s.ContainsKey('TrustServerCertificate') -and $s['TrustServerCertificate']))
        }
    }
    catch { Write-Warning "The settings file $path could not be read, so the database it names was not compared: $($_.Exception.Message)" }
    return $null
}

function ConvertFrom-TaskAction {
    <#
        What a scheduled task's action runs, when it is one of the scripts that start a run: the script's path, and
        the server and database given to it ('' when it gives none). Nothing for any other action. Pure, for the tests.
    #>
    param([AllowNull()][AllowEmptyString()][string] $Argument, [AllowNull()][AllowEmptyString()][string] $WorkingDirectory)
    $text = [Environment]::ExpandEnvironmentVariables("$Argument")
    $name = '(?:Invoke-AuditSearchPipeline|Invoke-AuditSearchLoad|Start-AuditSearch)\.ps1'
    $m = [regex]::Match($text, "(?i)`"(?<p>[^`"]*?$name)`"|'(?<p>[^']*?$name)'|(?<p>[^\s`"']*$name)")
    if (-not $m.Success) { return $null }
    $path = $m.Groups['p'].Value
    if (-not [System.IO.Path]::IsPathRooted($path) -and $WorkingDirectory) { $path = Join-Path ([Environment]::ExpandEnvironmentVariables($WorkingDirectory).Trim('"')) $path }
    $rest = $text.Substring($m.Index + $m.Length)
    # PowerShell takes the start of a parameter's name for the whole of it.
    $value = {
        param([string] $Pattern)
        $v = [regex]::Match($rest, "(?i)\s-$Pattern(?:\s+|:\s*)(?:`"(?<v>[^`"]*)`"|'(?<v>[^']*)'|(?<v>[^\s`"'-][^\s`"']*))")
        if ($v.Success) { $v.Groups['v'].Value } else { '' }
    }
    [pscustomobject]@{
        Script = $path; SqlServer = (& $value 'S(?:q[a-z]*)?'); Database = (& $value 'Da[a-z]*')
        Trust = $rest -match '(?i)\s-Tr[a-z]*(?!:\s*\$false)(?=[\s:"'']|$)'
        # Another settings file: its values are not the installed folder's.
        OtherSettings = $rest -match '(?i)\s-Se[a-z]*[\s:]'
    }
}

function Get-TaskDatabase {
    <# The server and database each scheduled task that runs the installed folder gives its script. Reads the tasks, changes none. #>
    param([Parameter(Mandatory)][string] $Root)
    try { $tasks = @(Get-ScheduledTask -ErrorAction Stop) }
    catch { Write-Warning "The scheduled tasks could not be read, so the database this job server's task uses was not compared: $($_.Exception.Message)"; return }
    $seen = $false
    foreach ($task in $tasks) {
        foreach ($action in @($task.Actions)) {
            if ($null -eq $action -or -not $action.PSObject.Properties['Arguments']) { continue }
            $folder = if ($action.PSObject.Properties['WorkingDirectory']) { [string] $action.WorkingDirectory } else { '' }
            $run = ConvertFrom-TaskAction -Argument ([string] $action.Arguments) -WorkingDirectory $folder
            if (-not $run) { continue }
            try { $at = [System.IO.Path]::GetFullPath((Split-Path -Parent $run.Script)).TrimEnd('\', '/') } catch { continue }
            if ($at -ine $Root) { continue }
            $seen = $true
            if ($run.SqlServer -and $run.Database) { New-DatabaseName -From "the scheduled task '$($task.TaskName)'" -Server $run.SqlServer -DatabaseName $run.Database -Trust $run.Trust }
            elseif ($run.Script -like '*Start-AuditSearch.ps1' -and -not $run.SqlServer -and -not $run.Database -and -not $run.OtherSettings) { continue }   # it reads the settings file
            else { Write-Warning "The scheduled task '$($task.TaskName)' runs this folder, but its server and database could not be read from its arguments, so they were not compared." }
        }
    }
    if (-not $seen) { Write-Warning "No scheduled task that runs $Root was found, so none was compared: there is none, or this account cannot see it (an elevated window shows every task)." }
}

function Open-UpgradeConnection {
    <# A connection of its own: closing a pooled one would keep its session, and the session's lock with it. #>
    param([Parameter(Mandatory)][string] $Server, [Parameter(Mandatory)][string] $DatabaseName, [bool] $Trust)
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $b['Data Source'] = $Server; $b['Initial Catalog'] = $DatabaseName; $b['Integrated Security'] = $true
    $b['Encrypt'] = $true; $b['TrustServerCertificate'] = $Trust; $b['Pooling'] = $false
    $b['Application Name'] = 'AuditSearch job server upgrade'
    $c = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    try { $c.Open(); return $c }
    catch { $c.Dispose(); throw "$DatabaseName on $Server could not be opened: $($_.Exception.GetBaseException().Message)" }
}

function Get-DatabaseIdentity {
    <# The server's own name and the database's, so two spellings of one server (localhost, sql01, sql01.contoso.com) compare as one. #>
    param([Parameter(Mandatory)] $Name)
    $c = Open-UpgradeConnection -Server $Name.SqlServer -DatabaseName $Name.Database -Trust $Name.Trust
    try {
        $cmd = $c.CreateCommand()
        $cmd.CommandText = "SELECT CAST(SERVERPROPERTY('ServerName') AS NVARCHAR(256)) + N'/' + DB_NAME();"
        return [string] $cmd.ExecuteScalar()
    }
    finally { $c.Dispose() }
}

function Assert-SameDatabase {
    <# Throws when the places that name this job server's database do not all name the same one. #>
    param([Parameter(Mandatory)] $Use, [object[]] $Other = @())
    $plain = { param($n) ($n.SqlServer.Trim() -replace '^(?i)tcp:', '') }
    $why = ''; $mine = $null
    foreach ($o in $Other) {
        $sameServer = (& $plain $o) -ieq (& $plain $Use); $sameName = $o.Database.Trim() -ieq $Use.Database.Trim()
        if ($sameServer -and $sameName) { continue }
        if (-not $sameName) { $why = 'The database names differ.'; break }
        try {
            if ($null -eq $mine) { $mine = Get-DatabaseIdentity -Name $Use }
            if ((Get-DatabaseIdentity -Name $o) -ine $mine) { $why = 'The servers are not the same one.'; break }
        }
        catch { $why = "Whether the servers are the same one could not be asked. $($_.Exception.Message)"; break }
    }
    if (-not $why) { return }
    $list = (@($Use) + $Other | ForEach-Object { "$($_.From): $($_.Database) on $($_.SqlServer)" }) -join '; '
    throw "Which database this job server uses is not clear, so whether a run is in progress cannot be told. $why No file was changed. Named by $list. Correct the one that is wrong and run this again, or use -SkipRunCheck after making sure by hand that no run is going."
}

function Open-RunLock {
    <#
        Takes the run lock and returns the connection that holds it. Throws when the database is not an audit
        search database, or, naming the holder, when a run has the lock. With -AskOnly the lock is not taken.
    #>
    param([Parameter(Mandatory)][string] $Server, [Parameter(Mandatory)][string] $DatabaseName, [bool] $Trust, [switch] $AskOnly)
    $c = Open-UpgradeConnection -Server $Server -DatabaseName $DatabaseName -Trust $Trust
    try {
        $cmd = $c.CreateCommand()
        # Any database gives the lock: without this check, a wrong name read as "no run is in progress".
        $cmd.CommandText = "SELECT CASE WHEN OBJECT_ID(N'audit.PipelineSetting', N'U') IS NULL OR OBJECT_ID(N'audit.AuditRecord', N'U') IS NULL THEN 0 ELSE 1 END;"
        if ([int] $cmd.ExecuteScalar() -ne 1) {
            throw "$DatabaseName on $Server is not an audit search database, or this account may not see its tables: audit.PipelineSetting and audit.AuditRecord were not found. No file was changed. Give the database the scheduled load uses (-SqlServer, -Database)."
        }
        $cmd.CommandText = if ($AskOnly) { "SELECT CASE APPLOCK_TEST(N'public', N'AuditSearch.Run', N'Exclusive', N'Session') WHEN 1 THEN 0 ELSE -1 END;" }
                           else { "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = N'AuditSearch.Run', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;" }
        if ([int] $cmd.ExecuteScalar() -lt 0) {
            $holder = ''
            $lockTool = Join-Path $PSScriptRoot 'RunLock.ps1'
            if (Test-Path -LiteralPath $lockTool) { . $lockTool; $holder = ' ' + (Get-RunLockHolder $c.ConnectionString) }
            throw "A run is using $DatabaseName on $Server now: a pipeline run, the installer or a manual load. No file was changed; run this again when it has ended.$holder"
        }
        return $c
    }
    catch { $c.Dispose(); throw }
}

function Enter-UpgradeCheck {
    <# Settles which database this job server uses and that no run is using it. Returns the connection that holds the run lock. #>
    param([Parameter(Mandatory)][string] $Root)
    $known = @(@(Get-InstalledDatabase -Root $Root) + @(Get-TaskDatabase -Root $Root) | Where-Object { $_ })
    $first = $known | Select-Object -First 1
    $server = if ($SqlServer) { $SqlServer } elseif ($first) { $first.SqlServer } else { '' }
    $db = if ($Database) { $Database } elseif ($first) { $first.Database } else { '' }
    if (-not $server -or -not $db) { throw "Which database to check for a run in progress is not known: give -SqlServer and -Database (neither production.settings.psd1 in $Root nor a scheduled task that runs it names them), or -SkipRunCheck after making sure by hand that no run is going." }
    $trust = [bool] $TrustServerCertificate -or [bool] ($first -and $first.Trust)
    if ($SqlServer -or $Database) { $use = New-DatabaseName -From 'the parameters' -Server $server -DatabaseName $db -Trust $trust; $other = $known }
    else { $use = New-DatabaseName -From $first.From -Server $server -DatabaseName $db -Trust $trust; $other = @($known | Select-Object -Skip 1) }
    Assert-SameDatabase -Use $use -Other $other
    $c = Open-RunLock -Server $server -DatabaseName $db -Trust $trust -AskOnly:$WhatIfPreference
    Write-Host $(if ($WhatIfPreference) { "No run is in progress on $db ($server). The run lock was asked about, not taken." }
                 else { "No run is in progress on $db ($server); the run lock is held until the files are copied." })
    return $c
}

function Copy-UpgradeFile {
    <# Copies one file and reads it back. Tries three times: a virus scan or a backup can hold a file for a moment. #>
    param([Parameter(Mandatory)][string] $From, [Parameter(Mandatory)][string] $To)
    [void] (New-Item -ItemType Directory -Path (Split-Path -Parent $To) -Force)
    for ($try = 1; ; $try++) {
        try {
            Copy-Item -LiteralPath $From -Destination $To -Force
            if (-not (Test-SameFile $From $To)) { throw "$To does not read back as it was written." }
            return
        }
        catch { if ($try -ge 3) { throw }; Start-Sleep -Seconds 1 }
    }
}

function Test-SameFile {
    param([Parameter(Mandatory)][string] $One, [Parameter(Mandatory)][string] $Two)
    return (Get-FileHash -LiteralPath $One -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $Two -Algorithm SHA256).Hash
}

function Restore-UpgradeFile {
    <#
        Puts back what the upgrade changed: a file with a copy in the backup gets that copy, one without was added
        and is removed. The scripts that start a run come out first and go back last, and only when everything else
        is as it was. Returns the files that could not be put back, each with the reason; none when all are.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Path, [Parameter(Mandatory)][string] $Backup, [Parameter(Mandatory)][string] $Root)
    $start = @($script:StartFiles | Where-Object { $Path -contains $_ })
    $putBack = {
        param([string] $Rel, [switch] $OutOnly)
        $to = Join-Path $Root $Rel; $keep = Join-Path $Backup $Rel
        $old = Test-Path -LiteralPath $keep -PathType Leaf
        try {
            if (Test-Path -LiteralPath $to -PathType Leaf) {
                if ($old -and (Test-SameFile $keep $to)) { return }   # never replaced, or back already
                if ($OutOnly -or -not $old) { Remove-Item -LiteralPath $to -Force }
            }
            if ($old -and -not $OutOnly) { Copy-UpgradeFile -From $keep -To $to }
        }
        catch { "$Rel ($($_.Exception.Message))" }
    }
    $left = @(
        foreach ($rel in $start) { & $putBack $rel -OutOnly }
        foreach ($rel in $Path) { if ($start -notcontains $rel) { & $putBack $rel } })
    foreach ($rel in $start) {
        if ($left.Count -gt 0) { break }
        $left = @(& $putBack $rel)
    }
    if ($left.Count -gt 0) {
        # An old script that was never replaced is still there: it must not start a run on the mix either.
        foreach ($rel in $start) { try { Remove-Item -LiteralPath (Join-Path $Root $rel) -Force } catch { Write-Verbose "$rel is not there, or is held: $($_.Exception.Message)" } }
    }
    return $left
}

function Get-RecoveryText {
    <# What to do with a folder an upgrade left part-way: the lines for the message and for the note in the folder. #>
    param([Parameter(Mandatory)][string] $Root, [Parameter(Mandatory)][string] $Backup, [string[]] $Added = @())
    $q = { param($t) "'" + ($t -replace "'", "''") + "'" }
    $lines = @(
        'What to do:'
        '  1. Leave the scheduled task disabled, and start no load and no installer from this folder.'
        '  2. Close whatever holds its files: an editor, a PowerShell window, a virus scan or a backup.'
        '  3. Run tools\Update-AuditSearchJobServer.ps1 again from the new release''s folder. It finishes the upgrade.'
        'Or, to go back to the old release instead of step 3, in PowerShell:'
        "  Copy-Item -Path $(& $q ([System.Management.Automation.WildcardPattern]::Escape($Backup) + '\*')) -Destination $(& $q $Root) -Recurse -Force"
        "  Remove-Item -LiteralPath $(& $q (Join-Path $Root $script:NoteName))")
    if ($Added.Count -gt 0) { $lines += "  and delete these, which the new release adds: $($Added -join ', ')" }
    $lines += 'A run of the old release puts its old merge back into a database the new release''s installer has upgraded.'
    return $lines -join [Environment]::NewLine
}

function Invoke-JobServerUpgrade {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    $src = (Resolve-Path -LiteralPath $Source).ProviderPath.TrimEnd('\', '/')
    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) { throw "The installed folder $Destination was not found. For a new job server copy the release folder there and run tools\Install-AuditSearchJobServer.ps1." }
    $dst = (Resolve-Path -LiteralPath $Destination).ProviderPath.TrimEnd('\', '/')
    if ($src -ieq $dst) { throw 'The release folder and the installed folder are the same folder.' }
    $missing = @($script:RequiredFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $src $_) -PathType Leaf) })
    if ($missing.Count -gt 0) { throw "$src is not a release folder of Purview Audit Search: it lacks $($missing -join ', ')." }
    $note = Join-Path $dst $script:NoteName
    $partWay = Test-Path -LiteralPath $note -PathType Leaf
    if (-not $partWay -and -not (Test-Path -LiteralPath (Join-Path $dst 'Invoke-AuditSearchLoad.ps1') -PathType Leaf)) { throw "$dst holds no Invoke-AuditSearchLoad.ps1: it is not an installed job server folder." }
    # The first upgrade's backup has the old release whole; this run's would have only what is there now.
    $firstBackup = ''
    if ($partWay) {
        $firstBackup = [string] (Get-Content -LiteralPath $note | Where-Object { $_ -match '^Backup folder: ' } | Select-Object -First 1) -replace '^Backup folder: ', ''
        Write-Warning "An earlier upgrade of $dst did not finish ($($script:NoteName) is there).$(if ($firstBackup) { " The files it replaced are in $firstBackup." })"
    }

    $newVersion = Get-ReleaseVersion -Root $src; $oldVersion = Get-ReleaseVersion -Root $dst
    if (-not $newVersion -or -not $oldVersion) { Write-Warning "Whether this release is newer than the installed one could not be told: CHANGELOG.md names no version in $(if ($newVersion) { $dst } else { $src })." }
    elseif ($newVersion -lt $oldVersion) {
        $risk = "A run of $newVersion puts that release's merge into the database, whatever release the database is at."
        if (-not $AllowOlder) { throw "The release in $src is $newVersion, older than $oldVersion in $dst. No file was changed. $risk To go back to it all the same, add -AllowOlder." }
        Write-Warning "Going back from $oldVersion to $newVersion (-AllowOlder). $risk"
    }

    $lock = $null
    try {
        if ($SkipRunCheck) { Write-Warning 'Not checked whether a run is in progress (-SkipRunCheck). Replacing the scripts under a run can stop it.' }
        else { $lock = Enter-UpgradeCheck -Root $dst }

        try { $plan = @(Get-UpgradePlan -SourceRoot $src -DestinationRoot $dst) }
        catch { throw "The files of the two folders could not be compared. No file was changed. $($_.Exception.Message)" }
        $todo = @($plan | Where-Object Action -ne 'Same')
        foreach ($p in $plan) {
            $color = switch ($p.Action) { 'Changed' { 'Yellow' } 'New' { 'Cyan' } default { 'DarkGray' } }
            Write-Host ('  {0,-8} {1}' -f $p.Action.ToLowerInvariant(), $p.Path) -ForegroundColor $color
        }
        if ($todo.Count -eq 0) {
            # Stopped after the last file and before the note was removed: the release is whole.
            if ($partWay -and $PSCmdlet.ShouldProcess($note, 'Remove the note of the unfinished upgrade')) { Remove-Item -LiteralPath $note -Force }
            Write-Host "Nothing to do: the $($plan.Count) file(s) of the release are already in $dst." -ForegroundColor Green
            return $plan
        }
        $changed = @($todo | Where-Object Action -eq 'Changed').Count; $new = @($todo | Where-Object Action -eq 'New').Count

        # A new folder every time: a folder used twice lost the first backup, the one with the old release.
        $under = if ($BackupFolder) { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($BackupFolder) } else { Join-Path $dst 'backup' }
        $stamp = '{0:yyyyMMdd_HHmmss}' -f [datetime]::Now
        $backup = Join-Path $under $stamp
        for ($n = 2; Test-Path -LiteralPath $backup; $n++) { $backup = Join-Path $under "${stamp}_$n" }
        # One question for all the files: a "no" to some of them would leave two releases.
        if (-not $PSCmdlet.ShouldProcess($dst, "Replace $changed file(s) and add $new (the old files go to $backup)")) {
            Write-Host ("Nothing was changed. It would replace {0} file(s) and add {1}; {2} are already the same." -f $changed, $new, ($plan.Count - $todo.Count))
            return $plan
        }
        $ConfirmPreference = 'None'   # asked once, above: -Confirm would ask again for each file

        # The scripts that start a run come out and go back even when they are the same in both releases.
        $start = @($script:StartFiles | Where-Object { $plan.Path -contains $_ })
        $out = @($start | Where-Object { Test-Path -LiteralPath (Join-Path $dst $_) -PathType Leaf })
        $old = @(@($todo | Where-Object Action -eq 'Changed' | ForEach-Object Path) + $out | Select-Object -Unique)
        try { foreach ($rel in $old) { Copy-UpgradeFile -From (Join-Path $dst $rel) -To (Join-Path $backup $rel) } }
        catch { throw "The backup of the installed files failed, so the upgrade did not start: $($_.Exception.Message) No installed file was changed: $dst is as it was$(if ($partWay) { ', part-way from the earlier upgrade' }). The backup in $backup is not whole and can be deleted. Fix the cause and run this again." }

        $added = @($todo | Where-Object Action -eq 'New' | ForEach-Object Path | Where-Object { $start -notcontains $_ })
        $recovery = Get-RecoveryText -Root $dst -Backup $(if ($firstBackup) { $firstBackup } else { $backup }) -Added $added
        $order = @(@($todo.Path | Where-Object { $_ -like 'sql[\/]*' }) + @($todo.Path | Where-Object { $_ -notlike 'sql[\/]*' -and $start -notcontains $_ }) + $start)
        $touched = [System.Collections.Generic.List[string]]::new()
        $finished = $false; $why = $null; $at = 'the start'; $state = ''; $todoNext = ''
        try {
            if (-not $partWay) {
                Set-Content -LiteralPath $note -Encoding utf8 -Value (@("An upgrade of this folder to $(if ($newVersion) { $newVersion } else { 'a new release' }) began at $('{0:yyyy-MM-dd HH:mm}' -f [datetime]::Now) and has not finished.",
                    'If no upgrade is going now, the folder can hold files of two releases. The scripts that start a run were taken out of it.', "Backup folder: $backup", $recovery) -join [Environment]::NewLine)
            }
            foreach ($rel in $out) { $at = $rel; $touched.Add($rel); Remove-Item -LiteralPath (Join-Path $dst $rel) -Force }
            foreach ($rel in $order) {
                $at = $rel
                if (-not $touched.Contains($rel)) { $touched.Add($rel) }
                Copy-UpgradeFile -From (Join-Path $src $rel) -To (Join-Path $dst $rel)
            }
            $at = $script:NoteName
            Remove-Item -LiteralPath $note -Force
            $finished = $true
        }
        catch { $why = $_.Exception.Message }
        finally {
            # In finally, not in catch: Ctrl+C comes here too, and must not leave two releases either.
            if (-not $finished) {
                $left = @(Restore-UpgradeFile -Path $touched.ToArray() -Backup $backup -Root $dst)
                if ($left.Count -eq 0 -and $partWay) {
                    $state = "Everything this run changed was put back. $dst is as it was before this run: part-way from the earlier upgrade."
                    $todoNext = $recovery
                }
                elseif ($left.Count -eq 0) {
                    if (Test-Path -LiteralPath $note) { try { Remove-Item -LiteralPath $note -Force } catch { Write-Warning "$note could not be removed; delete it by hand." } }
                    $state = "The old files were put back: $dst holds the old release$(if ($oldVersion) { " ($oldVersion)" }), whole, as before. If the new release's database installer has already run, leave the scheduled task disabled until this upgrade succeeds: a run of the old scripts puts the old merge back into the database. Fix the cause and run this again."
                }
                else {
                    $there = @($script:StartFiles | Where-Object { Test-Path -LiteralPath (Join-Path $dst $_) })
                    $state = "Putting the old files back failed too. $dst HOLDS FILES OF TWO RELEASES. Not put back: $($left -join '; ').",
                        $(if ($there.Count -eq 0) { 'The scripts that start a run were taken out of the folder, so no run can start from it.' } else { "$($there -join ', ') could not be taken out: a run started now would use the mix." }) -join ' '
                    $todoNext = $recovery
                }
                if ($null -eq $why) { Write-Host "The upgrade was stopped at $at. $state" -ForegroundColor Red }
                # Printed here, line by line: PowerShell runs the lines of an error together, and these hold commands to copy.
                if ($todoNext) { Write-Host $todoNext -ForegroundColor Yellow }
            }
        }
        if (-not $finished) { throw "The upgrade failed at ${at}: $($why.TrimEnd('.')). $state$(if ($todoNext) { " What to do is printed above, and is in $note." })" }

        Write-Host ("Upgraded {0}: {1} file(s) replaced, {2} added, {3} already the same.{4}" -f $dst, $changed, $new, ($plan.Count - $todo.Count),
                    $(if ($old.Count -gt 0) { " The replaced files are in $backup." } else { '' })) -ForegroundColor Green
        if ($firstBackup) { Write-Host "The files the earlier, unfinished upgrade replaced are in $firstBackup." }
        Write-Host 'The settings file, the logs and the scheduled task were not touched. The next scheduled run uses the new scripts.'
        return $plan
    }
    finally { if ($lock) { $lock.Dispose() } }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-JobServerUpgrade }
