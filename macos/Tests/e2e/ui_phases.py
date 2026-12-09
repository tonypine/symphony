"""Runs the UI half of the update test: one XCUITest of UpdateRestartTests (macos/UITests) at a time.

The XCUITests click the running app's real status item and menu items and answer its real alerts; this module
builds them once (`xcodebuild build-for-testing`, or takes a build CI made) and runs one phase with
`xcodebuild test-without-building`, telling it the app and what to expect in a JSON file whose path goes into the
test run's environment as SYMPHONY_E2E_PHASE.
"""

import copy
import json
import os
import plistlib
import shutil
import subprocess
import time
from pathlib import Path

MACOS = Path(__file__).resolve().parents[2]
PROJECT = MACOS / "UITests" / "SymphonyWindowTests.xcodeproj"
SPEC = MACOS / "UITests" / "project.yml"
SCHEME = "SymphonyWindowTests"
TEST_CLASS = "UpdateRestartTests"
PHASE_KEY = "SYMPHONY_E2E_PHASE"
# A build-for-testing CI made: its -derivedDataPath folder.
BUILD_ENV = "SYMPHONY_E2E_UI_TESTS_BUILD"
# The SymphonyBar executable the release pair uses, which the scheme's Symphony.app copies instead of building one.
EXECUTABLE_ENV = "SYMPHONY_E2E_APP_EXECUTABLE"
# The longest one phase may take, so a stuck test can't hang the step.
PHASE_LIMIT_SECONDS = 600


class PhaseFailure(Exception):
    pass


def with_phase(test_run, phase_file):
    """A copy of an .xctestrun plist whose UI test target runs with SYMPHONY_E2E_PHASE set to `phase_file`.

    Format 1 keeps each test target at the top level; format 2 lists them under TestConfigurations.
    """
    plan = copy.deepcopy(test_run)
    targets = []
    if plan.get("__xctestrun_metadata__", {}).get("FormatVersion") == 2:
        for configuration in plan.get("TestConfigurations", []):
            targets.extend(configuration.get("TestTargets", []))
    else:
        targets = [value for key, value in plan.items() if not key.startswith("__") and isinstance(value, dict)]
    if not targets:
        raise PhaseFailure("the .xctestrun names no test target")
    for target in targets:
        for key in ("EnvironmentVariables", "TestingEnvironmentVariables"):
            target.setdefault(key, {})[PHASE_KEY] = str(phase_file)
    return plan


def test_identifier(test):
    return f"{SCHEME}/{TEST_CLASS}/{test}"


def passed(output, test):
    """Whether xcodebuild's output says `test` ran and passed: a skipped test, as without the phase file, did not."""
    return f"Test Case '-[{SCHEME}.{TEST_CLASS} {test}]' passed" in output


def find_test_run(build_folder):
    """The .xctestrun build-for-testing wrote under `build_folder` (its -derivedDataPath)."""
    found = sorted((Path(build_folder) / "Build" / "Products").glob(f"{SCHEME}_*.xctestrun"))
    if not found:
        raise PhaseFailure(f"no {SCHEME}_*.xctestrun under {build_folder}/Build/Products: build the UI tests first")
    return found[-1]


class UITests:
    """The built UI tests, and the phases run so far."""

    def __init__(self, test_run, logs, log=print):
        self.test_run = Path(test_run)
        self.logs = Path(logs)
        self.log = log
        self.phases = 0

    @classmethod
    def prepare(cls, work, logs, log=print, env=os.environ):
        """The UI tests CI built (SYMPHONY_E2E_UI_TESTS_BUILD), or built now into `work`."""
        given = env.get(BUILD_ENV)
        if given:
            return cls(find_test_run(given), logs, log)
        if not shutil.which("xcodegen"):
            raise PhaseFailure(
                f"xcodegen is missing (brew install xcodegen), or set {BUILD_ENV} to a build of {SCHEME}"
            )
        folder = Path(work) / "ui-tests"
        build_env = dict(env)
        if env.get(EXECUTABLE_ENV):
            build_env["PREBUILT_EXECUTABLE"] = env[EXECUTABLE_ENV]
        log(f"building the UI tests into {folder}")
        _run(["xcodegen", "generate", "--spec", SPEC, "--quiet"], Path(logs) / "ui-tests-build.log", build_env)
        _run(
            ["xcodebuild", "build-for-testing", "-project", PROJECT, "-scheme", SCHEME, "-derivedDataPath", folder],
            Path(logs) / "ui-tests-build.log", build_env,
        )
        return cls(find_test_run(folder), logs, log)

    def run(self, test, app, pid, **expected):
        """Runs UpdateRestartTests.`test` against the app at `app` running as `pid`, `expected` in its phase file."""
        self.phases += 1
        name = f"ui-{self.phases:02d}-{test}"
        phase_file = self.logs / f"{name}.json"
        phase_file.write_text(json.dumps({"app": str(app), "pid": pid, **expected}, indent=2))
        with open(self.test_run, "rb") as file:
            plan = with_phase(plistlib.load(file), phase_file)
        # Next to the original, whose __TESTROOT__ is its own folder.
        test_run = self.test_run.with_name(f"{name}.xctestrun")
        with open(test_run, "wb") as file:
            plistlib.dump(plan, file)
        output_file = self.logs / f"{name}.log"
        self.log(f"UI: {test}")
        started = time.monotonic()
        try:
            output = _run(
                ["xcodebuild", "test-without-building", "-xctestrun", test_run, "-destination", "platform=macOS",
                 "-only-testing:" + test_identifier(test), "-resultBundlePath", self.logs / f"{name}.xcresult"],
                output_file, dict(os.environ, **{f"TEST_RUNNER_{PHASE_KEY}": str(phase_file)}), check=False,
            )
        finally:
            test_run.unlink(missing_ok=True)
        if not passed(output, test):
            lines = [line for line in output.splitlines() if "error" in line.lower() or "fail" in line.lower()]
            raise PhaseFailure(f"the UI test {test} didn't pass (output in {output_file}):\n" + "\n".join(lines[-20:]))
        self.log(f"UI: {test} passed in {time.monotonic() - started:.0f}s")


def _run(args, output_file, env, check=True):
    with open(output_file, "a") as out:
        try:
            result = subprocess.run(
                [str(a) for a in args], cwd=MACOS, env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=PHASE_LIMIT_SECONDS,
            )
        except subprocess.TimeoutExpired as expired:
            output = expired.stdout or ""
            out.write(output if isinstance(output, str) else output.decode(errors="replace"))
            raise PhaseFailure(f"{args[0]} {args[1]} took more than {PHASE_LIMIT_SECONDS}s (output in {output_file})")
        out.write(result.stdout)
    if check and result.returncode != 0:
        raise PhaseFailure(f"{' '.join(str(a) for a in args)} exited {result.returncode}:\n{result.stdout[-4000:]}")
    return result.stdout
