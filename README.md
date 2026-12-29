# Rex Transfer

Move a saved Pi conversation and its workspace between this machine and an SSH host registered in Rex. **Transfer Pi Session to Host…** sends; **Bring Pi Session Here…** pulls. Run either on the machine with SSH access. The guest never needs a login on your laptop. There is no daemon, host registry, relay or background sync.

## Installation

The pilot uses `main` directly. No npm package, build step or release tag is needed. Use the same revision on both machines. With access to the private repository, install from Git in fish:

```fish
pi install git:github.com/luxass/rex-transfer@main
```

Alternatively, link `~/.pi/agent/extensions/rex-transfer.ts` to the checkout's `pi/index.ts`, or copy that file to an isolated guest without repository access. Use only one installation method.

Pi reads the root manifest and loads `pi/index.ts`. On each machine where you initiate transfers, link the Lua directory from that same checkout. Locate the installed checkout with `pi list`. Do not replace an existing action or load both the old dots extension and the package.

```fish
read -P 'Absolute path to the checkout: ' checkout
set action ~/.config/rex/transfer_pi_session
if test -f "$checkout/rex/transfer_pi_session/run.lua"; and not test -e "$action"; and not test -L "$action"
    mkdir -p ~/.config/rex
    ln -s "$checkout/rex/transfer_pi_session" "$action"
end
```

In Rex's existing `~/.config/rex/init.lua`, load `require("transfer_pi_session")` once. Reload Rex configuration and Pi after installation. The package does not change your config. A host receiving transfers only needs the Pi extension, not the palette action.

## Use

1. Check that the selected Rex host has an SSH endpoint with noninteractive SSH and SFTP. Both hosts need Rex, Git and working Pi installations. Plain directories also need Python 3 and rsync. The destination Pi version must be at least the source version.
2. In an idle saved Pi session use `/transfer` or `/transfer devbox-1`. To pull, run **Bring Pi Session Here…** from a local Rex window, pick the host and then a live remote pane. If the picker is empty check the extension on the source, then confirm Pi has saved a reply.
3. Review the destination. Home-relative paths follow the destination home. Pick an explicit root for other paths. A nested Git working directory stays nested. Choose an absent or empty directory; existing checkouts are deliberately refused. If occupied, rerun and choose another root.
4. Confirm the destination and scope. The destination forks the session with project-local Pi settings disabled. Open the reported tab. The worker verifies the target before closing the original Pi pane. Source files remain. This is not a process migration.

### Review before moving

The transcript, branch history and untracked files can contain private data. Only transfer between authorized machines. Review files and history yourself: exclusions cannot detect every secret. Git uses a private snapshot index and a temporary bundle, not a push to an upstream remote. The destination has no configured origin; staged changes arrive unstaged. Ignored untracked files, stashes, running processes, logins and machine settings are not synchronized. Plain directories use a filtered rsync copy and reject links. Reinstall dependencies only after reviewing the destination.

### Preview and recovery

```fish
rex do transfer_pi_session host=devbox-1 dry_run=true
rex do bring_pi_session host=devbox-1 keep_source=true
```

Use `keep_source=true` to leave the original open. Retry a failed transfer from the initiating machine with the same pane and endpoint. Inspect the printed journal path under `$XDG_STATE_HOME/pi-transfer/journal` (default `~/.local/state/pi-transfer/journal`). If the target launch outcome is unclear, inspect the target first. Use `fresh=true` only after review, with a new empty directory. Do not remove the only copy of a conversation. Copied transcripts are private under the target's `~/.local/state/pi-transfer/transcripts`; remove individual copies after verifying the fork and ruling out a pending resume.

### Upgrades and rollback

Update both halves to the same reviewed commit. When tags are available, pin both halves to the same tag. Verify a disposable transfer before changing the shared dots package list. Replace the old standalone Pi extension and old Lua path once, not in parallel with the new installation. Roll back by restoring both prior versions and reloading; do not reuse incompatible unfinished journals. No guest SSH grant or image change is required. See [verification](docs/verification.md).
