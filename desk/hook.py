#!/usr/bin/python3
"""Claude Code の hook から呼ばれ、起きたことを1行ずつ events.jsonl に足す。

zellij のペインで動いている Claude Code だけを記録する（打ち込み先が分かるものだけ）。
何があっても Claude Code を止めないよう、失敗しても黙って 0 で終わる。
macOS の /usr/bin/python3（3.9）で動かすので、新しい書き方を使わない。
"""
import json, os, sys, time

STATE = os.path.join(os.path.expanduser("~"), ".local", "state", "agent-desk")
SHORT = 400


def cut(text, n=SHORT):
    text = " ".join(str(text or "").split())
    return text if len(text) <= n else text[:n] + "…"


def tool_input(name, given):
    """道具の入力から、何をしているか分かる短い文を作る。"""
    if not isinstance(given, dict):
        return ""
    for key in ("command", "file_path", "path", "pattern", "url", "query", "description", "prompt", "skill"):
        if given.get(key):
            return cut(given[key], 200)
    return ""


def record(data, env):
    session, pane = env.get("ZELLIJ_SESSION_NAME"), env.get("ZELLIJ_PANE_ID")
    if not session or not pane:
        return None
    event = data.get("hook_event_name") or ""
    line = {"t": round(time.time(), 3), "session": session, "pane": "terminal_" + pane, "event": event,
            "sid": data.get("session_id") or "", "transcript": data.get("transcript_path") or "",
            "cwd": data.get("cwd") or ""}
    tool = data.get("tool_name") or ""
    if tool:
        line["tool"] = tool
        line["input"] = tool_input(tool, data.get("tool_input"))
    if event == "PreToolUse" and tool == "AskUserQuestion":
        line["questions"] = (data.get("tool_input") or {}).get("questions") or []
    if event == "Notification":
        line["type"] = data.get("notification_type") or ""
        line["message"] = cut(data.get("message"))
    if event == "UserPromptSubmit":
        line["prompt"] = cut(data.get("prompt"), 1000)
    if event in ("Stop", "StopFailure") and data.get("last_assistant_message"):
        line["last"] = cut(data.get("last_assistant_message"), 1000)
    if event == "StopFailure":
        line["message"] = cut(data.get("error") or data.get("message"))
    return line


def main():
    try:
        line = record(json.load(sys.stdin), os.environ)
        if line:
            os.makedirs(STATE, exist_ok=True)
            with open(os.path.join(STATE, "events.jsonl"), "a", encoding="utf-8") as f:
                f.write(json.dumps(line, ensure_ascii=False) + "\n")
    except Exception:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
