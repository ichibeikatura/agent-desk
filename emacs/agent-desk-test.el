;;; agent-desk-test.el --- agent-desk.el のテスト  -*- lexical-binding: t; -*-

;;; Commentary:

;; `make' で走る。zellij も本物のサーバーも使わない（通信は、この中で立てる小さなサーバーで確かめる）。

;;; Code:

(require 'ert)
(require 'agent-desk)

(defun agent-desk-test--card (session state &rest more)
  "SESSION と STATE のカード。MORE は足す項目。"
  (append more `((session . ,session) (pane . "terminal_1") (agent . "claude") (state . ,state) (since . 0))))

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

(provide 'agent-desk-test)
;;; agent-desk-test.el ends here
