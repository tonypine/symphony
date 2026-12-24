## Checks

{% if run.step_runner %}- Before you end the code step, run `{{ "run_checks" | tool_name }}` once. Commit the files it
  formatted. Fix the findings it returns. You may run it again to confirm, at
  most 3 times per round.
- Never run the formatter, the linter or the compiler's checks through the
  shell, whatever the repo's own notes (such as `AGENTS.md`) say.
- The step list still runs the build and these checks after the step ends,
  then the tests, the types and the rest.
{%- else %}- Before you push, run `{{ "run_checks" | tool_name }}`. Commit the files it formatted and fix the
  findings it returns. It runs at most 3 times in the run.
{%- endif %}
- To check the repository manifest or read its format, call `{{ "manifest_check" | tool_name }}`.
- To add or change a test runner, a runtime or a service of the manifest, call
  `{{ "manifest_write_entry" | tool_name }}` with its fields: Symphony checks the entry and writes the YAML. Commit
  `.symphony/manifest.yml` with your change. You may also edit the file by hand.
