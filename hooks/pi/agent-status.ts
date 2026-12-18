/**
 * AgentStatus extension for the Pi coding agent (https://pi.dev).
 * Installed to ~/.pi/agent/extensions/agent-status.ts (auto-discovered by Pi).
 *
 * Event mapping comes from a live capture of Pi 1.10.0 (docs/PI-CAPTURE-FINDINGS.md):
 *   agent_start   -> Working (re-sent on every retry, refreshed every 60s so Auto-Expire never fires mid-run)
 *   agent_end     -> remember the last assistant message only; it fires once per retry attempt, so it is never final
 *   agent_settled -> the only final signal: aborted -> clear, error/length -> Failed, question -> Question, else Done
 *   session_shutdown / process exit -> clear this session
 * Only interactive TUI sessions report; `pi -p`, JSON and RPC modes are ignored.
 */

import childProcess from "node:child_process";
import { homedir } from "node:os";
import { basename, join } from "node:path";

const CLI_PATH = process.env.AGENT_STATUS_CLI || join(homedir(), ".local", "bin", "agent-status");
const WORKING_REFRESH_MS = 60_000;

type Handler = (event: any, ctx: any) => void;
type ExtensionAPI = { on: (event: string, handler: Handler) => void };
type LastAssistant = { stopReason: string; errorMessage: string; text: string };

// A value starting with "--" would be parsed as a CLI flag.
const flagValue = (value: string): string => (value.startsWith("--") ? ` ${value}` : value);

// One-line, markdown-light summary, same shape as the other integrations (140 chars).
export function summary(text: string): string {
  const line = text.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1").split(/\r?\n/)
    .map((l) => l.trim()).find((l) => l && !/^(```|\||---)/.test(l)) ?? "";
  const cleaned = line.replace(/\*\*|__|`/g, "").replace(/^#+\s*/, "").replace(/^(?:[-*•]|\d+[.)])\s+/, "").trim();
  const chars = Array.from(cleaned);
  return chars.length <= 140 ? cleaned : chars.slice(0, 139).join("").trimEnd() + "…";
}

// Pi has no question UI: the model asks in plain text and the run ends exactly like Done. Tuned on real replies
// (Tests/Fixtures/pi-captured.json). Returns the line to show, or null when the reply is not a question.
// shortcut: text heuristic, a rhetorical "?" at the very end still counts, upgrade if Pi gains a native ask event.
const TAIL_CHARS = 600;
const LIST_CHARS = 1000;
const ASK = new RegExp(
  "\\b(tell me|please (tell|confirm|choose|pick|specify|reply|answer)|reply with|confirm|specify|choose|pick)\\b" +
    "[^.\\n]{0,40}\\b(which|what|whether|where|how|who|your (choice|preference|answer))\\b" +
    "|\\b(let me know|just say)\\b[^.\\n]{0,40}\\b(which|whether|your (choice|preference|answer))\\b" + // "let me know how it goes" is a closer
    "|\\bwait(ing)? for (your|you)\\b" +
    "|\\bbefore I (proceed|start|continue|go ahead)\\b[^.\\n]*\\b(need|answer|confirm)" +
    "|\\bI need (a few|two|three|some|the following)?\\s*(answers?|details?|information)\\b",
  "i",
);
const CONDITIONAL = /^\W*(if|when|whenever|once|should|in case|unless)\b/i; // "If it fails, tell me what you saw." is an offer

// A sentence-ending "?" (not the "a ? b" of prose ternaries), possibly followed by closing quotes or markdown.
const SENTENCE_END = /\S[?？][*_"')\]]*(?=\s|$)/g;

export function findQuestion(text: string): string | null {
  const t = text.replace(/```[\s\S]*?```/g, "\n").replace(/`[^`\n]*`/g, "x").replace(/https?:\/\/\S+/g, "url").trimEnd();
  const lines = t.split("\n");
  const starts: number[] = [];
  let pos = 0;
  for (const l of lines) {
    starts.push(pos);
    pos += l.length + 1;
  }
  // Characters after the last sentence-ending "?" on line i, or -1 when it has none (or it is an answered FAQ question).
  const after = (i: number): number => {
    const line = lines[i];
    if (/^[\s>*_#\-\d.)]*Q\s*[:.)]/i.test(line)) return -1; // "Q: ...?" FAQ label
    let end = -1;
    for (const m of line.matchAll(SENTENCE_END)) end = m.index + m[0].length;
    if (end < 0) return -1;
    const next = lines.slice(i + 1, i + 3).find((l) => l.trim()) ?? "";
    if (end === line.trimEnd().length && /^[\s*_]*A\s*[:.)]/i.test(next)) return -1; // answered right away
    return t.length - (starts[i] + end);
  };
  for (let i = lines.length - 1; i >= 0; i--) {
    const distance = after(i);
    if (distance < 0) continue;
    if (distance > TAIL_CHARS) break; // an older question is not the ending; the phrase check below may still apply
    let first = i; // a list of questions shows its first one
    for (let j = i - 1; j >= 0 && starts[i] - starts[j] <= LIST_CHARS; j--) if (after(j) >= 0) first = j;
    return lines[first].trim();
  }
  const lastParagraph = t.split(/\n\s*\n/).filter((p) => p.trim()).pop() ?? "";
  const asking = lastParagraph.slice(-TAIL_CHARS).split(/(?<=[.!?])\s+|\n+/).some((x) => !CONDITIONAL.test(x) && ASK.test(x));
  return asking ? lastParagraph : null;
}

function textOf(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.filter((b: any) => b?.type === "text" && typeof b.text === "string").map((b: any) => b.text).join("\n");
}

// What to show once Pi has settled; undefined means "nothing to show, just clear".
export function settleOutcome(last: LastAssistant | undefined): { status: string; detail: string } | undefined {
  if (!last || last.stopReason === "aborted") return undefined;
  if (last.stopReason === "error") {
    const apiMessage = /"message"\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(last.errorMessage)?.[1];
    return { status: "failed", detail: summary(apiMessage ?? last.errorMessage) || "Pi request failed" };
  }
  if (last.stopReason === "length") {
    return { status: "failed", detail: "Reply cut off (max tokens). Send 'continue' to resume." };
  }
  const question = findQuestion(last.text);
  if (question) return { status: "question", detail: summary(question) || "Waiting for your answer" };
  return { status: "done", detail: summary(last.text) || "Turn finished" };
}

function send(args: string[]): void {
  try {
    childProcess.execFile(CLI_PATH, args, { timeout: 1500 }, () => {})?.unref?.();
  } catch {
    // Fail open: Pi must never be disrupted by a missing CLI or app.
  }
}

function sendSync(args: string[]): void {
  try {
    childProcess.execFileSync(CLI_PATH, args, { timeout: 1000, stdio: "ignore" });
  } catch {
    // Same fail-open rule, used only while Pi is exiting.
  }
}

export default function (pi: ExtensionAPI) {
  let sessionId: string | undefined;
  let project = "pi";
  let last: LastAssistant | undefined;
  let refresh: ReturnType<typeof setInterval> | undefined;

  const working = () =>
    send(["working", "start", "--agent", "pi", "--project", flagValue(project), "--id", sessionId!]);
  const stopRefresh = () => {
    if (refresh) clearInterval(refresh);
    refresh = undefined;
  };
  const clear = (run: (args: string[]) => void) => {
    stopRefresh();
    if (sessionId) run(["clear", "--conversation-id", sessionId]);
  };
  // The idle tab-close case fires process exit without session_shutdown (observed), so clear there too.
  const onExit = () => clear(sendSync);
  process.on("exit", onExit);

  // Interactive TUI only; remembers which session this instance reports for.
  const track = (ctx: any): boolean => {
    if (ctx?.mode !== "tui") return false;
    try {
      sessionId = ctx.sessionManager?.getSessionId?.() || sessionId || `pi-${process.pid}`;
    } catch {
      sessionId = sessionId || `pi-${process.pid}`;
    }
    project = basename(typeof ctx.cwd === "string" ? ctx.cwd : process.cwd()) || "pi";
    return true;
  };
  // Handlers never throw into Pi.
  const on = (name: string, handler: Handler) =>
    pi.on(name, (event, ctx) => {
      try {
        handler(event, ctx);
      } catch {
        // ignore
      }
    });

  on("agent_start", (_event, ctx) => {
    if (!track(ctx)) return;
    last = undefined;
    working();
    if (!refresh) {
      refresh = setInterval(working, WORKING_REFRESH_MS);
      refresh.unref?.();
    }
  });

  on("agent_end", (event, ctx) => {
    if (!track(ctx)) return;
    const messages: any[] = Array.isArray(event?.messages) ? event.messages : [];
    const message = [...messages].reverse().find((m) => m?.role === "assistant");
    last = message
      ? {
          stopReason: String(message.stopReason ?? ""),
          errorMessage: typeof message.errorMessage === "string" ? message.errorMessage : "",
          text: textOf(message.content),
        }
      : undefined;
  });

  on("agent_settled", (event, ctx) => {
    if (!track(ctx)) return;
    stopRefresh();
    const outcome = event?.aborted ? undefined : settleOutcome(last);
    if (!outcome) return clear(send);
    send(["set", outcome.status, "--agent", "pi", "--project", flagValue(project),
      "--conversation-id", sessionId!, "--detail", flagValue(outcome.detail)]);
  });

  on("session_shutdown", () => {
    clear(send);
    process.off("exit", onExit);
  });
}
