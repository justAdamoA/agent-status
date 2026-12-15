.PHONY: help test coverage build install install-no-hooks install-all-hooks uninstall uninstall-purge format lint ci clean
.PHONY: test-opencode install-opencode-plugin remove-opencode-plugin

help:
	@echo "Available targets:"
	@echo "  make test              Run unit and app tests"
	@echo "  make test-opencode     Test OpenCode plugin and installer (Node.js 22.18+)"
	@echo "  make install-opencode-plugin Install only OpenCode plugin (requires existing CLI)"
	@echo "  make remove-opencode-plugin  Remove only OpenCode plugin"
	@echo "  make coverage          Run tests with llvm-cov coverage report"
	@echo "  make build             Build AgentStatus.app and CLI into ./dist"
	@echo "  make install           Build and install app, CLI, and auto-detected hooks"
	@echo "  make install-no-hooks  Build and install app and CLI only (skip all hooks)"
	@echo "  make install-all-hooks Build and install app, CLI, and all supported hooks"
	@echo "  make uninstall         Remove app, CLI, LaunchAgent, and hooks"
	@echo "  make uninstall-purge   Uninstall everything and delete saved preferences"
	@echo "  make format            Format Swift files in place (swift format)"
	@echo "  make lint              Check Swift formatting and style strictly"
	@echo "  make ci                Run lint, coverage, and build (matches CI)"
	@echo "  make clean             Remove build artifacts (.build, .build-swiftc, dist)"

test:
	./scripts/test.sh

test-opencode:
	node --test Tests/run-opencode-tests.ts

install-opencode-plugin:
	bash ./scripts/install-opencode-plugin.sh

remove-opencode-plugin:
	bash ./scripts/install-opencode-plugin.sh --remove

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

ci: lint coverage build

clean:
	rm -rf .build .build-swiftc dist
