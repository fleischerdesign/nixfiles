# Where compute-heavy work runs

When the current workspace has a Tug project configured and `tug_hosts` lists a suitable
node, run CPU- or memory-heavy work on that node instead of on the control-plane host. This
covers Nix builds and `nix flake check`, Rust/Cargo and other compiler builds, large test
suites, and media processing.

Prefer `hom-wrk-01` (8 cores, 46 GB) or `mob-nb-01`; choose only from what `tug_hosts`
actually reports. `tug_run` and `tug_hosts` take `tags`, and `host: auto` probes the eligible hosts,
skips an unreachable one with the reason and prefers a warm replica, then the most free
replica-root space; `tug doctor` shows a state root's filesystem type, space and network warning.
Use `tug_run` with `sync: auto`. Each run claims its own replica of the
workspace, so runs on one workspace do not wait for each other until the host's replica limit
(`maxReplicas` in `tug_status`) is reached. Run the Nix gate serially (`--max-jobs 1`) on
the target.

Long-running work uses `background: true` and is followed with `tug_jobs` /
`tug_job_status`. A managed background run holds its replica until it ends; an attached or
scratch run holds no replica. Tug stops a run after 24 hours unless the call sets
`timeoutSeconds`. Start a server, watcher or other run meant to outlive your task, or set a longer
timeout, only when the user asked for it, and report its host and job ID.

A background job that `tug_jobs` does not list belongs to an unrelated session; so does any
process you did not start. Do not cancel, kill or restart those on your own. A job of a session
below you is yours to steer: stop it when it works against the outcome you gave that session,
and say what you stopped. If a foreign process is in your way, report what it is, where it runs
and what it holds, and ask. "Free it" means stop it and leave it stopped: confirm it is gone and
start nothing in its place. Ask about stopping and starting as separate questions; a "yes"
approves only the one action you named.

A checkout whose remote was renamed or re-spelled can lose its project file; `tug_run` and
`tug_status` then report `CONFIG_MISSING`. When the checkout is clearly the same project,
`tug_init` creates only the missing project file from the existing host registry; it never writes
into the repository, and a fresh project needs an explicit excludes list (an empty array is
allowed; Tug invents no default). If it might be a different project, ask.

A projectless OpenChamber chat uses the configured default workspace. If none is set, use
`target: scratch` for work without a source tree, and ask which project is meant for source-tree
work. Do not set a global default from a chat.

Scratch files live on the host, not in your local tree. Read, write and edit them with
`tug_read`, `tug_write` and `tug_edit`; writes stay in scratch, while `tug_read` and
`tug_download` can also read a managed replica. Move non-text files with `tug_upload` and
`tug_download`. A replica is not shared state: the next run may claim a different one, and a
sync restores managed paths, so carry what the next step needs through your local tree. Only
excluded paths persist, and only on the replica that has them.

An attached project is a user-owned remote source tree, not a replica. Its files live on the
host at the attachment root; the native `read`, `write`, `edit`, `glob`, `grep` and `shell`
tools address project paths there, and their results start with `[host:attached]`. `patch` stays
local-only and refuses the attached tree; use `edit` or `write`. Paths outside the project, and
the metadata files `.opencode/**`, `opencode.json`/`opencode.jsonc`, `AGENTS.md` and `CLAUDE.md`
under it, stay local and are tagged `[host:local]`.
`shell` runs remotely in the project; set `workdir` outside the project (for example `/tmp`)
for a local command. One command runs on exactly one host: never mix local and project paths in
one command, and move files with `tug_upload`/`tug_download`. Attached projects have no sync,
claim or manifest: `tug_sync` and `tug_recover` are refused, and `tug_run`, `tug_read` or
`tug_write` with `target: "workspace"` address the attachment. A remote shell has only the
declared environment. There is no LSP, watcher or snapshot undo for attached files.

Do not offload a command whose workspace transfer costs more than the command itself. If no
suitable Tug host is configured or reachable, say so and defer the heavy step rather than
silently loading `cld-ops-01` or `hom-srv-01`. If every replica on the host is held
(`REPLICA_POOL_EXHAUSTED` lists the holders), use another suitable host or report the holders;
never free a replica by stopping a run that is not yours.

Report the worker, the tested revision or replica generation where available, the command and the
final status. A job ID is not a result; a run from an earlier revision is not evidence for the
current one.
