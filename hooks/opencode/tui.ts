// AgentStatus OpenCode V2 plugin. Managed by scripts/install-opencode-plugin.sh.
import { execFileSync } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import { Plugin, usePlugin } from "@opencode/plugin/tui";
import { createEffect, onCleanup, untrack } from "solid-js";
import { AgentStatusRpc, terminalKeys } from "./rpc.ts";

// Tells the server plugin which terminal shows each session so a click on its light can focus it.
function Bind(props: { sessionID: string; shown: Set<string> }): null {
  const context = usePlugin();
  createEffect(() => {
    const sessionID = props.sessionID;
    props.shown.add(sessionID);
    const env: Record<string, string> = {};
    for (const key of terminalKeys) {
      const value = process.env[key];
      if (value) env[key] = value;
    }
    let stopped = false;
    // The server part may still be (re)loading; retry briefly, and rebind each turn in case it reloaded since.
    async function bind(attempts: number) {
      for (let i = 0; i < attempts && !stopped; i++) {
        try {
          // The RPC runs in the plugin instance of the session's location, not the server default.
          const location = context.data.session.get(sessionID)?.location ?? context.location ?? context.data.location.default();
          await context.client.rpc(AgentStatusRpc).bind({ sessionID, env }, { location });
          return;
        } catch {
          await new Promise((resolve) => setTimeout(resolve, 1000));
        }
      }
    }
    // untrack: reading the session's location must not make session updates re-run this effect.
    untrack(() => void bind(8));
    // A location reload resumes a step without starting another execution.
    const stops = (["session.execution.started", "session.step.started"] as const).map((type) => context.data.on(type, (event) => {
      if (event.data.sessionID === sessionID) void bind(3);
    }));
    stops.push(context.data.on("plugin.updated", (event) => {
      const location = context.data.session.get(sessionID)?.location ?? context.location ?? context.data.location.default();
      if (!event.location || (event.location.directory === location.directory && event.location.workspaceID === location.workspaceID)) void bind(8);
    }));
    onCleanup(() => {
      stopped = true;
      for (const stop of stops) stop();
    });
  });
  return null;
}

export default Plugin.define({
  id: "agent-status",
  setup(context) {
    // Plugin cleanup runs before the process exit event, so the exit hook must outlive it; keep one per process.
    const host = globalThis as typeof globalThis & { __agentStatusTui?: { shown: Set<string> } };
    if (!host.__agentStatusTui) {
      const shown = new Set<string>();
      host.__agentStatusTui = { shown };
      // The shared service never sees /exit, so the TUI clears its sessions' lights itself.
      // A session still working in the service brings its Working light back on the next heartbeat.
      process.once("exit", function clearShownLights() {
        const cli = process.env.AGENT_STATUS_CLI || join(homedir(), ".local", "bin", "agent-status");
        for (const sessionID of shown) {
          try {
            execFileSync(cli, ["clear", "--conversation-id", `opencode:${sessionID}`], { cwd: homedir(), timeout: 1500, stdio: "ignore" });
          } catch {
            // Fail open: a missing CLI or app must never block exiting.
          }
        }
      });
    }
    const { shown } = host.__agentStatusTui;
    return context.ui.slot({
      append: "session.composer.top",
      render: (props) => Bind({ sessionID: props.sessionID, shown }),
    });
  },
});
