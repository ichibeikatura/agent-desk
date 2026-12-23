# agent-desk

zellij で同時に動かしている AI（Claude Code など）を、ブラウザの1画面で見て、返事をする。

- セッションごとにカードが並ぶ。状態（作業中・質問・許可待ち・終わった・待機）と経過時間、今していること、最後に頼んだことが出る
- 返事待ち（質問・許可待ち）のカードが先頭に来る。選択肢はボタンで答えられる
- 返事の欄に書いて ⌘Enter（か「送る」）で、そのセッションに打ち込む。「中断」は Esc
- 「画面」でそのペインの今の画面を見て、↑↓・Enter・Esc・数字のキーを送れる
- 「履歴」で、そのセッションで頼んだこと・使った道具・返事の要点が新しい順に並ぶ。`.zellij-send/worklog-*.md`（zellij-send の `Q` で書かせる作業ログ）があれば、それも読める
- ブラウザの通知を許可すると、画面を見ていないときに「質問」「許可待ち」「終わった」を知らせる
- **まとめ役**（右の欄）：Claude Code を1つ、全体を見渡す役として動かす。「全体の状況」「今日のまとめ」「返事待ち」のボタンか、自由な文で頼む。各セッションへの伝言も頼める（送る前に確認する。許可や質問の画面には答えない）。zellij の `desk-manager` というセッションで動き、Remote Control でスマホからも話せる
- **変更**（カードのボタン）：そのセッションの作業フォルダの git の変更を、ファイルと行ごとに見る。行を押してメモを書くと、送る文にまとまり、直してからそのセッションに送れる
- **新しい作業**（右上のボタン）：フォルダとエージェントを選ぶと、zellij のセッションを作って起動する。最初に頼むことも一緒に送れる。作り方は zellij-send と同じなので、Emacs のダッシュボードにもそのまま出る

原稿を書きながら1つの作業を進めるなら zellij-send、作業が並列になって一挙にさばきたいときはこちら、という使い分けを想定している。どちらも同じ zellij のセッションを触るので、行き来しても作業は途切れない。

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
| 変更 | 作業フォルダで `git diff HEAD` と、まだ追加していないファイル（読むだけ） |
| 新しいセッション | 320×80 の端末で `zellij attach --create` して 2 秒後に切り離し、`zellij run --cwd` でエージェントを起動（zellij-send と同じ手順） |
| まとめ役 | `manager/` で動く Claude Code。`manager/desk`（中身は `desk/cli.py`）で一覧・履歴・画面・今日の記録を読み、頼まれた伝言だけを `desk send` で打ち込む |

サーバーは 127.0.0.1 だけで待ち、API には起動ごとに作る合言葉と、`localhost` という接続先の名前を求める（ほかのウェブページから打ち込まれないように）。

## 試す

```sh
cd desk && python3 test_desk.py
```

まとめ役を最初に起動すると、Claude Code が `agent-desk` のリポジトリを信頼するか聞いてくる。右の欄の「画面」を開き、↓ と Enter で答える。
