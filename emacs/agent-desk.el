;;; agent-desk.el --- agent-desk を Emacs で見て返事をする  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 桂市兵衛
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: 桂市兵衛
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; URL: https://github.com/ichibeikatura/agent-desk
;; Keywords: tools, processes

;;; Commentary:

;; agent-desk のサーバー（desk/server.py）の、もう1つの画面。左にエージェントの
;; ツリー、右に選んだものの画面・履歴・変更を出し、返事と選択肢のキーを送る。
;;
;;   M-x agent-desk    開く（サーバーが止まっていれば `desk.sh start' で起動する）
;;   ?                 キーの一覧
;;
;; 守ること:
;; - zellij は呼ばない。状態の判定も打ち込みの作法もサーバーに任せ、API だけを使う
;; - ペインに送るのは、本人が書いた文と押したキーだけ。つながらなかった送信を
;;   自動でやり直さない（2回打ち込まれるため）。やり直すのは合言葉が古い（403）ときだけ
;; - 通信は全部非同期。sentinel の中でミニバッファを開かない
;; - 描き直しは中身が変わったときだけ。返事は別のバッファに書くので、描き直しで消えない
;; - 色はこの画面のバッファと専用のフレームだけに付ける（ふだんのテーマに触らない）

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)
(require 'iso8601)
(require 'diff-mode)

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

;;; 色

(defconst agent-desk--bg "#050a08")
(defconst agent-desk--fg "#9fe6b8")

(defface agent-desk-default `((t :background ,agent-desk--bg :foreground ,agent-desk--fg))
  "地の色。")
(defface agent-desk-dim '((t :foreground "#5c9c7a")) "控えめな文字。")
(defface agent-desk-rule '((t :foreground "#2f6b4c")) "罫線。")
(defface agent-desk-bright '((t :foreground "#e6fff0" :weight bold)) "目立たせる文字。")
(defface agent-desk-logo '((t :foreground "#00ff88" :weight bold :height 1.5)) "題字。")
(defface agent-desk-green '((t :foreground "#00ff88")) "緑（終わった）。")
(defface agent-desk-cyan '((t :foreground "#00e5ff")) "水色（作業中）。")
(defface agent-desk-amber '((t :foreground "#ffb000")) "橙（返事待ち）。")
(defface agent-desk-red '((t :foreground "#ff4060")) "赤（エラー）。")
(defface agent-desk-magenta '((t :foreground "#ff5fd7")) "桃（本人が頼んだこと）。")
(defface agent-desk-selected '((t :background "#0c2e1e" :extend t)) "選んでいる行。")
(defface agent-desk-bar '((t :background "#0a1a12" :foreground "#9fe6b8")) "上の帯。")
(defface agent-desk-key '((t :foreground "#050a08" :background "#00c96b" :weight bold)) "キーの札。")
(defface agent-desk-ask-key '((t :foreground "#050a08" :background "#ffb000" :weight bold)) "選択肢の番号の札。")
(defface agent-desk-code '((t :foreground "#00e5ff" :background "#0a1a1c")) "本文の中のコード。")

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

(defconst agent-desk--spinner ["▖" "▘" "▝" "▗"])

(defun agent-desk--dress ()
  "今のバッファだけを agent-desk の色にする。"
  (face-remap-add-relative 'default 'agent-desk-default)
  (dolist (face '(fringe line-number))
    (face-remap-set-base face :background agent-desk--bg :foreground "#3f7a5a"))
  (dolist (face '(header-line header-line-active header-line-inactive))
    (when (facep face) (face-remap-set-base face 'agent-desk-bar)))
  (face-remap-set-base 'region :background "#14503a" :extend t)
  (setq-local mode-line-format nil
              global-hl-line-mode nil
              display-line-numbers nil
              left-margin-width 0
              indicate-empty-lines nil))

;;; 今の様子

(defconst agent-desk--tree-name "*desk:tree*")
(defconst agent-desk--view-name "*desk*")

(defvar agent-desk--link 'boot "サーバーとのつながり。`boot'・`up'・`down'。")
(defvar agent-desk--problem "" "最後の失敗の理由。")
(defvar agent-desk--token nil "サーバーの合言葉。起動ごとに変わる。")
(defvar agent-desk--cards nil "カードの並び（目を引く順）。")
(defvar agent-desk--quits nil "終える途中のセッション。")
(defvar agent-desk--offset 0 "サーバーとの時計のずれ（秒）。")
(defvar agent-desk--selected nil "選んでいるカードの名前（\"セッション ペイン\"）。")
(defvar agent-desk--tab 'screen "右に出しているもの。`screen' か `history'。")
(defvar agent-desk--screen nil "(名前 . 画面の文)。")
(defvar agent-desk--options nil "(名前 . 画面から読んだ選択肢)。")
(defvar agent-desk--history nil "(名前 . 履歴)。")
(defvar agent-desk--opened nil "履歴で開いている返事の時刻。")
(defvar agent-desk--answered nil "最後に選択肢を答えた時刻。")
(defvar agent-desk--jump nil "次に描くとき、画面の末尾へ移るか。")
(defvar agent-desk--timer nil)
(defvar agent-desk--spin-timer nil)
(defvar agent-desk--fetch-timer nil)
(defvar agent-desk--frame-count 0)
(defvar agent-desk--refreshing nil "一覧を取っている途中か。")
(defvar agent-desk--screening nil "画面を取っている途中のカードの名前。")
(defvar agent-desk--starting nil "サーバーを起動している途中か。")
(defvar agent-desk--windows nil "今のフレームに開いたときの、元の窓の並び。")

(defun agent-desk--key (card)
  "CARD の名前。"
  (concat (alist-get 'session card) " " (alist-get 'pane card)))

(defun agent-desk--find (key)
  "KEY のカード。"
  (and key (seq-find (lambda (card) (equal key (agent-desk--key card))) agent-desk--cards)))

(defun agent-desk--current ()
  "選んでいるカード。無ければ nil。"
  (agent-desk--find agent-desk--selected))

(defun agent-desk--current-or-error ()
  "選んでいるカード。無ければエラー。"
  (or (agent-desk--current) (user-error "エージェントが選ばれていません")))

(defun agent-desk--state (card)
  "CARD の状態。知らない状態は `unknown'。"
  (let ((state (intern (or (alist-get 'state card) "unknown"))))
    (if (assq state agent-desk--states) state 'unknown)))

(defun agent-desk--waiting-p (card)
  "CARD が本人の返事を待っているか。"
  (memq (agent-desk--state card) '(asking permission)))

(defun agent-desk--sort (cards)
  "CARDS を、返事待ちが上に来る順に並べる。"
  (let ((rank (lambda (card) (nth 4 (assq (agent-desk--state card) agent-desk--states)))))
    (sort (copy-sequence cards)
          (lambda (a b)
            (let ((x (funcall rank a)) (y (funcall rank b)))
              (if (= x y) (string< (agent-desk--key a) (agent-desk--key b)) (< x y)))))))

;;; 通信（127.0.0.1 だけ。url.el は使わない：クッキーや代理サーバーの設定に左右されないように）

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
    (setq timer (run-at-time 45 nil (lambda () (funcall finish "返事がありません（45秒）"))))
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
  (let ((fail (or fail (lambda (reason) (message "agent-desk: %s" reason)))))
    (if (null agent-desk--token)
        (agent-desk--fetch-token (lambda () (agent-desk--api path body ok fail t)) fail)
      (agent-desk--http
       (if body "POST" "GET") path (and body (agent-desk--bytes body))
       (lambda (status text)
         (let ((data (and status (agent-desk--json text))))
           (cond ((null status)
                  (setq agent-desk--link 'down)
                  (funcall fail text))
                 ((and (= status 403) (not retried)) ; 断られただけで、打ち込まれてはいない
                  (setq agent-desk--token nil)
                  (agent-desk--api path body ok fail t))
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

(defun agent-desk--right (text)
  "TEXT を窓の右端にそろえる。"
  (concat (propertize " " 'display `(space :align-to (- right ,(1+ (string-width text))))) text))

(defvar agent-desk--line-width nil "罫線1文字の桁数。")

(defun agent-desk--line-width ()
  "罫線1文字の桁数。
日本語の設定では `char-width' が 2 と答えるが、字の幅はフォントで決まるので、画面で測る。"
  (or agent-desk--line-width
      (if-let* ((window (and (display-graphic-p) (get-buffer-window agent-desk--view-name 'visible))))
          (setq agent-desk--line-width
                (with-selected-window window
                  (max 1 (round (string-pixel-width (make-string 10 ?─)) (string-pixel-width (make-string 10 ?x))))))
        (char-width ?─))))

(defun agent-desk--rule (title width &optional face)
  "TITLE つきの、WIDTH 桁の罫線。"
  (let* ((face (or face 'agent-desk-rule))
         (label (if (string-empty-p title) "" (format "[ %s ]" title)))
         (rest (max 0 (/ (- width 3 (* 2 (agent-desk--line-width)) (string-width label)) (agent-desk--line-width)))))
    (concat (agent-desk--face "──" face) (agent-desk--face label face 'bold)
            (agent-desk--face (make-string rest ?─) face) "\n")))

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
             (aref agent-desk--spinner (% agent-desk--frame-count (length agent-desk--spinner)))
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

(defun agent-desk--node (card label stem width)
  "ツリーの CARD の2行。LABEL は名前、STEM は枝の線、WIDTH は桁数。"
  (let* ((key (agent-desk--key card)) (chosen (equal key agent-desk--selected))
         (state (agent-desk--state card)) (info (assq state agent-desk--states))
         (edge (if chosen (agent-desk--face "▌" 'agent-desk-green) " "))
         (note (cond ((agent-desk--quitting (alist-get 'session card)) "終了中")
                     ((agent-desk--waiting-p card) (concat (nth 1 info) " " (agent-desk--elapsed (alist-get 'since card))))
                     (t (agent-desk--elapsed (alist-get 'since card)))))
         (room (- width (length stem) (string-width note) 6))
         (text (concat edge (agent-desk--face stem 'agent-desk-rule) (agent-desk--mark card) " "
                       (agent-desk--face (agent-desk--cut label room) (if chosen 'agent-desk-bright 'default))
                       (agent-desk--right (agent-desk--face note (if (agent-desk--waiting-p card) 'agent-desk-amber 'agent-desk-dim)))
                       "\n" edge (agent-desk--face (if (string-prefix-p "├" stem) "│  " (make-string (length stem) ?\s)) 'agent-desk-rule)
                       "  " (agent-desk--face (agent-desk--cut (agent-desk--now-line card) (- width (length stem) 5)) 'agent-desk-dim)
                       "\n")))
    (when chosen (add-face-text-property 0 (length text) 'agent-desk-selected t text))
    (propertize text 'agent-desk-key key 'mouse-face 'agent-desk-selected)))

(defun agent-desk--tree-text (width)
  "ツリーの中身（WIDTH 桁）。"
  (let* ((cards agent-desk--cards) (sessions (seq-uniq (mapcar (lambda (c) (alist-get 'session c)) cards)))
         (waiting (seq-count #'agent-desk--waiting-p cards)))
    (concat
     (agent-desk--face " AGENT" 'agent-desk-logo) (agent-desk--face "//" 'agent-desk-logo 'agent-desk-magenta)
     (agent-desk--face "DESK" 'agent-desk-logo) "\n"
     (agent-desk--face (format " %s@localhost:%d " (user-login-name) agent-desk-port) 'agent-desk-dim)
     (pcase agent-desk--link
       ('up (agent-desk--face "[LINK]" 'agent-desk-green))
       ('down (agent-desk--face "[NO CARRIER]" 'agent-desk-red))
       (_ (agent-desk--face "[DIALING]" 'agent-desk-amber)))
     "\n\n "
     ;; エージェント1つにつき1つの升
     (mapconcat (lambda (card) (agent-desk--face "■" (nth 3 (assq (agent-desk--state card) agent-desk--states)))) cards " ")
     (agent-desk--right (concat (agent-desk--face (format "%d 件" (length cards)) 'agent-desk-dim)
                                (and (> waiting 0) (agent-desk--face (format " / 返事待ち %d" waiting) 'agent-desk-amber))))
     "\n" (agent-desk--rule "AGENTS" width)
     (if (and (null cards) (eq agent-desk--link 'up))
         (agent-desk--face " 動いているエージェントはありません\n" 'agent-desk-dim)
       (mapconcat
        (lambda (session)
          (let* ((group (seq-filter (lambda (c) (equal session (alist-get 'session c))) cards)) (last (car (last group))))
            (if (cdr group)
                (concat "  " (agent-desk--face session 'agent-desk-bright) "\n"
                        (mapconcat (lambda (card)
                                     (agent-desk--node card (format "%s %s" (alist-get 'agent card)
                                                                    (string-replace "terminal_" "#" (alist-get 'pane card)))
                                                       (if (eq card last) "└─ " "├─ ") width))
                                   group))
              (agent-desk--node last (concat session (unless (equal (alist-get 'agent last) "claude")
                                                       (format "（%s）" (alist-get 'agent last))))
                                "" width))))
        sessions))
     (agent-desk--rule "" width) " " (agent-desk--key-label "?" "キーの一覧"))))

(defun agent-desk--goto-selected ()
  "ツリーで、選んでいるカードの行に移る。"
  (goto-char (point-min))
  (when-let* ((found (and agent-desk--selected
                          (text-property-search-forward 'agent-desk-key agent-desk--selected #'equal))))
    (goto-char (prop-match-beginning found))))

(defun agent-desk--paint-tree ()
  "ツリーを描く。"
  (when-let* ((buffer (get-buffer agent-desk--tree-name)))
    (with-current-buffer buffer
      (when (agent-desk--replace (agent-desk--tree-text (agent-desk--width buffer agent-desk-tree-width)))
        (agent-desk--goto-selected)
        (dolist (window (get-buffer-window-list buffer nil t)) (set-window-point window (point)))))))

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
                 (agent-desk--key-label "k" "キーをそのまま届けて答える") "\n"))))))

(defun agent-desk--panel (card width)
  "CARD の題名・場所・今していること・待っている質問（WIDTH 桁）。"
  (let* ((line (lambda (name text &optional face)
                 (if (string-empty-p (or text "")) ""
                   (concat (agent-desk--face (format " %-5s " name) 'agent-desk-dim) (agent-desk--under text (or face 'default)) "\n"))))
         (state (agent-desk--state card)) (quit (alist-get (intern (alist-get 'session card)) agent-desk--quits)))
    (concat
     (agent-desk--rule "STATUS" width)
     (funcall line "TITLE" (alist-get 'title card) 'agent-desk-bright)
     (funcall line "PATH" (concat (alist-get 'place card)
                                  (unless (string-empty-p (or (alist-get 'model card) ""))
                                    (concat "  ·  " (string-remove-prefix "claude-" (alist-get 'model card))))))
     (pcase state
       ('working (funcall line "EXEC" (agent-desk--cut (agent-desk--now-line card) (* 2 width)) 'agent-desk-cyan))
       ('error (funcall line "ERROR" (agent-desk--cut (agent-desk--one-line (alist-get 'last card)) 400) 'agent-desk-red))
       ('done (funcall line "LAST" (agent-desk--cut (agent-desk--rich (agent-desk--one-line (alist-get 'last card))) 400) 'agent-desk-green)))
     (when quit
       (let ((problem (or (alist-get 'error quit) "")))
         (if (string-empty-p problem) (funcall line "QUIT" (alist-get 'step quit) 'agent-desk-amber)
           (funcall line "QUIT" (concat "終えられませんでした：" problem) 'agent-desk-red))))
     (agent-desk--ask-text card width))))

(defun agent-desk--turn-text (turn width)
  "履歴の TURN（WIDTH 桁）。"
  (let* ((stamp (alist-get 't turn)) (answer (or (alist-get 'answer turn) "")) (open (member stamp agent-desk--opened))
         (first (or (seq-find (lambda (l) (not (string-blank-p l))) (split-string answer "\n")) ""))
         (tools (mapconcat (pcase-lambda (`(,name . ,n)) (if (> n 1) (format "%s×%d" name n) (symbol-name name)))
                           (alist-get 'tools turn) "  ")))
    (propertize
     (concat
      (agent-desk--face (format "\n[%s] " (agent-desk--time stamp)) 'agent-desk-dim)
      (agent-desk--face "$ " 'agent-desk-magenta)
      (propertize (agent-desk--face (agent-desk--indent (agent-desk--cut (alist-get 'prompt turn) (if open 4000 600))) 'agent-desk-bright)
                  'wrap-prefix "    ") "\n"
      (if (string-empty-p tools) "" (propertize (agent-desk--face (concat "    " tools "\n") 'agent-desk-cyan) 'wrap-prefix "    "))
      (cond ((string-empty-p answer) "")
            (open (concat (agent-desk--face "  ▾ " 'agent-desk-green)
                          (propertize (agent-desk--indent (agent-desk--rich answer)) 'wrap-prefix "    ") "\n"))
            (t (concat (agent-desk--face "  ▸ " 'agent-desk-green) (agent-desk--cut (agent-desk--rich first) (- width 8)) "\n"))))
     'agent-desk-turn stamp)))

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
                                                      'agent-desk-worklog name 'mouse-face 'agent-desk-selected)))
                            logs)
                 "\n"))
       (agent-desk--rule "HISTORY" width)
       (if turns (mapconcat (lambda (turn) (agent-desk--turn-text turn width)) turns)
         (agent-desk--face " 会話がまだないか、記録の新しいところ（末尾 4MB）に頼んだことがありません\n" 'agent-desk-dim))))))

(defun agent-desk--view-text (width)
  "右の表示の中身（WIDTH 桁）。"
  (let ((card (agent-desk--current)))
    (cond
     ((and (null card) (eq agent-desk--link 'up))
      (agent-desk--face (if agent-desk--selected "\n このセッションはもうありません。左から選んでください。"
                          "\n 動いているエージェントはありません。")
                        'agent-desk-dim))
     ((or (null card) (eq agent-desk--link 'down))
      (concat "\n" (agent-desk--face (format " > connect 127.0.0.1:%d\n" agent-desk-port) 'agent-desk-dim)
              (if agent-desk--starting
                  (agent-desk--face (format " > %s start\n   サーバーを起動しています…\n" (abbreviate-file-name agent-desk-command)) 'agent-desk-amber)
                (if (eq agent-desk--link 'down)
                    (concat (agent-desk--face (format " > NO CARRIER  %s\n\n " agent-desk--problem) 'agent-desk-red)
                            (agent-desk--key-label "g" "サーバーを起動してつなぎ直す"))
                  (agent-desk--face " > dialing…\n" 'agent-desk-amber)))))
     ((eq agent-desk--tab 'history)
      (concat (agent-desk--panel card width) (agent-desk--history-text width)))
     (t (concat (if (equal (car agent-desk--screen) agent-desk--selected) (agent-desk--screen-text (cdr agent-desk--screen))
                  (agent-desk--face " 画面を読んでいます…" 'agent-desk-dim))
                "\n" (string-trim-right (agent-desk--panel card width) "\n"))))))

(defun agent-desk--header (tab)
  "右の窓の上の帯。TAB は出しているもの。"
  (let* ((card (agent-desk--current)) (info (and card (assq (agent-desk--state card) agent-desk--states))))
    (concat
     (if card (concat (agent-desk--face (format " %s " (nth 2 info)) (nth 3 info) '(:inverse-video t :weight bold)) " "
                      (agent-desk--face (alist-get 'session card) 'agent-desk-bright)
                      (agent-desk--face (format "  %s %s" (nth 1 info) (agent-desk--elapsed (alist-get 'since card))) (nth 3 info)))
       (agent-desk--face " ---- " 'agent-desk-dim))
     (when (bound-and-true-p agent-desk-keys-mode) (agent-desk--face "  <KEYS LIVE: C-g で戻る> " 'agent-desk-ask-key))
     (agent-desk--right
      (mapconcat (pcase-lambda (`(,name ,key ,label))
                   (if (eq name tab) (agent-desk--face (format " %s " label) 'agent-desk-key)
                     (agent-desk--face (format " %s:%s " key label) 'agent-desk-dim)))
                 '((screen "s" "SCREEN") (history "h" "HISTORY") (diff "d" "DIFF")))))))

(defun agent-desk--to-end (window)
  "WINDOW の末尾を下端に合わせる。"
  (with-selected-window window
    (goto-char (point-max))
    (recenter -1)))

(defun agent-desk--paint-view ()
  "右の表示を描く。末尾を見ていれば末尾を追い、そうでなければ見ている行を保つ。"
  (when-let* ((buffer (get-buffer agent-desk--view-name)))
    (with-current-buffer buffer
      (setq header-line-format (string-replace "%" "%%" (agent-desk--header agent-desk--tab)))
      (unless (and mark-active (eq buffer (window-buffer (selected-window)))) ; 写し取っている途中は動かさない
        (let* ((jump agent-desk--jump) (follow (eq agent-desk--tab 'screen))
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

(defun agent-desk--paint ()
  "両方描く。"
  (agent-desk--paint-tree)
  (agent-desk--paint-view))

;;; 取り直し

(defun agent-desk--visible-p ()
  "agent-desk のどれかの窓が見えているか。"
  (or (get-buffer-window agent-desk--tree-name 'visible) (get-buffer-window agent-desk--view-name 'visible)))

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
         (when (equal key agent-desk--selected)
           (unless (equal key (car agent-desk--screen)) (when (eq agent-desk--tab 'screen) (setq agent-desk--jump t)))
           (setq agent-desk--screen (cons key (alist-get 'screen data))
                 agent-desk--options (cons key (alist-get 'options data)))
           (agent-desk--paint-view)))
       (lambda (_reason) (funcall end))))))

(defun agent-desk--load-history ()
  "選んでいるカードの履歴を取り直す。"
  (when-let* ((card (agent-desk--current)) (key (agent-desk--key card)))
    (agent-desk--api (concat "/api/history?" (agent-desk--query card)) nil
                     (lambda (data)
                       (when (equal key agent-desk--selected)
                         (setq agent-desk--history (cons key data))
                         (agent-desk--paint-view))))))

(defun agent-desk--load-body ()
  "右の表示の中身を取り直す。"
  (agent-desk--load-screen)
  (when (eq agent-desk--tab 'history) (agent-desk--load-history)))

(defun agent-desk--refresh (&optional start)
  "一覧を取り直す。つながらず、START が non-nil ならサーバーを起動する。"
  (unless agent-desk--refreshing
    (setq agent-desk--refreshing t)
    (agent-desk--api
     "/api/sessions" nil
     (lambda (data)
       (setq agent-desk--refreshing nil agent-desk--starting nil)
       (let* ((before (agent-desk--current)) after)
         (setq agent-desk--offset (- (float-time) (or (alist-get 'now data) (float-time)))
               agent-desk--quits (alist-get 'quits data)
               agent-desk--cards (agent-desk--sort (alist-get 'cards data)))
         (unless agent-desk--selected
           (when agent-desk--cards (setq agent-desk--selected (agent-desk--key (car agent-desk--cards)))))
         (setq after (agent-desk--current))
         (agent-desk--paint)
         (agent-desk--load-screen)
         (when (and after (eq agent-desk--tab 'history)
                    (not (and before (equal (agent-desk--state before) (agent-desk--state after)))))
           (agent-desk--load-history))))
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
  "見えている間だけ取り直す（見えていなければ、サーバーが自分で止まれるように黙る）。"
  (cond ((not (or (get-buffer agent-desk--tree-name) (get-buffer agent-desk--view-name))) (agent-desk--stop-timers))
        ((and (agent-desk--visible-p) (not agent-desk--starting)) (agent-desk--refresh))))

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

(defun agent-desk--select (key)
  "KEY のカードを選ぶ。"
  (unless (equal key agent-desk--selected)
    (when-let* ((view (get-buffer agent-desk--view-name)))
      (with-current-buffer view (when (bound-and-true-p agent-desk-keys-mode) (agent-desk-keys-mode -1))))
    (setq agent-desk--selected key agent-desk--jump t agent-desk--answered nil)
    (agent-desk--show-view)
    (agent-desk--paint)
    ;; 続けて動かしている間は取りに行かない
    (when agent-desk--fetch-timer (cancel-timer agent-desk--fetch-timer))
    (setq agent-desk--fetch-timer (run-at-time 0.12 nil #'agent-desk--load-body))))

(defun agent-desk--follow-point ()
  "ツリーのカーソルがあるカードを選ぶ。"
  (when-let* ((key (get-text-property (point) 'agent-desk-key))) (agent-desk--select key)))

;;; 操作

(defun agent-desk-next (&optional n)
  "N 個下のエージェントを選ぶ。"
  (interactive "p")
  (let* ((keys (mapcar #'agent-desk--key agent-desk--cards)) (at (seq-position keys agent-desk--selected)))
    (when keys
      (agent-desk--select (nth (if at (max 0 (min (1- (length keys)) (+ at (or n 1)))) 0) keys)))))

(defun agent-desk-previous (&optional n)
  "N 個上のエージェントを選ぶ。"
  (interactive "p")
  (agent-desk-next (- (or n 1))))

(defun agent-desk-next-waiting ()
  "返事を待っている次のエージェントを選ぶ。"
  (interactive)
  (let* ((keys (mapcar #'agent-desk--key (seq-filter #'agent-desk--waiting-p agent-desk--cards)))
         (rest (cdr (member agent-desk--selected keys))))
    (if keys (agent-desk--select (or (car rest) (car keys))) (message "返事を待っているエージェントはありません"))))

(defun agent-desk--set-tab (tab)
  "右に TAB を出す。"
  (setq agent-desk--tab tab agent-desk--jump t)
  (agent-desk--show-view)
  (agent-desk--paint-view)
  (agent-desk--load-body))

(defun agent-desk-screen ()
  "今の画面を出す。"
  (interactive)
  (agent-desk--set-tab 'screen))

(defun agent-desk-history ()
  "履歴を出す。"
  (interactive)
  (agent-desk--set-tab 'history))

(defun agent-desk-visit ()
  "右の窓へ移る。"
  (interactive)
  (when-let* ((window (agent-desk--main-window))) (select-window window)))

(defun agent-desk-refresh ()
  "取り直す。サーバーが止まっていれば起動する。"
  (interactive)
  (agent-desk--refresh t)
  (when (eq agent-desk--tab 'history) (agent-desk--load-history)))

(defun agent-desk-answer (n)
  "待っている質問か許可に、番号 N（文字列）で答える。"
  (interactive (list (char-to-string (event-basic-type last-command-event))))
  (let ((card (agent-desk--current-or-error)))
    (cond ((not (agent-desk--waiting-p card)) (user-error "質問も許可も待っていません（キーをそのまま送るなら k）"))
          ((not (assoc n (agent-desk--choices card))) (user-error "%s 番の選択肢は読み取れていません（キーをそのまま送るなら k）" n))
          ;; 続けて押した2つめが、次の画面の答えにならないように
          ((and agent-desk--answered (< (- (float-time) agent-desk--answered) 1.5)) (user-error "いま答えたところです"))
          (t (setq agent-desk--answered (float-time))
             (agent-desk--api "/api/key" (cons (cons 'key n) (agent-desk--target card))
                              (lambda (_) (message "[%s] %s と答えました" (alist-get 'session card) n) (agent-desk--soon)))))))

(defun agent-desk-interrupt ()
  "選んでいるエージェントに Esc を送る（中断）。"
  (interactive)
  (let ((card (agent-desk--current-or-error)))
    (agent-desk--api "/api/key" (cons '(key . "esc") (agent-desk--target card))
                     (lambda (_) (message "[%s] Esc を送りました" (alist-get 'session card)) (agent-desk--soon)))))

(defun agent-desk-act-at-point ()
  "カーソルのところの選択肢・作業ログ・返事を開く。"
  (interactive)
  (let ((answer (get-text-property (point) 'agent-desk-answer)) (log (get-text-property (point) 'agent-desk-worklog))
        (turn (get-text-property (point) 'agent-desk-turn)))
    (cond (answer (agent-desk-answer answer))
          (log (agent-desk--open-worklog log))
          (turn (setq agent-desk--opened (if (member turn agent-desk--opened) (remove turn agent-desk--opened)
                                           (cons turn agent-desk--opened)))
                (agent-desk--paint-view)))))

(defun agent-desk-mouse-act (event)
  "EVENT で押したところを開く。"
  (interactive "e")
  (mouse-set-point event)
  (agent-desk-act-at-point))

(defun agent-desk--open-worklog (name)
  "作業ログ NAME を開く。"
  (let ((card (agent-desk--current-or-error)))
    (agent-desk--api
     (format "/api/worklog?%s&name=%s" (agent-desk--query card) (url-hexify-string name)) nil
     (lambda (data)
       (let ((buffer (get-buffer-create "*desk:worklog*")))
         (with-current-buffer buffer
           (agent-desk-text-mode)
           (setq header-line-format (format " WORKLOG  %s  %s   q で閉じる" (alist-get 'session card) name))
           (let ((inhibit-read-only t))
             (erase-buffer)
             (insert (agent-desk--rich (or (alist-get 'text data) ""))))
           (goto-char (point-min)))
         (when-let* ((window (agent-desk--main-window))) (select-window window))
         (pop-to-buffer buffer '((display-buffer-below-selected) (window-height . 0.6))))))))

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
  "ブラウザの画面を開く（会話・状況・新しい作業・終える・Claude の設定はこちら）。"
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
              (and (eq (buffer-local-value 'major-mode buffer) 'agent-desk-reply-mode)
                   (with-current-buffer buffer (string-blank-p (buffer-string)))))
      (kill-buffer buffer))))

(defun agent-desk-help ()
  "キーの一覧を出す。"
  (interactive)
  (message "%s" (concat "n/p 選ぶ  N 次の返事待ち  RET 右へ・開く  s 画面  h 履歴  d 変更\n"
                        "r 返事を書く  1-9 選択肢に答える  k キーをそのまま届ける  i 中断(Esc)\n"
                        "g 取り直す・起動  w 折り返し  z zellij-send の黒板  o ブラウザ  q 閉じる\n"
                        "変更の中: m 行にメモ  C-c C-c 返事にまとめる  RET ファイルを開く  s 戻る")))

;;; キーをそのまま届ける

(defvar agent-desk--key-queue nil "送るのを待っている (カード . キー)。")
(defvar agent-desk--key-sending nil "キーを送っている途中か。")

(defun agent-desk--pump-keys ()
  "待っているキーを、押した順に1つずつ送る。"
  (when (and agent-desk--key-queue (not agent-desk--key-sending))
    (setq agent-desk--key-sending t)
    (pcase-let ((`(,card . ,key) (pop agent-desk--key-queue)))
      (agent-desk--api "/api/key" (cons (cons 'key key) (agent-desk--target card))
                       (lambda (_)
                         (setq agent-desk--key-sending nil)
                         (if agent-desk--key-queue (agent-desk--pump-keys) (agent-desk--soon)))
                       (lambda (reason)
                         (setq agent-desk--key-sending nil agent-desk--key-queue nil) ; 途中が抜けたまま続けない
                         (message "agent-desk: %s" reason))))))

(defun agent-desk--pass (key)
  "KEY を選んでいるペインに届けるコマンド。"
  (lambda ()
    (interactive)
    (setq agent-desk--key-queue (append agent-desk--key-queue (list (cons (agent-desk--current-or-error) key))))
    (agent-desk--pump-keys)))

(defvar agent-desk-keys-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [remap self-insert-command] #'undefined)
    (suppress-keymap map)
    (pcase-dolist (`(,key . ,name) '(("<up>" . "up") ("<down>" . "down") ("RET" . "enter") ("<return>" . "enter")
                                     ("TAB" . "tab") ("<tab>" . "tab") ("SPC" . "space") ("<escape>" . "esc")))
      (define-key map (kbd key) (agent-desk--pass name)))
    (dotimes (i 9) (define-key map (number-to-string (1+ i)) (agent-desk--pass (number-to-string (1+ i)))))
    (dolist (letter (append "nprshdgikwzoqN?" nil)) (define-key map (char-to-string letter) #'agent-desk-keys-hint))
    (define-key map (kbd "C-g") #'agent-desk-keys-off)
    map)
  "キーをそのまま届けている間のキー。")

(define-minor-mode agent-desk-keys-mode
  "↑ ↓ Enter Tab Space Esc と 1〜9 を、選んでいるペインにそのまま届ける。\\`C-g' で戻る。"
  :keymap agent-desk-keys-mode-map
  (setq header-line-format (string-replace "%" "%%" (agent-desk--header agent-desk--tab))))

(defun agent-desk-keys-hint ()
  "届けられないキーだと知らせる。"
  (interactive)
  (message "届くのは ↑ ↓ Enter Tab Space Esc 1〜9 だけです。C-g で戻ります"))

(defun agent-desk-keys-off ()
  "キーをそのまま届けるのをやめる。"
  (interactive)
  (agent-desk-keys-mode -1)
  (message "キーを届けるのをやめました"))

(defun agent-desk-keys ()
  "右の窓に移り、キーをそのまま届ける。"
  (interactive)
  (agent-desk--current-or-error)
  (unless (and (eq agent-desk--tab 'screen) (get-buffer-window agent-desk--view-name 'visible)) (agent-desk-screen))
  (agent-desk-visit)
  (agent-desk-keys-mode 1))

;;; 返事

(defvar-local agent-desk--card nil "このバッファが相手にするカード。")
(defvar-local agent-desk--sending nil "送っている途中か。")

(defvar agent-desk-reply-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'agent-desk-reply-send)
    (define-key map (kbd "S-<return>") #'agent-desk-reply-send)
    (define-key map (kbd "s-<return>") #'agent-desk-reply-send)
    (define-key map (kbd "C-c C-k") #'agent-desk-reply-close)
    map)
  "返事を書くバッファのキー。")

(define-derived-mode agent-desk-reply-mode text-mode "Desk-Reply"
  "返事を書く。閉じても書きかけは残る。"
  (agent-desk--dress)
  (setq-local word-wrap t truncate-lines nil))

(defun agent-desk--open-reply (card &optional text)
  "CARD への返事を書くバッファを開く。TEXT があれば末尾に足す。"
  (let* ((session (alist-get 'session card)) (main (agent-desk--main-window))
         (buffer (get-buffer-create (format "*desk:reply %s*" (agent-desk--key card)))))
    (with-current-buffer buffer
      (unless (eq major-mode 'agent-desk-reply-mode) (agent-desk-reply-mode))
      (setq agent-desk--card card
            header-line-format (concat (agent-desk--face " TRANSMIT " 'agent-desk-key) (agent-desk--face (concat " → " (string-replace "%" "%%" session)) 'agent-desk-bright)
                                       (agent-desk--face "   C-c C-c / S-RET 送る   C-c C-k 閉じる（書きかけは残る）" 'agent-desk-dim)))
      (when text
        (goto-char (point-max))
        (unless (bolp) (insert "\n"))
        (insert text)))
    (when main (select-window main))
    (select-window (or (get-buffer-window buffer)
                       (display-buffer buffer '((display-buffer-below-selected) (window-height . 10)))))
    (goto-char (point-max))
    (when-let* ((view (get-buffer-window agent-desk--view-name))) ; 窓が縮んだ分、末尾を合わせ直す
      (when (eq agent-desk--tab 'screen) (agent-desk--to-end view)))))

(defun agent-desk-reply ()
  "選んでいるエージェントへの返事を書く。"
  (interactive)
  (agent-desk--open-reply (agent-desk--current-or-error)))

(defun agent-desk--close-reply-window (buffer)
  "BUFFER の窓を閉じ、ツリーへ戻る。"
  (when-let* ((window (get-buffer-window buffer 'visible)))
    (if (eq window (frame-root-window window)) (switch-to-prev-buffer window) (delete-window window)))
  (when-let* ((tree (get-buffer-window agent-desk--tree-name))) (select-window tree)))

(defun agent-desk-reply-close ()
  "返事の窓を閉じる。書きかけは残る。"
  (interactive)
  (agent-desk--close-reply-window (current-buffer)))

(defun agent-desk-reply-send ()
  "書いた文を送る。送れなかったら文は残す。"
  (interactive)
  (let* ((buffer (current-buffer)) (text (string-trim (buffer-substring-no-properties (point-min) (point-max))))
         (tick (buffer-chars-modified-tick)) (session (alist-get 'session agent-desk--card))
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
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq agent-desk--sending nil)
             (when (= tick (buffer-chars-modified-tick)) ; 送っている間に書き足した文は消さない
               (erase-buffer)
               (agent-desk--close-reply-window buffer))))
         (message "[%s] 送りました" session)
         (agent-desk--soon))
       (lambda (reason)
         (when (buffer-live-p buffer) (with-current-buffer buffer (setq agent-desk--sending nil)))
         (message "[%s] 送れませんでした（文は残っています）：%s" session reason))))))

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
    (define-key map "s" #'agent-desk-screen)
    (define-key map "h" #'agent-desk-history)
    (define-key map "r" #'agent-desk-reply)
    (define-key map "q" #'agent-desk-screen)
    (define-key map "?" #'agent-desk-help)
    (define-key map (kbd "C-c C-c") #'agent-desk-diff-compose)
    map)
  "変更を見るバッファのキー。")

(define-derived-mode agent-desk-diff-mode diff-mode "Desk-Diff"
  "セッションの作業フォルダの変更を見て、行にメモを付ける（読むだけ）。"
  (agent-desk--dress)
  (pcase-dolist (`(,face . ,spec)
                 '((diff-added :background "#062a18" :foreground "#4dffa6" :extend t) (diff-removed :background "#2c0b14" :foreground "#ff7088" :extend t)
                   (diff-indicator-added :background "#062a18" :foreground "#00ff88") (diff-indicator-removed :background "#2c0b14" :foreground "#ff4060")
                   (diff-refine-added :background "#0b5a34" :foreground "#e6fff0") (diff-refine-removed :background "#6b1428" :foreground "#ffe6ea")
                   (diff-context :foreground "#6fae88") (diff-header :foreground "#3f7a5a") (diff-file-header :foreground "#3f7a5a")
                   (diff-hunk-header :foreground "#00e5ff" :background "#0a1a1c" :extend t) (diff-function :foreground "#3f7a5a")))
    (apply #'face-remap-set-base face spec))
  (setq-local diff-font-lock-syntax nil ; ふだんのテーマの文字色は、この地の色では読めない
              truncate-lines t
              ;; diff-mode は読み取り専用のとき自分のキーを優先させるので、こちらに差し替える
              minor-mode-overriding-map-alist (list (cons 'buffer-read-only agent-desk-diff-mode-map)))
  (setq buffer-read-only t))

(defun agent-desk-diff ()
  "選んでいるセッションの作業フォルダの変更を見る。"
  (interactive)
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
             (when root (setq default-directory (file-name-as-directory root)))
             (remove-overlays)
             (erase-buffer)
             (insert (cond ((alist-get 'error data) (concat (alist-get 'error data) "\n"))
                           ((null files) "変更はありません（最後の commit から変わっていない）\n")
                           (t (agent-desk--diff-text files))))
             (agent-desk--decorate-diff)
             (mapc #'agent-desk--show-note agent-desk--notes)
             (set-buffer-modified-p nil)
             (goto-char (point-min))
             (forward-line (1- line))
             (dolist (window (get-buffer-window-list buffer nil t)) (set-window-point window (point))))))))))

(defun agent-desk--decorate-diff ()
  "ファイルごとの見出しに札を出す。"
  (save-excursion
    (goto-char (point-min))
    (while-let ((found (text-property-search-forward 'agent-desk-banner)))
      (overlay-put (make-overlay (prop-match-beginning found) (prop-match-end found)) 'display (prop-match-value found)))))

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

;;; モード

(defvar agent-desk-common-map
  (let ((map (make-sparse-keymap)))
    (suppress-keymap map)
    (pcase-dolist (`(,key . ,command)
                   '(("n" . agent-desk-next) ("p" . agent-desk-previous) ("N" . agent-desk-next-waiting)
                     ("s" . agent-desk-screen) ("h" . agent-desk-history) ("d" . agent-desk-diff)
                     ("r" . agent-desk-reply) ("i" . agent-desk-interrupt) ("k" . agent-desk-keys) ("g" . agent-desk-refresh)
                     ("w" . agent-desk-toggle-wrap) ("z" . agent-desk-zellij-send) ("o" . agent-desk-browse)
                     ("q" . agent-desk-quit) ("?" . agent-desk-help)))
      (define-key map key command))
    (dotimes (i 9) (define-key map (number-to-string (1+ i)) #'agent-desk-answer))
    map)
  "ツリーと右の表示に共通のキー。")

(defvar agent-desk-tree-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map agent-desk-common-map)
    (define-key map [remap next-line] #'agent-desk-next)
    (define-key map [remap previous-line] #'agent-desk-previous)
    (define-key map (kbd "RET") #'agent-desk-visit)
    (define-key map (kbd "SPC") #'scroll-other-window)
    (define-key map (kbd "S-SPC") #'scroll-other-window-down)
    map)
  "ツリーのキー。")

(defvar agent-desk-view-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map agent-desk-common-map)
    (define-key map (kbd "RET") #'agent-desk-act-at-point)
    (define-key map (kbd "TAB") #'agent-desk-act-at-point)
    (define-key map [mouse-1] #'agent-desk-mouse-act)
    (define-key map (kbd "SPC") #'scroll-up-command)
    (define-key map (kbd "S-SPC") #'scroll-down-command)
    map)
  "右の表示のキー。")

(define-derived-mode agent-desk-tree-mode special-mode "Desk-Tree"
  "エージェントのツリー。カーソルを動かすと、右がそのエージェントになる。"
  (agent-desk--dress)
  (setq-local truncate-lines t cursor-type nil)
  (add-hook 'post-command-hook #'agent-desk--follow-point nil t))

(define-derived-mode agent-desk-view-mode special-mode "Desk"
  "選んだエージェントの画面と履歴。"
  (agent-desk--dress)
  (setq-local truncate-lines nil word-wrap nil scroll-conservatively 101 cursor-type 'bar))

(define-derived-mode agent-desk-text-mode special-mode "Desk-Text"
  "作業ログを読む。"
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
                             (background-color . ,agent-desk--bg) (foreground-color . ,agent-desk--fg) (cursor-color . "#00ff88")
                             (tab-bar-lines . 0) (tool-bar-lines . 0) (vertical-scroll-bars . nil) (internal-border-width . 10)
                             (ns-appearance . dark) (ns-transparent-titlebar . t)))))
    (when (and agent-desk-font (find-font (font-spec :family agent-desk-font) frame))
      (set-face-attribute 'default frame :family agent-desk-font :weight 'regular)
      (set-frame-size frame (car agent-desk-frame-size) (cdr agent-desk-frame-size)))
    (dolist (face '(fringe internal-border)) (when (facep face) (set-face-background face agent-desk--bg frame)))
    (set-face-attribute 'vertical-border frame :foreground "#1c4a34" :background agent-desk--bg)
    (set-face-attribute 'minibuffer-prompt frame :foreground "#00ff88" :background agent-desk--bg)
    frame))

;;;###autoload
(defun agent-desk ()
  "エージェントを1画面で見て返事をする。もう開いていれば、そこへ移る。"
  (interactive)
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
