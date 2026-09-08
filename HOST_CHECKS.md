# Host-side verification boundary

Codex agents run with `--sandbox workspace-write`. That scope is correct for source edits, but
the sandbox may deny Node child-process creation. Vite/esbuild/Vitest then report `spawn EPERM`
before the project code is exercised.

Rin treats that signature as an environment block, not a code failure:

- the envelope is parked under `mailbox/blocked/environment/`;
- an owner note is written under `mailbox/for-owner/<project>/`;
- the mission is not bounced and its hop counter is not incremented.

Run the same checks from a normal host PowerShell session (outside a Codex worker), then re-send
the original handoff with the same `mission_id`. Pure file/type checks can still run in the normal
Rin gate; only commands that need child processes require the host boundary.
