#!/bin/bash
# agent-desk を動かす。
#   ./desk.sh start     サーバーを裏で起動する（もう動いていれば何もしない）
#   ./desk.sh stop      止める
#   ./desk.sh status    動いているか
#   ./desk.sh open      ブラウザで開く
#   ./desk.sh hooks     Claude Code の hook に記録を足す（~/.claude/settings.json。元の内容は .bak に残す）
#   ./desk.sh unhooks   足した hook を外す
# サーバーはターミナル（か Emacs）から起動する。launchd から起動すると ~/Documents を読めず、作業ログが出ない。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
STATE=$HOME/.local/state/agent-desk
SHARE=$HOME/.local/share/agent-desk
PORT=${AGENT_DESK_PORT:-8787}
PID=$STATE/server.pid
mkdir -p "$STATE"

running() { [ -f "$PID" ] && kill -0 "$(cat "$PID")" 2>/dev/null; }

case "${1:-}" in
  start)
    if running; then echo "動いています: http://localhost:$PORT/"; exit 0; fi
    nohup python3 "$HERE/desk/server.py" --port "$PORT" >>"$STATE/server.log" 2>&1 </dev/null &
    echo $! >"$PID"
    sleep 1
    if running; then echo "起動しました: http://localhost:$PORT/"; else echo "起動できませんでした（$STATE/server.log）"; exit 1; fi ;;
  stop)
    if running; then kill "$(cat "$PID")"; rm -f "$PID"; echo "止めました"; else echo "動いていません"; fi ;;
  status)
    if running; then echo "動いています: http://localhost:$PORT/（pid $(cat "$PID")）"; else echo "動いていません"; exit 1; fi ;;
  open)
    open "http://localhost:$PORT/" ;;
  hooks|unhooks)
    mkdir -p "$SHARE"
    [ "$1" = hooks ] && cp "$HERE/desk/hook.py" "$SHARE/hook.py"
    /usr/bin/python3 - "$1" "$SHARE/hook.py" <<'PY'
import json, os, shutil, sys, time
mode, script = sys.argv[1], sys.argv[2]
path = os.path.expanduser("~/.claude/settings.json")
command = '[ -n "$ZELLIJ_SESSION_NAME" ] && /usr/bin/python3 %s; exit 0' % script
events = {"SessionStart": None, "UserPromptSubmit": None, "PreToolUse": "AskUserQuestion", "PermissionRequest": None,
          "PostToolUse": None, "PostToolUseFailure": None, "Notification": None, "Stop": None, "StopFailure": None,
          "SessionEnd": None}
with open(path, encoding="utf-8") as f:
    settings = json.load(f)
hooks = settings.setdefault("hooks", {})
ours = lambda group: any(h.get("command") == command for h in group.get("hooks", []))
changed = 0
for event, matcher in events.items():
    groups = hooks.setdefault(event, [])
    kept = [g for g in groups if not ours(g)]
    if mode == "hooks":
        group = {"hooks": [{"type": "command", "command": command, "timeout": 5}]}
        if matcher:
            group = {"matcher": matcher, **group}
        kept.append(group)
    changed += kept != groups
    hooks[event] = kept
    if not kept:
        del hooks[event]
if changed:
    backup = path + ".bak-agent-desk-" + time.strftime("%Y%m%d-%H%M%S")
    shutil.copy2(path, backup)
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(settings, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(path + ".tmp", path)
    print("書き換えました（元の内容: %s）" % backup)
else:
    print("変更はありません")
PY
    [ "$1" = hooks ] && echo "記録が始まります（動いている Claude Code も、設定を読み直した数秒後から記録される）"
    ;;
  *) sed -n '2,9p' "$0"; exit 1 ;;
esac
