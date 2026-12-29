# agent-desk

zellij で動く Claude Code（ほかの AI の CLI は対象にしない）を、ブラウザの1画面（左にツリー、右に選んだものを大きく）で見て返事をする道具。使い方としくみは README.md。

## 役目（本人と決めたこと。2026-12-29）

- **散らかす時間は zellij-send、片づける時間は agent-desk。** 本人は Emacs で気の向くままバッファを開き、その中で `M-x zellij-send` でエージェントを増やしていく（エージェントもただのバッファ。見張りも通知もいらず、サーバーなしで動く）。収集がつかなくなったら `M-x agent-desk` で、AI の作業を一気に終わらせる
- だから2つは1つにまとめない。zellij-send は残し、店じまいしない。agent-desk が引き継いだのは zellij-send-dashboard の役目
- agent-desk は「手番」（質問・許可待ちと、まだ見ていない「終わった」）を減らす道具：残りの数を見せ、片づけたら次の手番へ進む。片づける間は黒板に飛ばさず、ここで読み書きする。黒板に出るのは `z` だけ
- Emacs のキーは zellij-send に合わせる：一覧はダッシュボード（`RET` `o` `e` `a` `l` `i` `c` `Q` `g` `1`〜`3`）、書く欄は黒板（`C-c C-a` のメニューの文字も）。足すキーはこれとぶつからないようにする

## 守ること

- **依存を足さない。** Python は標準ライブラリだけ、画面は素の HTML・CSS・JS（ビルドなし）。外部コマンドは `zellij` と `git`（変更の確認で読むだけ）だけ
- `desk/hook.py` は Claude Code の全セッションの hook から呼ばれる。macOS の `/usr/bin/python3`（3.9）で動く書き方にし、何があっても 0 で終わり、Claude Code を待たせない。zellij の外では何もしない
- hook の記録（`~/.local/state/agent-desk/events.jsonl`）の項目を変えたら、`store.state_of` とテストも直す。実際に使う hook は `desk.sh hooks` が `~/.local/share/agent-desk/hook.py` に写したもの（直したら `desk.sh hooks` をやり直す）
- **ペインに打ち込むのは、本人が画面で書いた文と押したキーだけ。** 自動で答えたり、許可を出したりしない（まとめ役を足すときも同じ）。例外は次の3つだけ
  - 本人が「終える」を押したときの決まった文（作業ログの依頼と `/exit`。zellij-send の `Q` と同じ文）
  - 本人が画面で、Claude Code のセッション（会話の相手 `desk-manager` か、各セッション）のモデルか考える深さを選んだときの `/model 〜`・`/effort 〜`。そのセッションの手が空いているときだけ（`server.BUSY` でない）、1つずつ打つ。打った結果に確認の画面が出たら（例：Fable 5.2 の使用クレジット）、Esc で取り消して本人に知らせる。ほかの答えは選ばない
  - 本人が一覧から選んだ（か名前を打った）スラッシュコマンド。`Desk.must_be_ready` を通ったときだけ（入力待ちの画面で、入力欄が空）。`/clear` は一度確かめる
- スラッシュコマンドの一覧と動き（`kind`）は `desk/commands.py` の表だけに置く。画面は、サーバーが返す `do` のとおりに動く。ペインに `/` を打って一覧を読み取らない。表に足すときは、引数なしで打って画面が開くかを実機で確かめる（使い捨ての `CLAUDE_CONFIG_DIR` と、にせの `ANTHROPIC_API_KEY` で起動すれば、AI は動かない）
- `/名前 引数` を丸ごと貼り付けて `[Pasted text]` に畳まれると、命令にならず AI への文になる。長いものは `/名前 ` をキーで打ってから引数を貼る（`Desk.send`）
- `/model`・`/effort` はセッションの中から打っても `~/.claude/settings.json` に全体の既定として保存される（2.1.357 で実測）。打つ前に `model`・`effortLevel`・`modelSettings` を覚えておき、打ったあと戻す（`claude_info.Info.model_snapshot`・`restore_models`）。動いているセッションのモデルは、戻しても変わらない
- 終える手順は zellij-send の `zellij-send-quit` に合わせる：作業中・質問・許可待ちならログを頼まず断る。質問の画面に `/exit` を打ち込まない（選択の確定になる）。ログが書き終わらなければ消さずに残す
- 打ち込みの作法は zellij-send の実測に合わせる：本文は `paste` のあと 0.3 秒おいて Enter（`write 13`）。Claude Code の選択肢は数字のキー1つを `write` で送り、Enter を足さない（`~/Documents/github/zellij-send/zellij-send-core.el` の `[:number-keys]` の実測メモ）
- 次の手番へ進むのは、本人が送った・答えた・終えたすぐあとだけ。よそへ移っていたか、書きかけの文があれば動かさない。進んだ直後に押した番号は、次の質問の答えにしない（Emacs は `agent-desk--answered`、ブラウザは書く欄にカーソルを置く）
- 決まった頼みごと（`server.RECORD_REQUEST`）は返事の欄に入れるだけ。送るのは本人
- 送った文（`~/.local/state/agent-desk/sent.json`）を覚えるのは、画面から本人が送ったとき（`/api/send`）だけ。まとめ役の `desk send` や、終えるときの決まった文は入れない
- 直接操作（ブラウザの「直接操作」、Emacs の `k`）は、本人が始めたときだけ入る（質問が出ても、窓やフォーカスを勝手に奪わない）。文字は1字ずつ `/api/key` の `char` で、キーは `server.KEYS` にある名前だけを受ける。抜ける判定は `launch.screen_state` が `ready` に戻ったかだけで見て、画面の中身は解釈しない
- サーバーは 127.0.0.1 だけで待つ。API は起動ごとの合言葉（`X-Desk-Token`）と Host（`localhost:<port>` か `127.0.0.1:<port>`）を確かめる。この確かめを外さない
- 画面はポーリングで要素を作り直さずに中身だけ書き換える（返事の欄に書きかけの文を消さないため）。選び直すときは書きかけの文を選んでいたものごとに預ける
- サーバーは launchd で起動しない（`~/Documents` が読めず、作業ログが出ない）。画面からの問い合わせが10分ないと自分で止まる（`--idle`）。起動は `desk`（`~/.bin/desk` → `desk.sh`）
- 新しいセッションは zellij-send と同じ手順で作る（`desk/launch.py` の先頭のコメント）。`attach --create-background` に変えない
- セッションを広げ直すのは、つないでいる端末が0件と確かめられたときだけ（`Desk.restore_size`。読めなかったのを0件と読まない）。切り離しにキー（Ctrl+o d）を打たず、クライアントを止める（`launch.widen_session`）
- 画面の文を整えるのは `desk/layout.py` だけで、見せる直前（`/api/screen`）に1度する。画面の見分け（`screen_state`）・選択肢・数字の確かめは、整える前の画面で行う
- 起動直後の画面の見分け（信頼確認か、入力待ちか）は Claude Code の版で文言が変わる。変わったら `launch.TRUST` と `screen_state` とテストを直す
- まとめ役の決まりは `manager/CLAUDE.md`。まとめ役が書き換えてよいのは `manager/` の中だけ。`desk send` は質問・許可を待っているペインには送らない（`Desk.send` の guard）
- 状況の要約（`desk/status.py`）だけは裏で AI を動かす（本人が選んだ。1日3回と「整理」）。`claude -p` に道具を渡さない・設定と hook を読ませない（`--tools "" --setting-sources ""`）・ZELLIJ の環境変数を外す（hook がそのペインの記録と取り違える）。要約の材料にない場所は捨てる。回数を増やすときは本人に聞く
- Claude の状況（`desk/claude_info.py`）は設定ファイルを読む。書くのは画面で選んだときの `~/.claude/settings.json` の決まった項目（model・effortLevel・modelSettings の effortLevel・skillOverrides・enabledPlugins・deniedMcpServers）だけで、選べる値以外は断り、書く前に写しを残す。hook は書き換えない。試すときは本物の設定に書かず、テストの一時フォルダか、画面なら送信を横取りして確かめる
- MCP の env・args・headers や URL のパス・問い合わせなど、秘密が入りうるところを画面に出さない（テストで SECRET が出ないことを確かめている）
- 左の欄の節（まとめ役・全体像・Claude）は同じ形にそろえる（`.sec` の中に `.node.root` と `.children`）。節を足すときもこの形で
- Emacs の画面（`emacs/agent-desk.el`）は、サーバーの API だけを使う。zellij を呼ばず、状態の判定や打ち込みの作法を Elisp に書き写さない。Emacs の標準機能だけで書く。通信は全部非同期で、つながらなかった送信を自動でやり直さない（2回打ち込まれる）。API の形を変えたら、`app.js` と両方直す
- Emacs の画面の色は、そのバッファと専用のフレームだけに付ける（ふだんのテーマに触らない）
- ブラウザと Emacs の画面は同じことができるようにそろえる。片方に機能を足したら、もう片方にも足す
- `emacs/agent-desk.el` は1ファイルのままにする（elpaca の `:files` がこの1つだけを取る）
- Emacs のテーマは `agent-desk-themes` に足す。色の役（`:bg` など）は全部そろえる（テストが確かめる）。フレームの字は `"家族名-大きさ:weight=regular"` で頼む（`:family` と `:weight` だと、太さが1つしかない IBM 3270 が別の字に替わる）
- Emacs の札（押せるところ）は `agent-desk-act` に関数の名前と引数のリストで持たせる。lambda を入れると、描き直しの前後が毎回違うことになる
- Emacs の通知は、はじめは切。入れている間だけ、画面が見えていなくても問い合わせる（サーバーが自分で止まらなくなる）
- 変更の確認は読むだけ。git を書き換える操作（add・commit・checkout など）をサーバーに足さない

## 試す

- `cd desk && python3 test_desk.py`
- `cd emacs && make`（バイトコンパイルは警告もエラー）
- zellij に打ち込む処理は、使い捨てのセッション（`zellij attach --create-background desk-test00` に `cat` のペイン）で確かめ、済んだら消す。ほかのセッションに試しの文を送らない
