#Requires -Version 7
<#
.SYNOPSIS
    Split one chat's running cost across the tickets it worked on.

.DESCRIPTION
    The context-usage hook records a chat's cost as a running total. One chat can work on
    several tickets (start four tickets in a row, or a close chat that also reviews another),
    so stamping the running total on each ticket counts the same spend more than once.

    A manifest cost entry therefore keeps two pairs:
      cumUsd / cumTokens  the chat's running total when this ticket last stamped it
      usd    / tokens     what this ticket claims: the spend since the chat's previous stamp
                          on ANY ticket, summed over this ticket's stamps
    An entry written before this change has no cumUsd; its usd was the running total, so it
    is read as cumUsd.
#>

Set-StrictMode -Version Latest

function Get-SessionCostProp {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj.PSObject.Properties.Name -contains $Name) { return $Obj.$Name }
    return $null
}

# The running total an entry recorded: cumUsd/cumTokens, or usd/tokens on a pre-split entry.
function Get-SessionCostCumulative {
    param($Entry, [ValidateSet('usd', 'tokens')][string]$Field)
    $cumName = if ($Field -eq 'usd') { 'cumUsd' } else { 'cumTokens' }
    $cum = Get-SessionCostProp $Entry $cumName
    if ($null -ne $cum) { return [double]$cum }
    $plain = Get-SessionCostProp $Entry $Field
    if ($null -ne $plain) { return [double]$plain }
    return $null
}

<#
    The highest running total of $Session already claimed by any ticket manifest under
    $PlansDir, or 0. $Exclude skips one manifest file (the ticket being stamped reads its own
    entry separately).
#>
function Get-SessionClaimedCumulative {
    param(
        [Parameter(Mandatory)][string]$PlansDir,
        [Parameter(Mandatory)][string]$Session,
        [string]$Exclude
    )
    $best = @{ usd = 0.0; tokens = 0.0 }
    if (-not (Test-Path -LiteralPath $PlansDir)) { return [pscustomobject]$best }
    foreach ($file in Get-ChildItem -LiteralPath $PlansDir -Filter '*-manifest.json' -File) {
        if ($Exclude -and ($file.FullName -eq [System.IO.Path]::GetFullPath($Exclude))) { continue }
        try { $mf = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
        $cost = Get-SessionCostProp $mf 'cost'
        if (-not $cost -or -not ($cost.PSObject.Properties.Name -contains $Session)) { continue }
        $entry = $cost.$Session
        foreach ($f in 'usd', 'tokens') {
            $v = Get-SessionCostCumulative -Entry $entry -Field $f
            if ($null -ne $v -and $v -gt $best[$f]) { $best[$f] = $v }
        }
    }
    return [pscustomobject]$best
}

<#
    The cost entry a ticket should hold after stamping $Session at running total
    $CumUsd / $CumTokens. $Prior is the ticket's existing entry for that session (or $null);
    $OtherClaimed is Get-SessionClaimedCumulative for every other manifest.
    A null running usd (unpriced model) keeps usd null and still splits tokens.
#>
function Get-SessionCostClaim {
    param(
        $Prior,
        $CumUsd,
        $CumTokens,
        [Parameter(Mandatory)]$OtherClaimed
    )
    $priorIsSplit = $Prior -and (($null -ne (Get-SessionCostProp $Prior 'cumUsd')) -or ($null -ne (Get-SessionCostProp $Prior 'cumTokens')))
    $out = [ordered]@{}
    foreach ($f in 'usd', 'tokens') {
        $cumKey = if ($f -eq 'usd') { 'cumUsd' } else { 'cumTokens' }
        $cum = if ($f -eq 'usd') { $CumUsd } else { $CumTokens }
        if ($null -eq $cum) { $out[$f] = $null; $out[$cumKey] = $null; continue }
        $cum = [double]$cum
        $priorCum = Get-SessionCostCumulative -Entry $Prior -Field $f
        if ($null -eq $priorCum) { $priorCum = 0.0 }
        # A pre-split entry claimed its whole running total.
        $priorClaim = if ($priorIsSplit) { Get-SessionCostProp $Prior $f } else { $priorCum }
        if ($null -eq $priorClaim) { $priorClaim = 0.0 }
        $base = [math]::Max([double]$OtherClaimed.$f, $priorCum)
        $claim = [double]$priorClaim + [math]::Max(0.0, $cum - $base)
        $newCum = [math]::Max($cum, $priorCum)
        if ($f -eq 'usd') {
            $out[$f] = [math]::Round($claim, 4); $out[$cumKey] = [math]::Round($newCum, 4)
        } else {
            $out[$f] = [long][math]::Round($claim); $out[$cumKey] = [long][math]::Round($newCum)
        }
    }
    return [pscustomobject]$out
}

<#
    One-off repair for manifests stamped before the split: every session that appears on more
    than one manifest is re-divided in stamp order (entry `at`), so each ticket keeps only the
    spend since the previous ticket's stamp. Entries that already carry cumUsd/cumTokens are
    left as they are. Returns one row per changed entry; writes only without -WhatIfOnly.
#>
# A sortable instant for an entry's `at` (ISO text, or a DateTime from ConvertFrom-Json).
function ConvertTo-SessionCostInstant {
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { return $parsed.UtcDateTime }
    return [datetime]::MaxValue
}

function Repair-SharedSessionCost {
    param(
        [Parameter(Mandatory)][string]$PlansDir,
        [switch]$WhatIfOnly
    )
    $docs = @{}
    $bySession = @{}
    foreach ($file in Get-ChildItem -LiteralPath $PlansDir -Filter '*-manifest.json' -File) {
        # -DateKind String: every date field is written back exactly as it was read.
        try { $mf = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json -DateKind String } catch { continue }
        $cost = Get-SessionCostProp $mf 'cost'
        if (-not $cost) { continue }
        $docs[$file.FullName] = $mf
        foreach ($p in $cost.PSObject.Properties) {
            if (-not $bySession.ContainsKey($p.Name)) { $bySession[$p.Name] = [System.Collections.Generic.List[object]]::new() }
            $bySession[$p.Name].Add([pscustomobject]@{ File = $file.FullName; Entry = $p.Value; At = (Get-SessionCostProp $p.Value 'at') })
        }
    }
    $changes = [System.Collections.Generic.List[object]]::new()
    $dirty = @{}
    foreach ($session in $bySession.Keys) {
        $rows = @($bySession[$session])
        if ($rows.Count -lt 2) { continue }
        if (@($rows | Where-Object { $null -ne (Get-SessionCostProp $_.Entry 'cumUsd') -or $null -ne (Get-SessionCostProp $_.Entry 'cumTokens') }).Count) { continue }
        $seen = @{ usd = 0.0; tokens = 0.0 }
        foreach ($row in ($rows | Sort-Object { ConvertTo-SessionCostInstant $_.At }, File)) {
            $e = $row.Entry
            $before = Get-SessionCostProp $e 'usd'
            $new = [ordered]@{}
            foreach ($p in $e.PSObject.Properties) { $new[$p.Name] = $p.Value }
            foreach ($f in 'usd', 'tokens') {
                $cum = Get-SessionCostProp $e $f
                $cumKey = if ($f -eq 'usd') { 'cumUsd' } else { 'cumTokens' }
                if ($null -eq $cum) { $new[$cumKey] = $null; continue }
                $cum = [double]$cum
                $claim = [math]::Max(0.0, $cum - $seen[$f])
                if ($cum -gt $seen[$f]) { $seen[$f] = $cum }
                $new[$f] = if ($f -eq 'usd') { [math]::Round($claim, 4) } else { [long][math]::Round($claim) }
                $new[$cumKey] = if ($f -eq 'usd') { [math]::Round($cum, 4) } else { [long]$cum }
            }
            $docs[$row.File].cost.$session = [pscustomobject]$new
            $dirty[$row.File] = $true
            $changes.Add([pscustomobject]@{ Session = $session; Manifest = (Split-Path $row.File -Leaf); Before = $before; After = $new['usd'] })
        }
    }
    if (-not $WhatIfOnly) {
        foreach ($file in $dirty.Keys) {
            $json = $docs[$file] | ConvertTo-Json -Depth 32
            [System.IO.File]::WriteAllText($file, $json + "`n", (New-Object System.Text.UTF8Encoding $false))
        }
    }
    return $changes
}
