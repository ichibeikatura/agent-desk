;;; agent-desk.el --- agent-desk を Emacs で見て返事をする  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 桂市兵衛
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: 桂市兵衛
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1"))
;; URL: https://github.com/ichibeikatura/agent-desk
;; Keywords: tools, processes

;;; Commentary:

;; agent-desk のサーバー（desk/server.py）の、もう1つの画面。左にエージェントの
;; ツリー（いま動いているもの・全体像・Claude）、右に選んだものを出し、返事と選択肢の
;; キーを送る。会話、新しい作業、終える、モデルや Claude の設定も、ブラウザの画面と同じ。
;;
;;   M-x agent-desk    開く（サーバーが止まっていれば `desk.sh start' で起動する）
;;   ?                 キーの一覧
;;   t                 テーマを変える（`agent-desk-themes'）
;;
;; 守ること:
;; - zellij は呼ばない。状態の判定も打ち込みの作法もサーバーに任せ、API だけを使う
;; - ペインに送るのは、本人が書いた文と押したキーだけ。つながらなかった送信を
;;   自動でやり直さない（2回打ち込まれるため）。やり直すのは合言葉が古い（403）ときだけ
;; - 通信は全部非同期。sentinel の中でミニバッファを開かない
;; - 描き直しは中身が変わったときだけ。返事は別のバッファに書くので、描き直しで消えない
;; - 色はこの画面のバッファと専用のフレームだけに付ける（ふだんのテーマに触らない）
;; - 札（押せるところ）は `agent-desk-act' に関数の名前と引数で持たせる（描き直しの前後を比べられるように）

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)
(require 'iso8601)
(require 'diff-mode)
(require 'transient)

(declare-function zellij-send-attach-session "zellij-send-ui" (session &optional callback))

;;; 設定

(defgroup agent-desk nil
  "agent-desk を Emacs で見て返事をする。"
  :group 'tools
  :prefix "agent-desk-")

(defcustom agent-desk-port
  (let ((port (getenv "AGENT_DESK_PORT")))
    (if (and port (string-match-p "\\`[0-9]+\\'" port)) (string-to-number port) 8787))
  "サーバーのポート。"
  :type 'integer)

(defun agent-desk--find-command (file)
  "FILE（読み込んだ agent-desk.el か .elc）から、サーバーを起動するコマンドを探す。
隣の desk.sh、~/.bin/desk、リンクの先（elpaca などが置いたリポジトリ）の desk.sh の順。"
  (let ((beside (lambda (f) (expand-file-name "../desk.sh" (file-name-directory f))))
        (installed (expand-file-name "~/.bin/desk")))
    (or (seq-find #'file-executable-p
                  (list (funcall beside file)
                        installed
                        ;; .elc はリンクでないので、.el のほうをたどる
                        (funcall beside (file-truename (concat (file-name-sans-extension file) ".el")))))
        installed)))

(defcustom agent-desk-command
  (agent-desk--find-command (or load-file-name buffer-file-name (expand-file-name "agent-desk.el")))
  "サーバーを起動するコマンド（desk.sh か ~/.bin/desk）。"
  :type 'file)

(defcustom agent-desk-use-frame t
  "non-nil なら専用のフレームに開く。nil なら今のフレームの窓を使う（閉じると元に戻す）。"
  :type 'boolean)

(defcustom agent-desk-font "PlemolJP Console NF"
  "専用のフレームで使うフォント。無ければふだんのフォント。
罫線やブロックの記号が入っていないフォントでは、行の高さや桁がずれる。"
  :type '(choice (const :tag "ふだんのフォント" nil) string))

(defcustom agent-desk-frame-size '(170 . 50)
  "専用のフレームの桁数と行数。"
  :type '(cons integer integer))

(defcustom agent-desk-tree-width 46
  "左のツリーの桁数。"
  :type 'integer)

(defcustom agent-desk-interval 2.0
  "取り直す間隔（秒）。画面が見えている間だけ取り直す。"
  :type 'number)

(defcustom agent-desk-animate t
  "non-nil なら、作業中と返事待ちの印を動かす。"
  :type 'boolean)

(defcustom agent-desk-screen-lines 300
  "「画面」で取る行数（サーバーの上限は 400）。"
  :type 'integer)

;;; 色（テーマ）

(defvar agent-desk-themes
  '((phosphor
     :label "ハッカー（黒地に蛍光グリーン）"
     :bg "#050a08" :fg "#9fe6b8" :bright "#e6fff0" :dim "#5c9c7a" :rule "#2f6b4c" :accent "#00ff88"
     :green "#00ff88" :cyan "#00e5ff" :amber "#ffb000" :red "#ff4060" :magenta "#ff5fd7"
     :select "#0c2e1e" :region "#14503a" :bar "#0a1a12" :code "#0a1a1c"
     :key-bg "#00c96b" :key-fg "#050a08" :ask-bg "#ffb000" :ask-fg "#050a08"
     :add "#062a18" :del "#2c0b14" :add-hi "#0b5a34" :del-hi "#6b1428"
     :logo "AGENT//DESK" :words ("[LINK]" "[NO CARRIER]" "[DIALING]"))
    (plan9
     :label "Plan 9（acme の生成りと水色）" :light t :fonts ("Go Mono for Powerline" "Go Mono" "GoMono Nerd Font Mono")
     :bg "#ffffea" :fg "#000000" :bright "#000000" :dim "#5c5c48" :rule "#8888cc" :accent "#000099"
     :green "#1f6b1f" :cyan "#00607a" :amber "#9a4400" :red "#aa0000" :magenta "#000099"
     :select "#eeee9e" :region "#d8d87e" :bar "#eaffff" :code "#eaffff"
     :key-bg "#000099" :key-fg "#ffffea" :ask-bg "#aa0000" :ask-fg "#ffffea"
     :add "#e2f5d4" :del "#fbe2da" :add-hi "#a9dc96" :del-hi "#f2aa9e"
     :logo "/mnt/desk" :logo-height 1.0 :words ("9p" "hungup" "dialing") :tag t
     :edge "■" :prompt "% " :spinner ["|" "/" "-" "\\"])
    (amber
     :label "アンバー（琥珀色の端末）" :fonts ("IBM 3270")
     :bg "#0f0800" :fg "#f0a020" :bright "#ffe2a8" :dim "#b07820" :rule "#6e4810" :accent "#ffb000"
     :green "#ffc860" :cyan "#ffd890" :amber "#fff0c8" :red "#ff7040" :magenta "#ffcc70"
     :select "#3a2200" :region "#5c3800" :bar "#1e1200" :code "#241600"
     :key-bg "#e09000" :key-fg "#0f0800" :ask-bg "#fff0c8" :ask-fg "#0f0800"
     :add "#2a1c00" :del "#331004" :add-hi "#5e4000" :del-hi "#702408"
     :logo "AGENT-DESK 3278" :words ("ONLINE" "NO CARRIER" "CONNECTING") :prompt "> ")
    (turbo
     :label "Turbo（DOS の青い画面）"
     :bg "#0000a0" :fg "#d8d8e8" :bright "#ffffff" :dim "#a0b4f0" :rule "#58c8e8" :accent "#ffff55"
     :green "#55ff55" :cyan "#55ffff" :amber "#ffff55" :red "#ff9c9c" :magenta "#ffb0ff"
     :select "#004a94" :region "#005898" :bar "#000068" :code "#000078"
     :key-bg "#00b0b0" :key-fg "#000000" :ask-bg "#ffff55" :ask-fg "#000000"
     :add "#004848" :del "#580048" :add-hi "#007858" :del-hi "#900050"
     :logo "≡ AGENT DESK" :words ("[OK]" "[OFFLINE]" "[...]") :line ?═ :prompt "C:\\>")
    (c64
     :label "8ビット（青紫の BASIC 画面）"
     :bg "#352879" :fg "#c0b8ff" :bright "#ffffff" :dim "#a298ee" :rule "#7a6cc8" :accent "#c0b8ff"
     :green "#a8f09c" :cyan "#98e4f0" :amber "#f4ec80" :red "#ffaa9c" :magenta "#f0b4f8"
     :select "#43368e" :region "#4c3f9c" :bar "#281c64" :code "#281c64"
     :key-bg "#a298ee" :key-fg "#1c1250" :ask-bg "#f4ec80" :ask-fg "#1c1250"
     :add "#2c4c70" :del "#5c2464" :add-hi "#3c7a70" :del-hi "#8c3070"
     :logo "**** AGENT DESK ****" :logo-height 1.2 :words ("READY." "?DEVICE NOT PRESENT" "SEARCHING") :prompt "? ")
    (synthwave
     :label "シンセウェーブ（紫の夜とネオン）"
     :bg "#1a1030" :fg "#dccfff" :bright "#ffffff" :dim "#9c88cc" :rule "#5f45a0" :accent "#ff7edb"
     :green "#72f1b8" :cyan "#36f9f6" :amber "#fede5d" :red "#ff6a78" :magenta "#ff7edb"
     :select "#38265e" :region "#4c3480" :bar "#241742" :code "#120a24"
     :key-bg "#ff7edb" :key-fg "#1a1030" :ask-bg "#fede5d" :ask-fg "#1a1030"
     :add "#143c44" :del "#481838" :add-hi "#1c6a68" :del-hi "#80205c"
     :logo "AGENT/DESK" :words ("[SYNC]" "[NO SIGNAL]" "[TUNING]")))
  "選べるテーマ。(名前 . 項目)。足せば `agent-desk-switch-theme' で選べる。
色：:bg 地、:fg 文字、:bright 目立たせる文字、:dim 控えめな文字、:rule 罫線、:accent 題字とカーソル、
:green 終わった、:cyan 作業中、:amber 返事待ち、:red エラー、:magenta 本人が頼んだこと、
:select 選んでいる行、:region 選択範囲、:bar 上の帯、:code コード、:key-bg・:key-fg キーの札、
:ask-bg・:ask-fg 選択肢の札、:add・:del・:add-hi・:del-hi 変更の行と、その中の違うところ。
形（省ける）：:label 説明、:light 明るい地か、:fonts 使う字の候補、:logo 題字、:logo-height その大きさ、
:words つながっている・切れた・つないでいる、:line 罫線の字、:tag 罫線の代わりに帯で区切るか、
:edge 選んでいる印、:prompt 頼んだことの頭、:spinner 作業中の印。")

(defcustom agent-desk-theme nil
  "開くときのテーマ（`agent-desk-themes' の名前）。nil なら最後に選んだもの。"
  :type '(choice (const :tag "最後に選んだもの" nil) symbol))

(defcustom agent-desk-theme-fonts t
  "non-nil なら、字を持っているテーマでは `agent-desk-font' の代わりにその字を使う。"
  :type 'boolean)

(defvar agent-desk--theme 'phosphor "今のテーマの名前。")

(defun agent-desk--style (item &optional default)
  "今のテーマの ITEM。無ければ DEFAULT。"
  (let ((theme (alist-get agent-desk--theme agent-desk-themes))) (if (plist-member theme item) (plist-get theme item) default)))

(defconst agent-desk--faces
  '((agent-desk-default "地の色。" :background bg :foreground fg)
    (agent-desk-dim "控えめな文字。" :foreground dim)
    (agent-desk-rule "罫線。" :foreground rule)
    (agent-desk-bright "目立たせる文字。" :foreground bright :weight bold)
    (agent-desk-logo "題字。" :foreground accent :weight bold :height logo-height)
    (agent-desk-accent "選んでいる印。" :foreground accent)
    (agent-desk-green "緑（終わった）。" :foreground green)
    (agent-desk-cyan "水色（作業中）。" :foreground cyan)
    (agent-desk-amber "橙（返事待ち）。" :foreground amber)
    (agent-desk-red "赤（エラー）。" :foreground red)
    (agent-desk-magenta "桃（本人が頼んだこと）。" :foreground magenta)
    (agent-desk-selected "選んでいる行。" :background select :extend t)
    (agent-desk-region "選択範囲。" :background region :extend t)
    (agent-desk-bar "上の帯。" :background bar :foreground fg)
    (agent-desk-tag "節を区切る帯。" :background bar :foreground fg :extend t)
    (agent-desk-ask-tag "返事待ちを区切る帯。" :background ask-bg :foreground ask-fg :weight bold :extend t)
    (agent-desk-margin "窓の余白。" :background bg :foreground rule)
    (agent-desk-key "キーの札。" :foreground key-fg :background key-bg :weight bold)
    (agent-desk-ask-key "選択肢の番号の札。" :foreground ask-fg :background ask-bg :weight bold)
    (agent-desk-code "本文の中のコード。" :foreground cyan :background code)
    (agent-desk-button "押せるところ。" :foreground accent :background bar :underline t)
    (agent-desk-diff-added "足した行。" :background add :foreground green :extend t)
    (agent-desk-diff-removed "消した行。" :background del :foreground red :extend t)
    (agent-desk-diff-refine-added "足した行の中の違うところ。" :background add-hi :foreground bright)
    (agent-desk-diff-refine-removed "消した行の中の違うところ。" :background del-hi :foreground bright)
    (agent-desk-diff-hunk "変更のまとまりの見出し。" :background code :foreground cyan :extend t))
  "(face 説明 . 属性)。属性の値がテーマの色の名前なら、その色にする。")

(defun agent-desk--face-spec (attributes theme)
  "ATTRIBUTES の色の名前を THEME の色にした、face の指定。"
  (list (cons t (mapcar (lambda (value)
                          (cond ((eq value 'logo-height) (or (plist-get theme :logo-height) 1.5))
                                ((and value (symbolp value) (not (keywordp value))) (or (plist-get theme (intern (format ":%s" value))) value))
                                (t value)))
                        attributes))))

(pcase-dolist (`(,face ,doc . ,attributes) agent-desk--faces)
  (custom-declare-face face (agent-desk--face-spec attributes (alist-get 'phosphor agent-desk-themes)) doc :group 'agent-desk))

(defconst agent-desk--states
  '((permission "許可待ち" "AUTH?"   agent-desk-amber 0)
    (asking     "質問"     "INPUT?"  agent-desk-amber 0)
    (error      "エラー"   "ERROR"   agent-desk-red   1)
    (done       "終わった" "DONE"    agent-desk-green 2)
    (working    "作業中"   "RUNNING" agent-desk-cyan  3)
    (idle       "待機"     "IDLE"    agent-desk-dim   4)
    (ended      "終了"     "ENDED"   agent-desk-dim   5)
    (unknown    "不明"     "UNKNOWN" agent-desk-dim   5))
  "状態ごとの (名前 札 色 並び順)。並びはブラウザの画面（app.js の ORDER）と同じ。")

(defun agent-desk--dress ()
  "今のバッファだけを agent-desk の色にする。色は face の名前で指すので、テーマを変えればそのまま変わる。"
  (face-remap-add-relative 'default 'agent-desk-default)
  (pcase-dolist (`(,face . ,mine) '((fringe . agent-desk-margin) (line-number . agent-desk-margin) (region . agent-desk-region)
                                    (header-line . agent-desk-bar) (header-line-active . agent-desk-bar) (header-line-inactive . agent-desk-bar)))
    (when (facep face) (face-remap-set-base face mine)))
  (setq-local mode-line-format nil
              global-hl-line-mode nil
              display-line-numbers nil
              left-margin-width 0
              indicate-empty-lines nil))

;;; 覚えておくこと（テーマ・畳んだ節・通知）

(defcustom agent-desk-state-file (locate-user-emacs-file "agent-desk.eld")
  "選んだテーマ、畳んだ節、通知の入り切りを残すファイル。"
  :type 'file)

(defvar agent-desk--saved 'unread "`agent-desk-state-file' の中身（連想リスト）。")

(defun agent-desk--saved (key)
  "覚えておいた KEY の値。"
  (when (eq agent-desk--saved 'unread)
    (setq agent-desk--saved (ignore-errors (with-temp-buffer (insert-file-contents agent-desk-state-file) (read (current-buffer)))))
    (unless (and (listp agent-desk--saved) (seq-every-p #'consp agent-desk--saved)) (setq agent-desk--saved nil)))
  (alist-get key agent-desk--saved))

(defun agent-desk--save (key value)
  "KEY を VALUE と覚えておく。"
  (agent-desk--saved key)
  (setf (alist-get key agent-desk--saved) value)
  (with-demoted-errors "agent-desk: 覚えておけませんでした：%S"
    (make-directory (file-name-directory (expand-file-name agent-desk-state-file)) t)
    (with-temp-file agent-desk-state-file (let ((print-length nil) (print-level nil)) (prin1 agent-desk--saved (current-buffer))))))

;;; 今の様子

(defconst agent-desk--tree-name "*desk:tree*")
(defconst agent-desk--view-name "*desk*")
(defconst agent-desk--manager-session "desk-manager" "会話の相手のセッション（server.py の MANAGER）。")

(defvar agent-desk--link 'boot "サーバーとのつながり。`boot'・`up'・`down'。")
(defvar agent-desk--problem "" "最後の失敗の理由。")
(defvar agent-desk--token nil "サーバーの合言葉。起動ごとに変わる。")
(defvar agent-desk--cards nil "カードの並び（目を引く順）。")
(defvar agent-desk--manager nil "会話の相手の様子（/api/manager）。")
(defvar agent-desk--status nil "状況（/api/status）。")
(defvar agent-desk--claude nil "Claude の様子（/api/claude）。")
(defvar agent-desk--faults nil "読めなかったもの。(種類 . 理由)。")
(defvar agent-desk--quits nil "終える途中のセッション。")
(defvar agent-desk--offset 0 "サーバーとの時計のずれ（秒）。")
(defvar agent-desk--selected nil
  "選んでいるもの。ブラウザの画面の # の後ろと同じ名前。
カードは \"セッション ペイン\"、会話は \"manager\"、全体像は \"status\"、作業フォルダは \"status:場所\"、
Claude は \"claude\"、その中は \"claude:model\" など。")
(defvar agent-desk--awaiting nil "起動したばかりで、まだ一覧に出ていないカードの名前。")
(defvar agent-desk--tab 'screen "セッションを選んだとき右に出すもの。`screen' か `history'。")
(defvar agent-desk--manager-tab 'talk "会話を選んだとき右に出すもの。`talk' か `screen'。")
(defvar agent-desk--screen nil "(名前 . 画面の文)。")
(defvar agent-desk--options nil "(名前 . 画面から読んだ選択肢)。")
(defvar agent-desk--history nil "(名前 . 履歴)。")
(defvar agent-desk--opened nil "開いている返事の時刻。")
(defvar agent-desk--answered nil "最後に選択肢を答えた時刻。")
(defvar agent-desk--prefs nil "名前 → モデルと考える深さを変えた結果 ((effort . 選んだ深さ) (note . 文) (at . 時刻))。")
(defvar agent-desk--booting nil "会話の相手を起動している途中か。")
(defvar agent-desk--jump nil "次に描くとき、先頭か末尾へ移るか。")
(defvar agent-desk--timer nil)
(defvar agent-desk--spin-timer nil)
(defvar agent-desk--fetch-timer nil)
(defvar agent-desk--frame-count 0)
(defvar agent-desk--ticks 0 "見えていない間に数える回数。")
(defvar agent-desk--refreshing nil "一覧を取っている途中か。")
(defvar agent-desk--fetched nil "種類 → 最後に取り始めた時刻。取っている途中なら `busy'。")
(defvar agent-desk--screening nil "画面を取っている途中のカードの名前。")
(defvar agent-desk--starting nil "サーバーを起動している途中か。")
(defvar agent-desk--windows nil "今のフレームに開いたときの、元の窓の並び。")

(defun agent-desk--key (card)
  "CARD の名前。"
  (concat (alist-get 'session card) " " (alist-get 'pane card)))

(defun agent-desk--manager-card ()
  "会話の相手のカード。動いていなければ nil。"
  (alist-get 'card agent-desk--manager))

(defun agent-desk--find (key)
  "KEY のカード。会話の相手のカードも探す。"
  (and key (seq-find (lambda (card) (and card (equal key (agent-desk--key card)))) (cons (agent-desk--manager-card) agent-desk--cards))))

(defun agent-desk--kind (&optional key)
  "KEY（省けば選んでいるもの）の種類。`session'・`manager'・`status'・`claude'。"
  (let ((key (or key agent-desk--selected "")))
    (cond ((equal key "manager") 'manager)
          ((string-match-p "\\`status\\(?::\\|\\'\\)" key) 'status)
          ((string-match-p "\\`claude\\(?::\\|\\'\\)" key) 'claude)
          (t 'session))))

(defun agent-desk--part ()
  "選んでいる枝の名前（\"status:場所\" の場所、\"claude:model\" の model）。見出しなら nil。"
  (and agent-desk--selected (string-match "\\`[a-z]+:\\(\\(?:.\\|\n\\)+\\)" agent-desk--selected) (match-string 1 agent-desk--selected)))

(defun agent-desk--current ()
  "選んでいるカード（会話なら、その相手）。無ければ nil。"
  (if (eq (agent-desk--kind) 'manager) (agent-desk--manager-card) (agent-desk--find agent-desk--selected)))

(defun agent-desk--current-key ()
  "選んでいるカードの名前。無ければ nil。"
  (when-let* ((card (agent-desk--current))) (agent-desk--key card)))

(defvar agent-desk--leaving nil "番号か直接操作で答えて、質問が片づくのを待っている (KEY . 時刻)。片づいたら次へ進む。")
(defvar-local agent-desk--card nil "このバッファが相手にするカード。")

(defun agent-desk--current-or-error ()
  "選んでいるカード。無ければエラー。"
  ;; 書く欄で呼んだら、その欄の相手のこと
  (when (and (derived-mode-p 'agent-desk-reply-mode) agent-desk--card) (agent-desk--select (agent-desk--key agent-desk--card)))
  (or (agent-desk--current)
      (user-error (if (eq (agent-desk--kind) 'manager) "会話の相手は止まっています（A で会話を開き、「会話を始める」で RET）"
                    "エージェントが選ばれていません"))))

(defun agent-desk--name (card)
  "CARD を本人に見せるときの名前。"
  (let ((session (alist-get 'session card))) (if (equal session agent-desk--manager-session) "会話" session)))

(defun agent-desk--tab-now ()
  "右に出しているもの。`screen'・`history'・`talk'・`page'。"
  (pcase (agent-desk--kind) ('manager agent-desk--manager-tab) ('session agent-desk--tab) (_ 'page)))

(defun agent-desk--state (card)
  "CARD の状態。知らない状態は `unknown'。"
  (let ((state (intern (or (alist-get 'state card) "unknown"))))
    (if (assq state agent-desk--states) state 'unknown)))

(defun agent-desk--rank (state)
  "STATE の並び順（目を引くものほど小さい）。"
  (nth 4 (assq state agent-desk--states)))

(defun agent-desk--top-state (cards)
  "CARDS の中で、いちばん目を引く状態。無ければ nil。"
  (car (sort (mapcar #'agent-desk--state cards) (lambda (a b) (< (agent-desk--rank a) (agent-desk--rank b))))))

(defun agent-desk--waiting-p (card)
  "CARD が本人の返事を待っているか。"
  (memq (agent-desk--state card) '(asking permission)))

(defun agent-desk--pending-p (card)
  "CARD が本人の手番か：質問・許可待ちと、まだ見ていない「終わった」「エラー」。終えている途中のものは除く。"
  (and (not (agent-desk--quitting (alist-get 'session card)))
       (or (agent-desk--waiting-p card)
           (and (memq (agent-desk--state card) '(done error))
                (not (equal (alist-get 'since card) (alist-get (agent-desk--key card) (agent-desk--saved 'seen) nil nil #'equal)))))
       t))

(defun agent-desk--see ()
  "右に出ているものが「終わった」「エラー」なら、見たことにする。画面の前にいないときは、見たことにしない。"
  (when-let* ((card (agent-desk--current)) ((memq (agent-desk--state card) '(done error)))
              (window (agent-desk--main-window)) ((frame-focus-state (window-frame window))))
    (when (agent-desk--pending-p card)
      (let ((key (agent-desk--key card)))
        (agent-desk--save 'seen (cons (cons key (alist-get 'since card))
                                      (seq-filter (lambda (s) (and (not (equal (car s) key)) (agent-desk--find (car s)))) (agent-desk--saved 'seen))))))))

(defun agent-desk--busy-p (card)
  "CARD の手がふさがっているか（この間はモデルを変えられない。server.py の BUSY）。"
  (memq (agent-desk--state card) '(working asking permission)))

(defun agent-desk--sort (cards)
  "CARDS を、返事待ちが上に来る順に並べる。"
  (sort (copy-sequence cards)
        (lambda (a b)
          (let ((x (agent-desk--rank (agent-desk--state a))) (y (agent-desk--rank (agent-desk--state b))))
            (if (= x y) (string< (agent-desk--key a) (agent-desk--key b)) (< x y))))))

(defun agent-desk--folded-p (section)
  "SECTION（\"manager\"・\"status\"・\"claude\"）を畳んでいるか。"
  (member section (agent-desk--saved 'folded)))

(defun agent-desk--projects ()
  "作業フォルダを、今日 AI が動いた時間の多い順に並べる（動いていないものは、最後に動いた順）。"
  (sort (copy-sequence (alist-get 'groups agent-desk--status))
        (lambda (a b)
          (let ((x (alist-get 'today a)) (y (alist-get 'today b)))
            (if (= x y) (> (alist-get 'last a) (alist-get 'last b)) (> x y))))))

(defconst agent-desk--claude-parts
  '(("model" . "モデルと考える深さ") ("skills" . "スキル") ("mcp" . "MCP") ("plugins" . "プラグイン") ("hooks" . "hook"))
  "Claude の節の枝。")

(defun agent-desk--tree-keys ()
  "ツリーに出ているものの名前（上から）。"
  (append (list "manager") (unless (agent-desk--folded-p "manager") (mapcar #'agent-desk--key agent-desk--cards))
          (list "status") (unless (agent-desk--folded-p "status")
                            (mapcar (lambda (g) (concat "status:" (alist-get 'place g))) (seq-take (agent-desk--projects) 12)))
          (list "claude") (unless (agent-desk--folded-p "claude") (mapcar (lambda (p) (concat "claude:" (car p))) agent-desk--claude-parts))))

;;; 通信（127.0.0.1 だけ。url.el は使わない：クッキーや代理サーバーの設定に左右されないように）

(defvar agent-desk--timeout 45 "返事を待つ上限（秒）。")

(defun agent-desk--parse-response (raw)
  "サーバーの返事 RAW（バイト列）を (番号 . 本文) にする。途中で切れていれば nil。"
  (when-let* (((string-match "\\`HTTP/1\\.[01] \\([0-9]+\\)" raw))
              (status (string-to-number (match-string 1 raw)))
              (split (string-search "\r\n\r\n" raw)))
    (let* ((case-fold-search t)
           (head (substring raw 0 split))
           (body (substring raw (+ split 4)))
           (size (and (string-match "^content-length: *\\([0-9]+\\)" head)
                      (string-to-number (match-string 1 head)))))
      (when (or (null size) (= size (length body)))
        (cons status (decode-coding-string body 'utf-8))))))

(defun agent-desk--http (method path body callback)
  "METHOD で PATH を呼び、CALLBACK に番号と本文を渡す。
つながらないか途中で切れたら、番号の代わりに nil、本文の代わりに理由を渡す。
CALLBACK は必ず1回だけ呼ぶ。BODY は送る中身（バイト列）か nil。"
  (let* ((buffer (generate-new-buffer " *agent-desk-http*" t))
         (request (concat method " " path " HTTP/1.0\r\n"
                          (format "Host: 127.0.0.1:%d\r\n" agent-desk-port)
                          (and agent-desk--token (format "X-Desk-Token: %s\r\n" agent-desk--token))
                          (and body (format "Content-Type: application/json\r\nContent-Length: %d\r\n" (length body)))
                          "\r\n" body))
         done timer process finish)
    (with-current-buffer buffer (set-buffer-multibyte nil))
    (setq finish
          (lambda (reason)
            (unless done
              (setq done t)
              (when timer (cancel-timer timer))
              (let ((got (and (null reason) (buffer-live-p buffer)
                              (agent-desk--parse-response (with-current-buffer buffer (buffer-string))))))
                (when (process-live-p process) (delete-process process))
                (when (buffer-live-p buffer) (kill-buffer buffer))
                (if got
                    (funcall callback (car got) (cdr got))
                  (funcall callback nil (or reason "返事が途中で切れました")))))))
    (setq timer (run-at-time agent-desk--timeout nil (let ((limit agent-desk--timeout)) (lambda () (funcall finish (format "返事がありません（%d秒）" limit))))))
    (condition-case err
        (setq process
              (make-network-process
               :name "agent-desk" :host "127.0.0.1" :service agent-desk-port :family 'ipv4
               :nowait t :noquery t :coding 'binary :buffer buffer
               :sentinel (lambda (proc event)
                           (cond ((string-prefix-p "open" event) (process-send-string proc request))
                                 ((string-prefix-p "failed" event) (funcall finish "サーバーにつながりません"))
                                 ((not (process-live-p proc)) (funcall finish nil))))))
      (error (funcall finish (format "サーバーにつながりません（%s）" (error-message-string err)))))
    nil))

(defun agent-desk--json (text)
  "TEXT を JSON として読む。読めなければ nil。"
  (ignore-errors
    (json-parse-string text :object-type 'alist :array-type 'list :null-object nil :false-object nil)))

(defun agent-desk--bytes (object)
  "OBJECT を JSON のバイト列にする。"
  (let ((text (json-serialize object)))
    (if (multibyte-string-p text) (encode-coding-string text 'utf-8) text)))

(defun agent-desk--fetch-token (ok fail)
  "合言葉をサーバーの画面から読み、OK を呼ぶ。だめなら FAIL に理由を渡す。"
  (agent-desk--http
   "GET" "/" nil
   (lambda (status body)
     (cond ((null status)
            (setq agent-desk--link 'down)
            (funcall fail body))
           ((and (= status 200) (string-match "name=\"desk-token\" content=\"\\([^\"]+\\)\"" body))
            (setq agent-desk--token (match-string 1 body))
            (funcall ok))
           (t (funcall fail (format "ポート %d にいるのは agent-desk ではないようです" agent-desk-port)))))))

(defun agent-desk--api (path body ok &optional fail retried)
  "API の PATH を呼び、読んだ中身を OK に渡す。だめなら FAIL に理由を渡す。
BODY（連想リスト）があれば POST。RETRIED は合言葉を取り直したあとか。"
  (let* ((fail (or fail (lambda (reason) (message "agent-desk: %s" reason)))) (limit agent-desk--timeout)
         (again (lambda () (let ((agent-desk--timeout limit)) (agent-desk--api path body ok fail t)))))
    (if (null agent-desk--token)
        (agent-desk--fetch-token again fail)
      (agent-desk--http
       (if body "POST" "GET") path (and body (agent-desk--bytes body))
       (lambda (status text)
         (let ((data (and status (agent-desk--json text))))
           (cond ((null status)
                  (setq agent-desk--link 'down)
                  (funcall fail text))
                 ((and (= status 403) (not retried)) ; 断られただけで、打ち込まれてはいない
                  (setq agent-desk--token nil)
                  (funcall again))
                 ((/= status 200)
                  (when (= status 403) (setq agent-desk--token nil))
                  (funcall fail (or (alist-get 'error data) (format "HTTP %d" status))))
                 (t (setq agent-desk--link 'up)
                    (funcall ok data)))))))))

(defun agent-desk--query (card)
  "CARD を指す問い合わせの文字列。"
  (format "s=%s&p=%s" (url-hexify-string (alist-get 'session card)) (url-hexify-string (alist-get 'pane card))))

(defun agent-desk--target (card)
  "CARD を指す送信の中身。"
  (list (cons 's (alist-get 'session card)) (cons 'p (alist-get 'pane card))))

;;; 文字の部品

(defun agent-desk--face (text &rest faces)
  "TEXT に FACES を付ける。"
  (propertize text 'face (if (cdr faces) faces (car faces))))

(defun agent-desk--under (text face)
  "TEXT に、もう付いている色を残して FACE を付ける。"
  (let ((text (copy-sequence text))) (add-face-text-property 0 (length text) face t text) text))

(defun agent-desk--key-label (key text)
  "「KEY TEXT」の札。"
  (concat (agent-desk--face (format " %s " key) 'agent-desk-key) (agent-desk--face (concat " " text "  ") 'agent-desk-dim)))

(defun agent-desk--one-line (text)
  "TEXT の空白と改行をまとめて1行にする。"
  (string-join (split-string (or text "") "[ \t\n\r]+" t) " "))

(defun agent-desk--cut (text width)
  "TEXT を WIDTH 桁までにする。"
  (truncate-string-to-width (or text "") (max 1 width) nil nil "…"))

(defun agent-desk--indent (text)
  "TEXT の2行目からを字下げする。"
  (replace-regexp-in-string "\n\\(.\\)" "\n    \\1" text))

(defun agent-desk--elapsed (since)
  "SINCE（サーバーの時刻）からたった時間。"
  (if (or (null since) (<= since 0)) ""
    (let ((s (floor (max 0 (- (float-time) agent-desk--offset since)))))
      (cond ((< s 60) (format "%d秒" s))
            ((< s 3600) (format "%d分" (/ s 60)))
            (t (format "%d時間%d分" (/ s 3600) (/ (% s 3600) 60)))))))

(defun agent-desk--still (card)
  "CARD が作業中なのに、しばらく動きがなければ、その時間。"
  (let ((still (or (alist-get 'still card) 0)))
    (if (zerop still) "" (format "（動きなし %s）" (agent-desk--elapsed still)))))

(defun agent-desk--right (text)
  "TEXT を窓の右端にそろえる。"
  (concat (propertize " " 'display `(space :align-to (- right ,(1+ (string-width text))))) text))

(defvar agent-desk--line-width nil "罫線の字 → 桁数。")

(defun agent-desk--line-width (&optional char)
  "罫線の字 CHAR（省けば ─）の桁数。
日本語の設定では `char-width' が 2 と答えるが、字の幅はフォントで決まるので、画面で測る。"
  (let ((char (or char ?─)))
    (or (alist-get char agent-desk--line-width)
        (if-let* ((window (and (display-graphic-p) (get-buffer-window agent-desk--view-name 'visible))))
            (setf (alist-get char agent-desk--line-width)
                  (with-selected-window window
                    (max 1.0 (/ (float (string-pixel-width (make-string 10 char))) (string-pixel-width (make-string 10 ?x))))))
          (char-width char)))))

(defun agent-desk--rule (title width &optional face)
  "TITLE つきの、WIDTH 桁の罫線。帯で区切るテーマなら帯。"
  (if (agent-desk--style :tag)
      (agent-desk--face (concat " " (downcase title) "\n") (if face 'agent-desk-ask-tag 'agent-desk-tag))
    (let* ((face (or face 'agent-desk-rule)) (dash (agent-desk--style :line ?─))
           (label (if (string-empty-p title) "" (format "[ %s ]" title)))
           (cell (agent-desk--line-width dash))
           (rest (max 0 (floor (- width 3 (* 2 cell) (string-width label)) cell))))
      (concat (agent-desk--face (make-string 2 dash) face) (agent-desk--face label face 'bold)
              (agent-desk--face (make-string rest dash) face) "\n"))))

(defun agent-desk--rich (text)
  "返事の TEXT の **太字** と `コード` だけを見た目にする。"
  (let ((start 0) (parts nil))
    (while (string-match "\\*\\*\\([^*\n]+\\)\\*\\*\\|`\\([^`\n]+\\)`" text start)
      (push (substring text start (match-beginning 0)) parts)
      (push (if (match-beginning 1) (agent-desk--face (match-string 1 text) 'agent-desk-bright)
              (agent-desk--face (match-string 2 text) 'agent-desk-code))
            parts)
      (setq start (match-end 0)))
    (apply #'concat (nreverse (cons (substring text start) parts)))))

(defun agent-desk--mark (card)
  "CARD の状態の印。`agent-desk-live' のところは動かす。"
  (let* ((state (agent-desk--state card)) (face (nth 3 (assq state agent-desk--states))))
    (pcase state
      ('working (propertize "▖" 'face face 'agent-desk-live 'spin))
      ((or 'asking 'permission) (propertize "◆" 'face face 'agent-desk-live 'pulse))
      ('error (agent-desk--face "▲" face))
      ('done (agent-desk--face "●" face))
      (_ (agent-desk--face "○" face)))))

(defun agent-desk--time (stamp)
  "会話記録の時刻 STAMP（UTC）を、この Mac の時刻で書く。"
  (condition-case nil
      (format-time-string "%-m/%-d %H:%M" (encode-time (decoded-time-set-defaults (iso8601-parse stamp))))
    (error "")))

(defun agent-desk--wrap (text width lines)
  "TEXT を WIDTH 桁で折り、LINES 行までの並びにする。入りきらなければ最後に … を付ける。"
  (let ((rest (agent-desk--one-line text)) (out nil))
    (while (and (not (string-empty-p rest)) (< (length out) lines))
      (let ((part (if (= (length out) (1- lines)) (agent-desk--cut rest width) (truncate-string-to-width rest (max 2 width)))))
        (push part out)
        (setq rest (string-trim-left (substring rest (min (length rest) (length part)))))))
    (nreverse out)))

(defun agent-desk--plain (text)
  "TEXT の **太字** と `コード` の印を外して1行にする。"
  (substring-no-properties (agent-desk--rich (agent-desk--one-line text))))

(defun agent-desk--span (seconds)
  "SECONDS を「1時間20分」の形にする。"
  (let ((m (floor (or seconds 0) 60))) (if (>= m 60) (format "%d時間%d分" (/ m 60) (% m 60)) (format "%d分" m))))

(defun agent-desk--clock (time)
  "TIME（秒）を、今日なら時刻だけ、違えば日付つきで書く。"
  (if (equal (format-time-string "%F" time) (format-time-string "%F")) (format-time-string "%H:%M" time)
    (format "%s(%c) %s" (format-time-string "%-m/%-d" time) (aref "日月火水木金土" (string-to-number (format-time-string "%w" time)))
            (format-time-string "%H:%M" time))))

(defun agent-desk--day-clock (time)
  "TIME（秒）を日付と時刻で書く。"
  (format-time-string "%-m/%-d %H:%M" time))

(defun agent-desk--bar (done total most cols face)
  "MOST を COLS 桁とした棒。DONE までを FACE で濃く、TOTAL までを薄く描く。"
  (let* ((cells (max 1 (floor cols (agent-desk--line-width ?━))))
         (at (lambda (n) (min cells (max 0 (round (* cells (/ (float n) (max 1 most))))))))
         (a (funcall at done)) (b (max a (funcall at total))))
    (concat (agent-desk--face (make-string a ?━) face) (agent-desk--face (make-string (- b a) ?━) 'agent-desk-rule))))

(defun agent-desk--button (label &rest act)
  "押すと ACT（コマンドか関数の名前と引数）を行う札。"
  (propertize (concat "[" label "]") 'face 'agent-desk-button 'mouse-face 'agent-desk-selected 'agent-desk-act act))

(defun agent-desk--bullets (items &optional face)
  "ITEMS の箇条書き。"
  (mapconcat (lambda (item) (concat "    " (agent-desk--face "- " 'agent-desk-dim)
                                    (propertize (agent-desk--under (agent-desk--rich item) (or face 'default)) 'wrap-prefix "      ") "\n"))
             items))

(defun agent-desk--table (head rows width)
  "HEAD と ROWS（文字列の並び）を、WIDTH 桁に収まる表にする。"
  (let* ((all (cons head rows)) (count (length head))
         (sizes (mapcar (lambda (i) (min 40 (apply #'max 2 (mapcar (lambda (row) (string-width (or (nth i row) ""))) all)))) (number-sequence 0 (1- count))))
         (line (lambda (row face)
                 (let ((at 2) (out " "))
                   (seq-do-indexed
                    (lambda (cell i)
                      (let ((room (if (= i (1- count)) (max 8 (- width at 2)) (nth i sizes))))
                        (setq out (concat out (propertize " " 'display `(space :align-to ,at)) (agent-desk--under (agent-desk--cut (or cell "") room) face))
                              at (+ at (nth i sizes) 2))))
                    row)
                   (concat out "\n")))))
    (concat (funcall line head 'agent-desk-dim) (mapconcat (lambda (row) (funcall line row 'default)) rows))))

;;; 描き直し

(defvar-local agent-desk--drawn nil "最後に描いた中身。")
(defvar-local agent-desk--live nil "動かす印の (位置 . 種類)。")

(defun agent-desk--replace (text)
  "今のバッファの中身を TEXT にする。同じなら何もせず nil を返す。"
  (unless (and agent-desk--drawn (equal-including-properties text agent-desk--drawn))
    (setq agent-desk--drawn text)
    (with-silent-modifications
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)))
    (setq agent-desk--live nil)
    (save-excursion
      (goto-char (point-min))
      (while-let ((found (text-property-search-forward 'agent-desk-live)))
        (push (cons (prop-match-beginning found) (prop-match-value found)) agent-desk--live)))
    (agent-desk--animate-buffer)
    t))

(defun agent-desk--animate-buffer ()
  "今のバッファの動く印を1つ進める。"
  (when agent-desk--live
    (with-silent-modifications
      (pcase-dolist (`(,at . ,kind) agent-desk--live)
        (put-text-property
         at (1+ at) 'display
         (if (eq kind 'spin)
             (let ((spinner (agent-desk--style :spinner ["▖" "▘" "▝" "▗"]))) (aref spinner (% agent-desk--frame-count (length spinner))))
           (if (or (not agent-desk-animate) (< (% agent-desk--frame-count 6) 4)) "◆" "◇")))))))

(defun agent-desk--animate ()
  "見えている印を動かす。"
  (when agent-desk-animate
    (cl-incf agent-desk--frame-count)
    (dolist (name (list agent-desk--tree-name agent-desk--view-name))
      (when (get-buffer-window name 'visible)
        (with-current-buffer name (agent-desk--animate-buffer))))))

(defun agent-desk--width (buffer fallback)
  "BUFFER が出ている窓の桁数。出ていなければ FALLBACK。"
  (if-let* ((window (get-buffer-window buffer 'visible))) (window-max-chars-per-line window) fallback))

;;; 左のツリー

(defun agent-desk--now-line (card)
  "CARD が今していることの一行。"
  (let ((get (lambda (&rest keys)
               (or (seq-some (lambda (key) (let ((v (alist-get key card))) (and v (not (string-empty-p v)) v))) keys) ""))))
    (agent-desk--one-line (if (eq (agent-desk--state card) 'working) (funcall get 'doing 'summary)
                            (funcall get 'title 'summary)))))

(defun agent-desk--quitting (session)
  "SESSION が終える途中か。"
  (when-let* ((quit (alist-get (intern session) agent-desk--quits)))
    (memql (alist-get 'end quit) '(nil 0))))

(cl-defun agent-desk--node (key width &key mark label small (note "") (note-face 'agent-desk-dim) (stem "") lines foot root)
  "ツリーの KEY のまとまり（WIDTH 桁）。
MARK は印、LABEL は名前、SMALL は名前の後ろの小さな文、NOTE は右端、
NOTE-FACE はその色、STEM は枝の線、LINES は下の行、FOOT は飾りつきの
最後の行。ROOT なら節の見出し。"
  (let* ((chosen (equal key agent-desk--selected))
         (edge (if chosen (agent-desk--face (agent-desk--style :edge "▌") 'agent-desk-accent) " "))
         (small (or small ""))
         (room (- width (length stem) (string-width note) (string-width small) 6))
         (under (concat edge (agent-desk--face (if (string-prefix-p "├" stem) "│  " (make-string (length stem) ?\s)) 'agent-desk-rule) "  "))
         (text (concat edge (agent-desk--face stem 'agent-desk-rule) mark " "
                       (agent-desk--face (agent-desk--cut label room) (if (or chosen root) 'agent-desk-bright 'default)) small
                       (agent-desk--right (agent-desk--face note note-face)) "\n"
                       (mapconcat (lambda (line) (concat under (agent-desk--face (agent-desk--cut line (- width (length stem) 5)) 'agent-desk-dim) "\n")) lines)
                       (if foot (concat under foot "\n") ""))))
    (when chosen (add-face-text-property 0 (length text) 'agent-desk-selected t text))
    (propertize text 'agent-desk-key key 'mouse-face 'agent-desk-selected)))

(defun agent-desk--card-node (card label stem width)
  "ツリーの CARD の2行。LABEL は名前、STEM は枝の線、WIDTH は桁数。"
  (let ((ago (concat (agent-desk--elapsed (alist-get 'since card)) (agent-desk--still card)))
        (waiting (agent-desk--waiting-p card)) (pending (agent-desk--pending-p card)))
    (agent-desk--node (agent-desk--key card) width :mark (agent-desk--mark card) :label label :stem stem
                      :note (cond ((agent-desk--quitting (alist-get 'session card)) "終了中")
                                  ((or waiting pending) (concat (nth 1 (assq (agent-desk--state card) agent-desk--states)) " " ago))
                                  (t ago))
                      :note-face (cond (waiting 'agent-desk-amber) (pending (nth 3 (assq (agent-desk--state card) agent-desk--states))) (t 'agent-desk-dim))
                      :lines (list (agent-desk--now-line card)))))

(defun agent-desk--root (section label width note lines foot)
  "SECTION の見出し。LABEL は名前、NOTE は右端、LINES は概要、FOOT は注記、WIDTH は桁数。"
  (agent-desk--node section width :root t :label label :note note
                    :mark (propertize (if (agent-desk--folded-p section) "▸" "▾") 'face 'agent-desk-green 'agent-desk-act (list 'agent-desk-fold section))
                    :lines (append (agent-desk--wrap lines (- width 6) 3) (list foot))))

(defun agent-desk--running-line ()
  "動いているエージェント全体の様子。"
  (let* ((where (lambda (c) (concat (alist-get 'session c)
                                    (if-let* ((root (alist-get 'root c))) (format "（%s）" (car (last (split-string root "/")))) ""))))
         (in (lambda (&rest states) (seq-filter (lambda (c) (memq (agent-desk--state c) states)) agent-desk--cards)))
         (say (lambda (head cards name) (and cards (concat head (mapconcat name cards "、"))))))
    (if (null agent-desk--cards) "動いているエージェントはありません"
      (string-join
       (delq nil (list (funcall say "返事待ち：" (funcall in 'permission 'asking) where)
                       (funcall say "エラー：" (funcall in 'error) where)
                       (funcall say "作業中：" (funcall in 'working)
                                (lambda (c) (concat (funcall where c)
                                                    (if (string-empty-p (or (alist-get 'title c) "")) "" (concat " " (agent-desk--cut (alist-get 'title c) 48))))))
                       (funcall say "手が空いている：" (funcall in 'done 'idle 'ended 'unknown) (lambda (c) (alist-get 'session c)))))
       "。"))))

(defun agent-desk--manager-foot ()
  "会話の注記。"
  (let* ((last (car (last (alist-get 'turns agent-desk--manager)))) (model (or (alist-get 'model_now agent-desk--manager) "")))
    (cond ((alist-get 'manager agent-desk--faults) (concat "会話を読めません：" (alist-get 'manager agent-desk--faults)))
          ((not (alist-get 'running agent-desk--manager)) "会話の相手は止まっています")
          (last (concat "会話：" (agent-desk--time (alist-get 't last)) " に最後の答え"
                        (if (string-empty-p model) "" (concat "・" (string-remove-prefix "claude-" model)))))
          (t "ここで話せます"))))

(defun agent-desk--agents-section (width)
  "「いま動いているもの」の節（WIDTH 桁）。"
  (let* ((cards agent-desk--cards) (sessions (seq-uniq (mapcar (lambda (c) (alist-get 'session c)) cards)))
         (talking (when-let* ((card (agent-desk--manager-card))) (eq (agent-desk--state card) 'working))))
    (concat
     (agent-desk--root "manager" "いま動いているもの" width (if talking "答えています" (format "%d 件" (length cards)))
                       (agent-desk--running-line) (agent-desk--manager-foot))
     (unless (agent-desk--folded-p "manager")
       (mapconcat
        (lambda (session)
          (let* ((group (seq-filter (lambda (c) (equal session (alist-get 'session c))) cards)) (last (car (last group))))
            (if (cdr group)
                (concat "  " (agent-desk--face session 'agent-desk-bright) "\n"
                        (mapconcat (lambda (card)
                                     (agent-desk--card-node card (concat "claude " (string-replace "terminal_" "#" (alist-get 'pane card)))
                                                            (if (eq card last) "└─ " "├─ ") width))
                                   group))
              (agent-desk--card-node last session "" width))))
        sessions)))))

(defun agent-desk--summary-of (place)
  "作業フォルダ PLACE の、AI の要約。無ければ nil。"
  (seq-find (lambda (p) (equal place (alist-get 'place p))) (alist-get 'projects (alist-get 'summary agent-desk--status))))

(defun agent-desk--focus-line ()
  "今日いちばん時間を使ったもの。"
  (let ((today (seq-filter (lambda (g) (>= (alist-get 'today g) 60)) (agent-desk--projects))))
    (if (null today) "今日はまだ AI が動いていません"
      (concat (format "いちばんは %s（%s）" (alist-get 'name (car today)) (agent-desk--span (alist-get 'today (car today))))
              (if (cdr today) (concat "。ほかに " (mapconcat (lambda (g) (alist-get 'name g)) (seq-take (cdr today) 3) "、")) "")))))

(defun agent-desk--status-foot ()
  "全体像の注記。"
  (let ((summary (alist-get 'summary agent-desk--status)))
    (cond ((alist-get 'status agent-desk--faults) (concat "状況を読めません：" (alist-get 'status agent-desk--faults)))
          ((null agent-desk--status) "読んでいます…")
          ((alist-get 'running agent-desk--status) (if (equal (alist-get 'mode agent-desk--status) "tidy") "整理しています…" "要約しています…"))
          (t (concat (if summary (concat (agent-desk--day-clock (alist-get 't summary)) " の要約") "まだ要約がありません") "・" (agent-desk--focus-line))))))

(defun agent-desk--status-section (width)
  "「全体像」の節（WIDTH 桁）。"
  (let* ((groups (seq-take (agent-desk--projects) 12)) (most (apply #'max 60 (mapcar (lambda (g) (alist-get 'today g)) groups)))
         (total (apply #'+ (mapcar (lambda (g) (alist-get 'today g)) (alist-get 'groups agent-desk--status)))))
    (concat
     (agent-desk--root "status" "全体像" width (if (>= total 60) (concat "今日 " (agent-desk--span total)) "")
                       (or (when-let* ((said (alist-get 'overall (alist-get 'summary agent-desk--status)))) (agent-desk--plain said)) (if agent-desk--status (agent-desk--focus-line) "")) (agent-desk--status-foot))
     (unless (agent-desk--folded-p "status")
       (mapconcat
        (lambda (g)
          (let* ((place (alist-get 'place g)) (summary (agent-desk--summary-of place)) (today (alist-get 'today g))
                 (here (agent-desk--sort (seq-filter (lambda (c) (equal place (alist-get 'root c))) agent-desk--cards)))
                 (left (length (if summary (alist-get 'next summary) (alist-get 'open g)))))
            (agent-desk--node (concat "status:" place) width :label (alist-get 'name g)
                              :mark (if here (agent-desk--mark (car here)) (agent-desk--face "·" 'agent-desk-dim))
                              :small (and (> left 0) (agent-desk--face (format " 残り%d" left) 'agent-desk-amber))
                              :note (if (>= today 60) (agent-desk--span today) (concat (agent-desk--elapsed (alist-get 'last g)) "前"))
                              :lines (list (agent-desk--plain (if summary (alist-get 'now summary) (alist-get 'prompt (car (alist-get 'turns g))))))
                              :foot (and (>= today 60) (agent-desk--bar today today most (- width 8) 'agent-desk-green)))))
        groups)))))

(defun agent-desk--usage-line ()
  "使用量の一行。"
  (let ((usage (alist-get 'usage agent-desk--claude)))
    (if (null (alist-get 'at usage)) "使用量の記録がまだありません（Claude Code のステータスラインが動くと出ます）"
      (mapconcat (pcase-lambda (`(,name . ,u)) (format "%sで %s%%（%s）" name (alist-get 'used u) (agent-desk--reset-line u)))
                 (agent-desk--usages) "・"))))

(defun agent-desk--usages ()
  "使用量の並び。((\"5時間\" . 中身) …)。"
  (let ((usage (alist-get 'usage agent-desk--claude)))
    (delq nil (mapcar (pcase-lambda (`(,key . ,name)) (when-let* ((u (alist-get key usage))) (cons name u)))
                      '((five_hour . "5時間") (seven_day . "7日"))))))

(defun agent-desk--reset-line (usage)
  "USAGE が元に戻る時刻。"
  (let ((at (alist-get 'resets usage))) (if (memql at '(nil 0)) "" (concat (agent-desk--clock at) " に戻る"))))

(defun agent-desk--claude-foot ()
  "Claude の注記。"
  (let ((at (alist-get 'at (alist-get 'usage agent-desk--claude))) (version (or (alist-get 'version agent-desk--claude) "")))
    (cond ((alist-get 'claude agent-desk--faults) (concat "Claude の様子を読めません：" (alist-get 'claude agent-desk--faults)))
          ((null agent-desk--claude) "読んでいます…")
          (t (concat (if at (concat (agent-desk--clock at) " の記録・") "") "Claude Code" (if (string-empty-p version) "" (concat " v" version)))))))

(defun agent-desk--or (text default)
  "TEXT が空なら DEFAULT。"
  (if (or (null text) (string-empty-p text)) default text))

(defun agent-desk--claude-line (part)
  "Claude の枝 PART の (数 . 一言)。"
  (let* ((c agent-desk--claude) (off (lambda (n) (if (> n 0) (format "（切っている %d）" n) "")))
         (names (lambda (items) (mapconcat (lambda (i) (alist-get 'name i)) items "、"))))
    (pcase part
      ("model" (cons nil (concat (agent-desk--or (alist-get 'model c) "既定") "・" (agent-desk--or (alist-get 'effort c) "既定")
                                 (if (string-empty-p (or (alist-get 'mode c) "")) "" (format "・%s モード" (alist-get 'mode c))))))
      ("skills" (let* ((all (alist-get 'skills c)) (on (seq-remove (lambda (s) (equal "off" (alist-get 'state s))) all))
                       (used (seq-take (sort (seq-filter (lambda (s) (> (alist-get 'count s) 0)) on)
                                             (lambda (a b) (> (alist-get 'count a) (alist-get 'count b))))
                                       3)))
                  (cons (length all)
                        (concat (if used (concat "よく使う：" (mapconcat (lambda (s) (format "%s %d回" (alist-get 'name s) (alist-get 'count s))) used "、")) "")
                                (funcall off (- (length all) (length on)))))))
      ("mcp" (let* ((all (alist-get 'mcp c)) (on (seq-filter (lambda (m) (alist-get 'on m)) all)))
               (cons (length all) (concat (funcall names on) (funcall off (- (length all) (length on)))))))
      ("plugins" (let ((all (alist-get 'plugins c)))
                   (cons (length all) (agent-desk--or (mapconcat (lambda (p) (concat (car (split-string (alist-get 'name p) "@")) (if (alist-get 'on p) "" "（切）"))) all "、") "なし"))))
      ("hooks" (let ((all (alist-get 'hooks c)))
                 (cons (length all) (agent-desk--or (string-join (seq-uniq (mapcar (lambda (h) (alist-get 'what h)) all)) "、") "なし")))))))

(defun agent-desk--claude-section (width)
  "「Claude」の節（WIDTH 桁）。"
  (let ((five (alist-get 'five_hour (alist-get 'usage agent-desk--claude))))
    (concat
     (agent-desk--root "claude" "Claude" width (if five (format "5時間 %s%%" (alist-get 'used five)) "")
                       (if agent-desk--claude (agent-desk--usage-line) "") (agent-desk--claude-foot))
     (unless (or (agent-desk--folded-p "claude") (null agent-desk--claude))
       (mapconcat (pcase-lambda (`(,part . ,name))
                    (pcase-let ((`(,count . ,line) (agent-desk--claude-line part)))
                      (agent-desk--node (concat "claude:" part) width :mark (agent-desk--face "·" 'agent-desk-dim) :label name
                                        :note (if count (number-to-string count) "") :lines (list line))))
                  agent-desk--claude-parts)))))

(defun agent-desk--tree-text (width)
  "ツリーの中身（WIDTH 桁）。"
  (let* ((cards agent-desk--cards) (pending (seq-count #'agent-desk--pending-p cards)) (words (agent-desk--style :words)))
    (concat
     (agent-desk--face (concat " " (agent-desk--style :logo)) 'agent-desk-logo)
     (if (agent-desk--style :tag) ; acme の札：書いてある言葉がそのまま命令になる
         (concat "  " (mapconcat (pcase-lambda (`(,word . ,command))
                                   (propertize word 'face 'agent-desk-default 'mouse-face 'agent-desk-selected 'agent-desk-act (list command)))
                                 '(("New" . agent-desk-new) ("Get" . agent-desk-refresh) ("Look" . agent-desk-next-waiting) ("Del" . agent-desk-quit)) " "))
       "")
     "\n"
     (agent-desk--face (format " %s@localhost:%d " (user-login-name) agent-desk-port) 'agent-desk-dim)
     (pcase agent-desk--link
       ('up (agent-desk--face (nth 0 words) 'agent-desk-green))
       ('down (agent-desk--face (nth 1 words) 'agent-desk-red))
       (_ (agent-desk--face (nth 2 words) 'agent-desk-amber)))
     (if (agent-desk--saved 'notify) (agent-desk--face "  通知あり" 'agent-desk-dim) "")
     "\n\n "
     ;; エージェント1つにつき1つの升
     (mapconcat (lambda (card) (agent-desk--face "■" (nth 3 (assq (agent-desk--state card) agent-desk--states)))) cards " ")
     (agent-desk--right (concat (agent-desk--face (format "%d 件" (length cards)) 'agent-desk-dim)
                                (and (> pending 0) (agent-desk--face (format " / あと %d" pending) 'agent-desk-amber))))
     "\n" (agent-desk--rule "AGENTS" width) (agent-desk--agents-section width)
     (agent-desk--rule "OVERVIEW" width) (agent-desk--status-section width)
     (agent-desk--rule "CLAUDE" width) (agent-desk--claude-section width)
     (agent-desk--rule "" width) " "
     (mapconcat (pcase-lambda (`(,key ,text ,command))
                  (propertize (agent-desk--key-label key text) 'mouse-face 'agent-desk-selected 'agent-desk-act (list command)))
                '(("N" "次の手番" agent-desk-next-waiting) ("C" "新しい作業" agent-desk-new) ("t" "テーマ" agent-desk-switch-theme) ("?" "キー" agent-desk-help))))))

(defvar-local agent-desk--shown nil "ツリーで最後に見せた、選んでいるもの。")

(defun agent-desk--goto-selected ()
  "ツリーで、選んでいるものの行に移る。"
  (goto-char (point-min))
  (when-let* ((found (and agent-desk--selected
                          (text-property-search-forward 'agent-desk-key agent-desk--selected #'equal))))
    (goto-char (prop-match-beginning found))))

(defun agent-desk--paint-tree ()
  "ツリーを描く。選び直したときだけそこへ移り、そうでなければ見ている行を保つ。"
  (when-let* ((buffer (get-buffer agent-desk--tree-name)))
    (with-current-buffer buffer
      (let ((windows (mapcar (lambda (w) (list w (line-number-at-pos (window-start w)) (line-number-at-pos (window-point w)))) (get-buffer-window-list buffer nil t)))
            (at (lambda (line) (goto-char (point-min)) (forward-line (1- line)) (point))))
        (when (or (agent-desk--replace (agent-desk--tree-text (agent-desk--width buffer agent-desk-tree-width)))
                  (not (equal agent-desk--shown agent-desk--selected)))
          (let ((moved (not (equal agent-desk--shown agent-desk--selected))))
            (setq agent-desk--shown agent-desk--selected)
            (pcase-dolist (`(,window ,start ,point) windows)
              (set-window-start window (funcall at start) t)
              (if moved (agent-desk--goto-selected) (funcall at point))
              (set-window-point window (point)))
            (agent-desk--goto-selected)))))))

;;; 右の表示

(defun agent-desk--screen-text (screen)
  "画面の文 SCREEN に、行の頭を見て色を付ける。"
  (mapconcat
   (lambda (line)
     (let ((line (replace-regexp-in-string "─\\{24,\\}" (make-string 24 ?─) line)))
       (cond ((string-match-p "\\`[ ─━═╭╮╰╯]*[─━═╭╮╰╯][ ─━═╭╮╰╯]*\\'" line) (agent-desk--face line 'agent-desk-dim))
             ((string-match-p "\\`[│ ]*[❯›>] " line) (agent-desk--face line 'agent-desk-magenta))
             ((string-match "\\`[⏺●•] ?" line)
              (concat (agent-desk--face (match-string 0 line) 'agent-desk-green)
                      (agent-desk--face (substring line (match-end 0)) 'agent-desk-bright)))
             ((string-match-p "\\`[✻✽✶✢·✳] " line) (agent-desk--face line 'agent-desk-cyan))
             ((string-match-p "\\`[ │]*[0-9]+ +\\+" line) (agent-desk--face line 'agent-desk-green))
             ((string-match-p "\\`[ │]*[0-9]+ +-" line) (agent-desk--face line 'agent-desk-red))
             ((string-match-p "\\`[ ]*⎿" line) (agent-desk--face line 'agent-desk-dim))
             (t line))))
   (split-string (or screen "") "\n") "\n"))

(defun agent-desk--simple-question (card)
  "CARD の質問が1つで、1つだけ選ぶものなら、その質問。"
  (let ((questions (alist-get 'question card)))
    (and (eq (agent-desk--state card) 'asking) questions (null (cdr questions))
         (not (alist-get 'multiSelect (car questions))) (car questions))))

(defun agent-desk--choices (card)
  "CARD に番号で答えられる選択肢。((\"1\" 名前 説明) …)。無ければ nil。"
  (cond ((not (agent-desk--waiting-p card)) nil)
        ((agent-desk--simple-question card)
         (seq-map-indexed (lambda (o i) (list (number-to-string (1+ i)) (alist-get 'label o) (alist-get 'description o)))
                          (seq-take (alist-get 'options (agent-desk--simple-question card)) 9)))
        ((and (eq (agent-desk--state card) 'asking) (alist-get 'question card)) nil)
        ((equal (car agent-desk--options) (agent-desk--key card))
         (mapcar (lambda (o) (list (alist-get 'n o) (alist-get 'label o) nil)) (cdr agent-desk--options)))))

(defun agent-desk--ask-text (card width)
  "CARD が待っている質問か許可（WIDTH 桁）。"
  (if (not (agent-desk--waiting-p card)) ""
    (let* ((permission (alist-get 'permission card)) (questions (alist-get 'question card)) (choices (agent-desk--choices card)))
      (concat
       (agent-desk--rule (if (eq (agent-desk--state card) 'permission) "AUTHORIZATION REQUIRED" "INPUT REQUIRED") width 'agent-desk-amber)
       (if questions
           (mapconcat (lambda (one) (concat " " (agent-desk--face (or (alist-get 'question one) "") 'agent-desk-bright) "\n")) questions)
         (let ((tool (alist-get 'tool permission)) (input (alist-get 'input permission)))
           (concat " " (if (string-empty-p (or tool "")) "" (agent-desk--face (concat tool "  ") 'agent-desk-amber))
                   (agent-desk--face (if (string-empty-p (concat tool input)) "確認を待っています" (or input "")) 'agent-desk-bright) "\n")))
       (if choices
           (mapconcat (pcase-lambda (`(,n ,label ,description))
                        (concat " " (propertize (concat (agent-desk--face (format " %s " n) 'agent-desk-ask-key) " " (or label ""))
                                                'agent-desk-answer n 'mouse-face 'agent-desk-selected)
                                (if (string-empty-p (or description "")) ""
                                  (agent-desk--face (concat "  " description) 'agent-desk-dim))
                                "\n"))
                      choices)
         (concat " " (agent-desk--face (if (cdr questions) "質問が複数あります。" "番号では答えられない画面です。") 'agent-desk-dim)
                 (agent-desk--key-label "k" "直接操作で答える") "\n"))))))

(defun agent-desk--direct-p (card)
  "CARD が、番号1つでは答えられない質問か許可を待っているか。画面をまだ読んでいなければ nil。"
  (and (agent-desk--waiting-p card) (not (agent-desk--choices card))
       (or (and (eq (agent-desk--state card) 'asking) (alist-get 'question card))
           (equal (car agent-desk--options) (agent-desk--key card)))
       t))

(defun agent-desk--line (name text &optional face)
  "「NAME TEXT」の1行。TEXT が空なら空。"
  (if (string-empty-p (or text "")) ""
    (concat (agent-desk--face (format " %-6s " name) 'agent-desk-dim) (agent-desk--under text (or face 'default)) "\n")))

(defun agent-desk--short-model (name)
  "モデル NAME の短い名前。"
  (string-remove-prefix "claude-" (or name "")))

(defun agent-desk--pref-note (key)
  "KEY のモデルか深さを変えた結果の文（1分だけ出す）。"
  (let ((pref (alist-get key agent-desk--prefs nil nil #'equal)))
    (and (alist-get 'note pref) (< (- (float-time) (alist-get 'at pref)) 60) (alist-get 'note pref))))

(defun agent-desk--prefs-text (card)
  "CARD（会話なら nil でもよい）のモデルと考える深さと、変える札。"
  (let* ((manager (eq (agent-desk--kind) 'manager)) (prefs (alist-get 'prefs agent-desk--manager)) (general "Claude の設定どおり")
         (key (if manager "manager" (agent-desk--key card))) (note (agent-desk--pref-note key)))
    (cond
     (manager
      (concat (agent-desk--line "MODEL" (concat (agent-desk--or (alist-get 'model prefs) general) " " (agent-desk--button "m 変える" 'agent-desk-set-model)
                                                "   " (agent-desk--face "EFFORT " 'agent-desk-dim) (agent-desk--or (alist-get 'effort prefs) general) " "
                                                (agent-desk--button "E 変える" 'agent-desk-set-effort)))
              (agent-desk--line "" (or note
                                       (if (alist-get 'running agent-desk--manager)
                                           (concat (if (string-empty-p (or (alist-get 'model_now agent-desk--manager) "")) ""
                                                     (format "いまは %s で動いています。" (agent-desk--short-model (alist-get 'model_now agent-desk--manager))))
                                                   "変えると、手が空いていればいまの会話にもすぐ効きます")
                                         "次に「会話を始める」ときから効きます"))
                                'agent-desk-dim)))
     (t
      (concat (agent-desk--line "MODEL" (concat (agent-desk--or (agent-desk--short-model (alist-get 'model card)) "？") " "
                                                (if (agent-desk--busy-p card) "" (agent-desk--button "m 変える" 'agent-desk-set-model))
                                                "   " (agent-desk--face "EFFORT " 'agent-desk-dim)
                                                (or (alist-get 'effort (alist-get key agent-desk--prefs nil nil #'equal)) "") " "
                                                (if (agent-desk--busy-p card) (agent-desk--face "作業中・返事待ちの間は変えられません" 'agent-desk-dim)
                                                  (agent-desk--button "E 変える" 'agent-desk-set-effort))))
              (agent-desk--line "" note 'agent-desk-amber))))))

(defun agent-desk--quit-line (session)
  "SESSION を終える途中の様子。"
  (when-let* ((quit (alist-get (intern session) agent-desk--quits)))
    (if (string-empty-p (or (alist-get 'error quit) "")) (agent-desk--line "QUIT" (alist-get 'step quit) 'agent-desk-amber)
      (agent-desk--line "QUIT" (concat "終えられませんでした：" (alist-get 'error quit)) 'agent-desk-red))))

(defun agent-desk--panel (card width)
  "CARD の題名・場所・モデル・今していること・待っている質問（WIDTH 桁）。"
  (let ((state (agent-desk--state card)))
    (concat
     (agent-desk--rule "STATUS" width)
     (unless (eq (agent-desk--kind) 'manager)
       (concat (agent-desk--line "TITLE" (alist-get 'title card) 'agent-desk-bright)
               (agent-desk--line "PATH" (concat (alist-get 'place card)
                                                (when (equal (alist-get 'source card) "none") "  記録なし")))))
     (agent-desk--prefs-text card)
     (pcase state
       ('working (agent-desk--line "EXEC" (agent-desk--cut (agent-desk--now-line card) (* 2 width)) 'agent-desk-cyan))
       ('error (agent-desk--line "ERROR" (agent-desk--cut (agent-desk--one-line (alist-get 'last card)) 400) 'agent-desk-red))
       ((and 'done (guard (not (eq (agent-desk--kind) 'manager))))
        (agent-desk--line "LAST" (agent-desk--cut (agent-desk--rich (agent-desk--one-line (alist-get 'last card))) 400) 'agent-desk-green)))
     (agent-desk--quit-line (alist-get 'session card))
     (agent-desk--ask-text card width))))

(defun agent-desk--turn-text (turn width &optional full)
  "履歴の TURN（WIDTH 桁）。FULL なら返事を全部出す。"
  (let* ((stamp (alist-get 't turn)) (answer (or (alist-get 'answer turn) "")) (open (or full (member stamp agent-desk--opened)))
         (first (or (seq-find (lambda (l) (not (string-blank-p l))) (split-string answer "\n")) ""))
         (tools (alist-get 'tools turn))
         (tools (if (numberp tools) (if (> tools 0) (format "道具 %d 回" tools) "") ; 状況のやりとりは回数だけ
                  (mapconcat (pcase-lambda (`(,name . ,n)) (if (> n 1) (format "%s×%d" name n) (symbol-name name))) tools "  "))))
    (propertize
     (concat
      (agent-desk--face (format "\n[%s] " (if (numberp stamp) (agent-desk--day-clock stamp) (agent-desk--time stamp))) 'agent-desk-dim)
      (if (string-empty-p (or (alist-get 'session turn) "")) "" (agent-desk--face (concat (alist-get 'session turn) " ") 'agent-desk-dim))
      (agent-desk--face (agent-desk--style :prompt "$ ") 'agent-desk-magenta)
      (propertize (agent-desk--face (agent-desk--indent (agent-desk--cut (alist-get 'prompt turn) (if open 4000 600))) 'agent-desk-bright)
                  'wrap-prefix "    ") "\n"
      (if (string-empty-p tools) "" (propertize (agent-desk--face (concat "    " tools "\n") 'agent-desk-cyan) 'wrap-prefix "    "))
      (cond ((string-empty-p answer) "")
            (open (concat (agent-desk--face (if full "    " "  ▾ ") 'agent-desk-green)
                          (propertize (agent-desk--indent (agent-desk--rich answer)) 'wrap-prefix "    ") "\n"))
            (t (concat (agent-desk--face "  ▸ " 'agent-desk-green) (agent-desk--cut (agent-desk--rich first) (- width 8)) "\n")))
      (if (alist-get 'open turn) (concat "    " (agent-desk--face "やり残し\n" 'agent-desk-amber) (agent-desk--bullets (alist-get 'open turn))) ""))
     'agent-desk-turn (if full nil stamp))))

(defun agent-desk--history-text (width)
  "履歴の中身（WIDTH 桁）。"
  (if (not (equal (car agent-desk--history) agent-desk--selected))
      (agent-desk--face " 読んでいます…\n" 'agent-desk-dim)
    (let* ((history (cdr agent-desk--history)) (turns (alist-get 'turns history)) (logs (alist-get 'worklogs history)))
      (concat
       (when logs
         (concat (agent-desk--rule "WORKLOG" width)
                 (mapconcat (lambda (name)
                              (concat " " (propertize (agent-desk--face (substring name 8 18) 'agent-desk-cyan 'underline)
                                                      'agent-desk-act (list 'agent-desk--open-worklog name) 'mouse-face 'agent-desk-selected)))
                            logs)
                 "\n"))
       (agent-desk--rule "HISTORY" width)
       (if turns (mapconcat (lambda (turn) (agent-desk--turn-text turn width)) turns)
         (agent-desk--face " 会話がまだないか、記録の新しいところ（末尾 4MB）に頼んだことがありません\n" 'agent-desk-dim))))))

(defconst agent-desk--asks
  '(("全体の状況" . "全体の状況を教えて。返事を待っているものから順に。")
    ("今日のまとめ" . "今日なにをしたか、./desk today を使ってセッションごとにまとめて。")
    ("返事待ち" . "返事を待っているセッションと、それぞれ何を聞かれているかをまとめて。"))
  "会話の相手への定型の頼みごと（index.html の .quick と同じ文）。")

(defun agent-desk--talk-text (width)
  "会話の中身（WIDTH 桁）。"
  (let ((turns (alist-get 'turns agent-desk--manager)) (running (alist-get 'running agent-desk--manager)) (card (agent-desk--manager-card)))
    (concat
     (agent-desk--rule "TALK" width)
     (cond ((null agent-desk--manager) (agent-desk--face " 読んでいます…\n" 'agent-desk-dim))
           (turns (mapconcat (lambda (turn) (agent-desk--turn-text turn width t)) turns))
           (t (propertize (agent-desk--face (concat " ここに話すと、動いているもの全体を見て答えます。全体の状況や今日のまとめを頼めます。\n"
                                                    " 各セッションへの伝言も頼めます（送る前に確認します）。\n")
                                            'agent-desk-dim)
                          'wrap-prefix " ")))
     "\n"
     (cond (agent-desk--booting (agent-desk--face " 起動しています（20秒ほど）…\n" 'agent-desk-amber))
           ((and agent-desk--manager (not running)) (concat " " (agent-desk--button "会話を始める" 'agent-desk-start-talk) "\n"))
           (card (concat " " (mapconcat (lambda (ask) (agent-desk--button (car ask) 'agent-desk--quick (cdr ask))) agent-desk--asks " ")
                         "  " (agent-desk--key-label "e" "話す") "\n")))
     (if (alist-get 'error agent-desk--manager) (agent-desk--face (concat " " (alist-get 'error agent-desk--manager) "\n") 'agent-desk-red) "")
     (if card (agent-desk--panel card width)
       (concat (agent-desk--rule "STATUS" width) (if agent-desk--manager (agent-desk--prefs-text nil) "") (agent-desk--quit-line agent-desk--manager-session))))))

(defun agent-desk--project-text (place group &optional link)
  "作業フォルダ PLACE（集めたものは GROUP）の要約。LINK なら見出しを押せるようにする。"
  (let* ((summary (agent-desk--summary-of place)) (name (or (alist-get 'name group) place))
         (list (lambda (title items face) (if items (concat "   " (agent-desk--face title 'agent-desk-dim) "\n" (agent-desk--bullets items face)) ""))))
    (concat
     "\n " (if link (propertize (agent-desk--face name 'agent-desk-bright 'underline) 'mouse-face 'agent-desk-selected
                                'agent-desk-act (list 'agent-desk--select (concat "status:" place)))
             (agent-desk--face name 'agent-desk-bright))
     (agent-desk--face (concat "  " place (if group (format "  %s前" (agent-desk--elapsed (alist-get 'last group))) "")) 'agent-desk-dim) "\n"
     (if summary
         (concat "   " (propertize (agent-desk--rich (agent-desk--one-line (alist-get 'now summary))) 'wrap-prefix "   ") "\n"
                 (funcall list "やり残し" (alist-get 'next summary) 'agent-desk-amber)
                 (funcall list "最近終わったこと" (alist-get 'done summary) 'default))
       (funcall list "やり残し（返事から）" (alist-get 'open group) 'agent-desk-amber))
     )))

(defun agent-desk--status-text (width)
  "全体像か、1つの作業フォルダの中身（WIDTH 桁）。"
  (let* ((status agent-desk--status) (summary (alist-get 'summary status)) (place (agent-desk--part)) (groups (agent-desk--projects))
         (group (and place (seq-find (lambda (g) (equal place (alist-get 'place g))) groups))))
    (if (null status) (agent-desk--face (concat " " (agent-desk--status-foot) "\n") 'agent-desk-dim)
      (concat
       (agent-desk--rule (if place (or (alist-get 'name group) place) "OVERVIEW") width)
       " " (agent-desk--face (cond ((alist-get 'running status) "要約しています（1〜2分）…")
                                   (summary (format "%s に%s（AI）。次の要約は %s（新しいやりとりがあれば）" (agent-desk--day-clock (alist-get 't summary))
                                                    (if (equal (alist-get 'mode summary) "tidy") "整理" "要約") (alist-get 'next status)))
                                   (t "まだ要約がありません"))
                             'agent-desk-dim)
       (if (alist-get 'running status) "" (concat "  " (agent-desk--button "T 整理する" 'agent-desk-tidy))) "\n"
       (if (string-empty-p (or (alist-get 'error status) "")) "" (agent-desk--face (concat " " (alist-get 'error status) "\n") 'agent-desk-red))
       (if place
           (concat (agent-desk--project-text place group)
                   "\n" (agent-desk--rule (format "やりとり（新しい順。ここ3日で %d 回）" (or (alist-get 'count group) 0)) width)
                   (mapconcat (lambda (turn) (agent-desk--turn-text turn width)) (alist-get 'turns group)))
         (concat
          (if summary (concat "\n " (propertize (agent-desk--rich (alist-get 'overall summary)) 'wrap-prefix " ") "\n") "")
          "\n" (agent-desk--rule "AI が動いた時間（今日／ここ3日）" width)
          (let* ((most (apply #'max 60 (mapcar (lambda (g) (alist-get 'total g)) groups))) (cols (max 10 (- width 58))))
            (mapconcat (lambda (g)
                         (concat " " (propertize (agent-desk--cut (alist-get 'name g) 26) 'mouse-face 'agent-desk-selected
                                                 'agent-desk-act (list 'agent-desk--select (concat "status:" (alist-get 'place g))))
                                 (propertize " " 'display '(space :align-to 29)) (agent-desk--bar (alist-get 'today g) (alist-get 'total g) most cols 'agent-desk-green)
                                 (agent-desk--right (agent-desk--face (format "%s／%s" (agent-desk--span (alist-get 'today g)) (agent-desk--span (alist-get 'total g))) 'agent-desk-dim))
                                 "\n"))
                       groups))
          "\n" (agent-desk--rule "作業フォルダ" width)
          (mapconcat (lambda (g) (agent-desk--project-text (alist-get (quote place) g) g t)) groups)))))))

(defconst agent-desk--writes
  "変えると ~/.claude/settings.json に書きます（書く前の写しを ~/.local/state/agent-desk/settings-backup/ に残します）。新しく起動するセッションから効きます。")

(defun agent-desk--claude-text (width)
  "Claude の見出しか、その枝の中身（WIDTH 桁）。"
  (let* ((c agent-desk--claude) (part (agent-desk--part)) (choices (alist-get 'choices c))
         (hint (lambda (&rest lines) (concat "\n" (mapconcat (lambda (line) (propertize (agent-desk--face (concat " " line "\n") 'agent-desk-dim) 'wrap-prefix " ")) lines))))
         (choose (lambda (label &rest act) (apply #'agent-desk--button label act)))
         (switch (lambda (kind item) (agent-desk--button (if (alist-get 'on item) "入" "切") 'agent-desk--set-claude kind (alist-get 'name item)
                                                         (if (alist-get 'on item) :false t))))
         (head (agent-desk--rule (or (cdr (assoc part agent-desk--claude-parts)) "CLAUDE") width)))
    (if (null c) (agent-desk--face (concat " " (agent-desk--claude-foot) "\n") 'agent-desk-dim)
      (concat
       head
       (pcase part
         ("model"
          (concat
           (agent-desk--table
            '("何の" "設定")
            (append (list (list "既定のモデル" (funcall choose (agent-desk--or (alist-get 'model c) "既定") 'agent-desk--choose-claude "model" ""))
                          (list "既定の考える深さ" (funcall choose (agent-desk--or (alist-get 'effort c) "既定") 'agent-desk--choose-claude "effort" "")))
                    (mapcar (pcase-lambda (`(,model . ,effort))
                              (list (format "%s の考える深さ" model) (funcall choose (agent-desk--or effort "既定") 'agent-desk--choose-claude "effort" (symbol-name model))))
                            (alist-get 'efforts c))
                    (list (list "許可のモード" (agent-desk--or (alist-get 'mode c) "既定")) (list "Claude Code の版" (alist-get 'version c))))
            width)
           (funcall hint (concat agent-desk--writes "許可のモードは見るだけです。"))))
         ("skills"
          (concat
           (agent-desk--table
            '("使い方" "名前" "どこの" "回数" "最後" "説明")
            (mapcar (lambda (s)
                      (list (funcall choose (or (alist-get (intern (alist-get 'state s)) (alist-get 'skills choices)) (alist-get 'state s))
                                     'agent-desk--choose-claude "skill" (alist-get 'name s))
                            (alist-get 'name s) (alist-get 'from s) (if (> (alist-get 'count s) 0) (number-to-string (alist-get 'count s)) "")
                            (if (> (alist-get 'last s) 0) (format-time-string "%-m/%-d" (alist-get 'last s)) "") (alist-get 'desc s)))
                    (alist-get 'skills c))
            width)
           (funcall hint "「名前だけ見せる」は説明を AI に渡さない、「自分で呼ぶときだけ」は AI からは呼ばず /名前 でだけ使う。" agent-desk--writes)))
         ("mcp"
          (concat
           (agent-desk--table '("入切" "名前" "種類" "使える場所")
                              (mapcar (lambda (m) (list (if (alist-get 'can m) (funcall switch "mcp" m) "プラグインで") (alist-get 'name m) (alist-get 'kind m) (alist-get 'scope m)))
                                      (alist-get 'mcp c))
                              width)
           (funcall hint "切ると deniedMcpServers に入り、どのフォルダでも使わなくなります。プラグインの MCP はプラグインごと切ります。" agent-desk--writes
                    "claude.ai でつないだもの（Gmail・Google ドライブなど）は Mac の設定ファイルにないので、ここには出ません。秘密が入りうる引数・環境変数・URL のパスは出しません。")))
         ("plugins"
          (concat
           (agent-desk--table '("入切" "名前" "版" "スキル" "MCP")
                              (mapcar (lambda (p) (list (funcall switch "plugin" p) (alist-get 'name p) (alist-get 'version p)
                                                        (number-to-string (alist-get 'skills p)) (number-to-string (alist-get 'mcp p))))
                                      (alist-get 'plugins c))
                              width)
           (funcall hint (concat "切ると、中のスキルと MCP がまとめて使えなくなります。" agent-desk--writes))))
         ("hooks"
          (concat (agent-desk--table '("いつ" "対象" "動かすもの")
                                     (mapcar (lambda (h) (list (alist-get 'event h) (alist-get 'matcher h) (alist-get 'what h))) (alist-get 'hooks c)) width)
                  (funcall hint "hook は全部のセッションに響くので、ここでは見るだけです。")))
         (_
          (let ((at (alist-get 'at (alist-get 'usage c))) (link (lambda (key name) (concat "\n " (propertize (agent-desk--face name 'agent-desk-bright 'underline)
                                                                                                             'mouse-face 'agent-desk-selected 'agent-desk-act (list 'agent-desk--select key))
                                                                                          "\n"))))
            (concat
             " " (agent-desk--face (if at (format "使用量（%s の記録。/usage と同じ数字）" (agent-desk--clock at)) (agent-desk--usage-line)) 'agent-desk-dim) "\n"
             (mapconcat (pcase-lambda (`(,name . ,u))
                          (let ((used (alist-get 'used u)))
                            (concat " " name (propertize " " 'display '(space :align-to 9))
                                    (agent-desk--bar used 100 100 (max 10 (- width 45)) (if (>= used 80) 'agent-desk-red 'agent-desk-green))
                                    (agent-desk--right (agent-desk--face (format "%s%%・%s" used (agent-desk--reset-line u)) 'agent-desk-dim)) "\n")))
                        (agent-desk--usages))
             (funcall link "manager" "いま動いているもの")
             " " (propertize (agent-desk--running-line) 'wrap-prefix " ") "\n " (agent-desk--face (agent-desk--manager-foot) 'agent-desk-dim) "\n"
             (funcall link "status" "全体像")
             " " (propertize (agent-desk--rich (or (alist-get 'overall (alist-get 'summary agent-desk--status)) "まだありません")) 'wrap-prefix " ") "\n "
             (agent-desk--face (agent-desk--status-foot) 'agent-desk-dim) "\n"))))))))

(defun agent-desk--connect-text ()
  "つながっていないときの中身。"
  (concat "\n" (agent-desk--face (format " > connect 127.0.0.1:%d\n" agent-desk-port) 'agent-desk-dim)
          (cond (agent-desk--starting
                 (agent-desk--face (format " > %s start\n   サーバーを起動しています…\n" (abbreviate-file-name agent-desk-command)) 'agent-desk-amber))
                ((eq agent-desk--link 'down)
                 (concat (agent-desk--face (format " > %s  %s\n\n " (nth 1 (agent-desk--style :words)) agent-desk--problem) 'agent-desk-red)
                         (agent-desk--key-label "g" "サーバーを起動してつなぎ直す")))
                (t (agent-desk--face " > dialing…\n" 'agent-desk-amber)))))

(defun agent-desk--view-text (width)
  "右の表示の中身（WIDTH 桁）。"
  (let ((card (agent-desk--current)) (tab (agent-desk--tab-now)))
    (cond
     ((not (eq agent-desk--link 'up)) (agent-desk--connect-text))
     ((eq (agent-desk--kind) 'status) (agent-desk--status-text width))
     ((eq (agent-desk--kind) 'claude) (agent-desk--claude-text width))
     ((or (eq tab 'talk) (and (eq (agent-desk--kind) 'manager) (null card))) (agent-desk--talk-text width))
     ((null card)
      (let ((quit (alist-get (intern (car (split-string (or agent-desk--selected "?") " "))) agent-desk--quits)))
        (agent-desk--face (cond ((and agent-desk--selected (equal agent-desk--selected agent-desk--awaiting)) "\n 起動したセッションを読んでいます…")
                                ((and quit (string-empty-p (or (alist-get 'error quit) ""))) "\n このセッションは終えました。")
                                (agent-desk--selected "\n このセッションはもうありません。左から選んでください。")
                                (t "\n 動いているエージェントはありません。"))
                          'agent-desk-dim)))
     ((eq tab 'history) (concat (agent-desk--panel card width) (agent-desk--history-text width)))
     (t (concat (if (equal (car agent-desk--screen) (agent-desk--key card)) (agent-desk--screen-text (cdr agent-desk--screen))
                  (agent-desk--face " 画面を読んでいます…" 'agent-desk-dim))
                "\n" (string-trim-right (agent-desk--panel card width) "\n"))))))

(defun agent-desk--header (tab &optional extra)
  "右の窓の上の帯。TAB は出しているもの、EXTRA は名前の後ろに足す文。"
  (if (bound-and-true-p agent-desk-keys-mode) (agent-desk--keys-header)
    (agent-desk--plain-header tab extra)))

(defun agent-desk--keys-header ()
  "直接操作の間の、右の窓の上の帯。"
  (concat (agent-desk--face " 直接操作中 " 'agent-desk-ask-key)
          (agent-desk--face (format " → %s  " (if (eq (agent-desk--kind) 'manager) "会話の相手" (alist-get 'session (agent-desk--current)))) 'agent-desk-bright)
          (agent-desk--key-label "C-g" "戻る") (agent-desk--key-label "C-o" "日本語を書いて届ける")
          (agent-desk--face "文字・↑↓←→・RET・TAB・S-TAB・DEL・ESC が届く。数字は押した瞬間に決まる" 'agent-desk-dim)))

(defun agent-desk--plain-header (tab &optional extra)
  "直接操作でないときの帯。TAB と EXTRA は `agent-desk--header' と同じ。"
  (let* ((kind (agent-desk--kind)) (card (agent-desk--current)) (info (and card (assq (agent-desk--state card) agent-desk--states)))
         (plain (lambda (badge name) (concat (agent-desk--face (format " %s " badge) 'agent-desk-key) " " (agent-desk--face name 'agent-desk-bright)))))
    (concat
     (pcase kind
       ('status (funcall plain "OVERVIEW" (if (agent-desk--part) (file-name-nondirectory (agent-desk--part)) "全体像")))
       ('claude (funcall plain "CLAUDE" (or (cdr (assoc (agent-desk--part) agent-desk--claude-parts)) "Claude")))
       ((guard card)
        (concat (agent-desk--face (format " %s " (nth 2 info)) (nth 3 info) '(:inverse-video t :weight bold)) " "
                (agent-desk--face (if (eq kind 'manager) "いま動いているもの" (alist-get 'session card)) 'agent-desk-bright)
                (agent-desk--face (format "  %s %s" (if (and (eq kind 'manager) (eq (car info) 'working)) "答えています" (nth 1 info))
                                          (concat (agent-desk--elapsed (alist-get 'since card)) (agent-desk--still card)))
                                  (nth 3 info))))
       ('manager (funcall plain "TALK" "いま動いているもの"))
       (_ (agent-desk--face " ---- " 'agent-desk-dim)))
     (if extra (agent-desk--face (concat "  " extra) 'agent-desk-cyan) "")
     (agent-desk--right
      (mapconcat (pcase-lambda (`(,name ,key ,label ,command))
                   (propertize (if (eq name tab) (agent-desk--face (format " %s " label) 'agent-desk-key)
                                 (agent-desk--face (format " %s:%s " key label) 'agent-desk-dim))
                               'mouse-face 'agent-desk-selected
                               'keymap (let ((map (make-sparse-keymap))) (define-key map [header-line mouse-1] command) map)))
                 (pcase kind
                   ('session '((screen "g" "SCREEN" agent-desk-screen) (history "a" "HISTORY" agent-desk-history) (diff "d" "DIFF" agent-desk-diff)))
                   ('manager '((talk "a" "TALK" agent-desk-history) (screen "S" "SCREEN" agent-desk-screen)))))))))

(defun agent-desk--to-end (window)
  "WINDOW の末尾を下端に合わせる。"
  (with-selected-window window
    (goto-char (point-max))
    (recenter -1)))

(defun agent-desk--paint-view ()
  "右の表示を描く。末尾を見ていれば末尾を追い、そうでなければ見ている行を保つ。"
  (when-let* ((buffer (get-buffer agent-desk--view-name)))
    (with-current-buffer buffer
      (setq header-line-format (string-replace "%" "%%" (agent-desk--header (agent-desk--tab-now))))
      (unless (and mark-active (eq buffer (window-buffer (selected-window)))) ; 写し取っている途中は動かさない
        (let* ((jump agent-desk--jump) (follow (memq (agent-desk--tab-now) '(screen talk)))
               (windows (mapcar (lambda (window)
                                  (list window
                                        (and follow (>= (window-end window t) (point-max)))
                                        (line-number-at-pos (window-start window))
                                        (line-number-at-pos (window-point window))))
                                (get-buffer-window-list buffer nil t)))
               (at (lambda (line) (save-excursion (goto-char (point-min)) (forward-line (1- line)) (point)))))
          (when (or (agent-desk--replace (agent-desk--view-text (agent-desk--width buffer 100))) jump)
            (setq agent-desk--jump nil)
            (pcase-dolist (`(,window ,end ,start ,point) windows)
              (cond ((and follow (or jump end)) (agent-desk--to-end window))
                    (jump (set-window-point window (point-min)) (set-window-start window (point-min)))
                    (t (set-window-point window (funcall at point))
                       (set-window-start window (funcall at start) t))))))))))

(defun agent-desk--folder (&optional card)
  "CARD（省けば選んでいるもの）の作業フォルダ。\\[find-file] などがそこから始まるようにする。
全体像の枝ならその場所。どれでもないか、もう無いフォルダならホーム。"
  (let ((folder (or (alist-get 'cwd (or card (agent-desk--current)))
                    (and (eq (agent-desk--kind) 'status) (agent-desk--part)))))
    (if (and (stringp folder) (string-match-p "\\`[~/]" folder) (file-accessible-directory-p folder))
        (file-name-as-directory (expand-file-name folder))
      (expand-file-name "~/"))))

(defun agent-desk--settle ()
  "一覧と右の画面の `default-directory' を、選んでいるものの作業フォルダにする。"
  (let ((folder (agent-desk--folder)))
    (dolist (name (list agent-desk--tree-name agent-desk--view-name))
      (when-let* ((buffer (get-buffer name))) (with-current-buffer buffer (setq default-directory folder))))))

(defun agent-desk--paint ()
  "両方描く。"
  (agent-desk--settle)
  (agent-desk--paint-tree)
  (agent-desk--paint-view))

;;; 取り直し

(defun agent-desk--visible-p ()
  "agent-desk のどれかの窓が見えているか。"
  (or (get-buffer-window agent-desk--tree-name 'visible) (get-buffer-window agent-desk--view-name 'visible)))

(defun agent-desk--fetch (kind path every done)
  "KIND の中身を PATH から取り、DONE に渡す。前に取ってから EVERY 秒たっていなければ何もしない。"
  (let ((last (alist-get kind agent-desk--fetched)))
    (unless (or (eq last 'busy) (and last (< (- (float-time) last) every)))
      (setf (alist-get kind agent-desk--fetched) 'busy)
      (let ((start (float-time)))
        (agent-desk--api path nil
                         (lambda (data)
                           (setf (alist-get kind agent-desk--fetched) start)
                           (setq agent-desk--faults (assq-delete-all kind agent-desk--faults))
                           (funcall done data)
                           (agent-desk--paint))
                         (lambda (reason)
                           (setf (alist-get kind agent-desk--fetched) start)
                           (setf (alist-get kind agent-desk--faults) reason)
                           (agent-desk--paint)))))))

(defun agent-desk--again (kind)
  "KIND を、次に描くときを待たずに取り直せるようにする。"
  (unless (eq (alist-get kind agent-desk--fetched) 'busy) (setf (alist-get kind agent-desk--fetched) nil)))

(defun agent-desk--load-manager ()
  "会話を取り直す。"
  (agent-desk--fetch 'manager "/api/manager" 0
                     (lambda (data)
                       (setq agent-desk--manager data)
                       (when-let* (((eq (agent-desk--kind) 'manager)) (card (agent-desk--manager-card)))
                         (when (or (eq agent-desk--manager-tab 'screen) (agent-desk--waiting-p card)) (agent-desk--load-screen))))))

(defun agent-desk--load-status ()
  "状況を取り直す（10秒ごと。ブラウザと同じ）。"
  (agent-desk--fetch 'status "/api/status" 10 (lambda (data) (setq agent-desk--status data))))

(defun agent-desk--load-claude ()
  "Claude の様子を取り直す（1分ごと。ブラウザと同じ）。"
  (agent-desk--fetch 'claude "/api/claude" 60 (lambda (data) (setq agent-desk--claude data))))

(defun agent-desk--load-screen ()
  "選んでいるカードの画面を取り直す。"
  (when-let* ((card (agent-desk--current)) (key (agent-desk--key card))
              ((not (equal agent-desk--screening key))))
    (setq agent-desk--screening key)
    (let ((end (lambda () (when (equal agent-desk--screening key) (setq agent-desk--screening nil)))))
      (agent-desk--api
       (format "/api/screen?%s&n=%d" (agent-desk--query card) agent-desk-screen-lines) nil
       (lambda (data)
         (funcall end)
         (when (equal key (agent-desk--current-key))
           (unless (equal key (car agent-desk--screen)) (when (eq (agent-desk--tab-now) 'screen) (setq agent-desk--jump t)))
           (setq agent-desk--screen (cons key (alist-get 'screen data))
                 agent-desk--options (cons key (alist-get 'options data)))
           (agent-desk--paint-view)
           (agent-desk--keys-watch (alist-get 'state data))))
       (lambda (_reason) (funcall end))))))

(defun agent-desk--load-history ()
  "選んでいるカードの履歴を取り直す。"
  (when-let* (((eq (agent-desk--kind) 'session)) (card (agent-desk--current)) (key (agent-desk--key card)))
    (agent-desk--api (concat "/api/history?" (agent-desk--query card)) nil
                     (lambda (data)
                       (when (equal key agent-desk--selected)
                         (setq agent-desk--history (cons key data))
                         (agent-desk--paint-view))))))

(defun agent-desk--load-body ()
  "右の表示の中身を取り直す。"
  (when (agent-desk--pending-p-now) (agent-desk--see) (agent-desk--paint-tree))
  (pcase (agent-desk--kind)
    ('session (agent-desk--load-screen) (when (eq agent-desk--tab 'history) (agent-desk--load-history)))
    ('manager (agent-desk--load-manager) (when (eq agent-desk--manager-tab 'screen) (agent-desk--load-screen)))
    ('status (agent-desk--load-status))
    ('claude (agent-desk--load-claude))))

(defun agent-desk--refresh (&optional start)
  "一覧を取り直す。つながらず、START が non-nil ならサーバーを起動する。"
  (unless agent-desk--refreshing
    (setq agent-desk--refreshing t)
    (agent-desk--api
     "/api/sessions" nil
     (lambda (data)
       (setq agent-desk--refreshing nil agent-desk--starting nil)
       (let* ((before (agent-desk--current)) (old agent-desk--cards) after)
         (setq agent-desk--offset (- (float-time) (or (alist-get 'now data) (float-time)))
               agent-desk--quits (alist-get 'quits data)
               agent-desk--cards (agent-desk--sort (alist-get 'cards data)))
         (unless agent-desk--selected
           (setq agent-desk--selected (if agent-desk--cards (agent-desk--key (car agent-desk--cards)) "manager")))
         (when (agent-desk--find agent-desk--awaiting) (setq agent-desk--awaiting nil))
         (setq after (agent-desk--current))
         (agent-desk--tell-changes old agent-desk--cards)
         (agent-desk--leave-answered)
         (agent-desk--see)
         (agent-desk--paint)
         (when (eq (agent-desk--kind) 'session) (agent-desk--load-screen))
         (when (and after (eq (agent-desk--tab-now) 'history)
                    (not (and before (equal (agent-desk--state before) (agent-desk--state after)))))
           (agent-desk--load-history))
         (agent-desk--load-manager)
         (agent-desk--load-status)
         (agent-desk--load-claude)))
     (lambda (reason)
       (setq agent-desk--refreshing nil agent-desk--problem reason)
       (when (and start (eq agent-desk--link 'down)) (agent-desk--start-server))
       (agent-desk--paint)))))

(defun agent-desk--start-server ()
  "サーバーを起動し、つなぎ直す。Emacs を終えてもサーバーは残る（使わなければ自分で止まる）。"
  (unless agent-desk--starting
    (if (not (file-executable-p agent-desk-command))
        (setq agent-desk--problem (format "%s がありません（`agent-desk-command'）" agent-desk-command))
      (setq agent-desk--starting t agent-desk--token nil)
      (let ((process-environment (cons (format "AGENT_DESK_PORT=%d" agent-desk-port) process-environment))
            (output (generate-new-buffer " *agent-desk-start*" t)))
        (make-process
         :name "agent-desk-start" :buffer output :command (list agent-desk-command "start") :connection-type 'pipe :noquery t
         :sentinel (lambda (process _event)
                     (unless (process-live-p process)
                       (let ((said (with-current-buffer output (string-trim (buffer-string)))))
                         (kill-buffer output)
                         (setq agent-desk--starting nil)
                         (if (zerop (process-exit-status process)) (agent-desk--refresh)
                           (setq agent-desk--problem said)
                           (agent-desk--paint))))))))))

(defun agent-desk--tick ()
  "見えている間だけ取り直す（見えていなければ、サーバーが自分で止まれるように黙る）。
知らせを入れてあれば、見えていない間も10秒ごとに取り直す。"
  (cond ((not (or (get-buffer agent-desk--tree-name) (get-buffer agent-desk--view-name))) (agent-desk--stop-timers))
        (agent-desk--starting nil)
        ((agent-desk--visible-p) (setq agent-desk--ticks 0) (agent-desk--refresh))
        ((and (agent-desk--saved 'notify) (>= (* agent-desk-interval (cl-incf agent-desk--ticks)) 10))
         (setq agent-desk--ticks 0)
         (agent-desk--refresh))))

(defun agent-desk--soon ()
  "打ち込んだ結果が出たころに取り直す。"
  (run-at-time 0.4 nil #'agent-desk--tick))

(defun agent-desk--stop-timers ()
  "繰り返しを止める。"
  (dolist (timer (list agent-desk--timer agent-desk--spin-timer agent-desk--fetch-timer))
    (when timer (cancel-timer timer)))
  (setq agent-desk--timer nil agent-desk--spin-timer nil agent-desk--fetch-timer nil))

(defun agent-desk--start-timers ()
  "繰り返しを始める。"
  (agent-desk--stop-timers)
  (setq agent-desk--timer (run-with-timer agent-desk-interval agent-desk-interval #'agent-desk--tick)
        agent-desk--spin-timer (run-with-timer 0.2 0.2 #'agent-desk--animate)))

;;; 知らせ（見ていないときに、質問・許可待ち・終わったを知らせる）

(defcustom agent-desk-notify-function #'agent-desk-notify-default
  "知らせる関数。題名と本文を受け取る。"
  :type 'function)

(defun agent-desk-notify-default (title body)
  "TITLE と BODY を、OS の通知で知らせる。できなければエコーエリアに出す。"
  (cond ((and (eq system-type 'darwin) (executable-find "osascript"))
         ;; 題名と本文は引数で渡す（文に " が入っても AppleScript として読まれない）
         (let ((default-directory temporary-file-directory))
           (make-process :name "agent-desk-notify" :noquery t :connection-type 'pipe
                         :command (list "osascript" "-e" "on run argv" "-e" "display notification (item 2 of argv) with title (item 1 of argv)"
                                        "-e" "end run" "--" title body))))
        ((and (featurep 'dbusbind) (require 'notifications nil t) (fboundp 'notifications-notify))
         (notifications-notify :title title :body body))
        (t (message "%s  %s" title body))))

(defun agent-desk--watching-p ()
  "本人が agent-desk を見ているか（窓の出ているフレームに、入力の焦点があるか）。"
  (seq-some (lambda (name)
              (seq-some (lambda (window) (and (eq t (frame-visible-p (window-frame window))) (eq t (frame-focus-state (window-frame window)))))
                        (get-buffer-window-list name nil 'visible)))
            (list agent-desk--tree-name agent-desk--view-name)))

(defun agent-desk--tell-changes (before after)
  "カードの並びが BEFORE から AFTER になり、質問・許可待ち・終わったに変わったものを知らせる。"
  (when (and (agent-desk--saved 'notify) (not (agent-desk--watching-p)))
    (dolist (card after)
      (when-let* ((old (seq-find (lambda (c) (equal (agent-desk--key c) (agent-desk--key card))) before))
                  ((not (equal (alist-get 'state old) (alist-get 'state card))))
                  ((memq (agent-desk--state card) '(asking permission done))))
        (funcall agent-desk-notify-function
                 (format "%s：%s" (alist-get 'session card) (nth 1 (assq (agent-desk--state card) agent-desk--states)))
                 (agent-desk--or (alist-get 'title card) (or (alist-get 'summary card) "")))))))

(defun agent-desk-toggle-notify ()
  "知らせを入り切りする。入れておくと、窓が見えていない間もサーバーに問い合わせ続ける。"
  (interactive)
  (agent-desk--save 'notify (not (agent-desk--saved 'notify)))
  (agent-desk--paint)
  (message (if (agent-desk--saved 'notify) "知らせる：見ていないときに、質問・許可待ち・終わったを通知します" "知らせない")))

;;; 窓

(defun agent-desk--main-window ()
  "右の表示（か、その場所に出している変更）の窓。"
  (or (get-buffer-window agent-desk--view-name 'visible)
      (seq-some (lambda (frame)
                  (seq-find (lambda (window) (eq (buffer-local-value 'major-mode (window-buffer window)) 'agent-desk-diff-mode))
                            (window-list frame 'never)))
                (visible-frame-list))))

(defun agent-desk--show-view ()
  "右の窓に、いつもの表示を出す。"
  (when-let* ((window (agent-desk--main-window)))
    (unless (eq (window-buffer window) (get-buffer agent-desk--view-name))
      (set-window-buffer window (agent-desk--view-buffer))
      (setq agent-desk--jump t))
    window))

(defun agent-desk--select (key &optional force)
  "KEY を選ぶ。もう選んでいても、FORCE なら右に出し直す。"
  (when (or force (not (equal key agent-desk--selected)))
    (agent-desk--keys-stop) ; 届け先が変わったまま続けない
    (setq agent-desk--selected key agent-desk--jump t agent-desk--answered nil)
    (agent-desk--show-view)
    (agent-desk--follow-reply)
    (agent-desk--paint)
    ;; 続けて動かしている間は取りに行かない
    (when agent-desk--fetch-timer (cancel-timer agent-desk--fetch-timer))
    (setq agent-desk--fetch-timer (run-at-time 0.12 nil #'agent-desk--load-body))))

(defun agent-desk--follow-point ()
  "ツリーのカーソルがあるものを選ぶ。画面を送っただけなら選ばない。"
  (unless (and (symbolp this-command) (string-match-p "scroll\\|wheel" (symbol-name this-command)))
    (when-let* ((key (get-text-property (point) 'agent-desk-key))) (agent-desk--select key))))

;;; 操作

(defun agent-desk-next (&optional n)
  "ツリーで N 個下のものを選ぶ。"
  (interactive "p")
  (let* ((keys (agent-desk--tree-keys)) (at (seq-position keys agent-desk--selected)))
    (agent-desk--select (nth (if at (max 0 (min (1- (length keys)) (+ at (or n 1)))) 0) keys))))

(defun agent-desk-previous (&optional n)
  "ツリーで N 個上のものを選ぶ。"
  (interactive "p")
  (agent-desk-next (- (or n 1))))

(defcustom agent-desk-advance t
  "non-nil なら、送る・答える・終えるのあと、次の手番のエージェントへ進む。"
  :type 'boolean)

(defun agent-desk--pending-p-now ()
  "選んでいるものが手番か。"
  (when-let* ((card (and (eq (agent-desk--kind) 'session) (agent-desk--current)))) (agent-desk--pending-p card)))

(defun agent-desk--next-pending ()
  "選んでいるものの次にある、手番のエージェントの KEY。無ければ nil。"
  (let* ((keys (mapcar #'agent-desk--key agent-desk--cards)) (at (seq-position keys agent-desk--selected))
         (order (if at (append (nthcdr (1+ at) keys) (seq-take keys at)) keys)))
    (seq-find (lambda (key) (agent-desk--pending-p (agent-desk--find key))) order)))

(defun agent-desk-next-waiting ()
  "次の手番へ：質問・許可を待っているもの、終わったのにまだ見ていないものを順に選ぶ。"
  (interactive)
  (if-let* ((key (agent-desk--next-pending))) (agent-desk--select key)
    (message (if (agent-desk--pending-p-now) "手番は、いま見ているもので最後です" "手番のものはありません"))))

(defun agent-desk--advance (key said)
  "KEY を片づけたので、次の手番へ進む。SAID に、あといくつかを添えて知らせる。
そのあいだに本人が別のものを選んでいたら動かさない。"
  (let ((next (and agent-desk-advance (equal key agent-desk--selected) (not (equal key "manager")) (agent-desk--next-pending))))
    (when next
      (agent-desk--select next)
      (setq agent-desk--answered (float-time))) ; 続けて押した番号が、次の質問の答えにならないように
    (message "%s%s" said (cond (next (format "  → 次は %s（あと %d）" (agent-desk--name (agent-desk--current)) (seq-count #'agent-desk--pending-p agent-desk--cards)))
                               ((and agent-desk-advance (seq-every-p (lambda (c) (or (equal key (agent-desk--key c)) (not (agent-desk--pending-p c)))) agent-desk--cards))
                                "  手番はこれで全部です")
                               (t "")))))

(defun agent-desk--leave-answered ()
  "番号か直接操作で答えた質問が片づいていれば、次の手番へ進む。続けて別の質問が出ていれば、そのまま待つ。
本人がよそへ移ったか、書き始めていたら動かさない。"
  (pcase-let ((`(,key . ,at) agent-desk--leaving))
    (when key
      (let ((card (agent-desk--find key)))
        (cond ((or (not (equal key agent-desk--selected)) (> (- (float-time) at) 8)
                   (eq (buffer-local-value 'major-mode (window-buffer (selected-window))) 'agent-desk-reply-mode))
               (setq agent-desk--leaving nil))
              ((agent-desk--keys-on-p)) ; 直接操作が終わるまで待つ
              ((not (and card (agent-desk--waiting-p card)))
               (setq agent-desk--leaving nil)
               (agent-desk--advance key "答えました")))))))

(defun agent-desk--place-p ()
  "agent-desk の窓（返事などの窓も）にいるか。"
  (derived-mode-p 'agent-desk-tree-mode 'agent-desk-view-mode 'agent-desk-reply-mode 'agent-desk-text-mode 'agent-desk-diff-mode))

;;;###autoload
(defun agent-desk-next-agent (&optional back)
  "どこからでも、次のエージェントへ。agent-desk の外で呼ぶと、最後に選んでいたものを出す。
中で呼ぶと、名前の順に次へ移る（ツリーの並びは状態で変わるので、名前の順に一巡する）。BACK なら前へ。
書く欄で呼べば、欄も次のエージェントのものになる（書きかけは残る）。"
  (interactive)
  (if (not (agent-desk--place-p)) (agent-desk)
    (let* ((keys (sort (mapcar #'agent-desk--key agent-desk--cards) #'string<)) (now (or agent-desk--selected ""))
           (next (if back (or (car (last (seq-filter (lambda (key) (string< key now)) keys))) (car (last keys)))
                   (or (seq-find (lambda (key) (string< now key)) keys) (car keys)))))
      (unless keys (user-error "動いているエージェントはありません"))
      (agent-desk--select (if (eq (agent-desk--kind) 'session) next (car keys)))
      (message "[%d/%d] %s" (1+ (seq-position keys agent-desk--selected)) (length keys) (agent-desk--name (agent-desk--current))))))

(defun agent-desk-previous-agent ()
  "前のエージェントへ。"
  (interactive)
  (agent-desk-next-agent t))

(defun agent-desk-talk ()
  "会話（いま動いているもの）を選ぶ。"
  (interactive)
  (setq agent-desk--manager-tab 'talk)
  (agent-desk--select "manager" t))

(defun agent-desk-overview ()
  "全体像を選ぶ。"
  (interactive)
  (agent-desk--select "status" t))

(defun agent-desk-claude ()
  "Claude の使用量と設定を選ぶ。"
  (interactive)
  (agent-desk--select "claude" t))

(defun agent-desk--section (key)
  "KEY が入っている節。"
  (pcase (agent-desk--kind key) ('status "status") ('claude "claude") (_ "manager")))

(defun agent-desk-fold (&optional section)
  "SECTION（省けば選んでいるものの節）を畳むか開く。"
  (interactive)
  (let* ((section (or section (agent-desk--section agent-desk--selected))) (folded (agent-desk--saved 'folded)))
    (agent-desk--save 'folded (if (member section folded) (remove section folded) (cons section folded)))
    (if (and (member section (agent-desk--saved 'folded)) (equal section (agent-desk--section agent-desk--selected)))
        (agent-desk--select section t)
      (agent-desk--paint))))

(defun agent-desk--set-tab (tab)
  "右に TAB を出す。"
  (pcase (agent-desk--kind)
    ('session (setq agent-desk--tab tab))
    ('manager (setq agent-desk--manager-tab (if (eq tab 'history) 'talk tab)))
    (_ (user-error "左でエージェントを選んでください")))
  (setq agent-desk--jump t)
  (unless (eq (agent-desk--tab-now) 'screen) (agent-desk--keys-stop))
  (agent-desk--show-view)
  (agent-desk--paint-view)
  (agent-desk--load-body))

(defun agent-desk-screen ()
  "今の画面を出す。"
  (interactive)
  (agent-desk--set-tab 'screen))

(defun agent-desk-history ()
  "履歴を出す。会話を選んでいれば、話した中身を出す。"
  (interactive)
  (agent-desk--set-tab 'history))

(defun agent-desk-visit ()
  "右の窓へ移る。右にいれば、左の一覧へ戻る。"
  (interactive)
  (when-let* ((window (if (derived-mode-p 'agent-desk-tree-mode) (agent-desk--main-window) (get-buffer-window agent-desk--tree-name)))) (select-window window)))

(defun agent-desk-open ()
  "選んでいるものを開く：エージェントなら、画面の下に書く欄を出して移る。
番号で答えられる質問・許可を待っていれば、右の選択肢へ移る。全体像と Claude なら右の窓へ移る。"
  (interactive)
  (let ((card (and (memq (agent-desk--kind) '(session manager)) (agent-desk--current))) (window (agent-desk--main-window)))
    (cond ((and card (agent-desk--choices card) window)
           (select-window window)
           (when-let* ((at (text-property-not-all (point-min) (point-max) 'agent-desk-answer nil))) (goto-char at)))
          (card (agent-desk-reply))
          (window (select-window window)))))

(defun agent-desk-log (&optional previous)
  "選んでいるセッションの出力ログ（zellij-send の hook が書く claude-log.md）を、右の下に開く。
PREVIOUS（\\[universal-argument]）なら、いっぱいになって退避した1つ前のログ。"
  (interactive "P")
  (let* ((card (agent-desk--current-or-error)) (name (if previous "claude-log.1.md" "claude-log.md"))
         (file (seq-find #'file-exists-p (mapcar (lambda (key) (expand-file-name (concat ".zellij-send/" name) (or (alist-get key card) "/"))) '(cwd work)))))
    (unless file (user-error "%s がまだありません：%s" name (alist-get 'place card)))
    (when-let* ((window (agent-desk--main-window))) (select-window window))
    (let ((new (not (find-buffer-visiting file))) (buffer (find-file-noselect file)))
      (pop-to-buffer buffer '((display-buffer-below-selected) (window-height . 0.6)))
      (goto-char (point-max))
      (when new (view-mode 1))
      (message "q で閉じる"))))

(defun agent-desk-compact ()
  "選んでいるセッションの会話を要約して、文脈を空ける（/compact）。"
  (interactive)
  (let ((card (agent-desk--current-or-error)))
    (when (y-or-n-p (format "%s の会話を要約して文脈を空けますか？（/compact） " (agent-desk--name card)))
      (agent-desk--run-command card "compact"))))

(defun agent-desk-refresh ()
  "取り直す。会話の履歴を見ていれば、いまの画面に戻す。サーバーが止まっていれば起動する。"
  (interactive)
  (when (and (eq (agent-desk--kind) 'session) (not (eq (agent-desk--tab-now) 'screen))) (agent-desk-screen))
  (agent-desk--again 'status)
  (agent-desk--again 'claude)
  (agent-desk--refresh t)
  (when (eq (agent-desk--tab-now) 'history) (agent-desk--load-history)))

(defun agent-desk-answer (n)
  "待っている質問か許可に、番号 N（文字列）で答える。"
  (interactive (list (char-to-string (event-basic-type last-command-event))))
  (let ((card (agent-desk--current-or-error)))
    (cond ((not (agent-desk--waiting-p card)) (user-error "質問も許可も待っていません（直接操作するなら k）"))
          ((agent-desk--direct-p card)
           (agent-desk-keys)
           (message "番号1つでは答えられない画面なので、直接操作にしました（%s はまだ届けていません。C-g で戻る）" n))
          ((not (assoc n (agent-desk--choices card))) (user-error "%s 番の選択肢は読み取れていません（直接操作するなら k）" n))
          ;; 続けて押した2つめが、次の画面の答えにならないように
          ((and agent-desk--answered (< (- (float-time) agent-desk--answered) 1.5)) (user-error "いま答えたところです"))
          (t (setq agent-desk--answered (float-time))
             (agent-desk--api "/api/key" (cons (cons 'key n) (agent-desk--target card))
                              (lambda (_)
                                (setq agent-desk--leaving (cons (agent-desk--key card) (float-time)))
                                (message "[%s] %s と答えました" (agent-desk--name card) n)
                                (agent-desk--soon)))))))

(defun agent-desk-interrupt ()
  "選んでいるエージェントに Esc を送る（中断）。"
  (interactive)
  (let ((card (agent-desk--current-or-error)))
    (agent-desk--api "/api/key" (cons '(key . "esc") (agent-desk--target card))
                     (lambda (_) (message "[%s] Esc を送りました" (agent-desk--name card)) (agent-desk--soon)))))

(defun agent-desk--act-here (&optional strict)
  "カーソルのところの札を押す。STRICT でなければ、同じ行の最初の札でもよい。押したら non-nil。"
  (let ((act (or (get-text-property (point) 'agent-desk-act)
                 (unless (or strict (get-text-property (point) 'agent-desk-turn))
                   (when-let* ((at (text-property-not-all (line-beginning-position) (line-end-position) 'agent-desk-act nil)))
                     (get-text-property at 'agent-desk-act))))))
    (when act
      (if (and (commandp (car act)) (null (cdr act))) (call-interactively (car act)) (apply act))
      t)))

(defun agent-desk-act-at-point (&optional strict)
  "カーソルのところの札・選択肢・返事を開く。STRICT でなければ、同じ行の最初の札でもよい。"
  (interactive)
  (let ((answer (get-text-property (point) 'agent-desk-answer)) (turn (get-text-property (point) 'agent-desk-turn)))
    (cond ((agent-desk--act-here strict))
          (answer (agent-desk-answer answer))
          (turn (setq agent-desk--opened (if (member turn agent-desk--opened) (remove turn agent-desk--opened)
                                           (cons turn agent-desk--opened)))
                (agent-desk--paint-view))
          ((and (not strict) (memq (agent-desk--kind) '(session manager))) (agent-desk-reply)))))

;; EVENT で押したところだけを見る（同じ行の別の札は押さない）
(defun agent-desk-mouse-act (event)
  "EVENT で押したところを開く。"
  (interactive "e")
  (mouse-set-point event)
  (agent-desk-act-at-point t))

(defun agent-desk-mouse-tree (event)
  "ツリーの EVENT で押したところの札を押すか、そこを選ぶ。"
  (interactive "e")
  (mouse-set-point event)
  (or (agent-desk--act-here t) (agent-desk--follow-point)))

(defun agent-desk-next-button (&optional back)
  "次の札か選択肢へ移る。BACK なら前へ。"
  (interactive)
  (let* ((spots (save-excursion
                  (goto-char (point-min))
                  (let (found)
                    (while (< (point) (point-max))
                      (when (and (or (get-text-property (point) 'agent-desk-act) (get-text-property (point) 'agent-desk-answer))
                                 (not (and (> (point) (point-min))
                                           (equal (get-text-property (point) 'agent-desk-act) (get-text-property (1- (point)) 'agent-desk-act))
                                           (equal (get-text-property (point) 'agent-desk-answer) (get-text-property (1- (point)) 'agent-desk-answer)))))
                        (push (point) found))
                      (goto-char (min (next-single-property-change (point) 'agent-desk-act nil (point-max))
                                      (next-single-property-change (point) 'agent-desk-answer nil (point-max)))))
                    (nreverse found))))
         (here (point)))
    (if (null spots) (message "押せるところはありません")
      (goto-char (if back (or (car (last (seq-filter (lambda (p) (< p here)) spots))) (car (last spots)))
                   (or (seq-find (lambda (p) (> p here)) spots) (car spots)))))))

(defun agent-desk-previous-button ()
  "前の札か選択肢へ移る。"
  (interactive)
  (agent-desk-next-button t))

(defun agent-desk--open-worklog (name)
  "作業ログ NAME を開く。"
  (let ((card (agent-desk--current-or-error)))
    (agent-desk--api
     (format "/api/worklog?%s&name=%s" (agent-desk--query card) (url-hexify-string name)) nil
     (lambda (data)
       (agent-desk--show-text "*desk:worklog*" (format " WORKLOG  %s  %s   q で閉じる" (alist-get 'session card) name)
                              (agent-desk--rich (or (alist-get 'text data) "")))))))

(defun agent-desk--show-text (name header text)
  "NAME のバッファに TEXT を入れ、右の窓の下に出す。HEADER は上の帯。"
  (let ((buffer (get-buffer-create name)))
    (with-current-buffer buffer
      (agent-desk-text-mode)
      (setq default-directory (agent-desk--folder)
            header-line-format (string-replace "%" "%%" header))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text))
      (goto-char (point-min)))
    (when-let* ((window (agent-desk--main-window))) (select-window window))
    (pop-to-buffer buffer '((display-buffer-below-selected) (window-height . 0.6)))))

(defun agent-desk-zellij-send ()
  "選んでいるセッションの、zellij-send の黒板を開く。"
  (interactive)
  (let ((session (alist-get 'session (agent-desk--current-or-error))))
    (unless (or (fboundp 'zellij-send-attach-session) (require 'zellij-send nil t))
      (user-error "zellij-send がありません"))
    (when-let* ((frame (seq-find (lambda (f) (and (not (frame-parameter f 'agent-desk)) (not (frame-parameter f 'parent-frame))))
                                 (visible-frame-list))))
      (select-frame-set-input-focus frame))
    (pop-to-buffer (zellij-send-attach-session session))))

(defun agent-desk-browse ()
  "同じものをブラウザの画面で開く。"
  (interactive)
  (browse-url (format "http://localhost:%d/%s" agent-desk-port
                      (if agent-desk--selected (concat "#" (url-hexify-string agent-desk--selected)) ""))))

(defun agent-desk-toggle-wrap ()
  "右の表示の折り返しを切り替える（表を見るとき）。"
  (interactive)
  (with-current-buffer (agent-desk--view-buffer)
    (setq truncate-lines (not truncate-lines))
    (message (if truncate-lines "折り返さない" "折り返す"))))

(defun agent-desk-quit ()
  "agent-desk を閉じる。書きかけの返事は残す。"
  (interactive)
  (agent-desk--stop-timers)
  (let ((frame (seq-find (lambda (f) (frame-parameter f 'agent-desk)) (frame-list))) (windows agent-desk--windows))
    (setq agent-desk--windows nil)
    (cond ((and frame (cdr (frame-list))) (delete-frame frame))
          (windows (set-window-configuration windows))))
  (dolist (buffer (buffer-list))
    (when (or (memq (buffer-local-value 'major-mode buffer)
                    '(agent-desk-tree-mode agent-desk-view-mode agent-desk-diff-mode agent-desk-text-mode))
              (and (memq (buffer-local-value 'major-mode buffer) '(agent-desk-reply-mode agent-desk-new-mode))
                   (with-current-buffer buffer (string-blank-p (agent-desk--written)))))
      (kill-buffer buffer))))

(defconst agent-desk--help
  '(("片づける" ("N" "次の手番へ（質問・許可待ち、まだ見ていない「終わった」）") ("RET" "開く：画面の下に書く欄を出す（右では、札を押す・返事を開く）") ("e" "答える・書く") ("1-9" "質問・許可の選択肢に答える")
     ("k" "直接操作：打った字とキーを全部そのまま届ける（C-g で戻る。C-o で日本語）") ("/" "スラッシュコマンドを選ぶ") ("i" "中断（Esc）") ("c" "会話を要約して文脈を空ける（/compact）") ("Q" "終える（作業ログを書かせるか選ぶ）"))
    ("書く欄" ("C-c C-c" "送る（Shift+Enter でも）。次の手番へ進む") ("C-c C-a" "メニュー（zellij-send の黒板と同じ文字）") ("C-c C-k" "中断（Esc）") ("C-c C-t" "直接操作") ("C-c C-s" "スラッシュコマンド")
     ("C-c C-n C-c C-p" "次・前のエージェント") ("M-p M-n" "前に送った文をたどる（M-r で選ぶ）") ("C-c C-b" "一覧へ戻る（書きかけは残る）"))
    ("見る" ("n p" "下・上のものを選ぶ（右がすぐ変わる）") ("o" "右の窓へ・左の一覧へ") ("a" "会話の履歴") ("g" "いまの画面に戻す・取り直す・サーバーを起動する") ("l" "出力ログ claude-log.md（C-u で1つ前）") ("= d" "変更") ("w" "折り返しの入り切り")
     ("A" "まとめ役と話す（S でその画面、a で会話に戻る）") ("v" "全体像") ("u" "Claude の使用量と設定") ("TAB" "左：節を畳む・開く／右：次の札へ"))
    ("ほか" ("z" "zellij-send の黒板で開く") ("s" "作業を記録（文を直してから送る）") ("h" "前に送った文から選んで書く") ("C" "新しい作業") ("+" "同じ場所にもう1つ") ("m E" "モデル・考える深さを変える") ("T" "状況を整理させる（AI、1〜2分）")
     ("t" "次のテーマ（C-u t で名前から選ぶ）") ("b" "通知の入り切り") ("B" "ブラウザで開く") ("q" "閉じる"))
    ("変更の中" ("m" "行かファイルにメモ") ("M" "メモを全部消す") ("C-c C-c" "メモを返事にまとめる") ("TAB" "ファイルを畳む・開く") ("RET" "ファイルを開く") ("q" "戻る")))
  "キーの一覧。")

(defun agent-desk-help ()
  "キーの一覧を出す。"
  (interactive)
  (agent-desk--show-text
   "*desk:help*" " KEYS   q で閉じる"
   (mapconcat (pcase-lambda (`(,title . ,keys))
                (concat (agent-desk--rule title 72)
                        (mapconcat (pcase-lambda (`(,key ,text))
                                     (concat " " (agent-desk--face (format " %s " key) 'agent-desk-key) (propertize " " 'display '(space :align-to 14)) text "\n"))
                                   keys)))
              agent-desk--help "\n")))

;;; テーマを変える

(defun agent-desk--color-frame (frame)
  "専用のフレーム FRAME を、今のテーマの色と字にする。"
  (let* ((color #'agent-desk--style) (light (agent-desk--style :light))
         (font (seq-find (lambda (family) (and family (find-font (font-spec :family family) frame)))
                         (append (and agent-desk-theme-fonts (agent-desk--style :fonts)) (list agent-desk-font)))))
    (modify-frame-parameters frame `((background-color . ,(funcall color :bg)) (foreground-color . ,(funcall color :fg))
                                     (cursor-color . ,(funcall color :accent)) (ns-appearance . ,(if light 'light 'dark))))
    (unless (frame-parameter frame 'agent-desk-plain-font) (set-frame-parameter frame 'agent-desk-plain-font (frame-parameter frame 'font)))
    ;; :family と :weight で頼むと、太さが1つしかない字（IBM 3270）が別の字に替えられるので、名前で頼む
    (let ((name (if font (format "%s-%s:weight=regular" font (/ (face-attribute 'default :height frame) 10.0)) (frame-parameter frame 'agent-desk-plain-font)))
          (size (cons (frame-width frame) (frame-height frame))))
      (unless (or (null name) (equal name (frame-parameter frame 'agent-desk-font)))
        (set-face-attribute 'default frame :font name)
        (set-frame-parameter frame 'agent-desk-font name)
        (set-frame-size frame (car size) (cdr size))))
    (dolist (face '(fringe internal-border)) (when (facep face) (set-face-background face (funcall color :bg) frame)))
    (set-face-attribute 'vertical-border frame :foreground (funcall color :rule) :background (funcall color :bg))
    (set-face-attribute 'minibuffer-prompt frame :foreground (funcall color :accent) :background (funcall color :bg))))

(defun agent-desk--apply-theme (name)
  "NAME のテーマにする。知らない名前なら `phosphor'。"
  (setq agent-desk--theme (if (assq name agent-desk-themes) name 'phosphor) agent-desk--line-width nil)
  (pcase-dolist (`(,face ,_ . ,attributes) agent-desk--faces)
    (face-spec-set face (agent-desk--face-spec attributes (alist-get agent-desk--theme agent-desk-themes)) 'face-defface-spec))
  (dolist (frame (frame-list)) (when (frame-parameter frame 'agent-desk) (agent-desk--color-frame frame)))
  (agent-desk--paint))

(defun agent-desk-switch-theme (&optional choose)
  "次のテーマにする。CHOOSE（\\[universal-argument]）なら名前から選ぶ。選んだものは覚えておく。"
  (interactive "P")
  (let* ((names (mapcar #'car agent-desk-themes))
         (name (if choose (agent-desk--choose "テーマ：" (mapcar (lambda (n) (cons (format "%s  %s" n (or (plist-get (alist-get n agent-desk-themes) :label) "")) n)) names))
                 (or (cadr (memq agent-desk--theme names)) (car names)))))
    (agent-desk--save 'theme name)
    (agent-desk--apply-theme name)
    (message "テーマ：%s" (agent-desk--style :label (symbol-name name)))))

;;; 会話・モデル・終える・整理・Claude の設定

(defun agent-desk--choose (prompt options)
  "PROMPT と出し、OPTIONS（(見せる文 . 値) の並び）から並びのまま選ばせ、値を返す。"
  (let ((table (lambda (string predicate action)
                 (if (eq action 'metadata) '(metadata (display-sort-function . identity) (cycle-sort-function . identity))
                   (complete-with-action action options string predicate)))))
    (alist-get (completing-read prompt table nil t) options nil nil #'equal)))

(defun agent-desk--efforts ()
  "選べる考える深さ。"
  (or (alist-get 'efforts (alist-get 'choices agent-desk--claude)) '("low" "medium" "high" "xhigh" "max")))

(defun agent-desk--models ()
  "選べるモデル。"
  (or (alist-get 'models (alist-get 'choices agent-desk--claude)) '("opus" "fable" "sonnet" "haiku")))

(defun agent-desk--choose-pref (part first)
  "PART（`model' か `effort'）を選ばせる。FIRST は空（決めない）を選ぶ文。"
  (agent-desk--choose (if (eq part 'model) "モデル：" "考える深さ：")
                      (cons (cons first "") (mapcar (lambda (x) (cons x x)) (if (eq part 'model) (agent-desk--models) (agent-desk--efforts))))))

(defun agent-desk--keep-pref (key note &optional effort)
  "KEY のモデルか深さを変えた結果 NOTE と、選んだ EFFORT を覚える。"
  (let ((pref (alist-get key agent-desk--prefs nil nil #'equal)))
    (setf (alist-get key agent-desk--prefs nil nil #'equal)
          `((effort . ,(or effort (alist-get 'effort pref))) (note . ,note) (at . ,(float-time)))))
  (agent-desk--paint-view))

(defun agent-desk--set-pref (part)
  "選んでいるものの PART（`model' か `effort'）を変える。"
  (pcase (agent-desk--kind)
    ('claude (agent-desk--choose-claude (symbol-name part) ""))
    ('status (user-error "左でエージェントを選んでください"))
    ('manager
     (let* ((now (alist-get 'prefs agent-desk--manager)) (value (agent-desk--choose-pref part "Claude の設定どおり"))
            (body (mapcar (lambda (k) (cons k (if (eq k part) value (or (alist-get k now) "")))) '(model effort))))
       (agent-desk--keep-pref "manager" "変えています…")
       (agent-desk--api "/api/manager/prefs" body
                        (lambda (data)
                          (when agent-desk--manager (setf (alist-get 'prefs agent-desk--manager) data))
                          (agent-desk--keep-pref "manager" (agent-desk--or (alist-get 'note data) (if (alist-get 'running agent-desk--manager) "変えました"
                                                                                                    "次に「会話を始める」ときから効きます"))))
                        (lambda (reason) (agent-desk--keep-pref "manager" (concat "変えられませんでした：" reason))))))
    (_
     (let* ((card (agent-desk--current-or-error)) (key (agent-desk--key card)))
       (when (agent-desk--busy-p card) (user-error "作業中か返事を待っているので、いまは変えられません"))
       (let ((value (agent-desk--choose-pref part (if (eq part 'effort) "モデルの既定（auto）"
                                                    (format "Claude の設定どおり（%s）" (agent-desk--or (alist-get 'model agent-desk--claude) "既定"))))))
         (agent-desk--keep-pref key "打ち込んでいます…")
         (agent-desk--api "/api/session/prefs" (append `((part . ,(symbol-name part)) (value . ,value)) (agent-desk--target card))
                          (lambda (data)
                            (agent-desk--keep-pref key (alist-get 'note data)
                                                   (and (eq part 'effort) (alist-get 'applied data) (agent-desk--or value "auto")))
                            (agent-desk--soon))
                          (lambda (reason) (agent-desk--keep-pref key (concat "変えられませんでした：" reason)))))))))

(defun agent-desk-set-model ()
  "選んでいるもの（セッション・会話・Claude の既定）のモデルを変える。"
  (interactive)
  (agent-desk--set-pref 'model))

(defun agent-desk-set-effort ()
  "選んでいるもの（セッション・会話・Claude の既定）の考える深さを変える。"
  (interactive)
  (agent-desk--set-pref 'effort))

(defun agent-desk--set-claude (part name value)
  "Claude の設定 PART の NAME を VALUE にする（サーバーが ~/.claude/settings.json に書く）。"
  (agent-desk--api "/api/claude/set" `((part . ,part) (name . ,name) (value . ,value))
                   (lambda (data)
                     (setq agent-desk--claude data)
                     (agent-desk--paint)
                     (message "書きました。新しく起動するセッションから効きます"))))

(defun agent-desk--choose-claude (part name)
  "Claude の設定 PART の NAME を選ばせて書く。"
  (let ((choices (alist-get 'choices agent-desk--claude)))
    (agent-desk--set-claude
     part name
     (pcase part
       ("skill" (agent-desk--choose (concat name "：") (mapcar (lambda (c) (cons (cdr c) (symbol-name (car c)))) (alist-get 'skills choices))))
       (_ (agent-desk--choose-pref (intern part) "既定"))))))

(defun agent-desk--quick (text)
  "会話の相手に、定型の頼みごと TEXT を送る。"
  (let ((card (agent-desk--current-or-error)))
    (when (agent-desk--waiting-p card) (user-error "質問か許可の返事を待っています。先に答えてください"))
    (agent-desk--api "/api/send" (cons (cons 'text text) (agent-desk--target card))
                     (lambda (_) (message "[%s] 送りました" (agent-desk--name card)) (agent-desk--soon)))))

(defun agent-desk-start-talk ()
  "会話の相手（まとめ役の Claude Code）を起動する。"
  (interactive)
  (when agent-desk--booting (user-error "起動しているところです"))
  (setq agent-desk--booting t)
  (agent-desk--paint-view)
  (let ((agent-desk--timeout 120))
    (agent-desk--api "/api/manager/start" '((start . t))
                     (lambda (data)
                       (setq agent-desk--booting nil)
                       (when (equal (alist-get 'state data) "trust")
                         (setq agent-desk--manager-tab 'screen agent-desk--jump t)
                         (message "フォルダの信頼確認が出ています。k を押し、↓ で「Yes」を選んで Enter を押してください"))
                       (agent-desk--soon))
                     (lambda (reason)
                       (setq agent-desk--booting nil)
                       (agent-desk--paint-view)
                       (message "会話を始められませんでした：%s" reason)))))

(defun agent-desk-tidy ()
  "状況を、今の記録から AI に書き直させる。"
  (interactive)
  (when (y-or-n-p "状況を整理させますか？（裏で claude の haiku を1回動かします。1〜2分） ")
    (agent-desk--api "/api/status/run" '((mode . "tidy"))
                     (lambda (_)
                       (agent-desk--again 'status)
                       (agent-desk--load-status)
                       (message "整理を始めました")))))

(defun agent-desk-end-session ()
  "選んでいるセッションを終える。作業ログを書かせるかどうかを選ぶ。"
  (interactive)
  (let* ((card (agent-desk--current-or-error)) (session (alist-get 'session card)) (use-dialog-box nil)
         (answer (if (equal session agent-desk--manager-session)
                     (if (y-or-n-p "会話の相手を終えますか？（/exit で閉じ、zellij のセッションを消します） ") ?x ?n)
                   (car (read-multiple-choice
                         (format "%s を終える" session)
                         `((?l "ログを書かせてから" ,(format "%s/.zellij-send/worklog-日付.md に作業ログを書かせ、書き終えたら /exit で閉じて zellij のセッションを消す（zellij-send の Q と同じ）" (alist-get 'place card)))
                           (?x "すぐ終える" "作業ログを書かせずに閉じて、zellij のセッションを消す")
                           (?n "やめる" "何もしない")))))))
    (if (eq answer ?n) (message "やめました")
      (agent-desk--api "/api/quit" `((s . ,session) (log . ,(if (eq answer ?l) t :false)))
                       (lambda (data)
                         (message "%s" (if (and (eq answer ?l) (not (alist-get 'log data)) (not (string-empty-p (or (alist-get 'skip data) ""))))
                                      (format "[%s] 作業ログは書かせずに閉じます（%s）" (agent-desk--name card) (alist-get 'skip data))
                                    (format "[%s] 終えています" (agent-desk--name card))))
                         (agent-desk--advance (agent-desk--key card) (or (current-message) ""))
                         (agent-desk--soon))
                       (lambda (reason) (message "[%s] 終えられません：%s" (agent-desk--name card) reason))))))

;;; 直接操作：打った字とキーを、選んでいるペインに全部そのまま届ける

(defconst agent-desk--keys-poll 0.4 "直接操作の間、画面を取り直す間（秒）。")
(defconst agent-desk--keys-echo 0.08 "キーを届けてから、画面を取り直すまで（秒）。")

(defvar agent-desk--key-queue nil "送るのを待っている (カード . 送る項目)。")
(defvar agent-desk--key-sending nil "キーを送っている途中か。")
(defvar agent-desk--keys-timer nil "直接操作の間の取り直し。")
(defvar agent-desk--keys-opened nil "直接操作の間に、入力待ちでない画面（質問や一覧）を見たか。")
(defconst agent-desk--keys-wait 4 "打った命令の画面が、これだけ待っても開かなければ、直接操作を終える（秒）。")
(defvar agent-desk--keys-until nil "打った命令の画面が開くのを待つ終わりの時刻。待っていなければ nil。")
(defvar agent-desk--keys-calm 0 "そのあと、入力待ちの画面を続けて見た回数。")

(defun agent-desk--pump-keys ()
  "待っているキーを、押した順に1つずつ送る。"
  (when (and agent-desk--key-queue (not agent-desk--key-sending))
    (setq agent-desk--key-sending t)
    (pcase-let ((`(,card . ,press) (pop agent-desk--key-queue)))
      (agent-desk--api "/api/key" (append press (agent-desk--target card))
                       (lambda (_)
                         (setq agent-desk--key-sending nil)
                         (if agent-desk--key-queue (agent-desk--pump-keys)
                           (run-at-time agent-desk--keys-echo nil #'agent-desk--load-screen)))
                       (lambda (reason)
                         (setq agent-desk--key-sending nil agent-desk--key-queue nil) ; 途中が抜けたまま続けない
                         (message "agent-desk: %s" reason))))))

(defun agent-desk--press (&rest presses)
  "PRESSES（送る項目の連想リスト）を、選んでいるペインに順に届ける。"
  (let ((card (agent-desk--current-or-error)))
    (when (agent-desk--waiting-p card) (setq agent-desk--leaving (cons (agent-desk--key card) (float-time))))
    (setq agent-desk--key-queue (append agent-desk--key-queue (mapcar (lambda (press) (cons card press)) presses)))
    (agent-desk--pump-keys)))

(defun agent-desk--char-press (char)
  "文字 CHAR を届ける項目。"
  (cond ((<= ?0 char ?9) `((key . ,(string char)) (typed . t)))
        ((eq char ?\s) '((key . "space")))
        (t `((char . ,(string char))))))

(defun agent-desk--pass (key)
  "KEY を選んでいるペインに届けるコマンド。"
  (lambda () (interactive) (agent-desk--press `((key . ,key)))))

(defun agent-desk-keys-char ()
  "打った字を、選んでいるペインに届ける。"
  (interactive)
  (agent-desk--press (agent-desk--char-press last-command-event)))

(defun agent-desk-keys-text (text)
  "ミニバッファで書いた TEXT（日本語入力が使える）を、Enter を足さずに1字ずつ届ける。"
  (interactive (list (read-string "届ける文（Enter は足さない）：" nil nil nil t)))
  (apply #'agent-desk--press (mapcar #'agent-desk--char-press (append text nil))))

(defvar agent-desk-keys-mode-map
  (let ((map (make-keymap)))
    ;; 字は全部届ける（右の窓のふだんのキーより先に効かせる）
    (set-char-table-range (nth 1 map) '(?\s . ?~) #'agent-desk-keys-char)
    (set-char-table-range (nth 1 map) (cons #xa0 (max-char)) #'agent-desk-keys-char)
    (pcase-dolist (`(,key . ,name) '(("<up>" . "up") ("<down>" . "down") ("<right>" . "right") ("<left>" . "left")
                                     ("C-p" . "up") ("C-n" . "down") ("C-f" . "right") ("C-b" . "left")
                                     ("RET" . "enter") ("<return>" . "enter") ("TAB" . "tab") ("<tab>" . "tab")
                                     ("<backtab>" . "backtab") ("S-<tab>" . "backtab") ("DEL" . "backspace") ("<backspace>" . "backspace")
                                     ("<escape>" . "esc")))
      (define-key map (kbd key) (agent-desk--pass name)))
    (define-key map (kbd "C-o") #'agent-desk-keys-text)
    (define-key map (kbd "C-g") #'agent-desk-keys-off)
    map)
  "直接操作の間のキー。")

(define-minor-mode agent-desk-keys-mode
  "直接操作：打った字とキーを、選んでいるペインに全部そのまま届ける。\\`C-g' で戻る。
日本語は、\\`C-o' でミニバッファに書いて届ける（このバッファは書き換えられないので）。"
  :keymap agent-desk-keys-mode-map
  (when agent-desk--keys-timer (cancel-timer agent-desk--keys-timer))
  (setq agent-desk--keys-opened nil agent-desk--keys-calm 0 agent-desk--keys-until nil
        agent-desk--keys-timer (and agent-desk-keys-mode (run-with-timer agent-desk--keys-poll agent-desk--keys-poll #'agent-desk--keys-tick)))
  (unless agent-desk-keys-mode (setq agent-desk--key-queue nil))
  (setq header-line-format (string-replace "%" "%%" (agent-desk--header (agent-desk--tab-now)))))

(defun agent-desk--keys-on-p ()
  "直接操作の間か。"
  (when-let* ((buffer (get-buffer agent-desk--view-name))) (buffer-local-value 'agent-desk-keys-mode buffer)))

(defun agent-desk--keys-tick ()
  "直接操作の間、画面を取り直す。右の窓が見えなくなったらやめる。"
  (if (and (agent-desk--keys-on-p) (get-buffer-window agent-desk--view-name 'visible)) (agent-desk--load-screen)
    (agent-desk--keys-stop)))

(defun agent-desk--keys-stop (&optional said)
  "直接操作をやめ、SAID があれば知らせる。"
  (if (agent-desk--keys-on-p) (with-current-buffer agent-desk--view-name (agent-desk-keys-mode -1) (when said (message "%s" said)))
    (when agent-desk--keys-timer (cancel-timer agent-desk--keys-timer) (setq agent-desk--keys-timer nil))))

(defun agent-desk--keys-watch (state)
  "画面の STATE を見て、質問や一覧の画面から入力待ちに戻っていれば、直接操作をやめる。
描き直しの途中を見ないよう、2回続けて確かめる。"
  (when (agent-desk--keys-on-p)
    (cond ((not (equal state "ready")) (setq agent-desk--keys-opened t agent-desk--keys-calm 0))
          ((and agent-desk--keys-opened (>= (cl-incf agent-desk--keys-calm) 2))
           (agent-desk--keys-stop "入力待ちに戻ったので、直接操作を終えました"))
          ((and (not agent-desk--keys-opened) agent-desk--keys-until (> (float-time) agent-desk--keys-until)) ; 画面を開かずに済む命令だった
           (agent-desk--keys-stop)))))

(defun agent-desk-keys-off ()
  "直接操作をやめる。"
  (interactive)
  (agent-desk--keys-stop "直接操作をやめました"))

(defun agent-desk-keys ()
  "右の窓に移り、直接操作を始める。"
  (interactive)
  (agent-desk--current-or-error)
  (unless (and (eq (agent-desk--tab-now) 'screen) (get-buffer-window agent-desk--view-name 'visible)) (agent-desk-screen))
  (agent-desk-visit)
  (agent-desk-keys-mode 1))

;;; スラッシュコマンド：名前で選ぶ。どう動かすか（do）はサーバーが決める

(defun agent-desk--command-table (commands)
  "COMMANDS（/api/commands の中身。よく使う順）を、並びを変えずに説明つきで補完する表にする。"
  (let* ((names (mapcar (lambda (c) (alist-get 'name c)) commands))
         (width (apply #'max 12 (mapcar #'string-width names)))
         (note (lambda (name)
                 (when-let* ((c (seq-find (lambda (c) (equal name (alist-get 'name c))) commands)))
                   (concat (make-string (- (+ 2 width) (string-width name)) ?\s)
                           (propertize (concat (truncate-string-to-width (or (alist-get 'word c) "") 80 nil nil t)
                                               (if (string-empty-p (or (alist-get 'from c) "")) "" (format "  （%s）" (alist-get 'from c))))
                                       'face 'completions-annotations))))))
    (lambda (string predicate action)
      (if (eq action 'metadata)
          `(metadata (category . agent-desk-command) (display-sort-function . identity) (cycle-sort-function . identity) (annotation-function . ,note))
        (complete-with-action action names string predicate)))))

(defun agent-desk-command ()
  "スラッシュコマンドを名前で選び、選んでいるセッションで行う。一覧にない名前も打てる。"
  (interactive)
  (let ((card (agent-desk--current-or-error)))
    (agent-desk--api (concat "/api/commands?" (agent-desk--query card)) nil
                     ;; 通信の受け取りの中では、ミニバッファを開かない（C-g が効かない）
                     (lambda (data) (run-at-time 0 nil #'agent-desk--pick-command card (alist-get 'commands data))))))

(defun agent-desk--pick-command (card commands)
  "COMMANDS から選ばせ、CARD で行う。"
  (let* ((completion-ignore-case t)
         (name (string-trim (completing-read (format "[%s] /" (agent-desk--name card)) (agent-desk--command-table commands)))))
    (unless (string-empty-p name) (agent-desk--run-command card name))))

(defun agent-desk--run-command (card name &optional confirmed)
  "CARD で NAME を行う。CONFIRMED は、確かめたあとか。"
  (agent-desk--api "/api/command" (append `((name . ,name)) (and confirmed '((confirmed . t))) (agent-desk--target card))
                   (lambda (data) (run-at-time 0 nil #'agent-desk--after-command card name data))
                   (lambda (reason) (message "[%s] /%s：%s" (agent-desk--name card) (string-remove-prefix "/" name) reason))))

(defun agent-desk--after-command (card name data)
  "NAME を頼んだ返事 DATA（do）のとおりに、CARD の画面を動かす。"
  (let ((here (equal (agent-desk--key card) (agent-desk--current-key))))
    (pcase (alist-get 'do data)
      ("confirm" (when (y-or-n-p (concat (alist-get 'ask data) " ")) (agent-desk--run-command card name t)))
      ("write" (agent-desk--open-reply card)
       (goto-char (point-min))
       (insert (alist-get 'text data))
       (goto-char (point-max)))
      ("usage" (agent-desk-claude))
      ((guard (not here)) (message "[%s] 選んでいるものが変わったので、続きは開いていません" (agent-desk--name card)))
      ("model" (agent-desk-set-model))
      ("effort" (agent-desk-set-effort))
      ("quit" (agent-desk-end-session))
      ("live" (agent-desk-keys) (setq agent-desk--keys-until (+ (float-time) agent-desk--keys-wait)))
      (_ (message "[%s] %s を送りました" (agent-desk--name card) (alist-get 'text data)) (agent-desk-screen) (agent-desk--soon)))))

;;; 返事

(defvar-local agent-desk--sending nil "送っている途中か。")

(defvar agent-desk-reply-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'agent-desk-reply-send)
    (define-key map (kbd "S-<return>") #'agent-desk-reply-send)
    (define-key map (kbd "s-<return>") #'agent-desk-reply-send)
    ;; ここから下は、zellij-send の黒板と同じキー
    (define-key map (kbd "C-c C-a") #'agent-desk-menu)
    (define-key map (kbd "C-c C-k") #'agent-desk-interrupt)
    (define-key map (kbd "C-c C-t") #'agent-desk-keys)
    (define-key map (kbd "C-c C-q") #'agent-desk-keys)
    (define-key map (kbd "C-c C-s") #'agent-desk-command)
    (define-key map (kbd "C-c C-n") #'agent-desk-next-agent)
    (define-key map (kbd "C-c C-p") #'agent-desk-previous-agent)
    (define-key map (kbd "M-p") #'agent-desk-sent-previous)
    (define-key map (kbd "M-n") #'agent-desk-sent-next)
    (define-key map (kbd "M-r") #'agent-desk-sent-choose)
    (define-key map (kbd "C-c C-b") #'agent-desk-reply-close)
    map)
  "書く欄のキー。")

;; 前に送った文と決まった頼みごとは、サーバーが持つ（ブラウザで送った文も出る）
(defvar-local agent-desk--sent nil "前に送った文（新しい順）。まだ読んでいなければ nil、なければ `none'。")
(defvar-local agent-desk--sent-at nil "たどっている位置（0 がいちばん新しい）。たどっていなければ nil。")
(defvar-local agent-desk--sent-draft "" "たどり始める前に書いてあった文。")

(defun agent-desk--with-reply (then)
  "このバッファの相手の /api/reply を読み、THEN に渡す。このバッファで、通信の受け取りを抜けてから呼ぶ。"
  (let ((buffer (current-buffer)))
    (agent-desk--api (concat "/api/reply?" (agent-desk--query agent-desk--card)) nil
                     (lambda (data)
                       (run-at-time 0 nil (lambda () (when (buffer-live-p buffer) (with-current-buffer buffer (funcall then data)))))))))

(defun agent-desk--with-sent (then)
  "前に送った文を読んでから、THEN を呼ぶ。"
  (if agent-desk--sent (funcall then)
    (agent-desk--with-reply (lambda (data)
                              (setq agent-desk--sent (or (alist-get 'sent data) 'none))
                              (funcall then)))))

(defun agent-desk--put-reply (text)
  "書いてある文を TEXT に替える。"
  (erase-buffer)
  (insert text))

(defun agent-desk--walk-sent (step)
  "前に送った文を STEP だけたどる。正なら古いほうへ。書き換えていたら、いまの文からたどり直す。"
  (agent-desk--with-sent
   (lambda ()
     (when (eq agent-desk--sent 'none) (user-error "前に送った文はありません"))
     (unless (and agent-desk--sent-at (equal (buffer-string) (nth agent-desk--sent-at agent-desk--sent)))
       (setq agent-desk--sent-at nil agent-desk--sent-draft (buffer-string)))
     (let ((to (+ (or agent-desk--sent-at -1) step)))
       (cond ((< to -1) (message "いちばん新しいところです"))
             ((>= to (length agent-desk--sent)) (message "これより古い文はありません"))
             ((= to -1) (setq agent-desk--sent-at nil) (agent-desk--put-reply agent-desk--sent-draft))
             (t (setq agent-desk--sent-at to)
                (agent-desk--put-reply (nth to agent-desk--sent))
                (message "前に送った文 %d/%d" (1+ to) (length agent-desk--sent))))))))

(defun agent-desk-sent-previous ()
  "1つ前に送った文を出す。"
  (interactive)
  (agent-desk--walk-sent 1))

(defun agent-desk-sent-next ()
  "1つ後に送った文を出す。いちばん新しいところの次は、書きかけの文に戻る。"
  (interactive)
  (agent-desk--walk-sent -1))

(defun agent-desk-sent-choose ()
  "前に送った文を選んで、カーソルのところに入れる。"
  (interactive)
  (agent-desk--with-sent
   (lambda ()
     (when (eq agent-desk--sent 'none) (user-error "前に送った文はありません"))
     (let ((index -1))
       (insert (agent-desk--choose "前に送った文："
                                   (mapcar (lambda (text) (cons (format "%d. %s" (1+ (cl-incf index)) (agent-desk--cut (agent-desk--one-line text) 80)) text))
                                           agent-desk--sent)))))))

(defun agent-desk-reply-record ()
  "決まった頼みごと（決定事項を CLAUDE.md に記録する）を、書いてある文の後ろに入れる。直してから送る。"
  (interactive)
  (agent-desk--with-reply
   (lambda (data)
     (goto-char (point-max))
     (unless (bolp) (insert "\n"))
     (insert (alist-get 'text (car (alist-get 'phrases data)))))))

(defun agent-desk-sent-pick ()
  "前に送った文を選んで、書く欄に入れる。"
  (interactive)
  (agent-desk--open-reply (agent-desk--current-or-error))
  (agent-desk-sent-choose))

(defun agent-desk-record ()
  "選んでいるセッションへの返事に、決定事項の記録を頼む文を入れて開く。"
  (interactive)
  (agent-desk--open-reply (agent-desk--current-or-error))
  (agent-desk-reply-record))

(define-derived-mode agent-desk-reply-mode text-mode "Desk-Reply"
  "返事を書く。閉じても書きかけは残る。"
  (agent-desk--dress)
  (setq-local word-wrap t truncate-lines nil cursor-type 'bar))

(defun agent-desk--draft (card &optional text)
  "CARD への返事を書くバッファ。TEXT があれば末尾に足す。窓には出さない。"
  (with-current-buffer (get-buffer-create (format "*desk:reply %s*" (agent-desk--key card)))
    (unless (eq major-mode 'agent-desk-reply-mode) (agent-desk-reply-mode))
    (setq agent-desk--card card
          default-directory (agent-desk--folder card)
          header-line-format (concat (agent-desk--face " TRANSMIT " 'agent-desk-key)
                                     (agent-desk--face (concat " → " (string-replace "%" "%%" (agent-desk--name card))) 'agent-desk-bright)
                                     (agent-desk--face "   C-c C-c 送る   C-c C-a メニュー   C-c C-k 中断   C-c C-b 一覧へ（書きかけは残る）" 'agent-desk-dim)))
    (when text
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert text))
    (current-buffer)))

(defun agent-desk--open-reply (card &optional text)
  "CARD への返事を書くバッファを開く。TEXT があれば末尾に足す。"
  (let ((main (agent-desk--main-window)) (buffer (agent-desk--draft card text)))
    (when main (select-window main))
    (select-window (or (get-buffer-window buffer)
                       (display-buffer buffer '((display-buffer-below-selected) (window-height . 10)))))
    (goto-char (point-max))
    (when-let* ((view (get-buffer-window agent-desk--view-name))) ; 窓が縮んだ分、末尾を合わせ直す
      (when (memq (agent-desk--tab-now) '(screen talk)) (agent-desk--to-end view)))))

(defun agent-desk-reply ()
  "選んでいるエージェントへの返事を書く。番号1つでは答えられない質問を待っていれば、直接操作にする。"
  (interactive)
  (let ((card (agent-desk--current-or-error)))
    (if (not (agent-desk--direct-p card)) (agent-desk--open-reply card)
      (agent-desk-keys)
      (message "番号1つでは答えられない画面なので、直接操作にしました（C-g で戻る）"))))

(defun agent-desk--close-reply-window (buffer)
  "BUFFER の窓を閉じ、ツリーへ戻る。"
  (when-let* ((window (get-buffer-window buffer 'visible)))
    (if (eq window (frame-root-window window)) (switch-to-prev-buffer window) (delete-window window)))
  (when-let* ((tree (get-buffer-window agent-desk--tree-name))) (select-window tree)))

(defun agent-desk--follow-reply ()
  "書く欄が出ていれば、選んだエージェントのものに替える。書く相手でなければ閉じる。書きかけはどれも残る。"
  (when-let* ((main (agent-desk--main-window))
              (window (seq-find (lambda (w) (eq (buffer-local-value 'major-mode (window-buffer w)) 'agent-desk-reply-mode))
                                (window-list (window-frame main) 'never))))
    (if-let* ((card (agent-desk--current)))
        (let ((buffer (agent-desk--draft card)))
          (unless (eq buffer (window-buffer window)) (set-window-buffer window buffer)))
      (when (eq window (selected-window)) (select-window main))
      (delete-window window))))

(defun agent-desk-reply-close ()
  "書く欄を閉じて、左の一覧へ戻る。書きかけは残る。"
  (interactive)
  (agent-desk--close-reply-window (current-buffer)))

(defun agent-desk-reply-send ()
  "書いた文を送る。送れなかったら文は残す。"
  (interactive)
  (let* ((buffer (current-buffer)) (text (string-trim (buffer-substring-no-properties (point-min) (point-max))))
         (tick (buffer-chars-modified-tick)) (session (agent-desk--name agent-desk--card)) (sent-card agent-desk--card)
         (now (agent-desk--find (agent-desk--key agent-desk--card))))
    (when (string-empty-p text) (user-error "文が空です"))
    (when agent-desk--sending (user-error "送っている途中です"))
    ;; 選択肢の画面に文を打ち込むと、Enter が選択の確定になる
    (when (or (not (and now (agent-desk--waiting-p now)))
              (y-or-n-p (format "%s は%sです。選択肢の画面に文を打ち込みますか？ " session
                                (nth 1 (assq (agent-desk--state now) agent-desk--states)))))
      (setq agent-desk--sending t)
      (agent-desk--api
       "/api/send" (cons (cons 'text text) (agent-desk--target agent-desk--card))
       (lambda (_)
         (let (closed)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (setq agent-desk--sending nil agent-desk--sent nil agent-desk--sent-at nil)
               (when (= tick (buffer-chars-modified-tick)) ; 送っている間に書き足した文は消さない
                 (erase-buffer)
                 (setq closed (eq buffer (window-buffer (selected-window))))
                 (when-let* ((window (get-buffer-window buffer 'visible))) (with-selected-window window (agent-desk--close-reply-window buffer)))
                 (when closed (when-let* ((tree (get-buffer-window agent-desk--tree-name))) (select-window tree))))))
           ;; 送っている間によそへ移っていたら、画面を動かさない
           (if closed (agent-desk--advance (agent-desk--key sent-card) (format "[%s] 送りました" session)) (message "[%s] 送りました" session)))
         (agent-desk--soon))
       (lambda (reason)
         (when (buffer-live-p buffer) (with-current-buffer buffer (setq agent-desk--sending nil)))
         (message "[%s] 送れませんでした（文は残っています）：%s" session reason))))))

;;; 新しい作業

(defvar-local agent-desk--form nil "新しい作業の中身。cwd・name・model・effort・remote の連想リスト。")
(defvar-local agent-desk--form-choices nil "フォルダの候補（/api/new）。")
(defvar-local agent-desk--form-end nil "欄の終わり。ここから下が、最初に頼むこと。")
(defvar-local agent-desk--form-note "" "欄の下に出す文。")

(defvar agent-desk-form-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'agent-desk-act-at-point)
    (define-key map (kbd "<return>") #'agent-desk-act-at-point)
    (define-key map [mouse-1] #'agent-desk-mouse-act)
    (define-key map (kbd "TAB") #'agent-desk-next-button)
    (define-key map (kbd "<tab>") #'agent-desk-next-button)
    map)
  "欄の上のキー。")

(defvar agent-desk-new-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'agent-desk-new-create)
    (define-key map (kbd "S-<return>") #'agent-desk-new-create)
    (define-key map (kbd "s-<return>") #'agent-desk-new-create)
    (define-key map (kbd "C-c C-k") #'agent-desk-new-close)
    (define-key map (kbd "<backtab>") #'agent-desk-previous-button)
    map)
  "新しい作業を書くバッファのキー。")

(define-derived-mode agent-desk-new-mode text-mode "Desk-New"
  "新しい作業を書く。上の欄は RET で変え、下に最初に頼むことを書く。"
  (agent-desk--dress)
  (setq-local word-wrap t truncate-lines nil cursor-type 'bar)
  ;; 続けて書いた字につられて進まない目印
  (setq agent-desk--form-end (copy-marker (point-min))))

(defun agent-desk--written ()
  "このバッファに本人が書いた文。"
  (string-trim (buffer-substring-no-properties (or agent-desk--form-end (point-min)) (point-max))))

(defun agent-desk--form-text ()
  "新しい作業の欄。"
  (let* ((get (lambda (key) (or (alist-get key agent-desk--form) "")))
         (general (lambda (key) (format "Claude の設定どおり（%s）" (agent-desk--or (alist-get key agent-desk--claude) "既定"))))
         (row (lambda (name key text)
                (concat (agent-desk--face (format " %-7s " name) 'agent-desk-dim)
                        (agent-desk--button text 'agent-desk--form-edit key) "\n"))))
    (concat
     (agent-desk--rule "NEW" 72)
     (funcall row "FOLDER" 'cwd (agent-desk--or (funcall get 'cwd) "選ぶ"))
     (funcall row "NAME" 'name (agent-desk--or (funcall get 'name) "フォルダの名前＋番号"))
     (funcall row "MODEL" 'model (agent-desk--or (funcall get 'model) (funcall general 'model)))
     (funcall row "EFFORT" 'effort (agent-desk--or (funcall get 'effort) (funcall general 'effort)))
     (funcall row "REMOTE" 'remote (if (alist-get 'remote agent-desk--form) "入（claude.ai やスマホにも出る）" "切"))
     (if (string-empty-p agent-desk--form-note) "" (agent-desk--face (concat " " agent-desk--form-note "\n") 'agent-desk-amber))
     (agent-desk--rule "最初に頼むこと（なくてもよい）" 72))))

(defun agent-desk--form-draw ()
  "欄だけを描き直す。下に書いた文と、カーソルの場所は保つ。"
  (let* ((inhibit-read-only t) (end (marker-position agent-desk--form-end)) (after (- (point) end)) (line (line-number-at-pos)) (column (current-column))
         (text (agent-desk--form-text)))
    ;; 欄は書き換えられず、続けて書いた字に属性がうつらないようにする
    (setq text (propertize text 'read-only t 'front-sticky '(read-only) 'rear-nonsticky t 'keymap agent-desk-form-map))
    (with-silent-modifications
      (delete-region (point-min) end)
      (goto-char (point-min))
      (insert text)
      (set-marker agent-desk--form-end (point)))
    (setq buffer-undo-list nil)
    (if (>= after 0) (goto-char (+ agent-desk--form-end after))
      (goto-char (point-min))
      (forward-line (1- line))
      (move-to-column column))
    (dolist (window (get-buffer-window-list nil nil t)) (set-window-point window (point)))))

(defun agent-desk--form-edit (key)
  "欄の KEY を変える。"
  (let ((value
         (pcase key
           ('cwd (completing-read "フォルダ：" (alist-get 'folders agent-desk--form-choices) nil nil nil nil (alist-get 'cwd agent-desk--form)))
           ('name (string-trim (read-string "セッションの名前（英数字と - _。空ならフォルダの名前＋番号）：" (alist-get 'name agent-desk--form))))
           ('remote (not (alist-get 'remote agent-desk--form)))
           (_ (agent-desk--choose-pref key "Claude の設定どおり")))))
    (setf (alist-get key agent-desk--form) value)
    (agent-desk--form-draw)))

(defun agent-desk-new-here ()
  "選んでいるセッションと同じフォルダに、もう1つ作業を始める。"
  (interactive)
  (let ((place (alist-get 'place (if (eq (agent-desk--kind) 'session) (agent-desk--current-or-error)
                                   (user-error "左でエージェントを選んでください")))))
    (agent-desk-new)
    (with-current-buffer "*desk:new*"
      (setf (alist-get 'cwd agent-desk--form) place)
      (agent-desk--form-draw))))

(defun agent-desk-new ()
  "新しい作業を始める：フォルダを選び、最初に頼むことを書く。"
  (interactive)
  (let* ((card (and (eq (agent-desk--kind) 'session) (agent-desk--current)))
         (cwd (cond (card (alist-get 'place card)) ((eq (agent-desk--kind) 'status) (agent-desk--part))))
         (buffer (get-buffer-create "*desk:new*")))
    (when-let* ((main (agent-desk--main-window))) (select-window main))
    (select-window (or (get-buffer-window buffer) (display-buffer buffer '((display-buffer-below-selected) (window-height . 0.55)))))
    (unless (eq major-mode 'agent-desk-new-mode)
      (agent-desk-new-mode)
      (setq agent-desk--form `((cwd . ,cwd) (name . "") (model . "") (effort . "") (remote . t))
            header-line-format (concat (agent-desk--face " SPAWN " 'agent-desk-key)
                                       (agent-desk--face "  RET 欄を変える   C-c C-c / S-RET 始める   C-c C-k 閉じる（書きかけは残る）" 'agent-desk-dim)))
      (agent-desk--form-draw)
      (goto-char (point-max)))
    (agent-desk--api "/api/new" nil
                     (lambda (data)
                       (when (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (setq agent-desk--form-choices data)
                           (agent-desk--form-draw)))))))

(defun agent-desk-new-close ()
  "新しい作業の窓を閉じる。書きかけは残る。"
  (interactive)
  (agent-desk--close-reply-window (current-buffer)))

(defun agent-desk-new-create ()
  "書いたとおりにセッションを作り、Claude Code を起動する。"
  (interactive)
  (let* ((buffer (current-buffer)) (text (agent-desk--written)) (form agent-desk--form)
         (note (lambda (said)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (setq agent-desk--sending nil agent-desk--form-note said)
                     (agent-desk--form-draw))))))
    (when (string-empty-p (or (alist-get 'cwd form) "")) (user-error "フォルダを選んでください"))
    (when agent-desk--sending (user-error "起動しているところです"))
    (funcall note "起動しています（20秒ほど）…")
    (setq agent-desk--sending t)
    (let ((agent-desk--timeout 120))
      (agent-desk--api
       "/api/new" `((cwd . ,(alist-get 'cwd form)) (name . ,(alist-get 'name form))
                    (remote . ,(if (alist-get 'remote form) t :false)) (message . ,text)
                    (model . ,(alist-get 'model form)) (effort . ,(alist-get 'effort form)))
       (lambda (data)
         (let* ((state (alist-get 'state data)) (sent (alist-get 'sent data)) (session (alist-get 'session data)) (key (agent-desk--key data)))
           (when (buffer-live-p buffer)
             (agent-desk--close-reply-window buffer)
             (kill-buffer buffer))
           (unless (or sent (string-empty-p text)) (agent-desk--draft data text)) ; 送れなかった文は、返事の書きかけに移す
           (setq agent-desk--awaiting key)
           (unless (equal state "ready") (setq agent-desk--tab 'screen))
           (agent-desk--select key)
           (agent-desk--soon)
           (message "[%s] %s%s" session
                    (pcase state
                      ("ready" (if sent "起動して、最初の文を送りました" "起動しました"))
                      ("trust" "起動しました。フォルダの信頼確認が出ています（k を押し、↓ と Enter で答える）")
                      (_ "起動しましたが、入力を待つ画面になったか確かめられませんでした。画面を見てください"))
                    (if (or sent (string-empty-p text)) "" "。最初の文はまだ送っていません（e で開く欄に入れてあります）"))))
       (lambda (reason) (funcall note (concat "起動できませんでした：" reason)))))))

;;; 変更

(defvar-local agent-desk--notes nil "行に付けたメモ（新しい順）。((path . …) (line . …) (kind . …) (text . …) (note . …))。")

(defun agent-desk--diff-hunk (path hunk)
  "PATH の HUNK を unified diff の文にする。途中で切れていても行数が合うように数え直す。"
  (let* ((lines (alist-get 'lines hunk)) (header (or (alist-get 'header hunk) ""))
         (first (lambda (side) (or (seq-some (lambda (l) (alist-get side l)) lines) 0)))
         (count (lambda (skip) (seq-count (lambda (l) (not (equal skip (alist-get 'kind l)))) lines)))
         (tail (if (string-match "\\`@@ [^@]*@@\\(.*\\)\\'" header) (match-string 1 header) "")))
    (concat (format "@@ -%d,%d +%d,%d @@%s\n" (funcall first 'old) (funcall count "+") (funcall first 'new) (funcall count "-") tail)
            (mapconcat (lambda (l)
                         (let ((kind (alist-get 'kind l)) (text (alist-get 'text l)))
                           (propertize (concat kind text "\n") 'agent-desk-line
                                       `((path . ,path) (line . ,(or (alist-get 'new l) (alist-get 'old l))) (kind . ,kind) (text . ,text)))))
                       lines))))

(defun agent-desk--diff-text (files)
  "サーバーの FILES を unified diff の文にする。"
  (mapconcat
   (lambda (file)
     (let* ((path (alist-get 'path file)) (status (alist-get 'status file)) (hunks (alist-get 'hunks file))
            (lines (seq-mapcat (lambda (h) (alist-get 'lines h)) hunks))
            (count (lambda (kind) (seq-count (lambda (l) (equal kind (alist-get 'kind l))) lines))))
       (concat
        ;; 札は overlay で出す（`display' は diff-mode の色付けが消す。`agent-desk--decorate-diff'）
        (propertize (concat (propertize (format "diff --git a/%s b/%s" path path)
                                        'agent-desk-banner (concat (agent-desk--face (format " %s " status) 'agent-desk-key)
                                                         (agent-desk--face (format " %s " path) 'agent-desk-bright)
                                                         (agent-desk--face (format " +%d" (funcall count "+")) 'agent-desk-green)
                                                         (agent-desk--face (format " -%d" (funcall count "-")) 'agent-desk-red)
                                                         (if (alist-get 'cut file) (agent-desk--face "  長いので途中までです" 'agent-desk-amber) "")))
                            "\n")
                    'agent-desk-line `((path . ,path)))
        (when hunks
          (concat (if (string-prefix-p "新規" status) "--- /dev/null\n" (format "--- a/%s\n" path))
                  (if (string-prefix-p "削除" status) "+++ /dev/null\n" (format "+++ b/%s\n" path))
                  (mapconcat (lambda (h) (agent-desk--diff-hunk path h)) hunks))))))
   files))

(defun agent-desk--compose-notes (notes)
  "NOTES を、送る文にまとめる（ブラウザの画面と同じ形）。"
  (concat "変更を見て、次のメモを書きました。直してください。\n\n"
          (mapconcat (lambda (n)
                       (let-alist n
                         (concat "- " .path (if .line (format ":%d" .line) "")
                                 (if .text (format " （%s `%s`）" (pcase .kind ("+" "足した行") ("-" "消した行") (_ "そのままの行"))
                                                   (truncate-string-to-width (string-trim .text) 120 nil nil "…"))
                                   "")
                                 "：" (string-trim .note))))
                     notes "\n")
          "\n"))

(defvar agent-desk-diff-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map diff-mode-shared-map)
    (define-key map "g" #'agent-desk-diff-reload)
    (define-key map "m" #'agent-desk-diff-note)
    (define-key map "M" #'agent-desk-diff-clear)
    (define-key map (kbd "TAB") #'agent-desk-diff-fold)
    (define-key map (kbd "<tab>") #'agent-desk-diff-fold)
    (define-key map "a" #'agent-desk-history)
    (define-key map "e" #'agent-desk-reply)
    (define-key map "q" #'agent-desk-screen)
    (define-key map "?" #'agent-desk-help)
    (define-key map (kbd "C-c C-c") #'agent-desk-diff-compose)
    map)
  "変更を見るバッファのキー。")

(define-derived-mode agent-desk-diff-mode diff-mode "Desk-Diff"
  "セッションの作業フォルダの変更を見て、行にメモを付ける（読むだけ）。"
  (agent-desk--dress)
  (pcase-dolist (`(,face . ,spec)
                 '((diff-added agent-desk-diff-added) (diff-removed agent-desk-diff-removed)
                   (diff-indicator-added agent-desk-diff-added) (diff-indicator-removed agent-desk-diff-removed)
                   (diff-refine-added agent-desk-diff-refine-added) (diff-refine-removed agent-desk-diff-refine-removed)
                   (diff-context agent-desk-default) (diff-header agent-desk-dim) (diff-file-header agent-desk-dim)
                   (diff-hunk-header agent-desk-diff-hunk) (diff-function agent-desk-dim)))
    (apply #'face-remap-set-base face spec))
  (setq-local diff-font-lock-syntax nil ; ふだんのテーマの文字色は、この地の色では読めない
              truncate-lines t
              ;; diff-mode は読み取り専用のとき自分のキーを優先させるので、こちらに差し替える
              minor-mode-overriding-map-alist (list (cons 'buffer-read-only agent-desk-diff-mode-map)))
  (setq buffer-read-only t))

(defun agent-desk-diff ()
  "選んでいるセッションの作業フォルダの変更を見る。"
  (interactive)
  (when (eq (agent-desk--kind) 'manager) (user-error "変更は、各セッションを選んでから見てください"))
  (let* ((card (agent-desk--current-or-error)) (window (agent-desk--main-window))
         (buffer (get-buffer-create (format "*desk:diff %s*" (agent-desk--key card)))))
    (with-current-buffer buffer
      (unless (eq major-mode 'agent-desk-diff-mode) (agent-desk-diff-mode))
      (setq agent-desk--card card
            header-line-format (string-replace "%" "%%" (agent-desk--header 'diff))))
    (when window (select-window window))
    (switch-to-buffer buffer)
    (agent-desk-diff-reload)))

(defun agent-desk-diff-reload ()
  "変更を読み直す。付けたメモは残る。"
  (interactive)
  (let ((buffer (current-buffer)))
    (agent-desk--api
     (concat "/api/diff?" (agent-desk--query agent-desk--card)) nil
     (lambda (data)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (let ((inhibit-read-only t) (line (line-number-at-pos)) (files (alist-get 'files data)) (root (alist-get 'root data)))
             (when root
               (setq default-directory (file-name-as-directory root)
                     header-line-format (string-replace "%" "%%" (agent-desk--header 'diff (alist-get 'branch data)))))
             (remove-overlays)
             (erase-buffer)
             (insert (cond ((alist-get 'error data) (concat (alist-get 'error data) "\n"))
                           ((null files) "変更はありません（最後の commit から変わっていない）\n")
                           (t (agent-desk--diff-text files))))
             (agent-desk--decorate-diff files)
             (mapc #'agent-desk--show-note agent-desk--notes)
             (set-buffer-modified-p nil)
             (goto-char (point-min))
             (forward-line (1- line))
             (dolist (window (get-buffer-window-list buffer nil t)) (set-window-point window (point))))))))))

(defun agent-desk--decorate-diff (files)
  "FILES の見出しに札を出し、長いもの（200行から）は畳む。"
  (save-excursion
    (goto-char (point-min))
    (while-let ((found (text-property-search-forward 'agent-desk-banner)))
      (overlay-put (make-overlay (prop-match-beginning found) (prop-match-end found)) 'display (prop-match-value found))
      (when (>= (or (alist-get 'count (pop files)) 0) 200)
        (save-excursion (goto-char (prop-match-beginning found)) (agent-desk-diff-fold))))))

(defun agent-desk-diff-fold ()
  "カーソルのあるファイルの中身を、畳むか開く。"
  (interactive)
  (save-excursion
    (end-of-line)
    (unless (re-search-backward "^diff --git " nil t) (user-error "ファイルの中ではありません"))
    (let* ((start (line-end-position)) (end (save-excursion (forward-line 1) (if (re-search-forward "^diff --git " nil t) (1- (line-beginning-position)) (max start (1- (point-max))))))
           (fold (seq-find (lambda (o) (overlay-get o 'agent-desk-fold)) (overlays-in start end))))
      (cond (fold (delete-overlay fold))
            ((< start end)
             (let ((overlay (make-overlay start end)))
               (overlay-put overlay 'agent-desk-fold t)
               (overlay-put overlay 'invisible t)
               (overlay-put overlay 'before-string (agent-desk--face (format "  ▸ %d 行（TAB で開く）" (count-lines start end)) 'agent-desk-dim))))))))

(defun agent-desk-diff-clear ()
  "付けたメモを全部消す。"
  (interactive)
  (setq agent-desk--notes nil)
  (remove-overlays (point-min) (point-max) 'agent-desk-note t)
  (message "メモを消しました"))

(defun agent-desk--show-note (note)
  "NOTE を、その行の下に出す。行がもう無ければ出さない（送る文には残る）。"
  (save-excursion
    (goto-char (point-min))
    (let ((place (assq-delete-all 'note (copy-alist note))) (found nil))
      (while (and (not found) (not (eobp)))
        (if (equal place (get-text-property (point) 'agent-desk-line)) (setq found t) (forward-line 1)))
      (when found
        (let ((overlay (make-overlay (line-beginning-position) (line-beginning-position 2))))
          (overlay-put overlay 'agent-desk-note t)
          (overlay-put overlay 'after-string
                       (concat (agent-desk--face " MEMO " 'agent-desk-ask-key)
                               (agent-desk--face (concat " " (alist-get 'note note) "\n") 'agent-desk-amber))))))))

(defun agent-desk-diff-note (note)
  "この行（ファイルの見出しならファイル全体）に、メモ NOTE を付ける。"
  (interactive (progn (unless (get-text-property (line-beginning-position) 'agent-desk-line) (user-error "メモを付けられる行ではありません"))
                      (list (read-string "メモ: " nil nil nil t))))
  (when (string-blank-p note) (user-error "メモが空です"))
  (let ((entry (append (copy-alist (get-text-property (line-beginning-position) 'agent-desk-line)) (list (cons 'note note)))))
    (push entry agent-desk--notes)
    (agent-desk--show-note entry)
    (message "メモ %d 件（C-c C-c で返事にまとめる）" (length agent-desk--notes))))

(defun agent-desk-diff-compose ()
  "付けたメモを、返事のバッファにまとめる。送るのは見直してから。"
  (interactive)
  (unless agent-desk--notes (user-error "メモがありません（m で付ける）"))
  (let ((notes (reverse agent-desk--notes)))
    (setq agent-desk--notes nil)
    (remove-overlays (point-min) (point-max) 'agent-desk-note t)
    (agent-desk--open-reply agent-desk--card (agent-desk--compose-notes notes))))

;;; メニュー：zellij-send の黒板の C-c C-a と同じ文字にそろえる

(transient-define-prefix agent-desk-menu ()
  "選んでいるエージェントのメニュー。"
  [["表示"
    ("d" "一覧へ戻る" agent-desk-to-tree)
    ("a" "会話の履歴を表示" agent-desk-history)
    ("g" "いまの画面に戻す" agent-desk-refresh)
    ("l" "出力ログを開く (markdown)" agent-desk-log)
    ("w" "折り返しを切り替える（表を見るとき）" agent-desk-toggle-wrap)
    ("=" "変更を diff で見る" agent-desk-diff)
    ("z" "zellij-send の黒板で開く" agent-desk-zellij-send)]
   ["送信"
    ("e" "答える（書く欄を開く）" agent-desk-reply)
    ("h" "送信履歴から選ぶ" agent-desk-sent-pick)
    ("u" "質問に答える（直接操作）" agent-desk-keys)
    ("k" "直接操作（打った字とキーをそのまま）" agent-desk-keys)
    ("N" "次の手番へ" agent-desk-next-waiting)]
   ["命令"
    ("i" "中断 (Esc)" agent-desk-interrupt)
    ("/" "スラッシュコマンド (/…)" agent-desk-command)
    ("s" "作業を記録" agent-desk-record)
    ("+" "同じ場所にもう1つ" agent-desk-new-here)
    ("q" "終了（ログを書かせるか選ぶ）" agent-desk-end-session)]])

(defun agent-desk-to-tree ()
  "左の一覧へ戻る。"
  (interactive)
  (when-let* ((window (get-buffer-window agent-desk--tree-name 'visible))) (select-window window)))

;;; モード

(defvar agent-desk-common-map
  (let ((map (make-sparse-keymap)))
    (suppress-keymap map)
    (pcase-dolist (`(,key . ,command)
                   '(("n" . agent-desk-next) ("p" . agent-desk-previous) ("N" . agent-desk-next-waiting)
                     ;; zellij-send のダッシュボードと、黒板のメニュー（C-c C-a）と同じ文字
                     ("o" . agent-desk-visit) ("e" . agent-desk-reply) ("a" . agent-desk-history) ("l" . agent-desk-log)
                     ("i" . agent-desk-interrupt) ("c" . agent-desk-compact) ("Q" . agent-desk-end-session) ("g" . agent-desk-refresh)
                     ("k" . agent-desk-keys) ("/" . agent-desk-command) ("s" . agent-desk-record) ("+" . agent-desk-new-here)
                     ("h" . agent-desk-sent-pick) ("=" . agent-desk-diff) ("w" . agent-desk-toggle-wrap)
                     ;; agent-desk だけのもの
                     ("r" . agent-desk-reply) ("d" . agent-desk-diff) ("S" . agent-desk-screen) ("A" . agent-desk-talk) ("v" . agent-desk-overview) ("u" . agent-desk-claude)
                     ("C" . agent-desk-new) ("m" . agent-desk-set-model) ("E" . agent-desk-set-effort) ("T" . agent-desk-tidy)
                     ("t" . agent-desk-switch-theme) ("b" . agent-desk-toggle-notify) ("z" . agent-desk-zellij-send) ("B" . agent-desk-browse)
                     ("q" . agent-desk-quit) ("?" . agent-desk-help)))
      (define-key map key command))
    (dotimes (i 9) (define-key map (number-to-string (1+ i)) #'agent-desk-answer))
    (define-key map (kbd "C-c C-a") #'agent-desk-menu)
    map)
  "ツリーと右の表示に共通のキー。")

(defvar agent-desk-tree-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map agent-desk-common-map)
    (define-key map [remap next-line] #'agent-desk-next)
    (define-key map [remap previous-line] #'agent-desk-previous)
    (define-key map (kbd "RET") #'agent-desk-open)
    (define-key map (kbd "TAB") #'agent-desk-fold)
    (define-key map [mouse-1] #'agent-desk-mouse-tree)
    (define-key map (kbd "SPC") #'scroll-other-window)
    (define-key map (kbd "S-SPC") #'scroll-other-window-down)
    map)
  "ツリーのキー。")

(defvar agent-desk-view-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map agent-desk-common-map)
    (define-key map (kbd "RET") #'agent-desk-act-at-point)
    (define-key map (kbd "TAB") #'agent-desk-next-button)
    (define-key map (kbd "<backtab>") #'agent-desk-previous-button)
    (define-key map [mouse-1] #'agent-desk-mouse-act)
    (define-key map (kbd "SPC") #'scroll-up-command)
    (define-key map (kbd "S-SPC") #'scroll-down-command)
    map)
  "右の表示のキー。")

(define-derived-mode agent-desk-tree-mode special-mode "Desk-Tree"
  "いま動いているもの・全体像・Claude のツリー。カーソルを動かすと、右がそれになる。"
  (agent-desk--dress)
  (setq-local truncate-lines t cursor-type nil)
  (add-hook 'post-command-hook #'agent-desk--follow-point nil t))

(define-derived-mode agent-desk-view-mode special-mode "Desk"
  "選んだものの中身。"
  (agent-desk--dress)
  (setq-local truncate-lines nil word-wrap nil scroll-conservatively 101 cursor-type 'bar))

(define-derived-mode agent-desk-text-mode special-mode "Desk-Text"
  "作業ログやキーの一覧を読む。"
  (agent-desk--dress)
  (setq-local truncate-lines nil word-wrap t))

(defun agent-desk--view-buffer ()
  "右の表示のバッファ。"
  (let ((buffer (get-buffer-create agent-desk--view-name)))
    (with-current-buffer buffer (unless (eq major-mode 'agent-desk-view-mode) (agent-desk-view-mode)))
    buffer))

(defun agent-desk--tree-buffer ()
  "ツリーのバッファ。"
  (let ((buffer (get-buffer-create agent-desk--tree-name)))
    (with-current-buffer buffer (unless (eq major-mode 'agent-desk-tree-mode) (agent-desk-tree-mode)))
    buffer))

(defun agent-desk--make-frame ()
  "専用のフレームを作る。"
  (let ((frame (make-frame `((name . "AGENT//DESK") (agent-desk . t)
                             (width . ,(car agent-desk-frame-size)) (height . ,(cdr agent-desk-frame-size))
                             (tab-bar-lines . 0) (tool-bar-lines . 0) (vertical-scroll-bars . nil) (internal-border-width . 10)
                             (ns-transparent-titlebar . t)))))
    (agent-desk--color-frame frame)
    (set-frame-size frame (car agent-desk-frame-size) (cdr agent-desk-frame-size))
    frame))

;;;###autoload
(defun agent-desk ()
  "エージェントを1画面で見て返事をする。もう開いていれば、そこへ移る。"
  (interactive)
  (agent-desk--apply-theme (or agent-desk-theme (agent-desk--saved 'theme)))
  (if-let* ((window (get-buffer-window agent-desk--tree-name 'visible)))
      (progn (select-frame-set-input-focus (window-frame window)) (select-window window))
    (if (and agent-desk-use-frame (display-graphic-p))
        (select-frame-set-input-focus (or (seq-find (lambda (f) (frame-parameter f 'agent-desk)) (frame-list)) (agent-desk--make-frame)))
      (setq agent-desk--windows (current-window-configuration)))
    (delete-other-windows)
    (switch-to-buffer (agent-desk--tree-buffer))
    (set-window-buffer (split-window nil (min agent-desk-tree-width (/ (window-total-width) 2)) 'right) (agent-desk--view-buffer))
    (set-window-dedicated-p (selected-window) t))
  (setq agent-desk--jump t)
  (agent-desk--paint)
  (agent-desk--start-timers)
  (agent-desk--refresh t))

(provide 'agent-desk)
;;; agent-desk.el ends here
