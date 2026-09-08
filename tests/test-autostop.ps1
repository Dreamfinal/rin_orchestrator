# test-autostop.ps1 - graceful vs forced stop of the rin-auto poller loop (Top 2026-07-24).
# Runs the REAL rin-auto.ps1 in a temp dir next to a STUB rin.ps1 (4s "drain"), so nothing touches the
# live mailbox: $rin resolves to $PSScriptRoot\rin.ps1, whatever folder the script is copied into.
#   plain off  -> must NOT kill: the in-flight drain finishes ("drain-done" logged), then the loop exits
#   off -Force -> must kill mid-drain (no "drain-done"), files cleaned up
$ErrorActionPreference = 'Stop'
$fails = 0
function Check($label, $cond) {
    if ($cond) { Write-Host "  ok   $label" } else { Write-Host "  FAIL $label" -ForegroundColor Red; $script:fails++ }
}
function Wait-Exit($procId, $seconds) {   # $true if the loop process is gone within the window
    for ($i = 0; $i -lt ($seconds * 4); $i++) {
        if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

$tmp = Join-Path $env:TEMP ("rin-autostop-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
$log = Join-Path $tmp 'drain.log'
try {
    Copy-Item (Join-Path $PSScriptRoot '..\rin-auto.ps1') (Join-Path $tmp 'rin-auto.ps1')
    Set-Content -LiteralPath (Join-Path $tmp 'rin.ps1') -Encoding UTF8 -Value @"
Start-Sleep -Seconds 4
Add-Content -LiteralPath '$log' -Value 'drain-done'
"@
    $auto = Join-Path $tmp 'rin-auto.ps1'
    $pidF = Join-Path $tmp 'rin-auto.pid'

    Write-Host "graceful stop:"
    & $auto on -Seconds 2 | Out-Null
    Start-Sleep -Seconds 1                                   # now mid-"drain"
    $loopPid = [int](Get-Content -Raw $pidF).Trim()
    & $auto off | Out-Null
    Start-Sleep -Milliseconds 500
    Check "loop survives the stop request (no kill)" (Get-Process -Id $loopPid -ErrorAction SilentlyContinue)
    Check "loop exits on its own within 15s"         (Wait-Exit $loopPid 15)
    Check "the running job finished (not cut)"       ((Test-Path $log) -and (Get-Content $log) -contains 'drain-done')
    Check "pid + stop files cleaned up"              (-not (Test-Path $pidF) -and -not (Test-Path (Join-Path $tmp 'rin-auto.stop')))

    Write-Host "forced stop:"
    Remove-Item $log -Force -ErrorAction SilentlyContinue
    & $auto on -Seconds 2 | Out-Null
    Start-Sleep -Seconds 1
    $loopPid = [int](Get-Content -Raw $pidF).Trim()
    & $auto off -Force | Out-Null
    Check "loop is dead within 3s"        (Wait-Exit $loopPid 3)
    Check "the in-flight job was cut"     (-not (Test-Path $log))
    Check "pid + stop files cleaned up"   (-not (Test-Path $pidF) -and -not (Test-Path (Join-Path $tmp 'rin-auto.stop')))
} finally {
    Get-Content -Raw -LiteralPath (Join-Path $tmp 'rin-auto.pid') -ErrorAction SilentlyContinue |
        ForEach-Object { Stop-Process -Id ([int]$_.Trim()) -Force -ErrorAction SilentlyContinue }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Host $(if ($fails) { "FAILED ($fails)" } else { 'all good' })
exit $fails
