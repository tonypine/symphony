"""Tests of the host end-to-end jobs' scripted model: python3 -I scripts/ci/host-e2e/scripted_model_test.py"""

import io
import json
import os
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
import qa_pass  # noqa: E402
import ticket_events  # noqa: E402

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

    def test_a_refused_tool_call_is_logged_as_the_last_tool_error(self):
        messages = [
            {"role": "assistant", "content": [{"type": "tool_use", "id": "t1", "name": "Write", "input": {}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "is_error": True, "content": "denied"}]},
        ]
        self.post({"tools": TOOLS, "messages": messages})
        self.assertTrue(self.logged()[-1]["last_tool_error"])
        self.post({"tools": TOOLS, "messages": [{"role": "user", "content": "go"}]})
        self.assertFalse(self.logged()[-1]["last_tool_error"])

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

    def test_the_last_tool_result_is_logged(self):
        messages = [{"role": "assistant", "content": []}, {"role": "user", "content": [{"type": "tool_result", "is_error": True, "content": [{"type": "text", "text": "Permission denied"}]}]}]
        self.post({"tools": TOOLS, "messages": messages})
        self.assertEqual(self.logged()[-1]["last_tool_result"], "Permission denied")

    def test_count_tokens_is_answered(self):
        _type, body = self.post({"messages": []}, path="/v1/messages/count_tokens")
        self.assertEqual(json.loads(body), {"input_tokens": 1})


SESSIONS = {
    "sessions": [
        {"name": "qa", "offers": "qa_verdict", "replies": [[{"type": "tool_use", "name": "mcp__symphony__qa_verdict", "input": {"verdict": "pass"}}], [{"type": "text", "text": "judged"}]]},
        {"name": "coding", "replies": SCRIPT},
    ]
}


class SessionScriptsTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.log = os.path.join(self.dir, "requests.jsonl")
        self.server = scripted_model.serve(SESSIONS, self.log)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def post(self, body):
        request = urllib.request.Request(self.url + "/v1/messages", data=json.dumps(body).encode(), headers={"content-type": "application/json"})
        with urllib.request.urlopen(request) as response:
            return json.loads(response.read().decode())

    def logged(self):
        with open(self.log, encoding="utf-8") as log:
            return [json.loads(line) for line in log]

    def test_each_run_follows_its_own_script_by_the_tools_it_offers(self):
        later = [{"role": "user", "content": "go"}, {"role": "assistant", "content": []}, {"role": "user", "content": []}]
        coding = self.post({"tools": TOOLS, "messages": later})
        qa = self.post({"tools": TOOLS + [{"name": "mcp__symphony__qa_verdict"}], "messages": [{"role": "user", "content": "judge"}]})
        qa_later = self.post({"tools": [{"name": "qa_verdict"}], "messages": later})
        self.assertEqual(coding["content"], [{"type": "text", "text": "done"}])
        self.assertEqual(qa["content"][0]["name"], "mcp__symphony__qa_verdict")
        self.assertEqual(qa_later["content"], [{"type": "text", "text": "judged"}])
        self.assertEqual([(entry["session"], entry["reply"]) for entry in self.logged()], [("coding", 1), ("qa", 0), ("qa", 1)])

    def test_a_side_request_follows_no_session(self):
        self.post({"messages": [{"role": "user", "content": "title?"}]})
        self.assertIsNone(self.logged()[-1]["session"])

    def test_a_list_is_one_session_every_request_follows(self):
        self.assertEqual(scripted_model.sessions_of(SCRIPT), [{"name": "script", "offers": None, "replies": SCRIPT}])

    def test_a_script_of_no_known_shape_is_refused(self):
        for script in [{}, {"sessions": []}, "replies", {"sessions": [{"name": "a", "replies": "x"}]}]:
            with self.assertRaises(scripted_model.BadScript):
                scripted_model.sessions_of(script)
        # Exactly one default: none, or two, leaves a request with no script or two.
        for defaults in [[], [{"name": "a", "replies": []}, {"name": "b", "replies": []}]]:
            with self.assertRaises(scripted_model.BadScript):
                scripted_model.sessions_of({"sessions": [{"name": "qa", "offers": "qa_verdict", "replies": []}] + defaults})

    def test_the_command_line_refuses_a_bad_script(self):
        path = os.path.join(self.dir, "bad.json")
        with open(path, "w", encoding="utf-8") as file:
            json.dump({"sessions": []}, file)
        with unittest.mock.patch("sys.stderr"):
            self.assertEqual(scripted_model.main(["--script", path, "--log", self.log]), 2)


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

    def test_a_reply_of_one_session_is_read_alone(self):
        entries = [{"session": "coding", "reply": 1, "last_tool_error": False}, {"session": "qa", "reply": 1, "last_tool_error": True}]
        self.assertTrue(model_requests.landed(entries, 1, "coding"))
        self.assertFalse(model_requests.landed(entries, 1, "qa"))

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


QA_EVENTS = [
    {"type": "reach.traced", "payload": {"decision": "run", "passes": [{"part": "hello-app", "platform": "macos", "catalogs": ["gallery"]}]}},
    {"type": "run.dispatched", "run_id": "code-1", "payload": {"run_id": "code-1", "host_id": "h", "kind": "implementation"}},
    {"type": "step.completed", "run_id": "code-1", "payload": {"step_id": "launch", "outcome": "failed"}},
    {"type": "run.dispatched", "run_id": "qa-1", "payload": {"run_id": "qa-1", "host_id": "h", "kind": "qa"}},
    {"type": "step.completed", "run_id": "qa-1", "payload": {"step_id": "launch", "outcome": "passed"}},
    {"type": "evidence", "run_id": "qa-1", "payload": {"caption": "Gallery pictures the change changed (1) or added (0), drawn by Symphony at the QA target, for the design check"}},
    {"type": "verdict.recorded", "payload": {"kind": "code_review", "outcome": "approved"}},
    {"type": "verdict.recorded", "payload": {"kind": "qa", "outcome": "passed"}},
]


class QaPassTest(unittest.TestCase):
    def test_the_pass_is_the_clients_with_the_catalog_as_its_instrument(self):
        self.assertTrue(qa_pass.reached(QA_EVENTS, "hello-app", "macos", "gallery"))
        self.assertFalse(qa_pass.reached(QA_EVENTS, "gallery", "macos", "gallery"))

    def test_a_step_counts_only_on_the_qa_run(self):
        self.assertTrue(qa_pass.step(QA_EVENTS, "launch", "passed"))
        self.assertFalse(qa_pass.step(QA_EVENTS, "launch", "failed"))

    def test_the_gallery_drew_the_pictures_the_change_changed(self):
        self.assertTrue(qa_pass.drew(QA_EVENTS, 1))
        self.assertFalse(qa_pass.drew(QA_EVENTS, 2))

    def test_the_verdict_is_qas_and_is_printed(self):
        with unittest.mock.patch("sys.stdout") as stdout:
            self.assertEqual(qa_pass.main(["q", "verdict"], io.StringIO(json.dumps({"events": QA_EVENTS}))), 0)
        stdout.write.assert_any_call("passed")
        with unittest.mock.patch("sys.stderr"):
            self.assertEqual(qa_pass.main(["q", "verdict"], io.StringIO(json.dumps({"events": QA_EVENTS[:7]}))), 1)
            self.assertEqual(qa_pass.main(["q", "step", "gallery", "passed"], io.StringIO(json.dumps({"events": QA_EVENTS}))), 1)
        self.assertEqual(qa_pass.main(["q", "drew", "1"], io.StringIO(json.dumps({"events": QA_EVENTS}))), 0)


class TicketEventsTest(unittest.TestCase):
    def test_every_page_is_read_from_the_start_until_one_comes_back_empty(self):
        pages = {
            "u?since=0&limit=200": {"events": [{"seq": 1}, {"seq": 2}], "next_since": 2},
            "u?since=2&limit=200": {"events": [{"seq": 3}], "next_since": None},
            "u?since=3&limit=200": {"events": [], "next_since": 3},
        }
        self.assertEqual(ticket_events.all_events("u", pages.__getitem__), [{"seq": 1}, {"seq": 2}, {"seq": 3}])


if __name__ == "__main__":
    unittest.main()
