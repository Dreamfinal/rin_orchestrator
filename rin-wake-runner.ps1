# rin-wake-runner.ps1 - one durable asynchronous wake owned by Rin.
# The router starts this helper and returns to the mailbox. This process owns only its
# per-run JSON + transcript files; the single router remains the only process that moves
# envelopes or writes shared ledgers.
param(
    [Parameter(Mandatory=$true)][string]$RunFile
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

function Read-Run {
    Get-Content -Raw -Encoding UTF8 -LiteralPath $RunFile | ConvertFrom-Json
}

function Write-Run($run) {
    $tmp = "$RunFile.$PID.tmp"
    $json = $run | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $RunFile -Force
}

function Set-Field($obj, [string]$name, $value) {
    if ($obj.PSObject.Properties[$name]) { $obj.$name = $value }
    else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}

$run = Read-Run
Set-Field $run 'state' 'running'
Set-Field $run 'runner_pid' $PID
Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
Write-Run $run

$maxTries = if ($run.max_tries) { [int]$run.max_tries } else { 2 }
$ok = $false
$lastExit = 1
$lastError = $null

try {
    for ($try = 1; $try -le $maxTries; $try++) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $suffix = if ($try -gt 1) { "_retry$try" } else { '' }
        $stdout = Join-Path ([string]$run.log_dir) "${stamp}_$($run.agent)_$($run.envelope_base)${suffix}.stdout.log"
        $stderr = Join-Path ([string]$run.log_dir) "${stamp}_$($run.agent)_$($run.envelope_base)${suffix}.stderr.log"
        $transcript = Join-Path ([string]$run.log_dir) "${stamp}_$($run.agent)_$($run.envelope_base)${suffix}.log"

        Set-Field $run 'try' $try
        Set-Field $run 'transcript' $transcript
        Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
        Write-Run $run

        $args = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $($run.command_b64)"
        $child = Start-Process powershell -PassThru -WindowStyle Hidden -WorkingDirectory ([string]$run.cwd) `
            -ArgumentList $args -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        Set-Field $run 'command_pid' $child.Id
        Write-Run $run

        while (-not $child.WaitForExit(5000)) {
            Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
            Write-Run $run
        }
        $child.Refresh()
        $lastExit = [int]$child.ExitCode

        $parts = @()
        if (Test-Path -LiteralPath $stdout) { $parts += Get-Content -LiteralPath $stdout -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $stderr) { $parts += Get-Content -LiteralPath $stderr -ErrorAction SilentlyContinue }
        if ($parts.Count -gt 0) { Set-Content -LiteralPath $transcript -Value $parts -Encoding UTF8 }
        foreach ($tmp in @($stdout,$stderr)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }

        if ($lastExit -eq 0) { $ok = $true; break }
        if ($try -lt $maxTries) {
            $base = 5 * $try
            $backoff = $base + (Get-Random -Minimum 0 -Maximum ([math]::Max(1,$base)))
            Set-Field $run 'retry_at' (Get-Date).AddSeconds($backoff).ToUniversalTime().ToString('o')
            Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
            Write-Run $run
            for ($i=0; $i -lt $backoff; $i++) {
                Start-Sleep -Seconds 1
                if (($i % 5) -eq 4) {
                    Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
                    Write-Run $run
                }
            }
        }
    }
} catch {
    $lastError = $_.ToString()
    $lastExit = 1
} finally {
    Set-Field $run 'state' 'finished'
    Set-Field $run 'ok' $ok
    Set-Field $run 'exit_code' $lastExit
    Set-Field $run 'error' $lastError
    Set-Field $run 'finished_at' (Get-Date).ToUniversalTime().ToString('o')
    Set-Field $run 'heartbeat_at' (Get-Date).ToUniversalTime().ToString('o')
    Set-Field $run 'command_pid' $null
    Write-Run $run
}

exit $(if ($ok) { 0 } else { 1 })
