import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { join } from "node:path";
import recordRexSession from "./record.js";

/** Only install this entry point on hosts that can initiate a move. */
export default function rexTransfer(pi: ExtensionAPI): void {
  recordRexSession(pi);
  if (!process.env.REX_BLOCK) return;
  pi.registerCommand("transfer", {
    description: "Open the Rex machine and Pi session picker",
    handler: async (_, ctx) => {
      await ctx.waitForIdle();
      const cli = process.env.REX_BIN_DIR ? join(process.env.REX_BIN_DIR, "rex") : "rex";
      const result = await pi.exec(cli, ["do", "transfer_pi_session"]);
      if (result.code !== 0) {
        ctx.ui.notify(
          (result.stderr || result.stdout).trim() || "Rex transfer action unavailable",
          "error",
        );
      }
    },
  });
}
