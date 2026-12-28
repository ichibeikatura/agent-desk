"""記録（events.jsonl）と Claude Code の会話記録を読み、カードと履歴の中身を作る。zellij は呼ばない。"""
import datetime, json, os, re, threading

STATE = os.environ.get("AGENT_DESK_STATE") or os.path.join(os.path.expanduser("~"), ".local", "state", "agent-desk")
PROJECTS = os.path.join(os.path.expanduser("~"), ".claude", "projects")
TAIL = 4 * 1024 * 1024  # 会話記録は末尾だけ読む
WORKLOG = re.compile(r"^worklog-\d{4}-\d{2}-\d{2}\.md$")


class Events:
    """events.jsonl を増えた分だけ読み、ペインごとに並べておく。"""

    def __init__(self, path=None):
        self.path = path or os.path.join(STATE, "events.jsonl")
        self.offset, self.by_pane = 0, {}
        self.trail = []  # 状況を作るのに使う、どのセッションがいつどこで動いたか（全部）

    def refresh(self):
        try:
            size = os.path.getsize(self.path)
        except OSError:
            return
        if size < self.offset:  # 作り直された
            self.offset, self.by_pane, self.trail = 0, {}, []
        with open(self.path, "rb") as f:
            f.seek(self.offset)
            chunk = f.read()
        end = chunk.rfind(b"\n") + 1  # 書きかけの行は次に回す
        self.offset += end
        for raw in chunk[:end].splitlines():
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if e.get("sid") and e.get("cwd"):
                self.trail.append({"t": e.get("t", 0), "sid": e["sid"], "cwd": e["cwd"], "session": e.get("session", "")})
            key = (e.get("session"), e.get("pane"))
            events = self.by_pane.setdefault(key, [])
            if e.get("event") == "SessionStart":
                del events[:]  # 同じペインで新しく始めたら、前の会話の分は状態に使わない
            events.append(e)
            del events[:-300]

    def of(self, session, pane):
        return self.by_pane.get((session, pane), [])


def state_of(events, program=None):
    """記録から今の状態を決める。記録がなければ、Claude Code がペインに知らせた状態（program_status）を使う。"""
    card = {"state": "unknown", "since": 0, "question": None, "permission": None, "doing": "", "prompt": "",
            "last": "", "transcript": "", "cwd": "", "source": "none"}
    for e in events:
        kind, t = e.get("event"), e.get("t", 0)
        card["transcript"] = e.get("transcript") or card["transcript"]
        card["cwd"] = e.get("cwd") or card["cwd"]
        card["source"] = "hook"
        new = None
        if kind == "SessionStart":
            new = "idle"
        elif kind == "UserPromptSubmit":
            new = "working"
            card.update(prompt=e.get("prompt", ""), doing="", last="")
        elif kind == "PreToolUse" and e.get("tool") == "AskUserQuestion":
            new = "asking"
            card["question"] = e.get("questions") or []
        elif kind == "PermissionRequest":
            new = "permission"
            card["permission"] = {"tool": e.get("tool", ""), "input": e.get("input", "")}
        elif kind == "Notification":
            if e.get("type") == "permission_prompt" and card["state"] != "permission":
                new = "permission"
                card["permission"] = {"tool": "", "input": e.get("message", "")}
            elif e.get("type") == "elicitation_dialog":
                new = "asking"
        elif kind in ("PostToolUse", "PostToolUseFailure"):
            new = "working"
            card["doing"] = (e.get("tool", "") + "  " + e.get("input", "")).strip()
        elif kind == "Stop":
            new = "done"
            card["last"] = e.get("last", "")
        elif kind == "StopFailure":
            new = "error"
            card["last"] = e.get("message", "")
        elif kind == "SessionEnd":
            new = "ended"
        if new:
            if new != "asking":
                card["question"] = None
            if new != "permission":
                card["permission"] = None
            if new != card["state"]:
                card["since"] = t
            card["state"] = new
    if card["source"] == "none" and program:
        mapping = {"Done": "done", "Idle": "idle", "Waiting": "asking", "Error": "error"}
        card.update(state=mapping.get(program.get("state"), "working"), source="zellij")
        card["since"] = (program.get("updated_ms") or 0) / 1000
    return card


def still_since(card, events, now, limit=180):
    """作業中なのに limit 秒より長く動きがない（詰まっているかもしれない）とき、最後に動いた時刻。そうでなければ 0。
    動きは、hook の記録か会話記録が増えたこと（長くかかる道具を1つ動かしている間も、動きがないことになる）。"""
    if card["state"] != "working":
        return 0
    moved = events[-1].get("t", 0) if events else 0
    try:
        moved = max(moved, os.path.getmtime(card["transcript"]))
    except OSError:
        pass
    return moved if moved and now - moved > limit else 0


class Sent:
    """画面から送った文を、セッションごとに覚えておく（新しい順）。消えたセッションの分は捨てる
    （同じ名前で作り直したセッションに引き継がないため）。"""
    KEEP = 50

    def __init__(self, path=None):
        self.path = path or os.path.join(STATE, "sent.json")
        self.lock = threading.Lock()

    def read(self):
        try:
            with open(self.path, encoding="utf-8") as f:
                texts = json.load(f)
            return texts if isinstance(texts, dict) else {}
        except (OSError, ValueError):
            return {}

    def add(self, session, text, alive):
        with self.lock:
            texts = {s: t for s, t in self.read().items() if s in alive}
            texts[session] = ([text] + [t for t in texts.get(session, []) if t != text])[:self.KEEP]
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            with open(os.open(self.path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
                json.dump(texts, f, ensure_ascii=False)
            os.replace(self.path + ".new", self.path)


def project_folder(cwd):
    """Claude Code が会話記録を置くフォルダ（英数字以外は - になる）。"""
    return os.path.join(PROJECTS, re.sub(r"[^A-Za-z0-9]", "-", cwd))


def guess_transcript(cwd):
    """記録がないときの推定：そのフォルダでいちばん新しい会話記録。"""
    folder = project_folder(cwd)
    try:
        files = [os.path.join(folder, n) for n in os.listdir(folder) if n.endswith(".jsonl")]
    except OSError:
        return ""
    return max(files, key=os.path.getmtime) if files else ""


def read_tail(path, size=TAIL):
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            end = f.tell()
            f.seek(max(0, end - size))
            data = f.read()
    except OSError:
        return []
    lines = data.splitlines()
    if end > size:
        lines = lines[1:]  # 途中から読んだ最初の行は欠けている
    found = []
    for raw in lines:
        try:
            found.append(json.loads(raw))
        except ValueError:
            continue
    return found


def texts(content):
    if isinstance(content, str):
        return [content]
    return [b.get("text", "") for b in content or [] if isinstance(b, dict) and b.get("type") == "text"]


def is_prompt(entry):
    """人（または別のセッション）が送った文か。道具の結果や、裏で足された文は除く。"""
    message = entry.get("message") or {}
    content = message.get("content")
    if entry.get("isMeta") or entry.get("isSidechain") or entry.get("isCompactSummary") or entry.get("isVisibleInTranscriptOnly"):
        return False
    if isinstance(content, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
        return False
    origin = (entry.get("origin") or {}).get("kind")
    return origin in ("human", None) and bool("".join(texts(content)).strip())


def history(path, limit=40):
    """会話記録から、題名と、頼んだこと・使った道具・最後の返事をターンごとに返す（新しい順）。"""
    entries = read_tail(path)
    title, turns = "", []
    for e in entries:
        kind = e.get("type")
        if kind == "ai-title":
            title = e.get("aiTitle") or title
        elif kind == "user" and is_prompt(e):
            text = "\n".join(texts(e["message"].get("content"))).strip()
            turns.append({"t": e.get("timestamp", ""), "prompt": text[:2000], "tools": {}, "answer": ""})
        elif kind == "assistant" and turns and not e.get("isSidechain"):
            for block in (e.get("message") or {}).get("content") or []:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use":
                    name = block.get("name", "")
                    turns[-1]["tools"][name] = turns[-1]["tools"].get(name, 0) + 1
                elif block.get("type") == "text" and block.get("text", "").strip():
                    turns[-1]["answer"] = block["text"].strip()[:4000]
    return {"title": title, "turns": list(reversed(turns[-limit:]))}


def title_of(path):
    for e in reversed(read_tail(path, 512 * 1024)):
        if e.get("type") == "ai-title" and e.get("aiTitle"):
            return e["aiTitle"]
    return ""


def worklogs(cwd):
    folder = os.path.join(cwd, ".zellij-send")
    try:
        return sorted((n for n in os.listdir(folder) if WORKLOG.match(n)), reverse=True)
    except OSError:
        return []


def worklog(cwd, name):
    if not WORKLOG.match(name):
        raise ValueError("作業ログの名前ではありません")
    with open(os.path.join(cwd, ".zellij-send", name), encoding="utf-8") as f:
        return f.read()


OPTION = re.compile(r"^\s*(?:[❯›>]\s*)?(\d)\.\s+(.+?)\s*$")


def screen_options(screen):
    """画面の下のほうにある「1. はい」の形の選択肢を拾う（許可の画面など）。"""
    found = {}
    for line in screen.splitlines()[-40:]:
        m = OPTION.match(line)
        if m:
            found[m.group(1)] = m.group(2)
    keys = sorted(found)
    # 1 から続いているものだけ（本文中の番号付きの箇条書きを拾わないように）
    run = []
    for i, k in enumerate(keys):
        if int(k) != i + 1:
            break
        run.append({"n": k, "label": found[k]})
    return run if len(run) >= 2 else []


def risky_digits(screen):
    """10 番以降もある一覧で、押すと「10」などの頭の数字だけで決まってしまう数字。画面のいちばん下の一覧だけを見る。"""
    for line in reversed(screen.splitlines()[-40:]):
        m = re.match(r"^\s*(?:[❯›>]\s*)?(\d{1,3})\.\s+\S", line)
        if m:
            return {str(n)[0] for n in range(10, int(m.group(1)) + 1)}
    return set()


def local_day(stamp):
    """会話記録の時刻（UTC の ISO 形式）を、この Mac の日付にする。"""
    try:
        at = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return None
    return at.astimezone().date()


def day_report(events, day, current=()):
    """その日に動いたセッションごとに、頼んだことと返事を集める。
    events（hook の記録）から閉じたセッションも拾い、current（今あるカード）で記録の前から動いているものも拾う。"""
    seen = {}  # 会話記録 → セッション名と作業フォルダ
    for card in current:
        if card.get("transcript"):
            seen[card["transcript"]] = {"session": card["session"], "cwd": card["cwd"]}
    for e in events:
        if e.get("transcript") and datetime.date.fromtimestamp(e.get("t", 0)) == day:
            seen.setdefault(e["transcript"], {"session": e.get("session", ""), "cwd": e.get("cwd", "")})
    report = []
    for path, where in seen.items():
        h = history(path, limit=200)
        turns = [t for t in reversed(h["turns"]) if local_day(t["t"]) == day]
        logs = [n for n in worklogs(where["cwd"]) if n == "worklog-%s.md" % day.isoformat()] if where["cwd"] else []
        if turns or logs:
            report.append({**where, "title": h["title"], "turns": turns, "worklogs": logs})
    return report
