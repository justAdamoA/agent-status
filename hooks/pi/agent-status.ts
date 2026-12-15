/**
 * AgentStatus extension for the Pi coding agent (badlogic/pi-mono).
 * Installed to ~/.pi/agent/extensions/agent-status.ts (auto-discovered by Pi).
 */

import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { basename, join } from "node:path";

const CLI_PATH = process.env.AGENT_STATUS_CLI || join(homedir(), ".local", "bin", "agent-status");

type ExtensionAPI = {
  on: (event: string, handler: (event: any, ctx: any) => void | Promise<void>) => void;
};

function notify(args: string[]): void {
  try {
    const child = execFile(CLI_PATH, args, { timeout: 1500 }, () => {
      // Fail open silently if AgentStatus app isn't running
    });
    child.unref();
  } catch {
    // Ignore errors so Pi is never disrupted
  }
}

function getSessionId(ctx: any): string {
  const fromManager = ctx?.sessionManager?.getSessionId?.();
  if (typeof fromManager === "string" && fromManager.length > 0) return fromManager;
  if (typeof ctx?.sessionId === "string" && ctx.sessionId.length > 0) return ctx.sessionId;
  return `pi-${process.pid}`;
}

function getProjectName(ctx: any): string {
  const cwd = (typeof ctx?.cwd === "string" && ctx.cwd) ? ctx.cwd : process.cwd();
  return basename(cwd) || "pi";
}

function extractText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content
      .map((block: any) => (block && typeof block.text === "string" ? block.text : ""))
      .filter(Boolean)
      .join("\n");
  }
  return "";
}

function endsWithQuestion(text: string): boolean {
  const lines = text
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter(Boolean);
  const last = lines[lines.length - 1];
  if (!last || last.startsWith("```")) return false;
  const cleaned = last.replace(/[*_"'`)\]]+$/, "");
  return cleaned.endsWith("?");
}

export default function (pi: ExtensionAPI) {
  const markWorking = (_event: any, ctx: any) => {
    const sessionId = getSessionId(ctx);
    const project = getProjectName(ctx);
    notify(["working", "start", "--agent", "pi", "--project", project, "--id", sessionId]);
  };

  pi.on("agent_start", markWorking);
  pi.on("turn_start", markWorking);

  pi.on("agent_end", (event: any, ctx: any) => {
    // If Pi is automatically retrying, stay in working state
    if (event?.willRetry) return;

    const sessionId = getSessionId(ctx);
    const project = getProjectName(ctx);
    const messages = Array.isArray(event?.messages) ? event.messages : [];

    // Find the last assistant message
    let lastAssistant: any = null;
    for (let i = messages.length - 1; i >= 0; i--) {
      if (messages[i]?.role === "assistant") {
        lastAssistant = messages[i];
        break;
      }
    }

    const stopReason = String(lastAssistant?.stopReason ?? "").toLowerCase();

    if (stopReason === "aborted") {
      notify(["clear", "--conversation-id", sessionId]);
      return;
    }

    if (stopReason === "error" || stopReason === "maxtokens") {
      const detail =
        typeof lastAssistant?.errorMessage === "string" && lastAssistant.errorMessage
          ? lastAssistant.errorMessage.slice(0, 120)
          : stopReason;
      notify([
        "set",
        "failed",
        "--agent",
        "pi",
        "--project",
        project,
        "--conversation-id",
        sessionId,
        "--detail",
        detail,
      ]);
      return;
    }

    const text = extractText(lastAssistant?.content);
    if (text && endsWithQuestion(text)) {
      notify([
        "set",
        "question",
        "--agent",
        "pi",
        "--project",
        project,
        "--conversation-id",
        sessionId,
        "--detail",
        "Waiting for your answer",
      ]);
      return;
    }

    notify([
      "set",
      "done",
      "--agent",
      "pi",
      "--project",
      project,
      "--conversation-id",
      sessionId,
      "--detail",
      "Turn finished",
    ]);
  });
}
