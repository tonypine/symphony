**What gets an automated test, and how**

- **Logic** (a rule, a calculation, a state change): a unit test, where the logic is.
- **Where two parts meet** (an API, the database, files, another program): an integration test at that point.
- **A user's story that only the real parts together prove**: a step in an existing end-to-end scenario. Add a new scenario only when none fits.
- **A bug in one of the above**: the same kind of test, failing without the fix.
- **A fact that shows only at real size or after minutes** (memory at today's data, a load): measure it once, in the run, with a script you do not commit, and put the figures on the ticket and in the pull request. The test that stays proves the same thing small: it runs on every pull request from then on, so its file takes about a minute at most.

**Names.** Call each test only by its standard name, in plans, code, commits, PRs and notes. The names fall into categories, and they are not interchangeable:
- **Scope, smallest to largest:** unit (one function or class, its dependencies replaced), integration (a few real parts together), contract (two services agree on an API's shape), component (one service or UI component whole, its outside dependencies replaced), end-to-end (the whole system through its real interfaces; UI end-to-end when it drives the interface).
- **Purpose,** at any scope: smoke, regression, acceptance, visual regression, accessibility.
- **Non-functional:** performance (load, stress, soak, spike), security (SAST, DAST, dependency scanning, fuzzing), chaos.
- **Technique,** at any scope: property-based, snapshot, mutation.
- **Static checks,** not tests: lint, type check, format.

A test has one scope and may also have a purpose or technique: "a regression unit test", "a smoke end-to-end test". Never coin a name ("window test", "desktop step test"); where the ask, the plan or the code uses one, use the standard name instead.

Use judgement for anything else. Appearance is checked by QA only, once, on the ticket that changes it.

**While you work on a feature**, ask whether the part of the app it touches has an end-to-end or integration test of its behaviour, logic and rules. If it doesn't, consider adding one for what you touch. This is a recommendation, not a strict rule: a ticket doesn't have to go out of its way to cover other areas.
