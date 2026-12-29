// AgentStatus OpenCode V2 plugin. Managed by scripts/install-opencode-plugin.sh.
import { Rpc } from "@opencode/plugin/rpc";

// Terminal identity the shared OpenCode server cannot see; only the TUI process owns it.
export const terminalKeys = ["TERM_PROGRAM", "__CFBundleIdentifier", "ITERM_SESSION_ID", "TERM_SESSION_ID", "TMUX_PANE"] as const;

export const AgentStatusRpc = Rpc.define({
  id: "agent-status",
  methods: {
    bind: {
      input: {
        type: "object",
        properties: {
          sessionID: { type: "string" },
          env: { type: "object", additionalProperties: { type: "string" } },
        },
        required: ["sessionID", "env"],
        additionalProperties: false,
      },
      output: { type: "object", additionalProperties: false },
    },
    bound: {
      input: {
        type: "object",
        properties: { sessionID: { type: "string" } },
        required: ["sessionID"],
        additionalProperties: false,
      },
      output: { type: "boolean" },
    },
  },
  events: {},
});
