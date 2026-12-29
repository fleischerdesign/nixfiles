# Builds, tests and long-running work

Agent shell commands run inside the `openchamber-server` cgroup, which has no memory limit. An
unbounded build can exhaust RAM and swap on a memory-limited machine, and the kernel then OOM-kills
the session or the server. Run heavy commands through `capped-run`, which wraps them in a transient
systemd user unit with a memory cap and waits for completion.

Usage:

    capped-run [--mem SIZE] [--jobs N] [--log PATH] [--swap] [--quiet] -- COMMAND [ARGS...]
    capped-run --log /tmp/opencode/nod-gate.log -- bash -c 'cd /home/philipp/dev/nod && nix flake check'
    capped-run --mem 10G --jobs 2 -- cargo test --workspace
    capped-run --quiet -- nix build .#nixosConfigurations.mob-nb-01.config.system.build.toplevel

Defaults: `--mem 10G` (`MemoryMax`), `MemorySwapMax=0` unless `--swap`, `--jobs 2` exported as
`CARGO_BUILD_JOBS` and `RUST_TEST_THREADS` (and `MALLOC_ARENA_MAX=4` when unset), the caller's
working directory, `HOME` and `PATH`, combined output in
`${TMPDIR:-/tmp}/opencode/capped-run-<unique>.log` or `--log`, and the last 20 lines printed unless
`--quiet`. It exits with the command's status and keeps the unit running if the caller's shell dies.

- On `mob-nb-01` and on any memory-limited machine, heavy builds, test suites and Nix checks go
  through `capped-run` (or an explicit equivalent memory-capped transient unit), never unbounded
  directly in the OpenChamber shell. Bound Nix builds with `--max-jobs 2 --cores 4` (the host's
  nix.conf is bounded too); keep logs under `/tmp/opencode/`.
- Prefer `hom-wrk-01` (46 GB) when it is online for the heaviest builds. `hom-srv-01` stays
  control-plane only; use a machine session there instead of building on the hub.
- Never poll long-running builds, checks or rollouts in repeated model turns: no foreground `sleep`
  or status loops, no repeated `tail`/`pgrep`/`git status` checks. Start the work once (for example
  as a background shell command, or `capped-run` with a single blocking wait) and let the completion
  notification wake the session; read the log once at the end for a summary. Keep logs under
  `/tmp/opencode/`.
