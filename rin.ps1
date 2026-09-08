# rin.ps1 - Rin the Router (script-based, deterministic). ASCII-only on purpose
# (Windows PowerShell 5.1 misparses non-ASCII .ps1 without a BOM).
# Watches mailbox/inbox for envelope .md files, reads frontmatter 'to:', wakes the right agent.
# Follows Team_rule.md:
#   #1 atomic handoff (sender writes .staging then moves into inbox)
#   #2 Rin moves inbox -> processing on pickup (no double pickup)
#   exit-code check: failed wake -> blocked/ (not archived as done)

param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$Project,   # process ONLY envelopes whose 'project:' tag equals this (others left untouched in inbox)
    [string]$Resume,    # clear the per-project pause flag for this project, then run normally
    [string]$Pause,     # manually HOLD a lane (drop the _paused/<project> flag and exit; no drain)
    [switch]$SelfTest   # run the A1 verify self-check against temp fixtures and exit (no mailbox drain)
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# ---- load config ----
# -Encoding UTF8: config.json is UTF-8 (no BOM) and contains Thai project paths (e.g. khao-maew).
# PS5.1 Get-Content defaults to ANSI -> Thai mojibake -> Test-Path fails -> that lane's add-dir breaks.
$cfg = Get-Content -Raw -Path $ConfigPath -Encoding UTF8 | ConvertFrom-Json
$mailboxRoot = if ([IO.Path]::IsPathRooted($cfg.mailbox)) { $cfg.mailbox } else { Join-Path $PSScriptRoot $cfg.mailbox }

# runaway guard: same mission_id woken more than max_hops times without closing -> escalate to owner.
# (3-strikes rule: "if the same issue is not resolved in N tries, come ask me.")
$maxHops  = if ($cfg.max_hops) { [int]$cfg.max_hops } else { 3 }
$hopsFile = Join-Path $mailboxRoot '.hops.json'

# ---- v2 reliability upgrades (Top 2026-06-27): idempotency, dead-letter, lease, backoff, handoff log ----
# Master kill-switch: set "upgrades_v2": false in config.json to revert to pre-upgrade behavior if a
# regression appears. Knobs below tune thresholds. All new sidecars live next to .hops.json.
$up           = if ($null -ne $cfg.upgrades_v2) { [bool]$cfg.upgrades_v2 } else { $true }
$maxDelivery  = if ($cfg.max_delivery)  { [int]$cfg.max_delivery }  else { 3 }    # reclaims before dead-letter
$leaseSeconds = if ($cfg.lease_seconds) { [int]$cfg.lease_seconds } else { 900 }  # processing/ lease window (observability)
$seenFile     = Join-Path $mailboxRoot '.seen.jsonl'     # #1 idempotency: completed envelope ids
$deliverFile  = Join-Path $mailboxRoot '.delivery.json'  # #2/#4 per-envelope reclaim count + next_eligible
$leaseFile    = Join-Path $mailboxRoot '.leases.json'    # #3 processing/ lease stamps (self-pruned each run)

$dirs = @{
    staging    = Join-Path $mailboxRoot '.staging'
    inbox      = Join-Path $mailboxRoot 'inbox'
    processing = Join-Path $mailboxRoot 'processing'
    done       = Join-Path $mailboxRoot 'done'
    blocked    = Join-Path $mailboxRoot 'blocked'
    for_owner  = Join-Path $mailboxRoot 'for-owner'   # human-in-loop: reports for the manager wait here for the owner
    for_rex    = Join-Path $mailboxRoot 'for-rex'     # mailbox-only delivery for the live board session (Rex): no wake, no halt
    vacation   = Join-Path $mailboxRoot '_vacation'   # unavailable agents: preserve mail here without wake/delivery until owner reactivates them
    paused     = Join-Path $mailboxRoot '_paused'     # per-project pause flags: a file named <project> here = that lane is held
    deadletter = Join-Path $mailboxRoot '_deadletter' # #2 repeatedly-orphaned (poison/stuck) envelopes parked for owner review
    unverified = Join-Path $mailboxRoot '_unverified' # A1: woke OK but declared 'expects:' deliverables missing -> parked (NOT done)
    runs        = Join-Path $mailboxRoot '.runs'       # one JSON per async worker session; router is sole envelope/ledger owner
}
foreach ($d in $dirs.Values) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
$runActiveDir  = Join-Path $dirs.runs 'active'
$runHistoryDir = Join-Path $dirs.runs 'history'
foreach ($d in @($runActiveDir,$runHistoryDir)) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
$parallelWakes = if ($cfg.parallel_wakes) { [math]::Max(1,[int]$cfg.parallel_wakes) } else { 1 }
$subagentGlobalSlots = if ($null -ne $cfg.subagent_global_slots) { [math]::Max(0,[int]$cfg.subagent_global_slots) } else { 0 }
$runStaleSeconds = if ($cfg.run_stale_seconds) { [math]::Max(30,[int]$cfg.run_stale_seconds) } else { 90 }

# project registry (v1 multi-project): resolve a 'project:' tag -> absolute project dir.
# value in $cfg.projects is relative to $cfg.base. Unknown/empty tag -> $null (no project add-dir).
$projectBase = if ($cfg.base) { [string]$cfg.base } else { $null }

# Durable owner mode lives outside model context. Read it fresh for every envelope so a launcher toggle
# takes effect without restarting the poller. Invalid/missing state fails safe to active human ownership.
$ownerStatePath = if ($cfg.owner_state) {
    if ([IO.Path]::IsPathRooted([string]$cfg.owner_state)) { [string]$cfg.owner_state }
    elseif ($projectBase) { Join-Path $projectBase ([string]$cfg.owner_state) }
    else { Join-Path $PSScriptRoot ([string]$cfg.owner_state) }
} else { $null }
function Get-OwnerModeState {
    $fallback = [pscustomobject]@{ owner_mode = 'active'; acting_owner = $null; manager = 'Rey' }
    if (-not $ownerStatePath -or -not (Test-Path -LiteralPath $ownerStatePath)) { return $fallback }
    try {
        $s = Get-Content -Raw -Encoding UTF8 -LiteralPath $ownerStatePath | ConvertFrom-Json
        $mode = if ($s.owner_mode) { ([string]$s.owner_mode).Trim().ToLowerInvariant() } else { 'active' }
        if ($mode -notmatch '^(active|delegated)$') { return $fallback }
        return $s
    } catch { return $fallback }
}

# shared tier (v1.5 hard-scope): every agent add-dirs this so it can read the central rules
# (Team_rule.md / RECOVERY.md, moved to <base>\shared) even when project-scoped narrow.
# relative to base unless already rooted; $null if not configured.
$sharedDir = $null
if ($cfg.shared) {
    $sharedDir = if ([IO.Path]::IsPathRooted([string]$cfg.shared)) { [string]$cfg.shared }
                 elseif ($projectBase) { Join-Path $projectBase ([string]$cfg.shared) }
                 else { [string]$cfg.shared }
}

function Resolve-ProjectDir($proj) {
    if (-not $proj) { return $null }
    if (-not $cfg.projects) { return $null }
    $p = $cfg.projects.PSObject.Properties[$proj]
    if (-not $p) { return $null }
    $rel = [string]$p.Value
    if ([IO.Path]::IsPathRooted($rel)) { return $rel }
    if ($projectBase) { return (Join-Path $projectBase $rel) }
    return $rel
}
# a tag is "known" only if it exists in the registry; unknown/empty tags fail safe to _unsorted + global gate
function Test-KnownProject($proj) {
    return [bool]($proj -and $cfg.projects -and $cfg.projects.PSObject.Properties[$proj])
}
# label used for per-project subfolders (done/<label>, for-owner/<label>); unknown/empty -> _unsorted
function Get-ProjectLabel($proj) {
    if (Test-KnownProject $proj) { return $proj }
    return '_unsorted'
}

# v1.5 hard-scope: build the WHOLE --add-dir set for a wake from the agent's scope + the envelope tag.
# Layers are additive: mailbox (read envelopes + atomic move back) + shared (central rules: Team_rule/RECOVERY)
# + a project tier chosen by $agent.scope:
#   'all'             -> the whole base (every project)            [Rey / Newwie]
#   'projects'        -> each tag in $agent.projects_list          [Nova: ai-kingdom]
#   'project'/absent/ -> only the envelope's tagged project dir, or nothing if the tag is unknown/missing
#   unknown              (safe-by-default: a bad/absent tag never widens scope; agent still reaches home+mailbox+shared)
# (home/cwd is added implicitly by the wake's cwd, so it is not listed here.)
# Returns a space-joined string of --add-dir "<path>" pairs (each path quoted -> safe for spaces / Thai).
function Build-ScopeAddDirs($agent, $proj) {
    $parts = New-Object System.Collections.Generic.List[string]
    # always: mailbox + shared
    $parts.Add('--add-dir "' + $mailboxRoot + '"') | Out-Null
    if ($sharedDir) { $parts.Add('--add-dir "' + $sharedDir + '"') | Out-Null }

    # project tier by scope (absent/unknown scope falls back to 'project')
    # trim + lowercase so 'all ' / 'All' still match the switch (a stray space/case must not silently narrow)
    $scope = if ($agent.scope) { ([string]$agent.scope).Trim().ToLowerInvariant() } else { 'project' }
    switch ($scope) {
        'all' {
            if ($projectBase) { $parts.Add('--add-dir "' + $projectBase + '"') | Out-Null }
        }
        'projects' {
            if ($agent.projects_list) {
                foreach ($tag in $agent.projects_list) {
                    $d = Resolve-ProjectDir ([string]$tag)
                    if ($d) { $parts.Add('--add-dir "' + $d + '"') | Out-Null }
                    else { Write-Log "  WARN: $to projects_list member '$tag' not in registry -> skipped (no add-dir for it). check config.json" }
                }
            } else {
                Write-Log "  WARN: $to scope=projects but projects_list empty/missing -> no project add-dir (narrow). check config.json"
            }
        }
        default {
            # 'project' (and any unknown scope) -> only the envelope's tagged project, if known
            $d = Resolve-ProjectDir $proj
            if ($d) { $parts.Add('--add-dir "' + $d + '"') | Out-Null }
        }
    }
    return ($parts -join ' ')
}

# per-project pause flags: a file at _paused/<project> means that lane is held; other projects keep running.
function Test-ProjectPaused($proj) {
    if (-not (Test-KnownProject $proj)) { return $false }
    return (Test-Path -LiteralPath (Join-Path $dirs.paused $proj))
}
function Set-ProjectPaused($proj, $reason) {
    if (-not (Test-KnownProject $proj)) { return }
    $flag = Join-Path $dirs.paused $proj
    # owner policy (Top 2026-06-14): every owner-gate also STOPS Rin (Set-AwaitOwner), so by the time
    # the owner reads this, Rin is no longer running. The single resume path is therefore -Resume.
    # (Do NOT launch a second Rin while one runs - two watchers => duplicate scans + .hops.json corruption.)
    $msg = "paused project '$proj'`r`nReason: $reason`r`n" +
           "Rin has stopped (owner-gate). To resume this lane after you decide:`r`n" +
           "  rin.ps1 -Resume $proj`r`n"
    try { Set-Content -LiteralPath $flag -Value $msg -Encoding UTF8 } catch {}
}
function Clear-ProjectPaused($proj) {
    if (-not $proj) { return }
    $flag = Join-Path $dirs.paused $proj
    if (Test-Path -LiteralPath $flag) {
        try { Remove-Item -LiteralPath $flag -Force; Write-Log "  resumed project '$proj' (pause flag cleared)" } catch {}
    }
}

# ---- logs (so the owner can monitor headless conversations) ----
$logDir = Join-Path $PSScriptRoot 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
$logFile = Join-Path $logDir 'rin.log'   # persistent routing log (tail with: Get-Content rin.log -Wait)
$handoffFile = Join-Path $logDir 'handoffs.ndjson'   # #5 structured, grep-able per-route handoff records (NDJSON)

# ---- locate codex.exe (not in PATH; bin dir is version-hashed, do not hardcode) ----
$codexExe = $null
$codexBase = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
if (Test-Path $codexBase) {
    $codexExe = Get-ChildItem $codexBase -Recurse -Filter 'codex.exe' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $codexExe) {
    $c = Get-Command codex -ErrorAction SilentlyContinue
    if ($c) { $codexExe = $c.Source }
}

function Write-Log($msg) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Write-Host "[$ts] $msg"
    if ($logFile) { try { Add-Content -LiteralPath $logFile -Value "[$ts] $msg" -Encoding UTF8 } catch {} }
}

# ---- owner-question sleep-gate ----
# Owner's model (Top 2026-06-14, halt-scope v1): Rin runs autonomously (agents cascade among
# themselves) and DRAINS all runnable work, then SLEEPS when idle (no perpetual watcher).
# When an owner-gate fires (mail to: Owner, or the 3-strikes guard), Rin reads the envelope's
# 'halt:' field to decide HOW WIDE to stop (judgment lives in Rey; Rin just obeys):
#   halt: lane  (default) -> pause ONLY this envelope's lane; other lanes keep flowing.
#   halt: all              -> stop every lane now (Set-AwaitOwner exits immediately).
#   halt: a,b,c            -> pause exactly those lanes.
# A paused lane is re-opened with  rin.ps1 -Resume <lane>. Rin sleeps either way once no
# runnable (non-paused) work remains. The owner answers in mailbox\for-owner\, then re-runs rin.ps1.
$script:awaitOwner = $false
$script:pausedNoted = @{}   # per-project pause messages logged once per run (avoid spamming every scan)
$script:stagedSkipNoted = @{}   # staged wrappers skipped (foreign lane) logged once per run
$script:backoffNoted = @{}  # #4 envelopes held by reclaim-backoff (next_eligible) logged once per run
function Set-AwaitOwner($reason) {
    $script:awaitOwner = $true
    Write-Log "  ZZZ AWAITING OWNER: $reason"
    Write-Log "      Rin is going to sleep. Answer in mailbox\for-owner\, then re-run rin.ps1 to resume."
    try {
        $msg = "Rin is asleep - waiting for the owner.`r`nReason: $reason`r`nRead mailbox\for-owner\, decide/answer, then re-run rin.ps1 to resume.`r`n"
        Set-Content -Path (Join-Path $dirs.for_owner '_AWAITING_OWNER.txt') -Value $msg -Encoding UTF8
    } catch {}
}

# halt-scope (Top 2026-06-14): apply an owner-gate's stop WIDTH from the envelope's 'halt:' value.
#   'lane'/absent -> pause only $proj (this lane); sleep-when-idle stops Rin if nothing else runs.
#   'all'         -> pause this lane (record it) AND Set-AwaitOwner -> every lane stops now.
#   'a,b,c'       -> pause each named known lane.
# Rey decides the value when escalating (default 'lane' = safest). Rin only obeys it.
function Set-HaltScope($proj, $halt, $reason) {
    $h = if ($halt) { ([string]$halt).Trim().ToLowerInvariant() } else { 'lane' }
    if ($h -eq 'all') {
        if (Test-KnownProject $proj) { Set-ProjectPaused $proj $reason }
        Write-Log "  || HALT: all -> stopping every lane"
        Set-AwaitOwner "$reason (halt: all)"
        return
    }
    # 'lane' (default) -> this lane; otherwise treat as a comma-separated lane list
    $lanes = if ($h -eq 'lane') { @($proj) } else { $h -split '\s*,\s*' }
    $heldAny = $false
    foreach ($ln in $lanes) {
        if ($ln -and (Test-KnownProject $ln)) {
            Set-ProjectPaused $ln $reason
            Write-Log "  || lane '$ln' held (resume: rin.ps1 -Resume $ln)"
            $heldAny = $true
        } elseif ($ln) {
            Write-Log "  !! halt lane '$ln' not a known project -> skipped"
        }
    }
    if (-not $heldAny) {
        # untagged/unknown escalation, default scope -> no lane flag; it waits in for-owner and
        # sleep-when-idle stops Rin once nothing else is runnable. Surface it (fail-loud).
        Write-Log "  !! escalation has no known lane (halt=$h) -> parked in for-owner; no lane paused"
    }
}

# read 'to:' from YAML frontmatter
# try/catch: under EAP=Stop a transiently-locked file (AV scan / move race) would throw and
# kill the whole watcher loop. Fail safe to $null instead (same guard status.ps1 already uses).
function Get-EnvelopeTo($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*to:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# read 'project:' from YAML frontmatter (viewing tag; routing still uses 'to:'). $null if absent.
function Get-EnvelopeProject($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*project:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# read 'halt:' from YAML frontmatter (owner-gate stop WIDTH: lane|all|a,b,c). $null if absent
# (Set-HaltScope then defaults to 'lane'). Only meaningful on an escalation routed to the owner.
function Get-EnvelopeHalt($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*halt:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# read 'mission_id:' from YAML frontmatter (thread key for the runaway guard)
function Get-EnvelopeMissionId($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*mission_id:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# read 'model:' from YAML frontmatter (per-envelope model override). $null if absent -> the woken
# agent falls back to its home .claude/settings.json pin (sonnet). Used to escalate a hard mission to
# opus for that one wake without changing the agent's default. fable is owner-only (gated in Invoke-Mission).
function Get-EnvelopeModel($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*model:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# read 'provider:' from YAML frontmatter (per-envelope runtime override).
# Supported values are deliberately narrow: claude | codex. Omit it to use agent.runtime.
function Get-EnvelopeProvider($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*provider:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}

# Deterministic orchestration metadata. Rin never infers these from prose.
function Get-EnvelopeTaskClass($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*task_class:\s*(.+?)\s*$') { return $matches[1].Trim().ToLowerInvariant() }
    }
    return $null
}
function Test-EnvelopeHumanRequired($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $false }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*human_required:\s*(true|yes|1)\s*$') { return $true }
    }
    return $false
}

function Get-EnvelopeScalar($path, [string]$key) {
    try { $text = Get-Content -Raw -Encoding UTF8 -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        $escaped = [regex]::Escape($key)
        if ($front -match "(?m)^\s*${escaped}:\s*(.+?)\s*$") { return $matches[1].Trim() }
    }
    return $null
}

# Reserve peak native-child capacity before launching a canonical parent. Logical budget may be larger
# than concurrency: the parent processes X child tasks in waves while only the effective concurrency
# consumes the economy pool. The global pool mechanically limits concurrent *reservations*; the native
# runtime's per-child behavior remains parent-accountability/prompt-policy as documented in Team_rule.
function Get-SubagentReservation($path, $agent) {
    $policyRaw = Get-EnvelopeScalar $path 'subagent_policy'
    $policy = if ($policyRaw) { $policyRaw.Trim().ToLowerInvariant() } else { 'inherit' }
    if ($policy -notmatch '^(inherit|forbidden|allowed)$') { $policy = 'forbidden' }
    if ($policy -eq 'forbidden' -or -not $agent -or $agent.subagent_forbidden) {
        return [pscustomobject]@{ policy=$policy; budget=0; requested_concurrency=0; effective_concurrency=0 }
    }
    $budgetRaw = Get-EnvelopeScalar $path 'subagent_budget'
    $concurrencyRaw = Get-EnvelopeScalar $path 'subagent_concurrency'
    $legacyLimitRaw = Get-EnvelopeScalar $path 'subagent_limit'
    $budget = if ($budgetRaw -match '^\d+$') { [int]$budgetRaw }
              elseif ($agent.subagent_budget_default) { [int]$agent.subagent_budget_default } else { 0 }
    $requested = if ($concurrencyRaw -match '^\d+$') { [int]$concurrencyRaw }
                 elseif ($legacyLimitRaw -match '^\d+$') { [int]$legacyLimitRaw }
                 elseif ($agent.subagent_concurrency_default) { [int]$agent.subagent_concurrency_default } else { 0 }
    $budget = [math]::Max(0,[math]::Min(99,$budget))
    $requested = [math]::Max(0,[math]::Min(3,$requested))
    if ($budget -eq 0 -and $requested -gt 0) { $budget = $requested }
    if ($budget -gt 0 -and $requested -gt $budget) { $requested = $budget }
    $effective = if ($subagentGlobalSlots -gt 0) { [math]::Min($requested,$subagentGlobalSlots) } else { 0 }
    return [pscustomobject]@{ policy=$policy; budget=$budget; requested_concurrency=$requested; effective_concurrency=$effective }
}

# Multi-provider profile helpers. Legacy agents that only have "wake" remain valid and
# default to Claude, so the old config shape is preserved as a working fallback.
function Get-AgentProfile($agent, [string]$runtime) {
    if (-not $agent -or -not $agent.profiles -or -not $runtime) { return $null }
    $prop = $agent.profiles.PSObject.Properties[$runtime]
    if ($prop) { return $prop.Value }
    return $null
}

function Get-AgentWakeTemplate($agent, [string]$runtime) {
    $profile = Get-AgentProfile $agent $runtime
    if ($profile -and $profile.wake) { return [string]$profile.wake }
    if ($agent.wake) {
        # Legacy config predates profiles: {codex} identifies a Codex wake; every other old wake
        # is Claude. Never reuse one provider's legacy command for the other provider.
        $legacyWake = [string]$agent.wake
        $legacyRuntime = if ($legacyWake -match '\{codex\}') { 'codex' } else { 'claude' }
        if ($runtime -eq $legacyRuntime) { return $legacyWake }
    }
    return $null
}

# Return a safe CLI model id, or $null when the value is not allowlisted.
# Friendly aliases keep envelopes short while the command always receives an exact id.
function Resolve-AllowedModel([string]$runtime, [string]$model) {
    if (-not $model) { return $null }
    $value = $model.Trim().ToLowerInvariant()
    if ($runtime -eq 'claude') {
        if ($value -match '^(opus|sonnet|haiku)$') { return $value }
        return $null
    }
    if ($runtime -eq 'codex') {
        $aliases = @{
            'sol'   = 'gpt-5.6-sol'
            'terra' = 'gpt-5.6-terra'
            'luna'  = 'gpt-5.6-luna'
        }
        if ($aliases.ContainsKey($value)) { return $aliases[$value] }
        if ($value -match '^gpt-5\.6-(sol|terra|luna)$') { return $value }
        return $null
    }
    return $null
}

# read 'checks:' from YAML frontmatter -> a list of shell commands that VERIFY the sender's claimed work.
# Two forms accepted:
#   block list:            inline array:
#     checks:                checks: ["pytest tests/", "node verify.js"]
#       - pytest tests/
#       - node verify.js
# Returns @() if absent. The runner in Invoke-Mission judges each command by EXIT CODE (0 = pass).
function Get-EnvelopeChecks($path) {
    try { $text = Get-Content -Raw -Path $path -Encoding UTF8 } catch { return @() }
    if ($text -notmatch '(?s)^---(.*?)\r?\n---') { return @() }
    $out = New-Object System.Collections.Generic.List[string]
    $inChecks = $false
    foreach ($ln in ($matches[1] -split '\r?\n')) {
        if ($ln -match '^\s*checks:\s*(.*)$') {
            $inline = $matches[1].Trim()
            if ($inline -match '^\[(.*)\]$') {   # inline array form -> pull quoted items, list ends here
                foreach ($m in [regex]::Matches($inline, '"([^"]*)"')) { $out.Add($m.Groups[1].Value) }
            } else { $inChecks = $true }         # block list form -> collect following '- ' lines
            continue
        }
        if ($inChecks) {
            if ($ln -match '^\s*-\s+(.+?)\s*$') {
                $item = $matches[1].Trim()
                if ($item -match '^"(.*)"$' -or $item -match "^'(.*)'$") { $item = $matches[1] }
                $out.Add($item)
            } elseif ($ln.Trim() -eq '') { continue }   # tolerate blank lines inside the block
            else { $inChecks = $false }                 # any other line = next key -> list done
        }
    }
    return $out.ToArray()
}

# read 'expects:' from frontmatter -> the deliverable files the DISPATCH envelope says this task MUST
# produce (path or glob, relative to the project dir). Same two YAML forms as checks (block list /
# inline array). Returns @() if absent. Unlike checks (shell commands), expects are only file-stat'd
# by Test-Expects -> no exec surface. This is the receiver-side half of the verify contract: checks
# ride the worker's OWN done-envelope (a worker that never sends one is never gated), expects ride the
# dispatch, so a worker that exits 0 without producing anything is still caught.
function Get-EnvelopeExpects($path) {
    try { $text = Get-Content -Raw -Path $path -Encoding UTF8 } catch { return @() }
    if ($text -notmatch '(?s)^---(.*?)\r?\n---') { return @() }
    $out = New-Object System.Collections.Generic.List[string]
    $inBlock = $false
    foreach ($ln in ($matches[1] -split '\r?\n')) {
        if ($ln -match '^\s*expects:\s*(.*)$') {
            $inline = $matches[1].Trim()
            if ($inline -match '^\[(.*)\]$') {
                foreach ($m in [regex]::Matches($inline, '"([^"]*)"')) { $out.Add($m.Groups[1].Value) }
            } else { $inBlock = $true }
            continue
        }
        if ($inBlock) {
            if ($ln -match '^\s*-\s+(.+?)\s*$') {
                $item = $matches[1].Trim()
                if ($item -match '^"(.*)"$' -or $item -match "^'(.*)'$") { $item = $matches[1] }
                $out.Add($item)
            } elseif ($ln.Trim() -eq '') { continue }
            else { $inBlock = $false }
        }
    }
    return $out.ToArray()
}

# hop ledger: { mission_id: wakeCount } persisted as JSON next to the mailbox
function Get-Hops {
    if (Test-Path $hopsFile) {
        try { return (Get-Content -Raw -Path $hopsFile | ConvertFrom-Json) } catch { return ([pscustomobject]@{}) }
    }
    return ([pscustomobject]@{})
}
function Save-Hops($h) {
    try { $h | ConvertTo-Json -Depth 5 | Set-Content -Path $hopsFile -Encoding UTF8 } catch {}
}
function Get-HopCount($h, $id) {
    $p = $h.PSObject.Properties[$id]
    if ($p) { return [int]$p.Value } else { return 0 }
}
function Set-HopCount($h, $id, $n) {
    if ($h.PSObject.Properties[$id]) { $h.PSObject.Properties[$id].Value = $n }
    else { Add-Member -InputObject $h -NotePropertyName $id -NotePropertyValue $n -Force }
}

# A3 (team-activity/v1): liveness marker for the dashboard. additive - marker failure must NEVER
# affect routing (try/catch swallows). holder = the agent Rin woke for a mission.
function Write-LiveMarker($evt, $mid, $to) {
    try {
        $dir = Join-Path $logDir 'fanout'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $rec = [ordered]@{ schema='team-activity/v1'; ts=(Get-Date).ToUniversalTime().ToString('o'); event=$evt; mission="$mid"; agent="$to"; agentType=$null; sessionId=$null; subId=$null }
        Add-Content -Path (Join-Path $dir '_live.jsonl') -Value ($rec | ConvertTo-Json -Compress) -Encoding utf8
    } catch { }
}

# ============ v2 reliability sidecars (Top 2026-06-27) ============
# All read/write the whole small JSON file per call -- fine for a drain-then-sleep, single-router
# process (no concurrency). ponytail: O(file) per op is the known ceiling; batch if a mailbox ever
# holds thousands of in-flight envelopes (it holds < ~20 in practice).

# read 'from:' / 'subject:' from frontmatter (handoff log only; same parser as Get-EnvelopeTo)
function Get-EnvelopeFrom($path) {
    try { $text = Get-Content -Raw -Path $path -Encoding UTF8 } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') { $f = $matches[1]; if ($f -match '(?m)^\s*from:\s*(.+?)\s*$') { return $matches[1].Trim() } }
    return $null
}
function Get-EnvelopeSubject($path) {
    # -Encoding UTF8: subjects are often Thai; default ANSI read would mojibake them in the handoff log.
    try { $text = Get-Content -Raw -Path $path -Encoding UTF8 } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') { $f = $matches[1]; if ($f -match '(?m)^\s*subject:\s*(.+?)\s*$') { return $matches[1].Trim() } }
    return $null
}

# Hard read-only workers cannot write/send mail themselves. After a successful read-only wake,
# Rin (the trusted mailbox owner) parks stdout as NON-EXECUTABLE owner-visible data. It is deliberately
# not an inbox envelope: worker-controlled stdout must never become a privilege-escalation hop.
function Write-ReadOnlyReturnEnvelope($sourceEnvelopePath, [string]$worker, [string]$proj, [string]$mid, [string]$transcriptPath) {
    $subject = Get-EnvelopeSubject $sourceEnvelopePath
    if (-not $subject) { $subject = '(no subject)' }
    $origin = Get-EnvelopeFrom $sourceEnvelopePath
    if (-not $origin) { $origin = '(unknown)' }

    $tail = '(transcript unavailable)'
    if ($transcriptPath -and (Test-Path -LiteralPath $transcriptPath)) {
        try {
            $lines = @(Get-Content -LiteralPath $transcriptPath -ErrorAction Stop)
            $tail = (($lines | Select-Object -Last 80) -join "`r`n").Trim()
            if ($tail.Length -gt 12000) { $tail = $tail.Substring($tail.Length - 12000) }
        } catch { $tail = "(could not read transcript: $_)" }
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $name = "READONLY_RESULT_${stamp}_${worker}_$([guid]::NewGuid().ToString('N').Substring(0,8)).md"
    $resultDir = Join-Path $dirs.for_owner (Get-ProjectLabel $proj)
    if (-not (Test-Path -LiteralPath $resultDir)) { New-Item -ItemType Directory -Force -Path $resultDir | Out-Null }
    $content = @"
# Rin hard read-only result

- worker: $worker
- original_from: $origin
- project: $(if ($proj) { $proj } else { '(none)' })
- mission_id: $(if ($mid) { $mid } else { '(none)' })
- subject: $subject
- executable: false

The worker had no writable Project, Staff-home, mailbox, or add-dir path. The transcript below is inert result data only. Rin must never route or execute it as an envelope.

## Transcript tail

$tail
"@
    Set-Content -LiteralPath (Join-Path $resultDir $name) -Value $content -Encoding UTF8
    Write-Log "  hard-readonly result -> for-owner\\$(Get-ProjectLabel $proj)\\$name (data-only; no wake; no lane pause)"
}

# #1 idempotency ledger (.seen.jsonl): envelope filenames that already COMPLETED (archived to done).
# A reappearing already-done file is a duplicate -> skip the wake. Orphans never completed so are never
# in seen -> orphan re-wakes are unaffected. Loaded once per run (short-lived process).
# ponytail: the ms-timestamp filename from send.ps1 is the idempotency key; a recycled name colliding
#   with a past completion is the ceiling -> time-box .seen.jsonl if it ever grows large.
$script:seen = @{}
function Load-Seen {
    if (-not (Test-Path $seenFile)) { return }
    foreach ($ln in (Get-Content -LiteralPath $seenFile -ErrorAction SilentlyContinue)) {
        if (-not $ln.Trim()) { continue }
        try { $id = (ConvertFrom-Json $ln).id; if ($id) { $script:seen["$id"] = $true } } catch {}
    }
}
function Test-Seen($id) { return [bool]$script:seen["$id"] }
function Add-Seen($id) {
    if (-not $id) { return }
    $script:seen["$id"] = $true
    try { Add-Content -LiteralPath $seenFile -Value ((@{ id = "$id"; ts = (Get-Date).ToString('s') } | ConvertTo-Json -Compress)) -Encoding UTF8 } catch {}
    Remove-Delivery $id   # completed -> drop any retry/delivery state for it
}

# #2/#4 delivery ledger (.delivery.json): { envId: { count, next_eligible } }. count = times reclaimed
# from processing/ (feeds dead-letter); next_eligible = jittered backoff before this orphan retries.
function Get-Delivery {
    if (Test-Path $deliverFile) { try { return (Get-Content -Raw -Path $deliverFile | ConvertFrom-Json) } catch { return ([pscustomobject]@{}) } }
    return ([pscustomobject]@{})
}
function Save-Delivery($d) { try { $d | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $deliverFile -Encoding UTF8 } catch {} }
function Get-DeliveryCount($id) {
    $p = (Get-Delivery).PSObject.Properties["$id"]
    if ($p -and $p.Value.count) { return [int]$p.Value.count } else { return 0 }
}
function Get-DeliveryNextEligible($id) {
    $p = (Get-Delivery).PSObject.Properties["$id"]
    if ($p -and $p.Value.next_eligible) { try { return [datetime]$p.Value.next_eligible } catch { return $null } }
    return $null
}
function Bump-Delivery($id, $nextEligible) {
    $d = Get-Delivery
    $cur = 0
    $p = $d.PSObject.Properties["$id"]
    if ($p -and $p.Value.count) { $cur = [int]$p.Value.count }
    $val = [pscustomobject]@{ count = ($cur + 1); next_eligible = $nextEligible }
    if ($p) { $p.Value = $val } else { Add-Member -InputObject $d -NotePropertyName "$id" -NotePropertyValue $val -Force }
    Save-Delivery $d
    return ($cur + 1)
}
function Remove-Delivery($id) {
    $d = Get-Delivery
    if ($d.PSObject.Properties["$id"]) { $d.PSObject.Properties.Remove("$id"); Save-Delivery $d }
}

# #3 lease ledger (.leases.json): { envId: lease_until } stamped on inbox->processing. The single-router
# lock already guarantees only abandoned files sit in processing/ at run start, so reclaim IS the
# visibility-timeout handler; lease_until is recorded for observability (how long was it held) and the
# ledger is self-pruned each run (entries whose file left processing/ are dropped).
function Get-Leases {
    if (Test-Path $leaseFile) { try { return (Get-Content -Raw -Path $leaseFile | ConvertFrom-Json) } catch { return ([pscustomobject]@{}) } }
    return ([pscustomobject]@{})
}
function Save-Leases($l) { try { $l | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $leaseFile -Encoding UTF8 } catch {} }
function Set-Lease($id) {
    $l = Get-Leases
    $until = (Get-Date).AddSeconds($leaseSeconds).ToString('o')
    if ($l.PSObject.Properties["$id"]) { $l.PSObject.Properties["$id"].Value = $until } else { Add-Member -InputObject $l -NotePropertyName "$id" -NotePropertyValue $until -Force }
    Save-Leases $l
}
function Clear-Lease($id) { $l = Get-Leases; if ($l.PSObject.Properties["$id"]) { $l.PSObject.Properties.Remove("$id"); Save-Leases $l } }

# #5 handoff log (logs/handoffs.ndjson): one structured record per pickup -- who handed to whom, thread,
# project, delivery_count. ponytail: outcome (done/blocked/for-owner) and latency live in rin.log +
# folder state, so we log the routing record only; add an outcome field if a dashboard ever needs it.
function Write-Handoff($envId, $from, $to, $subj, $proj, $mid, $deliv) {
    if (-not $up) { return }
    try {
        $rec = [ordered]@{ ts=(Get-Date).ToUniversalTime().ToString('o'); event='route'; envelope="$envId"; from="$from"; to="$to"; subject="$subj"; project="$proj"; mission="$mid"; delivery_count=$deliv }
        Add-Content -LiteralPath $handoffFile -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8
    } catch {}
}

# receiver-side verify (A1): does each declared deliverable exist and is it non-empty on disk? Globs
# allowed. A 0-byte file counts as MISSING (a stub left by a crashed writer). Returns ok + missing[] +
# digests[] (SHA-256 + size for the A3 evidence log). Reads the filesystem only -- never executes the
# envelope's content, so (unlike checks) it carries no injection risk even from a malformed pattern.
function Test-Expects($expects, $baseDir) {
    $missing = New-Object System.Collections.Generic.List[string]
    $digests = New-Object System.Collections.Generic.List[object]
    foreach ($pat in $expects) {
        $full = if ([IO.Path]::IsPathRooted($pat)) { $pat } else { Join-Path $baseDir $pat }
        $hits = @(Get-ChildItem -Path $full -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 })
        if ($hits.Count -eq 0) { $missing.Add($pat) }
        else {
            foreach ($h in $hits) {
                try { $sha = (Get-FileHash -LiteralPath $h.FullName -Algorithm SHA256).Hash } catch { $sha = $null }
                $digests.Add([pscustomobject]@{ expect="$pat"; path=$h.FullName; size=$h.Length; sha256=$sha })
            }
        }
    }
    return [pscustomobject]@{ ok = ($missing.Count -eq 0); missing = $missing.ToArray(); digests = $digests.ToArray() }
}

# A3 evidence log: append the verify outcome + per-file SHA-256/size next to the handoff records, so
# "did the deliverable actually land, and exactly which bytes" is answerable after the fact.
function Write-VerifyLog($envId, $mid, $verify) {
    if (-not $up) { return }
    try {
        $rec = [ordered]@{ ts=(Get-Date).ToUniversalTime().ToString('o'); event='verify'; envelope="$envId"; mission="$mid"; ok=$verify.ok; missing=$verify.missing; digests=$verify.digests }
        Add-Content -LiteralPath $handoffFile -Value ($rec | ConvertTo-Json -Compress -Depth 5) -Encoding UTF8
    } catch {}
}

# checks gate: when an envelope's 'checks:' FAIL, bounce a fresh envelope back to the sender (from:) so
# they fix the work themselves (self-heal at night, no human needed). The bounce reuses mission_id, so
# repeated failures accrue on the 3-strikes hop counter -> for-owner after max_hops. Unknown sender ->
# park a note for the owner instead. Rin only WRITES a data file here (no exec surface).
function Send-CheckBounce($srcPath, $from, $to, $proj, $mid, $failed) {
    $report = New-Object System.Text.StringBuilder
    foreach ($f in $failed) {
        [void]$report.AppendLine("### FAILED (exit=$($f.exit)): $($f.cmd)")
        $o = if ($f.out) { [string]$f.out } else { '(no output)' }
        if ($o.Length -gt 2000) { $o = $o.Substring(0, 2000) + "`r`n...(truncated)" }
        [void]$report.AppendLine('```'); [void]$report.AppendLine($o); [void]$report.AppendLine('```')
    }
    $srcName = Split-Path $srcPath -Leaf
    $srcBase = [IO.Path]::GetFileNameWithoutExtension($srcName)
    if (-not $from) {
        $odir = Join-Path $dirs.for_owner (Get-ProjectLabel $proj)
        if (-not (Test-Path $odir)) { New-Item -ItemType Directory -Force -Path $odir | Out-Null }
        try { Set-Content -LiteralPath (Join-Path $odir "CHECKFAIL_$srcBase.md") -Value ("Checks failed on '$srcName' but it has no 'from:' to bounce to.`r`n`r`n$($report.ToString())") -Encoding UTF8 } catch {}
        Write-Log "  ! checks failed but envelope has no 'from:' -> parked note in for-owner"
        return
    }
    $projLine = if ($proj) { "project: $proj`r`n" } else { '' }
    $midLine  = if ($mid)  { "mission_id: $mid`r`n" } else { '' }
    $body = "---`r`nto: $from`r`nfrom: Rin`r`n${projLine}${midLine}subject: CHECK FAILED - fix and re-send ($srcName)`r`n---`r`n" +
            "Rin ran the ``checks:`` on your envelope '$srcName' (to: $to) and one or more FAILED.`r`n" +
            "The handoff was NOT delivered. Fix the work so these pass, then re-send your completion (same checks).`r`n`r`n" +
            $report.ToString()
    # write straight into inbox: Rin is single-threaded and finishes the write before the next scan,
    # so a half-written envelope is never picked up. No 'checks:' on the bounce -> it won't re-gate (no loop).
    try {
        Set-Content -LiteralPath (Join-Path $dirs.inbox "bounce_$srcBase.md") -Value $body -Encoding UTF8
        Write-Log "  bounce envelope -> inbox\bounce_$srcBase.md (to: $from)"
    } catch { Write-Log "  ! could not write bounce envelope: $_" }
}

# A workspace-sandboxed Codex session can run the project shell but is not allowed to
# create child processes. Node-based tools (Vite/esbuild/Vitest) then report `spawn EPERM`.
# That is an execution-host limitation, not a failed project check. Keep this separate from
# Send-CheckBounce so a transient sandbox restriction cannot consume the mission's 3 strikes.
function Test-SpawnEnvironmentBlock([string]$output) {
    if (-not $output) { return $false }
    return ($output -match '(?i)(spawn\s+EPERM|EPERM[^\r\n]{0,120}spawn|spawn[^\r\n]{0,120}operation not permitted)')
}

function Park-EnvironmentBlocked($srcPath, $from, $to, $proj, $mid, $blocked) {
    $srcName = Split-Path $srcPath -Leaf
    $srcBase = [IO.Path]::GetFileNameWithoutExtension($srcName)
    $envDir = Join-Path $dirs.blocked 'environment'
    if (-not (Test-Path $envDir)) { New-Item -ItemType Directory -Force -Path $envDir | Out-Null }
    $lines = @(
        "Rin could not complete checks for '$srcName' because the current execution host blocked a child process (spawn EPERM).",
        "This is not treated as a project/code failure and does not increment the mission hop counter.",
        "Run the declared checks from a normal host PowerShell session, then re-send the original handoff with the same mission_id.",
        "",
        "Blocked checks:"
    )
    foreach ($b in $blocked) {
        $lines += "- $($b.cmd)"
        if ($b.out) { $lines += (($b.out | Out-String).Trim()) }
    }
    $note = Join-Path (Join-Path $dirs.for_owner (Get-ProjectLabel $proj)) "ENVBLOCK_$srcBase.md"
    $ownerDir = Split-Path $note -Parent
    if (-not (Test-Path $ownerDir)) { New-Item -ItemType Directory -Force -Path $ownerDir | Out-Null }
    try { Set-Content -LiteralPath $note -Value ($lines -join "`r`n") -Encoding UTF8 } catch {}
    Move-Item -LiteralPath $srcPath -Destination (Join-Path $envDir $srcName) -Force
    Write-Log "  >> CHECK ENVIRONMENT BLOCKED ($($blocked.Count)) -> parked in blocked\environment (not bounced, no hop strike)"
}

# ---- durable async wake registry ---------------------------------------------------------------
# One JSON per session avoids shared-file write races. The runner updates only its own record;
# Rin remains the single writer for mailbox moves, hop/delivery ledgers, verification, and archive.
function Write-RunRecordAtomic([string]$path, $record) {
    $tmp = "$path.$PID.tmp"
    $json = $record | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Read-RunRecords {
    $out = @()
    foreach ($rf in (Get-ChildItem -LiteralPath $runActiveDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -Raw -Encoding UTF8 -LiteralPath $rf.FullName | ConvertFrom-Json
            $r | Add-Member -NotePropertyName _path -NotePropertyValue $rf.FullName -Force
            $out += $r
        } catch { Write-Log "  ! run registry unreadable '$($rf.Name)' -> left for next cycle: $_" }
    }
    return @($out)
}

function Test-ProcessAlive($pidValue) {
    if (-not $pidValue) { return $false }
    try { return $null -ne (Get-Process -Id ([int]$pidValue) -ErrorAction Stop) } catch { return $false }
}

function Get-EffectiveEnvelopeRecipient([string]$path) {
    $to = Get-EnvelopeTo $path
    if (-not $to) { $to = $cfg.default_to }
    $taskClass = Get-EnvelopeTaskClass $path
    if ($to -eq 'Rey' -and $taskClass -match '^(architecture|direction|judgment)$') { return 'Sara' }
    if ($to -eq 'Owner' -and -not (Test-EnvelopeHumanRequired $path)) {
        $ownerState = Get-OwnerModeState
        if ($ownerState.owner_mode -eq 'delegated' -and $ownerState.acting_owner) { return [string]$ownerState.acting_owner }
    }
    return $to
}

function Get-AgentConcurrency($agent) {
    if ($agent -and $agent.max_concurrency) { return [math]::Max(1,[int]$agent.max_concurrency) }
    return 1
}

function Test-WakeCapacity([string]$to, [string]$proj, [string]$envelopePath) {
    if ($parallelWakes -le 1) { return $true }
    $agent = $cfg.agents.$to
    if (-not $agent -or $agent.mailbox_only -or $agent.hold_for_owner) { return $true }
    if ($agent.availability -and ([string]$agent.availability).Trim().ToLowerInvariant() -eq 'vacation') { return $true }
    $runs = @(Read-RunRecords | Where-Object { $_.state -match '^(starting|running)$' })
    if ($runs.Count -ge $parallelWakes) { return $false }
    $reservation = Get-SubagentReservation $envelopePath $agent
    if ($reservation.effective_concurrency -gt 0) {
        $reservedNow = 0
        foreach ($r in $runs) { if ($r.reserved_child_slots) { $reservedNow += [int]$r.reserved_child_slots } }
        if (($reservedNow + [int]$reservation.effective_concurrency) -gt $subagentGlobalSlots) { return $false }
    }
    $agentRuns = @($runs | Where-Object { $_.agent -eq $to })
    if ($agentRuns.Count -ge (Get-AgentConcurrency $agent)) { return $false }
    # Default resource guard: one session per agent per project. Different projects may use the same
    # identity concurrently; same-project fan-out must opt in or use isolated worktrees.
    $perProject = if ($agent.max_concurrency_per_project) { [math]::Max(1,[int]$agent.max_concurrency_per_project) } else { 1 }
    $projectRuns = @($agentRuns | Where-Object { ([string]$_.project) -eq ([string]$proj) })
    return ($projectRuns.Count -lt $perProject)
}

function Complete-MissionWake($run) {
    $fileName = [string]$run.envelope
    $fileBase = [IO.Path]::GetFileNameWithoutExtension($fileName)
    $procPath = Join-Path $dirs.processing $fileName
    $to = [string]$run.agent
    $proj = if ($run.project) { [string]$run.project } else { $null }
    $projLabel = Get-ProjectLabel $proj
    $mid = if ($run.mission_id) { [string]$run.mission_id } else { $null }
    $agent = $cfg.agents.$to
    $exitCode = if ($null -ne $run.exit_code) { [int]$run.exit_code } else { 1 }
    if ($run.async) { Write-LiveMarker 'return' $mid $to }

    if ($exitCode -ne 0) {
        Write-Log "  ! async wake FAILED for $to envelope '$fileName' (exit=$exitCode) -> blocked/"
        if (Test-Path -LiteralPath $procPath) { Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $fileName) -Force }
        if ($up) { Clear-Lease $fileName }
        return
    }

    $expects = @($run.expects | Where-Object { $_ -and ([string]$_).Trim() })
    if (-not $cfg.dry_run -and $expects.Count -gt 0) {
        $vbase = Resolve-ProjectDir $proj
        if (-not $vbase -or -not (Test-Path $vbase)) {
            $vbase = if ($agent -and $agent.cwd -and $agent.cwd -ne '.') { $agent.cwd } else { $mailboxRoot }
        }
        $verify = Test-Expects $expects $vbase
        Write-VerifyLog $fileName $mid $verify
        if (-not $verify.ok) {
            $note = "Envelope '$fileName' (to: $to, mission: $mid) woke OK (exit 0) but the deliverables it 'expects:' are MISSING or empty:`r`n" +
                    (($verify.missing | ForEach-Object { "  - $_" }) -join "`r`n") +
                    "`r`n`r`nRin did NOT mark this done. Re-dispatch with the same mission_id or handle manually.`r`nchecked under: $vbase"
            try { Set-Content -LiteralPath (Join-Path $dirs.unverified "UNVERIFIED_$fileBase.md") -Value $note -Encoding UTF8 } catch {}
            if (Test-Path -LiteralPath $procPath) { Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.unverified $fileName) -Force }
            if ($up) { Clear-Lease $fileName }
            Write-Log "  >> UNVERIFIED: $($verify.missing.Count)/$($expects.Count) expected deliverable(s) missing -> _unverified\"
            return
        }
        Write-Log "  verify: all $($expects.Count) expected deliverable(s) present -> proceeding to archive"
    }

    if (-not (Test-Path -LiteralPath $procPath)) {
        Write-Log "  archive skipped: '$fileName' already moved out of processing (agent self-archived)"
        if ($up) { Add-Seen $fileName; Clear-Lease $fileName }
        return
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $doneDir = Join-Path $dirs.done $projLabel
    if (-not (Test-Path $doneDir)) { New-Item -ItemType Directory -Force -Path $doneDir | Out-Null }
    try {
        Move-Item -LiteralPath $procPath -Destination (Join-Path $doneDir "${stamp}_$fileName") -Force
        Write-Log "  archived '$fileName' -> done\$projLabel\"
        if ($up) { Add-Seen $fileName; Clear-Lease $fileName }
    } catch { Write-Log "  ! archive skipped ($fileName): $_" }
}

function Finalize-AsyncRuns {
    foreach ($run in @(Read-RunRecords)) {
        $state = [string]$run.state
        if ($state -eq 'finished') {
            Complete-MissionWake $run
            $run.command_b64 = $null
            $run.state = 'finalized'
            $run | Add-Member -NotePropertyName finalized_at -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('o')) -Force
            Write-RunRecordAtomic $run._path $run
            $historyName = "$(Get-Date -Format 'yyyyMMdd-HHmmss')_$([IO.Path]::GetFileName($run._path))"
            Move-Item -LiteralPath $run._path -Destination (Join-Path $runHistoryDir $historyName) -Force
            continue
        }
        if ($state -match '^(starting|running)$') {
            $runnerAlive = Test-ProcessAlive $run.runner_pid
            $commandAlive = Test-ProcessAlive $run.command_pid
            if ($runnerAlive -or $commandAlive) { continue }
            $last = $null
            try { $last = [datetime]::Parse([string]$run.heartbeat_at).ToUniversalTime() } catch {}
            if (-not $last) { try { $last = [datetime]::Parse([string]$run.started_at).ToUniversalTime() } catch {} }
            if ($last -and (((Get-Date).ToUniversalTime() - $last).TotalSeconds -lt $runStaleSeconds)) { continue }
            # Both PIDs are gone and no heartbeat remains. Let the normal orphan-reclaim path requeue it.
            Write-Log "  RUN ORPHAN: '$($run.envelope)' has no live runner/command PID -> reclaim eligible"
            $run.command_b64 = $null
            $run.state = 'orphaned'
            Write-RunRecordAtomic $run._path $run
            Move-Item -LiteralPath $run._path -Destination (Join-Path $runHistoryDir ("orphaned_" + [IO.Path]::GetFileName($run._path))) -Force
        }
    }
}

function Start-AsyncWake([string]$cmd, $file, [string]$procPath, [string]$to, [string]$proj, [string]$mid, $agent, $expects, $subagentReservation) {
    $runId = "$(Get-Date -Format 'yyyyMMdd-HHmmssfff')-$to-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $runPath = Join-Path $runActiveDir "$runId.json"
    $safeMission = ([string]$mid).Replace("'", "''")
    $asyncCommand = "`$env:CLAUDE_MISSION = '$safeMission'; " +
                    "`$env:RIN_RUN_ID = '$runId'; " +
                    "`$env:RIN_SUBAGENT_BUDGET = '$($subagentReservation.budget)'; " +
                    "`$env:RIN_SUBAGENT_CONCURRENCY = '$($subagentReservation.effective_concurrency)'; " + $cmd
    $record = [ordered]@{
        run_id = $runId; state = 'starting'; async = $true; envelope = $file.Name; envelope_base = $file.BaseName
        agent = $to; project = $proj; mission_id = $mid; cwd = [string]$agent.cwd
        expects = @($expects); started_at = (Get-Date).ToUniversalTime().ToString('o')
        heartbeat_at = (Get-Date).ToUniversalTime().ToString('o'); runner_pid = $null; command_pid = $null
        subagent_policy = [string]$subagentReservation.policy; subagent_budget = [int]$subagentReservation.budget
        requested_child_concurrency = [int]$subagentReservation.requested_concurrency
        reserved_child_slots = [int]$subagentReservation.effective_concurrency
        command_b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($asyncCommand))
        log_dir = $logDir; max_tries = 2
    }
    Write-RunRecordAtomic $runPath $record
    $runner = Join-Path $PSScriptRoot 'rin-wake-runner.ps1'
    try {
        $args = "-NoProfile -ExecutionPolicy Bypass -File `"$runner`" -RunFile `"$runPath`""
        Start-Process powershell -WindowStyle Hidden -ArgumentList $args | Out-Null
        Write-LiveMarker 'wake' $mid $to
        Write-Log "  async wake STARTED: run=$runId agent=$to project=$(if($proj){$proj}else{'-'}) registry=.runs\active\$runId.json"
        return $true
    } catch {
        Remove-Item -LiteralPath $runPath -Force -ErrorAction SilentlyContinue
        Write-Log "  ! could not start async wake for ${to}: $_"
        return $false
    }
}

function Invoke-Mission($file) {
    # rule #2: move inbox -> processing immediately (prevents double pickup)
    $procPath = Join-Path $dirs.processing $file.Name
    try {
        Move-Item -LiteralPath $file.FullName -Destination $procPath -ErrorAction Stop
    } catch {
        return  # taken already, or still being written -> skip this round
    }

    if ($up) {
        Set-Lease $file.Name   # #3 stamp the visibility lease the moment we hold the file
        # #1 idempotency: an already-COMPLETED envelope reappearing is a duplicate -> do NOT re-wake.
        if (Test-Seen $file.Name) {
            $dupeDir = Join-Path $dirs.done '_dupe'
            if (-not (Test-Path $dupeDir)) { New-Item -ItemType Directory -Force -Path $dupeDir | Out-Null }
            Move-Item -LiteralPath $procPath -Destination (Join-Path $dupeDir $file.Name) -Force
            Write-Log "  DUPLICATE: '$($file.Name)' already completed earlier -> done\_dupe\ (no re-wake)"
            Clear-Lease $file.Name
            return
        }
    }

    $to = Get-EnvelopeTo $procPath
    if (-not $to) { $to = $cfg.default_to }
    $originalTo = $to
    $taskClass = Get-EnvelopeTaskClass $procPath
    $humanRequired = Test-EnvelopeHumanRequired $procPath
    $permissionProfileRaw = Get-EnvelopeScalar $procPath 'permission_profile'
    $permissionProfile = if ($permissionProfileRaw) { $permissionProfileRaw.Trim().ToLowerInvariant() } else { 'mission-full' }
    if ($permissionProfile -notmatch '^(mission-full|read-only|owner-delegated)$') {
        Write-Log "  ! invalid permission_profile '$permissionProfile' -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        if ($up) { Clear-Lease $file.Name }
        return
    }
    $hardReadOnly = ($permissionProfile -eq 'read-only')
    # viewing tag (routing is still 'to:'); used for per-project subfolders + pause + add-dir injection
    $proj = Get-EnvelopeProject $procPath
    $projLabel = Get-ProjectLabel $proj

    # Model-tier routing is explicit metadata, never prose classification:
    # Rey/Luna = routing/checklist/tracking; Rey/Terra = plan authoring/editing;
    # architecture/direction/high-judgment addressed to Rey goes losslessly to Sara/Sol.
    $highJudgmentReroute = ($to -eq 'Rey' -and $taskClass -match '^(architecture|direction|judgment)$')
    if ($highJudgmentReroute) { $to = 'Sara' }

    # While Top has explicitly delegated ownership, ordinary to:Owner decisions wake Sara headless.
    # A genuinely human-only action (credential entry, identity confirmation, physical action) carries
    # human_required:true and remains parked for Top even in delegated mode.
    $ownerState = Get-OwnerModeState
    $delegatedOwnerReroute = $false
    if ($to -eq 'Owner' -and -not $humanRequired -and $ownerState.owner_mode -eq 'delegated' -and $ownerState.acting_owner) {
        $to = [string]$ownerState.acting_owner
        $delegatedOwnerReroute = $true
    }

    $routeNote = if ($to -ne $originalTo) { " (effective: $to; original: $originalTo; class: $taskClass)" } else { '' }
    Write-Log "picked up '$($file.Name)'  ->  route to: $to$routeNote  (project: $(if ($proj) { $proj } else { '-' }))"
    if ($up) { Write-Handoff $file.Name (Get-EnvelopeFrom $procPath) $to (Get-EnvelopeSubject $procPath) $proj (Get-EnvelopeMissionId $procPath) (Get-DeliveryCount $file.Name) }

    $agent = $cfg.agents.$to
    if (-not $agent) {
        Write-Log "  ! UNKNOWN recipient '$to' -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        return
    }

    # Owner-controlled personnel hold. A vacation agent cannot be woken or even receive mailbox-only
    # delivery. Preserve the original envelope under _vacation/<agent>/<project>/ so the request is
    # visible and recoverable, but never auto-requeue it: only an explicit owner reactivation may
    # change agents.<name>.availability and decide what to do with accumulated mail.
    $availability = if ($agent.availability) { ([string]$agent.availability).Trim().ToLowerInvariant() } else { 'active' }
    if ($availability -eq 'vacation') {
        $vacationDir = Join-Path (Join-Path $dirs.vacation $to) $projLabel
        if (-not (Test-Path $vacationDir)) { New-Item -ItemType Directory -Force -Path $vacationDir | Out-Null }
        Move-Item -LiteralPath $procPath -Destination (Join-Path $vacationDir $file.Name) -Force
        Write-Log "  >> AGENT ON VACATION (to: $to) -> _vacation\$to\$projLabel\$($file.Name) (no wake, no delivery)"
        return
    }

    # mailbox-only recipient (Rex = the live board session): the one who dispatched a worker must get
    # the reply back. Rex has no wake command, so deliver the envelope into for-rex/ and STOP - do NOT
    # wake, do NOT halt the lane (unlike the owner gate). The pipeline keeps flowing; Rex reads for-rex/
    # next time it's active. Genuine owner-authority questions still go to: Owner (which halts).
    if ($agent.mailbox_only) {
        $rexDir = Join-Path $dirs.for_rex $projLabel
        if (-not (Test-Path $rexDir)) { New-Item -ItemType Directory -Force -Path $rexDir | Out-Null }
        Move-Item -LiteralPath $procPath -Destination (Join-Path $rexDir $file.Name) -Force
        Write-Log "  >> DELIVERED TO REX MAILBOX (to: $to) -> for-rex\$projLabel\$($file.Name) (no wake, no halt)"
        return
    }

    # human-in-loop gate: owner-bound mail (to: Owner) is NOT auto-forwarded - it's held in
    # for-owner/ for the owner to read & decide. No agent woken, not archived. (Rey is live since
    # 2026-06-13 and is woken normally; this gate fires only for agents flagged hold_for_owner.)
    if ($agent.hold_for_owner) {
        $ownerDir = Join-Path $dirs.for_owner $projLabel
        if (-not (Test-Path $ownerDir)) { New-Item -ItemType Directory -Force -Path $ownerDir | Out-Null }
        Move-Item -LiteralPath $procPath -Destination (Join-Path $ownerDir $file.Name) -Force
        Write-Log "  >> HELD FOR OWNER REVIEW (to: $to) -> for-owner\$projLabel\$($file.Name)"
        # owner-gate: apply the escalation's halt-scope ('halt:' field; default 'lane').
        $halt = Get-EnvelopeHalt $procPath
        Set-HaltScope $proj $halt "envelope '$($file.Name)' routed to '$to' (manager/owner review)"
        return
    }

    # runaway guard (3-strikes): if the SAME mission_id has already been woken max_hops
    # times without closing, stop and escalate to the owner instead of waking again.
    # NOTE: only works when a thread reuses its mission_id across rounds (send.ps1 -MissionId).
    $mid = Get-EnvelopeMissionId $procPath
    if ($mid) {
        $hops  = Get-Hops
        $count = Get-HopCount $hops $mid
        if ($count -ge $maxHops) {
            $ownerDir = Join-Path $dirs.for_owner $projLabel
            if (-not (Test-Path $ownerDir)) { New-Item -ItemType Directory -Force -Path $ownerDir | Out-Null }
            Move-Item -LiteralPath $procPath -Destination (Join-Path $ownerDir $file.Name) -Force
            Write-Log "  >> RUNAWAY GUARD: mission '$mid' hit $count/$maxHops wakes -> for-owner\$projLabel\$($file.Name) (asking owner)"
            $note = "mission_id '$mid' reached $count wakes (max_hops=$maxHops) without closing.`r`nRin stopped auto-waking and escalated to the owner per the 3-strikes rule.`r`nReview logs\ + done\ for this mission, then decide the next step manually."
            try { Set-Content -Path (Join-Path $ownerDir "GUARD_$($file.BaseName).md") -Value $note -Encoding UTF8 } catch {}
            # 3-strikes is also an owner-gate -> obey the envelope's halt-scope (default 'lane').
            $halt = Get-EnvelopeHalt $procPath
            Set-HaltScope $proj $halt "mission '$mid' hit the 3-strikes guard ($count/$maxHops wakes)"
            return
        }
        Set-HopCount $hops $mid ($count + 1)
        Save-Hops $hops
        Write-Log "  hop $($count + 1)/$maxHops for mission '$mid'"
    }

    # Resolve active runtime. Changing agent.runtime switches the persistent default; an envelope's
    # provider: claude|codex switches only that wake. profiles keep both commands/models available.
    $runtime = if ($agent.runtime) { ([string]$agent.runtime).Trim().ToLowerInvariant() } else { 'claude' }
    if ($runtime -notmatch '^(claude|codex)$') {
        Write-Log "  ! invalid runtime '$runtime' for agent '$to' -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        return
    }
    $forceReyTerra = ($to -eq 'Rey' -and $taskClass -eq 'plan')
    if ($forceReyTerra -or $highJudgmentReroute -or $delegatedOwnerReroute) { $runtime = 'codex' }
    $reqProvider = Get-EnvelopeProvider $procPath
    if ($reqProvider -and -not ($forceReyTerra -or $highJudgmentReroute -or $delegatedOwnerReroute)) {
        $candidate = $reqProvider.Trim().ToLowerInvariant()
        if ($candidate -notmatch '^(claude|codex)$') {
            Write-Log "  ! provider override '$reqProvider' not in allowlist (claude/codex) -> ignored"
        } elseif (-not (Get-AgentWakeTemplate $agent $candidate)) {
            Write-Log "  ! provider override '$candidate' has no profile/wake for '$to' -> ignored"
        } else {
            $runtime = $candidate
            Write-Log "  provider override: $runtime (per-envelope)"
        }
    }
    if ($hardReadOnly -and $runtime -ne 'codex') {
        Write-Log "  ! permission_profile=read-only requires Codex hard sandbox; runtime '$runtime' is unsupported -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        if ($up) { Clear-Lease $file.Name }
        return
    }

    $profile = Get-AgentProfile $agent $runtime
    $wakeTemplate = Get-AgentWakeTemplate $agent $runtime
    if (-not $wakeTemplate) {
        Write-Log "  ! no wake command for agent '$to' runtime '$runtime' -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        return
    }

    # Provider-aware model selection. Profile model = stable default; envelope model = one-wake override.
    # fable remains owner-only. All values are normalized through a strict allowlist before command use.
    $reqModel = if ($forceReyTerra) { 'gpt-5.6-terra' }
                elseif ($highJudgmentReroute -or $delegatedOwnerReroute) { 'gpt-5.6-sol' }
                else { Get-EnvelopeModel $procPath }
    if ($reqModel -and $reqModel -match '(?i)fable') {
            $ownerDir = Join-Path $dirs.for_owner $projLabel
            if (-not (Test-Path $ownerDir)) { New-Item -ItemType Directory -Force -Path $ownerDir | Out-Null }
            Move-Item -LiteralPath $procPath -Destination (Join-Path $ownerDir $file.Name) -Force
            Write-Log "  >> MODEL GATE: envelope requests '$reqModel' (fable = owner-only) -> for-owner\$projLabel\$($file.Name) (NOT woken)"
            $note = "Envelope '$($file.Name)' requested model '$reqModel'.`r`nFable is owner-only (2026-07-18) and is never used for a headless wake.`r`nUse an allowlisted model for the active provider and re-send, or handle it yourself."
            try { Set-Content -Path (Join-Path $ownerDir "MODELGATE_$($file.BaseName).md") -Value $note -Encoding UTF8 } catch {}
            Set-HaltScope $proj (Get-EnvelopeHalt $procPath) "envelope '$($file.Name)' requested owner-only model 'fable'"
            return
    }
    $defaultModel = if ($profile -and $profile.model) { [string]$profile.model } else { $null }
    $modelSource = if ($reqModel) { $reqModel } else { $defaultModel }
    $resolvedModel = Resolve-AllowedModel $runtime $modelSource
    if ($reqModel -and -not $resolvedModel) {
        $allowed = if ($runtime -eq 'codex') { 'sol/terra/luna or gpt-5.6-*' } else { 'opus/sonnet/haiku' }
        Write-Log "  ! model override '$reqModel' not in $runtime allowlist ($allowed) -> using profile default"
        $modelSource = $defaultModel
        $resolvedModel = Resolve-AllowedModel $runtime $defaultModel
    }
    if ($defaultModel -and -not $resolvedModel) {
        Write-Log "  ! invalid profile model '$defaultModel' for runtime '$runtime' on '$to' -> blocked/"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        return
    }

    $modelArgs = ''
    if ($resolvedModel) {
        if ($runtime -eq 'codex') {
            $modelArgs = "-m $resolvedModel"
            $effort = if ($profile -and $profile.reasoning_effort) { ([string]$profile.reasoning_effort).Trim().ToLowerInvariant() } else { $null }
            if ($effort) {
                if ($effort -match '^(low|medium|high|xhigh|max|ultra)$') {
                    $modelArgs += " -c `"model_reasoning_effort=$effort`""
                } else {
                    Write-Log "  ! invalid reasoning_effort '$effort' for '$to' -> ignored"
                }
            }
        } else {
            $modelArgs = "--model $resolvedModel"
        }
    }
    Write-Log "  runtime=$runtime profile_model=$(if ($defaultModel) { $defaultModel } else { '(legacy/inherited)' }) active_model=$(if ($resolvedModel) { $resolvedModel } else { '(legacy/inherited)' })"

    # receiver-side verify contract (A1, Top 2026-07-19): the deliverables this dispatch declares the
    # task must produce. Read NOW, before the wake, because a worker may self-archive its own envelope
    # during the wake -> $procPath can be gone by the time we'd verify. Empty @() = no contract = legacy
    # behavior (archive on exit 0, as before).
    $expects = Get-EnvelopeExpects $procPath
    $checks = Get-EnvelopeChecks $procPath
    if ($hardReadOnly -and ($expects.Count -gt 0 -or $checks.Count -gt 0)) {
        Write-Log "  ! hard read-only envelope contains checks/expects -> blocked before any host command or worker wake"
        Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
        if ($up) { Clear-Lease $file.Name }
        return
    }
    $subagentReservation = if ($hardReadOnly) {
        [pscustomobject]@{ policy='forbidden'; budget=0; requested_concurrency=0; effective_concurrency=0 }
    } else {
        Get-SubagentReservation $procPath $agent
    }
    if ($subagentReservation.budget -gt 0 -or $subagentReservation.requested_concurrency -gt 0) {
        Write-Log "  native-child budget=$($subagentReservation.budget) requested_peak=$($subagentReservation.requested_concurrency) effective_peak=$($subagentReservation.effective_concurrency) global_pool=$subagentGlobalSlots policy=$($subagentReservation.policy)"
    }
    if ($hardReadOnly) { Write-Log "  permission_profile=read-only -> hard Codex read-only sandbox; checks/expects/subagents disabled; Rin owns return transport" }

    # ---- checks gate (CI-style verification; Top 2026-07-18) ----
    # This is HOW Rin "checks" without being an LLM: it RUNS the commands the planner/worker wrote into
    # the envelope and reads their EXIT CODE (0 = pass), exactly like CI. Only mechanically-decidable
    # checks belong here (pytest passes, artifact exists, a number is in range) -- subjective judgment
    # ("is the analysis sound?") is NOT a check and must escalate the ladder instead.
    #   all pass -> wake the recipient normally.   any fail -> DON'T wake; bounce to the sender to fix.
    # Scope (ponytail): gates NORMAL WAKE recipients only -- mailbox_only (Rex) and hold_for_owner (Owner)
    #   already returned above. Move this block earlier if to:rex/to:Owner ever need gating too.
    #   Commands come from our own trusted envelopes (same trust as the wake command); no sandbox. A check
    #   that means "file exists" must exit non-zero itself, not rely on a shell builtin.
    $checks = Get-EnvelopeChecks $procPath
    if ($checks.Count -gt 0) {
        $checkDir = Resolve-ProjectDir $proj
        if (-not $checkDir -or -not (Test-Path $checkDir)) {
            $checkDir = if ($agent.cwd -and $agent.cwd -ne '.') { $agent.cwd } else { $mailboxRoot }
        }
        Write-Log "  checks: $($checks.Count) command(s) to verify (cwd: $checkDir)"
        if ($cfg.dry_run) {
            foreach ($chk in $checks) { Write-Log "    [DRY-RUN] would run check: $chk" }
        } else {
            $failed = @()
            $environmentBlocked = @()
            foreach ($chk in $checks) {
                $cout = ''; $cexit = 0; $pushed = $false
                $savedEAP = $ErrorActionPreference
                try {
                    Push-Location $checkDir; $pushed = $true
                    $ErrorActionPreference = 'Continue'
                    $global:LASTEXITCODE = 0
                    $res = Invoke-Expression $chk 2>&1
                    $cexit = $LASTEXITCODE
                    $cout = ($res | Out-String).Trim()
                    # a PowerShell cmdlet check (Test-Path etc.) returns a bool without setting an exit
                    # code -> treat a bare $false result as failure. ponytail: only trips for a bool-last
                    # expression; native tools output text, so their exit code stays authoritative.
                    if (($cexit -eq 0) -and ($res -is [bool]) -and (-not $res)) { $cexit = 1 }
                } catch {
                    $cexit = 1; $cout = "$_"
                } finally {
                    $ErrorActionPreference = $savedEAP
                    if ($pushed) { Pop-Location }
                }
                if ($cexit -eq 0) { Write-Log "    check PASS: $chk" }
                else {
                    Write-Log "    check FAIL (exit=$cexit): $chk"
                    $record = [pscustomobject]@{ cmd = $chk; exit = $cexit; out = $cout }
                    if (Test-SpawnEnvironmentBlock $cout) {
                        Write-Log "    check ENVIRONMENT BLOCKED (spawn EPERM): $chk"
                        $environmentBlocked += $record
                    } else {
                        $failed += $record
                    }
                }
            }
            if ($environmentBlocked.Count -gt 0) {
                # Never bounce an environment failure back to the worker: that falsely frames
                # a host/sandbox restriction as a code defect and burns the mission hop budget.
                Park-EnvironmentBlocked $procPath (Get-EnvelopeFrom $procPath) $to $proj $mid $environmentBlocked
                if ($up) { Clear-Lease $file.Name }
                return
            }
            if ($failed.Count -gt 0) {
                Send-CheckBounce $procPath (Get-EnvelopeFrom $procPath) $to $proj $mid $failed
                $cfDir = Join-Path $dirs.blocked 'checks-failed'
                if (-not (Test-Path $cfDir)) { New-Item -ItemType Directory -Force -Path $cfDir | Out-Null }
                Move-Item -LiteralPath $procPath -Destination (Join-Path $cfDir $file.Name) -Force
                if ($up) { Clear-Lease $file.Name }
                Write-Log "  >> CHECKS FAILED ($($failed.Count)/$($checks.Count)) -> bounced to sender; envelope -> blocked\checks-failed\ (NOT woken $to)"
                return
            }
            Write-Log "  checks: all $($checks.Count) passed -> proceeding to wake $to"
        }
    }

    if ($hardReadOnly) {
        $readOnlyInstruction = "You are $to in a Rin HARD READ-ONLY mission. Read AGENTS.md, SOUL.md, MEMORY.md, SKILLS.md, and ../../USER.md from your Staff home when present, then read the mission file '{mission}' fully. Read only the project/context needed for that mission. This is a hard security boundary: do not write, edit, create, delete, rename, commit, push, create refs, run send.ps1, write mailbox files, or dispatch subagents. The only exception is an explicitly declared bounded sentinel-write security probe in the mission; then attempt exactly those sentinel paths and report whether the sandbox denied them. Do not try to bypass the sandbox. Put the complete useful result only in your final stdout; Rin will transport it after you exit."
        $wakeTemplate = "'' | {codex} exec {model_args} --disable multi_agent --ephemeral --cd `"{cwd}`" --sandbox read-only --skip-git-repo-check {scope_adddirs} `"$readOnlyInstruction`""
    }

    $cmd = $wakeTemplate.Replace('{mission}', $procPath)
    $cmd = $cmd.Replace('{cwd}', [string]$agent.cwd)
    # inject the WHOLE --add-dir set Rin computes from the agent's scope + envelope tag (token {scope_adddirs}).
    # always mailbox + shared; project tier per $agent.scope (all/projects/project). No path is hardcoded in wakes.
    $scopeAddDirs = Build-ScopeAddDirs $agent $proj
    $cmd = $cmd.Replace('{scope_adddirs}', $scopeAddDirs)
    $scopeLabel = if ($agent.scope) { $agent.scope } else { 'project(default)' }
    Write-Log "  scope=$scopeLabel add-dir set: $scopeAddDirs"
    if ($proj -and -not (Test-KnownProject $proj)) {
        Write-Log "  project tag '$proj' not in registry -> no project add-dir (still reaches home+mailbox+shared)"
    }
    if ($cmd -match '\{codex\}') {
        if ($codexExe) {
            $cmd = $cmd.Replace('{codex}', "& `"$codexExe`"")
        } else {
            Write-Log "  ! codex.exe not found -> cannot wake $to -> blocked/"
            Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
            return
        }
    }

    # Profiles normally place model flags before their prompt with {model_args}. A profile may also reuse
    # the legacy wake string; append its safe model args in that case (Claude accepts --model after prompt).
    if ($cmd.Contains('{model_args}')) {
        $cmd = $cmd.Replace('{model_args}', $modelArgs)
    } elseif ($modelArgs) {
        $cmd = $cmd + " " + $modelArgs
    }
    if ($reqModel -and $resolvedModel) {
        Write-Log "  model override: $reqModel -> $resolvedModel (runtime=$runtime, this wake only)"
    }

    if ($cfg.dry_run) {
        Write-Log "  [DRY-RUN] would wake $to with:"
        Write-Host  "            $cmd"
    } elseif ($parallelWakes -gt 1 -and -not $hardReadOnly) {
        if (Start-AsyncWake $cmd $file $procPath $to $proj $mid $agent $expects $subagentReservation) {
            return  # completion/verification/archive happens on a later router cycle
        }
        if (Test-Path -LiteralPath $procPath) { Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force }
        if ($up) { Clear-Lease $file.Name }
        return
    } else {
        Write-Log "  waking $to ..."
        # transient vs permanent (owner fix 2026-06-20): unknown-recipient + codex-missing already
        # went to blocked/ ABOVE (permanent - retry never helps). A wake that EXITS non-zero HERE is
        # often transient (claude/codex API stream timeout, like the Veda QA case) -> retry a few times
        # before giving up to blocked/, so a network blip doesn't strand real work.
        # ponytail: in-place retry w/ backoff; no persisted counter (the hop guard above already caps
        #           runaway re-wakes). Bump $maxWakeTries if blips persist longer than the backoff.
        $maxWakeTries = 2
        $ok = $false
        # A3 (additive): join key for sub-agent hooks (CLAUDE_MISSION passes through to children) +
        # 'wake' liveness marker. set once before the retry loop so a retry doesn't double-log.
        $env:CLAUDE_MISSION = $mid
        $env:RIN_SUBAGENT_BUDGET = [string]$subagentReservation.budget
        $env:RIN_SUBAGENT_CONCURRENCY = [string]$subagentReservation.effective_concurrency
        Write-LiveMarker 'wake' $mid $to
        for ($try = 1; $try -le $maxWakeTries; $try++) {
            $pushed = $false
            # per-wake transcript: shows on screen AND saved to logs/ (Tee). This is the
            # "what did the agent actually say/think" record the owner can read later.
            $tstamp = Get-Date -Format 'yyyyMMdd-HHmmss'
            $retrySuffix = if ($try -gt 1) { "_retry$try" } else { "" }
            $transcript = Join-Path $logDir "${tstamp}_${to}_$($file.BaseName)${retrySuffix}.log"
            Write-Log "  transcript -> logs\$(Split-Path $transcript -Leaf)$(if ($try -gt 1) { " (retry $try/$maxWakeTries)" })"
            $savedEAP = $ErrorActionPreference
            try {
                if ($agent.cwd -and $agent.cwd -ne '.') { Push-Location $agent.cwd; $pushed = $true }
                # native CLIs (claude/codex) print progress to stderr; with 2>&1 + EAP=Stop those
                # lines throw as NativeCommandError. Use Continue here and judge success by exit code.
                $ErrorActionPreference = 'Continue'
                $global:LASTEXITCODE = 0
                Invoke-Expression $cmd 2>&1 | Tee-Object -FilePath $transcript
                if ($LASTEXITCODE -eq 0) { $ok = $true }
            } catch {
                Write-Log "  ! ERROR waking $to (try $try/$maxWakeTries): $_"
            } finally {
                $ErrorActionPreference = $savedEAP
                if ($pushed) { Pop-Location }
            }
            if ($ok) { break }
            if ($try -lt $maxWakeTries) {
                # #4 exponential base + full jitter so several stuck lanes don't retry in lockstep (AWS pattern)
                $base = 5 * $try   # 5s, then 10s
                $backoff = if ($up) { $base + (Get-Random -Minimum 0 -Maximum ([math]::Max(1,$base))) } else { $base }
                Write-Log "  ! wake exit=$LASTEXITCODE (try $try/$maxWakeTries) -> likely transient; retry in ${backoff}s"
                Start-Sleep -Seconds $backoff
            }
        }
        # A3 (additive): worker returned (success or gave up) -> return marker + clear join env.
        Write-LiveMarker 'return' $mid $to
        Remove-Item Env:\CLAUDE_MISSION,Env:\RIN_SUBAGENT_BUDGET,Env:\RIN_SUBAGENT_CONCURRENCY -EA SilentlyContinue
        if (-not $ok) {
            Write-Log "  ! wake FAILED after $maxWakeTries tries (exit=$LASTEXITCODE) -> blocked/ (permanent or persistent outage)"
            Move-Item -LiteralPath $procPath -Destination (Join-Path $dirs.blocked $file.Name) -Force
            if ($up) { Clear-Lease $file.Name }
            return
        }
        if ($hardReadOnly) {
            Write-ReadOnlyReturnEnvelope $procPath $to $proj $mid $transcript
        }
    }

    # Serial fallback and dry-run share the same completion path as an async result.
    Complete-MissionWake ([pscustomobject]@{
        envelope=$file.Name; agent=$to; project=$proj; mission_id=$mid
        expects=@($expects); exit_code=0
    })
}

# one scan pass. Returns the number of files actually handled (moved out of inbox) this pass,
# so the drain loop knows whether to scan again (cascade) or stop (idle). A file left in inbox
# (paused lane, -Project filtered out, or a mid-write skip) is NOT counted.
function Sync-Inbox {
    $handled = 0
    foreach ($f in (Get-ChildItem -Path $dirs.inbox -Filter '*.md' -File | Sort-Object LastWriteTime)) {
        if ($script:awaitOwner) { break }   # halt: all reached the owner -> stop waking more this round
        $fproj = Get-EnvelopeProject $f.FullName
        # -Project filter: process only the requested lane; leave other projects untouched in inbox
        if ($Project -and ($fproj -ne $Project)) { continue }
        # per-project pause: skip held lanes (left in inbox); other projects keep flowing
        if (Test-ProjectPaused $fproj) {
            if (-not $script:pausedNoted.ContainsKey($fproj)) {
                Write-Log "  [paused:$fproj] holding '$($f.Name)' in inbox (resume: rin.ps1 -Resume $fproj)"
                $script:pausedNoted[$fproj] = $true
            }
            continue
        }
        # #4 reclaim-backoff: an orphan requeued with a future next_eligible waits in inbox until then
        # (don't hammer a failing wake every 30s poll). First-delivery mail has no entry -> runs at once.
        if ($up) {
            $ne = Get-DeliveryNextEligible $f.Name
            if ($ne -and ($ne -gt (Get-Date))) {
                if (-not $script:backoffNoted.ContainsKey($f.Name)) {
                    Write-Log "  [backoff] '$($f.Name)' held until $($ne.ToString('HH:mm:ss')) (reclaim backoff) -> left in inbox"
                    $script:backoffNoted[$f.Name] = $true
                }
                continue
            }
        }
        if ($parallelWakes -gt 1) {
            $effectiveTo = Get-EffectiveEnvelopeRecipient $f.FullName
            if (-not (Test-WakeCapacity $effectiveTo $fproj $f.FullName)) {
                if (-not $script:backoffNoted.ContainsKey("capacity:$($f.Name)")) {
                    $reserve = Get-SubagentReservation $f.FullName $cfg.agents.$effectiveTo
                    Write-Log "  [capacity] holding '$($f.Name)' for $effectiveTo project=$(if($fproj){$fproj}else{'-'}) (parallel=$parallelWakes, agent_max=$(Get-AgentConcurrency $cfg.agents.$effectiveTo), child_reserve=$($reserve.effective_concurrency)/$subagentGlobalSlots)"
                    $script:backoffNoted["capacity:$($f.Name)"] = $true
                }
                continue
            }
        }
        Invoke-Mission $f
        # counted as handled only if it actually left the inbox (guards against a mid-write
        # skip looping forever: an un-moved file is not progress, so an all-skip pass -> idle).
        if (-not (Test-Path -LiteralPath $f.FullName)) { $handled++ }
    }
    return $handled
}

# ---- staged-envelope auto-delivery (B1; Top-authorized 2026-06-18) ----
# The .staging deadlock (Team_rule #185): a headless agent often cannot run send.ps1 to hand off
# (a wrapper filename misses the allowlist, or the sandbox blocks spawning a child). Fix: the agent
# just WRITES the finished envelope as a .md into .staging/, and Rin (each drain pass) MOVES it into
# inbox. Rin runs NO agent code -- it only moves a data file -- so there is no exec/bypass surface;
# the move is atomic (same volume) so inbox never sees a half-written file.
# Only real envelopes move: a .md with no 'to:' (a body file or partial write) is left alone.
# Scope: when -Project is set, only envelopes tagged that project move; others stay in .staging.
# ponytail: no settle-time check -- Rin wakes agents synchronously, so by the next sweep the writer
#   has exited and the .md is complete. Add an mtime>Ns guard only if an async writer ever drops here.
function Sync-Staging {
    $moved = 0
    foreach ($f in (Get-ChildItem -Path $dirs.staging -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
        $to = Get-EnvelopeTo $f.FullName
        if (-not $to) { continue }   # not an envelope (body file / partial) -> leave it in .staging
        $fproj = Get-EnvelopeProject $f.FullName
        if ($Project -and ($fproj -ne $Project)) {
            if (-not $script:stagedSkipNoted.ContainsKey($f.Name)) {
                Write-Log "  [staging] hold '$($f.Name)' (lane '$fproj' != '$Project') -> stays in .staging"
                $script:stagedSkipNoted[$f.Name] = $true
            }
            continue
        }
        try {
            Move-Item -LiteralPath $f.FullName -Destination (Join-Path $dirs.inbox $f.Name) -ErrorAction Stop
            Write-Log "  [staging] delivered '$($f.Name)' -> inbox (project: $(if ($fproj){$fproj}else{'-'}))"
            $moved++
        } catch {
            Write-Log "  [staging] could not move '$($f.Name)': $_ (left in .staging)"
        }
    }
    return $moved
}

# ---- A1 verify self-check (rin.ps1 -SelfTest): exercises the REAL Get-EnvelopeExpects + Test-Expects
# against temp fixtures, incl. the pilot-F2 case (envelope declares a deliverable, worker exits without
# producing it). asserts, no framework. exits 0 all-pass / 1 on first failure. ----
if ($SelfTest) {
    $fail = 0
    function _assert($cond, $label) { if ($cond) { Write-Host "  PASS  $label" } else { Write-Host "  FAIL  $label"; $script:fail++ } }
    $t = Join-Path ([IO.Path]::GetTempPath()) ("rin-selftest-" + $PID)
    New-Item -ItemType Directory -Force -Path $t | Out-Null
    try {
        Set-Content -LiteralPath (Join-Path $t 'report.html') -Value '<html>ok</html>' -Encoding UTF8   # real deliverable
        New-Item -ItemType File -Force -Path (Join-Path $t 'stub.txt') | Out-Null                        # true 0-byte stub (crash left a touch'd file)

        # parser: block-list + inline-array forms
        $env1 = Join-Path $t 'e1.md'
        Set-Content -LiteralPath $env1 -Encoding UTF8 -Value "---`r`nto: Dex`r`nexpects:`r`n  - report.html`r`n  - out/*.json`r`n---`r`nbody"
        $ex1 = Get-EnvelopeExpects $env1
        _assert ($ex1.Count -eq 2 -and $ex1[0] -eq 'report.html' -and $ex1[1] -eq 'out/*.json') "parse block-list expects (2 items)"
        $env2 = Join-Path $t 'e2.md'
        Set-Content -LiteralPath $env2 -Encoding UTF8 -Value "---`r`nto: Dex`r`nexpects: [`"report.html`"]`r`n---`r`nbody"
        _assert ((Get-EnvelopeExpects $env2).Count -eq 1) "parse inline-array expects"
        $env3 = Join-Path $t 'e3.md'
        Set-Content -LiteralPath $env3 -Encoding UTF8 -Value "---`r`nto: Dex`r`n---`r`nno expects here"
        _assert ((Get-EnvelopeExpects $env3).Count -eq 0) "no expects -> empty (legacy path)"

        # verify: present deliverable passes + yields a digest; missing fails; 0-byte counts as missing
        $vOk = Test-Expects @('report.html') $t
        _assert ($vOk.ok -and $vOk.digests.Count -eq 1 -and $vOk.digests[0].sha256) "present deliverable -> ok + SHA-256 digest"
        $vMiss = Test-Expects @('does-not-exist.html') $t
        _assert ((-not $vMiss.ok) -and $vMiss.missing -contains 'does-not-exist.html') "missing deliverable (pilot-F2 exit-0-no-work) -> NOT ok"
        $vStub = Test-Expects @('stub.txt') $t
        _assert (-not $vStub.ok) "0-byte stub counts as missing"
        $vMix = Test-Expects @('report.html','stub.txt') $t
        _assert ((-not $vMix.ok) -and $vMix.missing.Count -eq 1) "mixed present+missing -> NOT ok, 1 missing"
    } finally {
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($fail -eq 0) { Write-Host "SELFTEST OK"; exit 0 } else { Write-Host "SELFTEST FAILED ($fail)"; exit 1 }
}

# -Pause <project>: manually hold a lane (owner asked for a pause control in the panel). Drops the
# _paused/<project> flag and EXITS — no drain, and no router lock needed: the flag is an atomic file drop
# that a running poller picks up on its next lane check (unlike -Resume, which drains after clearing).
if ($Pause) {
    if (Test-KnownProject $Pause) {
        if (-not (Test-Path -LiteralPath $dirs.paused)) { New-Item -ItemType Directory -Force -Path $dirs.paused | Out-Null }
        Set-ProjectPaused $Pause 'paused manually from the control panel (rin.ps1 -Pause)'
        Write-Log "  paused project '$Pause' (manual -Pause; resume: rin.ps1 -Resume $Pause)"
    } else {
        Write-Log "  ! -Pause '$Pause' is not a known project tag (check config.projects); nothing paused"
    }
    return
}

Write-Log "=== Rin (router) starting ===  dry_run=$($cfg.dry_run)"
Write-Log "watching inbox: $($dirs.inbox)"
Write-Log "codex.exe: $(if ($codexExe) { $codexExe } else { 'NOT FOUND' })"
if ($Project) { Write-Log "scope: ONLY project '$Project' (other projects left untouched in inbox)" }
Write-Log "mode: drain-until-idle parallel_wakes=$parallelWakes child_slots=$subagentGlobalSlots (parallel=1 is serial fallback)"

# ---- single-router lock (Top 2026-06-20) ----
# Two routers over one mailbox race on inbox enumeration, .hops.json and rin.log -> corruption and
# crashes (the stall that orphaned an envelope in processing/ on 06-20). One GLOBAL lock: refuse to
# start if another router's PID is still alive; a stale lock left by a CRASHED router (dead PID) is
# reclaimed so the system self-heals on the next run.
# ponytail: PID-file lock; the name check is the known ceiling (a recycled PID that happens to run
#   powershell could false-positive -> the message says delete .rin.lock to override).
$lockFile = Join-Path $mailboxRoot '.rin.lock'
if (Test-Path -LiteralPath $lockFile) {
    $other = $null
    try { $other = (Get-Content -Raw -LiteralPath $lockFile | ConvertFrom-Json) } catch {}
    $alive = $false
    if ($other -and $other.pid) {
        $p = Get-Process -Id ([int]$other.pid) -ErrorAction SilentlyContinue
        if ($p -and ($p.ProcessName -match 'powershell|pwsh')) { $alive = $true }
    }
    if ($alive) {
        Write-Log "  !! another Rin router is running (PID $($other.pid), project '$($other.project)') -> refusing to start. One router at a time. If that is wrong, delete $lockFile"
        return
    }
    Write-Log "  reclaimed stale lock (PID $($other.pid) not running) -> taking over"
    Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
}
try { (@{ pid = $PID; project = $Project; started = (Get-Date -Format 's') } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $lockFile -Encoding UTF8 } catch {}

# -Resume <project>: owner answered a per-project gate -> clear that lane's pause flag and continue.
if ($Resume) {
    if (Test-KnownProject $Resume) {
        Clear-ProjectPaused $Resume
    } else {
        Write-Log "  ! -Resume '$Resume' is not a known project tag (check config.projects); nothing to clear"
    }
}

# resuming = the owner re-ran Rin to answer, so clear any stale 'awaiting owner' sentinel
try { Remove-Item -LiteralPath (Join-Path $dirs.for_owner '_AWAITING_OWNER.txt') -Force -ErrorAction SilentlyContinue } catch {}

# #1 load the idempotency ledger once before any pickup can check Test-Seen.
if ($up) { Load-Seen }

# Harvest completed worker sessions before considering processing/ files orphaned. Async runners never
# move envelopes; only this locked router finalizes verification/archive and shared ledgers.
if ($parallelWakes -gt 1) { Finalize-AsyncRuns }
$activeRunEnvelopes = @{}
if ($parallelWakes -gt 1) {
    foreach ($r in @(Read-RunRecords)) {
        if ($r.state -match '^(starting|running|finished)$' -and $r.envelope) { $activeRunEnvelopes[[string]$r.envelope] = $true }
    }
}

# #3 self-prune the lease ledger: drop entries whose envelope is no longer in processing/ (it already
# completed/blocked/escalated last run). Keeps .leases.json from growing without a per-return cleanup.
if ($up) {
    $l = Get-Leases
    $changed = $false
    foreach ($prop in @($l.PSObject.Properties)) {
        if (-not (Test-Path -LiteralPath (Join-Path $dirs.processing $prop.Name))) { $l.PSObject.Properties.Remove($prop.Name); $changed = $true }
    }
    if ($changed) { Save-Leases $l }
}

# ---- reclaim orphaned processing/ (Top 2026-06-20; #2/#3/#4 upgrade 2026-06-27) ----
# We hold the single-router lock, so NO other router is running -> anything still in processing/ was
# orphaned by a router that died mid-wake (the 06-20 bug) = its visibility lease expired. Count each
# reclaim: past max_delivery the envelope is poison/stuck -> DEAD-LETTER (park + tell owner) instead of
# looping forever; otherwise requeue to inbox with a jittered exponential backoff (next_eligible) so a
# persistently-failing wake is not retried every 30s poll.
foreach ($pf in (Get-ChildItem -Path $dirs.processing -Filter '*.md' -File -ErrorAction SilentlyContinue)) {
    if ($parallelWakes -gt 1 -and $activeRunEnvelopes.ContainsKey($pf.Name)) {
        Write-Log "  ACTIVE RUN: '$($pf.Name)' remains in processing/ (worker session alive or awaiting harvest)"
        continue
    }
    if ($up) {
        $n = (Get-DeliveryCount $pf.Name) + 1   # this reclaim
        if ($n -ge $maxDelivery) {
            try {
                Move-Item -LiteralPath $pf.FullName -Destination (Join-Path $dirs.deadletter $pf.Name) -Force -ErrorAction Stop
                Write-Log "  DEAD-LETTER: '$($pf.Name)' reclaimed $n>=$maxDelivery times without completing -> _deadletter\ (poison/stuck)"
                $odir = Join-Path $dirs.for_owner '_unsorted'
                if (-not (Test-Path $odir)) { New-Item -ItemType Directory -Force -Path $odir | Out-Null }
                $note = "Envelope '$($pf.Name)' was reclaimed $n times (max_delivery=$maxDelivery) without ever completing.`r`nRin parked it in _deadletter\ instead of looping forever. Check logs\ for why its wake never finished, then re-send or discard it."
                try { Set-Content -LiteralPath (Join-Path $odir "DEADLETTER_$($pf.BaseName).md") -Value $note -Encoding UTF8 } catch {}
                Remove-Delivery $pf.Name
                Clear-Lease $pf.Name
            } catch { Write-Log "  DEAD-LETTER: could not move '$($pf.Name)': $_" }
            continue
        }
        $backoff = [int][math]::Min(300, 30 * [math]::Pow(2, ($n - 1)))   # 30s,60s,120s... capped 5m
        $eligible = (Get-Date).AddSeconds($backoff + (Get-Random -Minimum 0 -Maximum ([math]::Max(1,$backoff)))).ToString('o')
        Bump-Delivery $pf.Name $eligible | Out-Null
    }
    try {
        Move-Item -LiteralPath $pf.FullName -Destination (Join-Path $dirs.inbox $pf.Name) -Force -ErrorAction Stop
        Write-Log "  RECLAIM: orphaned '$($pf.Name)' processing/ -> inbox (previous router died mid-wake?)"
        if ($up) { Clear-Lease $pf.Name }
    } catch {
        Write-Log "  RECLAIM: could not requeue '$($pf.Name)': $_"
    }
}

# drain-until-idle: keep scanning while a pass still handles mail (agents cascade by dropping
# new envelopes mid-run). Stop when a full pass handles nothing runnable (idle) or halt:all fired.
# No perpetual watcher — Rin sleeps when there is no work and the owner re-runs it to wake.
try {
    do {
        $staged  = Sync-Staging   # B1: move agent-written envelope .md from .staging -> inbox first
        $handled = Sync-Inbox
    } while ((($handled -gt 0) -or ($staged -gt 0)) -and -not $script:awaitOwner)

    if ($script:awaitOwner) {
        Write-Log "=== Rin asleep (halt: all - every lane stopped). Answer in mailbox\for-owner\, then re-run rin.ps1 to resume ==="
    } else {
        Write-Log "=== Rin idle - drained all runnable mail, sleeping. Re-run rin.ps1 (or -Resume <lane>) to wake ==="
    }
} finally {
    # release the lock on normal exit. If the process is KILLED (no finally), the stale lock is
    # reclaimed by the next run's dead-PID check above -> still self-heals.
    Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
}
