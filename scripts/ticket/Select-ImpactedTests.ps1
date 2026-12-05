#Requires -Version 7

<#
.SYNOPSIS
    Pick the Pester test files a change can affect, so CI and git pre-push run only those.

.DESCRIPTION
    Takes the changed set (branch diff since the merge-base with the base ref, plus
    uncommitted and untracked files; deleted files included) and selects the *.Tests.ps1
    files under scripts/ that the change can reach.

    Run everything (all=true, with a reason) only when -All is passed or no base ref
    resolves. No changed file forces a full run: main CI runs every test after each merge.

    Otherwise: seeds are changed files under scripts/ (any extension) plus changed non-.md
    files elsewhere. A seed matches by its repo-relative path (with / or \) and by its file
    name; .md seeds match by path only. A reference counts only in code: .ps1/.psm1 files
    are tokenized and matched in string, generic and command tokens, never in comments or
    help. Data files (.psd1/.json/.md) can seed but never pass the change on. The impacted
    set grows upward: a non-test .ps1/.psm1 under scripts/ that references an impacted file
    joins it, until nothing is added. Tests selected: a changed test; a test paired by base
    name with an impacted script (X.Tests.ps1 and any X.ps1); a test that references an
    impacted file; every test beside a changed fixtures/ folder.
    scripts/Scripts.Contract.Tests.ps1 is added when a .ps1 under scripts/ is a seed. No hit
    gives an empty list.

    Base ref, first that resolves (same order as Select-EvalCases.ps1 and Assert-DocSync.ps1):
    -Base; $env:DOCSYNC_BASE; origin/$env:GITHUB_BASE_REF; refs/remotes/origin/HEAD; origin/main.
    Nothing is run unless -Run is passed.

.PARAMETER Base
    Base ref or sha to diff against.

.PARAMETER Root
    Repo root. Defaults to two levels up from this script.

.PARAMETER All
    Select every test.

.PARAMETER Json
    Emit {all, reason, base, seeds, tests} as JSON.

.PARAMETER GitHubOutput
    Append all=, count=, and tests= lines to $env:GITHUB_OUTPUT when it is set.

.PARAMETER Run
    After printing the selection, run those files with Pester 5 in a child pwsh and exit 1
    when a test or a test file fails. No selection exits 0. Without Pester 5 installed it
    prints a [WARN] and exits 0 (CI still runs them). Ignored with -Json. git pre-push uses this.

.EXAMPLE
    .\scripts\ticket\Select-ImpactedTests.ps1 -Base origin/main -Json

.EXAMPLE
    .\scripts\ticket\Select-ImpactedTests.ps1 -Run
#>

[CmdletBinding()]
param(
    [string]$Base,
    [string]$Root = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent),
    [switch]$All,
    [switch]$Json,
    [switch]$GitHubOutput,
    [switch]$Run
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Git {
    param([string[]]$GitArgs)
    $out = @(& git -C $Root @GitArgs 2>$null)
    return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Lines = $out }
}

function ConvertTo-RelPath([string]$Path) { return ($Path -replace '\\', '/').Trim() }

function Get-MatchPatterns([string]$Rel) {
    $p = [System.Collections.Generic.List[string]]::new()
    $p.Add($Rel)
    $p.Add(($Rel -replace '/', '\'))
    if ($Rel -notmatch '\.md$') { $p.Add(($Rel -split '/')[-1]) }
    return @($p | Select-Object -Unique)
}

function Get-RefText([string]$Path) {
    # String, expandable-string, and bare-word/command tokens only: comments and help text are not references.
    $tokens = $null
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errs)
    if (-not $tokens) { return (Get-Content -LiteralPath $Path -Raw) }
    $kinds = @('StringLiteral', 'StringExpandable', 'HereStringLiteral', 'HereStringExpandable', 'Generic', 'Identifier')
    return (($tokens | Where-Object { $_.Kind.ToString() -in $kinds } | ForEach-Object { $_.Text }) -join "`n")
}

function Test-TextHasPattern([string]$Text, $Patterns) {
    foreach ($p in $Patterns) {
        if ($Text.IndexOf($p, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

# ---- base and changed set ---------------------------------------------------
$changed = [System.Collections.Generic.HashSet[string]]::new()
$baseLabel = ''
$forceReason = ''
$inRepo = (Get-Command git -ErrorAction SilentlyContinue) -and (Invoke-Git @('rev-parse', '--is-inside-work-tree')).Ok

if ($All) { $forceReason = '-All passed' }
if (-not $inRepo) {
    if (-not $forceReason) { $forceReason = 'not a git work tree' }
}
else {
    $candidates = [System.Collections.Generic.List[string]]::new()
    if ($Base) { $candidates.Add($Base) }
    if ($env:DOCSYNC_BASE -and $env:DOCSYNC_BASE -notmatch '^0+$') { $candidates.Add($env:DOCSYNC_BASE) }
    if ($env:GITHUB_BASE_REF) { $candidates.Add("origin/$($env:GITHUB_BASE_REF)") }
    $originHead = Invoke-Git @('symbolic-ref', '--quiet', 'refs/remotes/origin/HEAD')
    if ($originHead.Ok -and $originHead.Lines.Count) { $candidates.Add(($originHead.Lines[0] -replace '^refs/remotes/', '')) }
    $candidates.Add('origin/main')

    $baseRef = $null
    foreach ($c in $candidates) {
        if ((Invoke-Git @('rev-parse', '--verify', '--quiet', "$c^{commit}")).Ok) { $baseRef = $c; break }
    }
    $mb = $null
    if ($baseRef) {
        $mbResult = Invoke-Git @('merge-base', $baseRef, 'HEAD')
        if ($mbResult.Ok -and $mbResult.Lines.Count) { $mb = $mbResult.Lines[0].Trim(); $baseLabel = $baseRef }
        elseif (-not $forceReason) { $forceReason = "no merge-base between $baseRef and HEAD" }
    }
    elseif (-not $forceReason) { $forceReason = "no base ref resolves (tried: $($candidates -join ', '))" }

    if ($mb) {
        foreach ($line in (Invoke-Git @('diff', '--name-only', $mb)).Lines) { [void]$changed.Add((ConvertTo-RelPath $line)) }
        foreach ($line in (Invoke-Git @('ls-files', '--others', '--exclude-standard')).Lines) { [void]$changed.Add((ConvertTo-RelPath $line)) }
        [void]$changed.Remove('')
    }
}

# ---- universe: files under scripts/ ----------------------------------------------
$universe = [System.Collections.Generic.HashSet[string]]::new()
if ($inRepo) {
    foreach ($line in (Invoke-Git @('ls-files', '--cached', '--others', '--exclude-standard', '--', 'scripts')).Lines) {
        $rel = ConvertTo-RelPath $line
        if ($rel -and (Test-Path -LiteralPath (Join-Path $Root $rel) -PathType Leaf)) { [void]$universe.Add($rel) }
    }
}
else {
    $scriptsDir = Join-Path $Root 'scripts'
    if (Test-Path -LiteralPath $scriptsDir) {
        foreach ($f in (Get-ChildItem -LiteralPath $scriptsDir -Recurse -File)) {
            [void]$universe.Add((ConvertTo-RelPath ([System.IO.Path]::GetRelativePath($Root, $f.FullName))))
        }
    }
}

$isTest = { param($r) $r -match '\.Tests\.ps1$' }
$inFixtures = { param($r) $r -match '(^|/)fixtures/' }
$allTests = @($universe | Where-Object { (& $isTest $_) -and -not (& $inFixtures $_) } | Sort-Object)

# No changed file forces a full run: main CI runs every test after each merge.

$seeds = @($changed | Where-Object { $_ -like 'scripts/*' -or $_ -notmatch '\.md$' } | Sort-Object)
$tests = @()

if ($forceReason) {
    $tests = $allTests
}
else {
    # ---- upward closure --------------------------------------------------------------
    $textCache = @{}
    # Code only (.ps1/.psm1) propagates; data files (.psd1/.json/.md) can seed but never spread.
    $scriptFiles = @($universe | Where-Object {
            $_ -match '\.(ps1|psm1)$' -and -not (& $isTest $_) -and -not (& $inFixtures $_)
        })
    $impacted = [System.Collections.Generic.HashSet[string]]::new()
    $queue = [System.Collections.Generic.Queue[string]]::new()
    foreach ($s in $seeds) {
        if (-not (& $isTest $s) -and $impacted.Add($s)) { $queue.Enqueue($s) }
    }
    foreach ($s in $scriptFiles) { $textCache[$s] = Get-RefText (Join-Path $Root $s) }
    while ($queue.Count) {
        $cur = $queue.Dequeue()
        $pats = Get-MatchPatterns $cur
        foreach ($s in $scriptFiles) {
            if ($impacted.Contains($s)) { continue }
            if (Test-TextHasPattern $textCache[$s] $pats) { [void]$impacted.Add($s); $queue.Enqueue($s); Write-Verbose "via: $s -> $cur" }
        }
    }

    # ---- tests selected --------------------------------------------------------------
    $picked = [System.Collections.Generic.HashSet[string]]::new()
    $testSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$allTests)
    foreach ($s in $seeds) { if ($testSet.Contains($s)) { [void]$picked.Add($s) } }

    $impactedBase = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($i in $impacted) {
        if ($i -match '\.ps1$') { [void]$impactedBase.Add([System.IO.Path]::GetFileNameWithoutExtension($i)) }
    }
    $allPats = @($impacted | ForEach-Object { Get-MatchPatterns $_ } | Select-Object -Unique)
    foreach ($t in $allTests) {
        if ($picked.Contains($t)) { continue }
        $name = ($t -split '/')[-1] -replace '\.Tests\.ps1$', ''
        if ($impactedBase.Contains($name)) { [void]$picked.Add($t); continue }
        if ($allPats.Count -and (Test-TextHasPattern (Get-RefText (Join-Path $Root $t)) $allPats)) {
            [void]$picked.Add($t)
        }
    }
    foreach ($s in $seeds) {
        $fx = [regex]::Match($s, '^(?:(.*?)/)?fixtures/')
        if ($fx.Success) {
            $parent = $fx.Groups[1].Value
            foreach ($t in $allTests) {
                $dir = if ($t.Contains('/')) { $t.Substring(0, $t.LastIndexOf('/')) } else { '' }
                if ($dir -eq $parent) { [void]$picked.Add($t) }
            }
        }
    }
    $contract = 'scripts/Scripts.Contract.Tests.ps1'
    if (@($seeds | Where-Object { $_ -like 'scripts/*' -and $_ -match '\.ps1$' }).Count -and $testSet.Contains($contract)) {
        [void]$picked.Add($contract)
    }
    $tests = @($picked | Sort-Object)
}

$isAll = [bool]$forceReason
$tests = @($tests | ForEach-Object { ConvertTo-RelPath $_ } | Sort-Object)

if ($GitHubOutput -and $env:GITHUB_OUTPUT) {
    foreach ($t in $tests) { if ($t -match '\s') { throw "test path contains whitespace: $t" } }
    $lines = "all=$($isAll.ToString().ToLowerInvariant())`ncount=$($tests.Count)`ntests=$($tests -join ' ')`n"
    [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $lines)
}

if ($Json) {
    [pscustomobject]@{
        all    = $isAll
        reason = $forceReason
        base   = $baseLabel
        seeds  = @($seeds)
        tests  = @($tests)
    } | ConvertTo-Json -Depth 4
    exit 0
}

if ($isAll) { Write-Output "[INFO] run all tests: $forceReason" }
Write-Output "[INFO] base: $(if ($baseLabel) { $baseLabel } else { '(none)' }); $($seeds.Count) seed file(s)"
foreach ($s in $seeds) { Write-Output "  seed: $s" }
if (-not $tests.Count) {
    Write-Output '[INFO] no Pester tests affected'
    exit 0
}
Write-Output "Tests ($($tests.Count)):"
foreach ($t in $tests) { Write-Output "  $t" }
if (-not $Run) { exit 0 }

# A child pwsh: Pester cannot run nested in a session that is already inside a Pester run.
$pester = Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version.Major -ge 5 } | Select-Object -First 1
if (-not $pester) {
    Write-Output '[WARN] Pester 5 is not installed (Install-Module Pester -MinimumVersion 5.0); affected tests skipped. CI still runs them.'
    exit 0
}
$quoted = @($tests | ForEach-Object { "'" + ((Join-Path $Root $_) -replace "'", "''") + "'" }) -join ','
# Inside a git hook, GIT_DIR and friends point at the repo being pushed. Tests that build a
# temp repo would then run git init/config/commit against that repo instead.
$gitRepoVars = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_PREFIX', 'GIT_COMMON_DIR',
    'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_QUARANTINE_PATH', 'GIT_NAMESPACE'
$clearGit = @($gitRepoVars | ForEach-Object { "Remove-Item Env:$_ -ErrorAction SilentlyContinue" }) -join '; '
$cmd = "$clearGit; Import-Module Pester -MinimumVersion 5.0; `$r = Invoke-Pester -Path @($quoted) -Output Minimal -PassThru; " +
    "if (`$r.FailedCount -gt 0 -or `$r.FailedContainersCount -gt 0) { exit 1 }; exit 0"
& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $cmd
if ($LASTEXITCODE -ne 0) {
    Write-Output "[FAIL] affected Pester tests failed ($($tests.Count) file(s))."
    exit 1
}
Write-Output "[PASS] affected Pester tests passed ($($tests.Count) file(s))."
exit 0
