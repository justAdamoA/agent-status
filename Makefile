.PHONY: help test coverage build install install-no-hooks install-all-hooks uninstall uninstall-purge format lint lint-shell ci check-all all-in clean
.PHONY: test-opencode install-opencode-plugin remove-opencode-plugin
.PHONY: test-claude install-claude-hooks remove-claude-hooks test-agy
.PHONY: test-copilot install-copilot-hooks remove-copilot-hooks
.PHONY: test-codex install-codex-hooks remove-codex-hooks
.PHONY: test-pi e2e e2e-server e2e-agy e2e-claude e2e-codex e2e-opencode e2e-pi e2e-copilot

help:
	@echo "Available targets:"
	@echo "  make test              Run unit and app tests"
	@echo "  make test-opencode     Test OpenCode plugin, installer, and E2E harness (Node.js 22.18+, Python 3)"
	@echo "  make install-opencode-plugin Install only OpenCode plugin (requires existing CLI)"
	@echo "  make remove-opencode-plugin  Remove only OpenCode plugin"
	@echo "  make test-agy          Test the Antigravity hook installer (Python 3, temp dirs only)"
	@echo "  make e2e               Run local-mock E2E suites for all 6 agents"
	@echo "  make e2e-agy           Run local-mock E2E suite against installed agy CLI"
	@echo "  make e2e-claude        Run local-mock E2E suite against installed claude CLI"
	@echo "  make e2e-codex         Run local-mock E2E suite against installed codex CLI"
	@echo "  make e2e-server        Build the native headless status server for Codex E2E"
	@echo "  make e2e-opencode      Run local-mock E2E suite against installed opencode CLI"
	@echo "  make e2e-pi            Run local-mock E2E suite against installed pi CLI"
	@echo "  make e2e-copilot       Run local-mock E2E suite against installed copilot CLI"
	@echo "  make test-claude       Test the Claude Code hook installer (Python 3, temp dirs only)"
	@echo "  make test-copilot      Test the GitHub Copilot CLI hook installer (Python 3, temp dirs only)"
	@echo "  make install-copilot-hooks   Install ~/.copilot/hooks/agent-status.json (ARGS=--dry-run to preview)"
	@echo "  make remove-copilot-hooks    Remove only that AgentStatus file"
	@echo "  make test-pi           Test the Pi extension (Node.js 22.18+)"
	@echo "  make test-codex        Test the Codex hook installer and E2E harness (Python 3, temp dirs only)"
	@echo "  make install-codex-hooks    Manage only Codex hooks (ARGS=--dry-run to preview)"
	@echo "  make remove-codex-hooks     Remove only AgentStatus Codex handlers"
	@echo "  make install-claude-hooks    Add AgentStatus hooks to ~/.claude/settings.json (ARGS=--dry-run to preview)"
	@echo "  make remove-claude-hooks     Remove only AgentStatus hooks from ~/.claude/settings.json"
	@echo "  make coverage          Run tests with llvm-cov coverage report"
	@echo "  make build             Build AgentStatus.app and CLI into ./dist"
	@echo "  make install           Build and install app, CLI, and auto-detected hooks"
	@echo "  make install-no-hooks  Build and install app and CLI only (skip all hooks)"
	@echo "  make install-all-hooks Build and install app, CLI, and all supported hooks"
	@echo "  make uninstall         Remove app, CLI, LaunchAgent, and hooks"
	@echo "  make uninstall-purge   Uninstall everything and delete saved preferences"
	@echo "  make format            Format Swift files in place (swift format)"
	@echo "  make lint              Check Swift formatting and style strictly"
	@echo "  make lint-shell        Lint shell scripts with ShellCheck"
	@echo "  make ci                Run lint, coverage, and build (matches CI)"
	@echo "  make check-all         Run all lints, unit/hook/plugin tests, build, and E2E suites (alias: all-in)"
	@echo "  make all-in            Alias for check-all"
	@echo "  make clean             Remove build artifacts (.build, .build-swiftc, dist)"

test:
	./scripts/test.sh

test-opencode:
	node --test Tests/run-opencode-tests.ts
	python3 Tests/test_opencode_e2e.py

test-pi:
	node --test Tests/run-pi-tests.ts

install-opencode-plugin:
	bash ./scripts/install-opencode-plugin.sh

remove-opencode-plugin:
	bash ./scripts/install-opencode-plugin.sh --remove

test-agy:
	python3 Tests/test_agy_hooks.py

e2e: e2e-agy e2e-claude e2e-codex e2e-opencode e2e-pi e2e-copilot

e2e-copilot:
	python3 scripts/e2e/run_copilot.py $(ARGS)

e2e-agy:
	python3 scripts/e2e/run_agy.py $(ARGS)

e2e-claude:
	python3 scripts/e2e/run_claude.py $(ARGS)

e2e-server:
	bash scripts/build-e2e-server.sh

e2e-codex: e2e-server
	python3 scripts/e2e/run_codex.py $(ARGS)

e2e-opencode:
	python3 scripts/e2e/run_opencode.py $(ARGS)

e2e-pi:
	python3 scripts/e2e/run_pi.py $(ARGS)

test-claude:
	python3 Tests/test_claude_hooks.py

test-copilot:
	python3 Tests/test_copilot_hooks.py

test-codex:
	python3 Tests/test_codex_hooks.py
	python3 Tests/test_codex_e2e.py

install-codex-hooks:
	python3 hooks/install-codex-hooks.py $(ARGS)

remove-codex-hooks:
	python3 hooks/install-codex-hooks.py --remove $(ARGS)

install-claude-hooks:
	python3 hooks/install-claude-hooks.py $(ARGS)

remove-claude-hooks:
	python3 hooks/install-claude-hooks.py --remove $(ARGS)

install-copilot-hooks:
	python3 hooks/install-copilot-hooks.py $(ARGS)

remove-copilot-hooks:
	python3 hooks/install-copilot-hooks.py --remove $(ARGS)

coverage:
	./scripts/test.sh --coverage

build:
	./scripts/build-app.sh

install:
	./scripts/install.sh $(ARGS)

install-no-hooks:
	./scripts/install.sh --no-hooks

install-all-hooks:
	./scripts/install.sh --all-hooks

uninstall:
	./scripts/uninstall.sh $(ARGS)

uninstall-purge:
	./scripts/uninstall.sh --purge-prefs

format:
	swift format --in-place --configuration .swift-format -r Sources Tests

lint:
	swift format lint --strict --configuration .swift-format -r Sources Tests

lint-shell:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck install.sh scripts/*.sh; \
	elif [ -n "$$CI" ]; then \
		echo "shellcheck not found (install via: brew install shellcheck)" >&2; \
		exit 1; \
	else \
		echo "Warning: shellcheck not found — skipping shell lint (install via: brew install shellcheck)" >&2; \
	fi

ci: lint coverage build

check-all: lint lint-shell coverage test-opencode test-pi test-agy test-claude test-copilot test-codex build e2e

all-in: check-all

clean:
	rm -rf .build .build-swiftc dist
