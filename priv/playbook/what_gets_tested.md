**What gets an automated test, and how**

- **Logic** (a rule, a calculation, a state change): a unit test, where the logic is.
- **Where two parts meet** (an API, the database, files, another program): an integration test at that point.
- **A user's story that only the real parts together prove**: a step in an existing end-to-end scenario. Add a new scenario only when none fits.
- **A bug in one of the above**: the same kind of test, failing without the fix.

Nothing else gets one. Appearance is checked by QA only, once, on the ticket that changes it.
