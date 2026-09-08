# status.ps1 - Rin dashboard (READ-ONLY). ASCII-only code on purpose
# (Windows PowerShell 5.1 misparses non-ASCII .ps1 without a BOM). Output text may be Thai (UTF8 console).
#
# Shows, per project: inbox queue, processing, for-owner (waiting on owner), done count, and paused state.
# It NEVER wakes an agent and NEVER moves a file - safe to run anytime while Rin is running.
#   .\status.ps1            # all projects
#   .\status.ps1 -Project ai-kingdom   # filter the inbox/processing breakdown to one lane

param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$Project
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# -Encoding UTF8: config.json is UTF-8 (no BOM) with Thai project paths; PS5.1 default ANSI mangles them.
$cfg = Get-Content -Raw -Path $ConfigPath -Encoding UTF8 | ConvertFrom-Json
$mailboxRoot = if ([IO.Path]::IsPathRooted($cfg.mailbox)) { $cfg.mailbox } else { Join-Path $PSScriptRoot $cfg.mailbox }

$dirs = @{
    inbox      = Join-Path $mailboxRoot 'inbox'
    processing = Join-Path $mailboxRoot 'processing'
    done       = Join-Path $mailboxRoot 'done'
    for_owner  = Join-Path $mailboxRoot 'for-owner'
    paused     = Join-Path $mailboxRoot '_paused'
}

# read 'project:' from YAML frontmatter (same rule as rin.ps1); $null if absent
function Get-EnvelopeProject($path) {
    try { $text = Get-Content -Raw -Path $path } catch { return $null }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $front = $matches[1]
        if ($front -match '(?m)^\s*project:\s*(.+?)\s*$') { return $matches[1].Trim() }
    }
    return $null
}
function Test-KnownProject($proj) {
    return [bool]($proj -and $cfg.projects -and $cfg.projects.PSObject.Properties[$proj])
}
function Get-ProjectLabel($proj) {
    if (Test-KnownProject $proj) { return $proj }
    return '_unsorted'
}
function Add-Count($h, $k) {
    if (-not $h.ContainsKey($k)) { $h[$k] = 0 }
    $h[$k] = $h[$k] + 1
}
# count *.md files directly inside a folder (non-recursive); 0 if folder missing
function Count-Md($folder) {
    if (-not (Test-Path -LiteralPath $folder)) { return 0 }
    return @(Get-ChildItem -LiteralPath $folder -Filter '*.md' -File -ErrorAction SilentlyContinue).Count
}

# ---- tally inbox + processing by project label ----
$inboxByLabel = @{}
$procByLabel  = @{}
foreach ($f in (Get-ChildItem -Path $dirs.inbox -Filter '*.md' -File -ErrorAction SilentlyContinue)) {
    Add-Count $inboxByLabel (Get-ProjectLabel (Get-EnvelopeProject $f.FullName))
}
foreach ($f in (Get-ChildItem -Path $dirs.processing -Filter '*.md' -File -ErrorAction SilentlyContinue)) {
    Add-Count $procByLabel (Get-ProjectLabel (Get-EnvelopeProject $f.FullName))
}

# ---- assemble the list of labels to show: registry order, then any extra subfolders, then _unsorted ----
$labels = New-Object System.Collections.Generic.List[string]
if ($cfg.projects) {
    foreach ($p in $cfg.projects.PSObject.Properties.Name) { if (-not $labels.Contains($p)) { $labels.Add($p) } }
}
foreach ($base in @($dirs.done, $dirs.for_owner)) {
    if (Test-Path -LiteralPath $base) {
        foreach ($d in (Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue)) {
            if (-not $labels.Contains($d.Name)) { $labels.Add($d.Name) }
        }
    }
}
foreach ($k in $inboxByLabel.Keys) { if (-not $labels.Contains($k)) { $labels.Add($k) } }
foreach ($k in $procByLabel.Keys)  { if (-not $labels.Contains($k)) { $labels.Add($k) } }
if (-not $labels.Contains('_unsorted')) { $labels.Add('_unsorted') }

# ---- print ----
Write-Host ''
Write-Host '=== Rin status (read-only) ==='
Write-Host ("mailbox : " + $mailboxRoot)
if ($cfg.base) { Write-Host ("base    : " + $cfg.base) }
$awaitFile = Join-Path $dirs.for_owner '_AWAITING_OWNER.txt'
if (Test-Path -LiteralPath $awaitFile) {
    Write-Host 'GLOBAL  : ZZZ Rin is asleep (awaiting owner) - see mailbox\for-owner\_AWAITING_OWNER.txt'
}
if ($Project) { Write-Host ("filter  : project '" + $Project + "' (inbox/processing breakdown only)") }
Write-Host ''

$fmt = "{0,-14} inbox:{1,-3} processing:{2,-3} for-owner:{3,-3} done:{4,-4} {5}"
Write-Host ($fmt -f 'PROJECT', 'in', 'proc', 'own', 'done', 'state')
Write-Host ('-' * 72)

foreach ($label in $labels) {
    if ($Project -and ($label -ne $Project)) { continue }
    $inb  = if ($inboxByLabel.ContainsKey($label)) { $inboxByLabel[$label] } else { 0 }
    $prc  = if ($procByLabel.ContainsKey($label))  { $procByLabel[$label] }  else { 0 }
    $own  = Count-Md (Join-Path $dirs.for_owner $label)
    $dn   = Count-Md (Join-Path $dirs.done $label)
    $state = ''
    # pause flag only meaningful for known projects (rin.ps1 only pauses known lanes)
    if ((Test-KnownProject $label) -and (Test-Path -LiteralPath (Join-Path $dirs.paused $label))) {
        $state = '[PAUSED]'
    }
    Write-Host ($fmt -f $label, $inb, $prc, $own, $dn, $state)
}

# ---- legacy root-level files (pre multi-project; not under any <project> subfolder) ----
$rootOwn  = Count-Md $dirs.for_owner
$rootDone = Count-Md $dirs.done
if (($rootOwn -gt 0) -or ($rootDone -gt 0)) {
    Write-Host ('-' * 72)
    Write-Host ("{0,-14} {1}" -f '(root/legacy)', ("for-owner:" + $rootOwn + "  done:" + $rootDone + "  <- not yet under a project subfolder"))
}

Write-Host ''
$totalIn  = @(Get-ChildItem -Path $dirs.inbox -Filter '*.md' -File -ErrorAction SilentlyContinue).Count
$totalPrc = @(Get-ChildItem -Path $dirs.processing -Filter '*.md' -File -ErrorAction SilentlyContinue).Count
Write-Host ("totals  : inbox=" + $totalIn + "  processing=" + $totalPrc)

# list paused lanes explicitly so the owner sees what needs resuming
$pausedList = @()
if (Test-Path -LiteralPath $dirs.paused) {
    $pausedList = @(Get-ChildItem -LiteralPath $dirs.paused -File -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
}
if ($pausedList.Count -gt 0) {
    Write-Host ("paused  : " + ($pausedList -join ', ') + "   (resume: rin.ps1 -Resume <project>)")
} else {
    Write-Host 'paused  : (none)'
}
Write-Host ''
