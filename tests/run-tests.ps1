# run-tests.ps1 - Test harness for rin.ps1 (the deterministic mail router).
# READ-ONLY on the live rin.ps1 / config.json / mailbox. Everything here is self-contained
# under tests\: a scratch mailbox + a dry_run config so NO real agent is ever woken.
#
# What it does each run (idempotent / re-runnable):
#   1. wipe & recreate tests\_scratch_mailbox\ (clean root; rin.ps1 auto-creates the subdirs)
#   2. copy tests\envelopes\*.md into the scratch inbox, stamping ascending LastWriteTime so
#      Rin (which sorts inbox by LastWriteTime) processes them in filename order -> the
#      runaway-guard thread's 4 hops run in sequence.
#   3. run rin.ps1 -ConfigPath tests\config.test.json  (dry_run => logs wakes, no exec)
#   4. dump the resulting state of every mailbox folder (file counts + names) and the FULL
#      contents of every non-folder file in the mailbox root + logs\ (sidecars: .hops.json,
#      and any NEW ones a future feature adds - .seen.jsonl / .leases.json / handoffs.ndjson ...).
#
# Usage:   powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1
#          (run from the Rin\ dir, or anywhere - paths are resolved from $PSScriptRoot)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$testsDir   = $PSScriptRoot
$rinDir     = Split-Path $testsDir -Parent
$rinScript  = Join-Path $rinDir 'rin.ps1'
$configPath = Join-Path $testsDir 'config.test.json'
$envDir     = Join-Path $testsDir 'envelopes'
$scratch    = Join-Path $testsDir '_scratch_mailbox'

function Hr($t) { Write-Host ""; Write-Host ("=" * 78); Write-Host "  $t"; Write-Host ("=" * 78) }

# ---- sanity ----
foreach ($p in @($rinScript, $configPath, $envDir)) {
    if (-not (Test-Path $p)) { throw "missing required path: $p" }
}

# ---- 1. wipe & recreate the scratch mailbox (clean root) ----
Hr "1. RESET scratch mailbox"
if (Test-Path $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $scratch 'inbox') | Out-Null
Write-Host "  wiped + recreated: $scratch"

# ---- 2. drop test envelopes into the scratch inbox (ascending mtime = deterministic order) ----
Hr "2. SEED inbox with test envelopes"
$inbox = Join-Path $scratch 'inbox'
$envelopes = Get-ChildItem -Path $envDir -Filter '*.md' -File | Sort-Object Name
$t = (Get-Date).AddMinutes(-10)
foreach ($e in $envelopes) {
    $dest = Join-Path $inbox $e.Name
    Copy-Item -LiteralPath $e.FullName -Destination $dest -Force
    (Get-Item -LiteralPath $dest).LastWriteTime = $t
    $t = $t.AddSeconds(1)   # strictly ascending so Sort-Object LastWriteTime == filename order
    Write-Host "  seeded: $($e.Name)"
}

# ---- 3. run the router under test (dry_run) ----
Hr "3. RUN rin.ps1 -ConfigPath config.test.json  (dry_run)"
& $rinScript -ConfigPath $configPath
Write-Host ""
Write-Host "  (rin.ps1 exited)"

# ---- 4. dump resulting mailbox state ----
Hr "4. RESULT: mailbox folder state (file counts + names)"
# enumerate every subdir under the scratch mailbox (recursive), show the .md files in each
$allDirs = Get-ChildItem -Path $scratch -Recurse -Directory -Force | Sort-Object FullName
# include the root itself so root-level sidecars are visible in the tree view too
$dirList = @((Get-Item -LiteralPath $scratch)) + $allDirs
foreach ($d in $dirList) {
    $rel = $d.FullName.Substring($scratch.Length).TrimStart('\'); if (-not $rel) { $rel = '<root>' }
    $files = Get-ChildItem -LiteralPath $d.FullName -File -Force | Sort-Object Name
    Write-Host ("  [{0}]  ({1} file{2})" -f $rel, $files.Count, $(if ($files.Count -eq 1){''}else{'s'}))
    foreach ($f in $files) { Write-Host "       - $($f.Name)" }
}

# ---- dump ALL non-folder files in the mailbox root + logs\ (sidecars, current & future) ----
Hr "5. SIDECAR DUMP: every non-folder file in mailbox root + logs\"
$sidecarFiles = @()
# mailbox root (depth 0): .hops.json, .rin.lock (released on exit), .seen.jsonl, .leases.json, ...
$sidecarFiles += Get-ChildItem -LiteralPath $scratch -File -Force
# logs\ lives next to rin.ps1 (rin.ps1 writes logs to $PSScriptRoot\logs), NOT under the mailbox.
$logsDir = Join-Path $rinDir 'logs'
if (Test-Path $logsDir) {
    # only the NDJSON/handoff-style sidecars + rin.log tail are interesting; list everything, dump small ones
    $sidecarFiles += Get-ChildItem -LiteralPath $logsDir -File -Force | Where-Object { $_.Name -match '\.(ndjson|jsonl|json)$' }
}
if (-not $sidecarFiles) {
    Write-Host "  (no sidecar files found)"
} else {
    foreach ($f in ($sidecarFiles | Sort-Object FullName)) {
        Write-Host ""
        Write-Host "  --- $($f.FullName)  ($($f.Length) bytes) ---"
        try {
            $content = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
            if ([string]::IsNullOrWhiteSpace($content)) { Write-Host "  (empty)" }
            else { $content.TrimEnd() -split "`n" | ForEach-Object { Write-Host "    $_" } }
        } catch { Write-Host "  (could not read: $_)" }
    }
}

Hr "6. HARD READ-ONLY SECURITY GUARDS"
& (Join-Path $testsDir 'verify-readonly.ps1')

Hr "DONE"
Write-Host "  Re-run any time: powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1"
