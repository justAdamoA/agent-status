<p align="center">
  <img src="assets/banner.jpg" alt="AgentStatus — Native macOS status lights for AI coding agents" width="100%" />
</p>

<h3 align="center">Always-on-top macOS status lights for AI coding agents.</h3>

<p align="center">
  Know when any agent finishes, fails, asks a question, or needs approval — without alt-tabbing back to your terminal.
</p>

<p align="center">
  <a href="https://github.com/justadamoa/agent-status/releases/latest"><img src="https://img.shields.io/github/v/release/justadamoa/agent-status?label=Release&color=0969da" alt="Latest Release" /></a>
  <a href="https://github.com/justadamoa/agent-status/actions/workflows/ci.yml"><img src="https://github.com/justadamoa/agent-status/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-Zero%20Deps-F05138?logo=swift&logoColor=white" alt="Pure Swift, Zero Dependencies" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2ea44f.svg" alt="License: MIT" /></a>
</p>

---

<!-- Tip: Replace this GIF with a crisp GitHub-hosted MP4/MOV video once recorded -->
<p align="center">
  <img src="assets/demo.gif" alt="AgentStatus workflow demo: Working border, Done/Question/Approval lights, hover card, and click-to-focus" width="760" />
</p>

## At a Glance

| Signal | Meaning |
| :---: | :--- |
| 🟠 | **Working** — glowing orange border while one or more agents are actively running (hover for live elapsed timers) |
| 🟢 | **Done** — turn finished |
| 🔴 | **Failed** — error, auth/rate limit, or token limit reached |
| 🔵 | **Question** — agent is waiting for your answer |
| 🟡 | **Approval** — agent is waiting for permission or review |

Click any lit light, hover row, or notification banner — or press a global hotkey (`⌃⌥⌘D` Done, `⌃⌥⌘F` Failed, `⌃⌥⌘Q` Question, `⌃⌥⌘A` Approval) — to **clear it and jump straight to the exact terminal tab/pane** that triggered it.

## Works With

<table align="center">
  <tr>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#antigravity-agy">
        <img src="assets/logos/antigravity.svg" width="36" height="36" alt="Antigravity" /><br />
        <strong>Antigravity</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#claude-code">
        <img src="assets/logos/claude.svg" width="36" height="36" alt="Claude Code" /><br />
        <strong>Claude Code</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#openai-codex-cli">
        <img src="assets/logos/codex.svg" width="36" height="36" alt="OpenAI Codex CLI" /><br />
        <strong>Codex CLI</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#github-copilot-cli">
        <img src="assets/logos/copilot.svg" width="36" height="36" alt="GitHub Copilot CLI" /><br />
        <strong>Copilot CLI</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#opencode-v2">
        <img src="assets/logos/opencode.svg" width="36" height="36" alt="OpenCode V2" /><br />
        <strong>OpenCode</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/INTEGRATIONS.md#pi-coding-agent">
        <img src="assets/logos/pi.svg" width="36" height="36" alt="Pi Coding Agent" /><br />
        <strong>Pi</strong>
      </a>
    </td>
    <td align="center" width="14%">
      <a href="docs/ARCHITECTURE.md#cli-usage">
        <img src="assets/logos/cli.svg" width="36" height="36" alt="Any CLI or Script" /><br />
        <strong>Any CLI</strong>
      </a>
    </td>
  </tr>
</table>

> **Platform:** macOS 14+ (Apple Silicon & Intel). Click-to-focus jumps to the exact tab/pane in **iTerm2** & **tmux**, and activates the host app for any other terminal or IDE. See [Integrations & Limits](docs/INTEGRATIONS.md) for per-tool details.

## Highlights

- **Pure native Swift, zero dependencies** — no Electron, no Node runtime, no Homebrew required, ~0% CPU when idle.
- **100% local & fail-open** — communicates over a private Unix socket (`0600`), no network ports, no telemetry, never blocks your agent.
- **Always visible, never in the way** — floats across all Spaces and fullscreen apps without stealing focus, or switch to the **Expanded Menu Bar** widget (4 live SF Symbol counters, unified hover overview, and click-to-focus right in the top bar across all displays) and hide the floating widget for a persisted menu-bar-only setup. Pick from 4 floating shapes (`Vertical Pill`, `Horizontal Pill`, `2×2 Grid`, `4-Point Star`), 3 sizes, and Dark/Light/System themes.
- **Multi-agent & multi-tab ready** — tracks simultaneous sessions independently with count badges and per-session hover details.
- **Sounds, banners & Quiet Mode** — native macOS system sounds, optional Notification Center banners, and timed Quiet Mode.

<table>
  <tr>
    <td width="50%">
      <img src="assets/floating-pill.png" alt="Floating widget with orange working border and unified hover overview" /><br />
      <sub><strong>Floating widget + Unified Overview</strong> — live working timers and per-session summaries</sub>
    </td>
    <td width="50%">
      <img src="assets/menubar-expanded.png" alt="Expanded menu bar widget with 4 live counters and unified hover overview" /><br />
      <sub><strong>Expanded Menu Bar</strong> — 4 live counters, working border, and unified hover overview</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="assets/widget-shapes.png" alt="All 4 widget shapes and border styles: Vertical Pill, Horizontal Pill, 2x2 Grid, and 4-Point Star" /><br />
      <sub><strong>4 shapes &amp; custom borders</strong> — Vertical Pill, Horizontal Pill, 2×2 Grid, and 4-Point Star in Dark/Light themes</sub>
    </td>
    <td width="50%">
      <img src="assets/menubar-menu.png" alt="Compact 2x2 cube menu bar icon and settings menu" /><br />
      <sub><strong>Compact 2×2 cube icon &amp; menu</strong> — quick access to all layouts, borders, audio, and hotkeys</sub>
    </td>
  </tr>
</table>

## Quick Install

Requires **macOS 14+** and Apple Command Line Tools (`xcode-select --install`; full Xcode is not needed).

**One-line installer (recommended):**

```bash
curl -fsSL https://agentstatus.app/install.sh | bash
```

**Or via Homebrew:**

```bash
brew install justadamoa/tap/agent-status
"$(brew --prefix agent-status)/share/agent-status/setup-hooks.sh"
open "$(brew --prefix agent-status)/AgentStatus.app"
```

**Or build from a git clone:**

```bash
git clone https://github.com/justadamoa/agent-status.git && cd agent-status && make install
```

All three flows compile native binaries locally (no Gatekeeper warning) and wire up hooks **only for agents already detected on your Mac**.

- **Update anytime:** `agent-status update` (or `brew upgrade agent-status` for Homebrew installs).
- **Exact iTerm2 tab focus:** Allow **AgentStatus → iTerm2** in *System Settings → Privacy & Security → Automation*.
- **Uninstall:** `agent-status uninstall` (or `"$(brew --prefix agent-status)/share/agent-status/setup-hooks.sh" --remove && brew uninstall agent-status` for Homebrew installs; add `--purge-prefs` to clear preferences, or `--claude`/`--codex`/`--copilot`/`--agy`/`--opencode`/`--pi` to remove one agent's hooks).

## Documentation

- **[Install & Permissions](docs/INSTALL.md)** — selective flags (`--agy`, `--codex`, `--opencode`, `--pi`, `--claude`, `--copilot`, `--no-hooks`), uninstall, and macOS Automation setup
- **[Supported Integrations & Limits](docs/INTEGRATIONS.md)** — event mappings, edge cases, and known limits for each agent
- **[Configuration & Menu Options](docs/CONFIGURATION.md)** — full widget, border, audio, notification, and Quiet Mode reference
- **[CLI & Architecture](docs/ARCHITECTURE.md)** — `agent-status` CLI commands, local Unix socket IPC, passive watcher, and privacy model
- **[Contributing & Development](CONTRIBUTING.md)** — running tests, coverage, linting, and project layout

## Roadmap

- [ ] Easier macOS distribution (signed `.dmg`)
- [ ] Codex shared-daemon exact-tab focus
- [ ] More CLI and desktop app integrations
- [ ] Windows & Linux support
- [ ] Mobile companion (iOS/Android push notifications)

## License

[MIT](LICENSE)
