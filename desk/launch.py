"""新しい zellij セッションを作り、Claude Code を起動する。手順は zellij-send と同じにする。

zellij-send（zellij-send-core.el の `zellij-send--create-session' の前のコメント）の実測による:
- `attach --create-background' で作ると 50 桁 × 48 行に固定され、zellij-send に変化が届かないセッションになることがある。
  pty を持つ `attach --create' で作り、少し待って Ctrl+o d で detach する
- クライアントの出力は読み捨て続ける（読まないと zellij サーバが止まる）。detach が効かなくても必ず殺す
- COLUMNS / LINES を渡さない（ペインの環境に残る）。大きさは pty で与える
- 作成で生まれる既定のシェルペイン（terminal_0）を閉じ、エージェントのペインだけを残す

端末でつなぐと、セッションはその端末の大きさに縮み、切り離しても縮んだまま残る（2026-10-23 実測、zellij 0.45.1。
2026-12-29、zellij 0.46.2 でも同じ）。ペインの画面には描いてある行しかないので、さかのぼれる量も減る。
端末がつながっている間は、zellij がいちばん小さい端末に合わせるので広げられない。切れたあとで、目的の大きさの端末として
一瞬つなぎ、広げ直す（`widen_session'）。広がるまで約 0.1 秒。切り離しは、キー（Ctrl+o d）を打たずにクライアントを
止めるだけでよく、大きさは残る（2026-12-29 実測、zellij 0.46.2。キー割り当てを変えていると、d がペインに入ってしまう）
"""
import fcntl, os, pty, re, struct, subprocess, termios, threading, time

SIZE = (320, 500)     # 桁, 行。縦に長いほど、画面に残る（読める）行が増える
SIZE_FILE = os.path.expanduser("~/.config/agent-desk/size")  # 変えるときは「320x500」のように書く
CHROME_ROWS = 2       # タブの行と状態の行。端末ペインに使われない（2026-10-23 実測、zellij 0.45.1）
DETACH_DELAY = 2.0    # つないでから detach するまで（zellij-send-resize-detach-delay と同じ）
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$")
# 信頼確認の文言は版によって違う（2026-10 は「Yes, I trust this folder」、2026-12-23 の版は「Trust this repository?」）
TRUST = re.compile(r"(?i)yes, i trust this|trust this (folder|repository)|do you trust the (contents|files)")


def client_env():
    env = {k: v for k, v in os.environ.items()
           if k not in ("COLUMNS", "LINES", "ZELLIJ", "ZELLIJ_SESSION_NAME", "ZELLIJ_PANE_ID")}
    env.setdefault("TERM", "xterm-256color")
    return env


def session_size():
    """セッションの大きさ（桁, 行）。SIZE_FILE になければ SIZE。"""
    try:
        with open(SIZE_FILE, encoding="utf-8") as f:
            found = re.fullmatch(r"\s*(\d{2,3})\s*[x×]\s*(\d{2,4})\s*", f.read())
    except (OSError, ValueError):
        found = None
    return (int(found.group(1)), int(found.group(2))) if found else SIZE


def extent(panes):
    """端末ペインが占める範囲（桁, 行）。panes は `list-panes --all --json` の中身。浮いているものと、見えないまま
    大きな場所を占めるプラグインは数えない。"""
    found = [(p["pane_x"] + p["pane_columns"], p["pane_y"] + p["pane_rows"]) for p in panes
             if not p.get("is_plugin") and not p.get("is_floating") and None not in
             (p.get("pane_x"), p.get("pane_y"), p.get("pane_columns"), p.get("pane_rows"))]
    return (max(x for x, _ in found), max(y for _, y in found)) if found else None


def shrunk(now, size):
    """範囲 now（extent の値）のセッションが、size より小さいか。"""
    return bool(now) and (now[0] < size[0] or now[1] + CHROME_ROWS < size[1])


def clients(text):
    """`action list-clients` の出力から、つないでいる端末の数。読めなければ None（失敗を0件と読まない）。"""
    lines = text.splitlines()
    return sum(1 for l in lines[1:] if l.strip()) if lines and lines[0].startswith("CLIENT_ID") else None


def open_client(command, size):
    """大きさ size の端末として zellij を起動する。(プロセス, 端末のこちら側) を返す。出力は読み捨て続ける。"""
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", size[1], size[0], 0, 0))
    process = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                               env=client_env(), start_new_session=True, close_fds=True, cwd=os.path.expanduser("~"))
    os.close(slave)

    def drain():
        while True:
            try:
                if not os.read(master, 65536):
                    break
            except OSError:
                break
    threading.Thread(target=drain, daemon=True).start()
    return process, master


def widen_session(zellij, name, size, done, timeout=3):
    """size の端末として一瞬つなぎ、セッションを広げる。done() が真になるか timeout 秒たったら、クライアントを止める。"""
    process, master = open_client([zellij, "attach", name], size)
    try:
        end = time.time() + timeout
        while time.time() < end and process.poll() is None and not done():
            time.sleep(0.1)
    finally:
        process.kill()
        process.wait()
        os.close(master)


def create_session(zellij, name, size=None, delay=DETACH_DELAY, timeout=10):
    """pty を持つクライアントでセッションを作り、detach する。クライアントが 0 で終われば True。"""
    process, master = open_client([zellij, "attach", "--create", name], size or session_size())
    time.sleep(delay)
    try:
        os.write(master, b"\x0fd")  # Ctrl+o d
        code = process.wait(timeout)
    except (OSError, subprocess.TimeoutExpired):
        process.kill()
        code = process.wait()
    finally:
        os.close(master)
    return code == 0


def command_for(claude, name, remote, model="", effort=""):
    """起動の命令。claude は実行ファイルの場所。"""
    words = [claude]
    if remote:
        words += ["--remote-control", name]  # claude.ai やスマホにも、この名前で出る
    if model:
        words += ["--model", model]
    if effort:
        words += ["--effort", effort]
    return words


# 入力欄の上の罫線。会話に名前が付いていると（/rename・/branch のあと）、右端に名前が入る：
#   `──────── あいう ─`（長い名前なら `長長長…長 ─`）。2026-12-29 実測、Claude Code v2.1.358
RULE = re.compile(r"^(─+|\S.* ─+)$")


def typed_text(ansi):
    """入力欄に打ってある文（`dump-screen --ansi` の画面から）。薄い字の例文や、次に打つ文の提案は除く。入力欄がなければ None。"""
    lines = [(line, re.sub(r"\x1b\[[0-9;:?]*[A-Za-z]", "", line).strip()) for line in ansi.splitlines()]
    found = None
    for (_, before), (raw, plain) in zip(lines, lines[1:]):
        if plain.startswith("❯") and RULE.match(before):
            found = raw
    if found is None:
        return None
    text, faint = "", False
    for m in re.finditer(r"\x1b\[([0-9;:]*)m|\x1b\[[0-9;:?]*[A-Za-z]|(.)", found):
        if m.group(2):
            text += "" if faint else m.group(2)
        elif m.group(1) is not None:
            parts = [int(p or 0) for p in re.split(r"[;:]", m.group(1))]
            while parts:
                p = parts.pop(0)
                if p in (38, 48, 58) and parts:  # 色の指定の中の 2 を、薄い字の 2 と読み違えない
                    del parts[:4 if parts[0] == 2 else 2]
                elif p in (0, 22):
                    faint = False
                elif p == 2:
                    faint = True
    return text.split("❯", 1)[-1].strip()


def screen_state(screen):
    """起動直後の画面が、入力を待っているか（ready）、フォルダの信頼確認か（trust）、まだか（None）。"""
    if TRUST.search(screen):
        return "trust"
    lines = [l.strip() for l in screen.splitlines()]
    for before, line in zip([""] + lines, lines):
        # 入力欄は罫線の直後の「❯」の行。空のときも、薄い例文（Try "…"）が入っているときもある
        if line.startswith(("❯", ">")) and RULE.match(before):
            return "ready"
    return None
