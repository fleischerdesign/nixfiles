# Where compute-heavy work runs

OpenChamber runs as a hub on `hom-srv-01` with `hom-wrk-01` (8 cores, 46 GB) and `mob-nb-01`
attached as machines. A session whose project lives on a machine executes natively there. The hub
is the control-plane host and is not meant for CPU- or memory-heavy work.

- On a session that runs on `hom-wrk-01` or `mob-nb-01`, run build and test commands locally in the
  project checkout on that machine.
- On `hom-srv-01`, do not run Nix builds, `nix flake check`, Rust/Cargo builds, large test suites or
  media processing locally. Use the project on `hom-wrk-01` (or `mob-nb-01`) instead:
  - when you need the work done now, ask OpenChamber's agent tools to start a session or workflow
    agent on the machine (named `hom-wrk-01`/`mob-nb-01`, or Auto to pick a machine with free agent
    slots) and give it the goal plus paths relative to its checkout; wait for and verify its result;
  - when the work needs the user's interaction or belongs in their chat, tell them which machine and
    project the session belongs on instead of silently running it on `hom-srv-01`.
- A project must be prepared on the machine first (sidebar project menu `Use on a machine…` with
  the existing checkout). If it is missing there or no machine is reachable, say so and ask instead
  of running the heavy step on the hub or a public cloud host.
- Run the Nix gate on the machine. Report the machine, checkout or revision, the exact command and
  its final status; a started session or job is not a result, and a run from another checkout is not
  evidence for the current one.
- Run long work in the machine session where it belongs and keep the user able to open that session
  from the sidebar; do not hide it behind an unmanaged local background process.
- Heavy commands on any machine run under `capped-run`, and long-running work is started once and
  awaited by its completion notification rather than polled. See `03-builds.md` for usage,
  defaults and log locations.
