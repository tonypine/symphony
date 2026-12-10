"""Tests of the host end-to-end jobs' scripted model: python3 -I scripts/ci/host-e2e/scripted_model_test.py"""

import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import scripted_model  # noqa: E402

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

    def test_count_tokens_is_answered(self):
        _type, body = self.post({"messages": []}, path="/v1/messages/count_tokens")
        self.assertEqual(json.loads(body), {"input_tokens": 1})


if __name__ == "__main__":
    unittest.main()
