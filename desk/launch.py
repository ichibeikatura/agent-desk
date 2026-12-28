"""新しい zellij セッションを作り、Claude Code を起動する。手順は zellij-send と同じにする。

zellij-send（zellij-send-core.el の `zellij-send--create-session' の前のコメント）の実測による:
- `attach --create-background' で作ると 50 桁 × 48 行に固定され、zellij-send に変化が届かないセッションになることがある。
  pty を持つ `attach --create' で作り、少し待って Ctrl+o d で detach する
- クライアントの出力は読み捨て続ける（読まないと zellij サーバが止まる）。detach が効かなくても必ず殺す
- COLUMNS / LINES を渡さない（ペインの環境に残る）。大きさは pty で与える
- 作成で生まれる既定のシェルペイン（terminal_0）を閉じ、エージェントのペインだけを残す
"""
import fcntl, os, pty, re, struct, subprocess, termios, threading, time

SIZE = (320, 80)      # 桁, 行（zellij-send-session-size と同じ）
DETACH_DELAY = 2.0    # つないでから detach するまで（zellij-send-resize-detach-delay と同じ）
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$")
# 信頼確認の文言は版によって違う（2026-10 は「Yes, I trust this folder」、2026-12-23 の版は「Trust this repository?」）
TRUST = re.compile(r"(?i)yes, i trust this|trust this (folder|repository)|do you trust the (contents|files)")


def client_env():
    env = {k: v for k, v in os.environ.items()
           if k not in ("COLUMNS", "LINES", "ZELLIJ", "ZELLIJ_SESSION_NAME", "ZELLIJ_PANE_ID")}
    env.setdefault("TERM", "xterm-256color")
    return env


def create_session(zellij, name, size=SIZE, delay=DETACH_DELAY, timeout=10):
    """pty を持つクライアントでセッションを作り、detach する。クライアントが 0 で終われば True。"""
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", size[1], size[0], 0, 0))
    process = subprocess.Popen([zellij, "attach", "--create", name], stdin=slave, stdout=slave, stderr=slave,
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
