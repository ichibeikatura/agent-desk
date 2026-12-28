#!/usr/bin/env python3
"""agent-desk のサーバー。zellij のセッションを見て、ブラウザの画面にカードとして渡し、返事をペインに打ち込む。

  python3 server.py [--port 8787]

Mac の中（127.0.0.1）だけで待つ。ほかのウェブページから打ち込まれないよう、
API には起動ごとに作る合言葉（画面の HTML に埋め込む）と、接続先の名前（localhost）を求める。
"""
import argparse, json, os, re, secrets, shutil, subprocess, sys, threading, time
import http.server, urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claude_info, commands, diff, launch, layout, status, store

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")
AGENT = "claude"  # 相手にするのは Claude Code だけ
MANAGER = "desk-manager"  # まとめ役のセッション（カードには出さず、会話欄に出す）
MANAGER_HOME = os.path.join(os.path.dirname(HERE), "manager")
BUSY = ("working", "asking", "permission")  # この間は /model・/effort を打ち込まない
COMMAND_GAP = 1.5  # /model と /effort を続けて打ち込むときの間
MANAGER_PREFS = os.path.expanduser("~/.local/state/agent-desk/manager.json")  # 会話の相手を起動するときのモデルと考える深さ
HOME = os.path.expanduser("~")
SEARCH = [os.path.join(HOME, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin"]
ENTER_DELAY = 0.3  # 貼り付けのあと Enter まで待つ（zellij-send の実測。早いと Claude Code が Enter を捨てる）
WIDEN_EVERY = 10  # 縮んだセッションを調べる間（秒）
IDLE_STOP = 600  # 画面からの問い合わせがこれだけ（秒）途絶えたら、サーバーは自分で止まる
QUIT_LOG_WAIT = 180  # 終える前に書かせた作業ログを待つ上限（zellij-send-quit-log-timeout と同じ）
EXIT_WAIT = 10  # /exit のあとエージェントが落ちるのを待つ上限（zellij-send-quit-timeout と同じ）
LOG_FILE = ".zellij-send/worklog-%Y-%m-%d.md"  # zellij-send-progress-log-file と同じ
# 決定事項の記録を頼む文（zellij-send の s と同じ文）。追記だと、頼むたびに CLAUDE.md が伸びて文脈を食うので、更新として頼む
RECORD_REQUEST = ("ここまでの作業で決まった恒久的なこと（動かせない制約・設計判断とその理由・禁止事項）だけを CLAUDE.md に反映して。"
                  "追記ではなく更新として扱うこと: 既存の記述と重なる内容はその箇所を書き直してまとめ、古くなった記述は消す。"
                  "作業の経過・やったことの時系列・TODO の消化記録は書かない。")
LOG_REQUEST = "ここまでの作業ログ（やったこと・途中の判断・未解決の点）を "
# 数字はキー1つで `write` し、Enter を足さない（zellij-send の実測、2026-12-15、Claude Code v2.1.347 / zellij 0.46.1）：
#   Bash の許可・AskUserQuestion の単一選択はその番号で確定、複数選択はチェックの切り替え。
#   `paste` + Enter の数字は、選択ではなく会話への入力か自由入力の答えになる。
LONG_COMMAND = re.compile(r"^(/[A-Za-z0-9][\w:.-]*)\s+(\S.*)$", re.S)
OWN_CHOICE = re.compile(r"^/(model|effort)(\s|$)")  # 打つと全体の既定まで変わるので、画面の選択から変えてもらう
KEYS = {"enter": [13], "esc": [27], "tab": [9], "backtab": [27, 91, 90], "space": [32], "backspace": [127],
        "up": [27, 91, 65], "down": [27, 91, 66], "right": [27, 91, 67], "left": [27, 91, 68],
        **{str(n): [48 + n] for n in range(10)}}


class Problem(Exception):
    pass


def log_request(day=None):
    """終える前に Claude Code に送る作業ログの依頼（zellij-send の Q と同じ文）。"""
    return ("%s%s に書いて。ファイルが無ければ作り、あれば末尾に足す。CLAUDE.md には書かないで。"
            % (LOG_REQUEST, time.strftime(LOG_FILE, day or time.localtime())))


def prefs_commands(before, after, general_model=""):
    """会話の相手の設定が変わったときに打ち込む /model・/effort。空は「Claude の設定どおり」：
    モデルは settings.json の model（無ければ default）、考える深さは auto（そのモデルの既定）に戻す。"""
    commands = []
    if before["model"] != after["model"]:
        commands.append("/model " + (after["model"] or general_model or "default"))
    if before["effort"] != after["effort"]:
        commands.append("/effort " + (after["effort"] or "auto"))
    return commands


def model_in(transcript, tail=512 * 1024):
    """記録の最後の返事を書いたモデル（いま実際に動いているもの）。"""
    try:
        with open(transcript, "rb") as f:
            f.seek(max(0, os.path.getsize(transcript) - tail))
            found = re.findall(rb'"model":"(claude-[^"]+)"', f.read())
    except OSError:
        return ""
    return found[-1].decode() if found else ""


def mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return None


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
        self.sent = store.Sent()
        self.lock = threading.Lock()  # 打ち込みを1つずつにする
        self.reading = threading.Lock()  # 記録の読み込みを1つずつにする
        self.titles = {}  # 会話記録 → (更新時刻, 題名)
        self.models = {}  # 会話記録 → (更新時刻, 最後の返事を書いたモデル)
        self.quits = {}  # セッション → 終える途中の様子 {step, error, end}
        self.quit_lock = threading.Lock()
        self.extents = {}  # セッション → 端末ペインの範囲（桁, 行）
        self.widened = {}  # セッション → 広げようとしたあとの範囲（同じままなら、広げても変わらないので繰り返さない）
        self.widening = {}  # セッション → 最後に広げるか調べた時刻
        self.journal = status.Journal()
        self.info = claude_info.Info()
        self.summary = {"running": False, "error": "", "mode": ""}
        self.collected = (0, [])  # (集めた時刻, 作業フォルダごと)

    # ---- zellij ----

    def sessions(self):
        names = []
        for line in zellij("list-sessions", "--no-formatting").splitlines():
            if line.strip() and "EXITED" not in line:
                names.append(line.split()[0])
        return names

    def panes(self, session):
        found = []
        all_panes = json.loads(zellij("--session", session, "action", "list-panes", "--all", "--json"))
        self.extents[session] = launch.extent(all_panes)
        for p in all_panes:
            if p.get("is_plugin") or p.get("exited"):
                continue
            command = p.get("pane_command") or p.get("terminal_command") or ""
            words = command.split()
            if not words or os.path.basename(words[0]) != AGENT:
                continue
            program = next((s for s in p.get("program_status") or [] if s.get("app") == "claude-code"), None)
            found.append({"pane": "terminal_%d" % p["id"], "command": command,
                          "cwd": p.get("pane_cwd") or "", "program": program})
        return found

    def restore_size(self, session):
        """端末でつないで縮んだままのセッションを、端末がつながっていなければ裏で広げ直す。"""
        size, now = launch.session_size(), self.extents.get(session)
        quit = self.quits.get(session)
        if (not launch.shrunk(now, size) or now == self.widened.get(session) or (quit and not quit["end"])
                or time.time() - self.widening.get(session, 0) < WIDEN_EVERY):
            return None
        self.widening[session] = time.time()

        def run():
            try:
                if launch.clients(zellij("--session", session, "action", "list-clients")) != 0:
                    return
                def wide():
                    self.panes(session)
                    return not launch.shrunk(self.extents[session], size)
                launch.widen_session(zellij_path(), session, size, wide)
                wide()
                self.widened[session] = self.extents[session]
            except (Problem, OSError, ValueError, subprocess.TimeoutExpired):
                pass  # 広げられなくても困らない。次の問い合わせでまた調べる

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread

    def check(self, session, pane):
        """打ち込む先が、今あるエージェントのペインか確かめる。"""
        if session not in self.sessions() or pane not in [p["pane"] for p in self.panes(session)]:
            raise Problem("そのセッションかペインはもうありません")

    def screen(self, session, pane, keep=60):
        self.check(session, pane)
        text = zellij("--session", session, "action", "dump-screen", "--pane-id", pane)
        lines = []
        for line in text.splitlines():
            line = line.rstrip()
            if line or (lines and lines[-1]):  # 続く空行は1行にまとめる（ペインが縦に長いと空行ばかりになる）
                lines.append(line)
        while lines and not lines[-1]:
            lines.pop()
        return "\n".join(lines[-keep:])

    def send(self, session, pane, text, guard=False, chosen=False):
        """本文を打ち込む。guard なら、質問や許可を待っているペインには送らない（まとめ役から送るとき）。
        chosen は、画面で選んだモデルか考える深さ（打ったあと全体の設定を戻す type_commands だけが渡す）。"""
        if not text.strip():
            raise Problem("文が空です")
        own = OWN_CHOICE.match(text.strip())
        if own and not chosen:
            raise Problem("/%s は全体の既定まで変わるので、打ち込んでいません。画面の「%s」から選んでください"
                          % (own.group(1), {"model": "モデル", "effort": "考える深さ"}[own.group(1)]))
        self.check(session, pane)
        if guard and self.find(session, pane)["state"] in ("asking", "permission"):
            raise Problem("%s は質問か許可の返事を待っています。画面のボタンで本人が答えてください" % session)
        # 長い文や行の多い文は、貼り付けると `[Pasted text #1]` に畳まれる（2026-12-29 実測、Claude Code v2.1.358：
        # 英字 825 字までと 4 行までは畳まれず、826 字か 5 行から畳まれる。日本語は 300 字で畳まれず 825 字で畳まれた）。
        # `/名前 引数` を丸ごと貼って畳まれると、命令にならず、ただの文として AI に渡る。`/名前 ` をキーとして打ち、
        # 引数だけを貼れば、畳まれても命令として動く（スキルも同じ）
        command = LONG_COMMAND.match(text)
        with self.lock:
            if command and (len(text) > 300 or text.count("\n") > 2):
                zellij("--session", session, "action", "write-chars", "--pane-id", pane, "--", command.group(1) + " ")
                time.sleep(ENTER_DELAY)
                text = command.group(2)
            zellij("--session", session, "action", "paste", "--pane-id", pane, "--", text)
            time.sleep(ENTER_DELAY)
            zellij("--session", session, "action", "write", "--pane-id", pane, "--", "13")

    def key(self, session, pane, name, typed=False):
        """名前の付いたキーを1つ届ける。typed は、直接操作で本人が打ったもの（選択肢のボタンを押したのではない）。
        数字は押した瞬間に決まるので、「10」のつもりの 1 で 1 番に決まる一覧では、打った数字を断る。"""
        if name not in KEYS:
            raise Problem("送れないキーです：%s" % name)
        if typed and name.isdigit():
            screen = self.screen(session, pane)
            if launch.screen_state(screen) != "ready" and name in store.risky_digits(screen):
                raise Problem("10 番以降もある一覧なので、%s は届けていません（押した瞬間に %s 番に決まるため）。↑ ↓ と Enter で選んでください" % (name, name))
        self.write(session, pane, KEYS[name])

    def char(self, session, pane, text):
        """直接操作で打った文字を1つ届ける（日本語も）。改行や制御文字は受けない。"""
        if not isinstance(text, str) or len(text) != 1 or not text.isprintable():
            raise Problem("届けられるのは、文字1つずつです")
        self.write(session, pane, text.encode())

    def write(self, session, pane, data):
        self.check(session, pane)
        with self.lock:
            zellij("--session", session, "action", "write", "--pane-id", pane, "--", *map(str, data))

    def must_be_ready(self, session, pane):
        """命令を打ち込んでよい画面か確かめる。hook の記録だけでは、/mcp などの画面が開いていることが分からない
        （開いているところに打つと、選択の確定になる）。書きかけの文があると、その続きになってしまう。"""
        typed = launch.typed_text(zellij("--session", session, "action", "dump-screen", "--ansi", "--pane-id", pane))
        if typed is None:
            raise Problem("入力待ちの画面ではないので、打ち込んでいません。「画面」を見てください")
        if typed:
            raise Problem("ペインの入力欄に書きかけの文（%s）があるので、打ち込んでいません" % (typed[:20] + ("…" if len(typed) > 20 else "")))

    def commands(self, session, pane):
        return commands.catalog(self.info.read(), self.find(session, pane)["cwd"])

    def command(self, session, pane, name, confirmed=False):
        """本人が一覧から選んだ（か名前を打った）スラッシュコマンドを行う。画面が次にすること（do）を返す：
        model・effort・usage・quit（desk の機能を開く）／write（text を返事の欄に入れる）／confirm（ask を聞く）／
        sent（打ち込んだ）／live（打ち込んだので、直接操作に入る）。"""
        name, _, args = str(name).strip().lstrip("/").partition(" ")
        if not commands.NAME.match(name):
            raise Problem("コマンドの名前ではありません：%s" % name)
        card = self.find(session, pane)
        item = next((c for c in commands.catalog(self.info.read(), card["cwd"]) if c["name"] == name), None)
        kind = item["kind"] if item else "screen"
        if kind == "desk":
            commands.note_used(name)
            return {"do": item["opens"]}
        if kind == "text" or args.strip():
            commands.note_used(name)
            return {"do": "write", "text": "/%s %s" % (name, args.strip())}
        if card["state"] in BUSY:
            raise Problem("作業中か返事を待っているので、いまは打ち込めません。手が空いてから選んでください")
        if name in commands.CONFIRM and not confirmed:
            return {"do": "confirm", "ask": commands.CONFIRM[name]}
        self.must_be_ready(session, pane)
        self.send(session, pane, "/" + name)
        commands.note_used(name)
        return {"do": "live" if kind == "screen" else "sent", "text": "/" + name}

    # ---- 終える ----

    def quit(self, session, log=True):
        """セッションを終え始める（続きは裏で）。log なら作業ログを書かせてから /exit で閉じる。
        zellij-send の Q（zellij-send-quit）と同じ手順：作業中・質問・許可待ちならログを頼まず断る。"""
        with self.quit_lock:
            if session in self.quits and not self.quits[session].get("end"):
                raise Problem("%s はもう終えようとしています" % session)
            if session not in self.sessions():
                raise Problem("%s というセッションはもうありません" % session)
            cards = [c for c in self.cards(include_manager=True) if c["session"] == session]
            plan, skip = None, ""
            if log:
                if session == MANAGER or not cards:
                    skip = "エージェントが動いていないので" if not cards else "会話の相手なので"
                elif len(cards) > 1:
                    raise Problem("エージェントが2つ以上あるセッションです。「すぐ終える」で閉じてください")
                elif cards[0]["state"] in ("working", "asking", "permission"):
                    raise Problem("%s は%sです。終わるのを待つか、「すぐ終える」で閉じてください"
                                  % (session, {"working": "作業中", "asking": "質問の返事待ち", "permission": "許可待ち"}[cards[0]["state"]]))
                else:
                    skip = self.log_skip(cards[0])
                    plan = None if skip else cards[0]
            self.quits[session] = {"step": "終えています", "error": "", "end": 0, "t": time.time()}
        threading.Thread(target=self.quit_run, args=(session, plan, cards), daemon=True).start()
        return {"log": bool(plan), "skip": skip}

    def log_skip(self, card):
        """作業ログを書かせない理由。書かせるなら空。"""
        if not card["cwd"]:
            return "作業フォルダが分からないので"
        prompt = card["prompt"]
        if not prompt and card["transcript"]:
            turns = store.history(card["transcript"], limit=1)["turns"]
            if not turns:
                return "まだ何も頼んでいないので"
            prompt = turns[0]["prompt"]
        if prompt.startswith(LOG_REQUEST):
            return "作業ログを書かせたあと何も頼んでいないので"
        return ""

    def quit_run(self, session, plan, cards):
        state = self.quits[session]
        try:
            if plan:
                path = os.path.join(plan["cwd"], time.strftime(LOG_FILE))
                before, end = mtime(path), time.time() + QUIT_LOG_WAIT
                state["step"] = "作業ログを書かせています"
                self.send(session, plan["pane"], log_request())
                while True:
                    time.sleep(2)
                    now = self.find(session, plan["pane"])["state"]
                    if now in ("asking", "permission"):
                        raise Problem("作業ログの途中で質問か許可待ちになったので、閉じずに残しました")
                    if mtime(path) != before and now != "working":
                        break
                    if time.time() > end:
                        raise Problem("%d 秒待っても作業ログが書き終わらないので、閉じずに残しました" % QUIT_LOG_WAIT)
            # 手の空いているエージェントにだけ /exit を送る（質問の画面に打ち込むと、選択の確定になる）
            calm = [c for c in cards if c["state"] in ("done", "idle", "unknown", "ended", "error")]
            if calm and len(calm) == len(cards):
                state["step"] = "/exit を送りました"
                for c in calm:
                    self.send(session, c["pane"], "/exit")
                end = time.time() + EXIT_WAIT
                while time.time() < end and self.alive(session, [c["pane"] for c in calm]):
                    time.sleep(1)
            state["step"] = "zellij のセッションを消しています"
            zellij("delete-session", "--force", session, timeout=10)
            state["step"] = "終えました"
        except (Problem, OSError, ValueError, subprocess.TimeoutExpired) as e:
            state["error"] = str(e)
        state["end"] = time.time()

    def alive(self, session, panes):
        try:
            for p in json.loads(zellij("--session", session, "action", "list-panes", "--all", "--json")):
                if "terminal_%d" % p.get("id", -1) in panes and not p.get("is_plugin") and not p.get("exited"):
                    return True
        except (Problem, ValueError, subprocess.TimeoutExpired):
            return False  # セッションごと消えた
        return False

    def quit_report(self):
        now = time.time()
        return {s: {k: v for k, v in q.items() if k != "t"} for s, q in self.quits.items()
                if not q["end"] or now - q["end"] < 120}

    def busy(self):
        return self.summary["running"] or any(not q["end"] for q in self.quits.values())

    # ---- 状況 ----

    def groups(self, fresh=False):
        if fresh or time.time() - self.collected[0] > 15:
            with self.reading:
                self.events.refresh()
                self.collected = (time.time(), self.journal.collect(self.events.trail))
        return self.collected[1]

    def status_view(self):
        groups = []
        for g in self.groups():
            turns = [{**t, "answer": t["answer"][:1500]} for t in g["turns"][:15]]
            groups.append({**g, "turns": turns, "count": len(g["turns"])})
        return {"groups": groups, "summary": status.latest(), "next": status.next_slot(time.time()), **self.summary}

    def summarize(self, mode="update"):
        """要約を裏で始める。"""
        if mode not in status.MODES:
            raise Problem("要約の種類が違います：%s" % mode)
        claude = find_command(AGENT)
        if not claude:
            raise Problem("claude が見つかりません")
        with self.quit_lock:
            if self.summary["running"]:
                raise Problem("いま要約しています")
            self.summary.update(running=True, error="", mode=mode)

        def run():
            try:
                status.summarize(self.groups(fresh=True), mode, claude)
            except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as e:
                self.summary["error"] = str(e)
            self.summary["running"] = False

        threading.Thread(target=run, daemon=True).start()

    def summary_clock(self):
        """SLOTS の時刻を過ぎて、新しいやりとりがあれば要約する（サーバーが動いている間だけ）。"""
        while True:
            time.sleep(60)
            try:
                last = (status.latest() or {}).get("t", 0)
                groups = self.groups()
                newest = max([g["last"] for g in groups] or [0])
                if not self.summary["running"] and status.due(time.time(), last, newest):
                    self.summarize("update")
            except Problem as e:
                self.summary["error"] = str(e)

    # ---- 新しいセッション ----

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

    def new_session(self, cwd, name, message="", remote=True, wait=20, model="", effort=""):
        """セッションを作って Claude Code を起動する。入力を待つ画面になったら message を送る。"""
        cwd = os.path.realpath(os.path.expanduser(cwd))
        if not os.path.isdir(cwd) or not (cwd + os.sep).startswith(HOME + os.sep):
            raise Problem("ホームの下にあるフォルダを選んでください：%s" % cwd)
        name = name or self.free_name(cwd)
        if not launch.NAME.match(name):
            raise Problem("セッションの名前は英数字と - _ で40字までにしてください")
        if name in self.sessions():
            raise Problem("%s というセッションはもうあります" % name)
        path = find_command(AGENT)
        if not path:
            raise Problem("claude が見つかりません")
        with self.lock:
            if not launch.create_session(zellij_path(), name) or name not in self.sessions():
                raise Problem("zellij のセッションを作れませんでした")
            out = zellij("--session", name, "run", "--cwd", cwd, "--name", AGENT, "--",
                         *launch.command_for(path, name, remote, model, effort), timeout=10)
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
        prefs = self.manager_prefs()
        if MANAGER not in self.sessions():
            return {"running": False, "turns": [], "prefs": prefs}
        card = next((c for c in self.cards(include_manager=True) if c["session"] == MANAGER), None)
        if not card:
            return {"running": False, "turns": [], "prefs": prefs, "error": "会話の相手のセッションはあるが、Claude Code が動いていません"}
        turns = store.history(card["transcript"], limit=30)["turns"] if card["transcript"] else []
        return {"running": True, "card": card, "turns": list(reversed(turns)), "prefs": prefs,
                "model_now": card.get("model", "")}

    def manager_prefs(self):
        try:
            with open(MANAGER_PREFS, encoding="utf-8") as f:
                prefs = json.load(f)
        except (OSError, ValueError):
            prefs = {}
        return {"model": str(prefs.get("model") or ""), "effort": str(prefs.get("effort") or "")}

    def check_prefs(self, model, effort):
        """選べるモデルと考える深さか確かめる（空は「Claude の設定どおり」）。Claude の設定を返す。"""
        general = self.info.read()
        if model and model not in general["choices"]["models"]:
            raise Problem("選べないモデルです：%s" % model)
        if effort and effort not in claude_info.EFFORTS:
            raise Problem("選べない考える深さです：%s" % effort)
        return general

    def set_manager_prefs(self, model, effort):
        """会話の相手のモデルと考える深さ（空なら Claude Code の設定どおり）。起動するときに渡し、
        動いていて手が空いていれば /model・/effort を打ち込んで今すぐ効かせる（CLAUDE.md で決めた例外）。"""
        general = self.check_prefs(model, effort)
        before = self.manager_prefs()
        os.makedirs(os.path.dirname(MANAGER_PREFS), exist_ok=True)
        with open(MANAGER_PREFS, "w", encoding="utf-8") as f:
            json.dump({"model": model, "effort": effort}, f, ensure_ascii=False)
        prefs = self.manager_prefs()
        wanted = prefs_commands(before, prefs, general.get("model", ""))
        prefs["applied"], prefs["note"] = False, ""
        if not wanted or MANAGER not in self.sessions():
            return prefs
        card = next((c for c in self.cards(include_manager=True) if c["session"] == MANAGER), None)
        if not card:
            return prefs
        if card["state"] in BUSY:
            prefs["note"] = "会話の相手が答えている途中か返事を待っているので、いまは変えていません。次に起動したときから効きます"
            return prefs
        try:
            self.must_be_ready(MANAGER, card["pane"])
        except Problem as e:
            prefs["note"] = "%s。次に起動したときから効きます" % e
            return prefs
        done, notes = self.type_commands(MANAGER, card["pane"], wanted)
        prefs["applied"] = bool(done)
        prefs["note"] = "".join(["いまの会話にも %s を打ち込みました。" % "・".join(done) if done else ""] + notes)
        return prefs

    def set_session_prefs(self, session, pane, part, value):
        """動いている Claude Code のセッション1つのモデルか考える深さを、/model・/effort で変える
        （本人が画面で選んだときだけ。CLAUDE.md で決めた例外）。空は「Claude の設定どおり」。"""
        if part not in ("model", "effort"):
            raise Problem("変えられるのはモデルと考える深さだけです")
        card = self.find(session, pane)
        general = self.check_prefs(value if part == "model" else "", value if part == "effort" else "")
        if card["state"] in BUSY:
            raise Problem("作業中か返事を待っているので、いまは変えられません。手が空いてから選んでください")
        self.must_be_ready(session, pane)
        command = ("/model " + (value or general.get("model") or "default")) if part == "model" else ("/effort " + (value or "auto"))
        done, notes = self.type_commands(session, pane, [command])
        return {"applied": bool(done), "note": "".join(["%s を打ち込みました。" % command if done else ""] + notes)}

    def type_commands(self, session, pane, commands):
        """/model・/effort を1つずつ打ち込む。確認の画面が出たら Esc で取り消す（自分で出した画面なので）。
        これらは全体の既定としても保存されるので、打つ前の全体の設定に戻す。"""
        snapshot = self.info.model_snapshot()
        done, notes = [], []
        try:
            for command in commands:
                self.send(session, pane, command, guard=True, chosen=True)
                time.sleep(COMMAND_GAP)  # 済むのを待つ
                screen = self.screen(session, pane)
                if launch.screen_state(screen) == "ready":
                    done.append(command)
                    continue
                self.key(session, pane, "esc")
                time.sleep(1)
                asked = next((l.strip() for l in screen.splitlines() if l.strip().endswith("?")), "")
                notes.append("%s は確認の画面%sが出たので、取り消しました。" % (command, "（%s）" % asked if asked else ""))
        finally:
            if self.info.restore_models(snapshot):
                notes.append("全体の設定（~/.claude/settings.json）のモデルと考える深さは、元に戻しました。")
        return done, notes

    def start_manager(self):
        if MANAGER in self.sessions():
            raise Problem("会話の相手はもう動いています")
        prefs = self.manager_prefs()
        return self.new_session(MANAGER_HOME, MANAGER, remote=True, model=prefs["model"], effort=prefs["effort"])

    # ---- カード ----

    def model(self, path):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            return ""
        if self.models.get(path, (0,))[0] != mtime:
            self.models[path] = (mtime, model_in(path))
        return self.models[path][1]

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
                events = self.events.of(session, p["pane"])
                card = store.state_of(events, p["program"])
                work = card["cwd"]  # hook の記録の cwd：いま実際に触っているところ
                cwd = p["cwd"] or card["cwd"]  # 起動したフォルダ（hook の cwd は作業中に移ることがある）
                transcript = card["transcript"] or store.guess_transcript(cwd)
                card.update(session=session, pane=p["pane"], cwd=cwd, work=work or cwd, transcript=transcript,
                            guessed=not card["transcript"] and bool(transcript),
                            summary=(p["program"] or {}).get("msg") or "", title=self.title(transcript) if transcript else "",
                            model=self.model(transcript) if transcript else "")
                card["still"] = store.still_since(card, events, time.time())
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
    seen = time.time()  # 画面から最後に問い合わせがあった時刻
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
            Handler.seen = time.time()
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
                for session in {c["session"] for c in cards}:
                    self.desk.restore_size(session)
                for c in cards:
                    c["place"] = short(c["cwd"])
                    c["root"] = short(status.root_of(c["work"]) or status.root_of(c["cwd"]) or c["cwd"])  # 状況の作業フォルダと突き合わせる
                return self.reply(200, {"cards": cards, "quits": self.desk.quit_report(), "now": time.time()})
            if url.path == "/api/screen":
                screen = self.desk.screen(q["s"], q["p"], min(int(q.get("n") or 60), 400))
                state = launch.screen_state(screen)
                return self.reply(200, {"screen": layout.readable(screen, state == "ready"), "options": store.screen_options(screen), "state": state})
            if url.path == "/api/reply":  # 返事の窓で使うもの：前に送った文（新しい順）と、決まった頼みごと
                return self.reply(200, {"sent": self.desk.sent.read().get(q["s"], []),
                                        "phrases": [{"name": "決定事項の記録を頼む", "text": RECORD_REQUEST}]})
            if url.path == "/api/commands":
                return self.reply(200, {"commands": self.desk.commands(q["s"], q["p"])})
            if url.path == "/api/history":
                card = self.desk.find(q["s"], q["p"])
                found = store.history(card["transcript"]) if card["transcript"] else {"title": "", "turns": []}
                found["worklogs"] = store.worklogs(card["cwd"]) if card["cwd"] else []
                return self.reply(200, found)
            if url.path == "/api/claude":
                return self.reply(200, self.desk.info.read(find_command(AGENT)))
            if url.path == "/api/status":
                return self.reply(200, self.desk.status_view())
            if url.path == "/api/manager":
                return self.reply(200, self.desk.manager())
            if url.path == "/api/diff":
                card = self.desk.find(q["s"], q["p"])
                try:
                    return self.reply(200, diff.changes(card["cwd"]))
                except diff.NotGit as e:
                    return self.reply(200, {"error": str(e), "files": []})
            if url.path == "/api/new":
                return self.reply(200, {"folders": [short(f) for f in self.desk.folders()]})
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
                self.desk.sent.add(given["s"], given["text"], self.desk.sessions())
            elif self.path == "/api/command":
                return self.reply(200, self.desk.command(given["s"], given["p"], given["name"], bool(given.get("confirmed"))))
            elif self.path == "/api/key":
                if "char" in given:
                    self.desk.char(given["s"], given["p"], given["char"])
                else:
                    self.desk.key(given["s"], given["p"], given["key"], typed=bool(given.get("typed")))
            elif self.path == "/api/new":
                model, effort = str(given.get("model") or ""), str(given.get("effort") or "")
                if model or effort:
                    self.desk.check_prefs(model, effort)
                return self.reply(200, self.desk.new_session(given["cwd"], given.get("name", ""),
                                                             given.get("message", ""), bool(given.get("remote", True)),
                                                             model=model, effort=effort))
            elif self.path == "/api/status/run":
                self.desk.summarize(given.get("mode", "tidy"))
            elif self.path == "/api/quit":
                return self.reply(200, self.desk.quit(given["s"], bool(given.get("log", True))))
            elif self.path == "/api/claude/set":
                return self.reply(200, self.desk.info.set(given["part"], given.get("name", ""), given.get("value")))
            elif self.path == "/api/manager/prefs":
                return self.reply(200, self.desk.set_manager_prefs(str(given.get("model") or ""), str(given.get("effort") or "")))
            elif self.path == "/api/session/prefs":
                return self.reply(200, self.desk.set_session_prefs(given["s"], given["p"], str(given.get("part") or ""),
                                                                   str(given.get("value") or "")))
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
    parser.add_argument("--idle", type=int, default=IDLE_STOP, help="画面が閉じてから止まるまでの秒（0 なら止まらない）")
    args = parser.parse_args()
    Handler.desk, Handler.token, Handler.port = Desk(), secrets.token_urlsafe(24), args.port
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("agent-desk: http://localhost:%d/" % args.port, flush=True)
    threading.Thread(target=Handler.desk.summary_clock, daemon=True).start()
    if args.idle > 0:
        threading.Thread(target=stop_when_idle, args=(server, args.idle), daemon=True).start()
    try:
        server.serve_forever()
    finally:
        pid = os.path.expanduser("~/.local/state/agent-desk/server.pid")
        try:
            with open(pid) as f:
                if f.read().strip() == str(os.getpid()):
                    os.remove(pid)
        except OSError:
            pass


def stop_when_idle(server, idle):
    """画面を閉じて idle 秒たったら止まる（次は `desk` で起動し直す。hook の記録はサーバーと関係なく続く）。"""
    while True:
        time.sleep(min(30, idle))
        if time.time() - Handler.seen > idle and not Handler.desk.busy():
            print("画面からの問い合わせが %d 秒ないので止めます（%s）" % (idle, time.strftime("%Y-%m-%d %H:%M")), flush=True)
            server.shutdown()
            return


if __name__ == "__main__":
    main()
