# agent-desk

zellij で同時に動かしている AI（Claude Code など）を、ブラウザの1画面で見て、返事をする。

- 左の欄は3つの節が同じ形で並ぶ：見出しの行（名前・右の一言・3行までの概要・注記）とその下の枝。▾ で畳める（畳んだかどうかはブラウザが覚える）
  - **いま動いているもの**：概要は、エージェントを返事待ち・エラー・作業中・手が空いているに分けたもの。注記は右の会話の最後の答えの時刻。枝が各エージェント。押すと右が会話になる（答えるのは裏で動くまとめ役）
  - **全体像**：下の「状況」
  - **Claude**：見出しは使用量（5時間・7日の割合と戻る時刻。/usage と同じ数字を、ステータスラインのフックが残す `~/.claude/zellij-send-usage.json` から読む）。見出しを押すと、使用量と「いま動いているもの」「全体像」の概要を1枚で出す。枝は「モデルと考える深さ」「スキル」「MCP」「プラグイン」「hook」で、hook 以外は画面から変えられる
    - 変えると `~/.claude/settings.json` の決まった項目だけを書く（`model`・`effortLevel`・`modelSettings.<モデル>.effortLevel`・`skillOverrides`・`enabledPlugins`・`deniedMcpServers`）。書く前の写しを `~/.local/state/agent-desk/settings-backup/` に30個まで残す。新しく起動するセッションから効く
    - MCP は名前と種類（コマンドの名前かホスト名）だけ出し、引数・環境変数・URL のパスは出さない。claude.ai でつないだもの（Gmail など）は出ない。プラグインの MCP はプラグインごと切る
- **状況**（全体像の節）：親が「全体像」、枝が作業フォルダ（git のリポジトリ）。全体像には今日 AI が動いた時間の合計と、AI が書いた「今いちばん力を入れていること・並行しているもの・判断を待っているもの」が出る。枝は今日の時間の多い順に、やり残しの数・今日の時間・時間の割合の棒が並び、点の色はそこで動いているエージェントの状態。押すと右に、要約（今の状況・やり残し・最近終わったこと）と、ここ3日のやりとりが出る。全体像を押すと、時間の内訳（今日／3日）と全部の作業フォルダ。「今日なにするんだっけ」のときに見る
  - 時間：会話記録の行と行の間を足したもの（AI が動いていた時間）。間が10分より空いたところと、次に頼むまでの間は、本人の時間として数えない
  - 集める（AI なし）：`~/.claude/projects` の会話記録を読み、ターンごとに、触ったファイルのリポジトリへ振り分ける（1つのセッションで別のリポジトリを触っても分かれる）。閉じたセッションの分も残る。やり残しは、返事の「未確認」「未解決」などの見出しの下の行をそのまま抜き出す
  - 要約（AI）：9時・13時・18時を過ぎて、新しいやりとりがあれば1回（サーバーが動いている間だけ。止まっていたら、次に開いたあとの時刻で）。「整理」を押すと、前の要約に頼らずに今の記録から書き直す。`claude -p --model haiku` を道具なし・設定と hook を読まずに使い、1〜2分かかる。要約は `~/.local/state/agent-desk/status/` に残る（60個まで）
- 左にツリー：いちばん上に「いま動いているもの」、その下に各セッションのエージェントが並ぶ。点の色が状態（青＝作業中、橙＝質問・許可待ち、緑＝終わった、灰＝待機）。返事待ちが上に来る。1つのセッションにエージェントが2つ以上あれば、セッションの下にまとめる
- 押すと右に大きく出る。「画面」はそのペインの今の画面（2秒ごとに取り直す）。開いている間は、キーボードの ↑ ↓ Enter Esc Tab Space と数字キーがそのままペインに届く（入力欄で打っているときと、⌘・Ctrl・Option・Shift つきは届かない）。「履歴」は頼んだこと・使った道具・返事の要点と、`.zellij-send/worklog-*.md`（zellij-send の `Q` で書かせる作業ログ）
- 質問・許可待ちの選択肢はボタンで答えられる。下の欄に書いて Shift+Enter（⌘Enter でも、「送る」でも）で、そのペインに打ち込む。「中断」は Esc。書きかけの文は、選び直しても残る
- **終える**：「作業ログを書かせてから終える」は zellij-send の `Q` と同じ。`.zellij-send/worklog-日付.md` に作業ログを書かせ、書き終えたら `/exit` で閉じて zellij のセッションを消す。作業中・質問・許可待ちなら断る。「すぐ終える」はログを書かせずに閉じる（手の空いているときは `/exit`、そうでなければすぐ消す）
- ブラウザの通知を許可すると、画面を見ていないときに「質問」「許可待ち」「終わった」を知らせる
- **会話**（「いま動いているもの」を押すと右に出る）：ここに話すと全体を見て答える。中身は、裏で全体を見渡す役として動かす Claude Code（まとめ役）。「全体の状況」「今日のまとめ」「返事待ち」のボタンか、自由な文で頼む。各セッションへの伝言も頼める（送る前に確認する。許可や質問の画面には答えない）。zellij の `desk-manager` というセッションで動き、Remote Control でスマホからも話せる。会話の見出しの下で、会話の相手のモデルと考える深さを選べる（「Claude の設定どおり」か、決めたもの。`~/.local/state/agent-desk/manager.json` に残し、`--model`・`--effort` で起動する。会話の相手の手が空いていれば `/model`・`/effort` を打ち込んで、いまの会話にもすぐ効かせる。そのとき全体の設定に保存される分は元に戻すので、ほかのセッションには響かない。いま動いているモデルも出す）
- **変更**：そのセッションの作業フォルダの git の変更を、ファイルと行ごとに見る。行を押してメモを書くと、送る文にまとまり、直してからそのセッションに送れる
- **モデルと考える深さ**（Claude Code のセッションの見出しの下）：いま動いているモデルが出る。選ぶと、そのセッションに `/model`・`/effort` を打ち込んで、すぐ効かせる（作業中・返事待ちの間は選べない）。全体の設定に保存される分は元に戻すので、ほかのセッションには響かない
- **新しい作業**（左下のボタン）：フォルダとエージェントを選ぶと、zellij のセッションを作って起動する。Claude Code なら、モデルと考える深さも選べる（`--model`・`--effort` で起動する）。最初に頼むことも一緒に送れる。作り方は zellij-send と同じなので、Emacs のダッシュボードにもそのまま出る

原稿を書きながら1つの作業を進めるなら [zellij-send](https://github.com/ichibeikatura/zellij-send.el)（Emacs から zellij の AI と話す道具）、作業が並列になって一挙にさばきたいときはこちら、という使い分けを想定している。どちらも同じ zellij のセッションを触るので、行き来しても作業は途切れない。

## 要るもの

- macOS（ブラウザを開くのに `open`、hook に `/usr/bin/python3` を使う。ほかの OS では試していない）
- [zellij](https://zellij.dev/)（0.46 で確認）、`git`、Python 3（標準ライブラリだけ。追加で入れるものはない）
- [Claude Code](https://claude.com/claude-code)。Codex と Antigravity（`agy`）も一覧・画面・返事はできるが、履歴・状況・モデルの選択は Claude Code だけ
- Emacs の画面を使うなら Emacs 29.1 以上

自分用に作っているもの。画面は日本語だけ。Claude Code の画面の文言や記録の形に頼っているので、版が変わると直しが要ることがある。

次のことを知ったうえで使ってください。

- 「状況」の要約は、Claude Code のセッションが動いた日に最大3回と「整理」を押したときに、`claude -p --model haiku` を裏で動かす（あなたの使用量に入る）。最近のやりとりの抜き書きを渡す
- `desk hooks` と、画面でのモデル・スキルなどの変更は `~/.claude/settings.json` を書き換える（写しを残す）

## 使い方

```sh
git clone https://github.com/ichibeikatura/agent-desk.git
cd agent-desk
./desk.sh install   # 最初に1回。~/.bin/desk を置く
desk hooks          # 最初に1回。Claude Code の hook に記録を足す（~/.claude/settings.json。元の内容は .bak-agent-desk-日時 に残る）
desk                # サーバーが止まっていれば起動して、http://localhost:8787/ を開く
desk stop           # 止める
desk unhooks        # hook を外す
desk today          # 会話の相手（まとめ役）と同じ道具（list・history・screen・today・worklog・send）もそのまま使える
```

サーバーは、画面を閉じて10分たつと自分で止まる（終える途中のセッションがあれば待つ）。次は `desk` を打てば起動して開く。hook の記録はサーバーと関係なく続くので、止まっている間の分も残る。

サーバーはターミナルか Emacs から起動する（launchd から起動すると `~/Documents` が読めず、作業ログが出ない）。Safari の「ファイル → Dock に追加」で、独立したウィンドウとしても使える。

## Emacs で使う

`emacs/agent-desk.el` は、同じサーバーにつなぐもう1つの画面（Emacs 29.1 以上。標準の機能だけで動く）。`M-x agent-desk` で専用のフレームが開く。サーバーが止まっていれば起動する。ブラウザと同時に開いてもよい。

elpaca で入れる（Emacs のファイルは `emacs/` の下にあるので `:files` が要る）。

```elisp
(use-package agent-desk
  :ensure (agent-desk
           :url "https://github.com/ichibeikatura/agent-desk"
           :files ("emacs/agent-desk.el"))
  :defer t
  :commands (agent-desk))
```

手元に clone したものを使うなら、`:ensure nil` と `:load-path "〈clone した場所〉/emacs"` にする。

サーバーは `~/.bin/desk`（`./desk.sh install` で置いたもの）で起動する。なければ elpaca が取ってきた中の `desk.sh` を使う。別の場所なら `agent-desk-command` で決める。

| キー | すること |
|---|---|
| `n` `p` / `N` | 選ぶ（右がすぐ変わる） / 次の返事待ちへ |
| `s` `h` `d` | 画面 / 履歴（`RET` で返事を開く） / 変更 |
| `r` | 返事を書く（`C-c C-c` か Shift+Enter で送る。`C-c C-k` で閉じても書きかけは残る） |
| `1`〜`9` | 質問・許可の選択肢に答える（待っていないときは送らない） |
| `k` | ↑ ↓ Enter Tab Space Esc と数字をそのままペインに届ける（`C-g` で戻る） |
| `i` | 中断（Esc） |
| `z` / `o` | zellij-send の黒板 / ブラウザの画面を開く |
| `g` `w` `q` `?` | 取り直す・起動 / 折り返し / 閉じる / キーの一覧 |
| 変更の中で `m` | 行かファイルにメモ。`C-c C-c` で返事にまとまる。`RET` でファイルを開く |

会話（まとめ役）・状況・新しい作業・終える・モデルと Claude の設定は、まだブラウザだけ（`o` で開く）。専用のフレームでは、罫線の記号が入っている PlemolJP Console NF を使う（`agent-desk-font`）。今のフレームに開くなら `agent-desk-use-frame` を nil にする。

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
cd emacs && make   # Emacs の画面（バイトコンパイルとテスト）
```

会話の相手を最初に起動する（「会話を始める」）と、Claude Code が `agent-desk` のリポジトリを信頼するか聞いてくる。右の欄の「画面」を開き、↓ と Enter で答える。

## ライセンス

Copyright (C) 2026 桂市兵衛

GPL v3 以降（GPL-3.0-or-later）。全文は [LICENSE](LICENSE)。
