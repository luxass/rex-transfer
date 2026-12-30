# Rex Transfer

Continue a saved Pi conversation on a different Rex host. Move the conversation alone or bring one project with it. This forks history; it does not migrate a running process.

## Move a session

1. Open a **local** Rex window on one of the two machines. In the palette, choose **Transfer Pi Session…**. The optional Pi command `/transfer` opens the same picker.
2. Pick the **source machine**. Only that machine's saved Pi panes are listed. Pick a conversation, or go back to choose another machine.
3. For a local conversation, pick a destination. For a remote conversation, the destination is this machine. A third machine cannot relay the move.
4. If Pi started inside a Git checkout, the project is already selected. Otherwise enter one absolute or `~/` project path on the source. Press Enter for conversation only. Never select your home directory.
5. Review the folder and any Git changes. You can edit the destination or keep the source open. Choose **Move** or the specific branch action in the preview.

```text
Transfer Pi Session…
  From this machine → choose Pi → choose host ──┐
  From another host → choose Pi → come here ───┴→ review → move
```

Rex uses searchable native pickers for machines and Pi sessions, a text field for project paths, and a native confirmation menu. Preparation runs in the background. The floating terminal opens for progress only after confirmation. Numbered choices are only a fallback when no connected client supports prompts. Cancel closes only the worker. After the new Pi fork reports idle, Rex closes only the selected source pane unless you chose to keep it. Your source files stay where they were.

## Where files go

| Source | Destination |
| --- | --- |
| No project | A fresh `~/Rex Imports/<session>` folder |
| Project outside your home | `~/Rex Imports/<project>` |
| Project under your home | Same relative path, including a nested starting directory |
| Incompatible checkout or occupied plain folder | A new sibling ending in `-import`, then `-import-2`, etc. |

New checkouts use a Git bundle, including unpublished commits. They do not get your remote credentials or an origin. Incoming worktree edits arrive unstaged. Existing checkouts keep their local staging. Preview uses private temporary Git objects and may transfer a bundle for comparison **before** confirmation. Cancel does not apply the changes.

- Same branch: reuse matching history, offer a fast-forward if behind, or preserve newer local commits if ahead.
- Different branch: explicitly approve switching or creating the branch. Dirty or busy checkouts cannot switch.
- Separate local edits: review which paths stay and which arrive. An overlap, including an ignored path, blocks reuse even if the edits are on different lines. Divergent branches need a separate merge.
- Unrelated histories, linked or sparse destination checkouts, unsupported filenames and submodules can require another folder. A final check detects changed state, but Git updates are not transactional. Avoid concurrent edits.

Plain directories copy selected files with rsync and reject links. They exclude common credentials, dependency trees and caches. Git omits ignored untracked files. **History, transcripts and other files can still contain secrets.** Inspect the source and destination permissions before starting. The fork gets a relocation note, not a new model prompt. Processes, login sessions, dependencies and machine settings are not migrated.

## Install

Use matching revisions. No build or daemon is required. Pi installs `ws` for the [local Rex control connection](vendor/rex-sdk/README.md). Each endpoint needs Rex and Pi. Use a configured Rex SSH host with noninteractive SSH and SFTP from the initiating machine. Git projects require Git; plain copies also require Python 3 and rsync. The receiving Pi must not be older than the source Pi.

Install the same Pi package on every machine. Remove any previous standalone extension link first so Pi loads it only once.

```fish
sfw pi install git:github.com/luxass/rex-transfer
```

**Recording-only hosts** need nothing else. In Rex, the extension records local pane metadata and displays relocation notes. It does not configure SSH or install a Rex action.

**Initiating hosts** also need the Lua action. With Pi's default package directory and an unused link path:

```fish
set checkout ~/.pi/agent/git/github.com/luxass/rex-transfer
mkdir -p ~/.config/rex
ln -s "$checkout/rex/transfer_pi_session" ~/.config/rex/transfer_pi_session
```

Add `require("transfer_pi_session")` once to `~/.config/rex/init.lua`. Run `rex config check`, then `rex config reload`. Use `/reload` in Pi. Pi checks the server action list once at startup or reload. If the action is absent or the lookup fails, recording continues without the `/transfer` shortcut.

Do not copy the initiator's host registry, sockets or credentials. Hiding the shortcut does not enforce isolation; SSH, Rex and network permissions do.

## Interrupted moves

Select the same source pane and destination from the same initiating machine. Review the saved plan. A retry checks the endpoint, source and destination. If launch was uncertain, inspect the destination instead of launching again. Keep the original open until you verify the fork. Journals live in `$XDG_STATE_HOME/pi-transfer/journal` (default `~/.local/state/pi-transfer/journal`). Previous journal formats are ignored, not migrated. Remove private transcript copies under `~/.local/state/pi-transfer/transcripts` only after verifying the fork and ruling out a pending retry.

See [verification](docs/verification.md) for disposable checks.
