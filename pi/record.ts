/** Passive installation: record this pane and display the relocation note.
 * Never register commands or open a connection to another host.
 */
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/** Set by transfer_pi_session/ports/pi_agent.lua when it starts pi on the target. */
export const TRANSFER_NOTE_ENV = "PI_REX_TRANSFER_NOTE";
const TRANSFER_NOTE_MESSAGE_TYPE = "rex-transfer";

export type PiRexSidecar = {
  agent: "pi";
  session_id: string;
  /** Absent for an ephemeral session, which can't be transferred. */
  session_file?: string;
  cwd: string;
  /** The pi process; Rex checks it is the pane's foreground process. */
  pid: number;
  rex_block: string;
  rex_session?: string;
  updated_at: string;
};

export function piRexSidecarDir(env: NodeJS.ProcessEnv = process.env): string {
  const stateHome = env.XDG_STATE_HOME || join(homedir(), ".local", "state");
  return join(stateHome, "pi-rex", "blocks");
}

export function piRexSidecarPath(rexBlock: string, env: NodeJS.ProcessEnv = process.env): string {
  return join(piRexSidecarDir(env), `${rexBlock.replace(/^block:/, "")}.json`);
}

/** Written atomically, so Rex never reads half a file. */
export function writePiRexSidecar(
  sidecar: PiRexSidecar,
  env: NodeJS.ProcessEnv = process.env,
): string {
  const path = piRexSidecarPath(sidecar.rex_block, env);
  mkdirSync(piRexSidecarDir(env), { recursive: true, mode: 0o700 });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(sidecar, null, 2)}\n`, { mode: 0o600, flag: "wx" });
  renameSync(tmp, path);
  return path;
}

/** Removes the pane's sidecar, but only if this process wrote it. */
export function removePiRexSidecar(
  rexBlock: string,
  pid: number,
  env: NodeJS.ProcessEnv = process.env,
): void {
  const path = piRexSidecarPath(rexBlock, env);
  try {
    const current = JSON.parse(readFileSync(path, "utf8")) as Partial<PiRexSidecar>;
    if (current.pid === pid) {
      rmSync(path, { force: true });
    }
  } catch {
    // Already gone or unreadable: nothing to remove.
  }
}

export function rexCliPath(): string {
  const binDir = process.env.REX_BIN_DIR;
  return binDir ? join(binDir, "rex") : "rex";
}

export default function recordRexSession(pi: ExtensionAPI): void {
  const rexBlock = process.env.REX_BLOCK;
  if (!rexBlock) {
    return;
  }

  let rexSession = process.env.REX_SESSION;
  if (!rexSession) {
    try {
      const location = JSON.parse(
        execFileSync(rexCliPath(), ["whoami", "--json"], { encoding: "utf8", timeout: 3000 }),
      );
      if (location.block_id === rexBlock) rexSession = location.session_id;
    } catch {
      // Older Rex versions can still resolve the block at transfer time.
    }
  }

  const recordSession = (ctx: ExtensionContext): void => {
    try {
      writePiRexSidecar({
        agent: "pi",
        session_id: ctx.sessionManager.getSessionId(),
        session_file: ctx.sessionManager.getSessionFile() ?? undefined,
        cwd: ctx.cwd,
        pid: process.pid,
        rex_block: rexBlock,
        rex_session: rexSession,
        updated_at: new Date().toISOString(),
      });
    } catch (error) {
      ctx.ui.notify(`rex-transfer: can't write the sidecar: ${String(error)}`, "warning");
    }
  };

  pi.on("session_start", async (_event, ctx) => {
    recordSession(ctx);

    // Only the first session of a pi that Rex started for a transfer gets the note.
    const note = process.env[TRANSFER_NOTE_ENV];
    if (note) {
      delete process.env[TRANSFER_NOTE_ENV];
      pi.sendMessage({ customType: TRANSFER_NOTE_MESSAGE_TYPE, content: note, display: true });
    }
  });

  // A new conversation can acquire its saved file only after the first turn.
  pi.on("agent_end", (_event, ctx) => recordSession(ctx));

  pi.on("session_shutdown", async (event) => {
    // On new/resume/fork the next session_start rewrites the sidecar.
    if (event.reason === "quit") {
      removePiRexSidecar(rexBlock, process.pid);
    }
  });
}
