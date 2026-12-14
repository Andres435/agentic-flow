#Requires -Version 7
#Requires -Modules Pester

BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Assert-DiffScriptLint.ps1'

    # ThreatLocker blocks reading .ps1 files under %TEMP%, so temp repos live in the gitignored tmp/.
    $script:TmpRoot = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path 'tmp' 'lint-tests' ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:TmpRoot -Force | Out-Null

    function script:Invoke-Git {
        param([string]$Repo, [string[]]$GitArgs)
        $out = & git -C $Repo @GitArgs 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $out" }
    }

    function script:New-TestRepo {
        param([hashtable]$BaseFiles)
        $repo = Join-Path $script:TmpRoot ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        Invoke-Git $repo @('init', '-q', '-b', 'main')
        Invoke-Git $repo @('config', 'user.email', 't@example.com')
        Invoke-Git $repo @('config', 'user.name', 'T')
        Invoke-Git $repo @('config', 'commit.gpgsign', 'false')
        Set-Content -LiteralPath (Join-Path $repo 'README.md') -Value 'x'
        foreach ($k in $BaseFiles.Keys) {
            $p = Join-Path $repo $k
            New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null
            Set-Content -LiteralPath $p -Value $BaseFiles[$k]
        }
        Invoke-Git $repo @('add', '-A')
        Invoke-Git $repo @('commit', '-q', '-m', 'base')
        Invoke-Git $repo @('checkout', '-q', '-b', 'feature')
        return $repo
    }

    # A git hook sets these; clear them for the whole file so temp repos are standalone.
    $script:SavedGit = @{}
    foreach ($n in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_PREFIX') {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($null -ne $v) { $script:SavedGit[$n] = $v }
        Remove-Item "Env:$n" -ErrorAction SilentlyContinue
    }

    function script:Invoke-Script {
        param([string]$Repo, [switch]$AsJson, [switch]$Staged)
        $a = @('-NoProfile', '-File', $script:ScriptPath, '-RepoPath', $Repo, '-Base', 'main')
        if ($AsJson) { $a += '-Json' }
        if ($Staged) { $a += '-Staged' }
        $out = & pwsh @a 2>&1
        return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
    }

    $script:Deep = @'
function Get-Deep {
    param($a, $b, $c)
    if ($a) {
        foreach ($i in 1..3) {
            if ($b) {
                while ($c) {
                    if ($a -and $b) { 1 }
                }
            }
        }
    }
    switch ($a) { 1 { if ($b) { 2 } } }
}
'@
}

AfterAll {
    Remove-Item -LiteralPath $script:TmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($n in $script:SavedGit.Keys) { Set-Item "Env:$n" $script:SavedGit[$n] }
}

Describe 'S8677 Write-Host' {
    It 'flags a non-Show function that calls Write-Host on a changed line' {
        $repo = New-TestRepo @{ 'a/Run.ps1' = 'function Get-Thing { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Run.ps1') -Value "function Get-Thing {`n    Write-Host 'hi'`n}"
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'a/Run\.ps1:1 powershelldre:S8677 '
        $r.Out | Should -Match '\[FAIL\] 1 script lint hit'
    }
    It 'does not flag a Show- function' {
        $repo = New-TestRepo @{ 'a/Run.ps1' = 'function Show-Thing { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Run.ps1') -Value "function Show-Thing {`n    Write-Host 'hi'`n}"
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 0
        $r.Out | Should -Match '\[PASS\]'
    }
    It 'does not flag a function with no changed line' {
        $base = "function Get-Old {`n    Write-Host 'old'`n}`nfunction Get-New { 1 }"
        $repo = New-TestRepo @{ 'a/Run.ps1' = $base }
        Set-Content -LiteralPath (Join-Path $repo 'a/Run.ps1') -Value "$base`n# note"
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 0
    }
    It 'skips a hit with a trailing lint-ok reason' {
        $repo = New-TestRepo @{ 'a/Run.ps1' = 'function Get-Thing { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Run.ps1') -Value "function Get-Thing {`n    Write-Host 'hi' # lint-ok: console banner`n}"
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 0
        $r.Out | Should -Match '1 hit\(s\) suppressed'
    }
    It 'scans a staged change only with -Staged' {
        $repo = New-TestRepo @{ 'a/Run.ps1' = 'function Get-Thing { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Run.ps1') -Value "function Get-Thing {`n    Write-Host 'hi'`n}"
        (Invoke-Script -Repo $repo -Staged).Code | Should -Be 0
        Invoke-Git $repo @('add', 'a/Run.ps1')
        (Invoke-Script -Repo $repo -Staged).Code | Should -Be 1
    }
}

Describe 'S3776 cognitive complexity' {
    It 'flags a function above 15' {
        $repo = New-TestRepo @{ 'a/Deep.ps1' = 'function Get-Deep { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Deep.ps1') -Value $script:Deep
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'a/Deep\.ps1:1 powershelldre:S3776 .*cognitive complexity'
    }
    It 'does not flag a simple function' {
        $repo = New-TestRepo @{ 'a/Ok.ps1' = 'function Get-Ok { 1 }' }
        Set-Content -LiteralPath (Join-Path $repo 'a/Ok.ps1') -Value "function Get-Ok {`n    if (`$true) { 1 }`n}"
        (Invoke-Script -Repo $repo).Code | Should -Be 0
    }
}

Describe 'S7637 YAML task pin' {
    It 'flags a major-only pin and not a full version' {
        $repo = New-TestRepo @{ '.azuredevops/p.yml' = 'steps: []' }
        Set-Content -LiteralPath (Join-Path $repo '.azuredevops/p.yml') -Value @('steps:', '  - task: Foo@3', '  - task: Bar@3.245.0')
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 1
        $r.Out | Should -Match '\.azuredevops/p\.yml:2 azurepipelines:S7637 '
        $r.Out | Should -Not -Match 'p\.yml:3 '
    }
    It 'skips a lint-ok line' {
        $repo = New-TestRepo @{ 'p.yaml' = 'steps: []' }
        Set-Content -LiteralPath (Join-Path $repo 'p.yaml') -Value @('steps:', '  - task: Foo@3 # lint-ok: no minor published')
        (Invoke-Script -Repo $repo).Code | Should -Be 0
    }
}

Describe 'scope and output' {
    It 'passes when no script or yaml changed' {
        $repo = New-TestRepo @{ 'a/Run.ps1' = "function Get-Thing {`n    Write-Host 'old'`n}" }
        Set-Content -LiteralPath (Join-Path $repo 'notes.md') -Value 'hello'
        $r = Invoke-Script -Repo $repo
        $r.Code | Should -Be 0
        $r.Out | Should -Match '\[PASS\]'
    }
    It 'emits { pass, hits[] } JSON' {
        $repo = New-TestRepo @{ 'p.yml' = 'steps: []' }
        Set-Content -LiteralPath (Join-Path $repo 'p.yml') -Value @('steps:', '  - task: Foo@3')
        $r = Invoke-Script -Repo $repo -AsJson
        $r.Code | Should -Be 1
        $j = $r.Out | ConvertFrom-Json
        $j.pass | Should -BeFalse
        @($j.hits).Count | Should -Be 1
        $j.hits[0].rule | Should -Be 'azurepipelines:S7637'
        $j.hits[0].path | Should -Be 'p.yml'
        $j.hits[0].line | Should -Be 2
    }
    It 'scans an untracked script in full' {
        $repo = New-TestRepo @{}
        Set-Content -LiteralPath (Join-Path $repo 'New.ps1') -Value "function Invoke-X {`n    Write-Host 'x'`n}"
        (Invoke-Script -Repo $repo).Out | Should -Match 'New\.ps1:1 powershelldre:S8677'
    }
}
