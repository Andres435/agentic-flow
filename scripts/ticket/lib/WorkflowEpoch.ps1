#Requires -Version 7
<#
.SYNOPSIS
    Workflow epoch: an id computed from the watched workflow contract, plus the
    re-rate trigger. Dot-sourced by Assert-WorkflowEpoch.ps1 and Update-TicketLedger.ps1.

.DESCRIPTION
    The epoch exists so ledger rows are compared only with rows closed under the same
    contract, and so the workflow gets re-rated when that contract changes. Nothing
    here runs on a clock:

      - The id is a hash of the watched paths' git tree at HEAD. Editing any of them
        makes a new id; there is no stamp file and no -Accept commit.
      - Each ledger row records the id it closed under (Epoch column).
      - Re-rate is due once the current epoch has epochRerateAfter closes
        (profile.json, default 3) and the ledger has no "Rated: <id>" line for it.
#>

Set-StrictMode -Version Latest

$script:WorkflowEpochWatch = @(
    'skills/start-ticket/playbooks/start-ticket.md'
    'skills/engineering-mode/SKILL.md'
    'skills/implement/playbooks/implement.md'
    'skills/complete-task/'
    'scripts/ticket/Assert-TicketArtifacts.ps1'
    'scripts/ticket/Assert-AgenticFlow.ps1'
    '_shared/ticket-artifacts.md'
    '_shared/model-routing.md'
    'profile.json'
    'USER-MANUAL.md'
)

# Ledger rows start with a ticket key in any prefix style (WI123, TICKET-42, #17).
$script:EpochLedgerRowPattern = '^\|\s*([A-Za-z#][A-Za-z0-9_-]*\d+)'

# Short hash of the watched contract at $Rev (default HEAD), or '' when $Root is not a git
# checkout (an installed plugin copy has no history; its rows simply carry no epoch).
# The ledger renderer (Update-TicketLedger.ps1) is not watched: how a row is drawn is not
# the contract a ticket runs under.
function Get-WorkflowEpochId {
    param([Parameter(Mandatory)][string]$Root, [string]$Rev = 'HEAD')
    $spec = @($script:WorkflowEpochWatch | ForEach-Object { $_.TrimEnd('/') })
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $tree = & git -C $Root ls-tree -r $Rev -- @spec 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $tree) { return '' }
    } finally {
        $ErrorActionPreference = $prev
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes((@($tree) -join "`n"))
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hex = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
    return $hex.Substring(0, 8)
}

function Get-EpochRerateAfter {
    param([Parameter(Mandatory)][string]$Root)
    $p = Join-Path $Root 'profile.json'
    if (Test-Path -LiteralPath $p) {
        try {
            $prof = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
            if ($prof.PSObject.Properties.Name -contains 'epochRerateAfter') { return [int]$prof.epochRerateAfter }
        } catch { }
    }
    return 3
}

# How many closes an epoch should hold before the contract changes again (profile.json
# epochCloseTarget, default 5). Below it, rows never reach a within-epoch comparison.
function Get-EpochCloseTarget {
    param([Parameter(Mandatory)][string]$Root)
    $p = Join-Path $Root 'profile.json'
    if (Test-Path -LiteralPath $p) {
        try {
            $prof = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
            if ($prof.PSObject.Properties.Name -contains 'epochCloseTarget') { return [int]$prof.epochCloseTarget }
        } catch { }
    }
    return 5
}

# $true when a commit on this branch (origin/main..HEAD, or HEAD alone without origin/main)
# carries an "Epoch-Change: <why>" trailer: the contract change was deliberate.
function Test-EpochChangeTrailer {
    param([Parameter(Mandatory)][string]$Root)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & git -C $Root rev-parse --verify --quiet origin/main 2>$null | Out-Null
        # [string[]]: a one-element if-result unwraps to a string, and splatting a string
        # passes nothing, so the trailer would never be found once origin/main exists.
        [string[]]$range = if ($LASTEXITCODE -eq 0) { @('origin/main..HEAD') } else { @('-1', 'HEAD') }
        $bodies = & git -C $Root log --format=%B @range 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $bodies) { return $false }
    } finally {
        $ErrorActionPreference = $prev
    }
    return [bool](@($bodies) -match '^Epoch-Change:\s*\S')
}

# The epoch this branch started from: the watched contract at the merge-base with
# origin/main. '' when there is no origin/main (a fresh test repo, a plugin copy).
function Get-BranchBaseEpochId {
    param([Parameter(Mandatory)][string]$Root)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & git -C $Root rev-parse --verify --quiet origin/main 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return '' }
        $base = & git -C $Root merge-base HEAD origin/main 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $base) { return '' }
    } finally {
        $ErrorActionPreference = $prev
    }
    return (Get-WorkflowEpochId -Root $Root -Rev ([string]$base).Trim())
}

# Epoch column index in plans/ticket-ledger.md rows (0-based, after Lanes).
$script:EpochLedgerCell = 14

function Get-LedgerEpochCloses {
    param([Parameter(Mandatory)][string]$LedgerPath, [string]$Epoch)
    if (-not $Epoch -or -not (Test-Path -LiteralPath $LedgerPath)) { return 0 }
    $n = 0
    foreach ($line in (Get-Content -LiteralPath $LedgerPath -Encoding UTF8)) {
        if ($line -notmatch $script:EpochLedgerRowPattern) { continue }
        $cells = @(($line.Trim() -replace '^\|', '' -replace '\|$', '') -split '\|' | ForEach-Object { $_.Trim() })
        if ($cells.Count -gt $script:EpochLedgerCell -and $cells[$script:EpochLedgerCell] -eq $Epoch) { $n++ }
    }
    return $n
}

function Get-LedgerRatedEpochs {
    param([Parameter(Mandatory)][string]$LedgerPath)
    if (-not (Test-Path -LiteralPath $LedgerPath)) { return @() }
    $line = Get-Content -LiteralPath $LedgerPath -Encoding UTF8 | Where-Object { $_ -match '^Rated:' } | Select-Object -First 1
    if (-not $line) { return @() }
    return @(($line -replace '^Rated:\s*', '') -split '[,\s]+' | Where-Object { $_ -match '^[0-9a-f]{8}$' })
}

<#
    Where the ledger stands against the current epoch:
      epoch     current id ('' outside a git checkout)
      closes    ledger rows closed under it
      previous  epoch of the newest row that ran under a different id, or ''
      rated     whether "Rated:" lists the current id
      due       closes >= threshold and not rated
      previousCloses  ledger rows closed under `previous`
      closeTarget     epochCloseTarget (profile.json, default 5)
      churn     the contract moved to a new epoch (no closes yet) while the epoch before it
                still had fewer than closeTarget closes, so neither reaches a comparison
      baseEpoch      epoch at the merge-base with origin/main ('' without origin/main)
      baseCloses     ledger rows closed under baseEpoch
      branchChurn    this branch itself changes the contract (epoch differs from baseEpoch)
                     while baseEpoch has fewer than closeTarget closes; needs a ledger
#>
function Get-EpochStatus {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$LedgerPath = (Join-Path (Join-Path $Root 'plans') 'ticket-ledger.md')
    )
    $epoch = Get-WorkflowEpochId -Root $Root
    $threshold = Get-EpochRerateAfter -Root $Root
    $closes = 0
    $previous = ''
    if (Test-Path -LiteralPath $LedgerPath) {
        foreach ($line in (Get-Content -LiteralPath $LedgerPath -Encoding UTF8)) {
            if ($line -notmatch $script:EpochLedgerRowPattern) { continue }
            $cells = @(($line.Trim() -replace '^\|', '' -replace '\|$', '') -split '\|' | ForEach-Object { $_.Trim() })
            $rowEpoch = if ($cells.Count -gt $script:EpochLedgerCell) { $cells[$script:EpochLedgerCell] } else { '' }
            if (-not $rowEpoch) { continue }
            if ($epoch -and $rowEpoch -eq $epoch) { $closes++ } else { $previous = $rowEpoch }
        }
    }
    $previousCloses = Get-LedgerEpochCloses -LedgerPath $LedgerPath -Epoch $previous
    $closeTarget = Get-EpochCloseTarget -Root $Root
    $rated = $epoch -and ((Get-LedgerRatedEpochs -LedgerPath $LedgerPath) -contains $epoch)
    $baseEpoch = if ($epoch) { Get-BranchBaseEpochId -Root $Root } else { '' }
    $baseCloses = Get-LedgerEpochCloses -LedgerPath $LedgerPath -Epoch $baseEpoch
    $hasLedger = Test-Path -LiteralPath $LedgerPath
    return [pscustomobject]@{
        epoch          = $epoch
        closes         = $closes
        threshold      = $threshold
        previous       = $previous
        rated          = [bool]$rated
        due            = [bool]($epoch -and -not $rated -and $closes -ge $threshold)
        previousCloses = $previousCloses
        closeTarget    = $closeTarget
        churn          = [bool]($epoch -and $previous -and $closes -eq 0 -and $previousCloses -lt $closeTarget)
        baseEpoch      = $baseEpoch
        baseCloses     = $baseCloses
        branchChurn    = [bool]($hasLedger -and $epoch -and $baseEpoch -and $epoch -ne $baseEpoch -and $baseCloses -lt $closeTarget)
    }
}
