#Requires -Version 7
#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5 tests for Assert-DocBudget.ps1 over a minimal temp doc tree.
#>

BeforeAll {
    $script:Script = Join-Path $PSScriptRoot 'Assert-DocBudget.ps1'

    function New-BudgetRoot([string]$Name) {
        $root = Join-Path $TestDrive $Name
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        return $root
    }
    function Write-Lines([string]$Root, [string]$Rel, [int]$Count) {
        $path = Join-Path $Root $Rel
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        Set-Content -LiteralPath $path -Value (1..$Count | ForEach-Object { 'line' }) -Encoding UTF8
    }
    function Invoke-Budget([string]$Root, [string[]]$Extra = @()) {
        $out = & pwsh -NoProfile -File $script:Script -Root $Root @Extra 2>&1
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out | Out-String) }
    }
}

Describe 'Assert-DocBudget' {
    It 'passes an empty tree' {
        $r = Invoke-Budget (New-BudgetRoot 'empty')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '\[PASS\] Doc budget'
    }

    It 'passes files exactly at their budget' {
        $root = New-BudgetRoot 'edge'
        Write-Lines $root 'commands/a.md' 40
        Write-Lines $root 'rules/a.mdc' 120
        Write-Lines $root '_shared/a.md' 150
        $r = Invoke-Budget $root
        $r.Code | Should -Be 0
        $r.Text | Should -Match '3 file\(s\) checked|file\(s\) checked'
    }

    It 'fails a command doc over 40 lines and names file, lines, budget and overage' {
        $root = New-BudgetRoot 'cmd'
        Write-Lines $root 'commands/big.md' 41
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match '\[FAIL\] Doc budget: 1 file\(s\) over budget'
        $r.Text | Should -Match 'commands/big\.md\s+41 lines\s+\(budget 40, over by 1\)'
    }

    It 'fails a rule over 120 lines and a _shared doc over 150 lines' {
        $root = New-BudgetRoot 'multi'
        Write-Lines $root 'rules/r.mdc' 121
        Write-Lines $root '_shared/s.md' 160
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match '2 file\(s\) over budget'
        $r.Text | Should -Match 'rules/r\.mdc'
        $r.Text | Should -Match '_shared/s\.md'
    }

    It 'lists the largest overage first' {
        $root = New-BudgetRoot 'sort'
        Write-Lines $root 'commands/small.md' 41
        Write-Lines $root 'commands/huge.md' 90
        $r = Invoke-Budget $root
        $r.Text.IndexOf('huge.md') | Should -BeLessThan $r.Text.IndexOf('small.md')
    }

    It 'checks SKILL.md in nested skill folders against 500 lines' {
        $root = New-BudgetRoot 'skill'
        Write-Lines $root 'skills/x/SKILL.md' 501
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'skills/x/SKILL\.md\s+501 lines\s+\(budget 500, over by 1\)'
    }

    It 'gives adapters/claude/model-usage.md its own 70-line budget but exempts other adapter docs' {
        $root = New-BudgetRoot 'adapters'
        Write-Lines $root 'adapters/claude/other.md' 300
        Write-Lines $root 'adapters/claude/model-usage.md' 70
        (Invoke-Budget $root).Code | Should -Be 0
        Write-Lines $root 'adapters/claude/model-usage.md' 71
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'adapters/claude/model-usage\.md\s+71 lines\s+\(budget 70, over by 1\)'
        $r.Text | Should -Not -Match 'other\.md'
    }

    It 'checks environment cards in subfolders such as integrations/ against 120 lines' {
        $root = New-BudgetRoot 'envsub'
        Write-Lines $root 'environments/integrations/ok.md' 120
        (Invoke-Budget $root).Code | Should -Be 0
        Write-Lines $root 'environments/integrations/big.md' 121
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'environments/integrations/big\.md\s+121 lines\s+\(budget 120, over by 1\)'
    }

    It 'ignores excluded docs such as environments/README.md and commands/_README.md' {
        $root = New-BudgetRoot 'excluded'
        Write-Lines $root 'environments/README.md' 500
        Write-Lines $root 'commands/_README.md' 500
        Write-Lines $root 'README.md' 500
        (Invoke-Budget $root).Code | Should -Be 0
    }

    It 'flags a skill reference over 1500 words and honors a Slices heading' {
        $root = New-BudgetRoot 'words'
        $big = Join-Path $root 'skills/x/references/big.md'
        New-Item -ItemType Directory -Path (Split-Path $big -Parent) -Force | Out-Null
        Set-Content -LiteralPath $big -Value ((1..1501 | ForEach-Object { 'w' }) -join ' ') -Encoding UTF8
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'skills/x/references/big\.md\s+1501 words\s+\(budget 1500, over by 1\)'
        Set-Content -LiteralPath $big -Value ("## Slices`n" + ((1..1501 | ForEach-Object { 'w' }) -join ' ')) -Encoding UTF8
        (Invoke-Budget $root).Code | Should -Be 0
    }

    It '-WarnOnly prints WARN with the same violations but exits 0' {
        $root = New-BudgetRoot 'warn'
        Write-Lines $root 'commands/big.md' 99
        $r = Invoke-Budget $root @('-WarnOnly')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '\[WARN\] Doc budget: 1 file\(s\) over budget'
        $r.Text | Should -Match 'commands/big\.md'
        $r.Text | Should -Not -Match '\[FAIL\]'
    }

    It '-Report prints the always-loaded word counts' {
        $root = New-BudgetRoot 'report'
        Set-Content -LiteralPath (Join-Path $root 'AGENTS.md') -Value 'one two three' -Encoding UTF8
        $r = Invoke-Budget $root @('-Report')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'Always-loaded words per IDE \(cap 1500\)'
        $r.Text | Should -Match 'Codex\s+3 words'
    }

    It 'flags an always-loaded set over 1500 words' {
        $root = New-BudgetRoot 'always'
        Set-Content -LiteralPath (Join-Path $root 'AGENTS.md') -Value ((1..1501 | ForEach-Object { 'w' }) -join ' ') -Encoding UTF8
        $r = Invoke-Budget $root
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'always-loaded set \(Codex\)'
    }

    It 'only reads: the tree is unchanged after a run' {
        $root = New-BudgetRoot 'ro'
        Write-Lines $root 'commands/big.md' 50
        $before = @(Get-ChildItem -LiteralPath $root -Recurse -File | ForEach-Object { '{0}:{1}' -f $_.FullName, $_.Length })
        Invoke-Budget $root | Out-Null
        @(Get-ChildItem -LiteralPath $root -Recurse -File | ForEach-Object { '{0}:{1}' -f $_.FullName, $_.Length }) | Should -Be $before
    }
}
