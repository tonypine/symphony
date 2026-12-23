"""Tests scripts/ci/desktop-step.sh, and that every workflow step at the desktop runs through it.

  python3 -I scripts/ci/desktop-steps-test.py

Needs no Mac."""

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOWS = sorted((REPO / ".github/workflows").glob("*.yml"))
STEP = REPO / "scripts/ci/desktop-step.sh"


def blocks(lines, indent):
    """The items `- ...` at `indent` of `lines`, each as its lines."""
    found = []
    for line in lines:
        if line.startswith(" " * indent + "- "):
            found.append([])
        elif line.strip() and not line.lstrip().startswith("#") and len(line) - len(line.lstrip()) < indent:
            if found:
                yield from found
            found = []
            continue
        if found:
            found[-1].append(line)
    yield from found


def desktop_steps():
    for path in WORKFLOWS:
        lines = path.read_text().splitlines()
        for step in blocks(lines, 6):
            text = "\n".join(line for line in step if not line.lstrip().startswith("#"))
            shell = re.search(r"^\s*shell: (.*)$", text, re.M)
            if shell and "desktop" in shell.group(1):
                yield path.name, step[0].strip(), shell.group(1)


class Workflows(unittest.TestCase):
    def test_every_desktop_step_goes_through_desktop_step(self):
        found = list(desktop_steps())
        self.assertGreaterEqual(len(found), 10)
        for file, name, shell in found:
            self.assertRegex(shell, r"^bash (\.\./)?scripts/ci/desktop-step\.sh .*-- bash -e \{0\}$", f"{file}: {name}")

    def test_every_mac_job_runs_in_a_job_vm_unless_the_variable_says_otherwise(self):
        # A pull request from a fork gets no variable of the repository's.
        default = '\'["self-hosted","symphony-macos"]\''
        found = 0
        for path in WORKFLOWS:
            for line in re.findall(r"^\s*runs-on: (.*)$", path.read_text(), re.M):
                self.assertFalse(line.startswith("["), f"{path.name}: {line}")
                if "vars." in line:
                    found += 1
                    self.assertRegex(line, r"^\$\{\{ fromJSON\(vars\.MACOS_RUNNER \|\| " + re.escape(default) + r"\) \}\}$")
        self.assertGreaterEqual(found, 8)
        self.assertEqual(json.loads(default.strip("'")), ["self-hosted", "symphony-macos"])


    def test_the_release_is_handed_the_sha256_of_the_build_the_gate_tested(self):
        hand_over = {"macos-checks.yml": "steps.tested-build.outputs.sha256", "release-checks.yml": "jobs.macos-checks.outputs.tested-build-sha256",
                     "release.yml": "needs.gate.outputs.tested-build-sha256", "release-publish.yml": "inputs.tested-build-sha256"}
        for file, expression in hand_over.items():
            self.assertIn("${{ " + expression + " }}", (REPO / ".github/workflows" / file).read_text(), file)


class DesktopStep(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        # Never the real one: these tests also run at a person's desk.
        self.ended = self.folder / "ended"
        (self.folder / "bin").mkdir()
        pkill = self.folder / "bin/pkill"
        pkill.write_text(f'#!/bin/sh\necho "$*" >> "{self.ended}"\nexit 1\n')
        pkill.chmod(0o755)
        self.env = {"HOME": str(self.folder), "PATH": f"{pkill.parent}:/usr/bin:/bin", "DESKTOP_LOCK_DIR": str(self.folder / "locks")}

    def run_step(self, *args, **variables):
        return subprocess.run(["bash", str(STEP), *args], env={**self.env, **variables}, capture_output=True, text=True, check=False)

    def test_it_takes_the_desktop_lock_with_the_whole_environment(self):
        done = self.run_step("--wait", "1", "--env", "A", "--limit", "1", "--", "sh", "-c", 'echo "$A $B"; exit 5', A="a", B="b")
        self.assertEqual((done.returncode, done.stdout), (5, "a b\n"), done.stderr)
        self.assertTrue((self.folder / "locks/desktop.lock").exists())

    def test_a_step_without_a_screen_takes_the_lock_too(self):
        # The login session it changes (the keychain search list) is every slot's.
        done = self.run_step("--no-screen", "--limit", "1", "--", "sh", "-c", 'echo "$SECRET"', SECRET="s")
        self.assertEqual((done.returncode, done.stdout), (0, "s\n"), done.stderr)
        self.assertTrue((self.folder / "locks/desktop.lock").exists())

    def test_it_waits_for_the_lock_another_slot_holds_and_gives_up_after_wait(self):
        holder = subprocess.Popen(["bash", str(STEP), "--limit", "1", "--", "sh", "-c", "echo held; sleep 30"],
                                  env=self.env,
                                  stdout=subprocess.PIPE, text=True)
        self.addCleanup(holder.stdout.close)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.terminate)
        self.assertEqual(holder.stdout.readline(), "held\n")
        done = self.run_step("--wait", "0.02", "--", "sh", "-c", "echo ran")
        self.assertEqual((done.returncode, done.stdout), (75, ""), done.stderr)
        self.assertEqual(self.ended.read_text().count("\n"), 1, "the step that never had the screen changed what is on it")

    def test_a_step_at_the_screen_takes_down_what_macos_still_asks_there(self):
        self.assertEqual(self.run_step("--limit", "1", "--", "cat", str(self.ended)).stdout, f"-x -U {os.getuid()} UserNotificationCenter\n")
        self.ended.unlink()
        self.run_step("--no-screen", "--limit", "1", "--", "true")
        self.assertFalse(self.ended.exists(), "a step without a screen changed what is on it")

    def test_it_says_what_it_does_not_understand(self):
        for args in (["--what", "--", "true"], ["--env"], ["--"], []):
            self.assertEqual(self.run_step(*args).returncode, 2, args)


if __name__ == "__main__":
    unittest.main()
