# send.ps1 — ส่งซองงานเข้า mailbox แบบ atomic (ตามกฎเหล็ก Team_rule.md #1)
# เขียนลง .staging ให้เสร็จก่อน แล้วค่อย move เข้า inbox -> Rin จะไม่มีทางคว้าไฟล์ที่ยังเขียนไม่เสร็จ
#
# ตัวอย่าง:
#   .\send.ps1 -To Rex -Subject "ทดสอบ" -Body "ช่วยสรุปไฟล์ README ให้หน่อย"

param(
    [Parameter(Mandatory)][string]$To,
    [string]$From = 'Human',
    [string]$Subject = '(no subject)',
    [Parameter(Mandatory)][string]$Body,
    [string]$MissionId,   # reuse the SAME id to continue a thread (so the 3-strikes guard can count it)
    [string]$Context,     # full-context handoff: decisions/context the worker needs (Team_rule #6). Rendered as a '## Context / Decisions-so-far' section above the body. Omit = no section.
    [string]$Project,     # viewing tag (e.g. ai-kingdom); routes done/for-owner to per-project subfolders. Omit = untagged (_unsorted)
    [string]$Halt,        # owner-gate stop WIDTH (only meaningful on a 'to: Owner' escalation): lane (default) | all | a,b,c lanes. Set by the escalating manager when the issue blocks other lanes.
    [ValidateSet('claude','codex')][string]$Provider, # optional one-wake runtime override. Omit = recipient's config runtime.
    [string]$Model,       # per-envelope model override. Claude: opus|sonnet|haiku. Codex: sol|terra|luna or exact gpt-5.6-* id. 'fable' remains owner-only.
    [ValidateSet('execution','routing','tracking','checklist','plan','architecture','direction','judgment')][string]$TaskClass,
    [ValidateSet('mission-full','read-only','owner-delegated')][string]$PermissionProfile = 'mission-full',
    [string]$Manager = 'Rey', # convergence point for decisions and phase completion; preserve across worker-to-worker hops.
    [string]$NextTo,          # optional direct next hop from the approved plan (for example Dex -> Veda -> Rey).
    [switch]$HumanRequired,   # true = a real human action is technically required; never delegate this Owner envelope to Acting Owner.
    [ValidateSet('inherit','forbidden','allowed')][string]$SubagentPolicy = 'inherit', # native Codex child policy; never expands parent authority/lane.
    [ValidateRange(0,3)][int]$SubagentLimit = 0, # backward-compatible alias for peak concurrency; prefer SubagentConcurrency.
    [ValidateRange(0,99)][int]$SubagentBudget = 0, # total logical child tasks across waves; 0 = omit/use agent default.
    [ValidateRange(0,3)][int]$SubagentConcurrency = 0, # peak native children at once; 0 = fallback to SubagentLimit/agent default.
    [string[]]$Checks,    # CI-style verification commands. Rin runs each in the project dir (exit 0 = pass) BEFORE waking the recipient; any non-zero bounces the envelope back to you (from:) to fix. Mechanically-decidable checks only (pytest passes, artifact exists) -- not subjective judgment.
    [string[]]$Expects,   # receiver-side deliverables: files this task MUST produce (path/glob, relative to the project dir). Rin stats them AFTER the wake; any missing/empty -> _unverified/ (NOT done, nobody re-woken). Unlike -Checks (shell commands on the sender's OWN done-envelope), -Expects rides the DISPATCH -> catches a worker that exits 0 without producing anything.
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Stop'
# -Encoding UTF8: config.json is UTF-8 (no BOM) with Thai project paths; PS5.1 default ANSI mangles them.
$cfg = Get-Content -Raw -Path $ConfigPath -Encoding UTF8 | ConvertFrom-Json
$mailboxRoot = if ([IO.Path]::IsPathRooted($cfg.mailbox)) { $cfg.mailbox } else { Join-Path $PSScriptRoot $cfg.mailbox }
$staging = Join-Path $mailboxRoot '.staging'
$inbox   = Join-Path $mailboxRoot 'inbox'
New-Item -ItemType Directory -Force -Path $staging, $inbox | Out-Null

$id   = if ($MissionId) { $MissionId } else { 'm-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') }
$name = 'm-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '.md'
# fail-loud: warn if stamping a 'project:' tag that isn't in the registry. It still sends (unknown
# tags fall back to _unsorted + the global gate by design) but a typo'd tag silently losing per-project
# routing is exactly what we want surfaced at send time.
if ($Project -and -not ($cfg.projects -and $cfg.projects.PSObject.Properties[$Project])) {
    $known = if ($cfg.projects) { ($cfg.projects.PSObject.Properties.Name -join ', ') } else { '(none)' }
    Write-Warning "project tag '$Project' is not in the registry (known: $known). It will fall back to _unsorted + the global owner-gate. Check for a typo or add it to config.json."
}

# Hard read-only is a runtime security boundary, not a prompt convention.
# A read-only mission may not smuggle host-side checks, expected writes, or native children into the run.
if ($PermissionProfile -eq 'read-only') {
    if ($Checks -and $Checks.Count -gt 0) { throw "read-only missions cannot declare checks; checks execute on the host outside the worker sandbox" }
    if ($Expects -and $Expects.Count -gt 0) { throw "read-only missions cannot declare expects; read-only workers cannot produce project deliverables" }
    if ($SubagentPolicy -eq 'allowed' -or $SubagentLimit -gt 0 -or $SubagentBudget -gt 0 -or $SubagentConcurrency -gt 0) {
        throw "read-only missions cannot enable native subagents"
    }
    $SubagentPolicy = 'forbidden'
}

# Sensitive canonical roles never expose native multi-agent. Their live Codex wakes also pass
# --disable multi_agent; reject contradictory envelope metadata before writing any mail.
$noSubagentRoles = @('Rey', 'Newwie')
if ($To -in $noSubagentRoles -and ($SubagentPolicy -eq 'allowed' -or $SubagentLimit -gt 0 -or $SubagentBudget -gt 0 -or $SubagentConcurrency -gt 0)) {
    throw "native subagents are forbidden for sensitive role '$To'; remove all subagent permission/budget/concurrency fields and dispatch canonical agents through Rin"
}
$effectiveSubagentPolicy = if ($To -in $noSubagentRoles) { 'forbidden' } else { $SubagentPolicy }
if ($effectiveSubagentPolicy -eq 'forbidden' -and ($SubagentLimit -gt 0 -or $SubagentBudget -gt 0 -or $SubagentConcurrency -gt 0)) {
    throw "subagent_policy is forbidden but a subagent limit/budget/concurrency was requested"
}
$effectiveSubagentConcurrency = if ($SubagentConcurrency -gt 0) { $SubagentConcurrency } else { $SubagentLimit }
if ($SubagentBudget -gt 0 -and $effectiveSubagentConcurrency -gt $SubagentBudget) {
    throw "subagent_concurrency/limit ($effectiveSubagentConcurrency) cannot exceed subagent_budget ($SubagentBudget)"
}

# stamp optional routing/runtime/model/check fields under mission_id only when provided
$projLine = if ($Project) { "`r`nproject: $Project" } else { '' }
$haltLine = if ($Halt) { "`r`nhalt: $Halt" } else { '' }
$providerLine = if ($Provider) { "`r`nprovider: $Provider" } else { '' }
$modelLine = if ($Model) { "`r`nmodel: $Model" } else { '' }
$effectiveTaskClass = if ($TaskClass) { $TaskClass } elseif ($To -eq 'Rey') { 'tracking' } else { 'execution' }
$taskClassLine = "`r`ntask_class: $effectiveTaskClass"
$permissionLine = "`r`npermission_profile: $PermissionProfile"
$managerLine = if ($Manager) { "`r`nmanager: $Manager" } else { '' }
$nextToLine = if ($NextTo) { "`r`nnext_to: $NextTo" } else { '' }
$humanLine = if ($HumanRequired) { "`r`nhuman_required: true" } else { '' }
$subagentPolicyLine = "`r`nsubagent_policy: $effectiveSubagentPolicy"
$subagentLimitLine = if ($SubagentLimit -gt 0) { "`r`nsubagent_limit: $SubagentLimit" } else { '' }
$subagentBudgetLine = if ($SubagentBudget -gt 0) { "`r`nsubagent_budget: $SubagentBudget" } else { '' }
$subagentConcurrencyLine = if ($SubagentConcurrency -gt 0) { "`r`nsubagent_concurrency: $SubagentConcurrency" } else { '' }
# render -Checks as a YAML block list inside the frontmatter (Rin's Get-EnvelopeChecks parses '- ' items)
$checksBlock = if ($Checks -and $Checks.Count -gt 0) { "`r`nchecks:`r`n" + (($Checks | ForEach-Object { "  - $_" }) -join "`r`n") } else { '' }
# render -Expects as a YAML block list (Rin's Get-EnvelopeExpects parses '- ' items; stat'd, never run)
$expectsBlock = if ($Expects -and $Expects.Count -gt 0) { "`r`nexpects:`r`n" + (($Expects | ForEach-Object { "  - $_" }) -join "`r`n") } else { '' }
# full-context handoff (Team_rule #6): render -Context as a section above the body so the worker
# carries the decisions/context, not just "do X". Omitted entirely when -Context is not supplied.
$ctxBlock = if ($Context) { "## Context / Decisions-so-far`r`n$Context`r`n`r`n" } else { '' }
$content = @"
---
to: $To
from: $From
subject: $Subject
mission_id: $id$projLine$haltLine$providerLine$modelLine$taskClassLine$permissionLine$managerLine$nextToLine$humanLine$subagentPolicyLine$subagentLimitLine$subagentBudgetLine$subagentConcurrencyLine$checksBlock$expectsBlock
---
$ctxBlock$Body
"@

# กฎเหล็ก #1: เขียนลง .staging ให้เสร็จ 100% ก่อน
$tmp = Join-Path $staging $name
Set-Content -Path $tmp -Value $content -Encoding UTF8

# แล้วค่อย move เข้า inbox ทีเดียว (atomic)
Move-Item -LiteralPath $tmp -Destination (Join-Path $inbox $name)
$projMsg = if ($Project) { "  (project: $Project)" } else { '' }
Write-Host "sent '$name'  ->  to: $To$projMsg"
