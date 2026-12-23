#!/bin/bash
# agent-desk を動かす。~/.bin/desk（./desk.sh install で置く）からも同じように使える。
#   desk                サーバーが止まっていれば起動して、ブラウザで開く
#   desk start          サーバーを裏で起動する（もう動いていれば何もしない）
#   desk stop           止める（止めなくても、画面を閉じて10分たてば自分で止まる）
#   desk status         動いているか
#   desk open           ブラウザで開く
#   desk hooks          Claude Code の hook に記録を足す（~/.claude/settings.json。元の内容は .bak に残す）
#   desk unhooks        足した hook を外す
#   desk install        ~/.bin/desk を置く
#   desk list|history|screen|today|worklog|send …   まとめ役と同じ道具（desk/cli.py）
# サーバーはターミナル（か Emacs）から起動する。launchd から起動すると ~/Documents を読めず、作業ログが出ない。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
STATE=$HOME/.local/state/agent-desk
SHARE=$HOME/.local/share/agent-desk
PORT=${AGENT_DESK_PORT:-8787}
PID=$STATE/server.pid
mkdir -p "$STATE"

running() { [ -f "$PID" ] && kill -0 "$(cat "$PID")" 2>/dev/null; }

start() {
  if running; then echo "動いています: http://localhost:$PORT/"; return 0; fi
  nohup python3 "$HERE/desk/server.py" --port "$PORT" >>"$STATE/server.log" 2>&1 </dev/null &
  echo $! >"$PID"
  sleep 1
  if running; then echo "起動しました: http://localhost:$PORT/"; else echo "起動できませんでした（$STATE/server.log）"; exit 1; fi
}

case "${1:-up}" in
  up)
    start
    open "http://localhost:$PORT/" ;;
  start)
    start ;;
  install)
    mkdir -p "$HOME/.bin"
    printf '#!/bin/bash\n# agent-desk のコマンド。中身は %s（desk.sh install で置いたもの）\nexec "%s" "$@"\n' "$HERE/desk.sh" "$HERE/desk.sh" >"$HOME/.bin/desk"
    chmod +x "$HOME/.bin/desk"
    echo "置きました: ~/.bin/desk" ;;
  list|history|screen|today|worklog|send)
    exec python3 "$HERE/desk/cli.py" "$@" ;;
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
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
