# Rex action and worker

See the [installation and recovery guide](../../README.md) and [verification procedure](../../docs/verification.md).

`init.lua` runs in the initiating Rex server. It opens the local `run.lua` worker in a layer so it can outlive the palette action. `plan.lua` resolves one SSH host and the local host, validates the sidecar against Rex and maps the root. `runner.lua` rechecks step outputs using `steps.lua` and `journal.lua`. A fork is a new Pi session. It is not safe to close the original merely because a new process started.

Keep Rex calls in `ports/rex_port.lua`, session assumptions in `ports/pi_agent.lua` and SSH in `ports/ssh_transport.lua`. Remote scripts run through `sh -s` because the login shell may be fish. Git ships a temporary bundle; plain transfers stage a private rsync tree. Neither requires SSH access back to the initiating machine.
