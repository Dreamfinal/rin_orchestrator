# owner-mode.ps1 - durable Owner <-> Sara Acting Owner switch for Rin.
param(
    [ValidateSet('status','sleep','delegated','return','active')][string]$Action = 'status',
    [string]$StatePath = ''
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
if ([string]::IsNullOrWhiteSpace($StatePath)) { $StatePath = Join-Path $PSScriptRoot 'shared\owner-mode.json' }

function Read-State {
    if (Test-Path -LiteralPath $StatePath) {
        try { return (Get-Content -Raw -Encoding UTF8 -LiteralPath $StatePath | ConvertFrom-Json) } catch {}
    }
    return [pscustomobject]@{ owner_mode='active'; acting_owner=$null; manager='Rey'; started_by='Top'; updated_at=$null }
}
function Write-State([string]$mode) {
    $state = [ordered]@{
        owner_mode = $mode
        acting_owner = $(if ($mode -eq 'delegated') { 'Sara' } else { $null })
        manager = 'Rey'
        started_by = 'Top'
        updated_at = (Get-Date).ToString('o')
        note = $(if ($mode -eq 'delegated') {
            'Top is away/asleep. Sara is Acting Owner; Owner-bound decisions route to Sara unless human_required:true.'
        } else {
            'Top is active Owner. Owner-bound decisions wait for Top.'
        })
    }
    $json = $state | ConvertTo-Json -Depth 4
    $dir = Split-Path -Parent $StatePath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = Join-Path $dir ('.owner-mode.' + [guid]::NewGuid().ToString('N') + '.tmp')
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
    return [pscustomobject]$state
}

switch ($Action) {
    { $_ -in @('sleep','delegated') } { $s = Write-State 'delegated'; break }
    { $_ -in @('return','active') }   { $s = Write-State 'active'; break }
    default                           { $s = Read-State }
}
$actor = if ($s.acting_owner) { $s.acting_owner } else { 'Top' }
Write-Host "owner_mode: $($s.owner_mode)  acting_owner: $actor  manager: $($s.manager)  updated_at: $($s.updated_at)"
