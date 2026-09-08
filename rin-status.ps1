# rin-status.ps1 - human-readable Rin board: who holds the work + what it waits on.
# Read-only (no mailbox mutation). Called each cycle by the visible rin-auto loop. PS5.1.
# ponytail: derives "who has it" from live queue folders only; old wake logs are history,
# not evidence that an agent still holds current work.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$here = $PSScriptRoot
$mb   = Join-Path $here 'mailbox'
$now  = (Get-Date).ToString('HH:mm:ss')
$cfg  = Get-Content -Raw -Path (Join-Path $here 'config.json') -Encoding UTF8 | ConvertFrom-Json

# read YAML-ish frontmatter (key: value lines between the first two --- fences)
function Get-FM($file) {
    $fm = @{}; $inside = $false; $seen = 0
    foreach ($line in [System.IO.File]::ReadAllLines($file)) {
        if ($line -eq '---') { $seen++; if ($seen -ge 2) { break }; $inside = $true; continue }
        if ($inside -and $line -match '^\s*([a-zA-Z_]+):\s*(.+?)\s*$') { $fm[$matches[1]] = $matches[2] }
    }
    $fm
}
# pull the "asks" out of an envelope body so the owner-gate can show WHAT waits, not just a subject.
# Prefers numbered items (the escalation convention: "ต้องขอ...ตัดสิน N ข้อ" -> 1. 2. 3.), falls back
# to bullets. ponytail: heuristic — an envelope that states its asks as prose shows none (subject only).
function Get-Asks($file) {
    $body = $false; $seen = 0; $num = @(); $bul = @()
    foreach ($line in [System.IO.File]::ReadAllLines($file)) {
        if ($line -eq '---') { $seen++; if ($seen -ge 2) { $body = $true }; continue }
        if (-not $body) { continue }
        if ($line -match '^\s*\d+\.\s+(.+)$')    { $num += $matches[1] }
        elseif ($line -match '^\s*[-*]\s+(.+)$') { $bul += $matches[1] }
    }
    $items = if ($num.Count) { $num } else { $bul }
    @($items | ForEach-Object {
        $t = ($_ -replace '\*\*', '' -replace '`', '').Trim()
        if ($t.Length -gt 66) { $t = $t.Substring(0, 65) + '…' }
        $t
    } | Select-Object -First 8)
}
function MdCount($p) { @(Get-ChildItem $p -Recurse -Force -File -Filter '*.md' -ErrorAction SilentlyContinue).Count }

$inbox = @(Get-ChildItem "$mb\inbox"      -Force -File -Filter '*.md' -ErrorAction SilentlyContinue)
$proc  = @(Get-ChildItem "$mb\processing" -Force -File -Filter '*.md' -ErrorAction SilentlyContinue)
# recurse for-owner but SKIP _-prefixed archive folders (_resolved-<date>/, _review/) — those are
# handled/parked, not live owner-gate items. Without this the board double-counts answered mail.
$owner = @(Get-ChildItem "$mb\for-owner"  -Recurse -Force -File -Filter '*.md' -ErrorAction SilentlyContinue |
           Where-Object { $_.FullName -notmatch '\\for-owner\\_' })
$blocked = MdCount "$mb\blocked"; $dead = MdCount "$mb\_deadletter"

# decide holder + what-it-waits-on (priority: owner-gate > in-transit > queued > empty)
if ($owner.Count -gt 0) {
    $holder = "OWNER (คุณTop)"; $waiting = "คุณTop เคาะ $($owner.Count) เรื่อง (รายละเอียดด้านล่าง ↓)"; $hc = 'Yellow'
} elseif ($proc.Count -gt 0) {
    $f = Get-FM $proc[0].FullName
    $holder = "เดินสาร -> $($f['to'])"; $waiting = "Rin ปลุก $($f['to']) รับ: $($f['subject'])"; $hc = 'White'
} elseif ($inbox.Count -gt 0) {
    $f = Get-FM $inbox[0].FullName
    $holder = "คิว Rin"; $waiting = "route ไป $($f['to']): $($f['subject'])"; $hc = 'White'
} else {
    $holder = '– ไม่มีงานค้าง'; $waiting = '– ไม่มี'; $hc = 'Gray'
}

# router lock state
$lockTxt = 'ปลด (ไม่มี router ถือ lock)'
$lockFile = "$mb\.rin.lock"
if (Test-Path $lockFile) {
    try {
        $l = Get-Content $lockFile -Raw | ConvertFrom-Json
        $lockTxt = if (Get-Process -Id $l.pid -ErrorAction SilentlyContinue) { "PID $($l.pid) กำลัง drain (ปกติ)" }
                   else { "stale: PID $($l.pid) ตายแล้ว -> ลบ .rin.lock ได้" }
    } catch {}
}

# --- liveness board -----------------------------------------------------------------------------
# Async mode uses Rin's first-class per-session registry (PID + heartbeat + envelope + project).
# Serial fallback retains the older transcript-mtime heuristic for compatibility.
# Rin's own wake-log (logs\*.log) is NOT usable for this: the agent's stdout is redirected and only
# lands when the process exits, so a RUNNING agent has no log file at all. Verified 2026-07-16:
# rin.log said "waking Dex -> logs\20260716-230836_Dex_...log" while that file did not exist and Dex
# had been working 80 minutes; the board printed "ไม่มีใครทำอยู่" the whole time.
#   Claude agents: ~\.claude\projects\<cwd-slug>\*.jsonl (agent name is attributable)
#   Codex agents : ~\.codex\sessions\**\rollout-*.jsonl (not attributable from the path), so bind the
#     newest rollout only to the Codex recipient whose envelope is currently in processing/. Rin wakes
#     synchronously, therefore at most one routed worker owns that wake at a time.
# ponytail: mtime only, no parsing. Ceiling: a HUNG agent still reads as alive for 10m, because its
#   transcript was touched recently — this board proves liveness, not progress.
$nowDt = Get-Date
$live = @()
$useRunRegistry = ($cfg.parallel_wakes -and [int]$cfg.parallel_wakes -gt 1)
if ($useRunRegistry) {
    foreach ($rf in @(Get-ChildItem "$mb\.runs\active" -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -Raw -Encoding UTF8 -LiteralPath $rf.FullName | ConvertFrom-Json
            if ($r.state -notmatch '^(starting|running)$') { continue }
            $beat = if ($r.heartbeat_at) { [datetime]::Parse([string]$r.heartbeat_at).ToLocalTime() } else { $rf.LastWriteTime }
            $envPath = Join-Path "$mb\processing" ([string]$r.envelope)
            $subject = '-'
            if (Test-Path -LiteralPath $envPath) { $subject = (Get-FM $envPath)['subject']; if (-not $subject) { $subject = '-' } }
            $pidText = if ($r.command_pid) { [string]$r.command_pid } elseif ($r.runner_pid) { [string]$r.runner_pid } else { '-' }
            $childSlots = if ($r.reserved_child_slots) { [int]$r.reserved_child_slots } else { 0 }
            $live += [pscustomobject]@{ Agent=[string]$r.agent; Subject=$subject; M=$beat; Pid=$pidText; Project=[string]$r.project; RunId=[string]$r.run_id; ChildSlots=$childSlots }
        } catch {}
    }
}

function Get-EffectiveRuntime([string]$agentName) {
    $en = $proc | Where-Object { (Get-FM $_.FullName)['to'] -eq $agentName } | Select-Object -First 1
    if ($en) {
        $fm = Get-FM $en.FullName
        if ($fm['provider'] -match '^(claude|codex)$') { return $fm['provider'].ToLowerInvariant() }
    }
    $entry = $cfg.agents.$agentName
    if ($entry -and $entry.runtime -match '^(claude|codex)$') { return ([string]$entry.runtime).ToLowerInvariant() }
    return 'claude'
}

if (-not $useRunRegistry) {
$projRoot = Join-Path $env:USERPROFILE '.claude\projects'
if (Test-Path $projRoot) {
    foreach ($d in @(Get-ChildItem $projRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($d.Name -notmatch 'agent-([A-Za-z]+)$') { continue }
        $agent = $matches[1]
        if ($agent -eq 'Rex') { continue }   # Rex = the session คุณTop is already looking at, not a routed worker
        if ((Get-EffectiveRuntime $agent) -ne 'claude') { continue }
        $t = Get-ChildItem $d.FullName -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($t) { $live += [PSCustomObject]@{ Agent = $agent; Subject = '-'; M = $t.LastWriteTime } }
    }
}
$cxRoot = Join-Path $env:USERPROFILE '.codex\sessions'
$codexEnvelope = $proc | Where-Object {
    $target = (Get-FM $_.FullName)['to']
    $target -and (Get-EffectiveRuntime $target) -eq 'codex'
} | Select-Object -First 1
if ($codexEnvelope -and (Test-Path $cxRoot)) {
    $codexAgent = (Get-FM $codexEnvelope.FullName)['to']
    $t = Get-ChildItem $cxRoot -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
         Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($t) { $live += [PSCustomObject]@{ Agent = $codexAgent; Subject = '-'; M = $t.LastWriteTime } }
}
$live = @($live | Where-Object { ($nowDt - $_.M).TotalMinutes -lt 10 } | Sort-Object M -Descending)

# name the ball: the envelope sitting in processing/ addressed to that agent (transcripts carry no
# envelope id, and processing/ is by definition the mail being worked right now).
foreach ($w in $live) {
    $en = $proc | Where-Object { (Get-FM $_.FullName)['to'] -eq $w.Agent } | Select-Object -First 1
    if ($en) { $s = (Get-FM $en.FullName)['subject']; if ($s) { $w.Subject = $s } }
}
}

Clear-Host
Write-Host ("== RIN STATUS · {0} ===========================" -f $now) -ForegroundColor Cyan
Write-Host ""
Write-Host "  กำลังทำงาน      :  " -NoNewline
if ($live.Count -eq 0) {
    $idleText = if ($useRunRegistry) { '– ไม่มี active worker session ใน run registry' } else { '– ไม่มีใครทำอยู่ (transcript เงียบเกิน 10 นาที = idle)' }
    Write-Host $idleText -ForegroundColor DarkGray
} else {
    Write-Host ""
    foreach ($w in $live) {
        $age  = $nowDt - $w.M
        $secs = [int]$age.TotalSeconds
        if ($secs -lt 90) { $col = 'Green';  $tag = "active ${secs}s" }
        else              { $col = 'Yellow'; $tag = "เงียบ $([int]$age.TotalMinutes)m (รอผล/คิด?)" }
        $subj = $w.Subject; if ($subj.Length -gt 38) { $subj = $subj.Substring(0, 37) + '…' }
        $session = if ($useRunRegistry) { "pid:$($w.Pid) · $($w.Project) · child:$($w.ChildSlots)" } else { $tag }
        Write-Host ("     ● {0,-6} · {1,-38} · {2} · {3}" -f $w.Agent, $subj, $session, $tag) -ForegroundColor $col
    }
}
Write-Host ""
$ownerMode = 'active'; $actingOwner = 'Top'
try {
    $stateRel = if ($cfg.owner_state) { [string]$cfg.owner_state } else { 'shared\owner-mode.json' }
    $statePath = if ([IO.Path]::IsPathRooted($stateRel)) { $stateRel } else { Join-Path ([string]$cfg.base) $stateRel }
    if (Test-Path -LiteralPath $statePath) {
        $os = Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json
        if ($os.owner_mode -eq 'delegated' -and $os.acting_owner) { $ownerMode = 'delegated'; $actingOwner = [string]$os.acting_owner }
    }
} catch {}
Write-Host "  owner mode       :  " -NoNewline
if ($ownerMode -eq 'delegated') { Write-Host "delegated → $actingOwner (Acting Owner)" -ForegroundColor Yellow }
else { Write-Host "active → Top" -ForegroundColor Green }
Write-Host ""
$vacationAgents = @($cfg.agents.PSObject.Properties | Where-Object {
    $_.Value.availability -and ([string]$_.Value.availability).Trim().ToLowerInvariant() -eq 'vacation'
} | ForEach-Object { $_.Name } | Sort-Object)
Write-Host "  พักร้อน/เรียกไม่ได้:  " -NoNewline
if ($vacationAgents.Count -eq 0) {
    Write-Host "– ไม่มี" -ForegroundColor DarkGray
} else {
    Write-Host ($vacationAgents -join ', ') -ForegroundColor Yellow
}
Write-Host ""
Write-Host "  ตอนนี้งานอยู่ที่ :  " -NoNewline; Write-Host $holder -ForegroundColor $hc
Write-Host "  รออะไร          :  " -NoNewline; Write-Host $waiting -ForegroundColor $hc
Write-Host ""
Write-Host ("  ท่อ Rin         :  คิวรอส่ง:{0}  รอคุณTop:{1}  ส่งไม่สำเร็จ:{2}  วนซ้ำจนหยุด:{3}" -f `
    $inbox.Count, $owner.Count, $blocked, $dead) -ForegroundColor DarkGray
Write-Host ("  router lock     :  {0}" -f $lockTxt) -ForegroundColor DarkGray
if ($cfg.subagent_global_slots -ne $null) {
    $reservedChildren = 0
    foreach ($w in $live) { if ($w.ChildSlots) { $reservedChildren += [int]$w.ChildSlots } }
    Write-Host ("  native children :  reserved {0}/{1}" -f $reservedChildren,[int]$cfg.subagent_global_slots) -ForegroundColor DarkGray
}

# --- owner-gate detail: for each 'to: Owner' envelope show from->to + the asks (who to command + what) ---
if ($owner.Count -gt 0) {
    Write-Host ""
    Write-Host ("  -- รอคุณTop ตัดสิน ({0} เรื่อง) ----------------------" -f $owner.Count) -ForegroundColor Yellow
    foreach ($o in $owner) {
        $f = Get-FM $o.FullName
        Write-Host ""
        Write-Host ("   > [{0}] {1}" -f $f['project'], $f['subject']) -ForegroundColor White
        Write-Host ("     จดหมาย: {0} -> {1}   (ตอบ/สั่งผ่าน: {0})" -f $f['from'], $f['to']) -ForegroundColor Cyan
        $asks = @(Get-Asks $o.FullName)
        if ($asks.Count -gt 0) {
            Write-Host "     สิ่งที่ต้องเคาะ:" -ForegroundColor DarkGray
            $i = 0
            foreach ($a in $asks) { $i++; Write-Host ("       {0}. {1}" -f $i, $a) -ForegroundColor Gray }
        }
    }
    Write-Host "  ------------------------------------------------" -ForegroundColor Yellow
}
Write-Host "===============================================" -ForegroundColor Cyan
