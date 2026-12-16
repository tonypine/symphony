"""The update test harness's parts that need no app, build or desktop: the UI phases' plumbing and the checks' parsing.

Run from the repository root: python3 -m unittest discover -s macos/Tests/e2e -p 'test_*.py'
"""

import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ui_phases  # noqa: E402
import update_restart_e2e as harness  # noqa: E402

FORMAT_1 = {
    "__xctestrun_metadata__": {"FormatVersion": 1},
    "SymphonyE2ETests": {"EnvironmentVariables": {"TERM": "dumb"}, "IsUITestBundle": True},
}
FORMAT_2 = {
    "__xctestrun_metadata__": {"FormatVersion": 2},
    "TestConfigurations": [{"TestTargets": [{"BlueprintName": "SymphonyE2ETests"}]}],
}
PASSED = "Test Case '-[SymphonyE2ETests.UpdateRestartTests testQuit]' passed (3.1 seconds).\n"


class WithPhaseTests(unittest.TestCase):
    def test_format_1_sets_the_phase_file_on_the_target_and_leaves_the_plan_given_unchanged(self):
        phase = "/work/logs/ui-01-testQuit.json"
        plan = ui_phases.with_phase(FORMAT_1, phase)
        target = plan["SymphonyE2ETests"]
        self.assertEqual(target["EnvironmentVariables"], {"TERM": "dumb", "SYMPHONY_E2E_PHASE": phase})
        self.assertEqual(target["TestingEnvironmentVariables"], {"SYMPHONY_E2E_PHASE": phase})
        self.assertEqual(plan["__xctestrun_metadata__"], {"FormatVersion": 1})
        self.assertNotIn("SYMPHONY_E2E_PHASE", FORMAT_1["SymphonyE2ETests"]["EnvironmentVariables"])

    def test_format_2_sets_it_on_every_test_target(self):
        plan = ui_phases.with_phase(FORMAT_2, "/p.json")
        target = plan["TestConfigurations"][0]["TestTargets"][0]
        self.assertEqual(target["EnvironmentVariables"]["SYMPHONY_E2E_PHASE"], "/p.json")

    def test_a_plan_without_targets_is_refused(self):
        with self.assertRaises(ui_phases.PhaseFailure):
            ui_phases.with_phase({"__xctestrun_metadata__": {"FormatVersion": 1}}, "/p.json")


class PassedTests(unittest.TestCase):
    def test_only_the_named_test_passing_counts(self):
        self.assertTrue(ui_phases.passed(PASSED, "testQuit"))
        self.assertFalse(ui_phases.passed(PASSED, "testRetry"))
        skipped = "Test Case '-[SymphonyE2ETests.UpdateRestartTests testQuit]' skipped (0.1 seconds).\n"
        self.assertFalse(ui_phases.passed(skipped, "testQuit"), "a skipped phase, as without its file, didn't run")


class UITestsTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        products = self.folder / "build" / "Build" / "Products"
        products.mkdir(parents=True)
        self.test_run = products / "SymphonyE2ETests_macosx27.2-arm64.xctestrun"
        with open(self.test_run, "wb") as file:
            plistlib.dump(FORMAT_1, file)
        self.logs = self.folder / "logs"
        self.logs.mkdir()

    def test_prepare_takes_the_build_ci_made(self):
        ui = ui_phases.UITests.prepare(self.folder, self.logs, log=lambda _: None,
                                       env={ui_phases.BUILD_ENV: str(self.folder / "build")})
        self.assertEqual(ui.test_run, self.test_run)

    def test_a_build_without_a_test_run_is_refused(self):
        with self.assertRaises(ui_phases.PhaseFailure):
            ui_phases.find_test_run(self.folder / "nothing")

    def test_run_writes_the_phase_and_runs_only_that_test_with_it(self):
        ui = ui_phases.UITests(self.test_run, self.logs, log=lambda _: None)
        seen = {}

        def fake_run(args, output_file, env, check=True):
            seen["args"] = [str(a) for a in args]
            seen["env"] = env
            with open(args[args.index("-xctestrun") + 1], "rb") as file:
                seen["plan"] = plistlib.load(file)
            return PASSED

        with mock.patch.object(ui_phases, "_run", fake_run):
            ui.run("testQuit", Path("/work/Applications/Symphony.app"), 4321, retry_title="Retry v1")

        phase_file = self.logs / "ui-01-testQuit.json"
        self.assertEqual(json.loads(phase_file.read_text()),
                         {"app": "/work/Applications/Symphony.app", "pid": 4321, "retry_title": "Retry v1"})
        self.assertIn("test-without-building", seen["args"])
        self.assertIn("platform=macOS", seen["args"])
        self.assertIn("-only-testing:SymphonyE2ETests/UpdateRestartTests/testQuit", seen["args"])
        self.assertEqual(seen["env"]["TEST_RUNNER_SYMPHONY_E2E_PHASE"], str(phase_file))
        environment = seen["plan"]["SymphonyE2ETests"]["EnvironmentVariables"]
        self.assertEqual(environment["SYMPHONY_E2E_PHASE"], str(phase_file))
        self.assertEqual(sorted(p.name for p in self.test_run.parent.iterdir()), [self.test_run.name],
                         "the phase's copy of the test run is removed")

    def test_a_phase_that_did_not_pass_fails(self):
        ui = ui_phases.UITests(self.test_run, self.logs, log=lambda _: None)
        output = "UpdateRestartTests.swift:42: error: -[UpdateRestartTests testQuit] : failed - no alert\n"
        with mock.patch.object(ui_phases, "_run", lambda *args, **kwargs: output):
            with self.assertRaisesRegex(ui_phases.PhaseFailure, "no alert"):
                ui.run("testQuit", Path("/app"), 1)


class ChecksTests(unittest.TestCase):
    def test_the_rollback_reason_is_read_from_the_notification(self):
        body = ("v0.0.1.90002 failed its health check (symphony check failed: workspaces.repo does not exist). "
                "It won't be installed by itself again; choose Retry v0.0.1.90002 in the menu to install it.")
        self.assertEqual(harness.rollback_reason(body, "0.0.1.90002"),
                         "symphony check failed: workspaces.repo does not exist")
        self.assertIsNone(harness.rollback_reason("v0.0.1.90002 was rolled back.", "0.0.1.90002"))
        self.assertIsNone(harness.rollback_reason(body, "0.0.1.90003"))

    def test_the_pinned_line_names_the_change_count_when_the_notes_do(self):
        self.assertEqual(harness.pinned_line("0.0.1.2", "12 changes:\n\n- a"),
                         "Update rolled back: v0.0.1.2 (12 changes)")
        self.assertEqual(harness.pinned_line("0.0.1.2", "1 change.\n"), "Update rolled back: v0.0.1.2 (1 change)")
        self.assertEqual(harness.pinned_line("0.0.1.2", "Fixes.\n"), "Update rolled back: v0.0.1.2")

    def test_a_process_that_only_runs_in_the_work_folder_is_a_leftover(self):
        with tempfile.TemporaryDirectory() as folder:
            instance = harness.Instance.__new__(harness.Instance)
            instance.work = Path(folder).resolve() / "work"
            beside = Path(folder).resolve() / "work-2"
            instance.work.mkdir()
            beside.mkdir()
            left, other = (subprocess.Popen(["/bin/sleep", "60"], cwd=each) for each in (instance.work, beside))
            try:
                self.assertEqual(instance.leftovers(), [(left.pid, "/bin/sleep 60")])
            finally:
                for process in (left, other):
                    process.kill()
                    process.wait()

    def test_a_changed_live_app_fails(self):
        harness.compare_live({"apps": [1]}, {"apps": [1]})
        with self.assertRaisesRegex(harness.Failure, "apps"):
            harness.compare_live({"apps": [1]}, {"apps": [1, 2]})


if __name__ == "__main__":
    unittest.main()
