# verify-providers.ps1 - provider-profile regression tests for Rin.
# Uses a dedicated dry-run mailbox; never wakes a real agent or touches the live mailbox.

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$here = $PSScriptRoot
$rinDir = Split-Path $here -Parent
$rin = Join-Path $rinDir 'rin.ps1'
$send = Join-Path $rinDir 'send.ps1'
$cfgPath = Join-Path $here 'config.provider.test.json'
$cfg = Get-Content -Raw -Encoding UTF8 $cfgPath | ConvertFrom-Json
$scratch = [IO.Path]::GetFullPath([string]$cfg.mailbox)
$expectedRoot = [IO.Path]::GetFullPath($here)

if (-not $scratch.StartsWith($expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "refusing to reset provider-test mailbox outside tests/: $scratch"
}
if (Test-Path $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
$inbox = Join-Path $scratch 'inbox'
New-Item -ItemType Directory -Force -Path $inbox | Out-Null

function Write-TestEnvelope([string]$name, [string]$to, [string]$extra = '') {
    $content = @"
---
to: $to
from: Test
subject: provider test $name
mission_id: provider-test-$name
project: A001$extra
---
Dry-run provider test.
"@
    Set-Content -LiteralPath (Join-Path $inbox "$name.md") -Value $content -Encoding UTF8
}

function Assert-Contains([string]$text, [string]$needle, [string]$label) {
    if (-not $text.Contains($needle)) {
        throw "FAIL [$label] missing: $needle"
    }
    Write-Host "PASS [$label]"
}

# Validate the live deployment map before exercising the isolated router config.
$live = Get-Content -Raw -Encoding UTF8 (Join-Path $rinDir 'config.json') | ConvertFrom-Json
$expected = @{
    Rey  = @('codex', 'gpt-5.6-luna')
    Dex  = @('codex', 'gpt-5.6-luna')
    Veda = @('codex', 'gpt-5.6-luna')
    Iris = @('codex', 'gpt-5.6-luna')
    Sara = @('codex', 'gpt-5.6-sol')
    Maya = @('codex', 'gpt-5.6-luna')
    Newwie = @('codex', 'gpt-5.6-luna')
}
foreach ($name in $expected.Keys) {
    $runtime = $expected[$name][0]
    $model = $expected[$name][1]
    $agent = $live.agents.$name
    if ($agent.runtime -ne $runtime) { throw "FAIL [live $name runtime] expected $runtime, got $($agent.runtime)" }
    if ($agent.profiles.$runtime.model -ne $model) { throw "FAIL [live $name model] expected $model, got $($agent.profiles.$runtime.model)" }
    Write-Host "PASS [live $name = $runtime/$model]"
}
foreach ($name in @('Rey','Newwie')) {
    if (-not ([string]$live.agents.$name.profiles.codex.wake).Contains('--disable multi_agent')) {
        throw "FAIL [live $name native multi-agent disabled]"
    }
    Write-Host "PASS [live $name native multi-agent disabled]"
}
foreach ($name in @('Rey','Dex','Veda','Maya')) {
    if (-not $live.agents.$name.wake) { throw "FAIL [legacy wake retained for $name]" }
    if (-not $live.agents.$name.cwd) { throw "FAIL [worker cwd configured for $name]" }
}
Write-Host 'PASS [legacy wake fields + worker cwd retained]'

Write-TestEnvelope '01-dex-default' 'Dex'
Write-TestEnvelope '02-maya-default' 'Maya'
Write-TestEnvelope '03-iris-model-override' 'Iris' "`r`nmodel: sol"
Write-TestEnvelope '04-iris-unsupported-provider' 'Iris' "`r`nprovider: claude"

# Exercise the public sender surface too: provider/model must be stamped into YAML frontmatter.
& $send -ConfigPath $cfgPath -To Veda -From Test -Subject 'one-wake Claude override' `
    -Body 'Dry-run provider override.' -MissionId 'provider-test-veda-claude' `
    -Project A001 -Provider claude -Model opus | Out-Null
$stamped = Get-ChildItem -LiteralPath $inbox -Filter 'm-*.md' |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1 |
    Get-Content -Raw -Encoding UTF8
Assert-Contains $stamped 'provider: claude' 'send.ps1 stamps provider'
Assert-Contains $stamped 'model: opus' 'send.ps1 stamps model'

$output = (& $rin -ConfigPath $cfgPath *>&1 | Out-String)
Write-Host $output

Assert-Contains $output 'runtime=codex profile_model=gpt-5.6-luna active_model=gpt-5.6-luna' 'Codex Luna default'
Assert-Contains $output '-m gpt-5.6-luna' 'Codex CLI model flag'
Assert-Contains $output 'model_reasoning_effort=medium' 'Codex reasoning flag'
Assert-Contains $output 'runtime=claude profile_model=opus active_model=opus' 'Claude Opus default'
Assert-Contains $output '--model opus' 'Claude CLI model flag'
Assert-Contains $output 'provider override: claude (per-envelope)' 'one-wake provider override'
Assert-Contains $output "provider override 'claude' has no profile/wake for 'Iris' -> ignored" 'missing provider profile is safe'
Assert-Contains $output 'model override: opus -> opus (runtime=claude, this wake only)' 'Claude one-wake model override'
Assert-Contains $output 'model override: sol -> gpt-5.6-sol (runtime=codex, this wake only)' 'Codex alias normalization'

$doneCount = @(Get-ChildItem -LiteralPath (Join-Path $scratch 'done') -Recurse -Filter '*.md' -File).Count
if ($doneCount -ne 5) { throw "FAIL [archive count] expected 5, got $doneCount" }
Write-Host 'PASS [archive count]'
Write-Host 'PROVIDER PROFILE TESTS: PASS'
