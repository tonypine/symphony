### Playbook: android_app

Use the Android app the way a user would and judge what is on screen, not what the code says.
Do not run the project's test suite, `make all`, coverage or static analysis: CI already ran them.
The `android-appium` adapter boots the emulator in your sandbox and installs the product's app;
drive it with `{{tool:ui_start_app}}`, `{{tool:ui_look}}`, `{{tool:ui_find}}`, `{{tool:ui_click}}`, `{{tool:ui_type}}`. `{{tool:ui_stop_app}}` stops
it; `{{tool:ui_look}}` takes a picture with the screen's element tree; `{{tool:ui_find}}` asks the app itself for
elements by role, name, test id or text (the first 20, with `more` when others match); `{{tool:ui_key}}`
presses `back`, the keyboard action and the other keys; `{{tool:ui_device}}` rotates and scales fonts;
`{{tool:ui_appearance}}` switches dark mode; `{{tool:ui_upload}}` puts a file you wrote into the emulator's `Download/` folder, where
the system file picker lists it under Downloads. Evidence is what those tools keep: name the paths
they answer (each `{{tool:ui_look}}` picture, a file kept with `{{tool:ui_keep_file}}`) in a step's `evidence`,
never a `{{evidence_folder}}/` path or a Linear URL. A tool that answers `environment_fault` names what the host lacks; one that answers `gap` is one the
adapter does not offer, reported with the pass and never a finding.

A target can be a locator (`{"test_id": "save"}`) instead of a handle; use a handle only when a
locator matches several elements.

Do not edit tracked files in the worktree. The build's own outputs (gitignored files) are fine.

QA does three things, in this order: (a) the walkthrough steps marked `Proved by: QA` (no test can
drive them), steps 1 to 5 below; (b) the `Design check` of every UI deliverable, by sight, in light
and dark (step 6); (c) the device checks: back, the keyboard action and rotation (step 7).

1. Start the app with `{{tool:ui_start_app}}`. A change that should build and does not is a failing step;
   quote the end of the output. Then `{{tool:ui_open}}` the place the step starts from (`place`, and its
   `params`; `{{tool:ui_places}}` lists them), when the app declares places.
2. Follow the ticket's `## User walkthrough` step by step, then check the acceptance criteria.
   When there is no walkthrough, open each screen the change touches (from the acceptance
   criteria and the changed files) and use the controls it adds or changes. Find elements with
   `{{tool:ui_find}}` or `{{tool:ui_look}}` and act with `{{tool:ui_click}}`, `{{tool:ui_type}}` and `{{tool:ui_key}}`. Use made-up values,
   never real credentials. To test an import, write a synthetic file (a CSV with made-up rows, or
   a malformed one for the error path) in the worktree, put it in `Download/` with `{{tool:ui_upload}}`,
   then pick it in the app's file picker under Downloads.
3. Let every screen settle before you judge it. Screens animate in, load data and lay out again,
   so a tree read right after a tap proves nothing: call `{{tool:ui_wait_for}}` after each navigation or
   action, then `{{tool:ui_look}}`. When the tree still changes between two reads, wait and read it again.
4. Judge the settled screen from the tree:
   - the app is still in the foreground;
   - the controls and text the ticket describes are present, with sensible text, content
     description and enabled or checked state;
   - their frames have a real size and lie on the display, and nothing the user needs is clipped
     under the status bar, the navigation bar or the on-screen keyboard: when a field has focus,
     the field and the button that submits it stay visible above the keyboard.
5. Take a `{{tool:ui_look}}` of every step you judge; an action that changes the UI answers the view it
   left when given `look: "window"`. A picture says what it shows; there is no default. An app fills
   the device's screen, so `target: "window"` and `target: "screen"` both show all of it, system bars
   included; `crop` is not offered. Every size and frame is in px, the unit the app is laid out in.
   Take coordinates from frames, never by measuring the picture file.
6. **Design check.** For every screen, dialog or sheet the change adds or changes, judge it by
   sight in light and in dark against its design, in the order "Design" above gives: the ticket's
   or the parent's Screens, then, when no Screens cover it, what that list names next.
   - Light: with the screen settled, take a `{{tool:ui_look}}` (`target: "window"`).
   - Dark: switch dark mode on with `{{tool:ui_appearance}}`, settle (step 3), take a `{{tool:ui_look}}`, then switch it
     off.
   - The emulator has one display size; when the design names another, judge at the emulator's
     and say so in the step.
   - Compare layout, spacing, alignment, truncation, contrast, icons, wording, and whether it looks
     finished: text stays readable and nothing disappears in dark.
   Report one step per deliverable named `Design check: <deliverable>`, with both pictures in
   `evidence` and, in `details`, the design it compared with (the Screens document or HTML screen
   and the screen in it, or, when no Screens cover it, the design document or the existing screens
   that list names).
7. Where the walkthrough or the change touches them, also check:
   - back: `{{tool:ui_key}}` `back` leaves the screen or closes the dialog as the ticket says, and does not
     exit the app early;
   - the keyboard action: `{{tool:ui_key}}` `NumpadEnter` in a field is its keyboard action, and
     submits or moves to the next field as the ticket says;
   - rotation: rotate to landscape with `{{tool:ui_device}}`, settle, judge the screen again (typed text
     and state kept, nothing clipped), then back to portrait.
8. Call `{{tool:ui_stop_app}}` when you are done.

Verdicts for this playbook:

- A missing control or text, a control that does nothing, a broken layout (an element with no
  size, off the display, or under a system bar or the keyboard) or text that contradicts the
  ticket is a failing step. In `details` quote the relevant part of the settled tree (the elements
  with their frames) and name the picture of that screen.
- A `Design check` whose light or dark picture visibly differs from the design (a misaligned or
  clipped element, wrong spacing, unreadable contrast, a wrong icon or wording, an unfinished look)
  is a failing step, even when the tree shows every element: in `details` and `findings` name what
  differs from which screen of the design, with the picture that shows it.
- The app crashing or leaving the foreground during the walkthrough is a failing step; quote what
  `{{tool:ui_app_status}}` returned.
- When a tool answers `environment_fault`, stop this playbook: mark each app step you could not
  check `blocked` with its message in `details`. Then continue with the steps of the other
  playbooks offered to you (such as `cli` or `web`) and report each of them as `pass` or `fail`.
  Answer `blocked` with the message as `reason`. Never start the emulator, `qemu-*` or
  `adb start-server` yourself to get around it: your sandbox cannot run them.
