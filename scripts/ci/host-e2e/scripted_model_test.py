"""Tests of the host end-to-end jobs' scripted model: python3 -I scripts/ci/host-e2e/scripted_model_test.py"""

import json
import os
import socket
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import scripted_model  # noqa: E402
import model_requests  # noqa: E402
import ticket_events  # noqa: E402
import ui_session  # noqa: E402

SCRIPT = [
    [{"type": "text", "text": "writing"}, {"type": "tool_use", "name": "Bash", "input": {"command": "echo hi"}}],
    [{"type": "text", "text": "done"}],
]
TOOLS = [{"name": "Bash"}, {"name": "mcp__symphony__run_tests"}]


class ScriptedModelTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.log = os.path.join(self.dir, "requests.jsonl")
        self.server = scripted_model.serve(SCRIPT, self.log)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def post(self, body, path="/v1/messages"):
        request = urllib.request.Request(self.url + path, data=json.dumps(body).encode(), headers={"content-type": "application/json"})
        with urllib.request.urlopen(request) as response:
            return response.headers.get("content-type"), response.read().decode()

    def logged(self):
        with open(self.log, encoding="utf-8") as log:
            return [json.loads(line) for line in log]

    def test_the_server_asks_the_network_for_no_name(self):
        # On a Mac the question would put a prompt over the screen.
        with unittest.mock.patch("socket.getfqdn", side_effect=AssertionError("asked for a name")):
            server = scripted_model.serve(SCRIPT, self.log)
        self.addCleanup(server.server_close)
        self.assertEqual((server.server_name, server.server_port), server.server_address)

    def test_a_first_turn_gets_the_first_reply_with_a_tool_use(self):
        _type, body = self.post({"model": "m", "tools": TOOLS, "messages": [{"role": "user", "content": "go"}]})
        answer = json.loads(body)
        self.assertEqual(answer["stop_reason"], "tool_use")
        self.assertEqual(answer["content"][1]["name"], "Bash")
        self.assertTrue(answer["content"][1]["id"].startswith("toolu_"))
        self.assertEqual(self.logged()[-1]["reply"], 0)

    def test_the_reply_follows_the_assistant_messages_already_in_the_conversation(self):
        messages = [{"role": "user", "content": "go"}, {"role": "assistant", "content": []}, {"role": "user", "content": []}]
        _type, body = self.post({"tools": TOOLS, "messages": messages})
        self.assertEqual(json.loads(body)["content"], [{"type": "text", "text": "done"}])
        self.assertEqual(json.loads(body)["stop_reason"], "end_turn")

    def test_past_the_script_the_turn_ends_with_a_text(self):
        messages = [{"role": "assistant", "content": []}] * 5
        _type, body = self.post({"tools": TOOLS, "messages": messages})
        self.assertEqual(json.loads(body)["content"][0]["text"], scripted_model.END_OF_SCRIPT_TEXT)

    def test_a_side_request_without_tools_takes_no_reply_of_the_script(self):
        _type, body = self.post({"messages": [{"role": "user", "content": "title?"}]})
        self.assertEqual(json.loads(body)["content"][0]["text"], scripted_model.SIDE_REQUEST_TEXT)
        self.assertIsNone(self.logged()[-1]["reply"])

    def test_a_streamed_answer_sends_the_api_events_in_order(self):
        content_type, body = self.post({"stream": True, "tools": TOOLS, "messages": [{"role": "user", "content": "go"}]})
        self.assertEqual(content_type, "text/event-stream")
        events = [line.split(": ", 1)[1] for line in body.splitlines() if line.startswith("event: ")]
        self.assertEqual(events[0], "message_start")
        self.assertEqual(events[-2:], ["message_delta", "message_stop"])
        self.assertEqual(events.count("content_block_start"), 2)
        datas = [json.loads(line.split(": ", 1)[1]) for line in body.splitlines() if line.startswith("data: ")]
        partial = [d["delta"]["partial_json"] for d in datas if d["type"] == "content_block_delta" and d["delta"]["type"] == "input_json_delta"]
        self.assertEqual(json.loads(partial[0]), {"command": "echo hi"})
        self.assertEqual(datas[-2]["delta"]["stop_reason"], "tool_use")

    def test_a_wait_holds_its_reply_until_the_job_signals_and_is_no_content(self):
        signals = tempfile.mkdtemp()
        script = [[{"type": "wait", "signal": "go"}, {"type": "text", "text": "after"}]]
        server = scripted_model.serve(script, self.log, signals=signals)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        url = f"http://127.0.0.1:{server.server_address[1]}/v1/messages"
        answers = []

        def ask():
            request = urllib.request.Request(url, data=json.dumps({"tools": TOOLS, "messages": []}).encode(), headers={"content-type": "application/json"})
            with urllib.request.urlopen(request) as response:
                answers.append(json.loads(response.read()))

        asking = threading.Thread(target=ask)
        asking.start()
        for _ in range(50):
            if os.path.exists(os.path.join(signals, "waiting-go")):
                break
            time.sleep(0.05)
        self.assertTrue(os.path.exists(os.path.join(signals, "waiting-go")))
        self.assertEqual(answers, [])
        open(os.path.join(signals, "go"), "w").close()
        asking.join(5)
        self.assertEqual(answers[0]["content"], [{"type": "text", "text": "after"}])

    def test_a_ticket_with_a_script_of_its_own_is_answered_from_it(self):
        own = [[{"type": "text", "text": "its own"}]]
        say = lambda text: {"messages": [{"role": "user", "content": [{"type": "text", "text": text}]}]}
        self.assertEqual(scripted_model.script_for(say("Ticket: Hold the tests"), SCRIPT, {"Hold the tests": own}), ("Hold the tests", own))
        self.assertEqual(scripted_model.script_for(say("Ticket: another"), SCRIPT, {"Hold the tests": own}), (None, SCRIPT))
        self.assertEqual(scripted_model.script_for(say("Hold the tests"), SCRIPT, None), (None, SCRIPT))

    def test_a_refused_tool_call_is_logged_as_the_last_tool_error(self):
        messages = [
            {"role": "assistant", "content": [{"type": "tool_use", "id": "t1", "name": "Write", "input": {}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": True, "content": "denied"}]},
        ]
        self.post({"tools": TOOLS, "messages": messages})
        self.assertTrue(self.logged()[-1]["last_tool_error"])
        self.post({"tools": TOOLS, "messages": [{"role": "user", "content": "go"}]})
        self.assertFalse(self.logged()[-1]["last_tool_error"])

    def test_what_follows_the_last_tool_result_is_logged(self):
        result = lambda text: {"type": "tool_result", "tool_use_id": "t1", "content": text}
        messages = [
            {"role": "user", "content": [result("first"), {"type": "text", "text": "beside the first"}]},
            {"role": "assistant", "content": []},
            {"role": "user", "content": [result("second"), {"type": "text", "text": "beside"}]},
            {"role": "system", "content": "a hook's text"},
        ]
        self.post({"tools": TOOLS, "messages": messages})
        self.assertEqual(self.logged()[-1]["after_last_tool_result"], "beside a hook's text")
        self.post({"tools": TOOLS, "messages": [{"role": "user", "content": "go"}]})
        self.assertIsNone(self.logged()[-1]["after_last_tool_result"])

    def test_cwd_in_a_tool_input_is_the_working_directory_the_system_prompt_names(self):
        request = {"system": [{"type": "text", "text": "<env>\nPrimary working directory: /work/workspace\n</env>"}]}
        script = [[{"type": "tool_use", "name": "Write", "input": {"file_path": "{{cwd}}/a.txt", "lines": ["{{cwd}}"]}}]]
        blocks, _index = scripted_model.content_for(dict(request, tools=TOOLS, messages=[]), script)
        self.assertEqual(blocks[0]["input"], {"file_path": "/work/workspace/a.txt", "lines": ["/work/workspace"]})
        self.assertEqual(scripted_model.working_directory({"system": "Working directory: /tmp/x"}), "/tmp/x")
        self.assertIsNone(scripted_model.working_directory({}))

    def test_cwd_is_read_from_a_message_or_kept_from_the_last_request_that_named_it(self):
        script = [[{"type": "tool_use", "name": "Write", "input": {"file_path": "{{cwd}}/a.txt"}}]]
        named = {"messages": [{"role": "user", "content": [{"type": "text", "text": "<env>Working directory: /work/resumed</env>"}]}]}
        self.assertEqual(scripted_model.working_directory(named), "/work/resumed")
        blocks, _index = scripted_model.content_for(dict(named, tools=TOOLS), script)
        self.assertEqual(blocks[0]["input"]["file_path"], "/work/resumed/a.txt")
        # A resumed session's request that names none writes where the last one named.
        blocks, _index = scripted_model.content_for({"tools": TOOLS, "messages": []}, script)
        self.assertEqual(blocks[0]["input"]["file_path"], "/work/resumed/a.txt")

    def test_a_tool_input_naming_cwd_with_none_known_fails_loudly(self):
        scripted_model.last_cwd["value"] = None
        script = [[{"type": "tool_use", "name": "Write", "input": {"file_path": "{{cwd}}/a.txt"}}]]
        with self.assertRaises(scripted_model.UnresolvedCwd):
            scripted_model.content_for({"tools": TOOLS, "messages": []}, script)
        # The server answers 500 and logs an error record the job's stages fail on.
        self.tearDown()
        self.server = scripted_model.serve(script, self.log)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        with self.assertRaises(urllib.error.HTTPError) as failed:
            self.post({"tools": TOOLS, "messages": []})
        self.assertEqual(failed.exception.code, 500)
        failed.exception.close()
        self.assertIn("{{cwd}}", self.logged()[-1]["error"])
        self.assertFalse(model_requests.clean(self.logged()))

    def test_an_answer_goes_to_the_file_the_newest_prompt_names(self):
        said = "End this step by writing your answer as one JSON object to `%s`, with the fields `status` (string)."
        messages = [{"role": "user", "content": said % "/a/plan.json"}, {"role": "user", "content": [{"type": "text", "text": said % "/a/walk.json"}]}]
        script = [[{"type": "tool_use", "name": "Write", "input": {"file_path": "{{answer_file}}"}}]]
        blocks, _index = scripted_model.content_for({"tools": TOOLS, "messages": messages}, script)
        self.assertEqual(blocks[0]["input"]["file_path"], "/a/walk.json")
        with self.assertRaises(scripted_model.UnresolvedCwd):
            scripted_model.content_for({"tools": TOOLS, "messages": []}, script)

    def test_the_last_tool_result_is_logged(self):
        messages = [{"role": "assistant", "content": []}, {"role": "user", "content": [{"type": "tool_result", "is_error": True, "content": [{"type": "text", "text": "Permission denied"}]}]}]
        self.post({"tools": TOOLS, "messages": messages})
        self.assertEqual(self.logged()[-1]["last_tool_result"], "Permission denied")

    def test_count_tokens_is_answered(self):
        _type, body = self.post({"messages": []}, path="/v1/messages/count_tokens")
        self.assertEqual(json.loads(body), {"input_tokens": 1})


class ModelRequestsTest(unittest.TestCase):
    def test_a_refusal_counts_only_when_a_permission_denied_the_tool(self):
        denied = {"reply": 1, "last_tool_error": True, "last_tool_result": "Permission to edit /w/.github/workflows/greet.yml has been denied."}
        other = {"reply": 1, "last_tool_error": True, "last_tool_result": "File does not exist."}
        self.assertTrue(model_requests.refused([denied], 1))
        self.assertFalse(model_requests.refused([other], 1))
        self.assertFalse(model_requests.refused([denied], 2))

    def test_a_write_landed_when_its_result_is_no_error(self):
        self.assertTrue(model_requests.landed([{"reply": 4, "last_tool_error": False}], 4))
        self.assertFalse(model_requests.landed([{"reply": 4, "last_tool_error": True}], 4))

    def test_a_conversation_answered_when_it_got_there_with_no_tool_refused(self):
        walk = [{"script": "walk", "reply": 0, "last_tool_error": False}, {"script": "walk", "reply": 1, "last_tool_error": False}]
        other = {"script": None, "reply": 1, "last_tool_error": True}
        self.assertTrue(model_requests.answered([*walk, other], "walk", 1))
        self.assertFalse(model_requests.answered(walk, "walk", 2))
        self.assertFalse(model_requests.answered([*walk, {"script": "walk", "reply": 1, "last_tool_error": True}], "walk", 1))

    def test_the_log_is_clean_until_the_model_failed_a_request(self):
        self.assertTrue(model_requests.clean([{"reply": 0}]))
        self.assertFalse(model_requests.clean([{"reply": 0}, {"error": "no working directory for {{cwd}}"}]))

    def test_the_command_line_reads_the_log_and_exits_by_the_check(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as log:
            log.write(json.dumps({"reply": 4, "last_tool_error": False}) + "\n\n")
        self.assertEqual(model_requests.main(["m", "landed", log.name, "4"]), 0)
        self.assertEqual(model_requests.main(["m", "clean", log.name]), 0)
        with unittest.mock.patch("sys.stderr"):
            self.assertEqual(model_requests.main(["m", "refused", log.name, "1"]), 1)
        os.unlink(log.name)


class TicketEventsTest(unittest.TestCase):
    def test_every_page_is_read_from_the_start_until_one_comes_back_empty(self):
        pages = {
            "u?since=0&limit=200": {"events": [{"seq": 1}, {"seq": 2}], "next_since": 2},
            "u?since=2&limit=200": {"events": [{"seq": 3}], "next_since": None},
            "u?since=3&limit=200": {"events": [], "next_since": 3},
        }
        self.assertEqual(ticket_events.all_events("u", pages.__getitem__), [{"seq": 1}, {"seq": 2}, {"seq": 3}])


class FakeAgent:
    """A macOS host agent's desktop socket, as ui_session.py meets it: the relay's 101, then the
    adapter's answers line by line (ended_after: the method after which the adapter ends), and the
    evidence read back."""

    PICTURE = ui_session.PNG_SIGNATURE + b"picture"

    def __init__(self, refuse=False, ended_after=None, null_result_for=None, left_running=None):
        self.dir = tempfile.mkdtemp(dir="/tmp")
        self.path = os.path.join(self.dir, "desktop.sock")
        self.refuse, self.ended_after, self.null_result_for = refuse, ended_after, null_result_for
        self.left_running, self.ended = left_running, []
        self.requests, self.methods, self.evidence = [], [], []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen()
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(connection,), daemon=True).start()

    def serve(self, connection):
        with connection:
            headers, rest = self.read_request_head(connection)
            line = rest  # what came after the head: the POST's body, then the protocol's lines
            if headers.get("content-length"):
                body = ui_session.read_body(connection, headers, rest)
                if headers["request-line"] == "POST /run/ui-session/end HTTP/1.1":
                    self.ended.append(json.loads(body))
                    answer = {"closed": self.left_running is None, "checked": True, "detail": self.left_running}
                    encoded = json.dumps(answer).encode()
                    connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s" % (len(encoded), encoded))
                    return
                self.requests.append(json.loads(body))
                line = rest[len(body):]
                if self.refuse:
                    answer = b"starting adapter macos-appium: no desktop user"
                    connection.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: %d\r\n\r\n%s" % (len(answer), answer))
                    return
                connection.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: symphony-ui-session\r\nSymphony-Evidence-Pass: e2e-pass\r\n\r\n")
                self.relay(connection, line)
            else:
                self.evidence.append(headers)
                connection.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s" % (len(self.PICTURE), self.PICTURE))

    @staticmethod
    def read_request_head(connection):
        buffered = b""
        while b"\r\n\r\n" not in buffered:
            buffered += connection.recv(65536)
        head, rest = buffered.split(b"\r\n\r\n", 1)
        lines = head.decode().split("\r\n")
        headers = {"request-line": lines[0]}
        for line in lines[1:]:
            name, _, value = line.partition(":")
            headers[name.strip().lower()] = value.strip()
        return headers, rest

    def relay(self, connection, buffered):
        results = {
            "hello": {"protocol": 5, "adapter": "macos-appium", "version": "1.0.0", "capabilities": {}},
            "start": {"state": "running"},
            "look": {"picture": "look-1.png", "picture_size": {"width": 2048, "height": 1536}, "pixel_density": 2, "frame": {"x": 0, "y": 0, "width": 1024, "height": 768}, "tree": {}},
            "stop": {"state": "stopped"},
        }
        while True:
            while b"\n" not in buffered:
                chunk = connection.recv(65536)
                if not chunk:
                    return
                buffered += chunk
            line, buffered = buffered.split(b"\n", 1)
            frame = json.loads(line)
            self.methods.append((frame["method"], frame["params"]))
            if frame["method"] == self.ended_after:
                ended = {"jsonrpc": "2.0", "method": "$/ended", "params": {"status": "exited with status 1", "stderr": "no grant"}}
                connection.sendall((json.dumps(ended) + "\n").encode())
                return
            note = {"jsonrpc": "2.0", "method": "$/progress", "params": {}}
            result = None if frame["method"] == self.null_result_for else results[frame["method"]]
            answer = {"jsonrpc": "2.0", "id": frame["id"], "result": result}
            connection.sendall((json.dumps(note) + "\n" + json.dumps(answer) + "\n").encode())

    def close(self):
        self.server.close()


SESSION_TARGET = {"bundle_id": "test.symphony.hello", "app_path": "/Users/symphony-run-1/Hello.app"}


class UiSessionTest(unittest.TestCase):
    def session(self, agent):
        picture = os.path.join(agent.dir, "look.png")
        size = ui_session.run_session(agent.path, "a" * 40, SESSION_TARGET, "e2e-pass", picture, timeout=5, log=lambda _line: None)
        return size, picture

    def test_a_session_says_hello_starts_the_app_looks_reads_the_picture_back_and_stops(self):
        agent = FakeAgent()
        self.addCleanup(agent.close)
        size, picture = self.session(agent)
        self.assertEqual(size, (2048, 1536))
        with open(picture, "rb") as read:
            self.assertEqual(read.read(), FakeAgent.PICTURE)
        self.assertEqual(agent.requests, [{"adapter": "macos-appium", "tree": "a" * 40, "target": {"bundle_id": "test.symphony.hello"},
                                           "evidence_dir": "/tmp/symphony-ui-evidence", "pass_id": "e2e-pass"}])
        self.assertEqual([method for method, _params in agent.methods], ["hello", "start", "look", "stop"])
        self.assertEqual(agent.methods[1][1], {"target": SESSION_TARGET})
        self.assertEqual(agent.evidence[0]["request-line"], "GET /run/ui-session/evidence?pass=e2e-pass&name=look-1.png HTTP/1.1")
        self.assertEqual(agent.ended, [{"pass_id": "e2e-pass"}])

    def test_an_app_the_agent_says_still_runs_fails_the_session_by_name(self):
        agent = FakeAgent(left_running="TextEdit (pid 7) still running")
        self.addCleanup(agent.close)
        with self.assertRaisesRegex(ui_session.SessionFailed, r"^the pass is not closed: TextEdit \(pid 7\) still running$"):
            self.session(agent)

    def test_a_refused_session_names_the_agents_answer(self):
        agent = FakeAgent(refuse=True)
        self.addCleanup(agent.close)
        with self.assertRaisesRegex(ui_session.SessionFailed, r"refused the session \(502\): starting adapter macos-appium: no desktop user"):
            self.session(agent)

    def test_an_adapter_that_ends_names_the_call_and_how_it_ended(self):
        agent = FakeAgent(ended_after="start")
        self.addCleanup(agent.close)
        with self.assertRaisesRegex(ui_session.SessionFailed, r"^start: the adapter ended: .*no grant"):
            self.session(agent)
        with unittest.mock.patch("sys.stderr"):
            self.assertEqual(ui_session.main(["--socket", agent.path, "--tree", "a" * 40, "--bundle-id", "x", "--app-path", "/x.app", "--pass", "e2e-pass",
                                              "--picture", os.path.join(agent.dir, "p.png"), "--timeout", "5"]), 1)

    def test_a_null_result_fails_the_session_by_name_not_with_a_traceback(self):
        agent = FakeAgent(null_result_for="hello")
        self.addCleanup(agent.close)
        with unittest.mock.patch("sys.stderr") as stderr:
            self.assertEqual(ui_session.main(["--socket", agent.path, "--tree", "a" * 40, "--bundle-id", "x", "--app-path", "/x.app", "--pass", "e2e-pass",
                                              "--picture", os.path.join(agent.dir, "p.png"), "--timeout", "5"]), 1)
        self.assertIn("ui session: ", "".join(call.args[0] for call in stderr.write.call_args_list))


if __name__ == "__main__":
    unittest.main()
