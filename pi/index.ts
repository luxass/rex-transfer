import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { hasServerAction, invokeAction } from "../vendor/rex-sdk/actions.js";
import recordRexSession from "./record.js";

const transferAction = "transfer_pi_session";

export default async function rexTransfer(pi: ExtensionAPI): Promise<void> {
  const block = process.env.REX_BLOCK;
  if (!block) return;
  recordRexSession(pi);
  if (!(await hasServerAction(transferAction).catch(() => false))) return;

  pi.registerCommand("transfer", {
    description: "Open the Rex machine and Pi session picker",
    handler: async (_, ctx) => {
      await ctx.waitForIdle();
      try {
        await invokeAction(transferAction, block);
      } catch (error) {
        ctx.ui.notify(error instanceof Error ? error.message : String(error), "error");
      }
    },
  });
}
