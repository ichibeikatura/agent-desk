"""状況：作業フォルダ（git のリポジトリ）ごとに「最近なにを頼み、どうなったか」と「やり残し」を集め、ときどき AI に要約させる。

- 集める（AI なし）：~/.claude/projects の会話記録のうち、ここ数日に動いたものを読み、ターンごとに作業フォルダへ振り分ける。
  1つのセッションで別のリポジトリを触ることがあるので、ターンの中で触ったファイルと、hook の記録の cwd から決める。
- やり残し（AI なし）：返事の「未確認」「未解決」などの見出しの下の行をそのまま抜き出す。
- 要約（AI）：1日に数回（SLOTS の時刻を過ぎて、新しいターンがあれば）と、画面の「整理」を押したとき。
  claude -p（haiku、道具なし、設定と hook を読まない）に、集めたものと前の要約を渡し、作業フォルダごとの短い状況を書かせる。
"""
import collections, datetime, glob, json, os, re, subprocess, time

import store

HOME = os.path.expanduser("~")
DIR = os.path.join(store.STATE, "status")
DAYS = 3  # 何日前まで集めるか
SLOTS = (9, 13, 18)  # 要約する時刻（この時刻を過ぎて最初の機会に）
MODEL = "haiku"
KEEP = 60  # 残しておく要約の数
IDLE_GAP = 600  # 記録の行の間がこれ（秒）より空いたら、本人の返事や許可を待っていたとみなして数えない
SKIP = [os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "manager")]  # まとめ役の会話は数えない
OPEN_HEAD = re.compile(r"(未確認|未解決|やり残し|残っている|残り|次にやる|これから|TODO|気をつける)")
PATHISH = re.compile(r"(?:^|\s)cd\s+((?:~|/)[^\s;&|]+)")


def short(path):
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + os.sep) else path


_roots = {}


def root_of(path):
    """path を含む git のリポジトリの一番上。なければ None。"""
    path = os.path.expanduser(path)
    if not path.startswith(HOME + os.sep) or "/.claude/" in path + "/":
        return None
    probe = path if os.path.isdir(path) else os.path.dirname(path)
    if probe in _roots:
        return _roots[probe]
    found, d = None, probe
    while d.startswith(HOME + os.sep):
        if os.path.exists(os.path.join(d, ".git")):
            found = d
            break
        d = os.path.dirname(d)
    _roots[probe] = found
    return found


def paths_in(block):
    """道具の呼び出しから、触ったファイルやフォルダを拾う。"""
    given = block.get("input") or {}
    found = [given[k] for k in ("file_path", "path", "notebook_path") if isinstance(given.get(k), str)]
    if isinstance(given.get("command"), str):
        found += PATHISH.findall(given["command"])
    return found


def clean(text):
    text = re.sub(r"</?pasted_content[^>]*>", "", text or "")
    text = re.sub(r"<system-reminder>.*?</system-reminder>", "", text, flags=re.S)
    return text.strip()


def open_items(answer):
    """返事の「未確認の点」などの見出しの下の行（と、見出しの行の残り）を抜き出す。"""
    items, inside = [], False
    for line in (answer or "").splitlines():
        s = line.strip()
        head = re.match(r"^(#{1,4}\s*|\*\*)?([^：:*]{0,20})(\*\*)?\s*[：:]?\s*(.*)$", s)
        is_head = bool(s) and bool(OPEN_HEAD.search(s[:24])) and (s.startswith(("#", "**")) or re.match(r"^[^\s・\-]{0,16}[：:]", s))
        if is_head:
            inside = True
            rest = re.sub(r"^(#{1,4}\s*)?(\*\*)?[^：:*]{0,24}?(\*\*)?\s*[：:]\s*(\*\*)?", "", s, count=1)
            if rest and rest != s:
                items.append(rest.strip("* "))
            continue
        if inside:
            if s.startswith(("|", "```")):
                continue  # 表やコードは、やり残しの文ではない
            if not s:
                if items:
                    inside = False
                continue
            if s.startswith(("#", "**")) or (head and re.match(r"^[^\s・\-]{1,16}[：:]$", s)):
                inside = False
                continue
            if re.match(r"^([-*・]|\d+[.)])\s*", s):
                items.append(re.sub(r"^([-*・]|\d+[.)])\s*", "", s))
            elif items:
                items[-1] += " " + s
            else:
                items.append(s)
    return [i[:300] for i in items if i][:8]


def turns_of(entries, turns=None):
    """会話記録の行をターンに分けて turns に足す。各ターン：時刻、頼んだこと、最後の返事、使った道具、触ったパス、cwd。"""
    turns = [] if turns is None else turns
    for e in entries:
        kind = e.get("type")
        asked = kind == "user" and store.is_prompt(e)
        # 返事を作っている間の api-request などの行も、動いていた印に数える。
        # 次に頼んだ行までの間は本人の時間なので足さない（会話の要約の行も）
        if turns and e.get("timestamp") and not asked and not e.get("isCompactSummary"):
            # AI が動いていた時間：行と行の間を足す。長く空いたところは待っていた時間なので足さない
            at = stamp(e["timestamp"])
            gap = at - turns[-1]["seen"]
            if 0 < gap <= IDLE_GAP:
                turns[-1]["busy"] += gap
            turns[-1]["seen"] = max(turns[-1]["seen"], at)
        if asked:
            text = clean("\n".join(store.texts(e["message"].get("content"))))
            if text:
                turns.append({"t": e.get("timestamp", ""), "seen": stamp(e.get("timestamp", "")), "busy": 0, "prompt": text, "answer": "", "tools": 0, "paths": [],
                              "cwd": e.get("cwd") or "", "sid": e.get("sessionId") or ""})
        elif kind == "assistant" and turns and not e.get("isSidechain"):
            for block in (e.get("message") or {}).get("content") or []:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use":
                    turns[-1]["tools"] += 1
                    turns[-1]["paths"] = (turns[-1]["paths"] + paths_in(block))[-200:]
                elif block.get("type") == "text" and block.get("text", "").strip():
                    turns[-1]["answer"] = block["text"].strip()[:4000]
    return turns


def read_from(path, offset):
    """offset から読める行を読み、(行, 次に読む位置) を返す。書きかけの行は次に回す。"""
    with open(path, "rb") as f:
        f.seek(offset)
        data = f.read()
    end = data.rfind(b"\n") + 1
    entries = []
    for raw in data[:end].splitlines():
        try:
            entries.append(json.loads(raw))
        except ValueError:
            continue
    return entries, offset + end


def stamp(t):
    try:
        return datetime.datetime.fromisoformat(t.replace("Z", "+00:00")).timestamp()
    except (ValueError, AttributeError):
        return 0


class Journal:
    """集めたものを、会話記録の更新時刻ごとに覚えておく（毎回全部を読み直さない）。"""

    def __init__(self, projects=store.PROJECTS):
        self.projects = projects
        self.cache = {}  # 会話記録 → [読んだ位置, ターン]（増えた分だけ読む）

    def transcripts(self, since):
        found = []
        for path in glob.glob(os.path.join(self.projects, "*", "*.jsonl")):
            try:
                if os.path.getmtime(path) >= since:
                    found.append(path)
            except OSError:
                pass
        skip = {store.project_folder(s) for s in SKIP}
        return [p for p in found if os.path.dirname(p) not in skip]

    def turns(self, path):
        size = os.path.getsize(path)
        known = self.cache.get(path)
        if not known or size < known[0]:  # 初めてか、作り直された
            known = self.cache[path] = [0, []]
        if size > known[0]:
            entries, known[0] = read_from(path, known[0])
            turns_of(entries, known[1])
        return known[1]

    def collect(self, events=(), sessions=None, now=None, days=DAYS):
        """作業フォルダごとにまとめる。events（hook の記録）は、ターンの cwd とセッション名を補うのに使う。"""
        now = now or time.time()
        since = now - days * 86400
        hook = collections.defaultdict(list)  # sid → [(時刻, cwd, セッション名)]
        for e in events:
            if e.get("sid") and e.get("cwd"):
                hook[e["sid"]].append((e.get("t", 0), e["cwd"], e.get("session", "")))
        groups = {}
        midnight = datetime.datetime.combine(datetime.date.fromtimestamp(now), datetime.time()).timestamp()
        for path in self.transcripts(since):
            turns = self.turns(path)
            before = None  # 直前のターンの作業フォルダ
            for i, t in enumerate(turns):
                at = stamp(t["t"])
                end = max(at, stamp(turns[i + 1]["t"])) if i + 1 < len(turns) else now
                if end < since:
                    continue
                seen = [c for (w, c, _) in hook.get(t["sid"], []) if at <= w <= end]
                votes = collections.Counter(r for r in map(root_of, t["paths"] + seen) if r)
                # 手がかりがないターン（「1で」のような短い返事）は、直前のターンの続きとみなす
                root = votes.most_common(1)[0][0] if votes else before or root_of(t["cwd"]) or t["cwd"]
                before = root
                if at < since or not root:
                    continue
                name = next((s for (_, _, s) in hook.get(t["sid"], []) if s), "")
                g = groups.setdefault(root, {"root": root, "place": short(root), "name": os.path.basename(root) or "ホーム",
                                             "last": 0, "turns": [], "today": 0, "total": 0})
                spent = t["busy"]
                g["turns"].append({"t": at, "session": name, "prompt": t["prompt"][:1500], "answer": t["answer"][:4000],
                                   "tools": t["tools"], "open": open_items(t["answer"]), "spent": spent})
                g["last"] = max(g["last"], at, t["seen"])
                g["total"] += spent
                if at >= midnight:
                    g["today"] += spent
        result = sorted(groups.values(), key=lambda g: -g["last"])
        for g in result:
            g["turns"].sort(key=lambda t: -t["t"])
            g["open"] = next((t["open"] for t in g["turns"] if t["open"]), [])
            g["logs"] = store.worklogs(g["root"])[:3]
        return result


# ---- 要約 ----

SCHEMA = {
    "type": "object",
    "properties": {
        "overall": {"type": "string", "description": "全体像（2〜4文）：今いちばん力を入れていること、並行して動いているもの、本人の判断を待っているもの"},
        "projects": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "place": {"type": "string", "description": "材料の「場所」をそのまま"},
                "now": {"type": "string", "description": "今の状況（1〜2文）"},
                "next": {"type": "array", "items": {"type": "string"}, "description": "やり残し・次にやること（あれば。3つまで）"},
                "done": {"type": "array", "items": {"type": "string"}, "description": "最近終わったこと（3つまで）"},
            },
            "required": ["place", "now", "next", "done"]}},
    },
    "required": ["overall", "projects"],
}

PROMPT = """あなたは、AI に並行して作業させている人のための「状況」を書く係です。
下の材料は、作業フォルダごとの最近のやりとり（頼んだこと・AI の最後の返事・返事から抜き出したやり残し）です。新しい順に並んでいます。
これを読み、全体像と、作業フォルダごとの今の状況、やり残し、最近終わったことを書いてください。
「使った時間」は、AI がその作業フォルダのやりとりで動いていた時間です。全体像では、時間の多いものを「今いちばん力を入れていること」として先に書き、ほかに並行しているものにも触れてください。

書き方：
- 日本語。短い文で、主語を補い、専門用語は避ける。です・ます調
- 材料に書かれていないことは書かない。推測で補わない
- やり残しは、返事で「未確認」「未解決」とされたもの、頼んだのにまだ終わっていないもの、本人の判断を待っているもの。終わったものは入れない
- 作業フォルダの「場所」は材料のとおりに書く
{mode}
{previous}
材料：
{material}
"""
MODES = {
    "update": "- 前の要約があれば、それを土台に、新しい材料で変わったところだけ直す",
    "tidy": "- 前の要約は参考にとどめ、材料から書き直す。終わったもの・重なっているものは消し、やり残しは本当に残っているものだけにする",
}
LIMIT = 70000  # 材料の上限（文字）


def material(groups, since=0):
    parts, size = [], 0
    for g in groups:
        lines = ["## 場所：%s（使った時間：今日 %s、ここ%d日で %s）" % (g["place"], span(g["today"]), DAYS, span(g["total"]))]
        if g["logs"]:
            lines.append("作業ログ：%s" % "、".join(g["logs"]))
        for t in g["turns"][:12]:
            when = datetime.datetime.fromtimestamp(t["t"]).strftime("%m/%d %H:%M")
            lines.append("- %s %s 頼んだこと：%s" % (when, t["session"], re.sub(r"\s+", " ", t["prompt"])[:300]))
            if t["answer"]:
                lines.append("  返事：%s" % re.sub(r"\s+", " ", t["answer"])[:700])
            if t["open"]:
                lines.append("  やり残し：%s" % " / ".join(t["open"]))
        text = "\n".join(lines)
        if size + len(text) > LIMIT:
            break
        parts.append(text)
        size += len(text)
    return "\n\n".join(parts)


def span(seconds):
    m = int(seconds // 60)
    return "%d時間%d分" % (m // 60, m % 60) if m >= 60 else "%d分" % m


def latest():
    files = sorted(glob.glob(os.path.join(DIR, "*.json")))
    for path in reversed(files):
        try:
            with open(path, encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            continue
    return None


def due(now, last, newest):
    """要約する時か：最後の SLOTS の時刻を過ぎていて、その時刻より前の要約しかなく、要約の後に新しいターンがある。"""
    at = datetime.datetime.fromtimestamp(now)
    slots = [at.replace(hour=h, minute=0, second=0, microsecond=0) for h in SLOTS]
    passed = [s for s in slots if s <= at] or [s - datetime.timedelta(days=1) for s in slots[-1:]]
    slot = passed[-1].timestamp()
    return last < slot and newest > last


def next_slot(now):
    at = datetime.datetime.fromtimestamp(now)
    for h in SLOTS:
        if at.hour < h:
            return "%d:00" % h
    return "明日 %d:00" % SLOTS[0]


def summarize(groups, mode="update", claude="claude", previous=None, run=subprocess.run):
    """AI に要約させて保存し、保存したものを返す。"""
    previous = previous if previous is not None else latest()
    prev = ""
    if previous:
        prev = "\n前の要約（%s）：\n%s\n" % (time.strftime("%m/%d %H:%M", time.localtime(previous["t"])),
                                           json.dumps({k: previous[k] for k in ("overall", "projects")}, ensure_ascii=False))
    prompt = PROMPT.format(mode=MODES[mode], previous=prev, material=material(groups))
    env = {k: v for k, v in os.environ.items() if not k.startswith("ZELLIJ")}  # hook に記録させない
    os.makedirs(DIR, exist_ok=True)
    done = run([claude, "-p", "--model", MODEL, "--tools", "", "--no-session-persistence", "--setting-sources", "",
                "--strict-mcp-config", "--output-format", "json", "--json-schema", json.dumps(SCHEMA)],
               input=prompt, capture_output=True, text=True, timeout=300, cwd=DIR, env=env)
    try:
        out = json.loads(done.stdout)
        found = out["structured_output"]
    except (ValueError, KeyError, TypeError):
        raise RuntimeError("要約に失敗しました：%s" % (done.stderr or done.stdout).strip()[:300])
    if out.get("is_error"):
        raise RuntimeError("要約に失敗しました：%s" % str(out.get("result"))[:300])
    known = {g["place"] for g in groups}
    found["projects"] = [p for p in found["projects"] if p.get("place") in known]
    saved = {"t": time.time(), "mode": mode, "overall": found["overall"], "projects": found["projects"]}
    name = os.path.join(DIR, time.strftime("%Y-%m-%d-%H%M%S") + ".json")
    with open(name + ".tmp", "w", encoding="utf-8") as f:
        json.dump(saved, f, ensure_ascii=False, indent=1)
    os.replace(name + ".tmp", name)
    for old in sorted(glob.glob(os.path.join(DIR, "*.json")))[:-KEEP]:
        os.remove(old)
    return saved
