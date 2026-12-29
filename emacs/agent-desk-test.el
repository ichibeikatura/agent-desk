;;; agent-desk-test.el --- agent-desk.el のテスト  -*- lexical-binding: t; -*-

;;; Commentary:

;; `make' で走る。zellij も本物のサーバーも使わない（通信は、この中で立てる小さなサーバーで確かめる）。

;;; Code:

(require 'ert)
(require 'agent-desk)

(defun agent-desk-test--card (session state &rest more)
  "SESSION と STATE のカード。MORE は足す項目。"
  (append more `((session . ,session) (pane . "terminal_1") (state . ,state) (since . 0))))

(defmacro agent-desk-test--with-server (replies &rest body)
  "REPLIES（受け取った文 → 返す (番号 . 本文)。nil なら黙って切る）で答えるサーバーを立てて BODY を行う。"
  (declare (indent 1))
  `(let* ((asked nil)
          (server (make-network-process
                   :name "desk-test" :server t :host "127.0.0.1" :service t :family 'ipv4 :coding 'binary :noquery t
                   :filter (lambda (proc text)
                             (let ((got (concat (process-get proc 'got) text)))
                               (process-put proc 'got got)
                               (when (string-match "\r\n\r\n\\(\\(?:.\\|\n\\)*\\)" got)
                                 (let ((body (match-string 1 got)))
                                   (when (or (not (string-match "Content-Length: \\([0-9]+\\)" got))
                                             (= (string-to-number (match-string 1 got)) (length body)))
                                     (push got asked)
                                     (when-let* ((reply (funcall ,replies got)))
                                       (let ((bytes (encode-coding-string (cdr reply) 'utf-8)))
                                         (process-send-string proc (format "HTTP/1.0 %d X\r\nContent-Length: %d\r\n\r\n%s"
                                                                           (car reply) (length bytes) bytes))))
                                     (delete-process proc))))))))
          (agent-desk-port (process-contact server :service))
          (agent-desk--token nil) (agent-desk--link 'boot))
     (unwind-protect (progn ,@body) (delete-process server))))

(defun agent-desk-test--call (path body)
  "PATH を呼び、(ok . 中身) か (fail . 理由) を返す。"
  (let (result)
    (agent-desk--api path body (lambda (data) (setq result (cons 'ok data))) (lambda (reason) (setq result (cons 'fail reason))))
    (with-timeout (5 (error "返事が来ない")) (while (null result) (accept-process-output nil 0.05)))
    result))

(defconst agent-desk-test--page '(200 . "<meta name=\"desk-token\" content=\"abc\">"))

(ert-deftest agent-desk-response ()
  (should (equal (agent-desk--parse-response "HTTP/1.0 200 OK\r\nContent-Length: 6\r\n\r\n\343\201\202abc") '(200 . "あabc")))
  (should-not (agent-desk--parse-response "HTTP/1.0 200 OK\r\nContent-Length: 9\r\n\r\nabc")) ; 途中で切れた
  (should-not (agent-desk--parse-response "")))

(ert-deftest agent-desk-token-is-fetched-and-renewed ()
  (let ((calls 0))
    (agent-desk-test--with-server
        (lambda (got) (cond ((string-prefix-p "GET / " got) agent-desk-test--page)
                            ((= 1 (cl-incf calls)) '(200 . "{\"a\": [1, null], \"b\": false}"))
                            ((= 2 calls) '(403 . "{\"error\": \"forbidden\"}"))
                            (t '(200 . "{}"))))
      (should (equal (agent-desk-test--call "/api/x" nil) '(ok (a 1 nil) (b))))
      (should (string-match-p "X-Desk-Token: abc" (car asked)))
      (should (string-match-p (format "Host: 127.0.0.1:%d\r\n" agent-desk-port) (car asked)))
      (should (equal (agent-desk-test--call "/api/x" nil) '(ok))) ; 403 → 合言葉を取り直してもう1回
      (should (= calls 3)))))

(ert-deftest agent-desk-post-is-not-repeated ()
  "途中で切れた送信をやり直さない（2回打ち込まれるため）。"
  (let ((posts 0))
    (agent-desk-test--with-server
        (lambda (got) (if (string-prefix-p "POST" got) (progn (cl-incf posts) nil) agent-desk-test--page))
      (should (eq 'fail (car (agent-desk-test--call "/api/send" '((text . "日本語 \"q\" \\"))))))
      (accept-process-output nil 0.3)
      (should (= posts 1))
      (should (equal (agent-desk--json (decode-coding-string (cadr (split-string (car asked) "\r\n\r\n")) 'utf-8))
                     '((text . "日本語 \"q\" \\")))))))

(ert-deftest agent-desk-forbidden-forever-stops ()
  (agent-desk-test--with-server
      (lambda (got) (if (string-prefix-p "GET / " got) agent-desk-test--page '(403 . "{\"error\": \"forbidden\"}")))
    (should (equal (agent-desk-test--call "/api/x" nil) '(fail . "forbidden")))
    (should (<= (length asked) 4))))

(ert-deftest agent-desk-down ()
  (let ((agent-desk-port 1) (agent-desk--token nil) (agent-desk--link 'up))
    (should (eq 'fail (car (agent-desk-test--call "/api/x" nil))))
    (should (eq agent-desk--link 'down))))

(ert-deftest agent-desk-order ()
  (should (equal (mapcar (lambda (c) (alist-get 'session c))
                         (agent-desk--sort (mapcar (lambda (x) (apply #'agent-desk-test--card x))
                                                   '(("i" "idle") ("w" "working") ("d" "done") ("z" "asking") ("e" "error") ("p" "permission") ("new" "?")))))
                 '("p" "z" "e" "d" "w" "i" "new"))))

(ert-deftest agent-desk-choices ()
  (let* ((q '((question . "どれ") (options ((label . "甲") (description . "x")) ((label . "乙")))))
         (card (agent-desk-test--card "a" "asking" (cons 'question (list q)))))
    (should (equal (agent-desk--choices card) '(("1" "甲" "x") ("2" "乙" nil))))
    ;; 複数の質問・複数選べる質問は、番号1つでは答えられない
    (should-not (agent-desk--choices (agent-desk-test--card "a" "asking" (cons 'question (list q q)))))
    (should-not (agent-desk--choices (agent-desk-test--card "a" "asking" (cons 'question (list (cons '(multiSelect . t) q))))))
    (should-not (agent-desk--choices (agent-desk-test--card "a" "idle" (cons 'question (list q))))))
  ;; 許可は画面から読む。別のペインの選択肢は使わない
  (let ((agent-desk--options '("a terminal_1" ((n . "1") (label . "Yes")) ((n . "2") (label . "No")))))
    (should (equal (agent-desk--choices (agent-desk-test--card "a" "permission")) '(("1" "Yes" nil) ("2" "No" nil))))
    (should-not (agent-desk--choices (agent-desk-test--card "b" "permission")))))

(ert-deftest agent-desk-answer-sends-once ()
  (let* ((agent-desk--cards (list (agent-desk-test--card "a" "permission"))) (agent-desk--selected "a terminal_1") (agent-desk--answered nil)
         (agent-desk--options '("a terminal_1" ((n . "1") (label . "Yes")) ((n . "2") (label . "No")))) (sent nil))
    (cl-letf (((symbol-function 'agent-desk--api) (lambda (path body &rest _) (push (cons path body) sent))))
      (should-error (agent-desk-answer "3") :type 'user-error)
      (agent-desk-answer "2")
      (should-error (agent-desk-answer "1") :type 'user-error)
      (setq agent-desk--answered nil agent-desk--cards (list (agent-desk-test--card "a" "done")))
      (should-error (agent-desk-answer "1") :type 'user-error))
    (should (equal sent '(("/api/key" (key . "2") (s . "a") (p . "terminal_1")))))))

(ert-deftest agent-desk-direct ()
  "番号1つで答えられないときだけ、直接操作にする。"
  (let* ((q '((question . "どれ") (options ((label . "甲")) ((label . "乙"))))) (agent-desk--options nil))
    (should (agent-desk--direct-p (agent-desk-test--card "a" "asking" (cons 'question (list q q)))))
    (should (agent-desk--direct-p (agent-desk-test--card "a" "asking" (cons 'question (list (cons '(multiSelect . t) q))))))
    (should-not (agent-desk--direct-p (agent-desk-test--card "a" "asking" (cons 'question (list q)))))
    (should-not (agent-desk--direct-p (agent-desk-test--card "a" "done")))
    (should-not (agent-desk--direct-p (agent-desk-test--card "a" "permission"))) ; まだ画面を読んでいない
    (setq agent-desk--options '("a terminal_1"))
    (should (agent-desk--direct-p (agent-desk-test--card "a" "permission")))
    (setq agent-desk--options '("a terminal_1" ((n . "1") (label . "Yes"))))
    (should-not (agent-desk--direct-p (agent-desk-test--card "a" "permission"))))
  (let* ((q '((question . "どれ") (options ((label . "甲"))))) (agent-desk--selected "a terminal_1") (begun 0)
         (agent-desk--cards (list (agent-desk-test--card "a" "asking" (cons 'question (list q q))))))
    (cl-letf (((symbol-function 'agent-desk-keys) (lambda () (cl-incf begun)))
              ((symbol-function 'agent-desk--api) (lambda (&rest _) (error "届けてはいけない"))))
      (agent-desk-answer "1")
      (agent-desk-reply)
      (should (= begun 2)))))

(ert-deftest agent-desk-keys ()
  (agent-desk-test--with-desk
    (let ((agent-desk--view-name "*desk-test-view*") (agent-desk--selected "one terminal_1") (agent-desk--key-queue nil) (agent-desk--key-sending nil) waiting)
      (cl-letf (((symbol-function 'agent-desk--api) (lambda (path body ok &rest _) (push (cons path body) sent) (setq waiting ok))))
        (unwind-protect
            (with-current-buffer (get-buffer-create agent-desk--view-name)
              (agent-desk-view-mode)
              (agent-desk-keys-mode 1)
              (dolist (key '("a" "z" "/" "?" "0" "漢" "SPC")) (should (eq (key-binding (kbd key)) 'agent-desk-keys-char)))
              (should (string-match-p "直接操作中.*one" (format "%s" header-line-format)))
              (let ((last-command-event ?n)) (agent-desk-keys-char))
              (should (equal sent '(("/api/key" (char . "n") (s . "one") (p . "terminal_1")))))
              (agent-desk-keys-text "1 漢")
              (should (= (length sent) 1)) ; 前のキーが届くまで待つ
              (dotimes (_ 3) (funcall waiting nil))
              (should (equal (mapcar #'cadr (reverse sent)) '((char . "n") (key . "1") (key . "space") (char . "漢"))))
              ;; はじめから入力待ちなら続け、一覧が出て入力待ちに戻ったら抜ける
              (dotimes (_ 5) (agent-desk--keys-watch "ready"))
              (should agent-desk-keys-mode)
              (dolist (state '(nil "ready" nil "ready")) (agent-desk--keys-watch state))
              (should agent-desk-keys-mode)
              (agent-desk--keys-watch "ready")
              (should-not agent-desk-keys-mode)
              (should-not agent-desk--keys-timer)
              (should (eq (key-binding (kbd "n")) 'agent-desk-next))
              ;; ほかのものを選んだら抜ける
              (agent-desk-keys-mode 1)
              (cl-letf (((symbol-function 'agent-desk--show-view) #'ignore) ((symbol-function 'agent-desk--paint) #'ignore))
                (agent-desk--select "two terminal_1"))
              (should-not agent-desk-keys-mode))
          (when agent-desk--fetch-timer (cancel-timer agent-desk--fetch-timer))
          (agent-desk--keys-stop)
          (kill-buffer agent-desk--view-name))))))

(ert-deftest agent-desk-commands ()
  (let* ((commands '(((name . "ndl") (word . "本を探す") (from . "自分の")) ((name . "mcp") (word . "MCP") (from . "")) ((name . "clear") (word . "") (from . ""))))
         (table (agent-desk--command-table commands)) (meta (cdr (completion-metadata "" table nil))))
    (should (equal (all-completions "" table) '("ndl" "mcp" "clear"))) ; サーバーの並び（よく使う順）のまま
    (should (eq (alist-get 'display-sort-function meta) 'identity))
    (should (string-match-p "本を探す.*自分の" (funcall (alist-get 'annotation-function meta) "ndl")))
    (should-not (funcall (alist-get 'annotation-function meta) "知らない")))
  (agent-desk-test--with-desk
    (setq agent-desk--selected "one terminal_1")
    (let ((card (agent-desk--current)) did)
      (cl-letf (((symbol-function 'agent-desk-set-model) (lambda () (push 'model did))) ((symbol-function 'agent-desk-end-session) (lambda () (push 'quit did)))
                ((symbol-function 'agent-desk-claude) (lambda () (push 'usage did))) ((symbol-function 'agent-desk-keys) (lambda () (push 'live did)))
                ((symbol-function 'y-or-n-p) (lambda (_) t)))
        (dolist (do '("model" "quit" "usage" "live")) (agent-desk--after-command card "x" `((do . ,do))))
        (should (equal did '(live usage quit model)))
        (should agent-desk--keys-until)
        (setq agent-desk--keys-until nil)
        (agent-desk--after-command card "clear" '((do . "confirm") (ask . "よいか")))
        (should (equal (pop sent) '("/api/command" (name . "clear") (confirmed . t) (s . "one") (p . "terminal_1"))))
        ;; 選んでいるものが変わったら、別のセッションの選択を開かない
        (setq agent-desk--selected "two terminal_1" did nil)
        (dolist (do '("model" "quit" "live")) (agent-desk--after-command card "x" `((do . ,do))))
        (should-not did)))
    (let ((card (car agent-desk--cards)))
      (save-window-excursion
        (agent-desk--after-command card "ndl" '((do . "write") (text . "/ndl ")))
        (with-current-buffer (agent-desk--draft card)
          (should (equal (buffer-string) "/ndl "))
          (kill-buffer))))))

(ert-deftest agent-desk-reply-keeps-text-on-failure ()
  (let ((agent-desk--cards nil) (sent 0) fail)
    (with-temp-buffer
      (agent-desk-reply-mode)
      (setq agent-desk--card (agent-desk-test--card "a" "done"))
      (insert "本文\n")
      (cl-letf (((symbol-function 'agent-desk--api) (lambda (_path _body _ok no) (cl-incf sent) (setq fail no))))
        (agent-desk-reply-send)
        (should-error (agent-desk-reply-send) :type 'user-error) ; 送っている途中
        (funcall fail "だめ")
        (should (equal (buffer-string) "本文\n"))
        (agent-desk-reply-send)
        (should (= sent 2))))))

(ert-deftest agent-desk-diff ()
  (let* ((files '(((path . "a.py") (status . "変更") (cut . t)
                   (hunks ((header . "@@ -3,9 +3,9 @@ def f():")
                           (lines ((kind . " ") (text . "x") (old . 3) (new . 3)) ((kind . "-") (text . "y") (old . 4) (new))
                                  ((kind . "+") (text . "z") (old) (new . 4))))))
                  ((path . "新.txt") (status . "新規（未追加）") (hunks ((header . "") (lines ((kind . "+") (text . "1") (old) (new . 1))))))
                  ((path . "b.png") (status . "変更（バイナリ）") (hunks))))
         (text (agent-desk--diff-text files)))
    (should (equal (substring-no-properties text)
                   (concat "diff --git a/a.py b/a.py\n--- a/a.py\n+++ b/a.py\n@@ -3,2 +3,2 @@ def f():\n x\n-y\n+z\n"
                           "diff --git a/新.txt b/新.txt\n--- /dev/null\n+++ b/新.txt\n@@ -0,0 +1,1 @@\n+1\n"
                           "diff --git a/b.png b/b.png\n")))
    (should (equal (get-text-property (string-search "-y" text) 'agent-desk-line text) '((path . "a.py") (line . 4) (kind . "-") (text . "y"))))
    (should (equal (agent-desk--compose-notes '(((path . "a.py") (line . 4) (kind . "+") (text . " z ") (note . "直す ")) ((path . "b") (note . "全体"))))
                   "変更を見て、次のメモを書きました。直してください。\n\n- a.py:4 （足した行 `z`）：直す\n- b：全体\n"))))

(ert-deftest agent-desk-texts ()
  (let* ((agent-desk--cards (agent-desk--sort (list (agent-desk-test--card "one" "working" '(doing . "Bash  ls\nx")) (agent-desk-test--card "two" "permission"))))
         (agent-desk--selected "two terminal_1") (agent-desk--link 'up) (agent-desk--screen '("two terminal_1" . "❯ 100% です")) (agent-desk--tab 'screen))
    (should (string-match-p "two.*許可待ち\\(.\\|\n\\)*one\\(.\\|\n\\)*Bash ls x" (agent-desk--tree-text 46)))
    (should (string-match-p "❯ 100% です\\(.\\|\n\\)*AUTHORIZATION" (agent-desk--view-text 80)))
    (setq agent-desk--selected "gone terminal_1")
    (should (string-match-p "もうありません" (agent-desk--view-text 80))))
  (should (equal (substring-no-properties (agent-desk--rich "a **b** `c` *d")) "a b c *d"))
  (should (equal (agent-desk--indent "a\n\nb\nc") "a\n\n    b\n    c"))
  (should (equal (agent-desk--time "壊れた時刻") ""))
  (should (string-match-p "\\`[0-9]+/[0-9]+ [0-9]+:03\\'" (agent-desk--time "2026-12-28T05:03:11.123Z"))))

(ert-deftest agent-desk-quits ()
  (let ((agent-desk--quits '((a (step . "書かせています") (end . 0)) (b (end . 12.5)))))
    (should (agent-desk--quitting "a"))
    (should-not (agent-desk--quitting "b"))
    (should-not (agent-desk--quitting "c"))))

(ert-deftest agent-desk-find-command ()
  "desk.sh を、隣・~/.bin/desk・リンクの先の順に探す。"
  (let* ((root (file-truename (make-temp-file "agent-desk" t)))
         (process-environment (cons (concat "HOME=" root) process-environment))
         (put (lambda (path)
                (let ((file (expand-file-name path root)))
                  (make-directory (file-name-directory file) t)
                  (write-region "" nil file nil 'quiet)
                  (set-file-modes file #o755)
                  file)))
         (script (funcall put "src/desk.sh"))
         (source (funcall put "src/emacs/agent-desk.el"))
         (elc (funcall put "builds/agent-desk/agent-desk.elc")))
    (unwind-protect
        (progn
          (make-symbolic-link source (expand-file-name "builds/agent-desk/agent-desk.el" root))
          (should (equal (agent-desk--find-command source) script))
          (should (equal (agent-desk--find-command elc) script))
          (let ((installed (funcall put ".bin/desk")))
            (should (equal (agent-desk--find-command elc) installed))
            (should (equal (agent-desk--find-command source) script))))
      (delete-directory root t))))

;;; 会話・全体像・Claude・新しい作業・テーマ

(defmacro agent-desk-test--with-desk (&rest body)
  "見本の中身を入れて BODY を行う。送ったものは `sent' に (path . body) で積む。"
  (declare (indent 0))
  `(let* ((agent-desk-state-file (make-temp-file "agent-desk" nil ".eld")) (agent-desk--saved nil) (agent-desk--theme 'phosphor)
          (agent-desk--link 'up) (agent-desk--quits nil) (agent-desk--faults nil) (agent-desk--prefs nil) (agent-desk--opened nil)
          (agent-desk--booting nil) (agent-desk--tab 'screen) (agent-desk--manager-tab 'talk) (agent-desk--selected "manager")
          (agent-desk--cards (list (agent-desk-test--card "one" "done" '(root . "~/a") '(title . "題") '(model . "claude-opus-5-6"))
                                   (agent-desk-test--card "two" "working" '(root . "~/b"))))
          (agent-desk--manager (copy-tree '((running . t) (card (session . "desk-manager") (pane . "terminal_3") (state . "done") (since . 0))
                                            (turns ((t . "2026-12-28T05:03:11.123Z") (prompt . "全体は") (answer . "**2つ**です\n以上") (tools (Bash . 2))))
                                            (prefs (model . "") (effort . "high")) (model_now . "claude-opus-5-6"))))
          (agent-desk--status '((groups ((place . "~/a") (name . "a") (last . 10) (today . 0) (total . 60) (open "残り一") (turns) (count . 0))
                                        ((place . "~/b x") (name . "b x") (last . 5) (today . 7200) (total . 7300) (open) (count . 1)
                                         (turns ((t . 100) (session . "two") (prompt . "頼み") (answer . "答え一\n答え二") (tools . 3) (open "確かめる")))))
                                (summary (t . 0) (mode . "tidy") (overall . "**b** に力を入れています")
                                         (projects ((place . "~/b x") (now . "進んでいます") (next "一" "二") (done "三"))))
                                (next . "9:00") (running) (error . "")))
          (agent-desk--claude '((version . "2.1") (model . "opus") (effort . "") (efforts (claude-opus-5-5 . "high")) (mode . "")
                                (skills ((name . "ndl") (desc . "本") (from . "自分の") (state . "name-only") (count . 4) (last . 0)))
                                (mcp ((name . "pw") (kind . "stdio（npx）") (scope . "どこでも") (can . t) (on . t)) ((name . "in") (kind . "") (scope . "") (can) (on . t)))
                                (plugins ((name . "easel@me") (version . "1") (on) (skills . 0) (mcp . 0))) (hooks ((event . "Stop") (matcher . "") (what . "hook.py")))
                                (choices (models "opus" "haiku") (efforts "low" "high") (skills (on . "使う") (name-only . "名前だけ見せる")))
                                (usage (five_hour (used . 24) (resets . 0)) (at . 0))))
          (sent nil))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-desk--api) (lambda (path body &rest _) (push (cons path body) sent))))
           (ignore sent)
           ,@body)
       (delete-file agent-desk-state-file))))

(defun agent-desk-test--view (key)
  "KEY を選んだときの右の中身。"
  (let ((agent-desk--selected key)) (agent-desk--view-text 100)))

(defun agent-desk-test--act (text label)
  "TEXT の中の札 LABEL が行うこと。"
  (get-text-property (string-search label text) 'agent-desk-act text))

(ert-deftest agent-desk-kinds ()
  (should (equal (mapcar #'agent-desk--kind '("manager" "status" "status:~/作業 x" "claude" "claude:mcp" "status terminal_1" "manager00 terminal_1" "claude-x terminal_2"))
                 '(manager status status claude claude session session session)))
  (let ((agent-desk--selected "status:~/作業: x")) (should (equal (agent-desk--part) "~/作業: x")))
  (let ((agent-desk--selected "status")) (should-not (agent-desk--part))))

(ert-deftest agent-desk-tree-and-fold ()
  (agent-desk-test--with-desk
    (should (equal (agent-desk--tree-keys)
                   '("manager" "one terminal_1" "two terminal_1" "status" "status:~/b x" "status:~/a"
                     "claude" "claude:model" "claude:skills" "claude:mcp" "claude:plugins" "claude:hooks")))
    (let ((text (agent-desk--tree-text 46)) (at 0))
      (should (string-match-p "今日 2時間0分" text))
      (should (string-match-p "b に力を入れています" text)) ; ** は残さない
      (should (string-match-p "b x 残り2" text))
      (should (string-match-p "5時間 24%" text))
      ;; 描いたものの並びと、n・p で動く並びが同じ
      (dolist (key (agent-desk--tree-keys))
        (while (and at (not (equal (get-text-property at 'agent-desk-key text) key)))
          (setq at (next-single-property-change at 'agent-desk-key text)))
        (should at)))
    (setq agent-desk--selected "claude:mcp")
    (agent-desk-fold)
    (should (equal agent-desk--selected "claude"))
    (should-not (member "claude:mcp" (agent-desk--tree-keys)))
    (setq agent-desk--saved 'unread) ; 開き直しても覚えている
    (should (agent-desk--folded-p "claude"))
    (agent-desk-fold "claude")
    (should-not (agent-desk--folded-p "claude"))))

(ert-deftest agent-desk-pages ()
  (agent-desk-test--with-desk
    (should (string-match-p "全体は\\(.\\|\n\\)*2つです\n    以上\\(.\\|\n\\)*\\[全体の状況\\]" (agent-desk-test--view "manager")))
    (should (string-match-p "b x .*2時間0分／2時間1分" (agent-desk-test--view "status")))
    (let ((page (agent-desk-test--view "status:~/b x")))
      (should (string-match-p "進んでいます\\(.\\|\n\\)*- 一\\(.\\|\n\\)*道具 3 回\\(.\\|\n\\)*▸ 答え一\n\\(.\\|\n\\)*確かめる" page))
      (should-not (string-match-p "答え二" page)))
    (should (string-match-p "残り一" (agent-desk-test--view "status:~/a")))
    (let ((agent-desk--opened '(100))) (should (string-match-p "答え二" (agent-desk-test--view "status:~/b x"))))
    (should (string-match-p "24%" (agent-desk-test--view "claude")))
    (should (equal (agent-desk-test--act (agent-desk-test--view "claude:model") "[high]") '(agent-desk--choose-claude "effort" "claude-opus-5-5")))
    (should (equal (agent-desk-test--act (agent-desk-test--view "claude:skills") "[名前だけ見せる]") '(agent-desk--choose-claude "skill" "ndl")))
    (should (equal (agent-desk-test--act (agent-desk-test--view "claude:mcp") "[入]") '(agent-desk--set-claude "mcp" "pw" :false)))
    (should (string-match-p "プラグインで.*in" (agent-desk-test--view "claude:mcp"))) ; ここでは切れない
    (should (equal (agent-desk-test--act (agent-desk-test--view "claude:plugins") "[切]") '(agent-desk--set-claude "plugin" "easel@me" t)))
    (should (string-match-p "hook.py" (agent-desk-test--view "claude:hooks")))
    ;; まだ読めていないときも落ちない
    (let ((agent-desk--status nil) (agent-desk--claude nil) (agent-desk--manager nil) (agent-desk--cards nil))
      (dolist (key '("manager" "status" "status:~/a" "claude" "claude:mcp" "gone terminal_1")) (should (stringp (agent-desk-test--view key))))
      (should (stringp (agent-desk--tree-text 46))))
    ;; 終えたあと
    (let ((agent-desk--quits '((gone (step . "終えました") (error . "") (end . 5))))) (should (string-match-p "終えました" (agent-desk-test--view "gone terminal_1"))))))

(ert-deftest agent-desk-prefs-send ()
  (agent-desk-test--with-desk
    (cl-letf (((symbol-function 'agent-desk--choose) (lambda (_prompt options) (cdr (nth 1 options)))))
      (agent-desk-set-model) ; 会話：もう片方はそのまま送る
      (should (equal (pop sent) '("/api/manager/prefs" (model . "opus") (effort . "high"))))
      (setq agent-desk--selected "one terminal_1")
      (agent-desk-set-effort)
      (should (equal (pop sent) '("/api/session/prefs" (part . "effort") (value . "low") (s . "one") (p . "terminal_1"))))
      (setq agent-desk--selected "two terminal_1") ; 作業中
      (should-error (agent-desk-set-model) :type 'user-error)
      (setq agent-desk--selected "status")
      (should-error (agent-desk-set-model) :type 'user-error)
      (setq agent-desk--selected "claude")
      (agent-desk-set-model)
      (should (equal (pop sent) '("/api/claude/set" (part . "model") (name . "") (value . "opus"))))
      (should-not sent))))

(ert-deftest agent-desk-quit-sends ()
  (agent-desk-test--with-desk
    (setq agent-desk--selected "one terminal_1")
    (let ((key ?n))
      (cl-letf (((symbol-function 'read-multiple-choice) (lambda (_prompt choices &rest _) (assq key choices))))
        (agent-desk-end-session)
        (should-not sent)
        (setq key ?l)
        (agent-desk-end-session)
        (should (equal (pop sent) '("/api/quit" (s . "one") (log . t))))
        (setq key ?x)
        (agent-desk-end-session)
        (should (equal (pop sent) '("/api/quit" (s . "one") (log . :false))))
        (setq agent-desk--selected "status")
        (should-error (agent-desk-end-session) :type 'user-error)))))

(ert-deftest agent-desk-quick-does-not-answer ()
  "質問を待っている画面には、定型の頼みごとを打ち込まない。"
  (agent-desk-test--with-desk
    (agent-desk--quick "状況")
    (should (equal (pop sent) '("/api/send" (text . "状況") (s . "desk-manager") (p . "terminal_3"))))
    (setf (alist-get 'state (alist-get 'card agent-desk--manager)) "asking")
    (should-error (agent-desk--quick "状況") :type 'user-error)
    (should-not sent)))

(ert-deftest agent-desk-new-form ()
  (agent-desk-test--with-desk
    (with-temp-buffer
      (agent-desk-new-mode)
      (setq agent-desk--form (copy-tree '((cwd . "~/a") (name . "") (model . "opus") (effort . "") (remote . t))))
      (agent-desk--form-draw)
      (goto-char (point-max))
      (insert "一行目\n二行目")
      (agent-desk--form-draw)
      (should (equal (agent-desk--written) "一行目\n二行目"))
      (should (= (point) (point-max)))
      (should-error (progn (goto-char (point-min)) (insert "x")) :type 'text-read-only)
      (agent-desk-new-create)
      (should (equal (pop sent) '("/api/new" (cwd . "~/a") (name . "") (remote . t) (message . "一行目\n二行目") (model . "opus") (effort . ""))))
      (should-error (agent-desk-new-create) :type 'user-error) ; 起動している途中
      (setq agent-desk--sending nil)
      (setf (alist-get 'remote agent-desk--form) nil)
      (agent-desk-new-create)
      (should (equal (cdr (pop sent)) '((cwd . "~/a") (name . "") (remote . :false) (message . "一行目\n二行目") (model . "opus") (effort . "")))))))

(ert-deftest agent-desk-pending ()
  "手番：質問・許可待ちと、まだ見ていない「終わった」。見たら減り、新しく終わればまた手番。"
  (agent-desk-test--with-desk
    (let ((ask (agent-desk-test--card "ask" "asking")) (one (agent-desk-test--card "one" "done" '(since . 5))) (busy (agent-desk-test--card "two" "working")))
      (setq agent-desk--cards (list ask one busy) agent-desk--selected "one terminal_1")
      (should (equal (mapcar #'agent-desk--pending-p agent-desk--cards) '(t t nil)))
      (should (string-match-p "あと 2" (agent-desk--tree-text 60)))
      (agent-desk--see) ; 窓に出ていなければ、見たことにしない
      (should (agent-desk--pending-p one))
      (cl-letf (((symbol-function 'agent-desk--main-window) (lambda () (selected-window))) ((symbol-function 'frame-focus-state) (lambda (&rest _) nil)))
        (agent-desk--see) ; 画面の前にいなければ、見たことにしない
        (should (agent-desk--pending-p one))
        (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) t))) (agent-desk--see)))
      (should-not (agent-desk--pending-p one))
      (setq agent-desk--saved 'unread) ; 起動し直しても覚えている
      (should-not (agent-desk--pending-p one))
      (should (agent-desk--pending-p (agent-desk-test--card "one" "done" '(since . 9))))
      (setq agent-desk--quits '((ask (step . "") (end . 0))))
      (should-not (agent-desk--pending-p ask)))))

(ert-deftest agent-desk-advance ()
  "片づけたら次の手番へ進む。本人がよそへ移っていたら動かさない。"
  (agent-desk-test--with-desk
    (setq agent-desk--cards (list (agent-desk-test--card "a" "asking") (agent-desk-test--card "b" "permission") (agent-desk-test--card "c" "done") (agent-desk-test--card "d" "working"))
          agent-desk--selected "b terminal_1")
    (let ((agent-desk--answered nil) (agent-desk--leaving nil) (agent-desk-advance t))
      (cl-letf (((symbol-function 'agent-desk--select) (lambda (key &optional _) (setq agent-desk--selected key agent-desk--answered nil))))
        (agent-desk--advance "b terminal_1" "x")
        (should (equal agent-desk--selected "c terminal_1"))
        (should agent-desk--answered) ; 続けて押した番号を、次の答えにしない
        (agent-desk--advance "b terminal_1" "x") ; もう別のものを見ている
        (should (equal agent-desk--selected "c terminal_1"))
        (agent-desk-next-waiting)
        (should (equal agent-desk--selected "a terminal_1"))
        ;; 番号で答えたあと、続けて質問が出ている間は動かず、片づいたら進む
        (setq agent-desk--leaving (cons "a terminal_1" (float-time)))
        (agent-desk--leave-answered)
        (should (equal agent-desk--selected "a terminal_1"))
        (setf (alist-get 'state (car agent-desk--cards)) "working")
        (agent-desk--leave-answered)
        (should (equal agent-desk--selected "b terminal_1"))
        (should-not agent-desk--leaving)
        ;; 直接操作で答えたときも、操作が終わってから進む
        (setq agent-desk--selected "b terminal_1")
        (let ((agent-desk--key-queue nil) (agent-desk--key-sending t) (on t))
          (agent-desk--press '((key . "enter")))
          (should (equal (car agent-desk--leaving) "b terminal_1"))
          (setf (alist-get 'state (cadr agent-desk--cards)) "working")
          (cl-letf (((symbol-function 'agent-desk--keys-on-p) (lambda () on)))
            (agent-desk--leave-answered)
            (should (equal agent-desk--selected "b terminal_1"))
            (setq on nil)
            (agent-desk--leave-answered)
            (should (equal agent-desk--selected "c terminal_1"))))
        (setf (alist-get 'state (cadr agent-desk--cards)) "permission")
        (setq agent-desk--selected "b terminal_1")
        (let ((agent-desk-advance nil)) (agent-desk--advance "b terminal_1" "x"))
        (should (equal agent-desk--selected "b terminal_1"))))))

(ert-deftest agent-desk-keys-match-zellij-send ()
  "zellij-send のダッシュボードと黒板と、同じキーで同じことをする。"
  (pcase-dolist (`(,key . ,command) '(("RET" . agent-desk-open) ("o" . agent-desk-visit) ("e" . agent-desk-reply) ("a" . agent-desk-history) ("l" . agent-desk-log)
                                      ("i" . agent-desk-interrupt) ("c" . agent-desk-compact) ("Q" . agent-desk-end-session) ("1" . agent-desk-answer) ("3" . agent-desk-answer)
                                      ("g" . agent-desk-refresh) ("?" . agent-desk-help) ("C-c C-a" . agent-desk-menu)))
    (should (eq (lookup-key agent-desk-tree-mode-map (kbd key)) command)))
  (pcase-dolist (`(,key . ,command) '(("C-c C-c" . agent-desk-reply-send) ("C-c C-a" . agent-desk-menu) ("C-c C-k" . agent-desk-interrupt) ("C-c C-t" . agent-desk-keys)
                                      ("C-c C-s" . agent-desk-command) ("C-c C-n" . agent-desk-next-agent) ("M-p" . agent-desk-sent-previous)))
    (should (eq (lookup-key agent-desk-reply-mode-map (kbd key)) command)))
  ;; 右の窓の帯に出すキーも、そのとおりに動く
  (agent-desk-test--with-desk
    (setq agent-desk--selected "one terminal_1")
    (dolist (tab '(screen history))
      (let ((header (agent-desk--plain-header tab nil)))
        (should (string-match-p (if (eq tab 'screen) "a:HISTORY" "g:SCREEN") header))))
    (setq agent-desk--selected "manager")
    (should (string-match-p "S:SCREEN" (agent-desk--plain-header 'talk nil)))
    (should (string-match-p "a:TALK" (agent-desk--plain-header 'screen nil)))
    (should (eq (lookup-key agent-desk-common-map "S") 'agent-desk-screen)))
  ;; 案内に書いたキーは、全部つながっている
  (dolist (section '("片づける" "見る" "ほか"))
    (dolist (row (cdr (assoc section agent-desk--help)))
      (unless (equal (car row) "1-9")
        (dolist (key (split-string (car row))) (should (commandp (lookup-key agent-desk-tree-mode-map (kbd key)))))))))

(ert-deftest agent-desk-writing-acts-on-its-card ()
  "書く欄で呼んだ命令は、その欄の相手に届く。"
  (agent-desk-test--with-desk
    (setq agent-desk--selected "two terminal_1")
    (with-temp-buffer
      (agent-desk-reply-mode)
      (setq agent-desk--card (car agent-desk--cards))
      (agent-desk-interrupt)
      (should (equal agent-desk--selected "one terminal_1"))
      (should (equal (assoc "/api/key" sent) '("/api/key" (key . "esc") (s . "one") (p . "terminal_1")))))
    (when agent-desk--fetch-timer (cancel-timer agent-desk--fetch-timer))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil))) (agent-desk-compact))
    (should-not (assoc "/api/command" sent))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t))) (agent-desk-compact))
    (should (equal (assoc "/api/command" sent) '("/api/command" (name . "compact") (s . "one") (p . "terminal_1"))))))

(ert-deftest agent-desk-log-opens-file ()
  (agent-desk-test--with-desk
    (let* ((dir (make-temp-file "agent-desk" t)) (log (expand-file-name ".zellij-send/claude-log.md" dir)))
      (unwind-protect
          (save-window-excursion
            (setq agent-desk--cards (list (agent-desk-test--card "one" "done" (cons 'cwd dir) '(place . "~/x"))) agent-desk--selected "one terminal_1")
            (should-error (agent-desk-log) :type 'user-error)
            (make-directory (file-name-directory log))
            (write-region "## 時刻\n\n返事\n" nil log nil 'quiet)
            (agent-desk-log)
            (should (file-equal-p buffer-file-name log))
            (should view-mode)
            (kill-buffer))
        (delete-directory dir t)))))

(ert-deftest agent-desk-files-start-in-project ()
  "ファイルを開くときは、選んでいるエージェントの作業フォルダから始まる。"
  (agent-desk-test--with-desk
    (let* ((one (file-name-as-directory (make-temp-file "agent-desk" t))) (two (file-name-as-directory (make-temp-file "agent-desk" t)))
           (agent-desk--tree-name "*desk-test-tree*") (agent-desk--view-name "*desk-test-view*") (home (expand-file-name "~/")) draft
           (here (lambda () (mapcar (lambda (name) (buffer-local-value 'default-directory (get-buffer name))) (list agent-desk--tree-name agent-desk--view-name)))))
      (unwind-protect
          (progn
            (mapc #'get-buffer-create (list agent-desk--tree-name agent-desk--view-name))
            (setq agent-desk--cards (list (agent-desk-test--card "one" "done" (cons 'cwd (directory-file-name one)))
                                          (agent-desk-test--card "two" "done" (cons 'cwd two)) (agent-desk-test--card "gone" "done" '(cwd . "/nai/nai"))))
            (pcase-dolist (`(,key . ,folder) `(("one terminal_1" . ,one) ("two terminal_1" . ,two) ("gone terminal_1" . ,home) ("claude" . ,home)
                                               (,(concat "status:" (directory-file-name one)) . ,one) ("status" . ,home)))
              (setq agent-desk--selected key)
              (agent-desk--settle)
              (should (equal (funcall here) (list folder folder))))
            ;; 書く欄は、ほかのものを選んでも、その相手のフォルダのまま
            (setq draft (agent-desk--draft (cadr agent-desk--cards)))
            (should (equal (buffer-local-value 'default-directory draft) two))
            (should (eq (buffer-local-value 'cursor-type draft) 'bar)))
        (mapc (lambda (b) (when (and b (get-buffer b)) (kill-buffer b))) (list agent-desk--tree-name agent-desk--view-name draft))
        (delete-directory one) (delete-directory two)))))

(ert-deftest agent-desk-sent-walk ()
  (with-temp-buffer
    (agent-desk-reply-mode)
    (setq agent-desk--card (agent-desk-test--card "a" "done") agent-desk--sent '("新" "中" "古"))
    (insert "書きかけ")
    (agent-desk-sent-next)
    (should (equal (buffer-string) "書きかけ"))
    (agent-desk-sent-previous) (agent-desk-sent-previous)
    (should (equal (buffer-string) "中"))
    (dotimes (_ 4) (agent-desk-sent-previous))
    (should (equal (buffer-string) "古"))
    (dotimes (_ 3) (agent-desk-sent-next))
    (should (equal (buffer-string) "書きかけ"))
    (agent-desk-sent-previous)
    (insert "に足す") ; 書き換えたら、そこからたどり直す
    (agent-desk-sent-previous) (agent-desk-sent-next)
    (should (equal (buffer-string) "新に足す"))
    (setq agent-desk--sent 'none)
    (should-error (agent-desk-sent-previous) :type 'user-error)))

(ert-deftest agent-desk-next-agent-goes-round ()
  (agent-desk-test--with-desk
    (let (opened)
      (cl-letf (((symbol-function 'agent-desk) (lambda () (setq opened t)))
                ((symbol-function 'agent-desk--select) (lambda (key &optional _) (setq agent-desk--selected key))))
        (with-temp-buffer
          (agent-desk-next-agent) ; 外からは、最後に選んでいたものを出すだけ
          (should opened)
          (should (equal agent-desk--selected "manager"))
          (agent-desk-view-mode)
          (should (equal (mapcar (lambda (_) (agent-desk-next-agent) agent-desk--selected) '(1 2 3)) '("one terminal_1" "two terminal_1" "one terminal_1")))
          (setq agent-desk--cards nil)
          (should-error (agent-desk-next-agent) :type 'user-error))))))

(ert-deftest agent-desk-still-text ()
  (let ((agent-desk--offset 0))
    (should (equal (agent-desk--still (agent-desk-test--card "a" "working" '(still . 0))) ""))
    (should (equal (agent-desk--still (agent-desk-test--card "a" "working")) ""))
    (should (string-match-p "動きなし 5分" (agent-desk--still (agent-desk-test--card "a" "working" (cons 'still (- (float-time) 301))))))))

(ert-deftest agent-desk-notify-changes ()
  (agent-desk-test--with-desk
    (let* ((told nil) (agent-desk-notify-function (lambda (title body) (push (cons title body) told)))
           (after (list (agent-desk-test--card "one" "done" '(title . "題")) (agent-desk-test--card "two" "permission" '(title . "許し")) (agent-desk-test--card "new" "done"))))
      (cl-letf (((symbol-function 'agent-desk--watching-p) #'ignore))
        (agent-desk--tell-changes agent-desk--cards after)
        (should-not told) ; 入れていなければ知らせない
        (agent-desk--save 'notify t)
        (agent-desk--tell-changes agent-desk--cards after)
        (should (equal told '(("two：許可待ち" . "許し")))))))) ; 変わったものだけ。初めて見たものは知らせない

(ert-deftest agent-desk-themes-are-complete ()
  (pcase-dolist (`(,name . ,theme) agent-desk-themes)
    (dolist (role '(:bg :fg :bright :dim :rule :accent :green :cyan :amber :red :magenta :select :region :bar :code
                        :key-bg :key-fg :ask-bg :ask-fg :add :del :add-hi :del-hi))
      (should (string-match-p "\\`#[0-9a-f]\\{6\\}\\'" (or (plist-get theme role) ""))))
    (should (and (symbolp name) (plist-get theme :logo) (= 3 (length (plist-get theme :words)))))
    (pcase-dolist (`(,_ ,_ . ,attributes) agent-desk--faces) ; 色の名前が残っていないか
      (should-not (seq-some (lambda (v) (and (symbolp v) (not (keywordp v)) (not (memq v '(t bold nil))))) (cdar (agent-desk--face-spec attributes theme))))))
  (unwind-protect
      (progn (agent-desk--apply-theme 'plan9)
             (should (equal (agent-desk--style :bg) "#ffffea"))
             (agent-desk-test--with-desk (setq agent-desk--theme 'plan9) (should (string-match-p "New Get Look Del" (agent-desk--tree-text 46))))
             (agent-desk--apply-theme 'nothing)
             (should (eq agent-desk--theme 'phosphor)))
    (agent-desk--apply-theme 'phosphor)))

(ert-deftest agent-desk-small-texts ()
  (should (equal (agent-desk--span 59) "0分"))
  (should (equal (agent-desk--span 5400) "1時間30分"))
  (should (equal (agent-desk--wrap "あいうえお かきくけこ" 10 3) '("あいうえお" "かきくけこ")))
  (should (equal (length (agent-desk--wrap (make-string 200 ?x) 10 3)) 3))
  (should-not (agent-desk--wrap "" 10 3)))

(provide 'agent-desk-test)
;;; agent-desk-test.el ends here
