"""スラッシュコマンドの一覧と、選んだときの動き。zellij は呼ばない。

ペインに `/` を打って一覧を読み取ることはしない。組み込みは下の小さな表、スキルは claude_info が読んでいるものと、
claude.ai から同期されたもの、自作のコマンド、作業フォルダの .claude の分。表にない名前も打てる（画面が開くものとして扱う）。

動き（kind）：
  desk    desk にもうある機能を開く（opens）。ペインには打たない
  send    打てば済む
  text    文を添えるもの。返事の欄に `/名前 ` を入れる
  screen  画面が開くもの・分からないもの。打って、そのまま直接操作に入る

2026-12-29 実測（Claude Code v2.1.358 / zellij 0.46、会話のない使い捨てのペイン）：
- 打ってから 0.2 秒以内に画面が開き、Esc 1回（/config は2回）で入力待ちに戻る：
  mcp config permissions resume plugin memory hooks skills tasks theme help rewind status usage export ide login
  fast sandbox workflows add-dir privacy-settings（goal と cost も開く。戻るところは確かめていない）
- 画面は開かず、会話の欄に結果が出る：context output-style compact clear copy（返事がないとき） diff reload-skills reload-plugins
- `/agents` はなくなっていた。`/doctor` は AI が動く（文を添えるものの仲間）。`/branch` は会話を枝分かれさせて、そちらへ移る
- 知らない名前は `Unknown command` と出るだけで、画面は開かない
"""
import glob, json, os, re, threading, time

import claude_info

HOME = os.path.expanduser("~")
NAME = re.compile(r"^[A-Za-z0-9][\w:.-]{0,99}$")
USED = os.path.expanduser("~/.local/state/agent-desk/commands.json")  # 選んだ回数
LOCK = threading.Lock()

# 名前, 動き, 一言, （desk なら開くもの）
BUILTIN = [
    ("compact", "send", "ここまでの会話を要約して、文脈を空ける"),
    ("clear", "send", "会話を空にして始め直す（前の会話は /resume に残る）"),
    ("model", "desk", "モデルを変える", "model"),
    ("effort", "desk", "考える深さを変える", "effort"),
    ("usage", "desk", "使用量を見る", "usage"),
    ("status", "desk", "Claude の状況を見る", "usage"),
    ("cost", "desk", "使用量を見る", "usage"),
    ("exit", "desk", "終える", "quit"),
    ("quit", "desk", "終える", "quit"),
    ("context", "send", "文脈を何が占めているかを出す"),
    ("resume", "screen", "前の会話に戻る"),
    ("rewind", "screen", "会話かコードを、前の時点に戻す"),
    ("mcp", "screen", "MCP サーバーを見る・つなぐ"),
    ("config", "screen", "設定"),
    ("permissions", "screen", "許可の決まり"),
    ("plugin", "screen", "プラグイン"),
    ("memory", "screen", "CLAUDE.md と記憶"),
    ("hooks", "screen", "hook の一覧"),
    ("skills", "screen", "スキルの一覧"),
    ("tasks", "screen", "裏で動いている作業"),
    ("workflows", "screen", "ワークフローの一覧"),
    ("add-dir", "screen", "触ってよいフォルダを足す"),
    ("goal", "screen", "止まる前に確かめる目標"),
    ("export", "screen", "会話を書き出す"),
    ("copy", "screen", "最後の返事を写し取る"),
    ("fast", "screen", "速いモード"),
    ("sandbox", "screen", "サンドボックス"),
    ("theme", "screen", "色"),
    ("ide", "screen", "エディタとのつながり"),
    ("login", "screen", "サインインし直す"),
    ("help", "screen", "ヘルプ"),
    ("output-style", "send", "返事の書き方の一覧を出す"),
    ("reload-skills", "send", "スキルを読み直す"),
    ("reload-plugins", "send", "プラグインを読み直す"),
    ("rename", "text", "会話に名前を付ける"),
    ("btw", "text", "作業を止めずに、脇の質問をする"),
    ("code-review", "text", "変更を見直す"),
    ("simplify", "text", "変更したコードを整える"),
    ("security-review", "text", "変更の安全を見直す"),
    ("verify", "text", "変更が動くか試す"),
    ("loop", "text", "くり返し頼む"),
    ("schedule", "text", "クラウドで決まった時刻に動かす"),
    ("init", "text", "CLAUDE.md を作る"),
    ("doctor", "text", "Claude Code の不具合を調べる"),
]
CONFIRM = {"clear": "いまの会話を空にして始め直します（前の会話は /resume で戻せます）。送りますか？"}


def from_files(pattern, origin, prefix=""):
    """スキル（SKILL.md）か自作のコマンド（名前.md）のファイルから、一覧の項目を作る。"""
    found = []
    for path in sorted(glob.glob(pattern)):
        name, word = claude_info.front(path)
        if os.path.basename(path) == "SKILL.md":
            name = name or os.path.basename(os.path.dirname(path))
            if not claude_info.can_call(path):
                continue
        else:
            name = os.path.basename(path)[:-3]  # コマンドの名前はファイルの名前
        if NAME.match(prefix + name):
            found.append({"name": prefix + name, "kind": "text", "word": word, "from": origin})
    return found


def project_dirs(cwd):
    """作業フォルダから git のリポジトリの根まで（リポジトリでなければ作業フォルダだけ）。"""
    dirs, at = [], os.path.abspath(cwd)
    while at.startswith(HOME + os.sep):
        dirs.append(at)
        if os.path.exists(os.path.join(at, ".git")):
            return dirs
        at = os.path.dirname(at)
    return dirs[:1]


def used(path=None):
    try:
        with open(path or USED, encoding="utf-8") as f:
            counts = json.load(f)
        return counts if isinstance(counts, dict) else {}
    except (OSError, ValueError):
        return {}


def note_used(name, path=None):
    path = path or USED
    with LOCK:
        counts = used(path)
        counts[name] = {"count": (counts.get(name) or {}).get("count", 0) + 1, "last": time.time()}
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".new", "w", encoding="utf-8") as f:
            json.dump(counts, f, ensure_ascii=False)
        os.replace(path + ".new", path)


def catalog(info, cwd):
    """選べるコマンドの一覧（よく使うものから）。info は claude_info.Info.read() の中身。"""
    claude = claude_info.CLAUDE
    items = [{"name": b[0], "kind": b[1], "word": b[2], "from": "", "opens": b[3] if len(b) > 3 else ""} for b in BUILTIN]
    for folder in project_dirs(cwd) if cwd else []:
        items += from_files(os.path.join(folder, ".claude", "skills", "*", "SKILL.md"), "プロジェクト")
        items += from_files(os.path.join(folder, ".claude", "commands", "*.md"), "プロジェクト")
    items += [{"name": s["name"], "kind": "text", "word": s["desc"], "from": s["from"]} for s in info["skills"] if s.get("call", True)]
    items += from_files(os.path.join(claude, "commands", "*.md"), "自分の")
    installed = claude_info.load(os.path.join(claude, "plugins", "installed_plugins.json")).get("plugins") or {}
    for plugin in info["plugins"]:
        copy = (installed.get(plugin["name"]) or [{}])[-1]
        if plugin["on"] and copy.get("installPath"):
            items += from_files(os.path.join(copy["installPath"], "commands", "*.md"), "プラグイン", plugin["name"].split("@")[0] + ":")
    items += from_files(os.path.join(claude, "skills", "synced", "*", "*", "SKILL.md"), "claude.ai")
    off = set(info.get("off") or [])
    claude_count = {s["name"]: s["count"] for s in info["skills"]}
    mine, seen, out = used(), set(), []
    for item in items:  # 同じ名前は、先に出てきたもの（組み込み → プロジェクト → 自分の）
        if item["name"] in seen or (item["name"] in off and item["from"]):
            continue
        seen.add(item["name"])
        item["count"] = max((mine.get(item["name"]) or {}).get("count", 0), claude_count.get(item["name"], 0))
        out.append(item)
    return sorted(out, key=lambda item: -item["count"])  # 同じ回数なら、上の順のまま
