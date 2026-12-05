#Requires -Version 7
#Requires -Modules Pester
<#
.SYNOPSIS
    Pester 5 tests for Select-ImpactedTests.ps1 (CI runs only the Pester files a change can reach).

.DESCRIPTION
    One git repo per Describe (process starts are what make Windows CI slow): a base commit
    published as origin/main with a tiny scripts/ tree, and each test makes its change, runs
    the selector in-process, then resets the work tree. CI sets GITHUB_BASE_REF and friends,
    so every run clears them first.
    Run: Invoke-Pester ./scripts/ticket/Select-ImpactedTests.Tests.ps1 -Output Detailed
#>

BeforeAll {
    $script:Sel = Join-Path $PSScriptRoot 'Select-ImpactedTests.ps1'
    # Repos live under the gitignored tmp/ (ThreatLocker blocks reading .ps1 files in %TEMP%).
    $script:Work = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "tmp/select-impacted-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:Work -Force | Out-Null
    $script:EnvNames = @('GITHUB_ACTIONS', 'GITHUB_BASE_REF', 'DOCSYNC_BASE', 'GITHUB_OUTPUT')
    $script:SavedEnv = @{}
    foreach ($n in $script:EnvNames) {
        $script:SavedEnv[$n] = [Environment]::GetEnvironmentVariable($n)
        [Environment]::SetEnvironmentVariable($n, $null)
    }

    function Invoke-Git([string]$Repo, [string[]]$GitArgs) {
        & git -C $Repo -c user.email=t@example.com -c user.name=t @GitArgs 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed" }
    }
    function Write-File([string]$Repo, [string]$Rel, [string]$Text) {
        $p = Join-Path $Repo $Rel
        New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
        Set-Content -LiteralPath $p -Value $Text -Encoding UTF8
    }
    function New-SelRepo([string]$Name) {
        $repo = Join-Path $script:Work $Name
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        Invoke-Git $repo @('init', '-q', '-b', 'main')
        Write-File $repo 'scripts/lib/Lib.ps1' '# lib v1'
        Write-File $repo 'scripts/Alpha.ps1' '. "$PSScriptRoot/lib/Lib.ps1"'
        Write-File $repo 'scripts/Beta.ps1' '& pwsh -File "$PSScriptRoot/Alpha.ps1"'
        Write-File $repo 'scripts/Lonely.ps1' '# see README.md'
        Write-File $repo 'scripts/Alpha.Tests.ps1' '# alpha test'
        Write-File $repo 'scripts/Beta.Tests.ps1' '# beta test'
        Write-File $repo 'scripts/Unpaired.Tests.ps1' '$x = ''Lib.ps1'''
        Write-File $repo 'scripts/Joiner.ps1' '. (Join-Path $PSScriptRoot ''Lib.ps1'')'
        Write-File $repo 'scripts/Joiner.Tests.ps1' '# joiner test'
        Write-File $repo 'scripts/Commented.ps1' '# calls Lib.ps1 (comment only)'
        Write-File $repo 'scripts/Commented.Tests.ps1' '<# mentions Lib.ps1 #> # and Commented'
        Write-File $repo 'scripts/Reader.ps1' 'Import-PowerShellDataFile ''data.psd1'''
        Write-File $repo 'scripts/Reader.Tests.ps1' '# reader test'
        Write-File $repo 'scripts/data.psd1' '@{ Anchor = ''Lib.ps1'' }'
        Write-File $repo 'scripts/Scripts.Contract.Tests.ps1' '# contract'
        Write-File $repo 'scripts/ticket/lib/Pair.ps1' '# pair v1'
        Write-File $repo 'scripts/ticket/Pair.Tests.ps1' '# pair test'
        Write-File $repo 'scripts/ticket/Other.Tests.ps1' '# other test'
        Write-File $repo 'scripts/ticket/fixtures/sample.json' '{}'
        Write-File $repo 'scripts/README.md' '# readme'
        Write-File $repo 'docs/guide.md' '# guide'
        Write-File $repo 'profile.json' '{}'
        Invoke-Git $repo @('add', '-A')
        Invoke-Git $repo @('commit', '-q', '-m', 'base')
        Invoke-Git $repo @('update-ref', 'refs/remotes/origin/main', 'HEAD')
        return $repo
    }
    function Reset-SelRepo([string]$Repo) {
        Invoke-Git $Repo @('reset', '-q', '--hard')
        Invoke-Git $Repo @('clean', '-fdq')
    }
    function Get-Selection([string]$Repo) {
        $raw = & $script:Sel -Root $Repo -Base 'origin/main' -Json
        return ($raw -join "`n") | ConvertFrom-Json
    }
}

AfterAll {
    Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($n in $script:EnvNames) { [Environment]::SetEnvironmentVariable($n, $script:SavedEnv[$n]) }
}

Describe 'Select-ImpactedTests selection' {
    BeforeAll { $script:Repo = New-SelRepo 'sel' }
    AfterEach { Reset-SelRepo $script:Repo }

    It 'selects nothing and is not all when nothing changed' {
        $r = Get-Selection $script:Repo
        $r.all | Should -BeFalse
        @($r.tests).Count | Should -Be 0
    }

    It 'pairs a test with a script by base name across folders' {
        Write-File $script:Repo 'scripts/ticket/lib/Pair.ps1' '# pair v2'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Contain 'scripts/ticket/Pair.Tests.ps1'
        @($r.tests) | Should -Not -Contain 'scripts/ticket/Other.Tests.ps1'
    }

    It 'ripples one hop to a script that dot-sources the changed one' {
        Write-File $script:Repo 'scripts/Alpha.ps1' '. "$PSScriptRoot/lib/Lib.ps1" # v2'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Contain 'scripts/Alpha.Tests.ps1'
        @($r.tests) | Should -Contain 'scripts/Beta.Tests.ps1'
        @($r.tests) | Should -Not -Contain 'scripts/Unpaired.Tests.ps1'
    }

    It 'ripples two hops and picks an unpaired test that names the lib' {
        Write-File $script:Repo 'scripts/lib/Lib.ps1' '# lib v2'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Be @(
            'scripts/Alpha.Tests.ps1', 'scripts/Beta.Tests.ps1', 'scripts/Joiner.Tests.ps1',
            'scripts/Scripts.Contract.Tests.ps1', 'scripts/Unpaired.Tests.ps1')
    }

    It 'ignores a comment-only mention' {
        Write-File $script:Repo 'scripts/lib/Lib.ps1' '# lib v3'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Not -Contain 'scripts/Commented.Tests.ps1'
    }

    It 'does not propagate through a .psd1 that names the changed script' {
        Write-File $script:Repo 'scripts/lib/Lib.ps1' '# lib v4'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Not -Contain 'scripts/Reader.Tests.ps1'
    }

    It 'lets a changed .psd1 seed the script that reads it' {
        Write-File $script:Repo 'scripts/data.psd1' '@{ Anchor = 2 }'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Contain 'scripts/Reader.Tests.ps1'
    }

    It 'follows a string-literal Join-Path dot-source' {
        Write-File $script:Repo 'scripts/lib/Lib.ps1' '# lib v5'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Contain 'scripts/Joiner.Tests.ps1'
    }

    It 'adds the Contract test when a .ps1 under scripts changes' {
        Write-File $script:Repo 'scripts/Lonely.ps1' '# lonely v2'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Be @('scripts/Scripts.Contract.Tests.ps1')
    }

    It 'matches a .md seed by path only' {
        Write-File $script:Repo 'scripts/README.md' '# readme v2'
        $r = Get-Selection $script:Repo
        @($r.seeds) | Should -Contain 'scripts/README.md'
        @($r.tests).Count | Should -Be 0
    }

    It 'selects nothing for a docs-only change' {
        Write-File $script:Repo 'docs/guide.md' '# guide v2'
        $r = Get-Selection $script:Repo
        $r.all | Should -BeFalse
        @($r.seeds).Count | Should -Be 0
        @($r.tests).Count | Should -Be 0
    }

    It 'treats a non-md file outside scripts as a seed matched by name' {
        Write-File $script:Repo 'scripts/Lonely.ps1' '$x = ''profile.json'''
        Invoke-Git $script:Repo @('commit', '-qam', 'ref profile')
        Invoke-Git $script:Repo @('update-ref', 'refs/remotes/origin/main', 'HEAD')
        Write-File $script:Repo 'profile.json' '{"a":1}'
        $r = Get-Selection $script:Repo
        @($r.seeds) | Should -Contain 'profile.json'
        @($r.tests).Count | Should -Be 0
        Invoke-Git $script:Repo @('reset', '-q', '--hard')
    }

    It 'selects every test beside a changed fixtures folder' {
        Write-File $script:Repo 'scripts/ticket/fixtures/sample.json' '{"a":1}'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Be @('scripts/ticket/Other.Tests.ps1', 'scripts/ticket/Pair.Tests.ps1')
    }

    It 'counts a deleted file as a seed' {
        Remove-Item -LiteralPath (Join-Path $script:Repo 'scripts/lib/Lib.ps1')
        $r = Get-Selection $script:Repo
        @($r.seeds) | Should -Contain 'scripts/lib/Lib.ps1'
        @($r.tests) | Should -Contain 'scripts/Alpha.Tests.ps1'
        @($r.tests) | Should -Contain 'scripts/Beta.Tests.ps1'
    }

    It 'selects a changed test file itself' {
        Write-File $script:Repo 'scripts/ticket/Other.Tests.ps1' '# other v2'
        $r = Get-Selection $script:Repo
        @($r.tests) | Should -Contain 'scripts/ticket/Other.Tests.ps1'
    }
}

Describe 'Select-ImpactedTests run-all triggers' {
    BeforeAll { $script:Repo = New-SelRepo 'force' }
    AfterEach { Reset-SelRepo $script:Repo }

    # main CI runs the full suite after every merge, so no changed file forces a full run on a
    # PR or a local push (a forced run made a push of this kind take ~25 minutes).
    It 'does not run all when <Path> changes' -ForEach @(
        @{ Path = '.github/workflows/doc-budget.yml' }
        @{ Path = 'PSScriptAnalyzerSettings.psd1' }
    ) {
        Write-File $script:Repo $Path '# changed'
        $r = Get-Selection $script:Repo
        $r.all | Should -BeFalse
        @($r.tests).Count | Should -Be 0
    }

    It 'runs only its own test (and the contract test) when the selector changes' {
        Write-File $script:Repo 'scripts/ticket/Select-ImpactedTests.ps1' '# changed'
        Write-File $script:Repo 'scripts/ticket/Select-ImpactedTests.Tests.ps1' '# changed test'
        $r = Get-Selection $script:Repo
        $r.all | Should -BeFalse
        @($r.tests) | Should -Be @('scripts/Scripts.Contract.Tests.ps1', 'scripts/ticket/Select-ImpactedTests.Tests.ps1')
    }

    It 'runs all with -All' {
        $r = (& $script:Sel -Root $script:Repo -Base 'origin/main' -All -Json) -join "`n" | ConvertFrom-Json
        $r.all | Should -BeTrue
        $r.reason | Should -Be '-All passed'
    }

    It 'runs all when no base ref resolves' {
        Invoke-Git $script:Repo @('update-ref', '-d', 'refs/remotes/origin/main')
        try {
            $r = (& $script:Sel -Root $script:Repo -Base 'nope/none' -Json) -join "`n" | ConvertFrom-Json
            $r.all | Should -BeTrue
            $r.reason | Should -Match 'no base ref'
        }
        finally { Invoke-Git $script:Repo @('update-ref', 'refs/remotes/origin/main', 'HEAD') }
    }
}

Describe 'Select-ImpactedTests -Run' {
    BeforeAll {
        $script:Repo = New-SelRepo 'run'
        Write-File $script:Repo 'scripts/Alpha.Tests.ps1' 'Describe ''alpha'' { It ''passes'' { 1 | Should -Be 1 } }'
        Invoke-Git $script:Repo @('add', '-A')
        Invoke-Git $script:Repo @('commit', '-q', '-m', 'real alpha test')
        Invoke-Git $script:Repo @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    }
    AfterEach { Reset-SelRepo $script:Repo }

    It 'exits 0 without running Pester when nothing is selected' {
        $out = & $script:Sel -Root $script:Repo -Base 'origin/main' -Run
        $LASTEXITCODE | Should -Be 0
        ($out -join "`n") | Should -Match 'no Pester tests affected'
    }

    It 'runs the selected files and exits 0 when they pass' {
        Write-File $script:Repo 'scripts/Alpha.ps1' '# alpha v2'
        $out = & $script:Sel -Root $script:Repo -Base 'origin/main' -Run
        $LASTEXITCODE | Should -Be 0
        ($out -join "`n") | Should -Match '\[PASS\] affected Pester tests passed'
    }

    It 'does not pass GIT_DIR to the tests it runs (a git hook sets it)' {
        Write-File $script:Repo 'scripts/Alpha.Tests.ps1' 'Describe ''alpha'' { It ''sees no GIT_DIR'' { $env:GIT_DIR | Should -BeNullOrEmpty } }'
        $env:GIT_DIR = Join-Path $script:Repo '.git'
        try {
            $out = & $script:Sel -Root $script:Repo -Base 'origin/main' -Run
            $LASTEXITCODE | Should -Be 0
            ($out -join "`n") | Should -Match '\[PASS\]'
        }
        finally { Remove-Item Env:GIT_DIR -ErrorAction SilentlyContinue }
    }

    It 'exits 1 when a selected test fails' {
        Write-File $script:Repo 'scripts/Alpha.Tests.ps1' 'Describe ''alpha'' { It ''fails'' { 1 | Should -Be 2 } }'
        $out = & $script:Sel -Root $script:Repo -Base 'origin/main' -Run
        $LASTEXITCODE | Should -Be 1
        ($out -join "`n") | Should -Match '\[FAIL\] affected Pester tests failed'
    }
}

Describe 'Select-ImpactedTests output' {
    BeforeAll { $script:Repo = New-SelRepo 'out' }
    AfterEach { Reset-SelRepo $script:Repo; [Environment]::SetEnvironmentVariable('GITHUB_OUTPUT', $null) }

    It 'emits the -Json shape' {
        Write-File $script:Repo 'scripts/ticket/lib/Pair.ps1' '# pair v2'
        $r = Get-Selection $script:Repo
        @($r.PSObject.Properties.Name) | Should -Be @('all', 'reason', 'base', 'seeds', 'tests')
        $r.base | Should -Be 'origin/main'
        $r.reason | Should -Be ''
    }

    It 'prints the empty-result message in the default view' {
        $out = (& $script:Sel -Root $script:Repo -Base 'origin/main') -join "`n"
        $out | Should -Match '\[INFO\] no Pester tests affected'
    }

    It 'appends all, count, and tests lines with -GitHubOutput' {
        $gh = Join-Path $TestDrive 'gh-output.txt'
        [Environment]::SetEnvironmentVariable('GITHUB_OUTPUT', $gh)
        Write-File $script:Repo 'scripts/Lonely.ps1' '# lonely v2'
        & $script:Sel -Root $script:Repo -Base 'origin/main' -GitHubOutput | Out-Null
        $lines = @(Get-Content -LiteralPath $gh)
        $lines | Should -Contain 'all=false'
        $lines | Should -Contain 'count=1'
        $lines | Should -Contain 'tests=scripts/Scripts.Contract.Tests.ps1'
    }
}
