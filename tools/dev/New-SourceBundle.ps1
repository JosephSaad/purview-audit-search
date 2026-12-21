# Writes a release's bundles: every file needed to build and install purview-audit-search at -Tag, in one text
# file (Markdown last), a .zip of it, and a copy without the Markdown files. With -From (a tag) the bundle holds
# only the files changed or added since that tag; without it, every file. Split-ChangeBundle.ps1 (a file of each
# release) writes each FILE n of N section back to its path.
# Left out (and listed at the top): tests (tests\, web\AuditSearch.Tests), the preview host (web\AuditSearch.Preview,
# sample data for a developer's computer), .yml, .py and binary files.
# The text is read from the tag through git, never from the working copy.
#   pwsh tools/dev/New-SourceBundle.ps1 -Repo . -Tag v1.1.15 -OutDir C:\out                 (the source bundle)
#   pwsh tools/dev/New-SourceBundle.ps1 -Repo . -Tag v1.1.15 -From v1.1.2 -OutDir C:\out    (the change bundle)
param([Parameter(Mandatory)][string] $Repo, [Parameter(Mandatory)][string] $Tag, [string] $From, [string] $OutDir = (Get-Location).Path)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path $Repo).Path
$empty = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'   # git's empty tree: "from nothing"
$base = if ($From) { $From } else { $empty }
$name = if ($From) { "purview-audit-search-changes-$From-to-$Tag" } else { "purview-audit-search-source-$Tag" }
$out = Join-Path $OutDir "$name.txt"
$zip = [IO.Path]::ChangeExtension($out, '.zip')
Set-Location $repo
$sha = (git rev-parse --short "$Tag^{commit}").Trim()

$all = @(git diff --no-renames --name-status $base $Tag | ForEach-Object { $p = $_ -split "`t"; [pscustomobject]@{ Status = $p[0].Substring(0, 1); Path = $p[-1] } })
$binary = @(git diff --no-renames --numstat $base $Tag | Where-Object { $_ -match '^-\t-\t' } | ForEach-Object { ($_ -split "`t")[-1] })
function Why($f) {
    if ($f -like 'tests/*' -or $f -like 'web/AuditSearch.Tests/*') { 'test' }
    elseif ($f -like 'web/AuditSearch.Preview/*') { 'preview' }
    elseif ($f -like '*.yml') { 'yml' }
    elseif ($f -like '*.py') { 'py' }
    elseif ($binary -contains $f) { 'binary' }
}
function Kind($s) { switch ($s) { 'A' { 'added' } default { 'changed' } } }
$take = @($all | Where-Object { $_.Status -ne 'D' -and -not (Why $_.Path) } |
          Sort-Object @{ Expression = { if ($_.Path -like '*.md') { 1 } else { 0 } } }, Path)
$left = @($all | Where-Object { $_.Status -ne 'D' -and (Why $_.Path) } | Sort-Object Path)
$gone = @($all | Where-Object Status -eq 'D' | Sort-Object Path)
$md = @($take | Where-Object { $_.Path -like '*.md' }).Count

$rule = '=' * 100
$sb = [System.Text.StringBuilder]::new()
$what = if ($From) { "files changed or added from $From to $Tag" } else { 'every file needed to build and install it' }
[void] $sb.AppendLine("purview-audit-search ${Tag}: $what, as $Tag has them (commit $sha)")
[void] $sb.AppendLine("Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm') from $repo")
[void] $sb.AppendLine("Files below: $($take.Count); the $md Markdown files are last. Split it with Split-ChangeBundle.ps1 -Bundle <this file> -Out <the source folder>.")
if ($From) { [void] $sb.AppendLine("Removed since ${From}: $(if ($gone.Count) { ($gone.Path -replace '/', '\') -join ', ' } else { 'none' }).") }
[void] $sb.AppendLine('Left out (tests, the preview host, .yml, .py and binary files; none is needed to build or install):')
foreach ($f in $left) { [void] $sb.AppendLine("  [$(Why $f.Path)] $($f.Path -replace '/', '\')") }
[void] $sb.AppendLine('')
[void] $sb.AppendLine('Contents:')
$i = 0
foreach ($f in $take) { $i++; [void] $sb.AppendLine(('{0,3}. [{1}] {2}' -f $i, (Kind $f.Status), ($f.Path -replace '/', '\'))) }

$i = 0
foreach ($f in $take) {
    $i++
    $local = Join-Path $repo ($f.Path -replace '/', '\')
    # The text exactly as the tag has it, read through git so an edit in the working copy cannot creep in.
    $psi = [System.Diagnostics.ProcessStartInfo]::new('git', "show ${Tag}:`"$($f.Path)`"")
    $psi.WorkingDirectory = $repo; $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $p = [System.Diagnostics.Process]::Start($psi); $text = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    if ($p.ExitCode) { throw "git show failed for $($f.Path)" }
    $text = $text.TrimStart([char] 0xFEFF).Replace("`r`n", "`n").TrimEnd("`n")
    [void] $sb.AppendLine('')
    [void] $sb.AppendLine($rule)
    [void] $sb.AppendLine(('FILE {0} of {1} [{2}]: {3}' -f $i, $take.Count, (Kind $f.Status), $local))
    [void] $sb.AppendLine($rule)
    [void] $sb.AppendLine($text.Replace("`n", "`r`n"))
}
[void] $sb.AppendLine('')
[void] $sb.AppendLine($rule)
[void] $sb.AppendLine('END')
[IO.File]::WriteAllText($out, $sb.ToString().Replace("`r`n", "`n").Replace("`n", "`r`n"), [System.Text.UTF8Encoding]::new($true))
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -LiteralPath $out -DestinationPath $zip -CompressionLevel Optimal

# The copy without Markdown: the trailing note starts with FILES so the splitter ends the last file there.
$t = [IO.File]::ReadAllText($out)
$m = [regex]::Matches($t, '(?m)^=+\r?\nFILE \d+ of \d+ \[[^\]]+\]: (?<p>.+?)\r?$')
$mdm = @($m | Where-Object { $_.Groups['p'].Value.Trim() -match '\.md$' })
$nomd = Join-Path $OutDir "$name-no-markdown.txt"
$names = @($mdm | ForEach-Object { $_.Groups['p'].Value.Trim().Substring($repo.Length).TrimStart('\') })
$cut = $t.Substring(0, $mdm[0].Index) + $rule + "`r`n" + "FILES left out of this copy: the $($mdm.Count) Markdown files (the full bundle has them):" + "`r`n" +
       (($names | ForEach-Object { "  $_" }) -join "`r`n") + "`r`n`r`n" + $rule + "`r`n" + 'END' + "`r`n"
[IO.File]::WriteAllText($nomd, $cut, [Text.UTF8Encoding]::new($true))

Get-Item $out, $zip, $nomd | ForEach-Object { '{0}  {1:N0} bytes' -f $_.FullName, $_.Length }
"commit $sha; files: $($take.Count) ($md md, last); left out: $($left.Count); removed: $($gone.Count)"
$left | ForEach-Object { "  left out [$(Why $_.Path)] $($_.Path)" }
