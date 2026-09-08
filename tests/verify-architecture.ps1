# verify-architecture.ps1 - deterministic routing/model/owner-mode checks; never touches live mailbox.
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$rin = Join-Path (Split-Path $here -Parent) 'rin.ps1'
$send = Join-Path (Split-Path $here -Parent) 'send.ps1'
$cfg = Join-Path $here 'config.test.json'
$state = Join-Path $here 'owner-mode.test.json'
$mb = (Get-Content -Raw -Encoding UTF8 -LiteralPath $cfg | ConvertFrom-Json).mailbox

function Reset-Mb {
    if (Test-Path -LiteralPath $mb) { Remove-Item -LiteralPath $mb -Recurse -Force }
    New-Item -ItemType Directory -Force -Path (Join-Path $mb 'inbox') | Out-Null
}
function Put-Env([string]$name,[string]$to,[string]$class,[bool]$human=$false) {
    $h = if ($human) { "`r`nhuman_required: true" } else { '' }
    $body = "---`r`nto: $to`r`nfrom: Test`r`nsubject: architecture verify`r`nmission_id: m-$name`r`nproject: A001`r`ntask_class: $class$h`r`n---`r`ntest"
    Set-Content -Encoding UTF8 -LiteralPath (Join-Path $mb "inbox\$name.md") -Value $body
}
function Set-Mode([string]$mode) {
    $actor = if ($mode -eq 'delegated') { 'Sara' } else { $null }
    [ordered]@{ owner_mode=$mode; acting_owner=$actor; manager='Rey'; started_by='test'; updated_at=(Get-Date).ToString('o') } |
        ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath $state
}
function Assert([bool]$ok,[string]$label) { if (-not $ok) { throw "FAIL: $label" }; Write-Host "PASS: $label" }

try {
    Set-Mode active
    Reset-Mb
    & $send -ConfigPath $cfg -To Dex -From Rey -Subject 'metadata verify' -Body 'test' -Project A001 -NextTo Veda -SubagentPolicy allowed -SubagentLimit 2 *> $null
    $sent = Get-ChildItem -LiteralPath (Join-Path $mb 'inbox') -Filter '*.md' | Select-Object -First 1
    $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $sent.FullName
    Assert (($raw -match '(?m)^permission_profile: mission-full\r?$') -and ($raw -match '(?m)^manager: Rey\r?$') -and ($raw -match '(?m)^next_to: Veda\r?$') -and ($raw -match '(?m)^subagent_policy: allowed\r?$') -and ($raw -match '(?m)^subagent_limit: 2\r?$')) 'dispatch carries permission + manager + direct next hop + subagent policy'

    Reset-Mb
    & $send -ConfigPath $cfg -To Rey -From Test -Subject 'sensitive default' -Body 'test' -Project A001 *> $null
    $sent = Get-ChildItem -LiteralPath (Join-Path $mb 'inbox') -Filter '*.md' | Select-Object -First 1
    $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $sent.FullName
    Assert ($raw -match '(?m)^subagent_policy: forbidden\r?$') 'Rey envelopes are mechanically stamped subagent forbidden'

    $reyRejected = $false
    try { & $send -ConfigPath $cfg -To Rey -From Test -Subject 'reject Rey child' -Body 'test' -Project A001 -SubagentPolicy allowed *> $null } catch { $reyRejected = $true }
    Assert $reyRejected 'send rejects native subagents for Rey'

    $newwieRejected = $false
    try { & $send -ConfigPath $cfg -To Newwie -From Test -Subject 'reject Newwie child' -Body 'test' -Project A001 -SubagentLimit 1 *> $null } catch { $newwieRejected = $true }
    Assert $newwieRejected 'send rejects native subagents for Newwie'

    Reset-Mb; Put-Env 'rey-routing' 'Rey' 'routing'; $o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
    Assert ($o -match 'active_model=gpt-5\.6-luna') 'Rey routing uses Luna'

    Reset-Mb; Put-Env 'rey-plan' 'Rey' 'plan'; $o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
    Assert ($o -match 'active_model=gpt-5\.6-terra') 'Rey plan uses Terra'

    Reset-Mb; Put-Env 'rey-architecture' 'Rey' 'architecture'; $o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
    Assert (($o -match 'effective: Sara') -and ($o -match 'active_model=gpt-5\.6-sol')) 'Rey architecture reroutes to Sara/Sol'

    Set-Mode delegated
    Reset-Mb; Put-Env 'owner-delegated' 'Owner' 'judgment'; $o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
    Assert (($o -match 'effective: Sara') -and ($o -match 'active_model=gpt-5\.6-sol')) 'delegated Owner wakes Sara/Sol'

    Reset-Mb; Put-Env 'owner-human' 'Owner' 'judgment' $true; $o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
    Assert (Test-Path -LiteralPath (Join-Path $mb 'for-owner\A001\owner-human.md')) 'human_required stays with Top'
} finally {
    Set-Mode active
}
