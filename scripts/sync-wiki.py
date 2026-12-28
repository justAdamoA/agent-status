#!/usr/bin/env python3
"""Generate GitHub Wiki pages from repository docs.

Keeps docs/ and CONTRIBUTING.md as the single source of truth while
rewriting relative links so every link resolves cleanly on the Wiki.
"""

from __future__ import annotations

import argparse
import posixpath
import re
from pathlib import Path

PAGES: list[tuple[str, str, str]] = [
    ("docs/INSTALL.md", "Installation.md", "Installation & Permissions"),
    ("docs/INTEGRATIONS.md", "Integrations.md", "Supported Integrations & Limits"),
    ("docs/CONFIGURATION.md", "Configuration.md", "Configuration & Menu Options"),
    ("docs/ARCHITECTURE.md", "CLI-and-Architecture.md", "CLI Usage & Architecture"),
    ("CONTRIBUTING.md", "Contributing.md", "Contributing & Development"),
]

SOURCE_TO_WIKI_SLUG: dict[str, str] = {
    src: Path(dest).stem for src, dest, _ in PAGES
}

LINK_RE = re.compile(r"(!?\[[^\]]*\]\()([^)\s]+)(\))")
BACK_TO_README_RE = re.compile(r"^\[← Back to README\]\([^)]+\)\s*$")


def rewrite_links(text: str, source_rel: str, repo: str, ref: str) -> str:
    """Rewrite relative Markdown links outside fenced code blocks."""
    source_dir = posixpath.dirname(source_rel)
    blob_base = f"https://github.com/{repo}/blob/{ref}"
    repo_base = f"https://github.com/{repo}"

    def replace_match(match: re.Match[str]) -> str:
        prefix, target, suffix = match.groups()
        if prefix.startswith("!"):
            return match.group(0)
        if target.startswith(("#", "http://", "https://", "mailto:")):
            return match.group(0)

        path_part, sep, anchor = target.partition("#")
        fragment = f"#{anchor}" if sep else ""

        if path_part.startswith("/"):
            resolved = posixpath.normpath(path_part.lstrip("/"))
        else:
            joined = posixpath.join(source_dir, path_part) if source_dir else path_part
            resolved = posixpath.normpath(joined)

        if resolved in SOURCE_TO_WIKI_SLUG:
            return f"{prefix}{SOURCE_TO_WIKI_SLUG[resolved]}{fragment}{suffix}"
        if resolved == "README.md":
            return f"{prefix}{repo_base}{fragment}{suffix}"
        return f"{prefix}{blob_base}/{resolved}{fragment}{suffix}"

    out_lines: list[str] = []
    in_fence = False
    for line in text.splitlines(keepends=True):
        stripped = line.lstrip()
        if stripped.startswith("```") or stripped.startswith("~~~"):
            in_fence = not in_fence
            out_lines.append(line)
            continue
        if in_fence:
            out_lines.append(line)
        else:
            out_lines.append(LINK_RE.sub(replace_match, line))
    return "".join(out_lines)


def transform_doc(raw: str, source_rel: str, repo: str, ref: str) -> str:
    lines = raw.splitlines()

    # Drop the leading H1 (GitHub Wiki renders the page filename as H1)
    # and the "[← Back to README]" breadcrumb (replaced by _Sidebar.md).
    if lines and lines[0].startswith("# "):
        lines = lines[1:]
    while lines and not lines[0].strip():
        lines = lines[1:]
    if lines and BACK_TO_README_RE.match(lines[0].strip()):
        lines = lines[1:]
    while lines and not lines[0].strip():
        lines = lines[1:]

    body = "\n".join(lines).rstrip() + "\n"
    body = rewrite_links(body, source_rel, repo, ref)

    source_url = f"https://github.com/{repo}/blob/{ref}/{source_rel}"
    footer = f"\n---\n\n*Source: [`{source_rel}`]({source_url})*\n"
    return body + footer


def render_home(repo: str) -> str:
    return f"""Native macOS floating 4-light status indicator (`🟢 Done`, `🔴 Failed`, `🔵 Question`, `🟡 Approval` + `🟠 Working` border) for AI coding agents — built in pure Swift with zero dependencies and 100% local IPC.

## Guides

- **[Installation & Permissions](Installation)** — one-line installer, Homebrew, selective hook flags, updates, uninstall, and iTerm2 Automation setup
- **[Supported Integrations & Limits](Integrations)** — Antigravity (`agy`), Claude Code, OpenAI Codex CLI, GitHub Copilot CLI, OpenCode V2, and Pi Coding Agent
- **[Configuration & Menu Options](Configuration)** — widget shapes, sizes, themes, borders, sounds, Notification Center banners, hotkeys, and Quiet Mode
- **[CLI Usage & Architecture](CLI-and-Architecture)** — `agent-status` CLI commands, local Unix socket IPC, passive session watcher, and privacy model
- **[Contributing & Development](Contributing)** — running tests, coverage, formatting/linting, and project layout

## Quick Install

```bash
curl -fsSL https://agentstatus.app/install.sh | bash
```

See [Installation & Permissions](Installation) for Homebrew, local clone, and selective hook options.

## Links

- [Main Repository](https://github.com/{repo})
- [Latest Release](https://github.com/{repo}/releases/latest)
- [Website](https://agentstatus.app)
"""


def render_sidebar(repo: str) -> str:
    return f"""### AgentStatus

- [Home](Home)
- [Installation & Permissions](Installation)
- [Supported Integrations](Integrations)
- [Configuration & Menu](Configuration)
- [CLI & Architecture](CLI-and-Architecture)
- [Contributing](Contributing)

---

- [Repository](https://github.com/{repo})
- [Latest Release](https://github.com/{repo}/releases/latest)
- [Website](https://agentstatus.app)
"""


def render_footer(repo: str, ref: str) -> str:
    return f"""**AgentStatus** — [Repository](https://github.com/{repo}) · [Report an Issue](https://github.com/{repo}/issues) · [Releases](https://github.com/{repo}/releases/latest) · [Website](https://agentstatus.app) · [MIT License](https://github.com/{repo}/blob/{ref}/LICENSE)

*Wiki pages are auto-synced from `docs/` in the main repository — please open a PR there to suggest edits.*
"""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd(), help="Repository root")
    parser.add_argument("--out", type=Path, required=True, help="Output wiki directory")
    parser.add_argument("--repo", default="justadamoa/agent-status", help="GitHub owner/repo")
    parser.add_argument("--ref", default="main", help="Git ref for source blob links")
    args = parser.parse_args()

    args.out.mkdir(parents=True, exist_ok=True)

    (args.out / "Home.md").write_text(render_home(args.repo), encoding="utf-8")
    (args.out / "_Sidebar.md").write_text(render_sidebar(args.repo), encoding="utf-8")
    (args.out / "_Footer.md").write_text(render_footer(args.repo, args.ref), encoding="utf-8")

    for source_rel, dest_name, _ in PAGES:
        source_path = args.root / source_rel
        raw = source_path.read_text(encoding="utf-8")
        rendered = transform_doc(raw, source_rel, args.repo, args.ref)
        (args.out / dest_name).write_text(rendered, encoding="utf-8")


if __name__ == "__main__":
    main()
