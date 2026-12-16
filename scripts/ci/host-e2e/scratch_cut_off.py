"""Scratch: a pass whose session is cut while the Mac is switched, by the runner's end or the adapter's, on a host."""
import importlib.util
import json
import os
import signal
import subprocess
import sys
import time

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("ui_session", os.path.join(here, "ui_session.py"))
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)
socket_path, tree, bundle_id, app_path, user, adapter = sys.argv[1:7]


def appearance():
    read = subprocess.run(["sudo", "-u", user, "-H", "defaults", "read", "-g", "AppleInterfaceStyle"], capture_output=True, text=True)
    return "dark" if read.stdout.startswith("Dark") else "light"


def pids(pattern):
    return [int(pid) for pid in subprocess.run(["pgrep", "-U", user, "-f", pattern], capture_output=True, text=True).stdout.split()]


def say(line):
    print(time.strftime("%H:%M:%S", time.gmtime()), "scratch:", line, flush=True)


failed = False
for how in ("the runner's connection closed", "the adapter killed"):
    before = appearance()
    other = "light" if before == "dark" else "dark"
    name = "scratch-cut-" + ("runner" if "runner" in how else "adapter")
    request = {"adapter": "macos-appium", "tree": tree, "target": {"bundle_id": bundle_id}, "evidence_dir": "/tmp/symphony-ui-evidence", "pass_id": name}
    session = ui.Session(socket_path, request, 1800)
    session.call("hello", {"protocol": ui.PROTOCOL})
    session.call("start", {"target": {"bundle_id": bundle_id, "app_path": app_path}})
    say(f"{how}: switched {json.dumps(session.call('appearance', {'mode': other}))}; the Mac is {appearance()}, was {before}; app {pids(app_path)}")
    if appearance() != other:
        failed = True
    if "killed" in how:
        for pid in pids(adapter):
            os.kill(pid, signal.SIGKILL)
    session.close()
    cut = time.monotonic()
    while time.monotonic() - cut < 120 and (appearance() != before or pids(app_path)):
        time.sleep(0.25)
    ok = appearance() == before and not pids(app_path)
    say(f"{how}: {'put back' if ok else 'NOT PUT BACK'} after {time.monotonic() - cut:.1f} s: the Mac is {appearance()}, app {pids(app_path)}")
    try:
        say(f"{how}: the pass's end: {json.dumps(ui.end_pass(socket_path, name, 120))}")
    except ui.SessionFailed as error:
        say(f"{how}: the pass's end: {error}")
        ok = False
    # The agent ends no app of a desktop user it was given: the app this script started is this script's to end.
    for pid in pids(app_path):
        os.kill(pid, signal.SIGKILL)
    failed = failed or not ok
sys.exit(1 if failed else 0)
