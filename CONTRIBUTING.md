# Contributing & Development

[← Back to README](README.md)

## Local Development

Use `make` or `mise` (works with Apple Command Line Tools only — no Xcode or Homebrew packages required):

```bash
# Run unit & app/IPC tests (or with llvm-cov coverage report)
make test           # or: mise run test
make coverage       # or: mise run coverage

# OpenCode plugin and installer tests (Node.js 22.18+; no npm dependencies)
make test-opencode  # or: mise run test:opencode

# OpenCode live E2E tests (installed OpenCode V2; local mock API, no API keys)
make e2e-opencode
make e2e-opencode ARGS="--only subagent_no_early_done"

# Claude Code & GitHub Copilot CLI hook installer tests (Python 3 standard library; temp directories only)
make test-claude    # or: mise run test:claude
make test-copilot   # or: mise run test:copilot

# Pi extension tests (Node.js 22.18+; replays real captured Pi event sequences)
make test-pi        # or: mise run test:pi

# Format & lint Swift code (uses built-in Swift 6 `swift format` + .swift-format)
make format         # or: mise run format
make lint           # or: mise run lint

# Build release app bundle & CLI into ./dist
make build          # or: mise run build

# Run the full local CI check (lint + coverage + build)
make ci             # or: mise run ci
```

## Pull Requests

GitHub Actions ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs formatting/lint (`swift format`, `ShellCheck`), all test suites with coverage, and the release app build on `macos-15` for every PR.

Before opening a PR:

1. Run `make format && make ci` (or `mise run format && mise run ci`).
2. Use [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `ci:`, `refactor:`, `test:`).

## Project Layout

```text
Sources/
  AgentStatusCore/   # Shared models, Unix socket IPC client, agy/codex/claude/copilot hook classifiers, session file parser
  AgentStatusApp/    # macOS floating widget, hover card, menu bar, notifications, sound player, app focuser
  agent-status-cli/  # Native CLI (`set`, `working`, `clear`, `status`, `ping`, `hook <agy|codex|claude|copilot>`)
Tests/               # Core, app/IPC, OpenCode, hook installer, and Pi extension test suites
hooks/               # Antigravity, Codex, Claude Code, Copilot CLI, OpenCode, and Pi hook configs, extensions & installers
scripts/             # build-app.sh, test.sh, install.sh, uninstall.sh, generate-icon.swift
docs/                # Public user documentation (install, integrations, configuration, architecture)
.github/workflows/   # macOS CI workflow (format lint, tests with coverage, app build)
```
