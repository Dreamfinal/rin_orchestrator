---
to: Ghost
from: Rex
subject: TEST unknown recipient
mission_id: test-unknown-002
project: A001
---

This envelope is addressed to 'Ghost', who is NOT in the agents registry.
Expected: Rin logs "UNKNOWN recipient 'Ghost' -> blocked/" and moves this
file into blocked/ (no per-project subfolder, no hop recorded).
