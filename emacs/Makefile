# agent-desk.el の検証。`make` でバイトコンパイル（警告もエラー）とテスト。
EMACS ?= emacs
BATCH  = $(EMACS) -Q --batch -L .

.PHONY: check compile test

check: compile test

# .elc は残さない（テストが古い .elc を読まないように）
compile:
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile agent-desk.el; \
	status=$$?; rm -f *.elc; exit $$status

test:
	$(BATCH) -l agent-desk-test.el -f ert-run-tests-batch-and-exit
