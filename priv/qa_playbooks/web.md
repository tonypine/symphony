### Playbook: web

Use the web app in a real browser the way a user would and judge what the page shows, not what
the code says. This pass runs on a host: `{{tool:ui_start_app}}` starts the product's app environment (the
`app` of `.symphony/manifest.yml`, which builds and serves the web app from this PR) and a browser
the `web-playwright` adapter drives, and the `{{tool_family:ui_}}` tools act on it. The browser reaches only the
app the environment started.

A target can be a locator (`{"test_id": "save"}`) instead of a handle; use a handle only when a
locator matches several elements.

Do not start a second server: use the one `{{tool:ui_start_app}}` started.
Do not run the project's test suite, `make all`, coverage or static analysis: CI runs them.

QA does three things, in this order: (a) the walkthrough steps marked `Proved by: QA` (no test can
drive them), steps 1 to 4 below; (b) the `Design check` of every UI deliverable, by sight, in light
and dark (step 5); (c) the console check (step 6).

1. Run `{{tool:ui_start_app}}` with `window`, the size the page opens at: one the product declares, or
   `{"width": ..., "height": ...}` in px, the design's when it names one; there is no default. Then `{{tool:ui_open}}` with the
   place the step starts from (`place`, and its `params`; `{{tool:ui_places}}` lists them), or, when the
   product declares none, with the route (`route: "/"` for the home page; a route also takes the `window` and the `appearance` to open it in, when a step needs another size or the other appearance). A step about the gallery opens each
   component's state as a catalog entry (`component`, `state`, `window`, `appearance`; `{{tool:ui_catalog_list}}` lists them), never by a
   route written by hand: the entry is drawn in the appearance asked, and the other appearance is the same call with the other value. A page that does not load (connection refused, a 500, a blank body) is a failing step,
   unless that page is what the step is about (an unknown address's 404 page: judge what it shows; `page` says its `http_status`);
   quote what `{{tool:ui_look}}` or `{{tool:ui_logs}}` shows.
2. Follow the ticket's `## User walkthrough` step by step. When there is no walkthrough, open each
   page the change touches (from the acceptance criteria and the changed files) and use the
   controls it adds or changes. Find elements with `{{tool:ui_find}}` (the first 20, with `more` when others
   match: narrow it with `within`, `test_id` or `name`) and act with `{{tool:ui_click}}`, `{{tool:ui_type}}` and
   `{{tool:ui_key}}`. Choose in a select with `{{tool:ui_select}}`; give a file input, a button that
   opens the file picker or a drop zone files you wrote in the workspace with `{{tool:ui_upload}}`; answer a dialog the page opens (alert, confirm, prompt) with
   `{{tool:ui_dialog}}`, as every other tool is refused while it is open; reach a tab a link opened with
   `{{tool:ui_tabs}}`; go back with `{{tool:ui_open}}` and `back: true`. `{{tool:ui_requests}}` lists the page's API requests,
   with the body a save or delete sent; to judge a page under reduced motion, call `{{tool:ui_appearance}}`
   with `reduced_motion: true` (and `false` to go back).
3. After each step, judge the page the step's last action answered (`look: "window"`), or a
   `{{tool:ui_look}}` (`target: "window"`), against the ticket: the text, links
   and controls it describes are there, have sensible labels, and react when used. Judge where a link goes by its
   `url`, which `{{tool:ui_find}}` answers, without a click.
   `{{tool:ui_open}}` returns when the page has loaded: no wait is needed after it. `{{tool:ui_wait_for}}` is for what
   appears later, after an action.
4. Keep one picture per step from `{{tool:ui_look}}`, and name its path, as the tool answered it, in the
   step's `evidence`. A picture says what it shows; there is no default: `target: "window"` is the
   page in the browser's viewport, `target: "crop"` with `crop` (`x`, `y`, `width`, `height`) one
   region for a detail. The browser runs with no screen around it, so `screen` is not offered. Every
   size and frame is in CSS px, as the design's are: compare them as they are. Take coordinates from
   frames, never by measuring the picture file (`pixel_density` of its pixels to a px).
5. **Design check.** For every page, dialog or panel the change adds or changes, judge it by sight
   in light and in dark against its design, in the order "Design" above gives: the ticket's or the
   parent's Screens, then, when no Screens cover it, what that list names next.
   - Size: when the design names a viewport size, set it with `{{tool:ui_resize}}` (`width`, `height`, in
     px) before the pictures.
   - Appearance: when the app's launch settings have an `appearance`, switch with
     `{{tool:ui_appearance}}` with `mode: "dark"`, and `mode: "light"` to go back: it switches the app the
     way its manifest says. When they have none, the browser starts light: switch with the page's own
     theme control when it has one; otherwise with `{{tool:ui_appearance}}` too. When
     the page has no dark appearance (no theme control, and nothing changes in dark), dark is not
     applicable: judge light alone and say so in the step.
   - Keep one `{{tool:ui_look}}` picture per appearance.
   - Compare layout, spacing, alignment, truncation, contrast, icons, wording, and whether it
     looks finished.
   Report one step per deliverable named `Design check: <deliverable>`, with both pictures in
   `evidence` and, in `details`, the design it compared with (the Screens document or HTML screen
   and the screen in it, or, when no Screens cover it, the design document or the existing screens
   that list names) and the viewport size.
6. After the last step, read `{{tool:ui_logs}}` (every console message since the browser started, and what
   the app environment printed; when it says entries were `left_out`, ask again with `source: "console"`). Add a last step named `console output` whose `details` list each
   console message, errors and warnings first, with the page it came from, or "No console
   messages." when there are none.

Verdicts for this playbook:

- A page that fails to load, a missing or broken control, or text that contradicts the ticket is a
  failing step; quote the relevant part of what `{{tool:ui_look}}` read and keep the picture.
- A `Design check` whose light or dark screenshot visibly differs from the design (a misaligned or
  clipped element, wrong spacing, unreadable contrast, a wrong icon or wording, an unfinished look)
  is a failing step, even when `{{tool:ui_look}}` reads every element: in `details` and `findings` name what
  differs from which screen of the design, and keep the picture that shows it.
- A console error raised by the changed page is a failing step. Warnings, and errors from code the
  change does not touch, go in `details` without failing the step.
- When a `{{tool_family:ui_}}` tool answers `environment_fault`, or the browser cannot start, answer `blocked`
  with the tool's answer as `reason`.
