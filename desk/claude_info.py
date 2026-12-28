"""Claude Code の状況：使用量、版、モデルと考える深さ、スキル、MCP、プラグイン、hook。

読むのは設定ファイルと、ステータスラインが残す使用量（~/.claude/zellij-send-usage.json の rate_limits だけ）。
画面で選んだときだけ ~/.claude/settings.json の決まった項目（model・effortLevel・modelSettings の effortLevel・
skillOverrides・enabledPlugins・deniedMcpServers）を書き換える。書く前の写しを BACKUP に残す。hook は書き換えない。

秘密が入りうるところ（MCP の env・args・headers、URL のパスや問い合わせ）は読み出さない。
出すのは名前と種類（stdio ならコマンドの名前、http ならホスト名）だけ。
"""
import glob, json, os, re, subprocess, tempfile, threading, time, urllib.parse

HOME = os.path.expanduser("~")
CLAUDE = os.path.join(HOME, ".claude")
BACKUP = os.path.join(HOME, ".local", "state", "agent-desk", "settings-backup")
KEEP_BACKUP = 30
EFFORTS = ("low", "medium", "high", "xhigh", "max")
MODELS = ("opus", "fable", "sonnet", "haiku", "claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5")
SKILL_STATES = {"on": "使う", "name-only": "名前だけ見せる", "user-invocable-only": "自分で呼ぶときだけ", "off": "切る"}


def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def front(path):
    """SKILL.md の先頭の name と description（description は最初の一文）。"""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read(4000)
    except OSError:
        return "", ""
    m = re.match(r"^---\n(.*?)\n---", text, re.S)
    head = m.group(1) if m else ""
    name = re.search(r"^name:\s*(.+)$", head, re.M)
    desc = re.search(r"^description:\s*(?:[>|]-?\s*\n)?((?:.+\n?)+?)(?=^\w[\w-]*:|\Z)", head, re.M)
    words = re.sub(r"\s+", " ", desc.group(1)).strip().strip("\"'") if desc else ""
    first = re.split(r"(?<=[。.])\s", words)[0] if words else ""
    return (name.group(1).strip() if name else ""), first[:120]


def can_call(path):
    """人が /名前 で呼べるスキルか（SKILL.md に user-invocable: false とあれば呼べない）。"""
    try:
        with open(path, encoding="utf-8") as f:
            head = f.read(4000).split("\n---", 1)[0]
    except OSError:
        return False
    return not re.search(r"^user-invocable:\s*false\s*$", head, re.M)


def server_kind(spec):
    """MCP サーバーの種類だけ（秘密が入りうる引数や URL のパスは出さない）。"""
    kind = spec.get("type") or ("stdio" if spec.get("command") else "http" if spec.get("url") else "")
    if spec.get("command"):
        return "%s（%s）" % (kind, os.path.basename(str(spec["command"])))
    if spec.get("url"):
        return "%s（%s）" % (kind, urllib.parse.urlparse(str(spec["url"])).hostname or "")
    return kind


def short(path):
    return "~" + path[len(HOME):] if path.startswith(HOME) else path


def usage():
    """5時間と7日の使用割合（/usage と同じ数字）。ステータスラインのフックが最後に書いた時刻も返す。"""
    path = os.path.join(CLAUDE, "zellij-send-usage.json")
    limits = load(path).get("rate_limits") or {}
    out = {}
    for key in ("five_hour", "seven_day"):
        v = limits.get(key) or {}
        if isinstance(v.get("used_percentage"), (int, float)):
            out[key] = {"used": v["used_percentage"], "resets": v.get("resets_at") or 0}
    if out:
        out["at"] = os.path.getmtime(path)
    return out


def write_settings(path, settings, before):
    """書く前の写しを残してから、同じ書き方（2字下げ・そのままの日本語・末尾の改行）でまとめて置き換える。"""
    os.makedirs(BACKUP, exist_ok=True)
    with open(os.path.join(BACKUP, time.strftime("settings-%Y-%m-%d-%H%M%S.json")), "w", encoding="utf-8") as f:
        f.write(before)
    for old in sorted(glob.glob(os.path.join(BACKUP, "settings-*.json")))[:-KEEP_BACKUP]:
        os.remove(old)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".settings-")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(json.dumps(settings, indent=2, ensure_ascii=False) + "\n")
    os.chmod(tmp, os.stat(path).st_mode & 0o777)
    os.replace(tmp, path)


class Info:
    def __init__(self, ttl=60):
        self.ttl, self.at, self.cached, self.version = ttl, 0, None, ("", 0)
        self.lock = threading.Lock()

    MODEL_KEYS = ("model", "effortLevel", "modelSettings")

    def model_snapshot(self):
        """全体の設定のモデルと考える深さ。/model・/effort はセッションの中から打っても全体の既定として保存するので、
        会話の相手だけを変えたいときは、打ち込む前にこれを取り、あとで restore_models で戻す。"""
        settings = load(os.path.join(CLAUDE, "settings.json"))
        return {k: settings[k] for k in self.MODEL_KEYS if k in settings}

    def restore_models(self, snapshot):
        """モデルと考える深さだけを snapshot に戻す（ほかの項目は今のまま）。戻したら True。"""
        path = os.path.join(CLAUDE, "settings.json")
        with self.lock:
            with open(path, encoding="utf-8") as f:
                before = f.read()
            settings = json.loads(before)
            if {k: settings[k] for k in self.MODEL_KEYS if k in settings} == snapshot:
                return False
            for k in self.MODEL_KEYS:
                settings.pop(k, None)
            settings.update(snapshot)
            write_settings(path, settings, before)
            self.at = 0
        return True

    def set(self, part, name, value):
        """画面で選んだ設定を ~/.claude/settings.json に書く。選べる値以外は断る。"""
        path = os.path.join(CLAUDE, "settings.json")
        with self.lock:
            with open(path, encoding="utf-8") as f:
                before = f.read()
            settings = json.loads(before)  # 読めない設定ファイルには書かない
            self.at = 0
            now = self.read()
            if part == "model":
                if value and value not in now["choices"]["models"]:
                    raise ValueError("選べないモデルです：%s" % value)
                settings["model"] = value
                if not value:
                    settings.pop("model")
            elif part == "effort":
                if value and value not in EFFORTS:
                    raise ValueError("選べない考える深さです：%s" % value)
                if not name:
                    settings["effortLevel"] = value
                    if not value:
                        settings.pop("effortLevel")
                else:
                    if name not in now["choices"]["models"]:
                        raise ValueError("知らないモデルです：%s" % name)
                    per = settings.setdefault("modelSettings", {}).setdefault(name, {})
                    per["effortLevel"] = value
                    if not value:
                        per.pop("effortLevel", None)
                        if not per:
                            settings["modelSettings"].pop(name)
                        if not settings["modelSettings"]:
                            settings.pop("modelSettings")
            elif part == "skill":
                if name not in [x["name"] for x in now["skills"]] or value not in SKILL_STATES:
                    raise ValueError("変えられないスキルか値です：%s %s" % (name, value))
                over = settings.setdefault("skillOverrides", {})
                over[name] = value
                if value == "on":
                    over.pop(name)
                if not over:
                    settings.pop("skillOverrides")
            elif part == "plugin":
                if name not in [x["name"] for x in now["plugins"]] or not isinstance(value, bool):
                    raise ValueError("変えられないプラグインです：%s" % name)
                settings.setdefault("enabledPlugins", {})[name] = value
            elif part == "mcp":
                if name not in [x["name"] for x in now["mcp"] if x["can"]] or not isinstance(value, bool):
                    raise ValueError("ここでは入り切りできない MCP です：%s" % name)
                denied = [d for d in settings.get("deniedMcpServers") or [] if d.get("serverName") != name]
                if not value:
                    denied.append({"serverName": name})
                settings["deniedMcpServers"] = denied
                if not denied:
                    settings.pop("deniedMcpServers")
            else:
                raise ValueError("変えられない項目です：%s" % part)
            write_settings(path, settings, before)
            self.at = 0
        return self.read()

    def claude_version(self, claude):
        if claude and time.time() - self.version[1] > 600:
            try:
                out = subprocess.run([claude, "--version"], capture_output=True, text=True, timeout=10).stdout
                self.version = (out.split()[0] if out.split() else "", time.time())
            except (OSError, subprocess.TimeoutExpired):
                self.version = ("", time.time())
        return self.version[0]

    def read(self, claude=None):
        if self.cached and time.time() - self.at < self.ttl:
            return dict(self.cached, usage=usage())
        settings = load(os.path.join(CLAUDE, "settings.json"))
        state = load(os.path.join(HOME, ".claude.json"))
        counts = state.get("skillUsage") or {}
        overrides = settings.get("skillOverrides") or {}
        denied = {d.get("serverName") for d in settings.get("deniedMcpServers") or [] if isinstance(d, dict)}

        def used(name):
            u = counts.get(name) or {}
            return {"count": u.get("usageCount", 0), "last": (u.get("lastUsedAt") or 0) / 1000}

        skills = []
        for path in sorted(glob.glob(os.path.join(CLAUDE, "skills", "*", "SKILL.md"))):
            name, desc = front(path)
            name = name or os.path.basename(os.path.dirname(path))
            skills.append({"name": name, "desc": desc, "from": "自分の", "state": overrides.get(name, "on"), "call": can_call(path), **used(name)})

        plugins, mcp = [], []
        installed = (load(os.path.join(CLAUDE, "plugins", "installed_plugins.json")).get("plugins") or {})
        enabled = settings.get("enabledPlugins") or {}
        for key, copies in sorted(installed.items()):
            copy = (copies or [{}])[-1]
            on = bool(enabled.get(key))
            base = copy.get("installPath") or ""
            plugin = key.split("@")[0]
            mine = [(*front(p), can_call(p)) for p in sorted(glob.glob(os.path.join(base, "skills", "*", "SKILL.md")))]
            servers = (load(os.path.join(base, ".mcp.json")).get("mcpServers") or {})
            plugins.append({"name": key, "version": copy.get("version", ""), "on": on, "skills": len(mine), "mcp": len(servers)})
            if on:
                for name, desc, call in mine:
                    full = "%s:%s" % (plugin, name)
                    skills.append({"name": full, "desc": desc, "from": "プラグイン", "state": overrides.get(full, "on"), "call": call, **used(full)})
                for name, spec in servers.items():
                    mcp.append({"name": name, "kind": server_kind(spec), "scope": "プラグイン " + plugin, "can": False, "on": True})
        for name, spec in (state.get("mcpServers") or {}).items():
            mcp.append({"name": name, "kind": server_kind(spec), "scope": "どこでも", "can": True, "on": name not in denied})
        for project, conf in (state.get("projects") or {}).items():
            for name, spec in (conf.get("mcpServers") or {}).items():
                mcp.append({"name": name, "kind": server_kind(spec), "scope": short(project), "can": True, "on": name not in denied})

        hooks = []
        for event, groups in (settings.get("hooks") or {}).items():
            for g in groups:
                for h in g.get("hooks") or []:
                    command = str(h.get("command") or "")
                    script = re.findall(r"[\w.-]+\.(?:py|sh|js|ts|rb)\b", command)
                    hooks.append({"event": event, "matcher": g.get("matcher", ""),
                                  "what": script[-1] if script else os.path.basename(command.split()[0]) if command.split() else h.get("type", "")})

        efforts = {m: (v or {}).get("effortLevel", "") for m, v in (settings.get("modelSettings") or {}).items()}
        models = list(MODELS) + [m for m in efforts if m not in MODELS]
        if settings.get("model") and settings["model"] not in models:
            models.append(settings["model"])
        self.cached = {
            "version": self.claude_version(claude),
            "model": settings.get("model", ""), "effort": settings.get("effortLevel", ""), "efforts": efforts,
            "mode": (settings.get("permissions") or {}).get("defaultMode", "") or ("auto" if settings.get("autoMode") else ""),
            "skills": sorted(skills, key=lambda s: (-s["last"], s["name"])),
            "mcp": mcp, "plugins": plugins, "hooks": hooks, "off": [n for n, v in overrides.items() if v == "off"],
            "choices": {"models": models, "efforts": list(EFFORTS), "skills": SKILL_STATES},
        }
        self.at = time.time()
        return dict(self.cached, usage=usage())
