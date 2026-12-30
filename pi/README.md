# Pi extension

Install the [same package](../README.md) on every machine. Its entry point, `index.ts`, does nothing outside Rex.

Inside Rex, `record.ts` maps each Pi session to its pane in `$XDG_STATE_HOME/pi-rex/blocks` or `~/.local/state/pi-rex/blocks`. It also displays a relocation note when a transferred session starts.

At load time, the extension asks the Rex server for its actions. It registers `/transfer` only if the server advertises `transfer_pi_session`. If the lookup fails, recording still works. Use `/reload` in Pi after changing the Rex configuration.
