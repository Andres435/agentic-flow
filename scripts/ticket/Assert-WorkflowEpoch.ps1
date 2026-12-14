#Requires -Version 7
<#
.SYNOPSIS
    Report the workflow epoch and fail only on a malformed ledger row.

.DESCRIPTION
    The epoch id is computed from the watched workflow contract (lib/WorkflowEpoch.ps1),
    so a contract edit starts a new epoch by itself. There is no timer, no stamp file,
    and no -Accept step. This script:

      - fails a local ledger row that has no close date (the ledger is user-local; a
        fresh clone and CI have none, which passes);
      - prints [INFO] when the newest close ran under an older epoch;
      - prints [INFO] re-rate when the current epoch has reached epochRerateAfter
        closes (profile.json, default 3) without a "Rated: <id>" line in the ledger.
        Record a rating with Update-TicketLedger.ps1 -MarkRated;
      - fails when this branch itself changes the watched contract (its epoch differs from
        the one at the merge-base with origin/main) while that base epoch has fewer than
        epochCloseTarget closes (profile.json, default 5) in the local ledger, unless a
        commit on the branch carries an "Epoch-Change: <why>" trailer. Runs through
        Assert-AgenticFlow, so git pre-push blocks it. No ledger (CI) or no origin/main: no check;
      - prints [WARN] epoch churn when the contract already moved (on main) to a new epoch
        while the one before it had fewer than epochCloseTarget closes. Never a failure.

.PARAMETER Root
    Repo root. Defaults to the workflow repo (two levels up from scripts/ticket).
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path (Join-Path $PSScriptRoot 'lib') 'WorkflowEpoch.ps1')

function Test-EpochLedgerRows {
    param([string]$Root)
    $problems = [System.Collections.Generic.List[string]]::new()
    $ledgerPath = Join-Path $Root 'plans/ticket-ledger.md'
    if (-not (Test-Path -LiteralPath $ledgerPath)) { return ,$problems }
    foreach ($line in (Get-Content -LiteralPath $ledgerPath -Encoding UTF8)) {
        if ($line -notmatch '^\|\s*([A-Za-z#][A-Za-z0-9_-]*\d+)') { continue }
        $cells = @(($line.Trim() -replace '^\|', '' -replace '\|$', '') -split '\|' | ForEach-Object { $_.Trim() })
        $closed = if ($cells.Count -gt 2) { $cells[2] } else { '' }
        if ($closed -notmatch '^\d{4}-\d{2}-\d{2}$') {
            $problems.Add("ledger row $($cells[0]) has no close date")
        }
    }
    return ,$problems
}

if ($MyInvocation.InvocationName -ne '.') {
    $problems = Test-EpochLedgerRows -Root $Root
    foreach ($problem in $problems) {
        Write-Host "[FAIL] $problem -- fix it with scripts/ticket/Update-TicketLedger.ps1 (never hand-edit)"
    }

    $status = Get-EpochStatus -Root $Root
    if (-not $status.epoch) {
        Write-Host '[INFO] workflow epoch: not a git checkout, no epoch id'
    } else {
        Write-Host "[INFO] workflow epoch $($status.epoch): $($status.closes) close(s), re-rate after $($status.threshold)"
        if ($status.previous -and $status.closes -eq 0) {
            Write-Host "[INFO] new workflow epoch $($status.epoch) (last close ran under $($status.previous))"
        }
        $trailer = $null
        if ($status.branchChurn) {
            $trailer = Test-EpochChangeTrailer -Root $Root
            if (-not $trailer) {
                $problems.Add("epoch churn: this branch changes the watched contract ($($status.baseEpoch) -> $($status.epoch)) while $($status.baseEpoch) has only $($status.baseCloses) of $($status.closeTarget) closes. Batch the change until it has $($status.closeTarget), or add a commit trailer 'Epoch-Change: <why it cannot wait>'")
                Write-Host "[FAIL] $($problems[-1])"
            }
        }
        if ($status.churn -and -not $status.branchChurn) {
            if (Test-EpochChangeTrailer -Root $Root) {
                Write-Host "[INFO] epoch change is deliberate (Epoch-Change trailer): $($status.previous) ended at $($status.previousCloses) of $($status.closeTarget) closes"
            } else {
                Write-Host "[WARN] epoch churn: $($status.previous) has only $($status.previousCloses) of $($status.closeTarget) closes and this contract starts $($status.epoch). Rows compare only within an epoch: batch contract changes, or add a commit trailer 'Epoch-Change: <why>'"
            }
        }
        if ($status.branchChurn -and $trailer) {
            Write-Host "[INFO] epoch change is deliberate (Epoch-Change trailer): $($status.baseEpoch) ended at $($status.baseCloses) of $($status.closeTarget) closes"
        }
        if ($status.due) {
            Write-Host "[INFO] re-rate: epoch $($status.epoch) has $($status.closes) closes and no rating -- rate the workflow, then run Update-TicketLedger.ps1 -MarkRated"
        }
    }

    if ($problems.Count) { exit 1 }
    Write-Host '[PASS] workflow epoch'
    exit 0
}
