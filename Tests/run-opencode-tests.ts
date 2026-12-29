import assert from "node:assert/strict";
import childProcess, { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, chmodSync, existsSync, symlinkSync, rmSync, readdirSync, realpathSync } from "node:fs";
import { registerHooks, syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { pathToFileURL } from "node:url";
import { dirname, join, resolve } from "node:path";
import { setImmediate as tick } from "node:timers/promises";
import { test } from "node:test";

// OpenCode supplies this SDK at runtime; unit tests only need its registration contract.
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@opencode/plugin") {
      return { url: "data:text/javascript,export const Plugin = { define: value => value };", shortCircuit: true };
    }
    if (specifier === "@opencode/plugin/tui") return { url: pathToFileURL(resolve("Tests/stubs/opencode-tui.ts")).href, shortCircuit: true };
    if (specifier === "solid-js") return { url: pathToFileURL(resolve("Tests/stubs/solid-js.ts")).href, shortCircuit: true };
    if (specifier === "@opencode/plugin/rpc") {
      return { url: "data:text/javascript,export const Rpc = { define: value => value };", shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
});

const originalExecFile = childProcess.execFile;
const calls: { args: string[]; options: any }[] = [];
let failDelivery = false;
let delayedDelivery: (() => void) | undefined;
childProcess.execFile = ((_file: string, args: string[], options: any, callback: any) => {
  calls.push({ args, options });
  const complete = () => callback(failDelivery ? new Error("Unavailable") : null);
  if (delayedDelivery) delayedDelivery = complete;
  else queueMicrotask(complete);
  return {};
}) as typeof childProcess.execFile;
const syncCalls: { file: string; args: string[]; options: any }[] = [];
let failSync = false;
childProcess.execFileSync = ((file: string, args: string[], options: any) => {
  syncCalls.push({ file, args, options });
  if (failSync) throw new Error("Unavailable");
  return Buffer.alloc(0);
}) as typeof childProcess.execFileSync;
syncBuiltinESMExports();
const plugin = (await import("../hooks/opencode/agent-status.ts")).default;
const directory = process.cwd();

async function harness(options: { child?: boolean; reload?: boolean; get?: () => Promise<any>; context?: () => Promise<any> } = {}) {
  if (!options.reload) (globalThis as any).__agentStatusReloadFocus?.clear();
  calls.length = 0;
  failDelivery = false;
  delayedDelivery = undefined;
  const events: any[] = [];
  let wake: (() => void) | undefined;
  let consumed = 0;
  let subscribed: any;
  const messages = new Map<string, any[]>();
  let handlers: any;
  let disposed = false;
  const cleanup = await plugin.setup({
    location: { directory },
    rpc: { register: async (_rpc: any, impl: any) => { handlers = impl; return { dispose: async () => { disposed = true; } }; } },
    session: {
      get: options.get ?? (async () => ({ data: { location: { directory }, parentID: options.child ? "parent" : undefined, time: { busy: 1 } } })),
      context: options.context ?? (async ({ sessionID }: any) => ({ data: messages.get(sessionID) ?? [] })),
    },
    event: {
      async *subscribe(input: any) {
        subscribed = input;
        input.signal.addEventListener("abort", () => wake?.(), { once: true });
        while (!input.signal.aborted) {
          if (!events.length) await new Promise<void>((resolve) => { wake = resolve; });
          while (events.length && !input.signal.aborted) {
            yield events.shift();
            consumed++;
          }
        }
      },
    },
  });
  async function emit(type: string, data: any = { sessionID: "s1" }, location: any = { directory }, seq?: number) {
    const count = consumed + events.length + 1;
    events.push({ type, data, location, durable: seq === undefined ? undefined : { seq } });
    wake?.();
    for (let i = 0; consumed < count && i < 100; i++) await tick();
    assert.equal(consumed, count, "event stream still running");
    await tick();
  }
  async function finish(text = "All tests passed.", sessionID = "s1") {
    messages.set(sessionID, [{ id: "m1", type: "assistant", content: [{ type: "text", text }] }]);
    await emit("session.step.started", { sessionID, assistantMessageID: "m1" });
    await emit("session.execution.succeeded", { sessionID });
  }
  await tick();
  return { emit, finish, cleanup, messages, subscribed, bind: (input: any) => handlers.bind(input),
    bound: (sessionID: string) => handlers.bound({ sessionID }), disposed: () => disposed };
}

function actions() { return calls.map(({ args }) => args.slice(0, args[0] === "clear" ? 1 : 2).join(" ")); }

test("V2 execution maps Working/Done once and uses one explicit identity", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.finish();
  await h.emit("session.execution.succeeded");
  assert.deepEqual(actions(), ["working start", "set done"]);
  for (const { args } of calls) assert.ok(args.includes("opencode:s1"));
  assert.ok(h.subscribed.types.includes("permission.asked"));
  assert.ok(!h.subscribed.types.includes("session.text.delta"));
  assert.ok(!h.subscribed.types.includes("session.idle"));
  const count = calls.length;
  await h.cleanup();
  assert.equal(calls.length, count, "unload preserves completed light");
});

test("final plain-text questions follow tested Antigravity behavior", async () => {
  for (const [text, expected] of [
    ["All green.\n**Should I commit?**", "set question"],
    ["```\nconst text = 'question?';\n```", "set done"],
    ["https://example.com?foo=1", "set done"],
    ["Use [this guide](https://example.com).", "set done"],
  ]) {
    const h = await harness();
    await h.emit("session.execution.started");
    await h.finish(text);
    assert.equal(actions().at(-1), expected);
    if (expected === "set question") assert.equal(calls.at(-1)?.args.at(-1), "Should I commit?");
    await h.cleanup();
  }
});

test("explicit forms pause Working and clear when answered or cancelled", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("form.created", { form: { id: "f1", sessionID: "s1", title: "Choose a database" } });
  await h.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1" });
  assert.deepEqual(actions(), ["working start", "set question"]);
  await h.emit("form.replied", { id: "f1", sessionID: "s1", answer: {} });
  assert.equal(actions().at(-1), "working start");
  await h.emit("form.created", { form: { id: "f2", sessionID: "s1", title: "Choose a region" } });
  await h.emit("form.cancelled", { id: "f2", sessionID: "s1" });
  assert.equal(actions().at(-1), "working start");
  await h.cleanup();
});

test("permissions take priority, resolve by request ID, and do not duplicate alerts", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("form.created", { form: { id: "f1", sessionID: "s1", title: "Which branch?" } });
  const permission = { id: "p1", sessionID: "s1", action: "bash", message: "Run deployment?" };
  await h.emit("permission.asked", permission);
  const count = calls.length;
  await h.emit("permission.asked", permission);
  await h.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1" });
  assert.equal(calls.length, count);
  await h.emit("permission.asked", { ...permission, id: "p2", message: "Write file?" });
  await h.emit("permission.replied", { sessionID: "s1", requestID: "p1", reply: "once" });
  assert.equal(actions().at(-1), "set approval");
  assert.equal(calls.at(-1)?.args.at(-1), "Write file?");
  await h.emit("permission.replied", { sessionID: "s1", requestID: "p2", reply: "reject" });
  assert.equal(actions().at(-1), "set question");
  await h.emit("form.replied", { sessionID: "s1", id: "f1", answer: {} });
  assert.equal(actions().at(-1), "working start");
  await h.cleanup();
});

test("success waits for pending input; resolving input does not restart a finished run", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("form.created", { form: { id: "f1", sessionID: "s1", title: "Choose" } });
  await h.emit("session.execution.succeeded");
  assert.equal(actions().at(-1), "set question");
  await h.emit("form.replied", { sessionID: "s1", id: "f1", answer: {} });
  assert.equal(actions().at(-1), "set done");
  await h.cleanup();
});

test("idle forms clear without keeping a completed session in cleanup state", async () => {
  const h = await harness({ get: async () => ({ data: { location: { directory }, time: {} } }) });
  await h.emit("form.created", { form: { sessionID: "s1", id: "f1", title: "Choose" } });
  await h.emit("form.replied", { sessionID: "s1", id: "f1", answer: {} });
  assert.deepEqual(actions(), ["set question", "clear"]);
  const count = calls.length;
  await h.cleanup();
  assert.equal(calls.length, count);
});

test("failed metadata reads use known location but never guess an unknown location", async () => {
  const h = await harness({ get: async () => { throw new Error("Read failed"); } });
  await h.emit("session.execution.started");
  assert.equal(actions().at(-1), "working start");
  await h.cleanup();
  const unknown = await harness({ get: async () => ({}) });
  await unknown.emit("session.execution.started", { sessionID: "s1" }, null);
  assert.equal(calls.length, 0);
  await unknown.cleanup();
});

test("retry, auto-allowed tools, and individual tool errors are not terminal alerts", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("session.retry.scheduled");
  await h.emit("session.tool.failed");
  await h.emit("session.tool.success");
  assert.deepEqual(actions(), ["working start"]);
  await h.emit("session.execution.failed", { sessionID: "s1", error: { message: "Rate limit exceeded" } });
  assert.equal(actions().at(-1), "set failed");
  assert.equal(calls.at(-1)?.args.at(-1), "Rate limit exceeded");
  await h.cleanup();
});

test("terminal failure replaces stale pending input", async () => {
  const h = await harness();
  await h.emit("form.created", { form: { sessionID: "s1", id: "f1", title: "Choose" } });
  await h.emit("session.execution.failed", { sessionID: "s1", error: { message: "Execution failed" } });
  assert.deepEqual(actions(), ["set question", "set failed"]);
  const count = calls.length;
  await h.cleanup();
  assert.equal(calls.length, count);
});

test("interruption, archive, deletion, and moves clear only namespaced sessions", async () => {
  for (const event of ["session.execution.interrupted", "session.deleted", "session.archived", "session.moved"]) {
    const h = await harness();
    await h.emit("session.execution.started");
    await h.emit(event, { sessionID: "s1", reason: "user", location: { directory: "/elsewhere" } });
    assert.deepEqual(calls.at(-1)?.args, ["clear", "--conversation-id", "opencode:s1"]);
    await h.cleanup();
  }
});

test("unrelated locations and workspaces do not affect this instance", async () => {
  const h = await harness();
  await h.emit("session.execution.started", { sessionID: "other" }, { directory: "/unrelated" });
  await h.emit("permission.asked", { sessionID: "other", id: "p1", action: "bash" }, { directory, workspaceID: "remote" });
  assert.equal(calls.length, 0);
  await h.cleanup();
  const mismatch = await harness({ get: async () => ({ data: { location: { directory: "/other" } } }) });
  await mismatch.emit("session.execution.started");
  assert.equal(calls.length, 0);
  await mismatch.cleanup();
});

test("child completions stay quiet but child blockers remain visible", async () => {
  const h = await harness({ child: true });
  await h.emit("session.execution.started");
  assert.equal(calls.length, 0);
  await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "bash" });
  assert.equal(actions().at(-1), "set approval");
  await h.emit("permission.replied", { sessionID: "s1", requestID: "p1", reply: "always" });
  assert.equal(actions().at(-1), "clear");
  await h.finish();
  assert.ok(!actions().includes("set done"));
  await h.cleanup();
});

test("known child completions stay quiet when session metadata is missing or unreadable", async () => {
  for (const options of [{}, { get: async () => { throw new Error("Read failed"); } }]) {
    const h = await harness(options);
    await h.emit("session.execution.started");
    await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
    await h.emit("session.execution.started", { sessionID: "c1" });
    await h.finish("Child finished.", "c1");
    assert.deepEqual(actions(), ["working start"], "child never emits Working or Done without metadata");
    await h.finish("Root finished.");
    assert.deepEqual(actions(), ["working start", "set done"]);
    await h.cleanup();
  }
});

const subagentGet = async ({ sessionID }: any) => ({ data: { location: { directory }, parentID: sessionID === "c1" ? "s1" : undefined, time: { busy: 1 } } });

test("parent Done waits for a running subagent, then fires once (captured OpenCode 2.5.1 sequence)", async () => {
  const h = await harness({ get: subagentGet });
  await h.emit("session.execution.started");
  await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
  await h.emit("session.execution.started", { sessionID: "c1" });
  await h.finish("I started the explore subagent.");
  assert.deepEqual(actions(), ["working start"]);
  await h.emit("session.execution.succeeded", { sessionID: "c1" });
  await h.emit("session.execution.started");
  await h.finish("The directory has 4 files.");
  assert.deepEqual(actions(), ["working start", "set done"]);
  assert.equal(calls.at(-1)!.args.at(-1), "The directory has 4 files.");
  await h.cleanup();
});

test("parent Done is announced after a grace period if a finished subagent never wakes it", async () => {
  const h = await harness({ get: subagentGet });
  await h.emit("session.execution.started");
  await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
  await h.emit("session.execution.started", { sessionID: "c1" });
  await h.finish("I started the explore subagent.");
  await h.emit("session.execution.interrupted", { sessionID: "c1", reason: "user" });
  assert.ok(!actions().includes("set done"));
  await new Promise((resolve) => setTimeout(resolve, 1700));
  assert.equal(actions().filter((action) => action === "set done").length, 1);
  assert.equal(actions().at(-1), "set done");
  await h.cleanup();
});

const nestedGet = async ({ sessionID }: any) => ({
  data: { location: { directory }, parentID: { c1: "s1", g1: "c1" }[sessionID as string], time: { busy: 1 } },
});

test("parent Done waits for a nested subagent (OpenCode 2.6 allows two levels)", async () => {
  const h = await harness({ get: nestedGet });
  await h.emit("session.execution.started");
  await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
  await h.emit("session.execution.started", { sessionID: "c1" });
  await h.emit("session.created", { sessionID: "g1", parentID: "c1" });
  await h.emit("session.execution.started", { sessionID: "g1" });
  await h.finish("I started the explore subagent.");
  await h.emit("session.execution.succeeded", { sessionID: "c1" });
  await new Promise((resolve) => setTimeout(resolve, 1700));
  assert.deepEqual(actions(), ["working start"], "root must stay Working while the grandchild runs");
  await h.emit("session.execution.succeeded", { sessionID: "g1" });
  await h.emit("session.execution.started", { sessionID: "c1" });
  await h.finish("Explored.", "c1");
  await h.emit("session.execution.started");
  await h.finish("The directory has 4 files.");
  assert.deepEqual(actions(), ["working start", "set done"]);
  await h.cleanup();
});

test("a subagent that already finished does not hold the parent", async () => {
  const h = await harness({ get: subagentGet });
  await h.emit("session.execution.started");
  await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
  await h.emit("session.execution.started", { sessionID: "c1" });
  await h.emit("session.execution.succeeded", { sessionID: "c1" });
  await h.finish("All done.");
  assert.deepEqual(actions(), ["working start", "set done"]);
  await h.cleanup();
});

test("a running subagent job holds parent Done after the child execution succeeds", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const h = await harness({ get: subagentGet });
  try {
    await h.emit("session.execution.started");
    await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
    await h.emit("session.execution.started", { sessionID: "c1" });
    const job = { id: "j1", kind: "subagent", sessionID: "s1", childSessionID: "c1", status: "running" };
    await h.emit("experimental.job.updated", { info: job });
    await h.finish("Waiting for child background work.");
    await h.emit("session.execution.succeeded", { sessionID: "c1" });
    t.mock.timers.tick(30_000);
    await tick();
    assert.deepEqual(actions(), ["working start"], "child execution is not job completion");
    await h.emit("experimental.job.updated", { info: { ...job, status: "completed" } });
    await h.emit("session.execution.started");
    await h.finish("Main background finished.");
    t.mock.timers.tick(2000);
    await tick();
    assert.deepEqual(actions(), ["working start", "set done"]);
    assert.equal(calls.at(-1)?.args.at(-1), "Main background finished.");
  } finally {
    await h.cleanup();
  }
});

test("subagent jobs settle by job ID, including failure and cancellation, without a parent wakeup", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const h = await harness({ get: subagentGet });
  try {
    await h.emit("session.execution.started");
    const job = { kind: "subagent", sessionID: "s1", childSessionID: "c1", status: "running" };
    await h.emit("experimental.job.updated", { info: { ...job, id: "j1" } });
    await h.emit("experimental.job.updated", { info: { ...job, id: "j2" } });
    await h.finish("Waiting.");
    await h.emit("session.execution.succeeded", { sessionID: "c1" });
    await h.emit("experimental.job.updated", { info: { ...job, id: "j1", status: "error" } });
    t.mock.timers.tick(2000);
    await tick();
    assert.deepEqual(actions(), ["working start"]);
    await h.emit("experimental.job.updated", { info: { ...job, id: "j2", status: "cancelled" } });
    t.mock.timers.tick(2000);
    await tick();
    assert.deepEqual(actions(), ["working start", "set done"]);
  } finally {
    await h.cleanup();
  }
});

test("persistent shell jobs and malformed or unrelated job events do not hold parent Done", async () => {
  const h = await harness();
  try {
    await h.emit("session.execution.started");
    const job = { id: "j1", kind: "subagent", sessionID: "s1", childSessionID: "c1", status: "running" };
    await h.emit("experimental.job.updated", { info: { ...job, kind: "shell", persistent: true } });
    await h.emit("experimental.job.updated", { info: { ...job, id: "" } });
    await h.emit("experimental.job.updated", { info: { ...job, childSessionID: "" } });
    await h.emit("experimental.job.updated", { info: { ...job, status: "unknown" } });
    await h.emit("experimental.job.updated", { info: { ...job, childSessionID: "s1" } });
    await h.emit("experimental.job.updated", { info: job }, { directory: "/other" });
    await h.finish("All done.");
    assert.deepEqual(actions(), ["working start", "set done"]);
  } finally {
    await h.cleanup();
  }
});

test("a resumed parent step cancels its grace timer without another execution-start event", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const h = await harness({ get: subagentGet });
  try {
    await h.emit("session.execution.started");
    await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
    await h.emit("session.execution.started", { sessionID: "c1" });
    await h.finish("Waiting.");
    await h.emit("session.execution.succeeded", { sessionID: "c1" });
    await h.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m2" });
    t.mock.timers.tick(2000);
    await tick();
    assert.deepEqual(actions(), ["working start"]);
    await h.finish("Resumed parent finished.");
    assert.deepEqual(actions(), ["working start", "set done"]);
  } finally {
    await h.cleanup();
  }
});

test("nested subagent grace timers cannot release a still-running outer job", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const h = await harness({ get: nestedGet });
  try {
    await h.emit("session.execution.started");
    const outer = { id: "j1", kind: "subagent", sessionID: "s1", childSessionID: "c1", status: "running" };
    const inner = { id: "j2", kind: "subagent", sessionID: "c1", childSessionID: "g1", status: "running" };
    await h.emit("experimental.job.updated", { info: outer });
    await h.emit("session.execution.started", { sessionID: "c1" });
    await h.emit("experimental.job.updated", { info: inner });
    await h.finish("Child waiting.", "c1");
    await h.finish("Root waiting.");
    await h.emit("session.execution.succeeded", { sessionID: "g1" });
    await h.emit("experimental.job.updated", { info: { ...inner, status: "completed" } });
    t.mock.timers.tick(4000);
    await tick();
    assert.deepEqual(actions(), ["working start"], "outer job still waits for the child's remaining background work");
    await h.emit("experimental.job.updated", { info: { ...outer, status: "completed" } });
    await h.emit("session.execution.started");
    await h.finish("All nested work finished.");
    assert.deepEqual(actions(), ["working start", "set done"]);
  } finally {
    await h.cleanup();
  }
});

test("question detail uses the question text, not the generic form title (captured payload)", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("form.created", { form: { id: "f1", sessionID: "s1", title: "Questions", metadata: { kind: "question" },
    fields: [{ key: "q0", title: "Choose", description: "A or B?", type: "string" }] } });
  assert.equal(actions().at(-1), "set question");
  assert.equal(calls.at(-1)!.args.at(-1), "A or B?");
  await h.cleanup();
});

test("new execution invalidates an older asynchronous completion lookup", async () => {
  let complete!: (value: any) => void;
  const h = await harness({ context: () => new Promise((resolve) => { complete = resolve; }) });
  await h.emit("session.execution.started");
  await h.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1" });
  await h.emit("session.execution.succeeded");
  await h.emit("session.execution.started");
  complete({ data: [{ id: "m1", type: "assistant", content: [{ type: "text", text: "Old result" }] }] });
  await tick();
  assert.ok(!actions().includes("set done"));
  await h.cleanup();
});

test("CLI delivery stays ordered while a command is in flight", async () => {
  const h = await harness();
  delayedDelivery = () => {};
  await h.emit("session.execution.started");
  await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "bash" });
  assert.deepEqual(actions(), ["working start"]);
  const complete = delayedDelivery;
  delayedDelivery = undefined;
  complete?.();
  await tick();
  assert.deepEqual(actions(), ["working start", "set approval"]);
  await h.cleanup();
});

test("stale durable events do not regress current status", async () => {
  const h = await harness();
  await h.emit("session.execution.started", { sessionID: "s1" }, { directory }, 10);
  await h.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1" }, { directory }, 9);
  await h.emit("session.execution.failed", { sessionID: "s1", error: { message: "Old" } }, { directory }, 8);
  assert.deepEqual(actions(), ["working start"]);
  await h.cleanup();
});

test("preview errors and delivery errors fail open; older messages do not become a new question", async () => {
  const h = await harness({ context: async () => { throw new Error("Read failed"); } });
  failDelivery = true;
  await h.emit("session.execution.started");
  await h.finish();
  assert.equal(actions().at(-1), "set done");
  await h.cleanup();
  const old = await harness();
  old.messages.set("s1", [{ id: "old", type: "assistant", content: [{ type: "text", text: "Old question?" }] }]);
  await old.emit("session.execution.started");
  await old.emit("session.step.started", { sessionID: "s1", assistantMessageID: "new" });
  await old.emit("session.execution.succeeded");
  assert.equal(actions().at(-1), "set done");
  await old.cleanup();
});

test("unknown and malformed payloads do not issue sessionless commands", async () => {
  const h = await harness();
  await h.emit("unknown", {});
  await h.emit("form.created", { form: {} });
  await h.emit("session.execution.started", { sessionID: " " });
  await h.emit("permission.asked", { id: "p1", action: "bash" });
  await h.emit("permission.asked", { sessionID: "s1", id: "p1" });
  await h.emit("form.created", { form: { sessionID: "s1" } });
  assert.equal(calls.length, 0);
  await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "bash", message: 123 });
  assert.equal(calls.at(-1)?.args.at(-1), "Approve bash");
  await h.emit("form.created", { form: { sessionID: "s1", id: "f1", title: 123 } });
  await h.emit("permission.replied", { sessionID: "s1", requestID: "p1" });
  assert.equal(calls.at(-1)?.args.at(-1), "Waiting for your answer");
  await h.cleanup();
});

test("details beginning with CLI flags remain literal flag values", async () => {
  const h = await harness();
  await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "bash", message: "--conversation-id" });
  assert.equal(calls.at(-1)?.args.at(-1), " --conversation-id");
  assert.ok(calls.at(-1)?.args.includes("opencode:s1"));
  await h.cleanup();
});

test("snippets are bounded and unsafe terminal metadata is not forwarded", async () => {
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "bash", message: 'Run "$(touch /tmp/never)"; ' + "x".repeat(200) });
  assert.equal(Array.from(calls.at(-1)?.args.at(-1) ?? "").length, 140);
  const env = calls.at(-1)?.options.env;
  for (const key of ["TERM_PROGRAM", "__CFBundleIdentifier", "ITERM_SESSION_ID", "TERM_SESSION_ID", "TMUX_PANE"]) assert.equal(env[key], undefined);
  assert.equal(calls.at(-1)?.options.timeout, 1500);
  await h.cleanup();
});

test("terminal env reported by the TUI is forwarded for that session only, sanitized, and dropped with the session", async () => {
  const h = await harness();
  const env = { ITERM_SESSION_ID: "w0t1p0:ABC", TMUX_PANE: "%4", TERM_PROGRAM: "bad\nvalue", PATH: "/evil", __CFBundleIdentifier: 5 };
  assert.deepEqual(await h.bind({ sessionID: "s1", env }), {});
  await h.bind({ sessionID: "other", env: { TMUX_PANE: "%9" } });
  await h.emit("session.execution.started");
  const sent = calls.at(-1)?.options.env;
  assert.equal(sent.ITERM_SESSION_ID, "w0t1p0:ABC");
  assert.equal(sent.TMUX_PANE, "%4");
  assert.equal(sent.TERM_PROGRAM, undefined);
  assert.equal(sent.__CFBundleIdentifier, undefined);
  assert.notEqual(sent.PATH, "/evil");
  await h.emit("session.deleted");
  await h.emit("session.execution.started");
  assert.equal(calls.at(-1)?.options.env.ITERM_SESSION_ID, undefined);
  await h.cleanup();
  assert.ok(h.disposed(), "RPC registration is disposed on unload");
});

test("a subagent blocker uses the root session's terminal", async () => {
  const h = await harness({ get: subagentGet });
  await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
  await h.emit("session.execution.started");
  await h.emit("session.created", { sessionID: "c1", parentID: "s1" });
  await h.emit("permission.asked", { sessionID: "c1", id: "p1", action: "bash" });
  assert.equal(actions().at(-1), "set approval");
  assert.equal(calls.at(-1)?.options.env.TMUX_PANE, "%4");
  await h.cleanup();
});

test("late terminal binding refreshes only its Working session immediately and deduplicates identical binds", async () => {
  const h = await harness();
  try {
    assert.equal(await h.bound("s1"), false);
    await h.emit("session.execution.started");
    await h.emit("session.execution.started", { sessionID: "other" });
    assert.equal(calls[0].options.env.TMUX_PANE, undefined);
    const count = calls.length;
    await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
    await tick();
    assert.equal(await h.bound("s1"), true);
    assert.equal(await h.bound("other"), false);
    assert.equal(calls.length, count + 1);
    assert.equal(calls.at(-1)?.options.env.TMUX_PANE, "%4");
    assert.ok(calls.at(-1)?.args.includes("opencode:s1"));
    await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
    await tick();
    assert.equal(calls.length, count + 1, "identical rebind never refreshes or rings again");
    await h.emit("session.deleted");
    assert.equal(await h.bound("s1"), false);
  } finally {
    await h.cleanup();
  }
});

test("a binding received during Working delivery refreshes after the unbound command completes", async () => {
  const h = await harness();
  try {
    delayedDelivery = () => {};
    await h.emit("session.execution.started");
    await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
    const complete = delayedDelivery;
    delayedDelivery = undefined;
    complete?.();
    await tick();
    assert.deepEqual(actions(), ["working start", "working start"]);
    assert.equal(calls[0].options.env.TMUX_PANE, undefined);
    assert.equal(calls[1].options.env.TMUX_PANE, "%4");
  } finally {
    delayedDelivery = undefined;
    await h.cleanup();
  }
});

test("late binds never resend pending input or terminal alerts", async () => {
  const h = await harness();
  try {
    await h.emit("session.execution.started");
    await h.emit("permission.asked", { sessionID: "s1", id: "p1", action: "shell" });
    const pending = calls.length;
    await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
    await tick();
    assert.equal(calls.length, pending, "binding cannot ring Approval twice");
    await h.emit("permission.replied", { sessionID: "s1", requestID: "p1", reply: "once" });
    await h.finish();
    const finished = calls.length;
    await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%9" } });
    await tick();
    assert.equal(calls.length, finished, "binding cannot ring Done twice");
  } finally {
    await h.cleanup();
  }
});

test("active terminal focus survives reload before the TUI can rebind, but expires without a reload", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 100_000 });
  const h = await harness();
  await h.bind({ sessionID: "s1", env: { TMUX_PANE: "%4" } });
  await h.emit("session.execution.started");
  await h.cleanup();
  const resumed = await harness({ reload: true });
  await resumed.emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1" });
  await resumed.finish("Instant resumed reply.");
  assert.ok(calls.every(({ args, options }) => args[0] === "clear" || options.env.TMUX_PANE === "%4"));
  await resumed.cleanup();

  const abandoned = await harness();
  await abandoned.bind({ sessionID: "s1", env: { TMUX_PANE: "%9" } });
  await abandoned.emit("session.execution.started");
  await abandoned.cleanup();
  t.mock.timers.tick(5000);
  const later = await harness({ reload: true });
  await later.emit("session.execution.started");
  assert.equal(calls.at(-1)?.options.env.TMUX_PANE, undefined, "expired bindings never identify a new headless run");
  await later.cleanup();
});

test("first heartbeat refreshes even when initial CLI delivery finishes after the timer starts", async (t) => {
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: 100_000 });
  const h = await harness();
  delayedDelivery = () => {};
  await h.emit("session.execution.started");
  t.mock.timers.tick(250);
  const complete = delayedDelivery;
  delayedDelivery = undefined;
  complete?.();
  await tick();
  t.mock.timers.tick(59_750);
  await tick();
  assert.deepEqual(actions(), ["working start", "working start"]);
  await h.cleanup();
});

test("heartbeat refreshes running sessions, stops for blockers, and clears on unload", async (t) => {
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: 100_000 });
  const h = await harness();
  await h.emit("session.execution.started");
  t.mock.timers.tick(60_000);
  await tick();
  assert.deepEqual(actions(), ["working start", "working start"]);
  await h.emit("form.created", { form: { sessionID: "s1", id: "f1", title: "Choose" } });
  const count = calls.length;
  t.mock.timers.tick(120_000);
  await tick();
  assert.equal(calls.length, count);
  await h.cleanup();
  assert.equal(actions().at(-1), "clear");
  const after = calls.length;
  t.mock.timers.tick(120_000);
  await tick();
  assert.equal(calls.length, after);
});

test("real missing executable never breaks the plugin", async () => {
  childProcess.execFile = originalExecFile;
  syncBuiltinESMExports();
  const previous = process.env.AGENT_STATUS_CLI;
  process.env.AGENT_STATUS_CLI = "/nonexistent/agent-status";
  const h = await harness();
  await h.emit("session.execution.started");
  await h.emit("session.execution.interrupted");
  await h.cleanup();
  if (previous === undefined) delete process.env.AGENT_STATUS_CLI;
  else process.env.AGENT_STATUS_CLI = previous;
});

const tuiPlugin = (await import("../hooks/opencode/tui.ts")).default;
const solid = await import("./stubs/solid-js.ts");
const tuiSdk = await import("./stubs/opencode-tui.ts");

function tuiHarness(options: { failures?: number; sessionLocation?: any } = {}) {
  const binds: { input: any; options: any }[] = [];
  const listeners: { type: string; handler: (event: any) => void }[] = [];
  let failures = options.failures ?? 0;
  let unsubscribed = 0;
  let slot: any;
  solid.owner.cleanups.length = 0;
  const context = {
    location: { directory },
    client: { rpc: () => ({ bind: async (input: any, requestOptions: any) => {
      binds.push({ input, options: requestOptions });
      if (failures-- > 0) throw new Error("server part not ready");
      return {};
    } }) },
    data: {
      session: { get: () => options.sessionLocation && { location: options.sessionLocation } },
      location: { default: () => ({ directory: "/default" }) },
      on: (type: string, handler: (event: any) => void) => { listeners.push({ type, handler }); return () => { unsubscribed++; }; },
    },
    ui: { slot: (config: any) => { slot = config; return () => {}; } },
  };
  tuiSdk.setContext(context);
  (globalThis as any).__agentStatusTui?.shown.clear();
  const dispose = tuiPlugin.setup(context);
  const exitHandlers = process.listeners("exit").filter((listener) => listener.name === "clearShownLights");
  return {
    binds, listeners, slot, dispose, exitHandlers,
    mount: (sessionID: string) => slot.render({ sessionID }),
    unmount: () => solid.owner.cleanups.forEach((cleanup) => cleanup()),
    unsubscribed: () => unsubscribed,
  };
}

test("TUI part binds the session to this terminal's identity only, using the session's location", async () => {
  const saved = { ...process.env };
  Object.assign(process.env, { ITERM_SESSION_ID: "w0t3p0:ABC", TERM_PROGRAM: "iTerm.app", SECRET_TOKEN: "do-not-send" });
  delete process.env.TMUX_PANE;
  try {
    const h = tuiHarness({ sessionLocation: { directory: "/project" } });
    assert.equal(h.slot.append, "session.composer.top");
    assert.equal(h.mount("s1"), null);
    await tick();
    assert.equal(h.binds.length, 1);
    assert.equal(h.binds[0].input.sessionID, "s1");
    assert.equal(h.binds[0].input.env.ITERM_SESSION_ID, "w0t3p0:ABC");
    assert.equal(h.binds[0].input.env.TERM_PROGRAM, "iTerm.app");
    assert.equal(h.binds[0].input.env.SECRET_TOKEN, undefined);
    assert.equal(h.binds[0].input.env.TMUX_PANE, undefined);
    assert.deepEqual(h.binds[0].options.location, { directory: "/project" });
    h.unmount();
    const fallback = tuiHarness();
    fallback.mount("s2");
    await tick();
    assert.deepEqual(fallback.binds[0].options.location, { directory });
    fallback.unmount();
  } finally {
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
    Object.assign(process.env, saved);
  }
});

test("TUI part re-binds when its own session starts a turn, and stops after unmount", async () => {
  const h = tuiHarness();
  h.mount("s1");
  await tick();
  assert.deepEqual(h.listeners.map(({ type }) => type), ["session.execution.started", "session.step.started", "plugin.updated"]);
  h.listeners[0].handler({ data: { sessionID: "other" } });
  await tick();
  assert.equal(h.binds.length, 1);
  h.listeners[0].handler({ data: { sessionID: "s1" } });
  await tick();
  assert.equal(h.binds.length, 2);
  h.unmount();
  assert.equal(h.unsubscribed(), 3);
});

test("TUI part re-binds after plugin reload and resumed steps without a new execution", async () => {
  const h = tuiHarness();
  h.mount("s1");
  await tick();
  const step = h.listeners.find(({ type }) => type === "session.step.started");
  const reload = h.listeners.find(({ type }) => type === "plugin.updated");
  assert.ok(step && reload);
  step.handler({ data: { sessionID: "other" } });
  await tick();
  assert.equal(h.binds.length, 1);
  step.handler({ data: { sessionID: "s1" } });
  await tick();
  reload.handler({ data: {} });
  await tick();
  assert.equal(h.binds.length, 3);
  reload.handler({ data: {}, location: { directory: "/other" } });
  reload.handler({ data: {}, location: { directory, workspaceID: "other" } });
  await tick();
  assert.equal(h.binds.length, 3, "unrelated location reloads never rebind");
  h.unmount();
  step.handler({ data: { sessionID: "s1" } });
  reload.handler({ data: {} });
  await tick();
  assert.equal(h.binds.length, 3, "unmounted slots never rebind");
  assert.equal(h.unsubscribed(), 3);
});

test("TUI part retries while the server part loads and gives up after unmount", async () => {
  const retried = tuiHarness({ failures: 1 });
  retried.mount("s1");
  await new Promise((resolve) => setTimeout(resolve, 1200));
  assert.equal(retried.binds.length, 2, "second attempt succeeds");
  retried.unmount();
  const abandoned = tuiHarness({ failures: 5 });
  abandoned.mount("s1");
  await tick();
  abandoned.unmount();
  await new Promise((resolve) => setTimeout(resolve, 1200));
  assert.equal(abandoned.binds.length, 1, "no attempts after unmount");
});

test("TUI exit clears the lights of the sessions it showed, fails open, and unload removes the exit hook", async () => {
  syncCalls.length = 0;
  const h = tuiHarness();
  h.mount("s1");
  h.mount("s2");
  h.mount("s1");
  await tick();
  assert.equal(h.exitHandlers.length, 1);
  h.dispose();
  h.unmount();
  h.exitHandlers[0]();
  assert.deepEqual(syncCalls.map(({ args }) => args), [
    ["clear", "--conversation-id", "opencode:s1"],
    ["clear", "--conversation-id", "opencode:s2"],
  ]);
  assert.equal(syncCalls[0].options.timeout, 1500);
  failSync = true;
  try {
    assert.doesNotThrow(() => h.exitHandlers[0]());
  } finally {
    failSync = false;
  }
  assert.equal(tuiHarness().exitHandlers.length, 1, "reloading the plugin does not stack exit hooks");
});

test("installer/remover is isolated, idempotent, backed up, and refuses unmanaged files", () => {
  const home = mkdtempSync(join(realpathSync(tmpdir()), "agent-status-opencode-test-"));
  try {
    const config = join(home, "config with spaces");
    const dest = join(config, "opencode/plugins/agent-status/index.ts");
    const cli = join(home, ".local/bin/agent-status");
    const agy = join(home, ".gemini/config/hooks.json");
    const unrelated = join(config, "opencode/plugins/other.ts");
    mkdirSync(join(home, ".local/bin"), { recursive: true });
    mkdirSync(join(home, ".gemini/config"), { recursive: true });
    mkdirSync(join(config, "opencode/plugins"), { recursive: true });
    writeFileSync(cli, "#!/bin/sh\nexit 0\n");
    chmodSync(cli, 0o755);
    writeFileSync(agy, '{"keep":true}\n');
    writeFileSync(unrelated, "keep\n");
    const run = (...args: string[]) => spawnSync("bash", [resolve("scripts/install-opencode-plugin.sh"), ...args], {
      env: { ...process.env, HOME: home, XDG_CONFIG_HOME: config, TMPDIR: home, AGENT_STATUS_CLI: cli }, encoding: "utf8",
    });
    const installed = run();
    assert.equal(installed.status, 0, installed.stderr);
    assert.equal(readFileSync(dest, "utf8"), readFileSync("hooks/opencode/agent-status.ts", "utf8"));
    for (const name of ["rpc.ts", "tui.ts"]) assert.equal(readFileSync(join(dirname(dest), name), "utf8"), readFileSync(join("hooks/opencode", name), "utf8"));
    assert.match(run().stdout, /already installed/);
    const previous = readFileSync(dest, "utf8").split("\n")[0] + "\n// Previous managed version.\n";
    writeFileSync(dest, previous);
    assert.equal(run().status, 0);
    const backups = readdirSync(home).filter((name) => name.startsWith("agent-status-opencode-backup."));
    assert.ok(backups.some((name) => readFileSync(join(home, name, "index.ts"), "utf8") === previous));
    const configLink = join(home, "config-link");
    symlinkSync(config, configLink);
    const linked = spawnSync("bash", [resolve("scripts/install-opencode-plugin.sh")], {
      env: { ...process.env, HOME: home, XDG_CONFIG_HOME: configLink, AGENT_STATUS_CLI: cli }, encoding: "utf8",
    });
    assert.equal(linked.status, 1);
    assert.match(linked.stderr, /symlinked plugin path/);
    assert.equal(run("--remove").status, 0);
    assert.ok(!existsSync(dest) && !existsSync(join(dirname(dest), "rpc.ts")) && !existsSync(join(dirname(dest), "tui.ts")));
    assert.ok(readdirSync(home).some((name) => name.startsWith("agent-status-opencode-backup.")));
    assert.equal(run("--remove").status, 0);
    writeFileSync(dest, "user plugin\n");
    assert.equal(run().status, 1);
    assert.equal(run("--remove").status, 1);
    assert.equal(readFileSync(dest, "utf8"), "user plugin\n");
    rmSync(dest);
    symlinkSync(unrelated, dest);
    assert.equal(run().status, 1);
    assert.equal(run("--remove").status, 1);
    assert.equal(readFileSync(unrelated, "utf8"), "keep\n");
    assert.equal(readFileSync(agy, "utf8"), '{"keep":true}\n');
    assert.equal(run("--unknown").status, 2);
    rmSync(dest);
    rmSync(cli);
    assert.equal(run().status, 1);
    assert.ok(!existsSync(dest));
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
