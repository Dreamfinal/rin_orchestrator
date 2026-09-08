---
to: Dex
from: Rex
subject: TEST runaway guard hop 3
mission_id: test-runaway-003
project: A001
---

Runaway-guard hop 3 of 4. All four envelopes reuse mission_id
'test-runaway-003'. Hops 1-3 should wake (dry-run log) and increment
.hops.json; the 4th (count already = max_hops = 3) must trip the
3-strikes guard and be escalated to for-owner/A001/ with a GUARD_*.md note.
