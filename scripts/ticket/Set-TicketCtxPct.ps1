#Requires -Version 7
<#
.SYNOPSIS
    Record one chat's context-window occupancy on the ticket manifest (report-context).

.DESCRIPTION
    start  → ctxPct.start (ledger CtxS%) at the end of the /start-ticket chat
    review → ctxPct.review (ledger CtxR%) at the end of /review-changes
    close  → ctxPct.close (ledger Ctx%) at /complete-task
    implement → cost only (no ctxPct): the cost of the /implement chat

    Omit -Percent to use the value the IDE hook measured for this chat
    (scripts/.ctx-usage.json, written by hooks/core/context-usage.js): the entry for
    TMO_SESSION_ID when set, else the newest one under six hours old. With no
    measurement and no -Percent, nothing is written -- a blank is honest, a guess is
    not. ctxPctSource.<phase> records measured or reported.

.PARAMETER Ticket
    Work item, with or without the ticket prefix.

.PARAMETER Phase
    start | implement | review | close

.PARAMETER Percent
    0–100 occupancy, only when you can read a real number. Recorded as reported.

.PARAMETER Root
    Override the workflow repo root (tests).

.PARAMETER RepairSharedSessions
    One-off: re-divide every chat session stamped on more than one manifest before the
    split existed, in stamp order, so each ticket keeps only its own share. Then run
    Update-TicketLedger.ps1 -Regenerate. -WhatIf lists the changes without writing.

.EXAMPLE
    .\Set-TicketCtxPct.ps1 -Ticket TICKET-42 -Phase start

.EXAMPLE
    .\Set-TicketCtxPct.ps1 -RepairSharedSessions -WhatIf
#>

[CmdletBinding(DefaultParameterSetName = 'Stamp', SupportsShouldProcess)]
param(
    [Parameter(Mandatory, ParameterSetName = 'Stamp')][string]$Ticket,
    [Parameter(Mandatory, ParameterSetName = 'Stamp')][ValidateSet('start', 'implement', 'review', 'close')][string]$Phase,
    [Parameter(ParameterSetName = 'Stamp')][ValidateRange(0, 100)][int]$Percent,
    [Parameter(Mandatory, ParameterSetName = 'Repair')][switch]$RepairSharedSessions,
    [string]$Root
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path (Join-Path $PSScriptRoot 'lib') 'ManifestFields.ps1')
. (Join-Path (Join-Path $PSScriptRoot 'lib') 'SessionCost.ps1')

if ($PSCmdlet.ParameterSetName -eq 'Repair') {
    $repoRoot = if ($Root) { $Root } else { Get-CursorRepoRoot -FromScriptRoot $PSScriptRoot }
    $plansDir = Join-Path $repoRoot 'plans'
    if (-not $Root -and (Get-Command Resolve-AgenticApp -ErrorAction SilentlyContinue)) {
        $app = Resolve-AgenticApp -HostRoot $repoRoot
        if ($app.Id) { $plansDir = $app.PlansDir }
    }
    $write = $PSCmdlet.ShouldProcess($plansDir, 'Re-divide chat sessions shared by several manifests')
    $rows = @(Repair-SharedSessionCost -PlansDir $plansDir -WhatIfOnly:(-not $write))
    if (-not $rows.Count) { Write-Host 'No chat session is stamped on more than one manifest without a split.' -ForegroundColor Green; return }
    $rows | Sort-Object Session, Manifest | Format-Table -AutoSize | Out-String | Write-Host
    $verb = if ($write) { 'Re-divided' } else { 'Would re-divide' }
    Write-Host "$verb $($rows.Count) entries across $(@($rows.Session | Sort-Object -Unique).Count) sessions." -ForegroundColor Green
    if ($write) { Write-Host 'Next: Update-TicketLedger.ps1 -Regenerate' -ForegroundColor Yellow }
    return
}

function Read-CtxUsage {
    $file = if ($env:TMO_CTX_USAGE_FILE) { $env:TMO_CTX_USAGE_FILE }
            else { Join-Path (Split-Path $PSScriptRoot -Parent) '.ctx-usage.json' }
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { return (Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-Prop {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj.PSObject.Properties.Name -contains $Name) { return $Obj.$Name }
    return $null
}

# ConvertFrom-Json turns ISO text into a DateTime; write it back as the hook does (toISOString).
function ConvertTo-AtText {
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
    return [string]$Value
}

function ConvertTo-AtInstant {
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { return $parsed.UtcDateTime }
    return $null
}

# The measured entry for this chat: TMO_SESSION_ID's, else the newest under six hours old.
function Get-MeasuredEntry {
    param($Data)
    if (-not $Data) { return $null }
    $entry = $null
    $id = $env:TMO_SESSION_ID
    $sessions = Get-Prop $Data 'sessions'
    if ($id -and $sessions -and $sessions.PSObject.Properties.Name -contains $id) {
        $entry = $sessions.$id
    } elseif (Get-Prop $Data 'latest') {
        $entry = $Data.latest
        $age = [DateTime]::UtcNow - ([DateTime]::Parse([string]$entry.at)).ToUniversalTime()
        if ($age.TotalHours -gt 6) { $entry = $null }
    }
    if (-not $entry) { return $null }
    $session = [string](Get-Prop $entry 'session')
    if (-not $session) { $session = $id }
    return [pscustomobject]@{ Session = $session; Pct = [int]$entry.pct; At = (ConvertTo-AtText $entry.at); Cost = (Get-Prop $entry 'cost') }
}

$Key = Get-TicketKeyFromRaw -Ticket $Ticket
$RepoRoot = if ($Root) { $Root } else { Get-CursorRepoRoot -FromScriptRoot $PSScriptRoot }
$manifestPath = Get-TicketManifestFile -RepoRoot $RepoRoot -TicketKey $Key
if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Manifest not found: $manifestPath"
}

$usage = $null
$measured = $null
if ($PSBoundParameters.ContainsKey('Percent')) {
    $value = $Percent
    $source = 'reported'
} else {
    $usage = Read-CtxUsage
    $measured = Get-MeasuredEntry -Data $usage
    $value = if ($measured) { $measured.Pct } else { $null }
    $source = 'measured'
    if ($null -eq $value) {
        Write-Host "No measured context for this chat; ctxPct.$Phase left blank (pass -Percent only with a real number)." -ForegroundColor Yellow
        if ($Phase -eq 'implement') { Write-Host "Phase implement records cost only: nothing written." -ForegroundColor Yellow }
        return
    }
}

$obj = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
function ConvertTo-PhaseObject {
    param($Existing, [string]$Name, $Value)
    $hash = [ordered]@{}
    if ($Existing) { foreach ($p in $Existing.PSObject.Properties) { $hash[$p.Name] = $p.Value } }
    $hash[$Name] = $Value
    $out = New-Object PSObject
    foreach ($k in $hash.Keys) { $out | Add-Member -NotePropertyName $k -NotePropertyValue $hash[$k] }
    return $out
}

# A chat's cost is a running total, and one chat can work on several tickets. Each stamp
# claims only the spend since that chat's last stamp on any ticket (lib/SessionCost.ps1);
# the first phase is kept. At close, sessions already stamped (a start chat that kept going)
# are refreshed when newer, under the same split.
function New-CostEntry {
    param([string]$Session, $Prior, $Cost, [string]$At, [string]$Phase)
    $other = Get-SessionClaimedCumulative -PlansDir (Split-Path $manifestPath -Parent) -Session $Session -Exclude $manifestPath
    $claim = Get-SessionCostClaim -Prior $Prior -CumUsd (Get-Prop $Cost 'usd') -CumTokens (Get-Prop $Cost 'tokens') -OtherClaimed $other
    return [pscustomobject][ordered]@{
        phase     = $(if ($Prior -and (Get-Prop $Prior 'phase')) { [string]$Prior.phase } else { $Phase })
        usd       = $claim.usd
        tokens    = $claim.tokens
        cumUsd    = $claim.cumUsd
        cumTokens = $claim.cumTokens
        at        = $At
    }
}

function Get-CostPatch {
    param($ManifestObj, $Measured, $Data, [string]$StampPhase, [bool]$Refresh)
    $existing = Get-Prop $ManifestObj 'cost'
    $hash = [ordered]@{}
    if ($existing) { foreach ($p in $existing.PSObject.Properties) { $hash[$p.Name] = $p.Value } }
    $changed = $false
    if ($Measured -and $Measured.Cost -and $Measured.Session) {
        $prior = if ($hash.Contains($Measured.Session)) { $hash[$Measured.Session] } else { $null }
        $hash[$Measured.Session] = New-CostEntry -Session $Measured.Session -Prior $prior -Cost $Measured.Cost -At $Measured.At -Phase $StampPhase
        $changed = $true
    }
    $sessions = Get-Prop $Data 'sessions'
    if ($Refresh -and $sessions) {
        foreach ($id in @($hash.Keys)) {
            if ($Measured -and $id -eq $Measured.Session) { continue }
            if (-not ($sessions.PSObject.Properties.Name -contains $id)) { continue }
            $fresh = $sessions.$id
            $freshCost = Get-Prop $fresh 'cost'
            if (-not $freshCost) { continue }
            $have = ConvertTo-AtInstant (Get-Prop $hash[$id] 'at')
            $new = ConvertTo-AtInstant (Get-Prop $fresh 'at')
            if ($new -and (-not $have -or $new -gt $have)) {
                $hash[$id] = New-CostEntry -Session $id -Prior $hash[$id] -Cost $freshCost -At (ConvertTo-AtText $fresh.at) -Phase $StampPhase
                $changed = $true
            }
        }
    }
    if (-not $changed) { return $null }
    return [pscustomobject]$hash
}

$patch = @{}
if ($Phase -ne 'implement') {
    $priorCtx = Get-Prop $obj 'ctxPct'
    $priorSrc = Get-Prop $obj 'ctxPctSource'
    $patch['ctxPct'] = (ConvertTo-PhaseObject -Existing $priorCtx -Name $Phase -Value $value)
    $patch['ctxPctSource'] = (ConvertTo-PhaseObject -Existing $priorSrc -Name $Phase -Value $source)
}
$costWritten = $false
if ($source -eq 'measured') {
    $cost = Get-CostPatch -ManifestObj $obj -Measured $measured -Data $usage -StampPhase $Phase -Refresh ($Phase -eq 'close')
    if ($cost) { $patch['cost'] = $cost; $costWritten = $true }
}
if ($patch.Count -eq 0) {
    Write-Host "No measured cost for this chat; nothing written." -ForegroundColor Yellow
    return
}

Merge-TicketManifestFields -ManifestPath $manifestPath -Patch $patch
$what = @()
if ($Phase -ne 'implement') { $what += "ctxPct.$Phase=$value ($source)" }
if ($costWritten) { $what += 'cost' }
Write-Host "Wrote $($what -join ', ') on $manifestPath" -ForegroundColor Green