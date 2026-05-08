# narrow.nvim development Makefile.
#
# `make test` is the canonical entry point — bootstraps test deps + runs
# the suite.  Idempotent: re-running is fast.

NVIM      ?= nvim
TEST_DIR  := tests
DEPS_DIR  := $(TEST_DIR)/deps

.PHONY: help deps test test-only lint lint-doc clean

help:
	@echo "narrow.nvim - make targets"
	@echo ""
	@echo "  make test            bootstrap deps + run all tests"
	@echo "  make test-only       run tests without re-bootstrapping (fast iteration)"
	@echo "  make deps            fetch test-time deps (vim-vimhelplint) into tests/deps/"
	@echo "  make lint            stylua --check on lua/ plugin/ tests/"
	@echo "  make lint-doc        vimhelplint on doc/narrow.txt (CI-enforced via test suite)"
	@echo "  make clean           remove tests/deps/"

deps:
	@bash scripts/test-deps.sh

test: deps test-only

# Walks tests/*_test.lua and runs each in a clean nvim --headless invocation.
# Reports the failing files at the end and exits non-zero if any failed.
test-only:
	@fails=0; failed=""; \
	for t in $(TEST_DIR)/*_test.lua; do \
	  [ -f "$$t" ] || continue; \
	  printf '\033[2m--- %s\033[0m\n' "$$t"; \
	  if ! timeout 30 $(NVIM) --headless -l "$$t" </dev/null; then \
	    fails=$$((fails+1)); failed="$$failed $$t"; \
	  fi; \
	done; \
	if [ $$fails -gt 0 ]; then \
	  echo ""; \
	  echo "FAIL: $$fails test file(s) failed:"; \
	  for f in $$failed; do echo "  $$f"; done; \
	  exit 1; \
	fi; \
	echo ""; \
	echo "PASS: all tests green"

lint:
	@stylua --check lua/ plugin/ tests/

lint-doc:
	@test -d $(DEPS_DIR)/vim-vimhelplint || (echo "vim-vimhelplint not in $(DEPS_DIR)/ -- run 'make deps'" && exit 1)
	@$(NVIM) -u NONE -i NONE --headless \
	  --cmd 'set rtp+=$(DEPS_DIR)/vim-vimhelplint' \
	  --cmd 'filetype plugin on' \
	  -c 'edit doc/narrow.txt' \
	  -c 'verb VimhelpLintEcho' \
	  -c qa

clean:
	@rm -rf $(DEPS_DIR)
