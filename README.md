# Rin Orchestrator

Rin is a deterministic PowerShell mailbox router for local agent workers. It reads envelope frontmatter, routes by `to:`, preserves `mission_id` and `project`, and supports leases, retries, reclaim, dead-letter parking, owner gates, provider profiles, and optional parallel wakes.

Rin is a local execution transport. Project truth, staff identity, and durable decisions belong outside the mailbox and runtime folders.

## Repository layout

```text
rin.ps1              drain the mailbox and wake workers
rin-auto.ps1         optional polling loop
rin-panel.ps1        Windows Forms control panel
rin-status.ps1       read-only queue/liveness board
rin-wake-runner.ps1  worker process and heartbeat wrapper
send.ps1             atomic envelope sender
owner-mode.ps1       owner/acting-owner state switch
config.json          local configuration template
launcher/Rin.cmd     portable GUI launcher
tests/               dry-run and reliability tests
```

Runtime state is intentionally ignored by Git: `mailbox/`, `logs/`, PID files, panel preferences, and generated test output. Do not commit live mail, transcripts, credentials, or machine-specific paths.

## Setup

1. Clone the repository on Windows with PowerShell 5.1 or PowerShell 7.
2. Edit `config.json`.
3. Set `base` to the workspace root that contains the configured `shared` folder and project paths. Leave it empty when all configured paths are absolute.
4. Add each project tag under `projects`, then add worker entries under `agents`. Set each worker `cwd`, `runtime`, and provider wake/profile.
5. Run the self-test:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\rin.ps1 -SelfTest
```

## Run

Drain once and sleep when the queue is empty:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\rin.ps1
```

Start the optional 30-second poller:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\rin-auto.ps1 on
powershell -NoProfile -ExecutionPolicy Bypass -File .\rin-auto.ps1 status
powershell -NoProfile -ExecutionPolicy Bypass -File .\rin-auto.ps1 off
```

Open the GUI with `launcher\Rin.cmd`. The launcher resolves the Rin directory relative to itself, so the repository can be moved or cloned elsewhere.

## Send an envelope

```powershell
.\send.ps1 -To Worker -From Owner -Project my-project `
  -Subject "Example task" -Body "Read the mission and report the result."
```

Envelope `project:` tags must exist in `config.json` to receive the configured project scope. Unknown tags remain safely isolated and are not allowed to widen access.

## Tests

The test harness uses dry-run configs and isolated scratch mailboxes. It does not wake a real worker:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
```

## Safety notes

- Keep `dry_run: true` while configuring a new deployment.
- Use project-scoped workers by default.
- Treat `scope: all` as an explicit cross-project write capability.
- Keep mailbox and logs local; they are operational state, not repository source.
