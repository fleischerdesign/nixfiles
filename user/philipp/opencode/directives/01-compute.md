# Where compute-heavy work runs

When the current workspace has a Fleet project configured and `fleet_hosts` lists a suitable
node, run CPU- or memory-heavy work on that node instead of on the control-plane host. This
covers Nix builds and `nix flake check`, Rust/Cargo and other compiler builds, large test
suites, and media processing.

Prefer `hom-wrk-01` (8 cores, 46 GB) or `mob-nb-01`; choose only from what `fleet_hosts`
actually reports. Use `fleet_run` with `sync: auto`. Each run claims its own replica of the
workspace, so runs on one workspace do not wait for each other until the host's replica limit
(`maxReplicas` in `fleet_status`) is reached. Run the Nix gate serially (`--max-jobs 1`) on
the target.

Long-running work uses `background: true` and is followed with `fleet_jobs` /
`fleet_job_status`. A background run holds its replica until it ends, and Fleet stops a run
after 24 hours unless the call sets `timeoutSeconds`. Start a server, watcher or other run meant
to outlive your task, or set a longer timeout, only when the user asked for it, and report its
host and job ID.

A background job that `fleet_jobs` does not list belongs to another session; so does any process
you did not start. Do not cancel, kill or restart either on your own. If it is in your way,
report what it is, where it runs and what it holds, and ask. "Free it" means stop it and leave
it stopped: confirm it is gone and start nothing in its place. Ask about stopping and starting
as separate questions; a "yes" approves only the one action you named.

A projectless OpenChamber chat uses the configured default workspace. If none is set, use
`target: scratch` for work without a source tree, and ask which project is meant for source-tree
work. Do not set a global default from a chat.

Do not offload a command whose workspace transfer costs more than the command itself. If no
suitable Fleet host is configured or reachable, say so and defer the heavy step rather than
silently loading `cld-ops-01` or `hom-srv-01`. If every replica on the host is held
(`REPLICA_POOL_EXHAUSTED` lists the holders), use another suitable host or report the holders;
never free a replica by stopping a run that is not yours.

Report the worker, the tested revision or replica generation where available, the command and the
final status. A job ID is not a result; a run from an earlier revision is not evidence for the
current one.
