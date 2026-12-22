"""Tests scripts/ci/desktop-step.sh, and that each workflow step that runs through it names the variables it reads.

  python3 -I scripts/ci/desktop-steps-test.py

A step that names one too few still works under the desktop lock, which passes the whole environment, and fails only on
a VM whose desktop has a user of its own: so it is read from the workflow files. Needs no Mac."""

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOWS = sorted((REPO / ".github/workflows").glob("*.yml"))
STEP = REPO / "scripts/ci/desktop-step.sh"
# What desktop-step.sh passes without being asked, and what symphony-desktop-step does.
ALWAYS = set(re.search(r"for name in ((?:[^;]|\\\n)*?)\$\{names", STEP.read_text()).group(1).replace("\\\n", " ").split()) | {
    "PATH", "DEVELOPER_DIR"}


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


def env_keys(lines):
    """The keys of the `env:` in `lines`, and the variables shell code in them sets itself."""
    keys, inside = set(), None
    for line in lines:
        depth = len(line) - len(line.lstrip())
        if line.strip() == "env:":
            inside = depth
        elif inside is not None and line.strip() and not line.lstrip().startswith("#"):
            if depth <= inside:
                inside = None
            elif depth == inside + 2 and (key := re.match(r"\s*(\w+):", line)):
                keys.add(key.group(1))
    return keys


def desktop_steps():
    for path in WORKFLOWS:
        lines = path.read_text().splitlines()
        # What the jobs' own `env:` and earlier steps put in the environment ($GITHUB_ENV).
        shared = set(re.findall(r'echo "(\w+)=.*GITHUB_ENV', "\n".join(lines)))
        before_steps = [line for line in lines if len(line) - len(line.lstrip()) <= 6]
        shared |= env_keys(before_steps)
        for step in blocks(lines, 6):
            text = "\n".join(line for line in step if not line.lstrip().startswith("#"))
            shell = re.search(r"^\s*shell: (.*)$", text, re.M)
            if shell and "desktop" in shell.group(1):
                yield path.name, step[0].strip(), shell.group(1), step, text, shared


class Workflows(unittest.TestCase):
    def test_every_desktop_step_goes_through_desktop_step(self):
        found = list(desktop_steps())
        self.assertGreaterEqual(len(found), 10)
        for file, name, shell, *_ in found:
            self.assertRegex(shell, r"^bash (\.\./)?scripts/ci/desktop-step\.sh .*-- bash -e \{0\}$", f"{file}: {name}")

    def test_every_desktop_step_names_the_variables_it_reads(self):
        for file, name, shell, step, text, shared in desktop_steps():
            if "--no-screen" in shell:
                continue
            named = set(re.findall(r"--env (\w+)", shell))
            reads = set(re.findall(r"\$\{?([A-Z][A-Z0-9_]+)", text))
            needed = (env_keys(step) | shared | {read for read in reads if read.startswith(("GITHUB_", "RUNNER_"))}) - ALWAYS
            self.assertEqual(needed - named, set(), f"{file}: {name}: name these with --env")

    def test_no_step_hands_a_secret_to_the_desktops_user(self):
        for file, name, shell, step, text, shared in desktop_steps():
            if "--no-screen" not in shell:
                self.assertNotIn("secrets.", text, f"{file}: {name}")

    def test_every_mac_job_takes_its_runner_from_a_variable_with_todays_labels_behind_it(self):
        # A pull request from a fork gets no variable of the repository's.
        default = '\'["self-hosted","macOS","tahoe"]\''
        found = 0
        for path in WORKFLOWS:
            for line in re.findall(r"^\s*runs-on: (.*)$", path.read_text(), re.M):
                self.assertFalse(line.startswith("["), f"{path.name}: {line}")
                if "vars." in line:
                    found += 1
                    self.assertRegex(line, r"^\$\{\{ fromJSON\(vars\.(MACOS_RUNNER|MACOS_HOST_RUNNER) \|\| " + re.escape(default) + r"\) \}\}$")
        self.assertGreaterEqual(found, 8)
        self.assertEqual(json.loads(default.strip("'")), ["self-hosted", "macOS", "tahoe"])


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

    def run_step(self, *args, program=False, **variables):
        env = {"HOME": str(self.folder), "PATH": "/usr/bin:/bin", "DESKTOP_LOCK_DIR": str(self.folder / "locks"), **variables}
        if program:
            tool = self.folder / "symphony-desktop-step"
            tool.write_text('#!/bin/sh\necho "asked: $*"\nexit 7\n')
            tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
            env["PATH"] = f"{self.folder}:{env['PATH']}"
        return subprocess.run(["bash", str(STEP), *args], env=env, capture_output=True, text=True, check=False)

    def test_without_the_agents_command_it_takes_the_desktop_lock_with_the_whole_environment(self):
        done = self.run_step("--wait", "1", "--env", "A", "--no-screen", "--limit", "1", "--", "sh", "-c", 'echo "$A $B"; exit 5', A="a", B="b")
        self.assertEqual((done.returncode, done.stdout), (5, "a b\n"), done.stderr)
        self.assertTrue((self.folder / "locks/desktop.lock").exists())

    def test_with_it_the_agent_is_asked_with_the_names(self):
        done = self.run_step("--wait", "3", "--env", "A", "--env", "B", "--", "sh", "x y", program=True)
        self.assertEqual(done.returncode, 7)
        self.assertRegex(done.stdout, r"^asked: --wait 3 --env CI .*--env RUNNER_TEMP .*--env A --env B -- sh x y\n$")

    def test_a_step_without_a_screen_runs_in_the_jobs_own_account(self):
        done = self.run_step("--no-screen", "--limit", "1", "--", "sh", "-c", 'echo "$SECRET"', program=True, SECRET="s")
        self.assertEqual((done.returncode, done.stdout), (0, "s\n"))
        self.assertFalse((self.folder / "locks").exists())

    def test_it_says_what_it_does_not_understand(self):
        for args in (["--what", "--", "true"], ["--env"], ["--"], []):
            self.assertEqual(self.run_step(*args).returncode, 2, args)


if __name__ == "__main__":
    unittest.main()
