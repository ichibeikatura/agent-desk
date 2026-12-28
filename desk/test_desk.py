import http.client, json, os, shutil, sys, tempfile, threading, unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import datetime, subprocess, time
import claude_info, commands, diff, hook, launch, layout, server, status, store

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
        desk.quit_report.return_value = {}
        desk.sent = mock.Mock(spec=store.Sent)
        desk.sent.read.return_value = {"a": ["前の文"]}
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
        self.desk.sent.add.assert_called_once_with("a", "はい", self.desk.sessions())
        self.desk.send.side_effect = server.Problem("だめ")  # 送れなかった文は覚えない
        self.ask("POST", "/api/send", {"X-Desk-Token": "secret"}, json.dumps({"s": "a", "p": "terminal_1", "text": "いいえ"}))
        self.assertEqual(self.desk.sent.add.call_count, 1)

    def test_reply(self):
        got = json.loads(self.ask("GET", "/api/reply?s=a&p=terminal_1", {"X-Desk-Token": "secret"})[1])
        self.assertEqual((got["sent"], got["phrases"][0]["text"]), (["前の文"], server.RECORD_REQUEST))


class KeyTest(unittest.TestCase):
    def test_keys(self):
        desk = server.Desk()
        with mock.patch.object(desk, "check"), mock.patch.object(server, "zellij") as z:
            desk.key("a", "terminal_2", "2")
            z.assert_called_once_with("--session", "a", "action", "write", "--pane-id", "terminal_2", "--", "50")
            with self.assertRaises(server.Problem):
                desk.key("a", "terminal_2", "rm")


class DiffTest(unittest.TestCase):
    TEXT = """diff --git a/a.py b/a.py
index 1..2 100644
--- a/a.py
+++ b/a.py
@@ -3,3 +3,4 @@ def f():
 keep
-old
+new
+more
 end
diff --git a/b.txt b/b.txt
new file mode 100644
--- /dev/null
+++ b/b.txt
@@ -0,0 +1 @@
+hello
"""

    def test_parse(self):
        files = diff.parse(self.TEXT)
        self.assertEqual([(f["path"], f["status"]) for f in files], [("a.py", "変更"), ("b.txt", "新規")])
        lines = files[0]["hunks"][0]["lines"]
        self.assertEqual([(l["kind"], l["old"], l["new"]) for l in lines],
                         [(" ", 3, 3), ("-", 4, None), ("+", None, 4), ("+", None, 5), (" ", 5, 6)])

    def test_real_repo(self):
        with tempfile.TemporaryDirectory() as d:
            run = lambda *a: subprocess.run(["git", "-C", d, *a], capture_output=True, check=True)
            run("init", "-q", "-b", "main")
            with open(os.path.join(d, "x.txt"), "w") as f:
                f.write("one\n")
            self.assertEqual(diff.changes(d)["files"][0]["status"], "新規（未追加）")  # commit がまだない
            run("add", ".")
            run("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "x")
            with open(os.path.join(d, "x.txt"), "w") as f:
                f.write("two\n")
            found = diff.changes(d)
            self.assertEqual((found["branch"], [l["text"] for l in found["files"][0]["hunks"][0]["lines"]]), ("main", ["one", "two"]))
        with tempfile.TemporaryDirectory() as d, self.assertRaises(diff.NotGit):
            diff.changes(d)


class LaunchTest(unittest.TestCase):
    def test_screen_state(self):
        self.assertEqual(launch.screen_state(" Trust this repository?\n\n ❯ No, exit\n   Yes, I trust this repository"), "trust")
        self.assertEqual(launch.screen_state(" ❯ No, exit\n   Yes, I trust this folder"), "trust")
        self.assertEqual(launch.screen_state("────\n❯ Try \"how does <filepath> work?\"\n────"), "ready")
        self.assertEqual(launch.screen_state("────\n❯\n────"), "ready")
        self.assertIsNone(launch.screen_state("本文\n 1. ❯ のある行"))

    def test_named_session(self):
        """/rename や /branch のあとは、入力欄の上の罫線に名前が入る。"""
        line = "─" * 40
        for before in ("─" * 20 + " あいう ─", "─" * 9 + " /clear (Branch) ─", "長" * 30 + " ─"):
            self.assertEqual(launch.screen_state(before + "\n❯ \n" + line), "ready")
        self.assertIsNone(launch.screen_state(line + "\n  Ask · 動物\n\n  ❯ 1. 犬\n    2. 猫"))

    def test_typed_text(self):
        line = "\x1b[38;5;240m" + "─" * 20 + "\x1b[m"
        box = lambda inside: "本文\n" + line + "\n" + inside + "\n" + line + "\n  ⏵⏵ auto mode on"
        self.assertEqual(launch.typed_text(box("\x1b[m❯\xa0")), "")
        self.assertEqual(launch.typed_text(box("\x1b[m❯\xa0\x1b[mabc 漢")), "abc 漢")
        self.assertEqual(launch.typed_text(box("\x1b[m❯ \x1b[39m\x1b[22m\x1b[2m\x1b[23m誤植を直して")), "")  # 次に打つ文の提案
        self.assertEqual(launch.typed_text(box("❯ \x1b[38;2;10;2;2mabc\x1b[2m薄い\x1b[22mde")), "abcde")
        self.assertIsNone(launch.typed_text(line + "\n  Select model\n  ❯ 1. Default"))

    def test_command(self):
        self.assertEqual(launch.command_for("claude", "w00", True), ["claude", "--remote-control", "w00"])
        self.assertEqual(launch.command_for("claude", "w00", False, "fable", "high"), ["claude", "--model", "fable", "--effort", "high"])
        self.assertNotIn("COLUMNS", launch.client_env())

    def test_new_session_checks(self):
        desk = server.Desk()
        with mock.patch.object(desk, "sessions", return_value=["work00"]):
            with self.assertRaises(server.Problem):
                desk.new_session("/etc", "x")  # ホームの外
            with self.assertRaises(server.Problem):
                desk.new_session("~", "bad name!")
            with self.assertRaises(server.Problem):
                desk.new_session("~", "work00")  # もうある
            self.assertEqual(desk.free_name("/Users/me/work"), "work01")

    def test_panes_are_claude_only(self):
        listed = [{"id": 1, "pane_command": "/opt/homebrew/bin/claude --remote-control w00", "pane_cwd": "/tmp/w"},
                  {"id": 2, "pane_command": "codex"}, {"id": 3, "terminal_command": "agy"}, {"id": 4, "pane_command": "zsh"}, {"id": 5},
                  {"id": 6, "pane_command": "claude", "exited": True}, {"id": 7, "pane_command": "claude", "is_plugin": True}]
        with mock.patch.object(server, "zellij", return_value=json.dumps(listed)):
            panes = server.Desk().panes("w00")
        self.assertEqual([(p["pane"], p["cwd"]) for p in panes], [("terminal_1", "/tmp/w")])

    def test_new_session_runs_claude(self):
        desk = server.Desk()
        with mock.patch.object(desk, "sessions", side_effect=[[], ["w00"]]), mock.patch.object(launch, "create_session", return_value=True), \
                mock.patch.object(server, "find_command", side_effect=lambda name: "/bin/" + name), \
                mock.patch.object(server, "zellij", return_value="terminal_1") as z:
            got = desk.new_session("~", "w00", remote=True, wait=0, model="opus")
        self.assertEqual(z.call_args_list[0].args[-6:], ("--", "/bin/claude", "--remote-control", "w00", "--model", "opus"))
        self.assertEqual(got, {"session": "w00", "pane": "terminal_1", "state": "timeout", "sent": False})

    def test_keys(self):
        desk = server.Desk()
        ten = "Pick\n" + "\n".join("  %s %d. item" % ("❯" if n == 1 else " ", n) for n in range(1, 13))
        with mock.patch.object(desk, "check"), mock.patch.object(desk, "screen", return_value=ten), mock.patch.object(server, "zellij") as z:
            for name in ("left", "backspace", "backtab", "0"):
                desk.key("a", "terminal_1", name)
            desk.char("a", "terminal_1", "x")
            desk.char("a", "terminal_1", "漢")
            self.assertEqual([c.args[7:] for c in z.call_args_list],
                             [("27", "91", "68"), ("127",), ("27", "91", "90"), ("48",), ("120",), ("230", "188", "162")])
            z.reset_mock()
            for bad in ("xy", "", "\r", "\x1b", "\n", None, 3):
                with self.assertRaises(server.Problem):
                    desk.char("a", "terminal_1", bad)
            for bad in ("ctrl-c", "x", "10"):
                with self.assertRaises(server.Problem):
                    desk.key("a", "terminal_1", bad)
            with self.assertRaises(server.Problem):  # 「10」のつもりの 1 で決まるのを防ぐ
                desk.key("a", "terminal_1", "1", typed=True)
            z.assert_not_called()
            desk.key("a", "terminal_1", "2", typed=True)
            desk.key("a", "terminal_1", "1")  # 選択肢のボタンを押したとき
            self.assertEqual(z.call_count, 2)
            box = "─" * 20
            desk.screen.return_value = ten + "\n" + box + "\n❯ \n" + box  # 入力待ちなら、上の本文に番号があっても打てる
            desk.key("a", "terminal_1", "1", typed=True)

    def test_risky_digits(self):
        self.assertEqual(store.risky_digits("  1. a\n  2. b"), set())
        self.assertEqual(store.risky_digits(" 21. b"), {"1", "2"})
        self.assertEqual(store.risky_digits(" 12. 本文\n\n ❯ 1. Yes\n   2. No"), set())

    def test_send_guard(self):
        desk = server.Desk()
        with mock.patch.object(desk, "check"), mock.patch.object(desk, "find", return_value={"state": "permission"}), \
                mock.patch.object(server, "zellij") as z:
            with self.assertRaises(server.Problem):
                desk.send("a", "terminal_1", "はい", guard=True)
            desk.send("a", "terminal_1", "はい")  # 本人が画面から送るときは止めない
            self.assertEqual(z.call_count, 2)


class DayTest(unittest.TestCase):
    def test_day_report(self):
        lines = [{"type": "user", "origin": {"kind": "human"}, "timestamp": "2026-12-22T14:00:00Z", "message": {"content": "昨日"}},
                 {"type": "user", "origin": {"kind": "human"}, "timestamp": "2026-12-23T03:00:00Z", "message": {"content": "今日"}},
                 {"type": "assistant", "message": {"content": [{"type": "text", "text": "済み"}]}}]
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write("\n".join(json.dumps(l, ensure_ascii=False) for l in lines))
        self.addCleanup(os.remove, f.name)
        day = store.local_day("2026-12-23T03:00:00Z")
        t = datetime.datetime(day.year, day.month, day.day, 12).timestamp()
        report = store.day_report([{"t": t, "transcript": f.name, "session": "w00", "cwd": ""}], day)
        self.assertEqual([(r["session"], [x["prompt"] for x in r["turns"]]) for r in report], [("w00", ["今日"])])
        self.assertEqual(store.day_report([], day, [{"transcript": f.name, "session": "now00", "cwd": ""}])[0]["session"], "now00")


class QuitTest(unittest.TestCase):
    def card(self, **kw):
        return {"session": "w00", "pane": "terminal_1", "state": "done", "cwd": "/tmp/w",
                "prompt": "直して", "transcript": "", **kw}

    def test_log_request(self):
        text = server.log_request(time.strptime("2026-12-23", "%Y-%m-%d"))
        self.assertTrue(text.startswith(server.LOG_REQUEST))
        self.assertIn(".zellij-send/worklog-2026-12-23.md", text)
        self.assertIn("CLAUDE.md には書かないで", text)

    def test_log_skip(self):
        desk = server.Desk()
        self.assertEqual(desk.log_skip(self.card()), "")
        self.assertIn("作業ログを書かせたあと", desk.log_skip(self.card(prompt=server.log_request())))
        self.assertIn("作業フォルダ", desk.log_skip(self.card(cwd="")))

    def test_refuses_busy(self):
        desk = server.Desk()
        for state in ("working", "asking", "permission"):
            with mock.patch.object(desk, "sessions", return_value=["w00"]), \
                    mock.patch.object(desk, "cards", return_value=[self.card(state=state)]):
                with self.assertRaises(server.Problem):
                    desk.quit("w00", log=True)
        self.assertEqual(desk.quits, {})

    def test_quit_now(self):
        desk = server.Desk()
        with mock.patch.object(desk, "sessions", return_value=["w00"]), \
                mock.patch.object(desk, "cards", return_value=[self.card(state="working")]), \
                mock.patch.object(desk, "send") as send, mock.patch.object(server, "zellij") as z:
            self.assertEqual(desk.quit("w00", log=False), {"log": False, "skip": ""})
            for _ in range(50):
                if desk.quits["w00"]["end"]:
                    break
                time.sleep(0.05)
        send.assert_not_called()  # 作業中のエージェントには /exit を打ち込まない
        z.assert_called_with("delete-session", "--force", "w00", timeout=10)
        self.assertEqual(desk.quits["w00"]["step"], "終えました")


class StatusTest(unittest.TestCase):
    def test_open_items(self):
        answer = """直しました。

**未確認の点**
- 実機では試していません
- 電池の持ち

| 表 | です |
**commit**：abc123"""
        self.assertEqual(status.open_items(answer), ["実機では試していません", "電池の持ち"])
        self.assertEqual(status.open_items("**未確認**：通知はまだ試していません。"), ["通知はまだ試していません。"])
        self.assertEqual(status.open_items("全部終わりました。"), [])

    def test_due(self):
        at = lambda h, m=0: datetime.datetime(2026, 12, 23, h, m).timestamp()
        self.assertTrue(status.due(at(13, 5), at(9, 30), at(12)))  # 13時を過ぎ、前の要約のあとにやりとりがある
        self.assertFalse(status.due(at(13, 5), at(9, 30), at(9, 0)))  # 新しいやりとりがない
        self.assertFalse(status.due(at(12, 0), at(9, 30), at(11)))  # まだ次の時刻になっていない
        self.assertTrue(status.due(at(8, 0), at(17, 0) - 86400, at(7)))  # 朝早くは前の日の18時が区切り
        self.assertEqual(status.next_slot(at(10)), "13:00")
        self.assertEqual(status.next_slot(at(19)), "明日 9:00")

    def test_collect(self):
        with tempfile.TemporaryDirectory(dir=os.path.expanduser("~/.local/state")) as home:
            repo = os.path.join(home, "repo")
            os.makedirs(os.path.join(repo, ".git"))
            projects = os.path.join(home, "projects", "x")
            os.makedirs(projects)
            now = time.time()
            iso = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isoformat()
            lines = [
                {"type": "user", "timestamp": iso(now - 9 * 86400), "cwd": home, "sessionId": "s1", "message": {"content": "昔"}},
                {"type": "user", "timestamp": iso(now - 600), "cwd": home, "sessionId": "s1", "message": {"content": "直して"}},
                {"type": "assistant", "timestamp": iso(now - 540), "message": {"content": [{"type": "tool_use", "name": "Edit", "input": {"file_path": repo + "/a.py"}},
                                                              {"type": "text", "text": "直しました。\n\n**未確認の点**\n- 実機"}]}},
                {"type": "user", "timestamp": iso(now - 300), "cwd": home, "sessionId": "s1", "message": {"content": "1で"}},
                {"type": "user", "timestamp": iso(now - 200), "isCompactSummary": True, "message": {"content": "要約"}},
            ]
            with open(os.path.join(projects, "s1.jsonl"), "w") as f:
                f.write("\n".join(json.dumps(l, ensure_ascii=False) for l in lines) + "\n")
            j = status.Journal(os.path.join(home, "projects"))
            groups = j.collect([{"t": now - 250, "sid": "s1", "cwd": home, "session": "w00"}], now=now)
            self.assertEqual([g["root"] for g in groups], [repo])  # 触ったファイルのリポジトリに入り、「1で」もその続きになる
            self.assertEqual([t["prompt"] for t in groups[0]["turns"]], ["1で", "直して"])
            self.assertEqual(groups[0]["open"], ["実機"])
            self.assertEqual(groups[0]["turns"][0]["session"], "w00")
            self.assertEqual(round(groups[0]["total"]), 60)  # 頼んでから返事の行までの1分だけ。次に頼むまでの間は本人の時間
            with open(os.path.join(projects, "s1.jsonl"), "a") as f:  # 増えた分だけ読む
                f.write(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "はい"}]}}) + "\n")
            self.assertEqual(j.collect([], now=now)[0]["turns"][0]["answer"], "はい")

    def test_summarize(self):
        groups = [{"place": "~/repo", "name": "repo", "logs": [], "last": 0, "today": 600, "total": 4000,
                   "turns": [{"t": time.time(), "session": "w00", "prompt": "直して", "answer": "直しました", "open": ["実機"]}]}]
        reply = {"is_error": False, "structured_output": {"overall": "全体", "projects": [
            {"place": "~/repo", "now": "直した", "next": ["実機"], "done": []},
            {"place": "~/作り話", "now": "材料にない", "next": [], "done": []}]}}
        run = mock.Mock(return_value=mock.Mock(stdout=json.dumps(reply), stderr=""))
        with tempfile.TemporaryDirectory() as d, mock.patch.object(status, "DIR", d):
            saved = status.summarize(groups, "tidy", "claude", previous={}, run=run)
            self.assertEqual([p["place"] for p in saved["projects"]], ["~/repo"])  # 材料にない場所は捨てる
            self.assertEqual(status.latest()["overall"], "全体")
        words, given = run.call_args[0][0], run.call_args[1]
        self.assertIn("--no-session-persistence", words)
        self.assertEqual(words[words.index("--tools") + 1], "")
        self.assertIn("直して", given["input"])
        self.assertIn("今日 10分、ここ3日で 1時間6分", given["input"])
        self.assertFalse(any(k.startswith("ZELLIJ") for k in given["env"]))
        run.return_value = mock.Mock(stdout="", stderr="ログインしていません")
        with tempfile.TemporaryDirectory() as d, mock.patch.object(status, "DIR", d), self.assertRaises(RuntimeError):
            status.summarize(groups, "update", "claude", previous={}, run=run)


class ClaudeInfoTest(unittest.TestCase):
    def test_no_secrets(self):
        spec = {"type": "http", "url": "https://mcp.example.com/v1?token=SECRET", "headers": {"Authorization": "Bearer SECRET"}}
        self.assertEqual(claude_info.server_kind(spec), "http（mcp.example.com）")
        spec = {"command": "/usr/local/bin/npx", "args": ["--key", "SECRET"], "env": {"API_KEY": "SECRET"}}
        self.assertEqual(claude_info.server_kind(spec), "stdio（npx）")

    def test_read(self):
        with tempfile.TemporaryDirectory() as home:
            claude = os.path.join(home, ".claude")
            os.makedirs(os.path.join(claude, "skills", "ndl"))
            with open(os.path.join(claude, "skills", "ndl", "SKILL.md"), "w") as f:
                f.write("---\nname: ndl\ndescription: >-\n  国会図書館を使う作業。\n  ほかの説明。\n---\n本文")
            with open(os.path.join(claude, "settings.json"), "w") as f:
                json.dump({"model": "opus", "effortLevel": "medium", "hooks": {"Stop": [{"hooks": [{"command": "python3 /x/hook.py"}]}]}}, f)
            with open(os.path.join(home, ".claude.json"), "w") as f:
                json.dump({"mcpServers": {"pw": {"command": "npx", "env": {"K": "SECRET"}}},
                           "skillUsage": {"ndl": {"usageCount": 3, "lastUsedAt": 1000}}}, f)
            with mock.patch.object(claude_info, "HOME", home), mock.patch.object(claude_info, "CLAUDE", claude):
                got = claude_info.Info().read()
        self.assertEqual([(s["name"], s["desc"], s["count"]) for s in got["skills"]], [("ndl", "国会図書館を使う作業。", 3)])
        self.assertEqual(got["mcp"], [{"name": "pw", "kind": "stdio（npx）", "scope": "どこでも", "can": True, "on": True}])
        self.assertEqual(got["hooks"], [{"event": "Stop", "matcher": "", "what": "hook.py"}])
        self.assertNotIn("SECRET", json.dumps(got))


class ClaudeSetTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.claude = os.path.join(self.home, ".claude")
        os.makedirs(os.path.join(self.claude, "skills", "ndl"))
        with open(os.path.join(self.claude, "skills", "ndl", "SKILL.md"), "w") as f:
            f.write("---\nname: ndl\ndescription: 国会図書館。\n---\n")
        self.path = os.path.join(self.claude, "settings.json")
        self.first = {"model": "opus", "autoMode": {"environment": ["日本語 — そのまま"]}, "hooks": {}}
        with open(self.path, "w") as f:
            f.write(json.dumps(self.first, indent=2, ensure_ascii=False) + "\n")
        with open(os.path.join(self.home, ".claude.json"), "w") as f:
            json.dump({"mcpServers": {"pw": {"command": "npx"}}}, f)
        with open(os.path.join(self.claude, "zellij-send-usage.json"), "w") as f:
            json.dump({"rate_limits": {"five_hour": {"used_percentage": 6, "resets_at": 100}}, "cost": {"total_cost_usd": 1}}, f)
        self.patches = [mock.patch.object(claude_info, "HOME", self.home), mock.patch.object(claude_info, "CLAUDE", self.claude),
                        mock.patch.object(claude_info, "BACKUP", os.path.join(self.home, "backup"))]
        for p in self.patches:
            p.start()
        self.info = claude_info.Info()

    def tearDown(self):
        for p in self.patches:
            p.stop()
        shutil.rmtree(self.home)

    def saved(self):
        with open(self.path) as f:
            return f.read()

    def test_usage(self):
        u = self.info.read()["usage"]
        self.assertEqual((u["five_hour"], "seven_day" in u), ({"used": 6, "resets": 100}, False))

    def test_set_and_undo(self):
        self.info.set("effort", "", "high")
        self.info.set("effort", "claude-opus-5-5", "xhigh")
        self.info.set("skill", "ndl", "off")
        got = self.info.set("mcp", "pw", False)
        s = json.loads(self.saved())
        self.assertEqual((s["effortLevel"], s["modelSettings"], s["skillOverrides"], s["deniedMcpServers"]),
                         ("high", {"claude-opus-5-5": {"effortLevel": "xhigh"}}, {"ndl": "off"}, [{"serverName": "pw"}]))
        self.assertEqual((got["skills"][0]["state"], got["mcp"][0]["on"]), ("off", False))
        self.assertIn("日本語 — そのまま", self.saved())  # 書き方はそのまま（日本語をエスケープしない）
        self.assertTrue(self.saved().endswith("}\n"))
        self.info.set("effort", "", "")
        self.info.set("effort", "claude-opus-5-5", "")
        self.info.set("skill", "ndl", "on")
        self.info.set("mcp", "pw", True)
        self.assertEqual(json.loads(self.saved()), self.first)  # 戻すと元どおり
        snap = self.info.model_snapshot()
        self.info.set("model", "", "sonnet")
        self.info.set("effort", "claude-opus-5-5", "high")
        self.assertTrue(self.info.restore_models(snap))  # /model・/effort が書いた分だけを戻す
        self.assertFalse(self.info.restore_models(snap))
        self.assertEqual(json.loads(self.saved()), self.first)
        self.assertEqual(len(os.listdir(os.path.join(self.home, "backup"))) >= 1, True)

    def test_refuses(self):
        for part, name, value in [("effort", "", "huge"), ("model", "", "gpt"), ("skill", "nothing", "off"),
                                  ("skill", "ndl", "maybe"), ("mcp", "nothing", False), ("plugin", "x@y", True), ("hooks", "", "")]:
            with self.assertRaises(ValueError):
                self.info.set(part, name, value)
        self.assertEqual(json.loads(self.saved()), self.first)


class ManagerPrefsTest(unittest.TestCase):
    def test_save_and_refuse(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(server, "MANAGER_PREFS", os.path.join(d, "m.json")):
            fake = mock.Mock()
            fake.info.read.return_value = {"choices": {"models": ["opus", "fable"]}}
            fake.manager_prefs = lambda: server.Desk.manager_prefs(fake)
            fake.check_prefs = lambda m, e: server.Desk.check_prefs(fake, m, e)
            fake.sessions.return_value = []
            self.assertEqual(fake.manager_prefs(), {"model": "", "effort": ""})
            self.assertEqual(server.Desk.set_manager_prefs(fake, "fable", "xhigh"),
                             {"model": "fable", "effort": "xhigh", "applied": False, "note": ""})
            fake.sessions.return_value = [server.MANAGER]
            fake.cards.return_value = [{"session": server.MANAGER, "pane": "terminal_1", "state": "working"}]
            self.assertIn("答えている途中", server.Desk.set_manager_prefs(fake, "opus", "xhigh")["note"])
            fake.type_commands.assert_not_called()
            fake.cards.return_value = [{"session": server.MANAGER, "pane": "terminal_1", "state": "idle"}]
            fake.type_commands.return_value = (["/model fable"], [])
            got = server.Desk.set_manager_prefs(fake, "fable", "xhigh")
            fake.type_commands.assert_called_once_with(server.MANAGER, "terminal_1", ["/model fable"])
            self.assertTrue(got["applied"])
            for model, effort in [("gpt", ""), ("", "huge")]:
                with self.assertRaises(server.Problem):
                    server.Desk.set_manager_prefs(fake, model, effort)
            self.assertEqual(fake.manager_prefs(), {"model": "fable", "effort": "xhigh"})

    def test_model_in(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write('{"message":{"model":"claude-opus-5-5"}}\n{"message":{"model":"<synthetic>"}}\n{"message":{"model":"claude-fable-5-2"}}\n')
        self.assertEqual(server.model_in(f.name), "claude-fable-5-2")
        os.remove(f.name)


class CommandTest(unittest.TestCase):
    INFO = {"skills": [{"name": "ndl", "desc": "本を探す", "from": "自分の", "state": "on", "count": 25, "call": True},
                       {"name": "quiet", "desc": "", "from": "自分の", "state": "on", "count": 9, "call": False},
                       {"name": "gone", "desc": "", "from": "自分の", "state": "off", "count": 9, "call": True},
                       {"name": "verify", "desc": "同じ名前", "from": "自分の", "state": "on", "count": 0, "call": True}],
            "plugins": [], "off": ["gone"]}

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        for target, value in (("USED", os.path.join(self.root, "state", "commands.json")), ("HOME", self.root)):
            patch = mock.patch.object(commands, target, value)
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(commands.claude_info, "CLAUDE", os.path.join(self.root, ".claude"))
        patch.start()
        self.addCleanup(patch.stop)
        self.put(".claude/commands/mine.md", "---\ndescription: 自作\n---\n本文")
        self.put("repo/.git/x", "")
        self.put("repo/.claude/skills/deep/SKILL.md", "---\nname: deep\ndescription: 深い\n---\n")
        self.put("repo/.claude/skills/hidden/SKILL.md", "---\nname: hidden\nuser-invocable: false\n---\n")
        self.put("repo/sub/.claude/commands/fix.md", "直す")
        self.put(".claude/commands/bad name.md", "")

    def put(self, path, text):
        path = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def test_catalog(self):
        found = commands.catalog(self.INFO, os.path.join(self.root, "repo", "sub"))
        names = [c["name"] for c in found]
        self.assertEqual(names[0], "ndl")  # よく使うものが上
        self.assertEqual(len(names), len(set(names)))
        for name in ("deep", "fix", "mine", "clear", "mcp"):
            self.assertIn(name, names)
        for name in ("hidden", "quiet", "gone", "bad name"):
            self.assertNotIn(name, names)
        self.assertEqual(next(c for c in found if c["name"] == "verify")["from"], "")  # 組み込みが先
        self.assertNotIn("deep", [c["name"] for c in commands.catalog(self.INFO, self.root)])
        for _ in range(30):
            commands.note_used("mcp")
        self.assertEqual(commands.catalog(self.INFO, "")[0]["name"], "mcp")

    def desk(self, state="done", typed=""):
        desk = server.Desk()
        for name, value in (("find", {"state": state, "cwd": ""}), ("send", None)):
            patch = mock.patch.object(desk, name, return_value=value)
            patch.start()
            self.addCleanup(patch.stop)
        desk.info = mock.Mock()
        desk.info.read.return_value = self.INFO
        screen = "本文" if typed is None else "────\n❯ %s\n────" % typed
        patch = mock.patch.object(server, "zellij", return_value=screen)
        patch.start()
        self.addCleanup(patch.stop)
        return desk

    def test_kinds(self):
        desk = self.desk()
        do = lambda name, **kw: desk.command("a", "terminal_1", name, **kw)
        self.assertEqual([do(n)["do"] for n in ("/model", "effort", "usage", "status", "exit")], ["model", "effort", "usage", "usage", "quit"])
        self.assertEqual(do("ndl"), {"do": "write", "text": "/ndl "})
        self.assertEqual(do("mcp add x"), {"do": "write", "text": "/mcp add x"})
        self.assertEqual(do("clear")["do"], "confirm")
        desk.send.assert_not_called()
        self.assertEqual(do("clear", confirmed=True)["do"], "sent")
        self.assertEqual(do("mcp")["do"], "live")
        self.assertEqual(do("/unknown-one")["do"], "live")
        self.assertEqual([c.args[2] for c in desk.send.call_args_list], ["/clear", "/mcp", "/unknown-one"])
        self.assertEqual(commands.used()["mcp"]["count"], 2)

    def test_refuses(self):
        for given, name in [({"state": "working"}, "mcp"), ({"state": "asking"}, "compact"), ({"state": "permission"}, "x"),
                            ({"typed": None}, "mcp"), ({"typed": "書きかけ"}, "mcp"), ({}, ""), ({}, "a;b"), ({}, "../x")]:
            desk = self.desk(**given)
            with self.assertRaises(server.Problem):
                desk.command("a", "terminal_1", name)
            desk.send.assert_not_called()
        self.assertEqual(self.desk("working").command("a", "terminal_1", "ndl")["do"], "write")  # 書くだけなら、作業中でもよい

    def test_long_arguments(self):
        desk = server.Desk()
        with mock.patch.object(desk, "check"), mock.patch.object(server, "zellij") as z, mock.patch.object(server.time, "sleep"):
            typed = lambda text: (z.reset_mock(), desk.send("a", "terminal_1", text), [(c.args[3], c.args[-1]) for c in z.call_args_list])[-1]
            self.assertEqual(typed("/ndl 短い"), [("paste", "/ndl 短い"), ("write", "13")])
            self.assertEqual(typed("/ndl " + "長" * 400), [("write-chars", "/ndl "), ("paste", "長" * 400), ("write", "13")])
            self.assertEqual(typed("/ndl a\nb\nc\nd"), [("write-chars", "/ndl "), ("paste", "a\nb\nc\nd"), ("write", "13")])
            self.assertEqual(typed("ふつうの" + "長" * 400)[0][0], "paste")
            self.assertEqual(typed("/Users/me/a.txt を見て" + "長" * 400)[0][0], "paste")
            z.reset_mock()
            for text in ("/model opus", " /effort high", "/model"):  # 全体の既定まで変わる
                with self.assertRaises(server.Problem):
                    desk.send("a", "terminal_1", text)
            z.assert_not_called()
            desk.send("a", "terminal_1", "/model opus", chosen=True)
            self.assertEqual(z.call_count, 2)


class LayoutTest(unittest.TestCase):
    """幅 40 桁のペインで、境目の場合を確かめる（zellij-send のテストから移した）。"""
    def join(self, *lines, rule="─" * 40):
        return layout.joined("\n".join(lines + (rule,))).split("\n")[:-1]

    def test_english(self):
        self.assertEqual(self.join("⏺ The quick brown fox and the lazy dog", "  jumps over the fence."),
                         ["⏺ The quick brown fox and the lazy dog jumps over the fence."])
        self.assertEqual(self.join("  Short line.", "  Next line."), ["  Short line.", "  Next line."])
        self.assertEqual(self.join("  https://example.com/aaaaaaaaaaaaaaaaaaaaa", "  bbbb/cc"), ["  https://example.com/aaaaaaaaaaaaaaaaaaaaabbbb/cc"])
        other = ["  The quick brown fox and the lazy dogs", "    jumps over the fence."]
        self.assertEqual(self.join(*other), other)

    def test_japanese(self):
        for line in ("  " + "あ" * 19, "  " + "あ" * 18 + "a"):  # 40 桁と、全角が入らない 39 桁
            self.assertEqual(self.join(line, "  いう", "  えお"), [line + "いう", "  えお"])
            self.assertEqual(self.join(line, "  いう", rule="─" * 29 + " 名前つき ─"), [line + "いう"])
        self.assertEqual(self.join("  " + "あ" * 10, "  いう"), ["  " + "あ" * 10, "  いう"])

    def test_diff(self):
        # 33 桁（40 − 7）で切れる。続きの行は行番号の欄が空白で、記号が付け直される
        self.assertEqual(self.join("   12 -" + "a" * 26, "      -bc", "   13  d"), ["   12 -" + "a" * 26 + "bc", "   13  d"])
        self.assertEqual(self.join("   12 +" + "a" * 25, "      +bc"), ["   12 +" + "a" * 25 + " bc"])  # 削られた空白を戻す
        self.assertEqual(self.join("   12 +" + "a" * 25, "      +あ"), ["   12 +" + "a" * 25 + "あ"])  # 全角が入らずに余った1桁
        self.assertEqual(self.join("   12 -" + "a" * 26, "      +bc"), ["   12 -" + "a" * 26, "      +bc"])

    def test_leaves_others(self):
        full = "  " + "あ" * 19
        for after in ("  │ いう │", "  ⎿  いう", "  ❯ いう", ""):
            self.assertEqual(self.join(full, after), [full, after])
        self.assertEqual(layout.joined(full + "\n  いう"), full + "\n  いう")  # 罫線がなければ幅が判らない

    def test_margin(self):
        self.assertEqual(layout.readable("⏺ 一\n  二\n    三", True), "⏺ 一\n二\n  三")
        ask = " ❯ 1. はい\n   2. いいえ"
        self.assertEqual(layout.readable(ask, False), ask)


class SizeTest(unittest.TestCase):
    def test_size_file(self):
        with tempfile.NamedTemporaryFile("w+") as f, mock.patch.object(launch, "SIZE_FILE", f.name):
            for text, size in (("", launch.SIZE), ("200x90\n", (200, 90)), ("おおきく", launch.SIZE), ("0x0", launch.SIZE)):
                f.seek(0); f.truncate(); f.write(text); f.flush()
                self.assertEqual(launch.session_size(), size)

    def test_extent(self):
        pane = {"is_plugin": False, "is_floating": False, "pane_x": 0, "pane_y": 1, "pane_columns": 100, "pane_rows": 28}
        plugin = {**pane, "is_plugin": True, "pane_y": 13, "pane_rows": 240}
        self.assertEqual(launch.extent([pane, plugin, {**pane, "is_floating": True, "pane_rows": 90}]), (100, 29))
        self.assertIsNone(launch.extent([plugin]))
        self.assertTrue(launch.shrunk((100, 29), (320, 500)))
        self.assertFalse(launch.shrunk((320, 499), (320, 500)))
        self.assertFalse(launch.shrunk(None, (320, 500)))

    def test_clients(self):
        head = "CLIENT_ID  ZELLIJ_PANE_ID RUNNING_COMMAND\n"
        self.assertEqual([launch.clients(head), launch.clients(head + "1  terminal_0  claude\n"), launch.clients(""), launch.clients("Session 'x' not found.")],
                         [0, 1, None, None])

    def restore(self, clients, after=(320, 499), quits=None):
        """広げようとした回数。3回続けて頼む。"""
        desk = server.Desk()
        desk.extents["a"], desk.quits = (100, 29), quits or {}
        def grow(*_):
            desk.extents["a"] = after
        with mock.patch.object(server, "zellij", return_value=clients), mock.patch.object(server, "zellij_path", return_value="zellij"), \
                mock.patch.object(desk, "panes"), mock.patch.object(server, "WIDEN_EVERY", 0), mock.patch.object(launch, "session_size", return_value=(320, 500)), \
                mock.patch.object(launch, "widen_session", side_effect=grow) as widen:
            for _ in range(3):
                thread = desk.restore_size("a")
                if thread:
                    thread.join(5)
        return widen.call_count

    def test_restore(self):
        head = "CLIENT_ID  ZELLIJ_PANE_ID RUNNING_COMMAND\n"
        self.assertEqual(self.restore(head), 1)
        self.assertEqual(self.restore(head, after=(100, 29)), 1)  # 広げても変わらないなら、繰り返さない
        self.assertEqual(self.restore(head + "1  terminal_0  claude\n"), 0)  # 端末がつながっている
        self.assertEqual(self.restore(""), 0)  # 読めなかったのを0件と読まない
        self.assertEqual(self.restore(head, quits={"a": {"end": 0}}), 0)  # 終える途中


class SentTest(unittest.TestCase):
    def test_sent(self):
        root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, root)
        sent = store.Sent(os.path.join(root, "x", "sent.json"))
        self.assertEqual(sent.read(), {})
        for text in ("一", "二", "一"):
            sent.add("a", text, ["a", "b"])
        self.assertEqual(sent.read(), {"a": ["一", "二"]})
        self.assertEqual(os.stat(sent.path).st_mode & 0o777, 0o600)
        for i in range(60):
            sent.add("b", str(i), ["b"])  # a はもうない
        self.assertEqual((list(sent.read()), len(sent.read()["b"]), sent.read()["b"][0]), (["b"], 50, "59"))

    def test_still(self):
        card = {"state": "working", "transcript": ""}
        self.assertEqual(store.still_since(card, [{"t": 1000}], 1100), 0)
        self.assertEqual(store.still_since(card, [{"t": 1000}], 1300), 1000)
        self.assertEqual(store.still_since(card, [], 1300), 0)  # 記録がなければ言わない
        self.assertEqual(store.still_since({**card, "state": "done"}, [{"t": 1000}], 9000), 0)
        with tempfile.NamedTemporaryFile() as f:
            os.utime(f.name, (1250, 1250))
            self.assertEqual(store.still_since({**card, "transcript": f.name}, [{"t": 1000}], 1300), 0)


class SessionPrefsTest(unittest.TestCase):
    def fake(self, state="idle"):
        fake = mock.Mock()
        fake.info.read.return_value = {"model": "opus", "choices": {"models": ["opus", "sonnet"]}}
        fake.check_prefs = lambda m, e: server.Desk.check_prefs(fake, m, e)
        fake.find.return_value = {"session": "w00", "pane": "terminal_1", "state": state}
        fake.type_commands.return_value = (["x"], [])
        return fake

    def test_types_one_command(self):
        for part, value, command in [("model", "sonnet", "/model sonnet"), ("model", "", "/model opus"),
                                     ("effort", "xhigh", "/effort xhigh"), ("effort", "", "/effort auto")]:
            fake = self.fake()
            got = server.Desk.set_session_prefs(fake, "w00", "terminal_1", part, value)
            fake.type_commands.assert_called_once_with("w00", "terminal_1", [command])
            self.assertTrue(got["applied"])

    def test_refuses(self):
        for fake, part, value in [(self.fake(state="working"), "model", "sonnet"), (self.fake(state="permission"), "effort", "high"),
                                  (self.fake(), "model", "gpt"), (self.fake(), "effort", "huge"), (self.fake(), "mode", "plan")]:
            with self.assertRaises(server.Problem):
                server.Desk.set_session_prefs(fake, "w00", "terminal_1", part, value)
            fake.type_commands.assert_not_called()


class ManagerApplyTest(unittest.TestCase):
    def test_commands(self):
        none = {"model": "", "effort": ""}
        self.assertEqual(server.prefs_commands(none, {"model": "sonnet", "effort": "high"}), ["/model sonnet", "/effort high"])
        self.assertEqual(server.prefs_commands({"model": "sonnet", "effort": "high"}, none, "opus"), ["/model opus", "/effort auto"])
        self.assertEqual(server.prefs_commands({"model": "sonnet", "effort": ""}, none), ["/model default"])
        self.assertEqual(server.prefs_commands(none, none), [])

    def test_type_cancels_dialog_and_restores(self):
        ready = "─" * 20 + "\n❯ \n" + "─" * 20
        dialog = "  Switch to Fable 5.2?\n  ❯ No, keep my current model\n  enter to confirm · esc to cancel"
        fake = mock.Mock()
        fake.screen.side_effect = [dialog, ready]
        fake.info.model_snapshot.return_value = {"model": "opus"}
        fake.info.restore_models.return_value = True
        with mock.patch.object(server, "COMMAND_GAP", 0), mock.patch.object(server.time, "sleep"):
            done, notes = server.Desk.type_commands(fake, "desk-manager", "terminal_1", ["/model fable", "/effort high"])
        self.assertEqual(done, ["/effort high"])
        fake.key.assert_called_once_with("desk-manager", "terminal_1", "esc")
        self.assertIn("Switch to Fable 5.2?", notes[0])
        fake.info.restore_models.assert_called_once_with({"model": "opus"})
        self.assertIn("元に戻しました", notes[-1])


if __name__ == "__main__":
    unittest.main()
