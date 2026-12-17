// AgentStatus OpenCode V2 plugin. Managed by scripts/install-opencode-plugin.sh.
import { Plugin, usePlugin } from "@opencode/plugin/tui";
import { createEffect, onCleanup, untrack } from "solid-js";
import { AgentStatusRpc, terminalKeys } from "./rpc.ts";

// Tells the server plugin which terminal shows each session so a click on its light can focus it.
function Bind(props: { sessionID: string }): null {
  const context = usePlugin();
  createEffect(() => {
    const sessionID = props.sessionID;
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
    const stop = context.data.on("session.execution.started", (event) => {
      if (event.data.sessionID === sessionID) void bind(3);
    });
    onCleanup(() => {
      stopped = true;
      stop();
    });
  });
  return null;
}

export default Plugin.define({
  id: "agent-status",
  setup(context) {
    return context.ui.slot({
      append: "session.composer.top",
      render: (props) => Bind({ sessionID: props.sessionID }),
    });
  },
});
