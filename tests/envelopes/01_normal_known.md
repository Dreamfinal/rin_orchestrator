---
to: Dex
from: Rex
subject: TEST normal route to a known agent
mission_id: test-normal-001
project: A001
---

This is a baseline envelope addressed to a KNOWN agent (Dex) with a known
project tag (A001). Expected: under dry_run, Rin logs the wake command and
archives this to done/A001/. The .hops.json should record one hop for
mission 'test-normal-001'.
