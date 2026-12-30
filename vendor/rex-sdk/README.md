# Rex control adapter

Adapted from [Dillon Mulroy's rex-sdk at 50fd5f5](https://github.com/dmmulroy/rex-sdk/tree/50fd5f5a3a5a18503112824ee6f55085a7ad90a6) under the [MIT license](LICENSE).

The upstream library exports a build artifact that is not in its Git checkout.
Until a compatible library release is available, we use only the Unix socket
paths from `src/rex-config.ts`, the control handshake and request framing from
`src/rex-control.ts`, the session attachment from `src/rex-attachments.ts`, and the block lookup from `src/target-service.ts`.

This adaptation uses one short-lived local connection per operation. It replaces
Effect and generated schemas with promises and checks for the few fields we
read. It includes no Pi extension, tool registration or remote transport.

When upstream ships a consumable library, replace the functions imported
by `pi/index.ts`, verify discovery and invocation from a Rex pane, then remove
this directory and the direct WebSocket dependencies.
