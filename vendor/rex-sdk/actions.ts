// Adapted from dmmulroy/rex-sdk (MIT). See README.md for provenance.
import { connect } from "node:net";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { WebSocket } from "ws";

const revision = 31;
const protocol = "rex.control.v1";

function localSocket(): string {
  const { REX_SERVER, XDG_RUNTIME_DIR, XDG_STATE_HOME } = process.env;
  if (REX_SERVER) {
    if (isAbsolute(REX_SERVER)) return REX_SERVER;
    if (REX_SERVER.startsWith("unix:///")) return decodeURIComponent(new URL(REX_SERVER).pathname);
    throw new Error("Rex Transfer requires a local Rex socket");
  }
  if (process.platform === "darwin") return join(homedir(), "Library/Application Support/rex/server.sock");
  if (process.platform === "linux" && XDG_RUNTIME_DIR) return join(XDG_RUNTIME_DIR, "rex/server.sock");
  return join(XDG_STATE_HOME || join(homedir(), ".local/state"), "rex/run/server.sock");
}

function request(method: string, payload: object, session?: string): Promise<unknown> {
  const path = localSocket();
  return new Promise((resolve, reject) => {
    // ws+unix URLs cannot represent macOS Application Support paths reliably.
    const socket = new WebSocket("ws://localhost/api/control", [protocol], {
      createConnection: () => connect({ path }),
      perMessageDeflate: false,
    });
    // client.action needs an attachment on this same connection.
    const steps = session
      ? [{ method: "session.attach", payload: { session_id: session } }, { method, payload }]
      : [{ method, payload }];
    let id = 0;
    function sendNext() {
      const step = steps[id++];
      socket.send(JSON.stringify({ type: "request", id: String(id), ...step }));
    }
    const timer = setTimeout(() => {
      reject(new Error(`Rex ${method} timed out`));
      socket.terminate();
    }, session ? 360_000 : 1500);
    socket.on("error", reject);
    socket.once("close", () => {
      clearTimeout(timer);
      reject(new Error(`Rex disconnected during ${method}`));
    });
    socket.once("open", () => socket.send(JSON.stringify({
      type: "hello", api_revision: revision, api_min_revision: revision,
      client: { kind: "agent", name: "rex-transfer" },
    })));
    socket.on("message", (data) => {
      try {
        const message = JSON.parse(data.toString());
        if (!id) {
          if (message.type !== "welcome" || message.protocol !== protocol || message.api_revision !== revision) {
            throw new Error("Incompatible Rex control handshake");
          }
          return sendNext();
        }
        if (message.type !== "response" || message.id !== String(id)) return;
        if (message.error) throw new Error(message.error.message || `Rex ${method} failed`);
        if (id < steps.length) return sendNext();
        resolve(message.payload);
      } catch (error) {
        reject(error);
      }
      clearTimeout(timer);
      socket.close();
    });
  });
}

export async function hasServerAction(name: string): Promise<boolean> {
  const reply = await request("client.keymap", { server_actions: "configured" }) as {
    actions?: { name: string }[];
  };
  return Array.isArray(reply?.actions) && reply.actions.some((action) => action?.name === name);
}

export async function sessionForBlock(block: string): Promise<string> {
  const reply = await request("target.resolve", { kinds: ["block"], queries: [block] }) as {
    results?: { status: string; target?: { block_id: string; session_id: string } }[];
  };
  const result = reply?.results?.[0];
  const target = result?.target;
  if (result?.status !== "resolved" || target?.block_id !== block || !target.session_id) {
    throw new Error("Cannot find the Rex session for this pane");
  }
  return target.session_id;
}

export async function invokeAction(action: string, block: string): Promise<void> {
  const session = await sessionForBlock(block);
  // The initial picker can stay open while the user decides. Never retry a move.
  await request("client.action", { action, session_id: session, block_id: block }, session);
}
