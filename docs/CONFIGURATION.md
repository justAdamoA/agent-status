# Configuration & Menu Options

[← Back to README](../README.md)

All visual and audio preferences are available from the same menu, opened from either the **menu bar icon** or a **right-click** (or Control-click) on the floating widget, and persist automatically across restarts in standard macOS `UserDefaults` (`com.justadamoa.agent-status`).

| Setting | Options | Default | Notes |
| --- | --- | --- | --- |
| **Menu Bar** | `Compact`, `Expanded` | `Compact` | `Compact` shows the 2×2 icon; `Expanded` replaces it with 4 fixed-width SF Symbol counters (`✓`, `✕`, `?`, `✋`) mirrored across all displays. Hover for a unified overview of all active & working sessions, left-click an active counter to focus its latest session, or right-click (or left-click a `0` counter) for the menu |
| **Hover** | `Unified`, `Per Light` | `Unified` | `Unified` shows one combined overview card (Working + active lights + `Clear All`) beside the floating widget; `Per Light` shows individual cards per LED and a separate Working card on the housing |
| **Format** | `Vertical Pill`, `Horizontal Pill`, `2×2 Grid`, `4-Point Star` | `Vertical Pill` | Resizes in place; hover card adapts to the chosen layout |
| **Size** | `Compact`, `Medium`, `Large` | `Medium` | Scales LEDs, housing, grip dots, and count badges |
| **Theme** | `Dark`, `Light`, `System` | `Dark` | Switches floating widget and hover card appearance (`System` follows macOS Appearance) |
| **LED Symbols** | On / Off | On | Shows crisp SF Symbols inside each LED (`✓`, `✕`, `?`, `✋`) for colorblind accessibility |
| **Working Border** | `Off`, `Static`, `Pulsing` | `Pulsing` | Orange rim + grip indicator (and orange capsule on the Expanded menu bar) while one or more agents are actively working |
| **Working Border → Auto-Expire** | `5 minutes`, `15 minutes`, `1 hour`, `Never` | `5 minutes` | Automatically clears stale working sessions if an agent crashes; refreshed during active turns |
| **Base Border** | `Off`, `Static`, `Pulsing` · Intensity (`Subtle`, `Strong`) · Color (`Rainbow`, `Blue`, `Green`, `Red`, `Beige`, `Purple`) | `Off` (`Subtle` · `Blue`) | Optional decorative border when idle on both the floating widget and Expanded menu bar (overridden by the orange Working Border while active; `Pulsing` Rainbow gently rotates) |
| **Light Glow** | `Static`, `Pulsing` | `Pulsing` | Controls the outer glow animation on active 🟢🔴🔵🟡 lights |
| **Mute Audio** | On / Off | Off | Silences alert sounds while preserving your saved volume level |
| **Quiet Mode** | Until turned off, `15m`, `30m`, `1h`, `2h` | Off | Silences both audio and macOS notification banners (lights stay active) |
| **Audio → Volume** | `0% (Off)`, `25%`, `50%`, `75%`, `100%` | `75%` | Selecting a non-zero volume plays a quick preview ding |
| **Audio → Style** | `All the same ding`, `Different per status` | `Different per status` | Same: `Glass` for all · Different: 🟢 `Glass`, 🔴 `Basso`, 🔵 `Ping`, 🟡 `Submarine` |
| **Audio → Preview** | Preview Done / Failed / Question / Approval | — | Plays each status sound at the current volume |
| **Notifications → Enabled** | On / Off | On | Master switch to enable or completely disable top-right macOS notification banners |
| **Notifications → Skip When App Focused** | On / Off | On | Skips macOS notification banners when the agent's terminal/app is already frontmost (pill lights and sounds still trigger) |
| **Notifications → Types** | 🟢 `Done`, 🔴 `Failed`, 🔵 `Question`, 🟡 `Approval` | All checked | Toggle macOS notification banners per status; clicking a banner focuses that terminal and clears the light |
| **Hotkeys → Enabled** | On / Off | On | Global shortcuts (`⌃⌥⌘D` Done, `⌃⌥⌘F` Failed, `⌃⌥⌘Q` Question, `⌃⌥⌘A` Approval) that pop & focus one event at a time (no Accessibility permission required) |
| **Hotkeys → Order** | `Latest → Earliest`, `Earliest → Latest` | `Latest → Earliest` | Controls which waiting event is focused & dismissed first when multiple events share a light |
| **Watch Session Files** | On / Off | On | Passively watches local Claude Code (`~/.claude/projects`) and Codex (`~/.codex/sessions`) files as a zero-hook fallback (yields automatically when hooks are active) |
| **Test Lights** | Trigger Done / Failed / Question / Approval, Trigger All 4, Test/Stop Working Border | — | Quickly preview lights, sounds, notifications, and the working border |
| **Clear All** (`⌘K`) | — | — | Clears all 4 lights, all working sessions (orange border), and any pending approval timers |
| **Show / Hide Widget** | — | Shown | Hides or shows the floating widget while keeping the menu bar indicator active (persists across restarts for menu-bar-only mode) |
| **Reset Position** | — | — | Moves the widget back to the right edge of the display your cursor is on |
| **Launch at Login** | On / Off | Off | Installs/removes `~/Library/LaunchAgents/com.justadamoa.agent-status.plist` |
