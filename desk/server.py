#!/usr/bin/env python3
"""agent-desk のサーバー。zellij のセッションを見て、ブラウザの画面にカードとして渡し、返事をペインに打ち込む。

  python3 server.py [--port 8787]

Mac の中（127.0.0.1）だけで待つ。ほかのウェブページから打ち込まれないよう、
API には起動ごとに作る合言葉（画面の HTML に埋め込む）と、接続先の名前（localhost）を求める。
"""
import argparse, json, os, re, secrets, shutil, subprocess, sys, threading, time
import http.server, urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import store

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")
AGENTS = ("claude", "codex", "agy")
ENTER_DELAY = 0.3  # 貼り付けのあと Enter まで待つ（zellij-send の実測。早いと Claude Code が Enter を捨てる）
KEYS = {"enter": [13], "esc": [27], "tab": [9], "space": [32], "up": [27, 91, 65], "down": [27, 91, 66],
        **{str(n): [48 + n] for n in range(1, 10)}}


class Problem(Exception):
    pass


def zellij_path():
    for path in (shutil.which("zellij"), "/opt/homebrew/bin/zellij", "/usr/local/bin/zellij"):
        if path and os.access(path, os.X_OK):
            return path
    raise Problem("zellij が見つかりません")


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

    def send(self, session, pane, text):
        if not text.strip():
            raise Problem("文が空です")
        self.check(session, pane)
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

    # ---- カード ----

    def title(self, path):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            return ""
        if self.titles.get(path, (0,))[0] != mtime:
            self.titles[path] = (mtime, store.title_of(path))
        return self.titles[path][1]

    def cards(self):
        with self.reading:
            self.events.refresh()
        cards = []
        for session in self.sessions():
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
        for card in self.cards():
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
