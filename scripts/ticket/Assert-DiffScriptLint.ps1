#Requires -Version 7

<#
.SYNOPSIS
    Fail when a changed PowerShell or Azure Pipelines YAML line trips a SonarCloud rule a local check can catch.

.DESCRIPTION
    Changed-line lint for scripts and pipelines. Born from a pipeline change under .azuredevops/
    that drew 21 SonarCloud PR threads. It diffs the working tree (committed, uncommitted and
    untracked) against the merge-base with the base branch, or only the index with -Staged, and reports:

      powershelldre:S8677  A function that contains a changed line calls Write-Host and its name does not
                           start with Show-. Use Write-Output/Write-Information, or name it Show-*.
      powershelldre:S3776  Cognitive complexity above 15 in a function that contains a changed line.
      azurepipelines:S7637 A changed YAML line `task: Name@3` (major-only version pin).
      PSSA-<Rule>          PSScriptAnalyzer findings on changed lines, only when the module is installed
                           AND the repo has a PSScriptAnalyzerSettings.psd1 at its root (else skipped).

    PowerShell rules use the language AST, not regex. The S3776 count is an approximation of Sonar's
    cognitive complexity: +1 plus the nesting level for if, switch, for, foreach, while, do-while/until,
    catch and the ternary operator; +1 (no nesting) for each elseif and else; +1 for each run of the same
    logical operator (-and/-or/-xor, &&/||) in one expression; nesting grows inside those bodies and
    inside nested script blocks. try/finally, recursion and break/continue labels add nothing. A nested
    function is scored on its own, not in its parent. The threshold is 15 (flag above it).

    Suppress a reviewed hit with a trailing `# lint-ok: <reason>` on the reported line (for S8677 the
    function line or the Write-Host line). A suppression without a reason does not count.

.PARAMETER RepoPath
    Git root of the product repo clone to scan.

.PARAMETER Base
    Base branch name. origin/<Base> is used when it exists, otherwise <Base>. Default main.

.PARAMETER Staged
    Scan only staged changes (index vs HEAD); untracked files are ignored.

.PARAMETER Json
    Emit { pass, hits[] } JSON; each hit is { path, line, rule, message }.

.EXAMPLE
    pwsh ./scripts/ticket/Assert-DiffScriptLint.ps1 -RepoPath C:\source\repos\MyApp -Base main
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoPath,
    [string]$Base = 'main',
    [switch]$Staged,
    [switch]$Json
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:CogLimit = 15

function Get-LintAddedLineMap {
    param([string]$DiffText)
    $map = @{}
    $file = $null
    foreach ($line in ($DiffText -split "`r?`n")) {
        if ($line -match '^diff --git a/.+ b/(.+)$') {
            $file = ($Matches[1] -replace '\\', '/')
            if (-not $map.ContainsKey($file)) { $map[$file] = [System.Collections.Generic.HashSet[int]]::new() }
            continue
        }
        if (-not $file) { continue }
        if ($line -notmatch '^@@ -\d+(?:,\d+)? \+(?<start>\d+)(?:,(?<count>\d+))? @@') { continue }
        $start = [int]$Matches['start']
        $count = 1
        if ($Matches['count']) { $count = [int]$Matches['count'] }
        for ($i = 0; $i -lt $count; $i++) { [void]$map[$file].Add($start + $i) }
    }
    return $map
}

function Test-LintOk {
    param([string[]]$Lines, [int]$Line)
    if ($Line -lt 1 -or $Line -gt $Lines.Count) { return $false }
    return ($Lines[$Line - 1] -match '#\s*lint-ok:\s*\S')
}

function Get-LintLogicalCount {
    # Runs of the same logical operator inside one -and/-or expression tree (left-assoc, in order).
    param($Ast)
    $ops = [System.Collections.Generic.List[string]]::new()
    $collect = $null
    $collect = {
        param($n)
        if ($n -is [System.Management.Automation.Language.BinaryExpressionAst] -and $n.Operator -in 'And', 'Or', 'Xor') {
            & $collect $n.Left
            $ops.Add([string]$n.Operator)
            & $collect $n.Right
        }
    }
    & $collect $Ast
    $count = 0
    $prev = ''
    foreach ($o in $ops) { if ($o -ne $prev) { $count++; $prev = $o } }
    return $count
}

function Get-LintChainCount {
    # Runs of the same &&/|| operator in one pipeline chain.
    param($Ast)
    $ops = [System.Collections.Generic.List[string]]::new()
    $collect = $null
    $collect = {
        param($n)
        if ($n -is [System.Management.Automation.Language.PipelineChainAst]) {
            & $collect $n.LhsPipelineChain
            $ops.Add([string]$n.Operator)
        }
    }
    & $collect $Ast
    $count = 0
    $prev = ''
    foreach ($o in $ops) { if ($o -ne $prev) { $count++; $prev = $o } }
    return $count
}

function Get-LintChild {
    param($Ast)
    return @($Ast.FindAll({ param($n) [object]::ReferenceEquals($n.Parent, $Ast) }, $false))
}

function Get-LintCognitive {
    # Approximate Sonar cognitive complexity of $Ast at $Nesting; nested functions are skipped.
    param($Ast, [int]$Nesting)
    $total = 0
    if ($Ast -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Nesting -ge 0 -and $script:CogRoot -and -not [object]::ReferenceEquals($Ast, $script:CogRoot)) { return 0 }

    if ($Ast -is [System.Management.Automation.Language.IfStatementAst]) {
        for ($i = 0; $i -lt $Ast.Clauses.Count; $i++) {
            $total += 1
            if ($i -eq 0) { $total += $Nesting }
            $total += Get-LintCognitive $Ast.Clauses[$i].Item1 $Nesting
            $total += Get-LintCognitive $Ast.Clauses[$i].Item2 ($Nesting + 1)
        }
        if ($Ast.ElseClause) { $total += 1 + (Get-LintCognitive $Ast.ElseClause ($Nesting + 1)) }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.SwitchStatementAst]) {
        $total += 1 + $Nesting
        $total += Get-LintCognitive $Ast.Condition $Nesting
        foreach ($c in $Ast.Clauses) {
            $total += Get-LintCognitive $c.Item1 ($Nesting + 1)
            $total += Get-LintCognitive $c.Item2 ($Nesting + 1)
        }
        if ($Ast.Default) { $total += Get-LintCognitive $Ast.Default ($Nesting + 1) }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.LoopStatementAst] -or $Ast -is [System.Management.Automation.Language.CatchClauseAst]) {
        $total += 1 + $Nesting
        foreach ($c in (Get-LintChild $Ast)) { $total += Get-LintCognitive $c ($Nesting + 1) }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.TernaryExpressionAst]) {
        $total += 1 + $Nesting
        foreach ($c in (Get-LintChild $Ast)) { $total += Get-LintCognitive $c ($Nesting + 1) }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
        foreach ($c in (Get-LintChild $Ast)) { $total += Get-LintCognitive $c ($Nesting + 1) }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.BinaryExpressionAst] -and $Ast.Operator -in 'And', 'Or', 'Xor') {
        $total += Get-LintLogicalCount $Ast
        # Walk the operands that are not themselves part of the same logical tree.
        $stack = [System.Collections.Generic.Stack[object]]::new()
        $stack.Push($Ast)
        while ($stack.Count -gt 0) {
            $n = $stack.Pop()
            foreach ($side in @($n.Left, $n.Right)) {
                if ($side -is [System.Management.Automation.Language.BinaryExpressionAst] -and $side.Operator -in 'And', 'Or', 'Xor') { $stack.Push($side) }
                else { $total += Get-LintCognitive $side $Nesting }
            }
        }
        return $total
    }
    if ($Ast -is [System.Management.Automation.Language.PipelineChainAst]) {
        $total += Get-LintChainCount $Ast
        $stack = [System.Collections.Generic.Stack[object]]::new()
        $stack.Push($Ast)
        while ($stack.Count -gt 0) {
            $n = $stack.Pop()
            if ($n -is [System.Management.Automation.Language.PipelineChainAst]) {
                $stack.Push($n.LhsPipelineChain)
                $total += Get-LintCognitive $n.RhsPipeline $Nesting
            }
            else { $total += Get-LintCognitive $n $Nesting }
        }
        return $total
    }
    foreach ($c in (Get-LintChild $Ast)) { $total += Get-LintCognitive $c $Nesting }
    return $total
}

function Get-LintFunctionCognitive {
    param($Func)
    $script:CogRoot = $Func
    $sum = 0
    foreach ($c in (Get-LintChild $Func.Body)) { $sum += Get-LintCognitive $c 0 }
    return $sum
}

function Test-LintInRange {
    param($Added, [int]$Start, [int]$End)
    if ($null -eq $Added) { return $true }
    for ($i = $Start; $i -le $End; $i++) { if ($Added.Contains($i)) { return $true } }
    return $false
}

function Get-LintPowerShellHit {
    param([string]$Path, [string]$Text, $Added)
    $hits = [System.Collections.Generic.List[object]]::new()
    $lines = [string[]]($Text -split "`r?`n")
    $tokens = $null
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errs)
    $funcs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($f in $funcs) {
        if (-not (Test-LintInRange -Added $Added -Start $f.Extent.StartLineNumber -End $f.Extent.EndLineNumber)) { continue }
        $defLine = $f.Extent.StartLineNumber
        if ($f.Name -notlike 'Show-*') {
            # Own Write-Host calls only: not those of a nested function.
            $calls = @($f.Body.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-Host'
                    }, $true) | Where-Object {
                    $owner = $_.Parent
                    while ($owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
                    [object]::ReferenceEquals($owner, $f)
                })
            if ($calls.Count -gt 0) {
                $ok = (Test-LintOk $lines $defLine) -or (@($calls | Where-Object { Test-LintOk $lines $_.Extent.StartLineNumber }).Count -eq $calls.Count)
                $hits.Add([pscustomobject]@{
                        path = $Path; line = $defLine; rule = 'powershelldre:S8677'; suppressed = $ok
                        message = "function '$($f.Name)' calls Write-Host; rename it with the Show- verb or use Write-Output/Write-Information"
                    })
            }
        }
        $cog = Get-LintFunctionCognitive $f
        if ($cog -gt $script:CogLimit) {
            $hits.Add([pscustomobject]@{
                    path = $Path; line = $defLine; rule = 'powershelldre:S3776'; suppressed = (Test-LintOk $lines $defLine)
                    message = "function '$($f.Name)' has cognitive complexity $cog (allowed $($script:CogLimit)); split it"
                })
        }
    }
    return $hits
}

function Get-LintYamlHit {
    param([string]$Path, [string]$Text, $Added)
    $hits = [System.Collections.Generic.List[object]]::new()
    $lines = [string[]]($Text -split "`r?`n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $n = $i + 1
        if ($null -ne $Added -and -not $Added.Contains($n)) { continue }
        if ($lines[$i] -notmatch '(^|\s)task:\s*\S+@\d+\s*(#.*)?$') { continue }
        $hits.Add([pscustomobject]@{
                path = $Path; line = $n; rule = 'azurepipelines:S7637'; suppressed = (Test-LintOk $lines $n)
                message = 'task pinned to a major version only; use a complete version such as @3.245.0'
            })
    }
    return $hits
}

function Get-LintAnalyzerHit {
    param([string]$Repo, [string]$Path, [string]$FullPath, $Added)
    $settings = Join-Path $Repo 'PSScriptAnalyzerSettings.psd1'
    if (-not (Test-Path -LiteralPath $settings)) { return @() }
    if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) { return @() }
    $lines = [string[]]((Get-Content -LiteralPath $FullPath -Raw) -split "`r?`n")
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @(Invoke-ScriptAnalyzer -Path $FullPath -Settings $settings -ErrorAction SilentlyContinue)) {
        if ($null -ne $Added -and -not $Added.Contains([int]$r.Line)) { continue }
        $out.Add([pscustomobject]@{
                path = $Path; line = [int]$r.Line; rule = "PSSA-$($r.RuleName)"; suppressed = (Test-LintOk $lines ([int]$r.Line))
                message = [string]$r.Message
            })
    }
    return $out
}

function Write-LintResult {
    param($Hits, [int]$Files, [int]$Suppressed)
    $list = @($Hits | ForEach-Object { [pscustomobject]@{ path = $_.path; line = $_.line; rule = $_.rule; message = $_.message } })
    $pass = ($list.Count -eq 0)
    if ($Json) {
        ConvertTo-Json -InputObject ([pscustomobject]@{ pass = $pass; hits = $list }) -Depth 4
    }
    else {
        foreach ($h in $list) { Write-Output ('{0}:{1} {2} {3}' -f $h.path, $h.line, $h.rule, $h.message) }
        if ($pass) { Write-Output "[PASS] no script lint hits on changed lines ($Files files)" }
        else { Write-Output "[FAIL] $($list.Count) script lint hit(s) on changed lines ($Files files)" }
        if ($Suppressed -gt 0) { Write-Output "       $Suppressed hit(s) suppressed by lint-ok" }
    }
    if ($pass) { exit 0 } else { exit 1 }
}

if (-not (Test-Path -LiteralPath $RepoPath)) { throw "Repo path not found: $RepoPath" }
$RepoPath = (Resolve-Path -LiteralPath $RepoPath).Path
$pathspecs = @('*.ps1', '*.psm1', '*.yml', '*.yaml')

$ErrorActionPreference = 'Continue' # git probes below report through $LASTEXITCODE
if ($Staged) {
    $diff = & git -C $RepoPath -c core.quotepath=false diff --cached -U0 --no-color --no-ext-diff -- @pathspecs 2>$null
    $untracked = @()
}
else {
    $baseRef = $null
    foreach ($candidate in @("origin/$Base", $Base)) {
        & git -C $RepoPath rev-parse --verify --quiet "$candidate^{commit}" 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $baseRef = $candidate; break }
    }
    if (-not $baseRef) { throw "No base commit for '$Base' in $RepoPath" }
    $mb = (& git -C $RepoPath merge-base $baseRef HEAD 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or -not $mb) { throw "merge-base failed for $baseRef in $RepoPath" }
    $diff = & git -C $RepoPath -c core.quotepath=false diff -U0 --no-color --no-ext-diff $mb -- @pathspecs 2>$null
    $untracked = @(& git -C $RepoPath -c core.quotepath=false ls-files --others --exclude-standard -- @pathspecs 2>$null)
}
$ErrorActionPreference = 'Stop'

$lineMap = Get-LintAddedLineMap -DiffText ($diff -join "`n")
$whole = @{}
foreach ($rel in $untracked) { if ($rel) { $whole[($rel -replace '\\', '/')] = $true } }
$files = @(@($lineMap.Keys) + @($whole.Keys) | Where-Object { $_ -match '\.(ps1|psm1|yml|yaml)$' } | Sort-Object -Unique)

$all = [System.Collections.Generic.List[object]]::new()
$scanned = 0
foreach ($rel in $files) {
    $full = [System.IO.Path]::GetFullPath((Join-Path $RepoPath $rel))
    $added = $null
    if (-not $whole.ContainsKey($rel)) { $added = $lineMap[$rel] }
    if ($Staged) {
        $text = (& git -C $RepoPath show ":$rel" 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0) { continue }
    }
    else {
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $text = Get-Content -LiteralPath $full -Raw
    }
    $scanned++
    if ($rel -match '\.(ps1|psm1)$') {
        foreach ($h in (Get-LintPowerShellHit -Path $rel -Text $text -Added $added)) { $all.Add($h) }
        if (-not $Staged) { foreach ($h in (Get-LintAnalyzerHit -Repo $RepoPath -Path $rel -FullPath $full -Added $added)) { $all.Add($h) } }
    }
    else {
        foreach ($h in (Get-LintYamlHit -Path $rel -Text $text -Added $added)) { $all.Add($h) }
    }
}
$kept = @($all | Where-Object { -not $_.suppressed } | Sort-Object path, line, rule)
$suppressed = @($all | Where-Object { $_.suppressed }).Count
Write-LintResult -Hits $kept -Files $scanned -Suppressed $suppressed
