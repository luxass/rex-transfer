# Verify a checkout

From the repository root in fish:

```fish
rex config check "$PWD/rex/transfer_pi_session/init.lua"
rex do rex/transfer_pi_session/tests/run.lua
rex do rex/transfer_pi_session/tests/git.lua
```

The Git checks use real disposable repositories and a local transport. They cover clean and dirty checkout reuse, branch changes, ahead and behind histories, conflicts, destination races and preservation of staged files.

## Live acceptance

Only run against a disposable, approved guest. The example harness expects a configured Rex label with an agent SSH account, a matching guest home and a local Git identity. It creates private directories, synthetic history and disposable Rex sessions on both hosts. It does not need a model request or change installed extensions.

```fish
rex/transfer_pi_session/tests/e2e.sh devbox-1
rex/transfer_pi_session/tests/e2e.sh devbox-2 --home-only
```

The full run checks plain files, Git send and retrieval, interrupted transfer recovery, edited destinations, conflicts, a home-started Pi with a selected project, local edit preservation, and conversation-only import. The harness routes the preview to its own trial paths. Cleanup checks labels, IDs and ownership markers. After interruption inspect only those exact trial IDs and paths.

For manual acceptance, use a disposable saved conversation. In a local window, open **Transfer Pi Session…**, choose the machine, go back, then select the pane. Check the destination, edit it and cancel. Verify no destination was created. Repeat and confirm. Check the note, idle fork, and that unrelated panes stayed open. In a remote window, verify a local worker is not opened on the guest. Independently check host lists and SSH access; a missing command is not access control.
