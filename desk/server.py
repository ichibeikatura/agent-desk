#!/usr/bin/env python3
"""agent-desk のサーバー。zellij のセッションを見て、ブラウザの画面にカードとして渡し、返事をペインに打ち込む。

  python3 server.py [--port 8787]

Mac の中（127.0.0.1）だけで待つ。ほかのウェブページから打ち込まれないよう、
API には起動ごとに作る合言葉（画面の HTML に埋め込む）と、接続先の名前（localhost）を求める。
"""
import argparse, json, os, re, secrets, shutil, subprocess, sys, threading, time
import http.server, urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import diff, launch, store

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")
AGENTS = ("claude", "codex", "agy")
MANAGER = "desk-manager"  # まとめ役のセッション（カードには出さず、会話欄に出す）
MANAGER_HOME = os.path.join(os.path.dirname(HERE), "manager")
HOME = os.path.expanduser("~")
SEARCH = [os.path.join(HOME, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin"]
ENTER_DELAY = 0.3  # 貼り付けのあと Enter まで待つ（zellij-send の実測。早いと Claude Code が Enter を捨てる）
KEYS = {"enter": [13], "esc": [27], "tab": [9], "space": [32], "up": [27, 91, 65], "down": [27, 91, 66],
        **{str(n): [48 + n] for n in range(1, 10)}}


class Problem(Exception):
    pass


def find_command(name):
    for path in [shutil.which(name)] + [os.path.join(d, name) for d in SEARCH]:
        if path and os.access(path, os.X_OK):
            return path
    return None


def zellij_path():
    path = find_command("zellij")
    if not path:
        raise Problem("zellij が見つかりません")
    return path


def zellij(*args, timeout=5):
    done = subprocess.run([zellij_path(), *args], capture_output=True, text=True, timeout=timeout)
    if done.returncode:
        raise Problem("zellij が失敗しました：%s" % (done.stderr.strip() or done.stdout.strip())[:200])
    return done.stdout


class Desk:
    def __init__(self):
        self.events = store.Events()
        self.lock = threading.Lock()  # 打ち込みを1つずつにする
        self.reading = threading.Lock()  # 記録の読み込みを1つずつにする
        self.titles = {}  # 会話記録 → (更新時刻, 題名)

    # ---- zellij ----

    def sessions(self):
        names = []
        for line in zellij("list-sessions", "--no-formatting").splitlines():
            if line.strip() and "EXITED" not in line:
                names.append(line.split()[0])
        return names

    def panes(self, session):
        found = []
        for p in json.loads(zellij("--session", session, "action", "list-panes", "--all", "--json")):
            if p.get("is_plugin") or p.get("exited"):
                continue
            command = p.get("pane_command") or p.get("terminal_command") or ""
            words = command.split()
            agent = os.path.basename(words[0]) if words else ""
            if agent not in AGENTS:
                continue
            program = next((s for s in p.get("program_status") or [] if s.get("app") == "claude-code"), None)
            found.append({"pane": "terminal_%d" % p["id"], "agent": agent, "command": command,
                          "cwd": p.get("pane_cwd") or "", "program": program})
        return found

    def check(self, session, pane):
        """打ち込む先が、今あるエージェントのペインか確かめる。"""
        if session not in self.sessions() or pane not in [p["pane"] for p in self.panes(session)]:
            raise Problem("そのセッションかペインはもうありません")

    def screen(self, session, pane):
        self.check(session, pane)
        text = zellij("--session", session, "action", "dump-screen", "--pane-id", pane)
        lines = []
        for line in text.splitlines():
            line = line.rstrip()
            if line or (lines and lines[-1]):  # 続く空行は1行にまとめる（ペインが縦に長いと空行ばかりになる）
                lines.append(line)
        while lines and not lines[-1]:
            lines.pop()
        return "\n".join(lines[-60:])

    def send(self, session, pane, text, guard=False):
        """本文を打ち込む。guard なら、質問や許可を待っているペインには送らない（まとめ役から送るとき）。"""
        if not text.strip():
            raise Problem("文が空です")
        self.check(session, pane)
        if guard and self.find(session, pane)["state"] in ("asking", "permission"):
            raise Problem("%s は質問か許可の返事を待っています。画面のボタンで本人が答えてください" % session)
        with self.lock:
            zellij("--session", session, "action", "paste", "--pane-id", pane, "--", text)
            time.sleep(ENTER_DELAY)
            zellij("--session", session, "action", "write", "--pane-id", pane, "--", "13")

    def key(self, session, pane, name):
        if name not in KEYS:
            raise Problem("送れないキーです：%s" % name)
        self.check(session, pane)
        with self.lock:
            zellij("--session", session, "action", "write", "--pane-id", pane, "--", *map(str, KEYS[name]))

    # ---- 新しいセッション ----

    def agents(self):
        return [a for a in AGENTS if find_command(a)]

    def folders(self):
        """新しい作業のフォルダの候補：~/Documents/github の下と、今のカードの作業フォルダ。"""
        found = []
        base = os.path.join(HOME, "Documents", "github")
        try:
            found = sorted(os.path.join(base, n) for n in os.listdir(base)
                           if not n.startswith(".") and os.path.isdir(os.path.join(base, n)))
        except OSError:
            pass
        for card in self.cards():
            if card["cwd"] and card["cwd"] not in found:
                found.append(card["cwd"])
        return found

    def free_name(self, cwd):
        stem = re.sub(r"[^A-Za-z0-9_-]", "", os.path.basename(cwd.rstrip("/"))) or "work"
        taken = set(self.sessions())
        n = 0
        while "%s%02d" % (stem, n) in taken:
            n += 1
        return "%s%02d" % (stem[:36], n)

    def new_session(self, cwd, name, agent, message="", remote=True, wait=20):
        """セッションを作ってエージェントを起動する。入力を待つ画面になったら message を送る。"""
        cwd = os.path.realpath(os.path.expanduser(cwd))
        if not os.path.isdir(cwd) or not (cwd + os.sep).startswith(HOME + os.sep):
            raise Problem("ホームの下にあるフォルダを選んでください：%s" % cwd)
        name = name or self.free_name(cwd)
        if not launch.NAME.match(name):
            raise Problem("セッションの名前は英数字と - _ で40字までにしてください")
        if name in self.sessions():
            raise Problem("%s というセッションはもうあります" % name)
        path = find_command(agent) if agent in AGENTS else None
        if not path:
            raise Problem("%s が見つかりません" % agent)
        with self.lock:
            if not launch.create_session(zellij_path(), name) or name not in self.sessions():
                raise Problem("zellij のセッションを作れませんでした")
            out = zellij("--session", name, "run", "--cwd", cwd, "--name", agent, "--",
                         path, *launch.command_for(agent, name, remote)[1:], timeout=10)
            pane = (re.search(r"terminal_\d+", out) or re.search(r"\d+", out))
            pane = pane.group(0) if pane else "terminal_1"
            pane = pane if pane.startswith("terminal_") else "terminal_" + pane
            try:
                zellij("--session", name, "action", "close-pane", "--pane-id", "terminal_0")
            except Problem:
                pass  # 閉じられなくても困らない
        state, sent = None, False
        end = time.time() + wait
        while time.time() < end and not state:
            time.sleep(1)
            try:
                state = launch.screen_state(self.screen(name, pane))
            except (Problem, subprocess.TimeoutExpired):
                pass
        if state == "ready" and message.strip():
            self.send(name, pane, message)
            sent = True
        return {"session": name, "pane": pane, "state": state or "timeout", "sent": sent}

    # ---- まとめ役 ----

    def manager(self):
        if MANAGER not in self.sessions():
            return {"running": False, "turns": []}
        card = next((c for c in self.cards(include_manager=True) if c["session"] == MANAGER), None)
        if not card:
            return {"running": False, "turns": [], "error": "まとめ役のセッションはあるが、Claude Code が動いていません"}
        turns = store.history(card["transcript"], limit=30)["turns"] if card["transcript"] else []
        return {"running": True, "card": card, "turns": list(reversed(turns))}

    def start_manager(self):
        if MANAGER in self.sessions():
            raise Problem("まとめ役はもう動いています")
        return self.new_session(MANAGER_HOME, MANAGER, "claude", remote=True)

    # ---- カード ----

    def title(self, path):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            return ""
        if self.titles.get(path, (0,))[0] != mtime:
            self.titles[path] = (mtime, store.title_of(path))
        return self.titles[path][1]

    def cards(self, include_manager=False):
        with self.reading:
            self.events.refresh()
        cards = []
        for session in self.sessions():
            if session == MANAGER and not include_manager:
                continue
            try:
                panes = self.panes(session)
            except (Problem, ValueError, subprocess.TimeoutExpired):
                continue
            for p in panes:
                card = store.state_of(self.events.of(session, p["pane"]), p["program"])
                cwd = p["cwd"] or card["cwd"]  # 起動したフォルダ（hook の cwd は作業中に移ることがある）
                transcript = card["transcript"] or (store.guess_transcript(cwd) if p["agent"] == "claude" else "")
                card.update(session=session, pane=p["pane"], agent=p["agent"], cwd=cwd, transcript=transcript,
                            guessed=not card["transcript"] and bool(transcript),
                            summary=(p["program"] or {}).get("msg") or "", title=self.title(transcript) if transcript else "")
                cards.append(card)
        return cards

    def find(self, session, pane):
        for card in self.cards(include_manager=session == MANAGER):
            if card["session"] == session and card["pane"] == pane:
                return card
        raise Problem("そのセッションかペインはもうありません")


def short(path):
    home = os.path.expanduser("~")
    return "~" + path[len(home):] if path.startswith(home) else path


class Handler(http.server.BaseHTTPRequestHandler):
    desk, token, port = None, "", 0
    server_version = "agent-desk"

    def log_message(self, *args):
        pass

    def reply(self, status, body, kind="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        host = (self.headers.get("Host") or "").lower()
        if host not in ("127.0.0.1:%d" % self.port, "localhost:%d" % self.port):
            return False  # 別の名前で来たもの（DNS rebinding など）は断る
        if self.path.startswith("/api/"):
            return secrets.compare_digest(self.headers.get("X-Desk-Token") or "", self.token)
        return True

    def do_GET(self):
        if not self.allowed():
            return self.reply(403, {"error": "forbidden"})
        url = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        try:
            if url.path == "/":
                with open(os.path.join(STATIC, "index.html"), encoding="utf-8") as f:
                    page = f.read().replace("{{TOKEN}}", self.token)
                return self.reply(200, page.encode(), "text/html; charset=utf-8")
            if url.path in ("/app.js", "/style.css"):
                with open(os.path.join(STATIC, url.path[1:]), "rb") as f:
                    kind = "text/javascript" if url.path.endswith(".js") else "text/css"
                    return self.reply(200, f.read(), kind + "; charset=utf-8")
            if url.path == "/api/sessions":
                cards = self.desk.cards()
                for c in cards:
                    c["place"] = short(c["cwd"])
                return self.reply(200, {"cards": cards, "now": time.time()})
            if url.path == "/api/screen":
                screen = self.desk.screen(q["s"], q["p"])
                return self.reply(200, {"screen": screen, "options": store.screen_options(screen)})
            if url.path == "/api/history":
                card = self.desk.find(q["s"], q["p"])
                found = store.history(card["transcript"]) if card["transcript"] else {"title": "", "turns": []}
                found["worklogs"] = store.worklogs(card["cwd"]) if card["cwd"] else []
                return self.reply(200, found)
            if url.path == "/api/manager":
                return self.reply(200, self.desk.manager())
            if url.path == "/api/diff":
                card = self.desk.find(q["s"], q["p"])
                try:
                    return self.reply(200, diff.changes(card["cwd"]))
                except diff.NotGit as e:
                    return self.reply(200, {"error": str(e), "files": []})
            if url.path == "/api/new":
                return self.reply(200, {"folders": [short(f) for f in self.desk.folders()], "agents": self.desk.agents()})
            if url.path == "/api/worklog":
                card = self.desk.find(q["s"], q["p"])
                return self.reply(200, {"text": store.worklog(card["cwd"], q["name"])})
            return self.reply(404, {"error": "not found"})
        except (Problem, KeyError, ValueError, OSError, subprocess.TimeoutExpired) as e:
            return self.reply(400, {"error": str(e)})

    def do_POST(self):
        if not self.allowed():
            return self.reply(403, {"error": "forbidden"})
        try:
            given = json.loads(self.rfile.read(min(int(self.headers.get("Content-Length") or 0), 1 << 20)))
            if self.path == "/api/send":
                self.desk.send(given["s"], given["p"], given["text"])
            elif self.path == "/api/key":
                self.desk.key(given["s"], given["p"], given["key"])
            elif self.path == "/api/new":
                return self.reply(200, self.desk.new_session(given["cwd"], given.get("name", ""), given.get("agent", "claude"),
                                                             given.get("message", ""), bool(given.get("remote", True))))
            elif self.path == "/api/manager/start":
                return self.reply(200, self.desk.start_manager())
            else:
                return self.reply(404, {"error": "not found"})
            return self.reply(200, {"ok": True})
        except (Problem, KeyError, ValueError, TypeError, subprocess.TimeoutExpired) as e:
            return self.reply(400, {"error": str(e)})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=int(os.environ.get("AGENT_DESK_PORT", "8787")))
    args = parser.parse_args()
    Handler.desk, Handler.token, Handler.port = Desk(), secrets.token_urlsafe(24), args.port
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("agent-desk: http://localhost:%d/" % args.port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
