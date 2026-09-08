# rin-auto.ps1 - on/off switch for the Rin auto-poller (Top 2026-06-20). ASCII-only (PS5.1).
#   rin-auto.ps1 on        # start: background loop runs rin.ps1 every N seconds (drain-then-sleep)
#   rin-auto.ps1 off       # GRACEFUL stop: let the current drain finish, then the loop exits (no kill)
#   rin-auto.ps1 off -Force # KILL now: stops the loop process mid-wake (orphans the woken agent)
#   rin-auto.ps1 status    # ON/OFF + PID
#   rin-auto.ps1 on -Seconds 60   # custom interval
#
# The single-router lock in rin.ps1 prevents the loop from overlapping a manual run; reclaim
# self-heals an orphan if the loop is killed mid-wake. on/off state tracked via a PID file.
#
# Graceful stop (Top 2026-07-24): `& rin.ps1` runs IN the loop process, and rin.ps1 wakes the agent
# in-process too, so Stop-Process on the loop killed the live agent mid-thought. Plain `off` now drops
# a stop-flag file that the loop checks between drains (and every 1s while sleeping) and exits on its
# own - "Rin stops walking, waits for the running job, then sleeps". -Force keeps the old kill.
# ponytail: a controlled perpetual loop - the "no perpetual watcher" design is for the UNsupervised
#   case; here the owner chose an explicit on/off switch, so off-switch + PID file + lock keep it tame.
#   Ceilings: does NOT survive reboot (by design - turn it on when you sit down); graceful off waits as
#   long as the current wake takes (no timeout - use -Force if it hangs). Drains ALL non-paused lanes.
param(
    [ValidateSet('on','off','status')][string]$Action = 'status',
    [int]$Seconds = 30,
    [switch]$Visible,  # on -Visible: keep a real terminal window open so the owner can watch Rin work
    [switch]$Force     # off -Force: kill the loop process now instead of waiting for the drain to end
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$here     = $PSScriptRoot
$pidFile  = Join-Path $here 'rin-auto.pid'
$stopFile = Join-Path $here 'rin-auto.stop'   # graceful-stop flag; the loop deletes it as it exits
$rin      = Join-Path $here 'rin.ps1'

# return the live loop PID from the pid file, or $null if absent / process is dead
function Get-RunningPid {
    if (-not [System.IO.File]::Exists($pidFile)) { return $null }
    $raw = ([System.IO.File]::ReadAllText($pidFile)).Trim()
    # ponytail: verify it's actually OUR powershell, not a recycled PID Windows reassigned to
    #   some system process (e.g. RuntimeBroker) -> stale-file false positive made 'on' a no-op.
    $proc = if ($raw) { Get-Process -Id ([int]$raw) -ErrorAction SilentlyContinue } else { $null }
    if ($proc -and $proc.ProcessName -in @('powershell','pwsh')) { return [int]$raw }
    return $null
}

switch ($Action) {
    'on' {
        $existing = Get-RunningPid
        # a pending graceful stop is cancelled by turning it back on: drop the flag, keep the live loop
        $pending = [System.IO.File]::Exists($stopFile)
        if ($pending) { try { [System.IO.File]::Delete($stopFile) } catch {} }
        if ($existing) {
            $note = if ($pending) { ' - cancelled the pending stop' } else { '' }
            Write-Host "rin-auto already ON (PID $existing, every ${Seconds}s)$note"; return
        }
        # robust arg passing: base64 -EncodedCommand avoids quoting the loop's spaces/braces/quotes
        $ttl   = if ($Visible) { "`$Host.UI.RawUI.WindowTitle = 'Rin status board - close window to stop'; " } else { '' }
        # visible window = clean status board after each drain (rin-status clears the raw drain noise);
        # hidden window just drains silently.
        $status = Join-Path $here 'rin-status.ps1'
        # graceful stop: test the flag between drains AND once a second while napping, so `off` never has
        # to kill a live wake. On exit the loop clears its own stop/pid files (explicit `exit` because
        # Start-Process below passes -NoExit).
        $nap    = "for(`$i=0;`$i -lt $Seconds;`$i++){ if([System.IO.File]::Exists('$stopFile')){break}; Start-Sleep -Seconds 1 }"
        $work   = if ($Visible) { "& '$rin'; & '$status';" } else { "& '$rin';" }
        $body   = "while(-not [System.IO.File]::Exists('$stopFile')){ $work $nap }; " +
                  "Remove-Item -LiteralPath '$stopFile','$pidFile' -Force -ErrorAction SilentlyContinue; exit"
        $loop  = "$ttl $body"
        $enc   = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($loop))
        $style = if ($Visible) { 'Normal' } else { 'Hidden' }
        $proc  = Start-Process powershell -PassThru -WindowStyle $style -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-EncodedCommand',$enc)
        [System.IO.File]::WriteAllText($pidFile, [string]$proc.Id)
        $where = if ($Visible) { ' in a visible terminal (leave it open)' } else { '' }
        Write-Host "rin-auto STARTED (PID $($proc.Id), drains every ${Seconds}s)$where. Stop: rin-auto.ps1 off"
    }
    'off' {
        $existing = Get-RunningPid
        # -Force (or a dead/absent loop) is the only path that touches the files here: on a graceful stop
        # the LOOP owns the cleanup, so deleting them now would let a second 'on' start a rival loop.
        if (-not $existing -or $Force) {
            if ($existing) { Stop-Process -Id $existing -Force }
            foreach ($f in @($stopFile, $pidFile)) { if ([System.IO.File]::Exists($f)) { try { [System.IO.File]::Delete($f) } catch {} } }
            Write-Host $(if ($existing) { "rin-auto KILLED (was PID $existing) - any wake in flight was cut; Rin reclaims that envelope next run" }
                         else           { "rin-auto was not running" })
            return
        }
        [System.IO.File]::WriteAllText($stopFile, (Get-Date).ToString('o'))
        Write-Host "rin-auto STOPPING (PID $existing) - finishes the job it is running, then sleeps. Kill now: rin-auto.ps1 off -Force"
    }
    'status' {
        $existing = Get-RunningPid
        $stopping = [System.IO.File]::Exists($stopFile)
        Write-Host $(if ($existing -and $stopping) { "rin-auto: STOPPING (PID $existing, waiting for the current job to finish)" }
                     elseif ($existing)            { "rin-auto: ON (PID $existing)" }
                     else                          { "rin-auto: OFF" })
    }
}
