"""Claude Code の状況：版、モデルと考える深さ、スキル、MCP、プラグイン、hook。設定ファイルを読むだけ。

秘密が入りうるところ（MCP の env・args・headers、URL のパスや問い合わせ）は読み出さない。
出すのは名前と種類（stdio ならコマンドの名前、http ならホスト名）だけ。
"""
import glob, json, os, re, subprocess, time, urllib.parse

HOME = os.path.expanduser("~")
CLAUDE = os.path.join(HOME, ".claude")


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
    words = re.sub(r"\s+", " ", desc.group(1)).strip() if desc else ""
    first = re.split(r"(?<=[。.])\s", words)[0] if words else ""
    return (name.group(1).strip() if name else ""), first[:120]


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


class Info:
    def __init__(self, ttl=60):
        self.ttl, self.at, self.cached, self.version = ttl, 0, None, ("", 0)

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
            return self.cached
        settings = load(os.path.join(CLAUDE, "settings.json"))
        state = load(os.path.join(HOME, ".claude.json"))
        usage = state.get("skillUsage") or {}

        def used(name):
            u = usage.get(name) or {}
            return {"count": u.get("usageCount", 0), "last": (u.get("lastUsedAt") or 0) / 1000}

        skills = []
        for path in sorted(glob.glob(os.path.join(CLAUDE, "skills", "*", "SKILL.md"))):
            name, desc = front(path)
            name = name or os.path.basename(os.path.dirname(path))
            skills.append({"name": name, "desc": desc, "from": "自分の", **used(name)})

        plugins, mcp = [], []
        installed = (load(os.path.join(CLAUDE, "plugins", "installed_plugins.json")).get("plugins") or {})
        enabled = settings.get("enabledPlugins") or {}
        for key, copies in sorted(installed.items()):
            copy = (copies or [{}])[-1]
            on = bool(enabled.get(key))
            base = copy.get("installPath") or ""
            plugin = key.split("@")[0]
            mine = [front(p) for p in sorted(glob.glob(os.path.join(base, "skills", "*", "SKILL.md")))]
            servers = (load(os.path.join(base, ".mcp.json")).get("mcpServers") or {})
            plugins.append({"name": key, "version": copy.get("version", ""), "on": on, "skills": len(mine), "mcp": len(servers)})
            if on:
                for name, desc in mine:
                    full = "%s:%s" % (plugin, name)
                    skills.append({"name": full, "desc": desc, "from": "プラグイン", **used(full)})
                for name, spec in servers.items():
                    mcp.append({"name": name, "kind": server_kind(spec), "scope": "プラグイン " + plugin})
        for name, spec in (state.get("mcpServers") or {}).items():
            mcp.append({"name": name, "kind": server_kind(spec), "scope": "どこでも"})
        for project, conf in (state.get("projects") or {}).items():
            for name, spec in (conf.get("mcpServers") or {}).items():
                mcp.append({"name": name, "kind": server_kind(spec), "scope": short(project)})

        hooks = []
        for event, groups in (settings.get("hooks") or {}).items():
            for g in groups:
                for h in g.get("hooks") or []:
                    command = str(h.get("command") or "")
                    script = re.findall(r"[\w.-]+\.(?:py|sh|js|ts|rb)\b", command)
                    hooks.append({"event": event, "matcher": g.get("matcher", ""),
                                  "what": script[-1] if script else os.path.basename(command.split()[0]) if command.split() else h.get("type", "")})

        efforts = {m: (v or {}).get("effortLevel", "") for m, v in (settings.get("modelSettings") or {}).items()}
        self.cached = {
            "version": self.claude_version(claude),
            "model": settings.get("model", ""), "effort": settings.get("effortLevel", ""), "efforts": efforts,
            "mode": (settings.get("permissions") or {}).get("defaultMode", "") or ("auto" if settings.get("autoMode") else ""),
            "skills": sorted(skills, key=lambda s: (-s["last"], s["name"])),
            "mcp": mcp, "plugins": plugins, "hooks": hooks,
        }
        self.at = time.time()
        return self.cached
