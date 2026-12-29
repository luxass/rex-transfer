# Rex action

Load this directory as `transfer_pi_session`. The one palette action uses native pickers for source machine, session and destination. The initiating machine must be either the source or target. Start in a local window: Rex routes layers to the host of the focused pane.

- `init.lua` opens the palette and handles native worker prompts through `rex.invoke`.
- `run.lua` prepares the preview without a pane, then opens a floating progress terminal for the approved journal. `selection.lua` discovers sessions only on the chosen machine. `worker_prompt.lua` falls back to terminal input when native prompts are unavailable.
- `plan.lua` and `path_map.lua` prepare a single preview. A nil workspace means conversation only.
- `steps.lua`, `runner.lua` and `journal.lua` verify each step and record progress. A launch attempt is never silently repeated.
- `ports/` contains Rex, Pi, SSH and workspace operations. Git previews use temporary Git objects, not a merge in the live checkout.

[User guide](../../README.md) · [Verification](../../docs/verification.md)
