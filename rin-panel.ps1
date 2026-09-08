# rin-panel.ps1 - Rin Control (WinForms GUI). Windows PowerShell 5.1, zero install, double-clickable.
# TEMPORARY control panel: press buttons instead of typing rin.ps1 / rin-auto.ps1 commands.
# Only CALLS the existing scripts (rin-status.ps1 / rin-auto.ps1 / rin.ps1) - never mutates the mailbox.
# Save as UTF-8 WITH BOM (contains Thai) - PS5.1 misparses non-ASCII .ps1 without a BOM.
#
# NON-BLOCKING BY DESIGN (bugfix 2026-07-16): rin.ps1 -Resume can drain + wake a worker for MINUTES.
#   * Action buttons (Start/Stop poller, Resume) launch the script DETACHED via Start-Process (no -Wait):
#     the click handler returns instantly, so the message pump never stalls ("Not Responding"), and the
#     spawned process is INDEPENDENT of the GUI - closing/crashing the panel never kills an in-flight drain.
#   * The status-board / indicator capture (rin-status.ps1, ~1s) runs on a BACKGROUND RUNSPACE and is
#     harvested by a fast poll timer, so even the read refresh never hitches the window.

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
# DPI-aware BEFORE any window exists: without this, Windows bitmap-stretches the 96dpi UI at >100%
# display scaling -> blurry text. Must run before the first HWND is created.
try {
    Add-Type -Namespace Win32 -Name Dpi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
    [void][Win32.Dpi]::SetProcessDPIAware()
} catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# now that the process is DPI-aware, DpiX reports the TRUE display DPI. We scale geometry by hand
# (AutoScaleMode=None below) and let point-based fonts grow with DPI on their own -> crisp at any scale.
$script:scale = 1.0
try { $g0 = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero); $script:scale = [double]$g0.DpiX / 96.0; $g0.Dispose() } catch {}
function Px([int]$v) { [int][math]::Round($v * $script:scale) }

# ---------------------------------------------------------------- paths ----
$RinDir              = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:StatusScript = Join-Path $RinDir 'rin-status.ps1'
$script:AutoScript   = Join-Path $RinDir 'rin-auto.ps1'
$script:RinScript    = Join-Path $RinDir 'rin.ps1'
$script:OwnerModeScript = Join-Path $RinDir 'owner-mode.ps1'
$script:OwnerModeState  = Join-Path $RinDir 'shared\owner-mode.json'
$PsExe               = Join-Path $PSHOME 'powershell.exe'

# resolve the mailbox root the same way rin.ps1 does, then the paused-lane folder
$cfg = Get-Content -Raw -Path (Join-Path $RinDir 'config.json') -Encoding UTF8 | ConvertFrom-Json
$script:OwnerModeState = if ($cfg.owner_state) {
    if ([IO.Path]::IsPathRooted([string]$cfg.owner_state)) { [string]$cfg.owner_state }
    elseif ($cfg.base -and [IO.Path]::IsPathRooted([string]$cfg.base)) { Join-Path ([string]$cfg.base) ([string]$cfg.owner_state) }
    else { Join-Path $RinDir ([string]$cfg.owner_state) }
} else { Join-Path $RinDir 'shared\owner-mode.json' }
$mailboxRoot = if ([IO.Path]::IsPathRooted($cfg.mailbox)) { $cfg.mailbox } else { Join-Path $RinDir $cfg.mailbox }
$script:PausedDir     = Join-Path $mailboxRoot '_paused'
$script:InboxDir      = Join-Path $mailboxRoot 'inbox'
$script:ProcessingDir = Join-Path $mailboxRoot 'processing'
$script:LockFile      = Join-Path $mailboxRoot '.rin.lock'   # single-router lock (Force-stop clears it)
$script:LogDir        = Join-Path $RinDir 'logs'
$script:HandoffLog    = Join-Path $script:LogDir 'handoffs.ndjson'

# crash guard (owner: panel "ระเบิด" while Rin was routing): the panel only READS a live mailbox that Rin
# mutates constantly — files move inbox->processing->done as our 400ms timer scans them, so an enumerate/
# read can lose the race and throw. A monitoring panel must DEGRADE on a lost read, never pop the default
# WinForms crash dialog. Catch any unhandled UI-thread exception, log it quietly, keep the window alive;
# the failed timer tick is simply abandoned and the next one (400ms later) redraws from fresh state.
$script:panelErrLog = Join-Path $RinDir '_panel-error.log'
[System.Windows.Forms.Application]::add_ThreadException({ param($s, $e)
    try { Add-Content -LiteralPath $script:panelErrLog -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $e.Exception.ToString()) } catch {}
})

# ---------- colours: neutral near-black base, quiet rules, ONE green accent (gridgeist) ---------
function C([int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($r, $g, $b) }
# surfaces
$clrBg      = C 0x0E 0x0F 0x13   # app background
$clrSurface = C 0x15 0x17 0x1D   # raised surface (table, board, chip, tile)
$clrHeadBg  = C 0x1B 0x1E 0x26   # table header / control-strip fill
$clrRule    = C 0x2A 0x2E 0x38   # 1px quiet rules + borders
$clrHover   = C 0x22 0x26 0x30   # ghost-button hover
# text
$clrT1      = C 0xF4 0xF5 0xF7   # primary
$clrT2      = C 0x98 0x9E 0xAB   # secondary / labels
$clrT3      = C 0x60 0x66 0x73   # faint (held rows, hints, disabled)
# accent family (green = live / go) — the only saturated colour in the chrome
$clrAcc     = C 0x33 0xC9 0x77 ; $clrAccB = C 0x2A 0xA9 0x63 ; $clrAccH = C 0x3E 0xD8 0x83
$clrAccInk  = C 0x08 0x14 0x0C   # ink on the solid accent button
$clrDanger  = C 0xE2 0x5C 0x5C ; $clrDangerDim = C 0x5A 0x2A 0x2E
# status semantics (queue rows + poller dot)
$clrDotOn   = $clrAcc
$clrDotOff  = $clrT3
$clrGate    = C 0xE6 0xB4 0x4A   # owner-gate / held-lane (amber) — the app's second, restrained semantic hue
$clrGateBg  = C 0x24 0x1E 0x11   # dark amber wash: marks the paused-lane zone as its own region
$clrBoard   = $clrSurface
$clrBoardFg = C 0xC6 0xCB 0xD4
$script:statusFg = $clrT2

# type system: Segoe UI for the interface, one mono family for technical metadata (IDs, lanes, board, KPIs).
# Point sizes are DPI-independent — they render crisp at any display scale once the process is DPI-aware.
$script:installed = (New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name }
$monoName = @('Cascadia Mono', 'Consolas', 'Courier New') | Where-Object { $script:installed -contains $_ } | Select-Object -First 1
if (-not $monoName) { $monoName = 'Consolas' }
function F([single]$sz, [System.Drawing.FontStyle]$st = 'Regular') { New-Object System.Drawing.Font('Segoe UI', $sz, $st) }
$uiFont    = F 9.75
$fTitle    = F 16.5 Bold
$fSub      = F 9.0
$fBtn      = F 10.5 Bold
$fLabel    = F 9.0 Bold
$fSection  = F 10.5 Bold
$fGridHdr  = F 9.0 Bold
$fGrid     = F 10.0
$fChip     = F 10.0 Bold
$fMono     = New-Object System.Drawing.Font($monoName, 9.5)
$boardFont = New-Object System.Drawing.Font($monoName, 10.0)
$fMailVal  = New-Object System.Drawing.Font($monoName, 25.0, [System.Drawing.FontStyle]::Bold)

function NL([string]$t) { if ($null -eq $t) { return '' }; return (($t -split "`r?`n") -join "`r`n") }

# ---------------------------------------- fire a script DETACHED (non-blocking) ---
# Start-Process without -Wait returns at once (UI thread never blocks) and the spawned process is
# independent of this GUI, so a slow drain/wake keeps running even if the panel is closed or crashes.
function Start-Detached([string]$scriptPath, [string[]]$scriptArgs) {
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $scriptPath)) + $scriptArgs
    try { Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList $all | Out-Null; return $true }
    catch { return $false }
}

# ---------------------------------- background status capture (off the UI thread) ---
# rin-status.ps1 + rin-auto.ps1 status run in a reusable runspace; the poll timer harvests the result
# on the UI thread once ready. Reading them on the UI thread would hitch the window ~1s each refresh.
$script:rs = [runspacefactory]::CreateRunspace()
$script:rs.ApartmentState = 'MTA'
$script:rs.ThreadOptions  = 'ReuseThread'
$script:rs.Open()
$script:capPs = $null
$script:capHandle = $null

$script:captureBlock = {
    param($statusScript, $autoScript, $psExe)
    function Cap($scriptPath, $argSuffix) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $suffix = if ($argSuffix) { " $argSuffix" } else { '' }
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"{1}' -f $scriptPath, $suffix
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)
        $et = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        return @{ Out = $out; Err = $et.Result }
    }
    $b = Cap $statusScript ''
    $a = Cap $autoScript 'status'
    [pscustomobject]@{ Board = $b.Out; BoardErr = $b.Err; Auto = $a.Out }
}

function Start-Capture {
    if ($script:capHandle) { return }   # one capture in flight at a time
    $script:capPs = [powershell]::Create()
    $script:capPs.Runspace = $script:rs
    [void]$script:capPs.AddScript($script:captureBlock).AddArgument($script:StatusScript).AddArgument($script:AutoScript).AddArgument($PsExe)
    $script:capHandle = $script:capPs.BeginInvoke()
}

# One glanceable mailbox, not a second dashboard. The owner-decision count deliberately does not live
# here: the large owner desk in the main area is its one canonical visual home.
$script:mailWaitingCount = 0
$script:mailSendingCount = 0
$script:mailProblemCount = 0
$script:mailActiveNames = @()
function Update-MailboxSummary {
    if (-not $script:lblMailWaiting) { return }

    $waiting = [int]$script:mailWaitingCount
    $sending = [int]$script:mailSendingCount
    $problems = [int]$script:mailProblemCount
    $names = @($script:mailActiveNames)

    $script:lblMailWaiting.Text = $waiting.ToString()
    $workerSuffix = if ($names.Count -gt 0) { ' · ' + ($names -join ', ') } else { '' }
    $script:lblMailSending.Text = "กำลังส่ง  $sending ซอง$workerSuffix"

    if ($sending -gt 0) {
        $script:mailBar.BackColor = $clrAcc
        $script:lblMailState.Text = 'Rin กำลังเดินจดหมาย'
        $script:lblMailState.ForeColor = $clrAcc
    } elseif ($waiting -gt 0) {
        $script:mailBar.BackColor = $clrGate
        $script:lblMailState.Text = 'มีจดหมายรอ Rin เดิน'
        $script:lblMailState.ForeColor = $clrGate
    } else {
        $script:mailBar.BackColor = $clrAcc
        $script:lblMailState.Text = 'ตู้ว่าง · พร้อมรับซองใหม่'
        $script:lblMailState.ForeColor = $clrT3
    }

    $script:lblMailProblem.Visible = ($problems -gt 0)
    $script:lblMailProblem.Text = if ($problems -gt 0) { "⚠ ต้องช่วย  $problems ซอง" } else { '' }
    if ($problems -gt 0) { $script:mailBar.BackColor = $clrDanger }
}

# Pull worker/problem state out of rin-status. Queue volume comes straight from the mailbox folders in
# Update-Queue; this avoids making raw diagnostic prose the source of truth for the primary count.
function Update-Overview([string]$board) {
    $names = @([regex]::Matches($board, '(?m)^\s+●\s+(\S+)') | ForEach-Object { $_.Groups[1].Value })
    $script:mailActiveNames = $names

    $script:mailProblemCount = 0
    if ($board -match 'ท่อ Rin\s*:\s*คิว(?:รอส่ง)?:(\d+)\s*รอคุณTop:(\d+)\s*(?:ส่งไม่สำเร็จ|blocked):(\d+)\s*(?:วนซ้ำจนหยุด|deadletter):(\d+)') {
        $script:mailProblemCount = [int]$matches[3] + [int]$matches[4]
    }
    Update-MailboxSummary
    if ($board -match 'router lock\s*:\s*(.+)') {
        $lock = $matches[1].Trim()
        $script:lblLock.Text = 'router lock: ' + $lock
        $script:lblLock.ForeColor = if ($lock -match 'stale') { $clrDanger } else { $clrT3 }
    }
}

function Harvest-Capture {
    if (-not $script:capHandle -or -not $script:capHandle.IsCompleted) { return }
    try {
        $r = @($script:capPs.EndInvoke($script:capHandle))[0]
        if ($r) {
            $t = NL $r.Board
            if ($r.BoardErr -and $r.BoardErr.Trim()) { $t += "`r`n[stderr] " + (NL $r.BoardErr) }
            $script:board.Text = $t.TrimEnd()
            Update-Overview $t
            if ($r.Auto -match 'rin-auto:\s*ON') {
                $script:indicator.Text = '●  poller · ON'; $script:indicator.ForeColor = $clrDotOn
            } else {
                $script:indicator.Text = '●  poller · OFF'; $script:indicator.ForeColor = $clrDotOff
            }
        }
    } catch {
        $script:status.Text = "refresh error: $_"
    } finally {
        try { $script:capPs.Dispose() } catch {}
        $script:capPs = $null
        $script:capHandle = $null
    }
}

# ------------------------------------------------- UI builders (Px = DPI scale) ---
function New-Btn($text, $x, $y, $w, $h, $variant, $anchor) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.SetBounds((Px $x), (Px $y), (Px $w), (Px $h))
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    $b.Font = $fBtn
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Anchor = $anchor
    switch ($variant) {
        'primary'     { $b.BackColor = $clrAcc; $b.ForeColor = $clrAccInk; $b.FlatAppearance.BorderColor = $clrAcc;      $b.FlatAppearance.MouseOverBackColor = $clrAccH }
        'danger'      { $b.BackColor = $clrBg;  $b.ForeColor = $clrDanger; $b.FlatAppearance.BorderColor = $clrDangerDim; $b.FlatAppearance.MouseOverBackColor = $clrHover }
        'accentghost' { $b.BackColor = $clrBg;  $b.ForeColor = $clrAcc;    $b.FlatAppearance.BorderColor = $clrAccB;      $b.FlatAppearance.MouseOverBackColor = $clrHover }
        default       { $b.BackColor = $clrBg;  $b.ForeColor = $clrT1;     $b.FlatAppearance.BorderColor = $clrRule;      $b.FlatAppearance.MouseOverBackColor = $clrHover }
    }
    return $b
}
function New-Lbl($text, $x, $y, $w, $h, $font, $fg, $anchor) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Font = $font; $l.ForeColor = $fg
    $l.SetBounds((Px $x), (Px $y), (Px $w), (Px $h)); $l.Anchor = $anchor
    return $l
}
function New-Rule($x, $y, $w, $anchor) {
    $p = New-Object System.Windows.Forms.Panel
    $p.SetBounds((Px $x), (Px $y), (Px $w), 1); $p.BackColor = $clrRule; $p.Anchor = $anchor
    return $p
}
# ROUND 4 - two-column layout (prototype C-twocol.html, owner-approved). A slim 196px LEFT RAIL holds all
# chrome (brand + gear-filter, poller chip, stale-lock alert, Start/Stop/Refresh, a mailbox summary); the
# MAIN AREA right of the rail leads with a prominent owner-decision zone, then the flowing queue; a
# COLLAPSIBLE BOTTOM STRIP under the main area splits held lanes (per-lane Resume) from the raw status.
# Both boundaries are draggable: rowSplitter resizes queue vs bottom strip; colSplitter resizes held vs raw.
# WinForms has no CSS grid, so the containers are sized by hand in Do-Layout() on shown + resize + drag;
# every geometry number still flows through Px().
# The regions never overlap (rail 0..196, main+bottom start at 196) so z-order is irrelevant - each child
# is placed by explicit bounds, no reliance on WinForms' Dock ordering.
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Rin Control'
$form.ClientSize = New-Object System.Drawing.Size((Px 1240), (Px 720))
$form.MinimumSize = New-Object System.Drawing.Size((Px 900), (Px 520))
$form.BackColor = $clrBg
$form.Font = $uiFont
$form.StartPosition = 'CenterScreen'
# safety net: even with the compaction above, clamp to whatever screen actually runs this so the window
# never spawns off-screen on a smaller/more-scaled display than the one this layout was tuned for.
try {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea   # device px when DPI-aware
    $chromeH = $form.Height - $form.ClientSize.Height
    $chromeW = $form.Width  - $form.ClientSize.Width
    $maxH = $wa.Height - $chromeH - (Px 8)
    $maxW = $wa.Width  - $chromeW - (Px 8)
    $form.ClientSize = New-Object System.Drawing.Size(
        [Math]::Min($form.ClientSize.Width,  $maxW),
        [Math]::Min($form.ClientSize.Height, $maxH))
} catch {}
$form.ForeColor = $clrT1
$form.AutoScaleMode = 'None'   # geometry scaled by hand via Px(); fonts scale by DPI on their own

# ================================================================ region panels ===
# Three containers, all positioned by explicit bounds in Do-Layout(): the fixed-width left rail, the
# main area, and the collapsible bottom strip (which spans only under the main area, not the rail).
$railPanel = New-Object System.Windows.Forms.Panel ; $railPanel.BackColor = $clrBg
$railRule  = New-Object System.Windows.Forms.Panel ; $railRule.BackColor  = $clrRule   # 1px right edge of the rail
$railPanel.Controls.Add($railRule)

$mainPanel = New-Object System.Windows.Forms.Panel ; $mainPanel.BackColor = $clrBg

$bottomPanel = New-Object System.Windows.Forms.Panel ; $bottomPanel.BackColor = $clrBg
$bottomRule  = New-Object System.Windows.Forms.Panel ; $bottomRule.BackColor  = $clrRule   # 1px top edge of the strip
$bottomPanel.Controls.Add($bottomRule)
$script:rowSplitter = New-Object System.Windows.Forms.Panel
$script:rowSplitter.BackColor = $clrHeadBg
$script:rowSplitter.Cursor = [System.Windows.Forms.Cursors]::SizeNS

# --- rail: brand + gear-filter (top row). The gear opens a checkable ContextMenuStrip of known lanes. ---
$title    = New-Lbl 'Rin Control' 14 14 130 20 (F 12.5 Bold) $clrT1 'Top,Left'
$subtitle = New-Lbl 'router panel' 14 35 130 14 (F 8.25)     $clrT3 'Top,Left'
# 'Top,Left' (fixed) — the rail is a fixed 196px column, so the old 'Top,Right' anchor mis-computed its
# offset from the panel's default width and shoved the button off-screen (owner: "ปุ่มฟันเฟืองหาย"). Pin
# it flush-right at x=160 with a fixed Left anchor + a hover tooltip so its purpose is obvious.
$script:btnGear = New-Btn '⚙' 160 13 30 28 'ghost' 'Top,Left'
$script:btnGear.Font = F 11
$script:btnGear.TextAlign = 'MiddleCenter'
$script:btnGear.Padding = New-Object System.Windows.Forms.Padding(0)
$gearTip = New-Object System.Windows.Forms.ToolTip
$gearTip.SetToolTip($script:btnGear, 'ซ่อน/แสดงโปรเจค — ดูเฉพาะเลนที่อยากดู (กัน UI รก)')

# poller chip (reused plumbing target: Harvest flips text/colour ON/OFF)
$script:indicator = New-Object System.Windows.Forms.Label
$script:indicator.Text = '●  poller …'
$script:indicator.Font = $fChip
$script:indicator.TextAlign = 'MiddleLeft'
$script:indicator.BackColor = $clrSurface
$script:indicator.ForeColor = $clrT2
$script:indicator.SetBounds((Px 14), (Px 58), (Px 168), (Px 24))
$script:indicator.Anchor = 'Top,Left'

# stale-lock alert line (reused plumbing target: Update-Overview turns this red when the lock is stale)
$script:lblLock = New-Object System.Windows.Forms.Label
$script:lblLock.Text = 'router lock: …'
$script:lblLock.Font = $fSub
$script:lblLock.ForeColor = $clrT3
$script:lblLock.SetBounds((Px 14), (Px 88), (Px 168), (Px 40))
$script:lblLock.Anchor = 'Top,Left'

# action buttons, stacked (reused detached-launch targets)
$script:btnStart   = New-Btn 'เปิด Rin · Start' 14 134 168 32 'primary' 'Top,Left'
$script:btnStop    = New-Btn 'หยุด Rin · Stop'  14 170 168 32 'danger'  'Top,Left'
$script:btnRefresh = New-Btn '⟳ Refresh' 14 206 104 30 'ghost'  'Top,Left'
# emergency Force-stop (owner ask): Stop is graceful (finishes the running job first); THIS one kills the
# loop + the live rin.ps1 router mid-wake and clears the lock. Red, tooltip-warned (see $railTip below).
$script:btnForce   = New-Btn '⛔'         124 206 58 30 'danger' 'Top,Left'

# transient action feedback (reused: every button handler writes here)
$script:status = New-Lbl 'พร้อม' 14 242 168 30 $fSub $script:statusFg 'Top,Left'
$script:status.AutoEllipsis = $true

# Product-native mailbox summary: a single object answers the rail's operational question. The owner desk
# remains in the main area; no duplicate "รอคุณTop" number is allowed here.
$script:mailboxPanel = New-Object System.Windows.Forms.Panel
$script:mailboxPanel.SetBounds((Px 14), (Px 280), (Px 168), (Px 166))
$script:mailboxPanel.BackColor = $clrSurface ; $script:mailboxPanel.Anchor = 'Top,Left'
$script:mailBar = New-Object System.Windows.Forms.Panel
$script:mailBar.SetBounds(0, 0, (Px 168), (Px 3)); $script:mailBar.BackColor = $clrAcc
$script:mailBar.Anchor = 'Top,Left,Right'
$lblMailbox = New-Lbl '✉  ตู้จดหมาย Rin' 10 10 148 18 $fLabel $clrT1 'Top,Left'
$script:lblMailWaiting = New-Lbl '0' 10 32 62 40 $fMailVal $clrT1 'Top,Left'
$lblMailUnit = New-Lbl 'ซองรอส่ง' 74 48 82 18 $fSub $clrT2 'Top,Left'
$mailRule = New-Object System.Windows.Forms.Panel
$mailRule.SetBounds((Px 10), (Px 78), (Px 148), 1); $mailRule.BackColor = $clrRule
$script:lblMailSending = New-Lbl 'กำลังส่ง  0 ซอง' 10 88 148 18 $fSub $clrT2 'Top,Left'
$script:lblMailState = New-Lbl 'ตู้ว่าง · พร้อมรับซองใหม่' 10 112 148 18 $fSub $clrT3 'Top,Left'
$script:lblMailProblem = New-Lbl '' 10 138 148 18 $fSub $clrDanger 'Top,Left'
$script:lblMailProblem.Visible = $false
$script:mailboxPanel.Controls.AddRange(@($script:mailBar, $lblMailbox, $script:lblMailWaiting,
    $lblMailUnit, $mailRule, $script:lblMailSending, $script:lblMailState, $script:lblMailProblem))

# --- manual lane-pause (owner ask): pick a running lane + hold it. Placed at the rail bottom and kept
# VISUALLY SEPARATE from 'หยุด Rin · Stop' (which stops the whole poller) so the two "หยุด"s don't blur.
# Amber to match the held-lane semantic; wired to `rin.ps1 -Pause <lane>` (mirror of the held Resume). ---
$railSep = New-Object System.Windows.Forms.Panel
$railSep.BackColor = $clrRule ; $railSep.SetBounds((Px 14), (Px 492), (Px 168), 1) ; $railSep.Anchor = 'Top,Left'
$lblPauseHdr = New-Lbl 'จัดการเลน · พักทีละโปรเจค' 14 500 168 14 $fLabel $clrT2 'Top,Left'
$script:pauseCombo = New-Object System.Windows.Forms.ComboBox
$script:pauseCombo.DropDownStyle = 'DropDownList' ; $script:pauseCombo.FlatStyle = 'Flat'
$script:pauseCombo.BackColor = $clrSurface ; $script:pauseCombo.ForeColor = $clrT1 ; $script:pauseCombo.Font = $uiFont
$script:pauseCombo.SetBounds((Px 14), (Px 520), (Px 168), (Px 24)) ; $script:pauseCombo.Anchor = 'Top,Left'
$script:btnPause = New-Btn '⏸ หยุดเลน' 14 548 168 28 'ghost' 'Top,Left'
$script:btnPause.ForeColor = $clrGate ; $script:btnPause.FlatAppearance.BorderColor = $clrGate

# Durable Owner/Acting Owner switch. This writes only shared/owner-mode.json; Rin reads the file fresh
# for every envelope, so no poller restart is needed and the state survives closing this panel.
$ownerSep = New-Object System.Windows.Forms.Panel
$ownerSep.BackColor = $clrRule ; $ownerSep.SetBounds((Px 14), (Px 588), (Px 168), 1) ; $ownerSep.Anchor = 'Top,Left'
$lblOwnerHdr = New-Lbl 'อำนาจเจ้าของ · durable' 14 596 168 14 $fLabel $clrT2 'Top,Left'
$script:lblOwnerMode = New-Lbl 'owner mode: …' 14 616 168 20 $fSub $clrT2 'Top,Left'
$script:btnDelegateOwner = New-Btn '🌙 Sara ดูแล' 14 640 80 30 'ghost' 'Top,Left'
$script:btnReturnOwner   = New-Btn '☀ Top กลับมา' 102 640 80 30 'ghost' 'Top,Left'

# hover help for the whole rail (owner ask 2026-07-24): "หยุด" vs "ฆ่า" is a one-way decision made with the
# mouse already moving — the difference has to live ON the button, not in a doc. One shared ToolTip object;
# AutoPopDelay is stretched because these are 3-line texts, not labels.
$script:railTip = New-Object System.Windows.Forms.ToolTip
$script:railTip.InitialDelay = 400 ; $script:railTip.ReshowDelay = 100 ; $script:railTip.AutoPopDelay = 20000
$script:railTip.SetToolTip($script:btnStart,   "เปิด Rin poller`nวน drain ทุก 30 วิ: เดินซองในกล่อง แล้วปลุก agent ปลายทางให้เอง")
$script:railTip.SetToolTip($script:btnStop,    "หยุดแบบสุภาพ — ไม่ฆ่าใคร`nงานที่กำลังรันอยู่จะทำจนจบ (agent พูดจบประโยค ส่งซองเรียบร้อย) แล้ว Rin ค่อยหลับ`nถ้าตอนกดไม่มีงานเดินอยู่ = หยุดใน ~1 วินาที")
$script:railTip.SetToolTip($script:btnRefresh, "อ่านสถานะใหม่เดี๋ยวนี้`n(ปกติบอร์ดรีเฟรชเองทุก 7 วิอยู่แล้ว)")
$script:railTip.SetToolTip($script:btnForce,   "ฆ่าทันที — หยุดทุกอย่างกลางคัน`nagent ที่กำลังคิดอยู่จะตาย งานรอบนั้นเสีย (Rin จะ reclaim ซองให้เองรอบหน้า)`nใช้เฉพาะตอน Rin ค้าง — ปกติกด 'หยุด Rin' พอ")
$script:railTip.SetToolTip($script:btnPause,   "พักเฉพาะเลนที่เลือก — เลนอื่นยังเดินปกติ`nซองของเลนนี้จะกองรอจนกดปุ่ม Resume ในโซนแช่แข็งด้านล่าง")
$script:railTip.SetToolTip($script:mailboxPanel, "ซองรอส่ง = จดหมายทั้งหมดใน inbox (รวมเลนพัก)`nกำลังส่ง = จดหมายใน processing`nถ้ามีซองส่งไม่สำเร็จ ระบบจะแจ้งว่า 'ต้องช่วย'")
$script:railTip.SetToolTip($script:btnDelegateOwner, "เปิด Acting Owner แบบ durable`nซอง owner-level จะปลุก Sara/Sol; เรื่อง human_required ยังจอดรอคุณTop")
$script:railTip.SetToolTip($script:btnReturnOwner, "คืน owner_mode เป็น active`nซอง owner-level จะกลับมาจอดรอคุณTopตามปกติ")

$railPanel.Controls.AddRange(@($title, $subtitle, $script:btnGear, $script:indicator, $script:lblLock,
    $script:btnStart, $script:btnStop, $script:btnRefresh, $script:btnForce, $script:status, $script:mailboxPanel,
    $railSep, $lblPauseHdr, $script:pauseCombo, $script:btnPause,
    $ownerSep, $lblOwnerHdr, $script:lblOwnerMode, $script:btnDelegateOwner, $script:btnReturnOwner))

# --- main area: owner-decision zone (feature 1), then the flowing-queue label + grid. ---
# The owner zone FLIPS colour by state (Update-OwnerZone sets it): CALM GREEN when 0 pending — a glance
# says "nothing at your desk, all safe" — and only turns ALARM RED when something actually waits on the
# owner. Red must mean "come look now", so it must never cry wolf at 0.
$clrOwnerBg   = C 0x2A 0x16 0x16   # dark red wash — URGENT (something waits on the owner)
$clrOwnerOkBg = C 0x12 0x1F 0x18   # calm dark-green wash — CLEAR (nothing at the owner's desk)
$script:ownerZoneBorder = $clrAcc  # border colour; Update-OwnerZone flips it: green at 0, red at >0
$script:ownerZone = New-Object System.Windows.Forms.Panel
$script:ownerZone.BackColor = $clrOwnerOkBg
$script:ownerZone.Add_Paint({ param($s, $e)
    $pen = New-Object System.Drawing.Pen($script:ownerZoneBorder, 1)
    $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
    $pen.Dispose()
})
$script:ownerHead = New-Object System.Windows.Forms.Label
$script:ownerHead.Text = '🟢 ไม่มีเรื่องรอเคาะ'
$script:ownerHead.Font = $fSection
$script:ownerHead.ForeColor = $clrAcc
$script:ownerHead.AutoSize = $true
$script:ownerHead.Location = New-Object System.Drawing.Point((Px 12), (Px 9))
$script:ownerZone.Controls.Add($script:ownerHead)

$script:qLabel = New-Lbl 'คิวที่กำลังไหล · เรียงตามลำดับที่ Rin จะเดิน — บนสุดคือถัดไป' 0 0 400 18 $fSection $clrT1 'Top,Left,Right'
$script:historyMode = $false
$script:btnMainView = New-Btn 'LOG' 0 0 70 24 'ghost' 'Top,Right'
$script:btnMainView.Font = $fLabel
$script:btnMainView.ForeColor = $clrT2
$script:logDateCombo = New-Object System.Windows.Forms.ComboBox
$script:logDateCombo.DropDownStyle = 'DropDownList'
$script:logDateCombo.FlatStyle = 'Flat'
$script:logDateCombo.BackColor = $clrSurface
$script:logDateCombo.ForeColor = $clrT1
$script:logDateCombo.Font = $fLabel
$script:logDateCombo.Visible = $false
$script:selectedLogDate = $null
$script:updatingLogDates = $false

$script:grid = New-Object System.Windows.Forms.DataGridView
$script:grid.SetBounds((Px 24), (Px 268), (Px 792), (Px 186))
$script:grid.Anchor = 'Top,Bottom,Left,Right'
$script:grid.BackgroundColor = $clrSurface
$script:grid.BorderStyle = 'None'
$script:grid.GridColor = $clrRule
$script:grid.CellBorderStyle = 'SingleHorizontal'   # editorial: horizontal rules only, no vertical grid
$script:grid.ColumnHeadersBorderStyle = 'Single'
$script:grid.Font = $fGrid
$script:grid.RowHeadersVisible = $false
$script:grid.AllowUserToAddRows = $false
$script:grid.AllowUserToDeleteRows = $false
$script:grid.AllowUserToResizeRows = $false
$script:grid.AllowUserToResizeColumns = $false
$script:grid.ReadOnly = $true
$script:grid.MultiSelect = $false
$script:grid.SelectionMode = 'FullRowSelect'
$script:grid.AutoSizeColumnsMode = 'Fill'
$script:grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
$script:grid.ColumnHeadersHeight = (Px 34)
$script:grid.EnableHeadersVisualStyles = $false
$script:grid.ColumnHeadersDefaultCellStyle.BackColor = $clrHeadBg
$script:grid.ColumnHeadersDefaultCellStyle.ForeColor = $clrT2
$script:grid.ColumnHeadersDefaultCellStyle.Font = $fGridHdr
$script:grid.ColumnHeadersDefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding((Px 8), 0, 0, 0)
$script:grid.DefaultCellStyle.BackColor = $clrSurface
$script:grid.DefaultCellStyle.ForeColor = $clrBoardFg
$script:grid.DefaultCellStyle.SelectionBackColor = $clrHeadBg
$script:grid.DefaultCellStyle.SelectionForeColor = $clrT1
$script:grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding((Px 8), 0, (Px 6), 0)
$script:grid.RowTemplate.Height = (Px 30)
$defs = @(
    @('num',     '#',      7),
    @('to',      'ถึง',    13),
    @('from',    'จาก',    11),
    @('subject', 'เรื่อง', 44),
    @('lane',    'lane',   12),
    @('state',   'สถานะ',  20))
foreach ($d in $defs) {
    $ci = $script:grid.Columns.Add($d[0], $d[1])
    $script:grid.Columns[$ci].FillWeight = $d[2]
    $script:grid.Columns[$ci].SortMode = 'NotSortable'
}
# mono for technical metadata columns (index, lane); muted so the human fields lead
$script:grid.Columns['num'].DefaultCellStyle.Font = $fMono
$script:grid.Columns['num'].DefaultCellStyle.ForeColor = $clrT3
$script:grid.Columns['num'].DefaultCellStyle.Alignment = 'MiddleCenter'
$script:grid.Columns['lane'].DefaultCellStyle.Font = $fMono
$script:grid.Columns['lane'].DefaultCellStyle.ForeColor = $clrT2

# --- collapsible bottom strip (prototype: ".bottom"): a full-width toggle bar that always stays
# visible, over a two-column body — LEFT = held/paused lanes (per-lane Resume), RIGHT = raw rin-status.
# The owner-facing 24-hour shift log shares the large main table with the live queue instead of being cramped here.
# the toggle itself never hides (nothing vanishes with no way back). All geometry lives in Do-Layout. ---
$script:bottomCollapsed = $false
$script:bottomRatio = 0.44
$script:heldRatio = 0.50
$script:rowDragging = $false
$script:colDragging = $false

$script:bottomToggle = New-Object System.Windows.Forms.Button
$script:bottomToggle.Text = '▾ แช่แข็ง & สถานะดิบ'
$script:bottomToggle.FlatStyle = 'Flat'
$script:bottomToggle.FlatAppearance.BorderSize = 0
$script:bottomToggle.BackColor = $clrHeadBg
$script:bottomToggle.ForeColor = $clrT2
$script:bottomToggle.Font = $fSub
$script:bottomToggle.TextAlign = 'MiddleLeft'
$script:bottomToggle.Padding = New-Object System.Windows.Forms.Padding((Px 20), 0, 0, 0)
$script:bottomToggle.Cursor = [System.Windows.Forms.Cursors]::Hand

$script:bottomBody = New-Object System.Windows.Forms.Panel ; $script:bottomBody.BackColor = $clrBg
$script:heldCol = New-Object System.Windows.Forms.Panel ; $script:heldCol.BackColor = $clrBg ; $script:heldCol.AutoScroll = $true
$script:rawCol  = New-Object System.Windows.Forms.Panel ; $script:rawCol.BackColor  = $clrBg
$script:colSplitter = New-Object System.Windows.Forms.Panel
$script:colSplitter.BackColor = $clrHeadBg
$script:colSplitter.Cursor = [System.Windows.Forms.Cursors]::SizeWE

$script:rawLabel = New-Object System.Windows.Forms.Label
$script:rawLabel.Text = 'สถานะดิบ · rin-status · เลื่อนด้วยล้อเมาส์'
$script:rawLabel.Font = $fSub
$script:rawLabel.ForeColor = $clrT3
$script:rawLabel.AutoSize = $true

# Compact, scroll-chrome-free activity ledger. It consumes the durable structured handoff log rather than
# done/ envelopes, so mailbox cleanup never erases the owner's shift history. Rows are newest first.
$script:activityGrid = New-Object System.Windows.Forms.DataGridView
$script:activityGrid.BackgroundColor = $clrSurface
$script:activityGrid.BorderStyle = 'None'
$script:activityGrid.GridColor = $clrRule
$script:activityGrid.CellBorderStyle = 'SingleHorizontal'
$script:activityGrid.ColumnHeadersBorderStyle = 'None'
$script:activityGrid.Font = $fGrid
$script:activityGrid.RowHeadersVisible = $false
$script:activityGrid.AllowUserToAddRows = $false
$script:activityGrid.AllowUserToDeleteRows = $false
$script:activityGrid.AllowUserToResizeRows = $false
$script:activityGrid.AllowUserToResizeColumns = $false
$script:activityGrid.ReadOnly = $true
$script:activityGrid.MultiSelect = $false
$script:activityGrid.SelectionMode = 'FullRowSelect'
$script:activityGrid.AutoSizeColumnsMode = 'Fill'
$script:activityGrid.ScrollBars = 'None'
$script:activityGrid.ColumnHeadersHeightSizeMode = 'DisableResizing'
$script:activityGrid.ColumnHeadersHeight = (Px 25)
$script:activityGrid.EnableHeadersVisualStyles = $false
$script:activityGrid.ColumnHeadersDefaultCellStyle.BackColor = $clrHeadBg
$script:activityGrid.ColumnHeadersDefaultCellStyle.ForeColor = $clrT3
$script:activityGrid.ColumnHeadersDefaultCellStyle.Font = $fLabel
$script:activityGrid.DefaultCellStyle.BackColor = $clrSurface
$script:activityGrid.DefaultCellStyle.ForeColor = $clrBoardFg
$script:activityGrid.DefaultCellStyle.SelectionBackColor = $clrHeadBg
$script:activityGrid.DefaultCellStyle.SelectionForeColor = $clrT1
$script:activityGrid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding((Px 5), 0, (Px 4), 0)
$script:activityGrid.RowTemplate.Height = (Px 26)
$script:activityGrid.Visible = $false
$activityDefs = @(
    @('when',    'เวลา',   13),
    @('to',      'ถึง',    13),
    @('from',    'จาก',    11),
    @('subject', 'เรื่อง', 38),
    @('lane',    'lane',   12),
    @('state',   'สถานะ',  18))
foreach ($d in $activityDefs) {
    $ci = $script:activityGrid.Columns.Add($d[0], $d[1])
    $script:activityGrid.Columns[$ci].FillWeight = $d[2]
    $script:activityGrid.Columns[$ci].SortMode = 'NotSortable'
}
$script:activityGrid.Columns['when'].DefaultCellStyle.Font = $fMono
$script:activityGrid.Columns['when'].DefaultCellStyle.ForeColor = $clrT3
$script:activityGrid.Columns['lane'].DefaultCellStyle.Font = $fMono
$script:activityGrid.Columns['lane'].DefaultCellStyle.ForeColor = $clrT2
$script:activityGrid.Add_MouseWheel({ param($s, $e)
    if ($s.Rows.Count -le 1) { return }
    $current = if ($s.FirstDisplayedScrollingRowIndex -ge 0) { $s.FirstDisplayedScrollingRowIndex } else { 0 }
    $step = if ($e.Delta -gt 0) { -3 } else { 3 }
    $target = [Math]::Max(0, [Math]::Min(($s.Rows.Count - 1), ($current + $step)))
    try { $s.FirstDisplayedScrollingRowIndex = $target } catch {}
})
$script:activityGrid.Add_CellDoubleClick({ param($s, $e)
    if ($e.RowIndex -lt 0) { return }
    $path = [string]$s.Rows[$e.RowIndex].Tag
    if ($path -and (Test-Path -LiteralPath $path)) {
        try { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"{0}"' -f $path) | Out-Null } catch {}
    }
})

$script:bottomBody.Controls.AddRange(@($script:heldCol, $script:colSplitter, $script:rawCol))
$bottomPanel.Controls.AddRange(@($script:bottomToggle, $script:bottomBody))

$script:board = New-Object System.Windows.Forms.TextBox
$script:board.Multiline = $true
$script:board.ReadOnly = $true
# Raw status is supporting information, so native Windows scrollbars (bright white in a dark app) are
# intentionally hidden. Word-wrap removes horizontal overflow; the read-only TextBox still supports
# mouse-wheel, arrow-key and PageUp/PageDown scrolling when focused.
$script:board.WordWrap = $true
$script:board.ScrollBars = 'None'
$script:board.BackColor = $clrSurface
$script:board.ForeColor = $clrBoardFg
$script:board.Font = $boardFont
$script:board.BorderStyle = 'None'
$script:board.Text = 'กำลังโหลดสถานะ…'
$script:board.Add_MouseWheel({ param($s, $e)
    # With ScrollBars=None, WinForms does not reliably move a read-only TextBox on wheel input. Move its
    # caret by logical lines and reveal it instead; no native scrollbar or DPI-specific geometry needed.
    $currentLine = $s.GetLineFromCharIndex($s.SelectionStart)
    $step = if ($e.Delta -gt 0) { -3 } else { 3 }
    $targetLine = [Math]::Max(0, [Math]::Min(($s.Lines.Count - 1), ($currentLine + $step)))
    $charIndex = $s.GetFirstCharIndexFromLine($targetLine)
    if ($charIndex -ge 0) {
        $s.SelectionStart = $charIndex
        $s.SelectionLength = 0
        $s.ScrollToCaret()
    }
})

# --- parent each control into its region container; the three regions go on the form ---
$script:rawCol.Controls.AddRange(@($script:rawLabel, $script:board))
$mainPanel.Controls.AddRange(@($script:ownerZone, $script:qLabel, $script:btnMainView, $script:logDateCombo, $script:grid, $script:activityGrid))
$form.Controls.AddRange(@($railPanel, $mainPanel, $script:rowSplitter, $bottomPanel))

# ------------------------------------------------------------ Do-Layout ---
# WinForms has no CSS grid: size the three regions by hand from the current ClientSize + collapse state,
# then flow each region's children. Called on shown, on resize, on the bottom-toggle, and whenever the
# owner zone's height changes. $script:ownerZoneHeight is maintained by Update-OwnerZone.
$script:ownerZoneHeight = Px 40
function Do-Layout {
    $cw = $form.ClientSize.Width
    $ch = $form.ClientSize.Height
    if ($cw -lt (Px 240) -or $ch -lt (Px 200)) { return }   # minimized / degenerate size -> skip
    $railW   = Px 196
    $toggleH = Px 30
    $splitH  = if ($script:bottomCollapsed) { 0 } else { Px 6 }
    if ($script:bottomCollapsed) {
        $bottomH = $toggleH
    } else {
        $bottomH = [int]($ch * $script:bottomRatio)
        $bottomH = [Math]::Min($bottomH, $ch - (Px 240) - $splitH)
        if ($bottomH -lt (Px 120)) { $bottomH = Px 120 }
    }
    $mainH = $ch - $bottomH - $splitH

    $railPanel.SetBounds(0, 0, $railW, $ch)
    $mainPanel.SetBounds($railW, 0, ($cw - $railW), $mainH)
    if ($script:bottomCollapsed) {
        $script:rowSplitter.Visible = $false
    } else {
        $script:rowSplitter.Visible = $true
        $script:rowSplitter.SetBounds($railW, $mainH, ($cw - $railW), $splitH)
    }
    $bottomPanel.SetBounds($railW, ($mainH + $splitH), ($cw - $railW), $bottomH)
    $railRule.SetBounds(($railW - 1), 0, 1, $ch)
    $bottomRule.SetBounds(0, 0, ($cw - $railW), 1)

    # main children: owner zone (variable height) -> queue label -> queue grid (fills the rest)
    $sidePad = Px 22
    $innerW = $mainPanel.ClientSize.Width - ($sidePad * 2)
    if ($innerW -lt (Px 100)) { $innerW = Px 100 }
    $y = Px 18
    $script:ownerZone.SetBounds($sidePad, $y, $innerW, $script:ownerZoneHeight)
    $y += $script:ownerZoneHeight + (Px 16)
    $viewW = Px 70
    $dateW = Px 126
    $gapW = Px 8
    $toolsW = $viewW + $dateW + $gapW
    $script:qLabel.SetBounds($sidePad, $y, ($innerW - $toolsW - (Px 10)), (Px 18))
    $script:btnMainView.SetBounds(($sidePad + $innerW - $viewW), ($y - (Px 4)), $viewW, (Px 24))
    $script:logDateCombo.SetBounds(($sidePad + $innerW - $viewW - $gapW - $dateW), ($y - (Px 4)), $dateW, (Px 24))
    $y += Px 24
    $gridH = $mainPanel.ClientSize.Height - $y - (Px 14)
    if ($gridH -lt (Px 60)) { $gridH = Px 60 }
    $script:grid.SetBounds($sidePad, $y, $innerW, $gridH)
    $script:activityGrid.SetBounds($sidePad, $y, $innerW, $gridH)

    # bottom children: toggle bar (always visible) + two-column body (hidden when collapsed)
    $bw = $bottomPanel.ClientSize.Width
    $script:bottomToggle.SetBounds(0, 1, $bw, $toggleH)
    if ($script:bottomCollapsed) {
        $script:bottomBody.Visible = $false
    } else {
        $script:bottomBody.Visible = $true
        $byTop = $toggleH + 1
        $script:bottomBody.SetBounds(0, $byTop, $bw, ($bottomPanel.ClientSize.Height - $byTop))
        $splitW = Px 6
        $usableW = $bw - $splitW
        $colW = [int]($usableW * $script:heldRatio)
        $minHeld = Px 160
        $minRaw = Px 240
        if ($usableW -ge ($minHeld + $minRaw)) {
            $colW = [Math]::Max($minHeld, [Math]::Min($colW, ($usableW - $minRaw)))
        } else {
            $colW = [int]($usableW / 2)
        }
        $bh = $script:bottomBody.ClientSize.Height
        $script:heldCol.SetBounds(0, 0, $colW, $bh)
        $script:colSplitter.SetBounds($colW, 0, $splitW, $bh)
        $script:rawCol.SetBounds(($colW + $splitW), 0, ($bw - $colW - $splitW), $bh)
        $rp = Px 14
        $rcw = $script:rawCol.ClientSize.Width - ($rp * 2)
        if ($rcw -lt (Px 60)) { $rcw = Px 60 }
        $script:rawLabel.SetBounds($rp, $rp, $rcw, (Px 18))
        $contentTop = $rp + (Px 24)
        $contentH = $script:rawCol.ClientSize.Height - $contentTop - $rp
        if ($contentH -lt (Px 30)) { $contentH = Px 30 }
        $script:board.SetBounds($rp, $contentTop, $rcw, $contentH)
    }
}

# toggle: flip collapse, swap the caret, re-layout (the queue grid grows into the freed space)
$script:bottomToggle.Add_Click({
    $script:bottomCollapsed = -not $script:bottomCollapsed
    $script:bottomToggle.Text = (& { if ($script:bottomCollapsed) { '▸' } else { '▾' } }) + ' แช่แข็ง & สถานะดิบ'
    Do-Layout
})

# One large work table, two familiar views: current queue and a date-separated durable log.
$script:btnMainView.Add_Click({
    $script:historyMode = -not $script:historyMode
    $script:grid.Visible = -not $script:historyMode
    $script:activityGrid.Visible = $script:historyMode
    $script:logDateCombo.Visible = $script:historyMode
    if ($script:historyMode) {
        Update-Activity
        $chosenDate = if ($script:logDateCombo.SelectedItem) { [string]$script:logDateCombo.SelectedItem } else { 'ยังไม่มีวันที่' }
        $script:qLabel.Text = "LOG · $chosenDate · $($script:activityEventCount) รายการ — ใหม่สุดอยู่บน"
        $script:btnMainView.Text = 'กลับไปดูคิว'
    } else {
        $script:qLabel.Text = 'คิวที่กำลังไหล · เรียงตามลำดับที่ Rin จะเดิน — บนสุดคือถัดไป'
        $script:btnMainView.Text = 'LOG'
    }
    Do-Layout
})
$script:logDateCombo.Add_SelectedIndexChanged({
    if (-not $script:updatingLogDates -and $script:historyMode) {
        $script:selectedLogDate = [string]$script:logDateCombo.SelectedItem
        Update-Activity -Force
    }
})

# ------------------------------------------------------------- behaviour ---
function Get-PausedLanes {
    if (-not (Test-Path -LiteralPath $script:PausedDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $script:PausedDir -File -ErrorAction SilentlyContinue |
        Sort-Object Name | Select-Object -ExpandProperty Name)
}

# --- gear hide/show-projects filter (feature 2): a persisted set of hidden lanes, applied to the queue,
# owner zone, held column, and the Queue/Owner KPI counts. Known lanes = the union seen across those. ---
$script:ForOwnerDir = Join-Path $mailboxRoot 'for-owner'
$script:PrefsFile   = Join-Path $RinDir '_panel-prefs.json'
$script:hiddenLanes = @()
$script:knownLanes  = @{}   # lane -> $true, union across queue + held + owner-zone + _paused

function Test-LaneHidden([string]$lane) { return ($lane -and ($script:hiddenLanes -contains $lane)) }

function Load-Prefs {
    try {
        if (Test-Path -LiteralPath $script:PrefsFile) {
            $j = Get-Content -Raw -LiteralPath $script:PrefsFile -Encoding UTF8 | ConvertFrom-Json
            if ($j -and $j.hidden) { $script:hiddenLanes = @($j.hidden) }
            if ($j -and $j.PSObject.Properties['bottom_ratio']) {
                $v = [double]$j.bottom_ratio
                if ($v -ge 0.18 -and $v -le 0.75) { $script:bottomRatio = $v }
            }
            if ($j -and $j.PSObject.Properties['held_ratio']) {
                $v = [double]$j.held_ratio
                if ($v -ge 0.15 -and $v -le 0.85) { $script:heldRatio = $v }
            }
        }
    } catch {}
}
function Save-Prefs {
    try {
        $obj  = [pscustomobject]@{
            hidden = @($script:hiddenLanes)
            bottom_ratio = [Math]::Round($script:bottomRatio, 4)
            held_ratio = [Math]::Round($script:heldRatio, 4)
        }
        $json = $obj | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($script:PrefsFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

# Draggable layout handles. Ratios (rather than raw pixels) survive DPI/window-size changes.
# Capture keeps the drag alive even when the pointer leaves the 6px grip.
$splitTip = New-Object System.Windows.Forms.ToolTip
$splitTip.SetToolTip($script:rowSplitter, 'ลากขึ้น–ลง เพื่อแบ่งพื้นที่คิวกับแผงล่าง')
$splitTip.SetToolTip($script:colSplitter, 'ลากซ้าย–ขวา เพื่อแบ่งพื้นที่แช่แข็งกับสถานะดิบ')

$script:rowSplitter.Add_MouseEnter({ if (-not $script:rowDragging) { $script:rowSplitter.BackColor = $clrT3 } })
$script:rowSplitter.Add_MouseLeave({ if (-not $script:rowDragging) { $script:rowSplitter.BackColor = $clrHeadBg } })
$script:rowSplitter.Add_MouseDown({
    param($s, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left -or $script:bottomCollapsed) { return }
    $script:rowDragging = $true
    $s.Capture = $true
    $s.BackColor = $clrT3
})
$script:rowSplitter.Add_MouseMove({
    param($s, $e)
    if (-not $script:rowDragging) { return }
    $pt = $form.PointToClient([System.Windows.Forms.Control]::MousePosition)
    $ch = $form.ClientSize.Height
    $splitH = Px 6
    $minBottom = Px 120
    $maxBottom = $ch - (Px 240) - $splitH
    if ($maxBottom -lt $minBottom) { return }
    $wanted = $ch - $pt.Y - $splitH
    $wanted = [Math]::Max($minBottom, [Math]::Min($wanted, $maxBottom))
    $script:bottomRatio = [double]$wanted / [double]$ch
    Do-Layout
})
$script:rowSplitter.Add_MouseUp({
    param($s, $e)
    if (-not $script:rowDragging) { return }
    $script:rowDragging = $false
    $s.Capture = $false
    $s.BackColor = $clrHeadBg
    Save-Prefs
})

$script:colSplitter.Add_MouseEnter({ if (-not $script:colDragging) { $script:colSplitter.BackColor = $clrT3 } })
$script:colSplitter.Add_MouseLeave({ if (-not $script:colDragging) { $script:colSplitter.BackColor = $clrHeadBg } })
$script:colSplitter.Add_MouseDown({
    param($s, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    $script:colDragging = $true
    $s.Capture = $true
    $s.BackColor = $clrT3
})
$script:colSplitter.Add_MouseMove({
    param($s, $e)
    if (-not $script:colDragging) { return }
    $pt = $script:bottomBody.PointToClient([System.Windows.Forms.Control]::MousePosition)
    $splitW = Px 6
    $usableW = $script:bottomBody.ClientSize.Width - $splitW
    $minHeld = Px 160
    $minRaw = Px 240
    if ($usableW -lt ($minHeld + $minRaw)) { return }
    $wanted = $pt.X - [int]($splitW / 2)
    $wanted = [Math]::Max($minHeld, [Math]::Min($wanted, ($usableW - $minRaw)))
    $script:heldRatio = [double]$wanted / [double]$usableW
    Do-Layout
})
$script:colSplitter.Add_MouseUp({
    param($s, $e)
    if (-not $script:colDragging) { return }
    $script:colDragging = $false
    $s.Capture = $false
    $s.BackColor = $clrHeadBg
    Save-Prefs
    $script:queueSig = '<split-resize>'
    Update-Queue
})

# ⚙ menu: a checkable ContextMenuStrip of every known lane (checked = shown). Toggling persists the set
# and forces the queue + owner zone to re-render (their sigs include the hidden set, so they rebuild).
$script:btnGear.Add_Click({
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $menu.BackColor = $clrHeadBg ; $menu.ForeColor = $clrT1
    $lanes = @($script:knownLanes.Keys | Sort-Object)
    if ($lanes.Count -eq 0) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem('(ยังไม่พบ lane)')
        $mi.Enabled = $false
        [void]$menu.Items.Add($mi)
    } else {
        foreach ($lane in $lanes) {
            $mi = New-Object System.Windows.Forms.ToolStripMenuItem($lane)
            $mi.CheckOnClick = $true
            $mi.Checked = (-not (Test-LaneHidden $lane))   # set BEFORE wiring the handler so it doesn't fire now
            $mi.Tag = $lane
            $mi.Add_CheckedChanged({
                param($s, $e)
                $ln = [string]$s.Tag
                if ($s.Checked) { $script:hiddenLanes = @($script:hiddenLanes | Where-Object { $_ -ne $ln }) }
                elseif ($script:hiddenLanes -notcontains $ln) { $script:hiddenLanes += $ln }
                Save-Prefs
                $script:queueSig = '<filter>' ; $script:ownerSig = '<filter>'
                Update-Queue ; Update-OwnerZone
            })
            [void]$menu.Items.Add($mi)
        }
    }
    $menu.Show($script:btnGear, 0, $script:btnGear.Height)
})

# read to/from/subject/project from an envelope's YAML frontmatter (same fields rin.ps1 routes on)
function Read-Envelope($path) {
    $o = [pscustomobject]@{ To = '—'; From = '—'; Subject = '(ไม่มีหัวข้อ)'; Project = $null }
    # -Encoding UTF8: envelopes are UTF-8 (some without a BOM); PS5.1's default ANSI read mangles Thai subjects
    try { $text = Get-Content -Raw -LiteralPath $path -Encoding UTF8 -ErrorAction Stop } catch { return $o }
    if ($text -match '(?s)^---(.*?)\r?\n---') {
        $fr = $matches[1]
        if ($fr -match '(?m)^\s*to:\s*(.+?)\s*$')      { $o.To      = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*from:\s*(.+?)\s*$')     { $o.From    = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*subject:\s*(.+?)\s*$')  { $o.Subject = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*project:\s*(.+?)\s*$')  { $o.Project = $matches[1].Trim() }
    }
    return $o
}

# like Read-Envelope, but also returns a short body excerpt = the first non-empty line after the closing
# frontmatter '---', trimmed to ~160 chars (used as the "ต้องเคาะ:" ask; falls back to subject if empty).
function Read-OwnerEnvelope($path) {
    $o = [pscustomobject]@{ To = '—'; From = '—'; Subject = '(ไม่มีหัวข้อ)'; Project = $null; Excerpt = '' }
    try { $text = Get-Content -Raw -LiteralPath $path -Encoding UTF8 -ErrorAction Stop } catch { return $o }
    if ($text -match '(?s)^---(.*?)\r?\n---(.*)$') {
        $fr = $matches[1]; $body = $matches[2]   # capture BOTH before the inner -match calls overwrite $matches
        if ($fr -match '(?m)^\s*to:\s*(.+?)\s*$')      { $o.To      = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*from:\s*(.+?)\s*$')     { $o.From    = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*subject:\s*(.+?)\s*$')  { $o.Subject = $matches[1].Trim() }
        if ($fr -match '(?m)^\s*project:\s*(.+?)\s*$')  { $o.Project = $matches[1].Trim() }
        $line = @($body -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
        if ($line.Count -gt 0) {
            $ex = $line[0].Trim()
            if ($ex.Length -gt 160) { $ex = $ex.Substring(0, 160) + '…' }
            $o.Excerpt = $ex
        }
    }
    return $o
}

# one owner-decision card: from (amber, bold) + subject on the meta line, a wrapping "ต้องเคาะ:" ask
# below, an amber left-spine + hairline border. Coords are device px; height is measured from the ask.
function New-OwnerCard($c, $x, $y, $w) {
    $card = New-Object System.Windows.Forms.Panel
    $card.BackColor = $clrSurface
    $from = New-Object System.Windows.Forms.Label
    $from.AutoSize = $true ; $from.Font = $fLabel ; $from.ForeColor = $clrGate ; $from.Text = $c.From
    $from.Location = New-Object System.Drawing.Point((Px 12), (Px 8))
    $card.Controls.Add($from)
    $subjX = (Px 12) + $from.PreferredWidth + (Px 8)
    $subj = New-Object System.Windows.Forms.Label
    $subj.AutoSize = $false ; $subj.AutoEllipsis = $true ; $subj.Font = $fSub ; $subj.ForeColor = $clrT1 ; $subj.Text = $c.Subject
    $subj.SetBounds($subjX, (Px 9), [Math]::Max((Px 40), ($w - $subjX - (Px 12))), (Px 16))
    $ask = New-Object System.Windows.Forms.Label
    $ask.Font = $fSub ; $ask.ForeColor = $clrT2 ; $ask.Text = 'ต้องเคาะ: ' + $c.Ask
    $ask.MaximumSize = New-Object System.Drawing.Size(($w - (Px 24)), 0)
    $ask.AutoSize = $true
    $ask.Location = New-Object System.Drawing.Point((Px 12), (Px 28))
    $card.Controls.AddRange(@($subj, $ask))
    $card.SetBounds($x, $y, $w, ($ask.Bottom + (Px 10)))
    $card.Add_Paint({ param($s, $e)
        $pen = New-Object System.Drawing.Pen($clrGate, 1) ; $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1) ; $pen.Dispose()
        $br  = New-Object System.Drawing.SolidBrush($clrGate) ; $e.Graphics.FillRectangle($br, 0, 0, (Px 3), $s.Height) ; $br.Dispose()
    })
    return $card
}

# owner-decision zone (feature 1): counts ONLY for-owner/**/*.md (recursive, minus _-archive folders) —
# the SAME set rin-status counts for its "รอคุณTop" number, so the zone and the raw board never disagree.
# A to:Owner envelope still sitting in inbox/processing is unrouted mail, NOT a live owner-gate (Rin only
# halts a lane INTO for-owner\ when it processes such an envelope); it shows in the queue/held zone instead.
# Rebuilds the cards and recomputes the zone height (Do-Layout places the queue). This zone is the sole
# visual home for the owner-decision count.
$script:ownerSig = '<init>'
function Update-OwnerZone {
    $items = @()
    if (Test-Path -LiteralPath $script:ForOwnerDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $script:ForOwnerDir -Filter '*.md' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)) {
            # skip anything inside a '_'-prefixed subfolder: Rin archives SETTLED decisions into
            # for-owner\_resolved-*\ — recursing them would resurrect already-answered items as "pending".
            # ponytail: match a '_folder' segment anywhere in the full path (no '.\' in any real segment
            # above for-owner) — avoids the Substring-offset bug when mailboxRoot resolves via './mailbox'.
            if ($f.FullName -match '[\\/]_[^\\/]+[\\/]') { continue }
            $items += $f
        }
    }
    $sig = (@($items | ForEach-Object { $_.FullName + $_.LastWriteTimeUtc.Ticks }) -join '|') + '||h:' + ($script:hiddenLanes -join ',')
    if ($sig -eq $script:ownerSig) { return }
    $script:ownerSig = $sig

    $cards = @()
    foreach ($f in $items) {
        $e = Read-OwnerEnvelope $f.FullName
        # skip non-envelopes (GUARD_/marker files with no frontmatter): they parse to the bare defaults
        # and would render as an empty "— / (ไม่มีหัวข้อ)" ghost card that still bumps the count.
        if ($e.From -eq '—' -and $e.Subject -eq '(ไม่มีหัวข้อ)') { continue }
        $lane = if ($e.Project) { $e.Project } else { '—' }
        if ($lane -ne '—') { $script:knownLanes[$lane] = $true }
        if (Test-LaneHidden $lane) { continue }
        $ask = if ($e.Excerpt) { $e.Excerpt } else { $e.Subject }
        $cards += [pscustomobject]@{ From = $e.From; Subject = $e.Subject; Ask = $ask; Lane = $lane }
    }
    $script:ownerZone.SuspendLayout()
    @($script:ownerZone.Controls | Where-Object { $_ -ne $script:ownerHead }) |
        ForEach-Object { $script:ownerZone.Controls.Remove($_); $_.Dispose() }
    # flip the WHOLE zone's colour by state — calm green at 0, alarm red at >0 (red must never cry wolf).
    if ($cards.Count -gt 0) {
        $script:ownerZoneBorder = $clrDanger
        $script:ownerZone.BackColor = $clrOwnerBg
        $script:ownerHead.Text = "🔴 รอคุณTop ตัดสิน  $($cards.Count) เรื่อง"
        $script:ownerHead.ForeColor = (C 0xFF 0xB4 0xB1)
    } else {
        $script:ownerZoneBorder = $clrAcc
        $script:ownerZone.BackColor = $clrOwnerOkBg
        $script:ownerHead.Text = '🟢 ไม่มีเรื่องรอเคาะ'
        $script:ownerHead.ForeColor = $clrAcc
    }
    $script:ownerZone.Invalidate()   # repaint the border in the flipped colour
    $zoneW = $script:ownerZone.ClientSize.Width
    if ($zoneW -lt (Px 120)) { $zoneW = $mainPanel.ClientSize.Width - (Px 44) }   # first-layout fallback
    if ($zoneW -lt (Px 120)) { $zoneW = Px 600 }
    $innerW = $zoneW - (Px 24)
    if ($cards.Count -eq 0) {
        $q = New-Lbl 'โล่ง · ทุกอย่างยังไหลปกติ ยังไม่มีเรื่องถึงมือคุณ' 0 0 380 16 $fSub $clrT3 'Top,Left'
        $q.Location = New-Object System.Drawing.Point((Px 12), (Px 32))
        $script:ownerZone.Controls.Add($q)
        $cy = Px 54
    } else {
        $cy = Px 34
        foreach ($c in $cards) {
            $card = New-OwnerCard $c (Px 12) $cy $innerW
            $script:ownerZone.Controls.Add($card)
            $cy += $card.Height + (Px 8)
        }
        $cy += Px 6
    }
    $script:ownerZone.ResumeLayout()
    $newH = [Math]::Max((Px 40), $cy)
    if ($newH -ne $script:ownerZoneHeight) {
        $script:ownerZoneHeight = $newH
        Do-Layout
    }
}

# held column (bottom-left): paused lanes grouped, each with its own "▶ Resume ทั้งเลน" button (feature 3
# — Resume unpauses the WHOLE lane, matching rin.ps1 -Resume). Hidden lanes are dropped here too.
function Build-HeldColumn($paused, $heldRows) {
    $script:heldCol.SuspendLayout()
    @($script:heldCol.Controls) | ForEach-Object { $script:heldCol.Controls.Remove($_); $_.Dispose() }
    $visible = @($paused | Where-Object { -not (Test-LaneHidden $_) })
    $w = $script:heldCol.ClientSize.Width
    if ($w -lt (Px 80)) { $w = [int]($bottomPanel.ClientSize.Width / 2) - (Px 40) }
    if ($w -lt (Px 80)) { $w = Px 300 }
    $pad = Px 14 ; $y = $pad
    $hdr = New-Object System.Windows.Forms.Label
    $hdr.Font = $fLabel ; $hdr.ForeColor = $clrT2 ; $hdr.AutoSize = $true
    $hdr.Text = "แช่แข็ง ($($visible.Count))"
    $hdr.Location = New-Object System.Drawing.Point($pad, $y)
    $script:heldCol.Controls.Add($hdr) ; $y += Px 26
    if ($visible.Count -eq 0) {
        $q = New-Object System.Windows.Forms.Label
        $q.Font = $fSub ; $q.ForeColor = $clrT3 ; $q.AutoSize = $true
        $q.Text = 'ไม่มี lane พัก — ทุกอย่างไหลปกติ'
        $q.Location = New-Object System.Drawing.Point($pad, $y)
        $script:heldCol.Controls.Add($q)
    } else {
        foreach ($lane in $visible) {
            $rows = @($heldRows | Where-Object { $_.Lane -eq $lane })
            $gh = New-Object System.Windows.Forms.Label
            $gh.Font = $fLabel ; $gh.ForeColor = $clrGate ; $gh.AutoSize = $true
            $gh.Text = "$lane · $($rows.Count) ซองค้าง"
            $gh.Location = New-Object System.Drawing.Point($pad, ($y + (Px 4)))
            $script:heldCol.Controls.Add($gh)
            $btn = New-Btn '▶ Resume ทั้งเลน' 0 0 132 24 'accentghost' 'Top,Left'
            $btn.Font = $fSub ; $btn.ForeColor = $clrGate ; $btn.FlatAppearance.BorderColor = $clrGate
            $btn.SetBounds(($w - (Px 132) - $pad), $y, (Px 132), (Px 24))
            $laneCopy = $lane
            $btn.Add_Click({ Resume-Lane $laneCopy }.GetNewClosure())
            $script:heldCol.Controls.Add($btn)
            $y += Px 32
            foreach ($r in $rows) {
                $it = New-Object System.Windows.Forms.Label
                $it.Font = $fSub ; $it.ForeColor = $clrT3 ; $it.AutoSize = $false ; $it.AutoEllipsis = $true
                $it.Text = "$($r.To) ← $($r.From) · $($r.Subject)"
                $it.SetBounds(($pad + (Px 6)), $y, ($w - $pad - (Px 6) - $pad), (Px 16))
                $script:heldCol.Controls.Add($it)
                $y += Px 20
            }
            $y += Px 8
        }
    }
    $script:heldCol.ResumeLayout()
}

# Resume one whole lane (feature 3): confirm, then fire rin.ps1 -Resume <lane> DETACHED (never blocks).
function Resume-Lane([string]$lane) {
    if (-not $lane -or -not (Test-Path -LiteralPath (Join-Path $script:PausedDir $lane))) {
        $script:status.Text = "lane '$lane' ไม่ค้างแล้ว"
        return
    }
    $ans = [System.Windows.Forms.MessageBox]::Show(
        ("Resume lane '{0}'?`nRin จะ drain lane นี้ใน background (อาจใช้เวลาหลายนาทีถ้าปลุก agent).`nหน้าต่างนี้ยังใช้งานได้ตามปกติระหว่างที่มันทำงาน." -f $lane),
        'ยืนยัน Resume', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { $script:status.Text = 'ยกเลิก resume'; return }
    $ok = Start-Detached $script:RinScript @('-Resume', $lane)
    $script:status.Text = if ($ok) { ("กำลัง resume '{0}' ใน background — ดูผลที่บอร์ด (refresh ทุก 7 วิ)" -f $lane) } else { ("resume '{0}' ไม่สำเร็จ (launch error)" -f $lane) }
}

# queue table: processing/ (being delivered now) first, then inbox/ in LastWriteTime order = the exact
# order rin.ps1's Sync-Inbox walks them. A row whose lane is in _paused/ is HELD -> routed to the
# separate held column (Build-HeldColumn) instead of being interleaved into the flowing queue.
$script:queueSig = '<init>'
function Update-Queue {
    $paused = @(Get-PausedLanes)
    $proc = @(); $inbox = @()
    if (Test-Path -LiteralPath $script:ProcessingDir) {
        $proc = @(Get-ChildItem -LiteralPath $script:ProcessingDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    }
    if (Test-Path -LiteralPath $script:InboxDir) {
        $inbox = @(Get-ChildItem -LiteralPath $script:InboxDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    }
    # The mailbox summary is intentionally global and pre-filter: hiding a lane changes the work view,
    # not the physical number of envelopes waiting in Rin's mailbox.
    $script:mailSendingCount = $proc.Count
    $script:mailWaitingCount = $inbox.Count
    Update-MailboxSummary
    $sig = ((@($proc | ForEach-Object { 'P:' + $_.Name + $_.LastWriteTimeUtc.Ticks }) +
             @($inbox | ForEach-Object { 'I:' + $_.Name + $_.LastWriteTimeUtc.Ticks })) -join '|') + '||' + ($paused -join ',') + '||h:' + ($script:hiddenLanes -join ',')
    if ($sig -eq $script:queueSig) { return }   # nothing changed -> don't rebuild the grids
    $script:queueSig = $sig
    foreach ($p in $paused) { $script:knownLanes[$p] = $true }   # a lane can be paused with nothing waiting

    $rows = @()
    foreach ($f in $proc)  { $rows += [pscustomobject]@{ File = $f; Running = $true } }
    foreach ($f in $inbox) { $rows += [pscustomobject]@{ File = $f; Running = $false } }

    $tintRun  = C 0x11 0x21 0x18   # faint green wash on the row being delivered now
    $nextDone = $false
    $n = 0
    $heldRows = @()   # collected separately -> its own grid/zone, never mixed into the flowing queue

    $script:grid.SuspendLayout()
    $script:grid.Rows.Clear()
    foreach ($r in $rows) {
        $e = Read-Envelope $r.File.FullName
        $lane = if ($e.Project) { $e.Project } else { '—' }
        if ($lane -ne '—') { $script:knownLanes[$lane] = $true }
        $held = $e.Project -and ($paused -contains $e.Project)   # -contains is case-insensitive
        if ($held) {
            $heldRows += [pscustomobject]@{ Lane = $lane; To = $e.To; From = $e.From; Subject = $e.Subject }
            continue
        }
        if (Test-LaneHidden $lane) { continue }   # gear filter: hidden lanes leave the flow AND the count
        $n++
        $i = $script:grid.Rows.Add($n, $e.To, $e.From, $e.Subject, $lane, '')
        $row = $script:grid.Rows[$i]
        $row.Cells['subject'].ToolTipText = $e.Subject
        if ($r.Running) {
            $row.Cells['state'].Value = '● กำลังส่ง'
            $row.Cells['state'].Style.ForeColor = $clrAcc
            $row.DefaultCellStyle.BackColor = $tintRun
        } elseif ($e.To -eq 'Owner') {
            $row.Cells['state'].Value = '⛔ รอเจ้าของ'
            $row.Cells['state'].Style.ForeColor = $clrGate
        } elseif (-not $nextDone) {
            $row.Cells['state'].Value = '▶ ถัดไป'
            $row.Cells['state'].Style.ForeColor = $clrAcc
            $row.Cells['subject'].Style.ForeColor = $clrT1      # emphasise the one that runs next
            $nextDone = $true
        } else {
            $row.Cells['state'].Value = 'รอคิว'
            $row.Cells['state'].Style.ForeColor = $clrT2
        }
    }
    if ($n -eq 0) {
        [void]$script:grid.Rows.Add('', '—', '—', '(คิวไหลว่าง — ไม่มีจดหมายค้าง)', '—', '—')
        $script:grid.Rows[0].DefaultCellStyle.ForeColor = $clrT2
    }
    $script:grid.ResumeLayout()

    # held column: grouped by lane with a per-lane Resume button (feature 3), rebuilt from the paused
    # set + the held rows collected above (hidden lanes are dropped inside Build-HeldColumn).
    Build-HeldColumn $paused $heldRows
}

# fill the rail's pause picker with lanes that are KNOWN but NOT already paused (you can't hold a held
# lane). knownLanes is kept fresh by Update-Queue/Update-OwnerZone; preserve the user's selection across
# refreshes and disable the control when there's nothing to pause.
$script:pauseSig = '<init>'
function Update-PausePicker {
    $paused = @(Get-PausedLanes)
    $lanes = @($script:knownLanes.Keys | Where-Object { $paused -notcontains $_ } | Sort-Object)
    $sig = ($lanes -join '|')
    if ($sig -eq $script:pauseSig) { return }   # unchanged -> don't disturb the open dropdown/selection
    $script:pauseSig = $sig
    $sel = [string]$script:pauseCombo.SelectedItem
    $script:pauseCombo.Items.Clear()
    if ($lanes.Count -eq 0) {
        [void]$script:pauseCombo.Items.Add('(ไม่มีเลนให้หยุด)')
        $script:pauseCombo.SelectedIndex = 0
        $script:pauseCombo.Enabled = $false ; $script:btnPause.Enabled = $false
    } else {
        foreach ($l in $lanes) { [void]$script:pauseCombo.Items.Add($l) }
        if ($sel -and ($lanes -contains $sel)) { $script:pauseCombo.SelectedItem = $sel } else { $script:pauseCombo.SelectedIndex = 0 }
        $script:pauseCombo.Enabled = $true ; $script:btnPause.Enabled = $true
    }
}

# Owner-facing shift history: combine durable route records with transcript/current-mail evidence. This is
# intentionally a read model only — it never mutates mailbox state, and clearing done/ cannot erase routes.
$script:activitySig = '<init>'
$script:activityEventCount = 0
function Update-Activity([switch]$Force) {
    if (-not (Test-Path -LiteralPath $script:HandoffLog)) {
        if ($script:activitySig -eq '<missing>') { return }
        $script:activitySig = '<missing>'
        $script:activityEventCount = 0
        $script:updatingLogDates = $true
        $script:logDateCombo.Items.Clear()
        $script:updatingLogDates = $false
        $script:selectedLogDate = $null
        $script:activityGrid.Rows.Clear()
        [void]$script:activityGrid.Rows.Add('—', '—', '—', 'ยังไม่มีบันทึกการเดินซอง', '—', '—')
        return
    }

    $handoffInfo = Get-Item -LiteralPath $script:HandoffLog -ErrorAction SilentlyContinue
    $mailFiles = @(Get-ChildItem -LiteralPath $mailboxRoot -Filter '*.md' -File -Recurse -ErrorAction SilentlyContinue)
    $transcripts = @(Get-ChildItem -LiteralPath $script:LogDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{8}-\d{6}_' })
    $mailSig = @($mailFiles | ForEach-Object { $_.FullName + ':' + $_.LastWriteTimeUtc.Ticks }) -join '|'
    $txSig = @($transcripts | ForEach-Object { $_.Name + ':' + $_.Length + ':' + $_.LastWriteTimeUtc.Ticks }) -join '|'
    $sig = "$($handoffInfo.Length):$($handoffInfo.LastWriteTimeUtc.Ticks)||$mailSig||$txSig"
    if ($sig -eq $script:activitySig -and -not $Force) { return }
    $script:activitySig = $sig

    $events = @()
    foreach ($line in @(Get-Content -LiteralPath $script:HandoffLog -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if (-not $line.Trim()) { continue }
        try { $rec = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($rec.event -ne 'route') { continue }
        # Test harnesses use the live structured log too; a shift report must show team work, not fixtures.
        if ([string]$rec.from -eq 'Test' -or [string]$rec.subject -match '^TEST\b') { continue }
        try { $localTime = ([DateTimeOffset]::Parse([string]$rec.ts)).ToLocalTime().DateTime } catch { continue }
        $events += [pscustomobject]@{ Record = $rec; LocalTime = $localTime }
    }
    $events = @($events | Sort-Object LocalTime -Descending)
    $dateKeys = @($events | ForEach-Object { $_.LocalTime.ToString('yyyy-MM-dd') } | Select-Object -Unique)
    if (-not $script:selectedLogDate -or ($dateKeys -notcontains $script:selectedLogDate)) {
        $script:selectedLogDate = if ($dateKeys.Count -gt 0) { [string]$dateKeys[0] } else { $null }
    }
    $script:updatingLogDates = $true
    $script:logDateCombo.Items.Clear()
    foreach ($key in $dateKeys) {
        [void]$script:logDateCombo.Items.Add($key)
    }
    if ($script:selectedLogDate) {
        $script:logDateCombo.SelectedItem = $script:selectedLogDate
    }
    $script:updatingLogDates = $false
    $visibleEvents = @($events | Where-Object { $_.LocalTime.ToString('yyyy-MM-dd') -eq $script:selectedLogDate })
    $script:activityEventCount = $visibleEvents.Count

    $script:activityGrid.SuspendLayout()
    $script:activityGrid.Rows.Clear()
    foreach ($item in $visibleEvents) {
        $rec = $item.Record
        $envName = [string]$rec.envelope
        $envBase = [IO.Path]::GetFileNameWithoutExtension($envName)
        $agent = if ([string]$rec.to -eq 'Owner') { 'คุณTop' } else { [string]$rec.to }
        $project = if ($rec.project) { [string]$rec.project } else { '—' }
        $subject = if ($rec.subject) { [string]$rec.subject } else { '(ไม่มีหัวข้อ)' }
        $sender = if ($rec.from) { [string]$rec.from } else { '—' }

        $current = @($mailFiles | Where-Object {
            $_.Name -eq $envName -or $_.Name.EndsWith("_$envName", [StringComparison]::OrdinalIgnoreCase)
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        $needle = "_$([string]$rec.to)_$envBase"
        $transcript = @($transcripts | Where-Object {
            $_.Name.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)

        $result = '→ รับซองแล้ว'
        $resultColor = $clrT2
        if ($current.Count -gt 0) {
            $path = $current[0].FullName.ToLowerInvariant()
            if ($path -match '[\\/]processing[\\/]') { $result = '● กำลังทำ'; $resultColor = $clrAcc }
            elseif ($path -match '[\\/]inbox[\\/]') { $result = '○ รอส่ง'; $resultColor = $clrGate }
            elseif ($path -match '[\\/](blocked|_deadletter|_unverified)[\\/]') { $result = '⛔ ติดขัด'; $resultColor = $clrDanger }
            elseif ($path -match '[\\/]for-owner[\\/]') { $result = '⏸ รอคุณTop'; $resultColor = $clrGate }
            elseif ($path -match '[\\/]_vacation[\\/]') { $result = '— พักร้อน'; $resultColor = $clrT3 }
            elseif ($path -match '[\\/]done[\\/]') { $result = '✓ จบแล้ว'; $resultColor = $clrAcc }
        } elseif ($transcript.Count -gt 0) {
            $result = '✓ ตอบแล้ว'; $resultColor = $clrAcc
        }

        $timeText = $item.LocalTime.ToString('dd/MM HH:mm')
        $ri = $script:activityGrid.Rows.Add($timeText, $agent, $sender, $subject, $project, $result)
        $row = $script:activityGrid.Rows[$ri]
        $row.Cells['subject'].ToolTipText = $subject
        $row.Cells['state'].Style.ForeColor = $resultColor
        if ($transcript.Count -gt 0) {
            $row.Tag = $transcript[0].FullName
            $row.Cells['subject'].ToolTipText = "$subject`nดับเบิลคลิกเพื่อเปิดบทสนทนา"
        } elseif ($current.Count -gt 0) {
            $row.Tag = $current[0].FullName
            $row.Cells['subject'].ToolTipText = "$subject`nดับเบิลคลิกเพื่อเปิดซอง"
        }
    }
    $selectedDisplay = if ($script:selectedLogDate) { $script:selectedLogDate } else { 'วันที่เลือก' }
    if ($visibleEvents.Count -eq 0) {
        [void]$script:activityGrid.Rows.Add('—', '—', '—', "ไม่มีงานในวันที่ $selectedDisplay", '—', '—')
        $script:activityGrid.Rows[0].DefaultCellStyle.ForeColor = $clrT3
    }
    $script:activityGrid.ResumeLayout()
    if ($script:historyMode) { $script:qLabel.Text = "LOG · $selectedDisplay · $($visibleEvents.Count) รายการ — ใหม่สุดอยู่บน" }
}

function Update-OwnerMode {
    $mode = 'active'; $actor = 'Top'
    try {
        if (Test-Path -LiteralPath $script:OwnerModeState) {
            $s = Get-Content -Raw -Encoding UTF8 -LiteralPath $script:OwnerModeState | ConvertFrom-Json
            if ($s.owner_mode -eq 'delegated' -and $s.acting_owner) { $mode = 'delegated'; $actor = [string]$s.acting_owner }
        }
    } catch {}
    if ($mode -eq 'delegated') {
        $script:lblOwnerMode.Text = "🌙 Acting Owner: $actor"
        $script:lblOwnerMode.ForeColor = $clrGate
        $script:btnDelegateOwner.Enabled = $false
        $script:btnReturnOwner.Enabled = $true
    } else {
        $script:lblOwnerMode.Text = '☀ Owner: Top active'
        $script:lblOwnerMode.ForeColor = $clrAcc
        $script:btnDelegateOwner.Enabled = $true
        $script:btnReturnOwner.Enabled = $false
    }
}

# Start/Stop/Refresh fire DETACHED and return immediately. The 7s timer reflects the result (indicator
# flips, held column shrinks, board updates) - no blocking wait. Per-lane Resume lives in Resume-Lane,
# wired to each held-lane button in Build-HeldColumn (the old single combo+button was dropped).
$script:btnRefresh.Add_Click({
    Start-Capture
    Update-Queue
    Update-OwnerZone
    Update-Activity
    $script:status.Text = 'refresh… (บอร์ดจะอัปเดตในไม่กี่วินาที)'
})

$script:btnStart.Add_Click({
    $ok = Start-Detached $script:AutoScript @('on')
    $script:status.Text = if ($ok) { 'สั่งเปิด Rin poller แล้ว (background) — ตัวชี้วัดจะอัปเดตใน ~7 วิ' } else { 'เปิด poller ไม่สำเร็จ (launch error)' }
})

$script:btnDelegateOwner.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "เปิด Sara Acting Owner?`n`nเรื่อง owner-level จะปลุก Sara/Sol แทนการจอดรอคุณTop จนกว่าจะกด 'Top กลับมา'.`nสิ่งที่ติด human_required:true ยังจอดรอคุณTopเสมอ.",
        'ยืนยัน Acting Owner', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $ok = Start-Detached $script:OwnerModeScript @('-Action','sleep')
    $script:status.Text = if ($ok) { 'กำลังเปิด Sara Acting Owner…' } else { 'เปลี่ยน owner mode ไม่สำเร็จ' }
})

$script:btnReturnOwner.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "คืนอำนาจ active ให้คุณTop?`nซอง owner-level หลังจากนี้จะจอดรอคุณTopตามปกติ.",
        'ยืนยัน Top กลับมา', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $ok = Start-Detached $script:OwnerModeScript @('-Action','return')
    $script:status.Text = if ($ok) { 'กำลังคืน Owner ให้คุณTop…' } else { 'เปลี่ยน owner mode ไม่สำเร็จ' }
})

$script:btnStop.Add_Click({
    $ok = Start-Detached $script:AutoScript @('off')
    # Stop is GRACEFUL (rin-auto drops a stop-flag; the loop exits after the drain it is in — nothing is
    # killed). If the lock is held by a LIVE router the owner is told Rin is still finishing that job, so
    # the wait is expected rather than "it ignored me"; ⛔ is the kill for when it must stop NOW.
    $draining = $false
    try {
        if (Test-Path -LiteralPath $script:LockFile) {
            $l = Get-Content -Raw -LiteralPath $script:LockFile -ErrorAction Stop | ConvertFrom-Json
            if ($l.pid -and (Get-Process -Id ([int]$l.pid) -ErrorAction SilentlyContinue)) { $draining = $true }
        }
    } catch {}
    $script:status.Text = if (-not $ok) { 'หยุด poller ไม่สำเร็จ (launch error)' }
        elseif ($draining) { 'สั่งหยุดแล้ว — Rin จะทำงานที่ค้างอยู่จนจบก่อนแล้วค่อยหลับ (ไม่ฆ่า) · กด ⛔ ถ้าต้องหยุดเดี๋ยวนี้' }
        else { 'หยุด Rin poller แล้ว — ไม่มีงานเดินค้าง (idle จริง)' }
})

# Force-stop: poller off + kill the live rin.ps1 ROUTER (not rin-panel/-auto/-status) + clear the lock.
# The last-resort "make it truly stop" for when Stop left a drain running (or Rin hung holding the lock).
$script:btnForce.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show(
        ("Force-stop Rin ทั้งหมด?`n`n• ฆ่า poller loop ทันที (ไม่รองานที่ค้าง)`n• ฆ่า rin.ps1 ที่กำลัง drain/wake อยู่`n• เคลียร์ .rin.lock`n`n" +
         "⚠️ agent ที่กำลังถูกปลุกจะตายกลางคัน (งานรอบนั้นเสีย) — ปุ่ม ⏹ หยุดแบบสุภาพอยู่แล้ว ใช้ปุ่มนี้เฉพาะตอน Rin ค้าง/ต้องหยุดเดี๋ยวนี้. Rin จะ reclaim ซองที่ค้างเองในรอบถัดไป."),
        'ยืนยัน Force-stop', 'YesNo', 'Warning')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { $script:status.Text = 'ยกเลิก force-stop'; return }
    Start-Detached $script:AutoScript @('off','-Force')   # kill the loop (its cmdline is -EncodedCommand,
                                                          # so the rin.ps1 sweep below never matches it)
    $killed = 0
    try {
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and ($_.CommandLine -match '\\rin\.ps1') } |
            ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop; $killed++ } catch {} }
    } catch {}
    try { Remove-Item -LiteralPath $script:LockFile -Force -ErrorAction SilentlyContinue } catch {}
    $script:status.Text = "⛔ force-stop: poller off · ฆ่า router $killed ตัว · เคลียร์ lock แล้ว"
})

# hold ONE lane: confirm, then fire `rin.ps1 -Pause <lane>` detached. The held column + Resume button for
# it appear on the next 7s refresh. Resume is the inverse (per-lane button in the held zone below).
$script:btnPause.Add_Click({
    $lane = [string]$script:pauseCombo.SelectedItem
    if (-not $script:pauseCombo.Enabled -or -not $lane) { $script:status.Text = 'ไม่มีเลนให้หยุด'; return }
    $ans = [System.Windows.Forms.MessageBox]::Show(
        ("หยุดเลน '{0}'?`nRin จะพักการเดินสารของโปรเจคนี้ (เลนอื่นยังไหลปกติ).`nปลดล็อกด้วยปุ่ม Resume ในโซนแช่แข็งด้านล่าง." -f $lane),
        'ยืนยันหยุดเลน', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { $script:status.Text = 'ยกเลิกหยุดเลน'; return }
    $ok = Start-Detached $script:RinScript @('-Pause', $lane)
    $script:status.Text = if ($ok) { ("หยุดเลน '{0}' แล้ว — จะขึ้นในโซนแช่แข็งใน ~7 วิ" -f $lane) } else { ("หยุดเลน '{0}' ไม่สำเร็จ (launch error)" -f $lane) }
})

# refreshTimer starts a background capture every 7s; pollTimer (fast) harvests it + rescans queue/owner.
$script:refreshTimer = New-Object System.Windows.Forms.Timer
$script:refreshTimer.Interval = 7000
$script:refreshTimer.Add_Tick({ Start-Capture; Update-Activity })

$script:pollTimer = New-Object System.Windows.Forms.Timer
$script:pollTimer.Interval = 400
# try/catch is the deterministic guard: these scan mailbox folders Rin mutates live, so a tick can hit a
# file-race. Swallow+log so the tick degrades instead of throwing (PS event-handler exceptions don't always
# reach Application.ThreadException, so we guard here too — belt and suspenders).
$script:pollTimer.Add_Tick({
    try { Harvest-Capture; Update-Queue; Update-OwnerZone; Update-PausePicker; Update-OwnerMode }
    catch { try { Add-Content -LiteralPath $script:panelErrLog -Value ("[{0}] tick: {1}" -f (Get-Date -Format 'HH:mm:ss'), $_.ToString()) } catch {} }
})

# re-flow the three regions whenever the window is resized (guarded inside Do-Layout against minimize)
$form.Add_Resize({ Do-Layout })

$form.Add_Shown({ Load-Prefs; Do-Layout; Start-Capture; Update-Queue; Update-OwnerZone; Update-Activity; Update-PausePicker; Update-OwnerMode; $script:refreshTimer.Start(); $script:pollTimer.Start() })
$form.Add_FormClosing({
    try { $script:refreshTimer.Stop() } catch {}
    try { $script:pollTimer.Stop() } catch {}
})

[void]$form.ShowDialog()

# best-effort teardown (window already closed; detached action processes are unaffected)
try { if ($script:capPs) { $script:capPs.Dispose() } } catch {}
try { $script:rs.Close() } catch {}
