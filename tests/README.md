# rin.ps1 test harness

A self-contained, READ-ONLY harness for `rin.ps1` (the deterministic, LLM-free mail router).
Nothing here touches the live `config.json`, the live `mailbox/`, or `rin.ps1` itself. It runs
the router against a **scratch mailbox** with a **dry_run** config, so no real agent is ever woken.

## How to run

From the `Rin\` directory (or anywhere):

```powershell
powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1
```

The runner is fully **re-runnable**: every run wipes and recreates `tests\_scratch_mailbox\`,
re-seeds the inbox, runs the router, then prints the result. Re-run it after each change to
`rin.ps1` to confirm nothing broke.

## What's here

| File | Purpose |
|---|---|
| `config.test.json` | Copy of live config with `dry_run:true` + `mailbox` pointed at the scratch mailbox (absolute path). Keeps `agents`, `projects`, `base`, `shared`, `max_hops` so routing/scope still resolve. |
| `_scratch_mailbox\` | Disposable mailbox root (wiped each run; `rin.ps1` auto-creates the subfolders). |
| `envelopes\*.md` | Baseline test envelopes (the source set, copied into the inbox each run). |
| `run-tests.ps1` | The runner: reset -> seed -> run -> dump state + sidecars. |

## What each test checks

The runner seeds 6 envelopes (mtime-stamped ascending so `rin.ps1`'s `Sort-Object LastWriteTime`
processes them in filename order):

1. **`01_normal_known.md`** — normal route to a KNOWN agent (`to: Dex`, `project: A001`).
   Checks: dry-run logs the wake command, `.hops.json` records 1 hop, file lands in `done\A001\`.
2. **`02_unknown_recipient.md`** — `to: Ghost` (not in the registry).
   Checks: router logs `UNKNOWN recipient` and moves the file to `blocked\`. No hop recorded.
3. **`03_runaway_hop1..4.md`** — 4 envelopes reusing one `mission_id: test-runaway-003` (`to: Dex`).
   Checks the **3-strikes runaway guard**: hops 1-3 wake (dry-run) and increment `.hops.json`;
   the 4th (count already = `max_hops` = 3) is escalated to `for-owner\A001\` with a `GUARD_*.md`
   note, and the `A001` lane is paused (`_paused\A001` flag written).

## Expected baseline outcome (current rin.ps1)

```
[blocked]           1 file  : 02_unknown_recipient.md
[done\A001]         4 files : 01_normal_known + runaway hop1,2,3 (timestamp-prefixed)
[for-owner\A001]    2 files : 03_runaway_hop4.md + GUARD_03_runaway_hop4.md
[_paused]           1 file  : A001  (lane held by the guard)
[inbox/processing]  0 files : fully drained
.hops.json          { "test-normal-001": 1, "test-runaway-003": 3 }
```

Router log ends with: `RUNAWAY GUARD: mission 'test-runaway-003' hit 3/3 wakes -> for-owner` and
`Rin idle - drained all runnable mail, sleeping`.

## Section 5 — sidecar dump (for new features)

Step 5 dumps the **full contents of every non-folder file** in the mailbox root plus the
`*.json/*.jsonl/*.ndjson` files in `Rin\logs\`. Today that's just `.hops.json`. When new features
land (idempotency ledger `.seen.jsonl`, leases `.leases.json`, dead-letter `_deadletter\`,
`delivery_count`, NDJSON handoff log `logs\handoffs.ndjson`), their sidecar files will appear here
automatically — eyeball this section to confirm the new files show up with the right content.
(`_deadletter\` is a folder, so it shows in the Step 4 folder tree.)

> Note: `.rin.lock` is created at start and released on normal exit, so it normally won't appear in
> the dump. `rin.log` accumulates in `Rin\logs\` across runs (the harness doesn't clear it).
