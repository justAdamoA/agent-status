// AgentStatus OpenCode V2 plugin. Managed by scripts/install-opencode-plugin.sh.
import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { basename, join, resolve, sep } from "node:path";
import { Plugin } from "@opencode/plugin";
import { AgentStatusRpc, terminalKeys } from "./rpc.ts";

const eventTypes = [
  "session.created", "session.execution.started", "session.step.started", "session.retry.scheduled",
  "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
  "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled",
  "session.deleted", "session.archived", "session.moved", "experimental.job.updated",
] as const;

type Location = { directory: string; workspaceID?: string };
type Session = { parentID?: string; location: Location; subpath?: string; time?: { busy?: number; idle?: number } };
type Event = { type: string; location?: Location; data?: any; durable?: { seq: number } };
type Context = {
  location: Location;
  rpc?: { register(rpc: unknown, handlers: unknown): Promise<{ dispose(): Promise<void> }> };
  event: { subscribe(options: { types: readonly string[]; signal: AbortSignal }): AsyncIterable<Event> };
  session: {
    get(input: { sessionID: string }, options: { signal: AbortSignal }): Promise<{ data: Session }>;
    context(input: { sessionID: string }, options: { signal: AbortSignal }): Promise<{ data: any[] }>;
  };
};
type State = {
  id: string;
  ready: Promise<Session | undefined>;
  directory: string;
  child: boolean;
  running?: boolean;
  messageID?: string;
  pending: Map<string, { status: string; detail: string }>;
  outcome?: { status: string; detail: string };
  clear: boolean;
  revision: number;
  seq: number;
  dirty: boolean;
  delivery?: Promise<void>;
  lastCommand?: string;
  lastWorkingAt: number;
  lastWorkingFocus?: string;
  held?: boolean;
  holdTimer?: ReturnType<typeof setTimeout>;
};

function nonEmpty(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function flagValue(value: string): string {
  return value.startsWith("--") ? ` ${value}` : value;
}

// Match the tested Antigravity question and Markdown preview behavior.
function summary(text: string): string {
  const line = text.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1").split(/\r?\n/)
    .map((line) => line.trim()).find((line) => line && !/^(```|\||---)/.test(line)) ?? "";
  const cleaned = line.replace(/\*\*|__|`/g, "").replace(/^#+\s*/, "").replace(/^[-*•]\s+/, "").trim();
  const chars = Array.from(cleaned);
  return chars.length <= 140 ? cleaned : chars.slice(0, 139).join("").trimEnd() + "…";
}

function isQuestion(text: string): boolean {
  const last = text.split(/\r?\n/).map((line) => line.trim()).filter(Boolean).at(-1);
  return !!last && !last.startsWith("```") && last.replace(/^[*_"'`)\]]+|[*_"'`)\]]+$/g, "").endsWith("?");
}

export default Plugin.define({
  id: "agent-status",
  setup(ctx: Context) {
    const controller = new AbortController();
    const states = new Map<string, State>();
    // Subagent links. shortcut: one parentOf entry per subagent session until it is deleted, fine for one plugin lifetime.
    const parentOf = new Map<string, string>();
    const liveChildren = new Map<string, Set<string>>();
    const subagentJobs = new Map<string, { parent: string; child: string }>();
    const cli = process.env.AGENT_STATUS_CLI || join(homedir(), ".local", "bin", "agent-status");
    let heartbeat: ReturnType<typeof setInterval> | undefined;
    // Terminal env reported by the TUI per session; the server itself has none (see send).
    const terminals = new Map<string, Record<string, string>>();
    // TUI RPC can arrive after an instant resumed reply; carry only active bindings across a short reload window.
    const host = globalThis as typeof globalThis & {
      __agentStatusReloadFocus?: Map<string, { env: Record<string, string>; expires: number }>;
    };
    const reloadFocus = host.__agentStatusReloadFocus ??= new Map();
    let registration: { dispose(): Promise<void> } | undefined;

    function matches(location: Location): boolean {
      return nonEmpty(location?.directory) && resolve(location.directory) === resolve(ctx.location.directory)
        && location.workspaceID === ctx.location.workspaceID;
    }

    async function read<T>(operation: (signal: AbortSignal) => Promise<T>): Promise<T | undefined> {
      const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(750)]);
      try {
        return await Promise.race([
          operation(signal),
          new Promise<undefined>((resolve) => {
            if (signal.aborted) resolve(undefined);
            else signal.addEventListener("abort", () => resolve(undefined), { once: true });
          }),
        ]);
      } catch {
        return undefined;
      }
    }

    function send(state: State, args: string[]): Promise<boolean> {
      const root = rootOf(state.id);
      const saved = reloadFocus.get(root);
      if (!terminals.has(root) && saved) {
        reloadFocus.delete(root);
        if (saved.expires > Date.now()) terminals.set(root, saved.env);
      }
      const env = { ...process.env, PWD: state.directory };
      // A shared OpenCode server does not identify the terminal belonging to this session; only a TUI-reported one is used.
      for (const key of terminalKeys) delete env[key];
      const focus = terminals.get(root);
      Object.assign(env, focus);
      return new Promise((resolve) => {
        try {
          execFile(cli, args, { env, cwd: args[0] === "clear" ? homedir() : state.directory, timeout: 1500, maxBuffer: 16_384 }, (error) => {
            if (!error && args[0] === "working") state.lastWorkingFocus = JSON.stringify(focus);
            resolve(!error);
          });
        } catch {
          resolve(false);
        }
      });
    }

    function rootOf(id: string): string {
      for (let i = 0; i < 8 && parentOf.has(id); i++) id = parentOf.get(id)!;
      return id;
    }

    function syncHeartbeat() {
      const active = [...states.values()].some((state) => state.running && !state.child && !state.pending.size && !state.outcome);
      if (!controller.signal.aborted && active && !heartbeat) {
        heartbeat = setInterval(() => {
          for (const state of states.values()) {
            if (state.running && !state.child && !state.pending.size && !state.outcome) {
              // The timer can start before the first CLI delivery finishes; do not skip its first refresh.
              state.lastWorkingAt = 0;
              schedule(state);
            }
          }
        }, 60_000);
        heartbeat.unref();
      } else if ((!active || controller.signal.aborted) && heartbeat) {
        clearInterval(heartbeat);
        heartbeat = undefined;
      }
    }

    async function flush(state: State) {
      const info = await state.ready;
      if (info) {
        if (!matches(info.location) && !state.clear) {
          states.delete(state.id);
          syncHeartbeat();
          return;
        }
        if (matches(info.location)) {
          const directory = resolve(info.location.directory, typeof info.subpath === "string" ? info.subpath : ".");
          if (directory === resolve(info.location.directory) || directory.startsWith(resolve(info.location.directory) + sep)) {
            state.directory = directory;
          }
        }
        state.child = parentOf.has(state.id) || nonEmpty(info.parentID);
        state.running ??= (info.time?.busy ?? 0) > (info.time?.idle ?? 0);
      }
      while (state.dirty && !controller.signal.aborted) {
        state.dirty = false;
        const revision = state.revision;
        let attention = [...state.pending.values()].find((request) => request.status === "approval")
          ?? state.pending.values().next().value;
        let outcome = state.outcome;
        if (!attention && outcome?.status === "done" && !state.child && state.messageID) {
          const result = await read((signal) => ctx.session.context({ sessionID: state.id }, { signal }));
          if (revision !== state.revision || controller.signal.aborted) continue;
          const messages = Array.isArray(result) ? result : result?.data;
          const message = messages?.find((message: any) => message.id === state.messageID && message.type === "assistant");
          const text = Array.isArray(message?.content) ? message.content
            .filter((part: any) => part.type === "text" && typeof part.text === "string")
            .map((part: any) => part.text).join("\n") : "";
          const question = isQuestion(text);
          const preview = question ? text.split(/\r?\n/).map((line) => line.trim()).filter(Boolean).at(-1) ?? "" : text;
          outcome = { status: question ? "question" : "done", detail: summary(preview) || "Turn finished" };
        }
        attention ??= state.child ? undefined : outcome;
        const id = `opencode:${state.id}`;
        const args = state.clear ? ["clear", "--conversation-id", id]
          : attention ? ["set", attention.status, "--agent", "opencode", "--project", flagValue(basename(state.directory) || "opencode"),
            "--conversation-id", id, "--detail", flagValue(attention.detail)]
          : state.running && !state.child ? ["working", "start", "--agent", "opencode", "--project",
            flagValue(basename(state.directory) || "opencode"), "--id", id]
          : state.lastCommand ? ["clear", "--conversation-id", id] : undefined;
        if (args) {
          const signature = JSON.stringify(args);
          const refresh = args[0] === "working" && Date.now() - state.lastWorkingAt >= 60_000;
          const focusChanged = args[0] === "working" && JSON.stringify(terminals.get(rootOf(state.id))) !== state.lastWorkingFocus;
          if (signature !== state.lastCommand || refresh || focusChanged) {
            if (await send(state, args)) {
              state.lastCommand = signature;
              if (args[0] === "working") state.lastWorkingAt = Date.now();
            }
          }
        }
        if (revision === state.revision && (state.clear || (!state.running && !state.pending.size))) states.delete(state.id);
      }
      syncHeartbeat();
    }

    function schedule(state: State) {
      state.dirty = true;
      if (state.delivery) return;
      state.delivery = flush(state).catch(() => {
        states.delete(state.id);
      }).finally(() => {
        state.delivery = undefined;
        if (state.dirty && states.get(state.id) === state && !controller.signal.aborted) schedule(state);
        syncHeartbeat();
      });
    }

    // OpenCode wakes a parent within milliseconds of its last subagent finishing; if it does not, announce Done after a grace period.
    function release(parentID: string) {
      const state = states.get(parentID);
      if (!state?.held || liveChildren.get(parentID)?.size) return;
      clearTimeout(state.holdTimer);
      state.holdTimer = setTimeout(() => {
        if (!state.held || liveChildren.get(parentID)?.size || controller.signal.aborted) return;
        state.held = false;
        state.running = false;
        state.outcome = { status: "done", detail: "Turn finished" };
        state.revision++;
        schedule(state);
        syncHeartbeat();
        const parent = parentOf.get(state.id);
        if (parent && !hasSubagentJob(state.id)) settle(state.id, parent);
      }, 1500);
      state.holdTimer.unref?.();
    }

    function settle(id: string, parent: string) {
      liveChildren.get(parent)?.delete(id);
      if (!liveChildren.get(parent)?.size) liveChildren.delete(parent);
      release(parent);
    }

    function hasSubagentJob(id: string): boolean {
      return [...subagentJobs.values()].some((job) => job.child === id);
    }

    function trackJob(data: any) {
      const info = data.info;
      if (info?.kind !== "subagent" || !nonEmpty(info.id) || !nonEmpty(info.sessionID) || !nonEmpty(info.childSessionID)
        || info.sessionID === info.childSessionID || !["running", "completed", "error", "cancelled"].includes(info.status)) return;
      const existing = subagentJobs.get(info.id);
      if (existing && (existing.parent !== info.sessionID || existing.child !== info.childSessionID)) return;
      if (info.status === "running") {
        const parent = info.sessionID;
        const child = info.childSessionID;
        subagentJobs.set(info.id, { parent, child });
        parentOf.set(child, parent);
        const live = liveChildren.get(parent) ?? new Set<string>();
        live.add(child);
        liveChildren.set(parent, live);
        clearTimeout(states.get(parent)?.holdTimer);
      } else {
        const job = existing;
        if (!job) return;
        subagentJobs.delete(info.id);
        if (!hasSubagentJob(job.child) && !liveChildren.get(job.child)?.size) settle(job.child, job.parent);
      }
    }

    function trackChild(type: string, id: string, data: any) {
      if (type === "session.created") {
        if (nonEmpty(data.parentID)) parentOf.set(id, data.parentID);
        return;
      }
      const parent = parentOf.get(id);
      if (!parent) return;
      if (type === "session.execution.started" || type === "session.step.started") {
        const live = liveChildren.get(parent) ?? new Set<string>();
        live.add(id);
        liveChildren.set(parent, live);
        return;
      }
      if (!["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.deleted", "session.archived", "session.moved"].includes(type)) return;
      // In OpenCode 2.7, the child execution can finish while its job waits for finite background work.
      // Persistent shells do not hold that job, so they never delay the parent's completion here.
      if (type === "session.execution.succeeded" && hasSubagentJob(id)) return;
      // A subagent that launched its own subagent is held until that one returns (see release).
      if (type === "session.execution.succeeded" && liveChildren.get(id)?.size) return;
      if (["session.deleted", "session.archived", "session.moved"].includes(type)) parentOf.delete(id);
      settle(id, parent);
    }

    function handle(event: Event) {
      if (!eventTypes.includes(event?.type as any) || !event.data || (event.location && !matches(event.location))) return;
      if (event.type === "experimental.job.updated") {
        trackJob(event.data);
        return;
      }
      const data = event.type === "form.created" ? event.data.form : event.data;
      const id = data?.sessionID;
      if (!nonEmpty(id)) return;
      if (["permission.asked", "form.created"].includes(event.type) && !nonEmpty(data.id)) return;
      if (event.type === "permission.asked" && !nonEmpty(data.action)) return;
      if (event.type === "session.step.started" && !nonEmpty(data.assistantMessageID)) return;
      trackChild(event.type, id, data);
      if (event.type === "session.deleted") {
        terminals.delete(id);
        reloadFocus.delete(id);
      }
      if (event.type === "session.created") return;
      const clearing = ["session.execution.interrupted", "session.deleted", "session.archived", "session.moved"].includes(event.type);
      let state = states.get(id);
      if (!state) {
        if (!["session.execution.started", "session.step.started", "permission.asked", "form.created"].includes(event.type) && !clearing) return;
        state = {
          id, directory: ctx.location.directory, child: parentOf.has(id), pending: new Map(), clear: false,
          revision: 0, seq: -1, dirty: false, lastWorkingAt: 0,
          ready: read((signal) => ctx.session.get({ sessionID: id }, { signal })).then((result) => {
            if (!result?.data && !event.location) throw new Error("Unknown session location");
            return result?.data;
          }),
        };
        states.set(id, state);
      }
      if (typeof event.durable?.seq === "number") {
        if (event.durable.seq <= state.seq) return;
        state.seq = event.durable.seq;
      }
      switch (event.type) {
        case "session.execution.started":
          clearTimeout(state.holdTimer);
          state.held = false;
          state.running = true;
          state.outcome = undefined;
          state.messageID = undefined;
          state.clear = false;
          break;
        case "session.step.started":
          clearTimeout(state.holdTimer);
          state.held = false;
          state.running = true;
          state.outcome = undefined;
          state.clear = false;
          state.messageID = data.assistantMessageID;
          break;
        case "permission.asked":
        case "form.created": {
          const status = event.type === "permission.asked" ? "approval" : "question";
          state.pending.set(`${status}:${data.id}`, { status, detail: summary(
            status === "approval" ? nonEmpty(data.message) ? data.message : `Approve ${data.action}`
              : [data.fields?.[0]?.description, data.fields?.[0]?.title, data.title].find(nonEmpty) ?? "Waiting for your answer") });
          break;
        }
        case "permission.replied":
          if (!nonEmpty(data.requestID)) return;
          state.pending.delete(`approval:${data.requestID}`);
          break;
        case "form.replied":
        case "form.cancelled":
          if (!nonEmpty(data.id)) return;
          state.pending.delete(`question:${data.id}`);
          break;
        case "session.execution.succeeded":
        case "session.execution.failed":
          // A parent that launched a subagent "succeeds" before the real answer; keep Working until the subagent returns.
          if (event.type.endsWith("succeeded") && liveChildren.get(id)?.size) {
            state.held = true;
            state.running = true;
            state.outcome = undefined;
            break;
          }
          clearTimeout(state.holdTimer);
          state.held = false;
          state.running = false;
          if (event.type === "session.execution.failed") state.pending.clear();
          state.outcome = event.type.endsWith("failed")
            ? { status: "failed", detail: summary(typeof data.error?.message === "string" ? data.error.message : "OpenCode execution failed") }
            : { status: "done", detail: "Turn finished" };
          break;
        default:
          if (clearing) {
            clearTimeout(state.holdTimer);
            state.held = false;
            state.clear = true;
            state.running = false;
            state.pending.clear();
          }
      }
      state.revision++;
      schedule(state);
      syncHeartbeat();
    }

    void Promise.resolve(ctx.rpc?.register(AgentStatusRpc, {
      bind: async (input: any) => {
        const env: Record<string, string> = {};
        for (const key of terminalKeys) {
          const value = input?.env?.[key];
          if (typeof value === "string" && value.length <= 256 && !/[\u0000-\u001f]/.test(value)) env[key] = value;
        }
        if (nonEmpty(input?.sessionID)) {
          const changed = JSON.stringify(terminals.get(input.sessionID)) !== JSON.stringify(env);
          terminals.set(input.sessionID, env);
          // Correct an unbound Working light without resending an attention or completion alert.
          if (changed) for (const state of states.values()) {
            if (rootOf(state.id) === input.sessionID && state.running && !state.child && !state.pending.size && !state.outcome && !state.clear) schedule(state);
          }
        }
        return {};
      },
      bound: async (input: any) => nonEmpty(input?.sessionID) && terminals.has(input.sessionID),
    })).then((result) => {
      if (controller.signal.aborted) void result?.dispose().catch(() => {});
      else registration = result;
    }).catch(() => {});

    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ types: eventTypes, signal: controller.signal })) handle(event);
      } catch {
        // Fail open if the server's event stream becomes unavailable.
      } finally {
        if (!controller.signal.aborted) await cleanup();
      }
    })();

    async function cleanup() {
      controller.abort();
      syncHeartbeat();
      void registration?.dispose().catch(() => {});
      const active = [...states.values()];
      for (const state of active) {
        const root = rootOf(state.id);
        const env = terminals.get(root);
        if (!env || state.clear || (!state.running && !state.pending.size)) continue;
        const saved = { env, expires: Date.now() + 5000 };
        reloadFocus.set(root, saved);
        const expiry = setTimeout(() => {
          if (reloadFocus.get(root) === saved) reloadFocus.delete(root);
        }, 5000);
        expiry.unref();
      }
      states.clear();
      for (const state of active) clearTimeout(state.holdTimer);
      await Promise.all(active.map(async (state) => {
        await state.delivery;
        if (!state.outcome || state.pending.size || state.clear) await send(state, ["clear", "--conversation-id", `opencode:${state.id}`]);
      }));
    }
    return cleanup;
  },
});
