# Pi entry points

- `index.ts`: peer installation. Registers the optional `/transfer` shortcut and loads the recorder.
- `record.ts`: standalone recorder for hosts that do not initiate moves. Does not expose a transfer command.

Load exactly one entry point. The package manifest selects the peer entry. Both write local records under `$XDG_STATE_HOME/pi-rex/blocks` or `~/.local/state/pi-rex/blocks`. Outside Rex neither entry point registers anything. See the [installation instructions](../README.md).
