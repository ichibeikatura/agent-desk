import http.client, json, os, sys, tempfile, threading, unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hook, server, store

ENV = {"ZELLIJ_SESSION_NAME": "work00", "ZELLIJ_PANE_ID": "1"}


def event(kind, **more):
    data = {"hook_event_name": kind, "session_id": "s1", "transcript_path": "/t.jsonl", "cwd": "/w", **more}
    return hook.record(data, ENV)


class HookTest(unittest.TestCase):
    def test_only_zellij(self):
        self.assertIsNone(hook.record({"hook_event_name": "Stop"}, {}))

    def test_fields(self):
        e = event("PostToolUse", tool_name="Bash", tool_input={"command": "make   test", "description": "x"})
        self.assertEqual((e["session"], e["pane"], e["tool"], e["input"]), ("work00", "terminal_1", "Bash", "make test"))
        q = event("PreToolUse", tool_name="AskUserQuestion", tool_input={"questions": [{"question": "どれ?"}]})
        self.assertEqual(q["questions"], [{"question": "どれ?"}])
        self.assertEqual(event("UserPromptSubmit", prompt="あ" * 2000)["prompt"], "あ" * 1000 + "…")


class StateTest(unittest.TestCase):
    def test_flow(self):
        events = [event("SessionStart"), event("UserPromptSubmit", prompt="直して")]
        self.assertEqual(store.state_of(events)["state"], "working")
        events.append(event("PostToolUse", tool_name="Edit", tool_input={"file_path": "/w/a.py"}))
        self.assertEqual(store.state_of(events)["doing"], "Edit  /w/a.py")
        events.append(event("PermissionRequest", tool_name="Bash", tool_input={"command": "rm x"}))
        card = store.state_of(events)
        self.assertEqual((card["state"], card["permission"]), ("permission", {"tool": "Bash", "input": "rm x"}))
        events.append(event("Notification", notification_type="permission_prompt", message="Claude needs your permission"))
        self.assertEqual(store.state_of(events)["permission"]["tool"], "Bash")  # 同じ許可の知らせで上書きしない
        events.append(event("PostToolUse", tool_name="Bash", tool_input={"command": "rm x"}))
        self.assertIsNone(store.state_of(events)["permission"])
        events.append(event("PreToolUse", tool_name="AskUserQuestion", tool_input={"questions": [{"question": "どれ?"}]}))
        self.assertEqual(store.state_of(events)["state"], "asking")
        events.append(event("Stop", last_assistant_message="直しました"))
        card = store.state_of(events)
        self.assertEqual((card["state"], card["last"], card["question"], card["prompt"]), ("done", "直しました", None, "直して"))

    def test_without_hook(self):
        card = store.state_of([], {"state": "Done", "updated_ms": 5000, "msg": "済み"})
        self.assertEqual((card["state"], card["since"], card["source"]), ("done", 5, "zellij"))
        self.assertEqual(store.state_of([])["state"], "unknown")

    def test_events_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "events.jsonl")
            with open(path, "w") as f:
                for e in (event("UserPromptSubmit", prompt="一"), event("SessionStart"), event("UserPromptSubmit", prompt="二")):
                    f.write(json.dumps(e, ensure_ascii=False) + "\n")
                f.write('{"half')  # 書きかけ
            events = store.Events(path)
            events.refresh()
            self.assertEqual([e.get("prompt") for e in events.of("work00", "terminal_1")], [None, "二"])
            with open(path, "a") as f:
                f.write('": 1}\n')
            events.refresh()
            self.assertEqual(len(events.of("work00", "terminal_1")), 2)


class TranscriptTest(unittest.TestCase):
    def test_history(self):
        lines = [
            {"type": "user", "origin": {"kind": "human"}, "timestamp": "2026-12-23T01:00:00Z", "message": {"content": "直して"}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "見ます"}, {"type": "tool_use", "name": "Bash"}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "content": "ok"}]}},
            {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash"}, {"type": "tool_use", "name": "Edit"}]}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "直しました"}]}},
            {"type": "user", "isMeta": True, "message": {"content": "裏の文"}},
            {"type": "ai-title", "aiTitle": "直す作業"},
            {"type": "user", "origin": {"kind": "human"}, "message": {"content": [{"type": "text", "text": "次"}]}},
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(json.dumps(l, ensure_ascii=False) for l in lines) + "\n")
        self.addCleanup(os.remove, f.name)
        h = store.history(f.name)
        self.assertEqual(h["title"], "直す作業")
        self.assertEqual([t["prompt"] for t in h["turns"]], ["次", "直して"])
        self.assertEqual((h["turns"][1]["tools"], h["turns"][1]["answer"]), ({"Bash": 2, "Edit": 1}, "直しました"))
        self.assertEqual(store.title_of(f.name), "直す作業")

    def test_project_folder(self):
        self.assertTrue(store.project_folder("/Users/me/作業 x").endswith("-Users-me----x"))

    def test_worklog_name(self):
        with self.assertRaises(ValueError):
            store.worklog("/w", "../../etc/passwd")


class ScreenTest(unittest.TestCase):
    def test_options(self):
        screen = "本文\n 1. 箇条書き\n\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and don't ask again\n   3. No\n"
        self.assertEqual(store.screen_options(screen), [{"n": "1", "label": "Yes"}, {"n": "2", "label": "Yes, and don't ask again"},
                                                         {"n": "3", "label": "No"}])
        self.assertEqual(store.screen_options("1. ひとつだけ"), [])


class ServerTest(unittest.TestCase):
    def setUp(self):
        desk = mock.Mock(spec=server.Desk)
        desk.cards.return_value = []
        server.Handler.desk, server.Handler.token = desk, "secret"
        self.httpd = server.http.server.ThreadingHTTPServer(("127.0.0.1", 0), server.Handler)
        server.Handler.port = self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.addCleanup(self.httpd.server_close)
        self.addCleanup(self.httpd.shutdown)
        self.desk = desk

    def ask(self, method, path, headers=None, body=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port)
        c.request(method, path, body=body, headers={"Host": "localhost:%d" % self.port, **(headers or {})})
        r = c.getresponse()
        try:
            return r.status, r.read().decode()
        finally:
            c.close()

    def test_token_and_host(self):
        status, page = self.ask("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn('content="secret"', page)
        self.assertEqual(self.ask("GET", "/api/sessions")[0], 403)
        self.assertEqual(self.ask("GET", "/api/sessions", {"X-Desk-Token": "secret"})[0], 200)
        self.assertEqual(self.ask("GET", "/", {"Host": "evil.example:%d" % self.port})[0], 403)
        self.assertEqual(self.ask("POST", "/api/send", {"X-Desk-Token": "wrong"}, json.dumps({"s": "a", "p": "b", "text": "x"}))[0], 403)
        self.desk.send.assert_not_called()

    def test_send(self):
        status, _ = self.ask("POST", "/api/send", {"X-Desk-Token": "secret"}, json.dumps({"s": "a", "p": "terminal_1", "text": "はい"}))
        self.assertEqual(status, 200)
        self.desk.send.assert_called_once_with("a", "terminal_1", "はい")


class KeyTest(unittest.TestCase):
    def test_keys(self):
        desk = server.Desk()
        with mock.patch.object(desk, "check"), mock.patch.object(server, "zellij") as z:
            desk.key("a", "terminal_2", "2")
            z.assert_called_once_with("--session", "a", "action", "write", "--pane-id", "terminal_2", "--", "50")
            with self.assertRaises(server.Problem):
                desk.key("a", "terminal_2", "rm")


if __name__ == "__main__":
    unittest.main()
