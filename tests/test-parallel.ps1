# test-parallel.ps1 - real async scheduler smoke test using sleeping PowerShell stubs (no agent wake).
$ErrorActionPreference = 'Stop'
$rinDir = Split-Path $PSScriptRoot -Parent
$rin = Join-Path $rinDir 'rin.ps1'
$tmp = Join-Path $env:TEMP ("rin-parallel-" + [guid]::NewGuid().ToString('N').Substring(0,8))
$mailbox = Join-Path $tmp 'mailbox'
$agentHome = Join-Path $tmp 'agent\Dex'
$shared = Join-Path $tmp 'shared'
$config = Join-Path $tmp 'config.json'
$fail = 0

function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}
function Wait-RunsFinished([int]$seconds=15, [string]$root=$mailbox) {
    $limit = (Get-Date).AddSeconds($seconds)
    do {
        $runs = @(Get-ChildItem (Join-Path $root '.runs\active') -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object {
            try { Get-Content -Raw -Encoding UTF8 $_.FullName | ConvertFrom-Json } catch {}
        })
        if ($runs.Count -gt 0 -and @($runs | Where-Object { $_.state -ne 'finished' }).Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $limit)
    return $false
}

try {
    foreach ($d in @($mailbox,$agentHome,$shared)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    foreach ($p in @('P1','P2','P3')) { New-Item -ItemType Directory -Force -Path (Join-Path $tmp "Project\$p") | Out-Null }
    $cfg = [ordered]@{
        dry_run=$false; mailbox=$mailbox; default_to='Dex'; max_hops=9; upgrades_v2=$true
        max_delivery=3; lease_seconds=60; parallel_wakes=3; run_stale_seconds=30
        base=$tmp; shared='shared'; projects=[ordered]@{P1='Project\P1';P2='Project\P2';P3='Project\P3'}
        agents=[ordered]@{
            Dex=[ordered]@{
                scope='project'; runtime='claude'; cwd=$agentHome; max_concurrency=3; max_concurrency_per_project=1
                wake='powershell -NoProfile -Command "Start-Sleep -Seconds 2; exit 0"'
            }
        }
    }
    $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding UTF8
    New-Item -ItemType Directory -Force -Path (Join-Path $mailbox 'inbox') | Out-Null
    $items = @(
        @{name='01-p1a.md'; project='P1'}, @{name='02-p1b.md'; project='P1'},
        @{name='03-p2.md'; project='P2'},  @{name='04-p3.md'; project='P3'}
    )
    foreach ($it in $items) {
        "---`r`nto: Dex`r`nfrom: Test`r`nproject: $($it.project)`r`nmission_id: $($it.name)`r`nsubject: parallel stub`r`n---`r`nbody" |
            Set-Content -LiteralPath (Join-Path $mailbox "inbox\$($it.name)") -Encoding UTF8
    }

    $sw = [Diagnostics.Stopwatch]::StartNew(); & $rin -ConfigPath $config | Out-Null; $sw.Stop()
    Start-Sleep -Milliseconds 500
    $activeFiles = @(Get-ChildItem (Join-Path $mailbox '.runs\active') -Filter '*.json' -File)
    $active = @($activeFiles | ForEach-Object { Get-Content -Raw -Encoding UTF8 $_.FullName | ConvertFrom-Json })
    Check 'first drain returns without waiting for 2s workers' ($sw.Elapsed.TotalSeconds -lt 1.8)
    Check 'global scheduler launches three sessions' ($active.Count -eq 3)
    $heldP1 = @(Get-ChildItem (Join-Path $mailbox 'inbox') -Filter '*.md' -File | Where-Object { (Get-Content -Raw $_.FullName) -match '(?m)^project:\s*P1\s*$' })
    Check 'same-project quota holds one of the two P1 envelopes' ($heldP1.Count -eq 1)
    Check 'run records expose PID and heartbeat' (@($active | Where-Object { $_.runner_pid -and $_.heartbeat_at }).Count -eq 3)

    Check 'first wave finishes in runners' (Wait-RunsFinished 15)
    & $rin -ConfigPath $config | Out-Null
    Start-Sleep -Milliseconds 400
    Check 'router harvests first wave into done' (@(Get-ChildItem (Join-Path $mailbox 'done') -Recurse -Filter '*.md' -File).Count -eq 3)
    Check 'held same-project envelope launches after capacity frees' (@(Get-ChildItem (Join-Path $mailbox '.runs\active') -Filter '*.json' -File).Count -eq 1)

    Check 'second wave finishes' (Wait-RunsFinished 15)
    & $rin -ConfigPath $config | Out-Null
    Check 'all four envelopes complete exactly once' (@(Get-ChildItem (Join-Path $mailbox 'done') -Recurse -Filter '*.md' -File).Count -eq 4)
    Check 'no envelope remains queued or processing' (
        @(Get-ChildItem (Join-Path $mailbox 'inbox') -Filter '*.md' -File).Count -eq 0 -and
        @(Get-ChildItem (Join-Path $mailbox 'processing') -Filter '*.md' -File).Count -eq 0)
    Check 'four finalized run records retained in history' (@(Get-ChildItem (Join-Path $mailbox '.runs\history') -Filter '*.json' -File).Count -eq 4)

    # Native-child reservation pool: logical budget may be X, but economy mode clamps peak children
    # to one and holds a second child-capable parent until that reservation is released.
    $childMailbox = Join-Path $tmp 'child-slot-mailbox'
    New-Item -ItemType Directory -Force -Path (Join-Path $childMailbox 'inbox') | Out-Null
    $cfg.mailbox = $childMailbox
    $cfg.parallel_wakes = 3
    $cfg.subagent_global_slots = 1
    $cfg.agents.Dex.subagent_budget_default = 1
    $cfg.agents.Dex.subagent_concurrency_default = 1
    $cfg.agents.Dex.wake = 'powershell -NoProfile -Command "Write-Output child=$env:RIN_SUBAGENT_CONCURRENCY; Start-Sleep -Seconds 2; exit 0"'
    $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding UTF8
    $send = Join-Path $rinDir 'send.ps1'
    & $send -ConfigPath $config -To Dex -From Test -Body 'metadata probe' -SubagentPolicy allowed -SubagentBudget 5 -SubagentConcurrency 1 | Out-Null
    $probe = Get-ChildItem (Join-Path $childMailbox 'inbox') -Filter '*.md' -File | Select-Object -First 1
    $probeRaw = Get-Content -Raw -Encoding UTF8 $probe.FullName
    Check 'send stamps subagent budget and concurrency' ($probeRaw -match '(?m)^subagent_budget:\s*5\s*$' -and $probeRaw -match '(?m)^subagent_concurrency:\s*1\s*$')
    Remove-Item -LiteralPath $probe.FullName -Force
    $rejected = $false
    try { & $send -ConfigPath $config -To Dex -From Test -Body 'invalid metadata' -SubagentPolicy allowed -SubagentBudget 1 -SubagentConcurrency 2 | Out-Null }
    catch { $rejected = $true }
    Check 'send rejects concurrency greater than budget' $rejected
    $heavy = Join-Path $childMailbox 'inbox\01-heavy.md'
    "---`r`nto: Dex`r`nfrom: Test`r`nproject: P1`r`nmission_id: child-heavy`r`nsubject: child heavy`r`nsubagent_policy: allowed`r`nsubagent_budget: 5`r`nsubagent_concurrency: 3`r`n---`r`nbody" |
        Set-Content -LiteralPath $heavy -Encoding UTF8
    (Get-Item -LiteralPath $heavy).LastWriteTime = (Get-Date).AddSeconds(-10)
    "---`r`nto: Dex`r`nfrom: Test`r`nproject: P2`r`nmission_id: child-default`r`nsubject: child default`r`nsubagent_policy: inherit`r`n---`r`nbody" |
        Set-Content -LiteralPath (Join-Path $childMailbox 'inbox\02-default.md') -Encoding UTF8
    "---`r`nto: Dex`r`nfrom: Test`r`nproject: P3`r`nmission_id: child-forbidden`r`nsubject: no child`r`nsubagent_policy: forbidden`r`n---`r`nbody" |
        Set-Content -LiteralPath (Join-Path $childMailbox 'inbox\03-forbidden.md') -Encoding UTF8
    & $rin -ConfigPath $config | Out-Null
    Start-Sleep -Milliseconds 500
    $childRuns = @(Get-ChildItem (Join-Path $childMailbox '.runs\active') -Filter '*.json' -File | ForEach-Object { Get-Content -Raw -Encoding UTF8 $_.FullName | ConvertFrom-Json })
    $heavyRun = $childRuns | Where-Object { $_.mission_id -eq 'child-heavy' } | Select-Object -First 1
    Check 'economy pool launches one child-capable parent while no-child work still runs' ($childRuns.Count -eq 2 -and @($childRuns | Where-Object { [int]$_.reserved_child_slots -eq 1 }).Count -eq 1 -and @(Get-ChildItem (Join-Path $childMailbox 'inbox') -Filter '*.md' -File).Count -eq 1)
    Check 'budget 5 is retained but requested peak 3 is clamped to one reserved child' (
        [int]$heavyRun.subagent_budget -eq 5 -and [int]$heavyRun.requested_child_concurrency -eq 3 -and [int]$heavyRun.reserved_child_slots -eq 1)
    Check 'child-reserved first parent finishes' (Wait-RunsFinished 15 $childMailbox)
    $finishedChildRun = Get-ChildItem (Join-Path $childMailbox '.runs\active') -Filter '*.json' -File | ForEach-Object { Get-Content -Raw -Encoding UTF8 $_.FullName | ConvertFrom-Json } | Where-Object { $_.mission_id -eq 'child-heavy' } | Select-Object -First 1
    Check 'effective child concurrency reaches worker environment' ($finishedChildRun.transcript -and (Get-Content -Raw -Encoding UTF8 $finishedChildRun.transcript) -match 'child=1')
    & $rin -ConfigPath $config | Out-Null
    Start-Sleep -Milliseconds 400
    Check 'second Dex parent launches after child slot returns' (@(Get-ChildItem (Join-Path $childMailbox '.runs\active') -Filter '*.json' -File).Count -eq 1)
    Check 'default Dex reservation is one child' (
        [int]((Get-ChildItem (Join-Path $childMailbox '.runs\active') -Filter '*.json' -File | Select-Object -First 1 | ForEach-Object { (Get-Content -Raw -Encoding UTF8 $_.FullName | ConvertFrom-Json).reserved_child_slots })) -eq 1)
    Check 'child-reserved second parent finishes' (Wait-RunsFinished 15 $childMailbox)
    & $rin -ConfigPath $config | Out-Null
    Check 'all three child-policy variants finalize' (@(Get-ChildItem (Join-Path $childMailbox 'done') -Recurse -Filter '*.md' -File).Count -eq 3)

    # Kill-switch contract: parallel_wakes=1 must preserve the original blocking behavior exactly.
    $serialMailbox = Join-Path $tmp 'serial-mailbox'
    New-Item -ItemType Directory -Force -Path (Join-Path $serialMailbox 'inbox') | Out-Null
    $cfg.mailbox = $serialMailbox
    $cfg.parallel_wakes = 1
    $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding UTF8
    "---`r`nto: Dex`r`nfrom: Test`r`nproject: P1`r`nmission_id: serial-fallback`r`nsubject: serial stub`r`n---`r`nbody" |
        Set-Content -LiteralPath (Join-Path $serialMailbox 'inbox\serial.md') -Encoding UTF8
    $serialTimer = [Diagnostics.Stopwatch]::StartNew(); & $rin -ConfigPath $config | Out-Null; $serialTimer.Stop()
    Check 'parallel_wakes=1 blocks until worker exits' ($serialTimer.Elapsed.TotalSeconds -ge 1.8)
    Check 'serial fallback archives immediately without run registry entry' (
        @(Get-ChildItem (Join-Path $serialMailbox 'done') -Recurse -Filter '*.md' -File).Count -eq 1 -and
        @(Get-ChildItem (Join-Path $serialMailbox '.runs\active') -Filter '*.json' -File).Count -eq 0)

    # Crash recovery: a run with dead PIDs and a stale heartbeat must become reclaimable, not be
    # mistaken for live work forever.
    $orphanMailbox = Join-Path $tmp 'orphan-mailbox'
    foreach ($d in @('inbox','processing','.runs\active')) { New-Item -ItemType Directory -Force -Path (Join-Path $orphanMailbox $d) | Out-Null }
    $cfg.mailbox = $orphanMailbox
    $cfg.parallel_wakes = 3
    $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding UTF8
    "---`r`nto: Dex`r`nfrom: Test`r`nproject: P1`r`nmission_id: orphan`r`nsubject: orphan stub`r`n---`r`nbody" |
        Set-Content -LiteralPath (Join-Path $orphanMailbox 'processing\orphan.md') -Encoding UTF8
    [ordered]@{
        run_id='orphan-run';state='running';async=$true;envelope='orphan.md';envelope_base='orphan';agent='Dex';project='P1';mission_id='orphan'
        started_at=(Get-Date).AddMinutes(-10).ToUniversalTime().ToString('o');heartbeat_at=(Get-Date).AddMinutes(-10).ToUniversalTime().ToString('o')
        runner_pid=999999;command_pid=999998;command_b64='';expects=@();cwd=$agentHome;log_dir=(Join-Path $rinDir 'logs')
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $orphanMailbox '.runs\active\orphan-run.json') -Encoding UTF8
    & $rin -ConfigPath $config | Out-Null
    Check 'dead PID + stale heartbeat run is reclaimed to inbox' ((Test-Path (Join-Path $orphanMailbox 'inbox\orphan.md')))
    Check 'orphaned run is retained in history for audit' (@(Get-ChildItem (Join-Path $orphanMailbox '.runs\history') -Filter 'orphaned_*.json' -File).Count -eq 1)
} finally {
    # All stub runners have completed before cleanup on the normal path. On failure, wait briefly so a
    # helper does not race deletion of this bounded temp tree.
    Start-Sleep -Seconds 3
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($fail -gt 0) { throw "$fail parallel scheduler test(s) failed" }
Write-Host 'PARALLEL SCHEDULER OK' -ForegroundColor Green
