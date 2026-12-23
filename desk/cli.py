"""まとめ役（manager/ の Claude Code）が使うコマンド。zellij と記録を直接読む（サーバーを通さない）。

  desk list                     セッションの一覧（状態・題名・今していること・最後に頼んだこと）
  desk history <セッション> [件数]  頼んだこと・使った道具・返事の要点（新しい順）
  desk screen <セッション>        今の画面
  desk today [YYYY-MM-DD]       その日に動いたセッションごとの、頼んだことと返事（閉じたセッションも含む）
  desk worklog <セッション> [日付]  作業ログ（.zellij-send/worklog-*.md）
  desk send <セッション> <文>      本人に頼まれた文を、そのセッションに打ち込む（質問・許可を待っているときは断る）
"""
import datetime, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import server, store

LABEL = {"working": "作業中", "asking": "質問", "permission": "許可待ち", "done": "終わった", "idle": "待機",
         "error": "エラー", "ended": "終了", "unknown": "不明"}


def ago(since):
    if not since:
        return ""
    s = max(0, time.time() - since)
    return "%d秒前" % s if s < 60 else "%d分前" % (s // 60) if s < 3600 else "%d時間%d分前" % (s // 3600, s % 3600 // 60)


def one(text, n=200):
    text = " ".join((text or "").split())
    return text if len(text) <= n else text[:n] + "…"


def card_of(desk, session):
    for card in desk.cards():
        if card["session"] == session:
            return card
    raise server.Problem("%s というセッションはありません（desk list で名前を見る）" % session)


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    desk, command, args = server.Desk(), argv[0], argv[1:]
    if command == "list":
        for c in desk.cards():
            print("■ %s  [%s %s]  %s" % (c["session"], LABEL.get(c["state"], c["state"]), ago(c["since"]), c["title"]))
            print("  場所: %s" % server.short(c["cwd"]))
            if c["question"]:
                for q in c["question"]:
                    print("  質問: %s  選択肢: %s" % (one(q.get("question")), " / ".join(o.get("label", "") for o in q.get("options", []))))
            if c["permission"]:
                print("  許可待ち: %s %s" % (c["permission"]["tool"], one(c["permission"]["input"])))
            now = c["doing"] if c["state"] == "working" else (c["last"] or "")
            for label, text in (("いま", now), ("まとめ", c["summary"]), ("最後に頼んだこと", c["prompt"])):
                if text:
                    print("  %s: %s" % (label, one(text)))
    elif command == "history":
        card = card_of(desk, args[0])
        for t in store.history(card["transcript"], limit=int(args[1]) if len(args) > 1 else 10)["turns"]:
            print("● %s  %s" % (t["t"][:16].replace("T", " "), one(t["prompt"], 400)))
            if t["tools"]:
                print("  道具: " + " ".join("%s×%d" % kv for kv in t["tools"].items()))
            if t["answer"]:
                print("  返事: " + one(t["answer"], 800))
    elif command == "screen":
        card = card_of(desk, args[0])
        print(desk.screen(card["session"], card["pane"]))
    elif command == "today":
        day = datetime.date.fromisoformat(args[0]) if args else datetime.date.today()
        events = store.Events()
        events.refresh()
        everything = [e for es in events.by_pane.values() for e in es]
        report = store.day_report(everything, day, desk.cards())
        if not report:
            print("%s に動いたセッションの記録はありません（記録は hook を入れた 2026-12-23 から）" % day)
        for r in report:
            print("■ %s  %s  （%s）" % (r["session"], r["title"], server.short(r["cwd"])))
            for t in r["turns"]:
                print("  ● %s" % one(t["prompt"], 300))
                if t["answer"]:
                    print("    返事: " + one(t["answer"], 500))
            for name in r["worklogs"]:
                print("  作業ログ: %s/.zellij-send/%s" % (server.short(r["cwd"]), name))
    elif command == "worklog":
        card = card_of(desk, args[0])
        names = store.worklogs(card["cwd"])
        name = "worklog-%s.md" % args[1] if len(args) > 1 else (names[0] if names else "")
        print(store.worklog(card["cwd"], name) if name else "作業ログはありません")
    elif command == "send":
        card = card_of(desk, args[0])
        desk.send(card["session"], card["pane"], " ".join(args[1:]), guard=True)
        print("%s に送りました" % card["session"])
    else:
        print(__doc__)
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (server.Problem, IndexError, ValueError, OSError) as e:
        print("できませんでした: %s" % (e or "引数が足りません"), file=sys.stderr)
        sys.exit(1)
