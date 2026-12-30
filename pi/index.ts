import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { execFileSync } from "node:child_process";
import recordRexSession, { rexCliPath } from "./record.js";

const transferAction = "transfer_pi_session";

function hasTransferAction(): boolean {
  try {
    // REX_CLIENT selects client actions; the transfer action belongs to the server.
    const env = { ...process.env };
    delete env.REX_CLIENT;
    const output = execFileSync(rexCliPath(), ["--autostart=false", "actions", "--json"], {
      encoding: "utf8",
      env,
      timeout: 1500,
      stdio: ["ignore", "pipe", "ignore"],
    });
    const { actions } = JSON.parse(output);
    return Array.isArray(actions) && actions.some((action) => action?.name === transferAction);
  } catch {
    // A missing or older Rex CLI must not prevent session discovery.
    return false;
  }
}

export default function rexTransfer(pi: ExtensionAPI): void {
  if (!process.env.REX_BLOCK) return;
  recordRexSession(pi);
  if (!hasTransferAction()) return;

  pi.registerCommand("transfer", {
    description: "Open the Rex machine and Pi session picker",
    handler: async (_, ctx) => {
      await ctx.waitForIdle();
      const result = await pi.exec(rexCliPath(), ["do", transferAction]);
      if (result.code !== 0) {
        ctx.ui.notify(
          (result.stderr || result.stdout).trim() || "Rex transfer action unavailable",
          "error",
        );
      }
    },
  });
}
