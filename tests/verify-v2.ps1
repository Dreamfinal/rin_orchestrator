# verify-v2.ps1 - exercises the 3 NEW v2 behaviors that the baseline harness doesn't trigger:
#   A) idempotency dupe-skip (#1)   B) dead-letter after max_delivery (#2)   C) reclaim backoff hold (#4)
# Uses the same test config (dry_run) + scratch mailbox. Read-only on live rin.ps1/config/mailbox.
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$rin  = Join-Path (Split-Path $here -Parent) 'rin.ps1'
$cfg  = Join-Path $here 'config.test.json'
$mb   = (Get-Content -Raw $cfg | ConvertFrom-Json).mailbox

function Reset-Mailbox {
    if (Test-Path $mb) { Remove-Item -Recurse -Force $mb }
    foreach ($d in 'inbox','processing','done','blocked','for-owner','for-rex','_paused','_deadletter','.staging') {
        New-Item -ItemType Directory -Force -Path (Join-Path $mb $d) | Out-Null
    }
}
function New-Env($path, $to, $mid) {
    $c = "---`r`nto: $to`r`nfrom: Rex`r`nsubject: v2 verify`r`nmission_id: $mid`r`nproject: A001`r`n---`r`nbody"
    Set-Content -LiteralPath $path -Value $c -Encoding UTF8
}
function Run-Rin { & powershell -NoProfile -ExecutionPolicy Bypass -File $rin -ConfigPath $cfg *> $null }
function Has($p) { if (Test-Path $p) { 'PASS' } else { 'FAIL' } }
function Empty($d) { if (@(Get-ChildItem -Path $d -File -EA SilentlyContinue).Count -eq 0) { 'PASS' } else { 'FAIL' } }

# --- A) dupe-skip: pre-mark an id as seen, then drop a same-name envelope -> done\_dupe, no wake
Reset-Mailbox
Set-Content -LiteralPath (Join-Path $mb '.seen.jsonl') -Value '{"id":"dupe-test.md","ts":"x"}' -Encoding UTF8
New-Env (Join-Path $mb 'inbox\dupe-test.md') 'Dex' 'm-dupe'
Run-Rin
Write-Host ("A) dupe-skip       -> done\_dupe present : " + (Has (Join-Path $mb 'done\_dupe\dupe-test.md')) + " | inbox drained : " + (Empty (Join-Path $mb 'inbox')))

# --- B) dead-letter: orphan in processing with delivery count already 2 -> 3rd reclaim dead-letters
Reset-Mailbox
New-Env (Join-Path $mb 'processing\dl-test.md') 'Dex' 'm-dl'
Set-Content -LiteralPath (Join-Path $mb '.delivery.json') -Value '{ "dl-test.md": { "count": 2, "next_eligible": null } }' -Encoding UTF8
Run-Rin
Write-Host ("B) dead-letter     -> _deadletter present : " + (Has (Join-Path $mb '_deadletter\dl-test.md')) + " | owner note : " + (Has (Join-Path $mb 'for-owner\_unsorted\DEADLETTER_dl-test.md')))

# --- C) backoff hold: fresh orphan in processing -> reclaimed with future next_eligible -> held in inbox
Reset-Mailbox
New-Env (Join-Path $mb 'processing\bo-test.md') 'Dex' 'm-bo'
Run-Rin
$ne = $null
try { $ne = (Get-Content -Raw (Join-Path $mb '.delivery.json') | ConvertFrom-Json).'bo-test.md'.next_eligible } catch {}
$held = if ((Test-Path (Join-Path $mb 'inbox\bo-test.md')) -and $ne) { 'PASS' } else { 'FAIL' }
Write-Host ("C) reclaim-backoff -> held in inbox + next_eligible set : $held  (next_eligible=$ne)")
