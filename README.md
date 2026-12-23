# agent-desk

zellij で同時に動かしている AI（Claude Code など）を、ブラウザの1画面で見て、返事をする。

- セッションごとにカードが並ぶ。状態（作業中・質問・許可待ち・終わった・待機）と経過時間、今していること、最後に頼んだことが出る
- 返事待ち（質問・許可待ち）のカードが先頭に来る。選択肢はボタンで答えられる
- 返事の欄に書いて ⌘Enter（か「送る」）で、そのセッションに打ち込む。「中断」は Esc
- 「画面」でそのペインの今の画面を見て、↑↓・Enter・Esc・数字のキーを送れる
- 「履歴」で、そのセッションで頼んだこと・使った道具・返事の要点が新しい順に並ぶ。`.zellij-send/worklog-*.md`（zellij-send の `Q` で書かせる作業ログ）があれば、それも読める
- ブラウザの通知を許可すると、画面を見ていないときに「質問」「許可待ち」「終わった」を知らせる

Emacs で別の作業をしながらなら zellij-send のダッシュボード、AI を何本も同時に動かして返事をさばくときはこちら、という使い分けを想定している。

## 使い方

```sh
./desk.sh hooks     # 最初に1回。Claude Code の hook に記録を足す（~/.claude/settings.json。元の内容は .bak-agent-desk-日時 に残る）
./desk.sh start     # サーバーを裏で起動する
./desk.sh open      # http://localhost:8787/ を開く
./desk.sh stop      # 止める
./desk.sh unhooks   # hook を外す
```

サーバーはターミナルか Emacs から起動する（launchd から起動すると `~/Documents` が読めず、作業ログが出ない）。Safari の「ファイル → Dock に追加」で、独立したウィンドウとしても使える。

## しくみ

| 何を | どこから |
|---|---|
| セッションとペイン | `zellij list-sessions`、`zellij action list-panes --json`（claude・codex・agy が動いているペインだけ） |
| 状態・質問・許可の中身 | hook が `~/.local/state/agent-desk/events.jsonl` に足す記録。記録がまだないセッションは、Claude Code が zellij に知らせている状態（`program_status`）で代わりにする |
| 今していることの一行 | 最後に使った道具（hook の記録）。なければ Claude Code が zellij に知らせている一行のまとめ |
| 履歴と題名 | Claude Code の会話記録（`~/.claude/projects/…/*.jsonl`）。記録がないセッションは、そのフォルダでいちばん新しい会話記録を使う（推定） |
| 打ち込み | `zellij action paste` のあと 0.3 秒おいて Enter。選択肢は数字のキー1つ（Enter は足さない） |

サーバーは 127.0.0.1 だけで待ち、API には起動ごとに作る合言葉と、`localhost` という接続先の名前を求める（ほかのウェブページから打ち込まれないように）。

## 試す

```sh
cd desk && python3 test_desk.py
```

## これから

- まとめ役の Claude を1つ置き、画面の会話欄から各セッションに質問したり、「今日なにをしたか」をまとめさせたりする
