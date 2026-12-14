#Requires -Version 7
#Requires -Modules Pester
<#
.SYNOPSIS
    Pester 5 tests for Set-TicketCtxPct.ps1: ctxPct stamping and the measured cost stamp.
#>

BeforeAll {
    $script:Script = Join-Path $PSScriptRoot 'Set-TicketCtxPct.ps1'
    $script:Pwsh = (Get-Command 'pwsh').Source

    function script:New-CtxRoot {
        param([string]$Name, [string]$Manifest = '{"ticket":"WI00070"}', [string]$Usage)
        $root = Join-Path $TestDrive $Name
        $plans = Join-Path $root 'plans'
        New-Item -ItemType Directory -Path $plans -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $plans 'WI00070-manifest.json'), $Manifest, (New-Object System.Text.UTF8Encoding $false))
        $usageFile = Join-Path $root 'ctx-usage.json'
        if ($Usage) { [System.IO.File]::WriteAllText($usageFile, $Usage, (New-Object System.Text.UTF8Encoding $false)) }
        return [pscustomobject]@{ Root = $root; Usage = $usageFile }
    }
    function script:Invoke-Ctx {
        param($Ctx, [string]$Phase, [string]$Session = '', [string[]]$Extra = @())
        $env:TMO_CTX_USAGE_FILE = $Ctx.Usage
        $env:TMO_SESSION_ID = $Session
        try {
            return (& $script:Pwsh -NoProfile -NonInteractive -File $script:Script -Ticket WI00070 -Phase $Phase -Root $Ctx.Root @Extra 2>&1 | Out-String)
        } finally {
            Remove-Item Env:\TMO_CTX_USAGE_FILE -ErrorAction SilentlyContinue
            Remove-Item Env:\TMO_SESSION_ID -ErrorAction SilentlyContinue
        }
    }
    function script:Get-Mf {
        param($Ctx)
        Get-Content -LiteralPath (Join-Path (Join-Path $Ctx.Root 'plans') 'WI00070-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    # Sessions without an explicit at get "now" so the six-hour rule for latest holds.
    function script:New-Usage {
        param([hashtable]$Sessions, [string]$Latest)
        $now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $obj = @{ sessions = @{} }
        foreach ($k in $Sessions.Keys) {
            $s = $Sessions[$k]
            $e = @{ session = $k; pct = $s.pct; at = $(if ($s.at) { $s.at } else { $now }); source = 'claude-transcript' }
            if ($s.cost) { $e.cost = $s.cost }
            $obj.sessions[$k] = $e
        }
        if ($Latest) { $obj.latest = $obj.sessions[$Latest] }
        return ($obj | ConvertTo-Json -Depth 10)
    }
}

Describe 'Set-TicketCtxPct measured cost' {
    It 'stamps ctxPct and cost keyed by session for the start phase' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 41; at = '2026-10-26T18:00:00.000Z'; cost = @{ usd = 3.41; tokens = 1834221; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'start' -Usage $u
        # An old "at" fails the six-hour rule for latest, so pin the session.
        Invoke-Ctx -Ctx $ctx -Phase start -Session 'abc' | Out-Null
        $mf = Get-Mf $ctx
        $mf.ctxPct.start | Should -Be 41
        $mf.ctxPctSource.start | Should -Be 'measured'
        $mf.cost.abc.phase | Should -Be 'start'
        $mf.cost.abc.usd | Should -Be 3.41
        $mf.cost.abc.tokens | Should -Be 1834221
        (Get-Content -LiteralPath (Join-Path (Join-Path $ctx.Root 'plans') 'WI00070-manifest.json') -Raw) | Should -Match '"at": "2026-10-26T18:00:00.000Z"'
    }

    It 'implement writes only cost, never ctxPct' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 41; cost = @{ usd = 1.5; tokens = 100; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'impl' -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase implement | Out-Null
        $mf = Get-Mf $ctx
        $mf.PSObject.Properties.Name | Should -Not -Contain 'ctxPct'
        $mf.PSObject.Properties.Name | Should -Not -Contain 'ctxPctSource'
        $mf.cost.abc.phase | Should -Be 'implement'
        $mf.cost.abc.usd | Should -Be 1.5
    }

    It 'implement with no measured entry writes nothing and says so' {
        $ctx = New-CtxRoot -Name 'impl-none'
        $out = Invoke-Ctx -Ctx $ctx -Phase implement
        $out | Should -Match 'nothing written'
        (Get-Mf $ctx).PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It 'restamping a session replaces its entry but keeps the first phase; other sessions are preserved' {
        $m = '{"ticket":"WI00070","cost":{"abc":{"phase":"start","usd":1,"tokens":1,"at":"2026-10-26T10:00:00.000Z"},"zzz":{"phase":"review","usd":2,"tokens":2,"at":"2026-10-26T11:00:00.000Z"}}}'
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 50; cost = @{ usd = 4.25; tokens = 900; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'restamp' -Manifest $m -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase implement | Out-Null
        $mf = Get-Mf $ctx
        $mf.cost.abc.phase | Should -Be 'start'
        $mf.cost.abc.usd | Should -Be 4.25
        $mf.cost.abc.tokens | Should -Be 900
        $mf.cost.zzz.usd | Should -Be 2
        $mf.cost.zzz.phase | Should -Be 'review'
    }

    It 'a null usd is stamped as null' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 10; cost = @{ usd = $null; tokens = 77; unpriced = @('mystery') } } }
        $ctx = New-CtxRoot -Name 'nullusd' -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase start | Out-Null
        $mf = Get-Mf $ctx
        $mf.cost.abc.usd | Should -BeNullOrEmpty
        $mf.cost.abc.tokens | Should -Be 77
    }

    It 'a measured entry without cost still stamps ctxPct and adds no cost' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 33 } }
        $ctx = New-CtxRoot -Name 'nocost' -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase review | Out-Null
        $mf = Get-Mf $ctx
        $mf.ctxPct.review | Should -Be 33
        $mf.PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It '-Percent records ctxPct as reported and never writes cost' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 33; cost = @{ usd = 9; tokens = 9; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'reported' -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase start -Extra @('-Percent', '55') | Out-Null
        $mf = Get-Mf $ctx
        $mf.ctxPct.start | Should -Be 55
        $mf.ctxPctSource.start | Should -Be 'reported'
        $mf.PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It 'close refreshes other already-stamped sessions that are newer, never adds new ones, and keeps phase' {
        $m = '{"ticket":"WI00070","cost":{"old":{"phase":"start","usd":1,"tokens":1,"at":"2026-10-26T10:00:00.000Z"},"same":{"phase":"review","usd":5,"tokens":5,"at":"2026-10-26T12:00:00.000Z"},"gone":{"phase":"start","usd":7,"tokens":7,"at":"2026-10-26T09:00:00.000Z"}}}'
        $u = New-Usage -Latest 'cur' -Sessions @{
            cur   = @{ pct = 80; cost = @{ usd = 2; tokens = 20; unpriced = @() } }
            old   = @{ pct = 40; at = '2026-10-26T15:00:00.000Z'; cost = @{ usd = 6.5; tokens = 650; unpriced = @() } }
            same  = @{ pct = 40; at = '2026-10-26T11:00:00.000Z'; cost = @{ usd = 99; tokens = 99; unpriced = @() } }
            extra = @{ pct = 40; cost = @{ usd = 50; tokens = 50; unpriced = @() } }
        }
        $ctx = New-CtxRoot -Name 'close' -Manifest $m -Usage $u
        Invoke-Ctx -Ctx $ctx -Phase close | Out-Null
        $mf = Get-Mf $ctx
        $mf.ctxPct.close | Should -Be 80
        $mf.cost.cur.phase | Should -Be 'close'
        $mf.cost.cur.usd | Should -Be 2
        $mf.cost.old.usd | Should -Be 6.5
        $mf.cost.old.tokens | Should -Be 650
        $mf.cost.old.phase | Should -Be 'start'
        $mf.cost.same.usd | Should -Be 5
        $mf.cost.gone.usd | Should -Be 7
        $mf.cost.PSObject.Properties.Name | Should -Not -Contain 'extra'
    }
}

Describe 'Set-TicketCtxPct splits one chat across tickets' {
    BeforeAll {
        function script:Add-OtherManifest {
            param($Ctx, [string]$Key, [string]$Json)
            [System.IO.File]::WriteAllText((Join-Path (Join-Path $Ctx.Root 'plans') "$Key-manifest.json"), $Json, (New-Object System.Text.UTF8Encoding $false))
        }
    }

    It 'claims only the spend since the chat was stamped on another ticket' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 60; cost = @{ usd = 30; tokens = 3000; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'split-other' -Usage $u
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"abc":{"phase":"start","usd":10,"tokens":1000,"cumUsd":10,"cumTokens":1000,"at":"2026-12-01T10:00:00.000Z"}}}'
        Invoke-Ctx -Ctx $ctx -Phase start -Session 'abc' | Out-Null
        $mf = Get-Mf $ctx
        $mf.cost.abc.usd | Should -Be 20
        $mf.cost.abc.tokens | Should -Be 2000
        $mf.cost.abc.cumUsd | Should -Be 30
        $mf.cost.abc.cumTokens | Should -Be 3000
    }

    It 'reads a pre-split entry on another ticket as its running total' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 60; cost = @{ usd = 30; tokens = 3000; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'split-legacy' -Usage $u
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"abc":{"phase":"start","usd":12,"tokens":1200,"at":"2026-12-01T10:00:00.000Z"}}}'
        Invoke-Ctx -Ctx $ctx -Phase review -Session 'abc' | Out-Null
        (Get-Mf $ctx).cost.abc.usd | Should -Be 18
    }

    It 'a restamp on the same ticket adds only what was spent since any ticket last stamped it' {
        $m = '{"ticket":"WI00070","cost":{"abc":{"phase":"start","usd":5,"tokens":500,"cumUsd":5,"cumTokens":500,"at":"2026-12-01T09:00:00.000Z"}}}'
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 60; cost = @{ usd = 40; tokens = 4000; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'split-restamp' -Manifest $m -Usage $u
        # Between the two stamps the chat worked on WI00071 up to 25.
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"abc":{"phase":"start","usd":20,"tokens":2000,"cumUsd":25,"cumTokens":2500,"at":"2026-12-01T10:00:00.000Z"}}}'
        Invoke-Ctx -Ctx $ctx -Phase close -Session 'abc' | Out-Null
        $mf = Get-Mf $ctx
        $mf.cost.abc.usd | Should -Be 20
        $mf.cost.abc.cumUsd | Should -Be 40
        $mf.cost.abc.phase | Should -Be 'start'
    }

    It 'a chat already fully claimed elsewhere adds nothing' {
        $u = New-Usage -Latest 'abc' -Sessions @{ abc = @{ pct = 60; cost = @{ usd = 24.66; tokens = 100; unpriced = @() } } }
        $ctx = New-CtxRoot -Name 'split-zero' -Usage $u
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"abc":{"phase":"implement","usd":24.66,"tokens":100,"at":"2026-12-01T10:00:00.000Z"}}}'
        Invoke-Ctx -Ctx $ctx -Phase implement -Session 'abc' | Out-Null
        (Get-Mf $ctx).cost.abc.usd | Should -Be 0
    }

    It '-RepairSharedSessions orders stamps by time, not by text (November before December)' {
        $ctx = New-CtxRoot -Name 'repair-order' -Manifest '{"ticket":"WI00070","cost":{"s2":{"phase":"close","usd":50,"tokens":5,"at":"2026-12-01T09:00:00.000Z"}}}'
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"s2":{"phase":"start","usd":20,"tokens":2,"at":"2026-11-24T16:40:00.000Z"}}}'
        & $script:Pwsh -NoProfile -NonInteractive -File $script:Script -RepairSharedSessions -Root $ctx.Root | Out-Null
        (Get-Mf $ctx).cost.s2.usd | Should -Be 30
        (Get-Content -LiteralPath (Join-Path (Join-Path $ctx.Root 'plans') 'WI00071-manifest.json') -Raw | ConvertFrom-Json).cost.s2.usd | Should -Be 20
    }

    It '-RepairSharedSessions re-divides a shared session in stamp order and -WhatIf writes nothing' {
        $ctx = New-CtxRoot -Name 'repair' -Manifest '{"ticket":"WI00070","cost":{"s1":{"phase":"close","usd":30,"tokens":300,"at":"2026-12-02T10:00:00.000Z"},"solo":{"phase":"start","usd":4,"tokens":40,"at":"2026-12-01T08:00:00.000Z"}}}'
        Add-OtherManifest -Ctx $ctx -Key 'WI00071' -Json '{"ticket":"WI00071","cost":{"s1":{"phase":"start","usd":10,"tokens":100,"at":"2026-12-01T10:00:00.000Z"}}}'
        $pwsh = $script:Pwsh
        & $pwsh -NoProfile -NonInteractive -File $script:Script -RepairSharedSessions -WhatIf -Root $ctx.Root | Out-Null
        (Get-Mf $ctx).cost.s1.usd | Should -Be 30
        & $pwsh -NoProfile -NonInteractive -File $script:Script -RepairSharedSessions -Root $ctx.Root | Out-Null
        $mf = Get-Mf $ctx
        $mf.cost.s1.usd | Should -Be 20
        $mf.cost.s1.cumUsd | Should -Be 30
        $mf.cost.s1.tokens | Should -Be 200
        $mf.cost.solo.usd | Should -Be 4
        $mf.cost.solo.PSObject.Properties.Name | Should -Not -Contain 'cumUsd'
        $other = Get-Content -LiteralPath (Join-Path (Join-Path $ctx.Root 'plans') 'WI00071-manifest.json') -Raw | ConvertFrom-Json
        $other.cost.s1.usd | Should -Be 10
        $other.cost.s1.cumUsd | Should -Be 10
        $raw = Get-Content -LiteralPath (Join-Path (Join-Path $ctx.Root 'plans') 'WI00070-manifest.json') -Raw
        $raw | Should -Match '"at": "2026-12-02T10:00:00.000Z"'
        # A second run finds nothing left to split.
        (& $pwsh -NoProfile -NonInteractive -File $script:Script -RepairSharedSessions -Root $ctx.Root 6>&1 | Out-String) | Should -Match 'No chat session'
    }
}
