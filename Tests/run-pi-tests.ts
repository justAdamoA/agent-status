import assert from "node:assert/strict";
import childProcess from "node:child_process";
import { readFileSync } from "node:fs";
import { mock, test } from "node:test";

// Every CLI call the extension makes is recorded instead of spawned.
const calls: { sync: boolean; args: string[] }[] = [];
childProcess.execFile = ((_file: string, args: string[], _options: any, callback: any) => {
  calls.push({ sync: false, args });
  queueMicrotask(() => callback(null));
  return { unref() {} };
}) as typeof childProcess.execFile;
childProcess.execFileSync = ((_file: string, args: string[]) => {
  calls.push({ sync: true, args });
}) as typeof childProcess.execFileSync;

const { default: extension, findQuestion, settleOutcome, summary } = await import("../hooks/pi/agent-status.ts");
const fixtures = JSON.parse(readFileSync(new URL("./Fixtures/pi-captured.json", import.meta.url), "utf8"));

const ctx = (over: any = {}) => ({ mode: "tui", cwd: "/Users/me/my-project", sessionManager: { getSessionId: () => "sess-1" }, ...over });
const assistant = (stopReason: string, text = "All good.", errorMessage?: string) => ({
  role: "assistant", stopReason, errorMessage, content: [{ type: "thinking", thinking: "hmm" }, { type: "text", text }],
});

// A fake Pi: records handlers, and captures the process "exit" listener instead of registering a real one.
function load() {
  const handlers = new Map<string, (e: any, c: any) => void>();
  let exitListener: (() => void) | undefined;
  let exitRemoved = false;
  const realOn = process.on;
  process.on = ((event: string, fn: any) => (event === "exit" ? ((exitListener = fn), process) : realOn.call(process, event, fn))) as any;
  try {
    extension({ on: (name, handler) => void handlers.set(name, handler) });
  } finally {
    process.on = realOn;
  }
  return {
    emit(name: string, event: any = {}, c: any = ctx()) {
      const realOff = process.off;
      process.off = ((event: string, fn: any) => (event === "exit" && fn === exitListener ? ((exitRemoved = true), process) : realOff.call(process, event, fn))) as any;
      try {
        handlers.get(name)?.(event, c);
      } finally {
        process.off = realOff;
      }
    },
    exit: () => (exitRemoved ? undefined : exitListener?.()),
    get exitRemoved() { return exitRemoved; },
    has: (name: string) => handlers.has(name),
  };
}
const run = (fn: (pi: ReturnType<typeof load>) => void) => {
  calls.length = 0;
  const pi = load();
  fn(pi);
  return calls.map((c) => (c.sync ? "sync:" : "") + c.args[0] + (c.args[0] === "set" ? ":" + c.args[1] : ""));
};
const settle = (pi: ReturnType<typeof load>, message: any, aborted = false) => {
  pi.emit("agent_end", { messages: [{ role: "user" }, message] });
  pi.emit("agent_settled", { aborted });
};

test("classifier matches every real captured reply (known false alarm documented)", () => {
  for (const reply of fixtures.replies) {
    const flagged = findQuestion(reply.text) !== null;
    if (reply.knownLimitation) assert.equal(flagged, true, `documented limitation changed: ${reply.knownLimitation}`);
    else assert.equal(flagged, reply.expected === "question", `${reply.expected}: ${reply.text.slice(-120)}`);
  }
});

test("classifier edge cases", () => {
  assert.equal(findQuestion("Which framework do you want?"), "Which framework do you want?");
  assert.ok(findQuestion("Should I use pytest？"), "full-width question mark");
  assert.equal(findQuestion("I need:\n\n1. Which language?\n2. Which database?\n3. Where is it?\n\nI'll wait."), "1. Which language?", "a list shows its first question");
  assert.ok(findQuestion("Pick a name:\n\n1. **Name:** What should it be called?\n\nI'll wait for your answer."));
  assert.ok(findQuestion("Both work. Tell me which one and I'll write the tests."));
  assert.equal(findQuestion("Done. Let me know if you'd like me to continue."), null);
  assert.equal(findQuestion("Done. Let me know how it goes."), null, "friendly closer");
  assert.equal(findQuestion("If any of these behaves oddly, tell me what you saw and I'll look at it."), null, "conditional offer (seen live)");
  assert.equal(findQuestion("When you are back, tell me which one to pick."), null);
  assert.ok(findQuestion("Both work. Let me know which one you prefer."));
  assert.ok(findQuestion("If you want the tests, I need two things. Tell me what framework to use."), "a question after a condition still counts");
  assert.equal(findQuestion("Done. Just ask if you want more."), null);
  assert.equal(findQuestion("Use `a ? b : c`.\n\n```js\nconst x = ok ? 1 : 2?\n```\nDone."), null);
  assert.equal(findQuestion("See https://example.com/search?\nDone."), null);
  assert.equal(findQuestion("**Q: Is it fast?**\nA: Yes, very.\n\nThat is all."), null);
  assert.equal(findQuestion("Is it right? " + "x".repeat(700)), null, "question far from the end is not the ending");
  const early = "Did you type `/quit` or literally `/quite`? Pi has no `/quite` command, so it would have been sent to the model as a normal prompt, like `/exit` was earlier. The Done light would then have switched to 🟠 Working, not just disappeared. If Pi actually exited back to your shell, it was `/quit` and the check passed. If Pi was still running, it was a prompt, so send `/quit` once more and tell me what happens.";
  assert.ok(findQuestion(early), "a question opening a long final paragraph (seen live)");
  assert.ok(findQuestion("Do you want X? I can also do Y otherwise."), "question followed by more sentences on the same line");
  assert.equal(findQuestion("The result is a ? b : c in plain prose, so nothing is asked."), null, "prose ternary");
  assert.equal(findQuestion("Why does it work? Because the cache is keyed by URL. " + "It then reuses the entry. ".repeat(30)), null, "rhetorical question far above the end");
  assert.equal(findQuestion(""), null);
});

test("summary is one clean line of at most 140 characters", () => {
  assert.equal(summary("## **Done**\n\nSecond line"), "Done");
  assert.equal(summary("[link](http://x.y) text"), "link text");
  assert.equal(summary("2. Hosting: where?"), "Hosting: where?");
  assert.equal(Array.from(summary("a".repeat(300))).length, 140);
});

test("settleOutcome covers every stop reason", () => {
  assert.equal(settleOutcome(undefined), undefined);
  assert.equal(settleOutcome({ stopReason: "aborted", errorMessage: "", text: "" }), undefined);
  assert.deepEqual(settleOutcome({ stopReason: "stop", errorMessage: "", text: "All done." }), { status: "done", detail: "All done." });
  assert.equal(settleOutcome({ stopReason: "stop", errorMessage: "", text: "Which one?" })?.status, "question");
  assert.equal(settleOutcome({ stopReason: "toolUse", errorMessage: "", text: "" })?.status, "done");
  const failed = settleOutcome({ stopReason: "error", errorMessage: '401 {"error":{"code":"X","message":"Bad key, fix it."}}', text: "" });
  assert.deepEqual(failed, { status: "failed", detail: "Bad key, fix it." });
  assert.equal(settleOutcome({ stopReason: "error", errorMessage: "", text: "" })?.detail, "Pi request failed");
  assert.match(settleOutcome({ stopReason: "length", errorMessage: "", text: "half" })!.detail, /continue/);
});

test("a normal run reports Working then Done with the CLI arguments the app expects", () => {
  calls.length = 0;
  const pi = load();
  pi.emit("agent_start");
  settle(pi, assistant("stop", "Created the file."));
  assert.deepEqual(calls.map((c) => c.args), [
    ["working", "start", "--agent", "pi", "--project", "my-project", "--id", "sess-1"],
    ["set", "done", "--agent", "pi", "--project", "my-project", "--conversation-id", "sess-1", "--detail", "Created the file."],
  ]);
});

test("a question reply sets Question with the question as detail", () => {
  calls.length = 0;
  const pi = load();
  pi.emit("agent_start");
  settle(pi, assistant("stop", "Before I start:\n\n1. Which language do you want?\n\nI'll wait for your answer."));
  assert.deepEqual(calls[1].args.slice(0, 2), ["set", "question"]);
  assert.equal(calls[1].args.at(-1), "Which language do you want?");
});

test("print, json and rpc modes report nothing", () => {
  for (const mode of ["print", "json", "rpc", undefined]) {
    assert.deepEqual(run((pi) => {
      const c = ctx({ mode });
      pi.emit("agent_start", {}, c);
      pi.emit("agent_end", { messages: [assistant("stop")] }, c);
      pi.emit("agent_settled", { aborted: false }, c);
      pi.emit("session_shutdown", {}, c);
      pi.exit();
    }), []);
  }
});

test("a detail or project starting with -- cannot become a CLI flag", () => {
  calls.length = 0;
  const pi = load();
  pi.emit("agent_start", {}, ctx({ cwd: "/x/--odd" }));
  settle(pi, assistant("stop", "--force it"));
  assert.equal(calls[0].args[5], " --odd");
  assert.equal(calls[1].args.at(-1), " --force it");
});

test("fixtures: Pi's real event sequences produce the right lights", () => {
  const replay = (name: string) =>
    run((pi) => {
      for (const e of fixtures.sequences[name]) {
        if (e.ev === "agent_start") pi.emit("agent_start");
        else if (e.ev === "agent_end") pi.emit("agent_end", { messages: [assistant(e.stopReason, "ok", e.errorMessage ?? undefined)] });
        else if (e.ev === "agent_settled") pi.emit("agent_settled", { aborted: e.aborted });
        else if (e.ev === "session_shutdown") pi.emit("session_shutdown", { reason: e.reason });
        else if (e.ev === "process_exit") pi.exit();
      }
    });
  assert.deepEqual(replay("normalPrompt"), ["working", "set:done"]);
  assert.deepEqual(replay("multiTurnTools"), ["working", "set:done"]);
  assert.deepEqual(replay("steerWhileStreaming"), ["working", "set:done"]);
  assert.deepEqual(replay("followUpWhileStreaming"), ["working", "set:done"]);
  assert.deepEqual(replay("escWhileStreaming"), ["working", "clear"]);
  assert.deepEqual(replay("escWhileTool"), ["working", "clear"]);
  assert.deepEqual(replay("authError401"), ["working", "set:failed"]);
  // 4 attempts, 4 agent_end(error), but exactly one Failed and only at agent_settled.
  assert.deepEqual(replay("retryExhausted"), ["working", "working", "working", "working", "set:failed"]);
  // Esc during backoff settles with aborted=false: indistinguishable from a real failure, accepted.
  assert.deepEqual(replay("escDuringRetryBackoff"), ["working", "working", "set:failed"]);
  assert.deepEqual(replay("closeTabWhileWorking"), ["working", "clear", "clear"]);
});

test("quitting clears the session once and removes the exit hook; an idle tab close clears synchronously", () => {
  assert.deepEqual(run((pi) => {
    pi.emit("agent_start");
    settle(pi, assistant("stop"));
    pi.emit("session_shutdown", { reason: "quit" });
    assert.equal(pi.exitRemoved, true);
  }), ["working", "set:done", "clear"]);

  assert.deepEqual(run((pi) => {
    pi.emit("agent_start");
    settle(pi, assistant("stop"));
    pi.exit(); // tab closed while idle: process exit, no session_shutdown
  }), ["working", "set:done", "sync:clear"]);

  assert.deepEqual(run((pi) => pi.exit()), [], "an instance that never ran anything stays silent");
});

test("a new session id is used after /new", () => {
  calls.length = 0;
  const pi = load();
  pi.emit("agent_start", {}, ctx({ sessionManager: { getSessionId: () => "old" } }));
  pi.emit("session_shutdown", { reason: "new" });
  pi.emit("agent_start", {}, ctx({ sessionManager: { getSessionId: () => "new" } }));
  assert.deepEqual(calls.map((c) => c.args.at(-1)), ["old", "old", "new"]);
});

test("Working is refreshed every 60s during a run and stops at settle", () => {
  mock.timers.enable({ apis: ["setInterval"] });
  try {
    calls.length = 0;
    const pi = load();
    pi.emit("agent_start");
    mock.timers.tick(60_000);
    mock.timers.tick(60_000);
    assert.equal(calls.filter((c) => c.args[0] === "working").length, 3);
    pi.emit("agent_end", { messages: [assistant("stop")] });
    mock.timers.tick(60_000); // still running between agent_end and settle (retries)
    assert.equal(calls.filter((c) => c.args[0] === "working").length, 4);
    pi.emit("agent_settled", { aborted: false });
    mock.timers.tick(120_000);
    assert.equal(calls.filter((c) => c.args[0] === "working").length, 4);
  } finally {
    mock.timers.reset();
  }
});

test("fail open: a missing CLI or malformed events never throw into Pi", () => {
  const original = childProcess.execFile;
  childProcess.execFile = (() => { throw new Error("ENOENT"); }) as any;
  try {
    const pi = load();
    pi.emit("agent_start");
    pi.emit("agent_end", { messages: null });
    pi.emit("agent_end", undefined);
    pi.emit("agent_settled", undefined);
    pi.emit("agent_settled", { aborted: false }, undefined);
    pi.emit("session_shutdown");
  } finally {
    childProcess.execFile = original;
  }
});
