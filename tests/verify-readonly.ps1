# verify-readonly.ps1 - deterministic hard read-only routing guard tests.
$ErrorActionPreference = 'Stop'
$testsDir = $PSScriptRoot
$rinDir = Split-Path $testsDir -Parent
$rin = Join-Path $rinDir 'rin.ps1'
$send = Join-Path $rinDir 'send.ps1'
$cfg = Join-Path $testsDir 'config.provider.test.json'
$mb = (Get-Content -Raw -Encoding UTF8 -LiteralPath $cfg | ConvertFrom-Json).mailbox

function Reset-Mb {
    if (Test-Path -LiteralPath $mb) { Remove-Item -LiteralPath $mb -Recurse -Force }
    New-Item -ItemType Directory -Force -Path (Join-Path $mb 'inbox') | Out-Null
}
function Assert([bool]$ok,[string]$label) {
    if (-not $ok) { throw "FAIL: $label" }
    Write-Host "PASS: $label"
}

Reset-Mb
& $send -ConfigPath $cfg -To Dex -From Owner -Subject 'readonly dryrun' -Body 'read only' -Project A001 -PermissionProfile read-only *> $null
$o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
Assert ($o -match '--sandbox read-only') 'read-only dispatch uses Codex read-only sandbox'
Assert ($o -match '--ephemeral') 'read-only dispatch is ephemeral'
Assert ($o -notmatch '--sandbox workspace-write') 'read-only dispatch never uses workspace-write'
Assert (($o -match 'permission_profile=read-only') -and ($o -match 'Rin owns return transport')) 'read-only runtime logs hard-boundary transport mode'
$checksRejected = $false
try { & $send -ConfigPath $cfg -To Dex -From Owner -Subject x -Body x -Project A001 -PermissionProfile read-only -Checks 'echo hi' *> $null } catch { $checksRejected = $true }
Assert $checksRejected 'send rejects host checks on read-only missions'

$expectsRejected = $false
try { & $send -ConfigPath $cfg -To Dex -From Owner -Subject x -Body x -Project A001 -PermissionProfile read-only -Expects 'x.txt' *> $null } catch { $expectsRejected = $true }
Assert $expectsRejected 'send rejects expected writes on read-only missions'

$subagentRejected = $false
try { & $send -ConfigPath $cfg -To Dex -From Owner -Subject x -Body x -Project A001 -PermissionProfile read-only -SubagentPolicy allowed *> $null } catch { $subagentRejected = $true }
Assert $subagentRejected 'send rejects native children on read-only missions'

Reset-Mb
$raw = @"
---
to: Dex
from: Owner
subject: malformed readonly checks
mission_id: readonly-malformed-checks
project: A001
permission_profile: read-only
checks:
  - echo SHOULD_NOT_RUN
---
test
"@
Set-Content -LiteralPath (Join-Path $mb 'inbox\malformed-readonly.md') -Value $raw -Encoding UTF8
$o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
Assert ($o -match 'hard read-only envelope contains checks/expects') 'router fail-closes manually forged read-only checks'
Assert ($o -notmatch 'SHOULD_NOT_RUN') 'forged read-only check is never executed'
Reset-Mb
& $send -ConfigPath $cfg -To Maya -From Owner -Subject 'readonly claude unsupported' -Body 'read only' -Project A001 -PermissionProfile read-only *> $null
$o = (& $rin -ConfigPath $cfg *>&1 | Out-String)
Assert ($o -match 'requires Codex hard sandbox') 'read-only fails closed when selected runtime is not Codex'

Write-Host 'READONLY_GUARDS_OK'
