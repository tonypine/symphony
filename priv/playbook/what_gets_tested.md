**What gets an automated test, and how**

- **Logic** (a rule, a calculation, a state change): a unit test, where the logic is.
- **Where two parts meet** (an API, the database, files, another program): an integration test at that point.
- **A user's story that only the real parts together prove**: a step in an existing end-to-end scenario. Add a new scenario only when none fits.
- **A bug in one of the above**: the same kind of test, failing without the fix.

**Names.** Call each test only by its standard name, in plans, code, commits, PRs and notes: unit, integration, contract, component, end-to-end (UI end-to-end when it drives the interface), smoke, regression, acceptance, visual regression, accessibility, load, stress, soak, spike, SAST, DAST, dependency scanning, fuzzing, chaos, property-based, snapshot, mutation. Lint, type check and format are static checks, not tests. Never coin a name ("window test", "desktop step test"); where the ask, the plan or the code uses one, use the standard name instead.

Use judgement for anything else. Appearance is checked by QA only, once, on the ticket that changes it.

**While you work on a feature**, ask whether the part of the app it touches has an end-to-end or integration test of its behaviour, logic and rules. If it doesn't, consider adding one for what you touch. This is a recommendation, not a strict rule: a ticket doesn't have to go out of its way to cover other areas.
