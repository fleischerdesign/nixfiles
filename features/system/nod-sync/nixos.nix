# features/system/nod-sync/nixos.nix
# GitOps coordinator configuration for nod: one host tracks a branch, builds
# the closures and deploys the fleet over the node protocol. The node runtime
# itself is configured by `features/system/nod`; this feature declares the
# coordinator's GitOps scope, provider loop, checkout bootstrap and startup
# ordering (ADR-028 in the nod repository).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.features.system.nod-sync;

  # A fresh host has no checkout. The daemon does not clone; this makes the
  # first start work without an operator step. The daemon runs as root, so the
  # checkout stays root-owned without a chown.
  checkout = pkgs.writeShellScript "nod-sync-checkout" ''
    set -euo pipefail
    root=${lib.escapeShellArg cfg.flakePath}
    if [ -e "$root" ] && [ ! -d "$root/.git" ]; then
      echo "nod-sync: $root exists but is not a git checkout; refusing to guess" >&2
      exit 1
    fi
    if [ ! -d "$root/.git" ]; then
      mkdir -p "$(dirname "$root")"
      ${pkgs.git}/bin/git clone \
        --origin origin \
        --branch ${lib.escapeShellArg cfg.branch} \
        --single-branch \
        ${lib.escapeShellArg cfg.repository} \
        "$root"
    fi
  '';
in
{
  options.my.features.system.nod-sync = {
    enable = lib.mkEnableOption "nod GitOps coordinator for this fleet";

    repository = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/fleischerdesign/nixfiles.git";
      description = "Repository the daemon tracks. Must be readable without credentials.";
    };

    branch = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "Branch the daemon integrates.";
    };

    flakePath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/nod/nixfiles";
      description = "Root-owned checkout the daemon reconciles.";
    };

    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Target specifiers; empty selects the whole discovered fleet.";
    };

    interval = lib.mkOption {
      type = lib.types.ints.between 15 3600;
      default = 60;
      description = "Reconciliation interval in seconds.";
    };

    gateInterval = lib.mkOption {
      type = lib.types.ints.between 0 3600;
      default = 15;
      description = ''
        Interval in seconds between remote-head checks that may start a sweep
        early. Set to 0 to disable the gate.
      '';
    };

    offlineBackoff = lib.mkOption {
      type = lib.types.ints.between 1 3600;
      default = 60;
      description = "First retry delay in seconds for a host that does not answer.";
    };

    offlineBackoffMax = lib.mkOption {
      type = lib.types.ints.between 1 86400;
      default = 1800;
      description = "Ceiling in seconds for the offline retry delay.";
    };

    goneAfter = lib.mkOption {
      type = lib.types.ints.between 0 2592000;
      default = 86400;
      description = ''
        Seconds offline after which `nod sync-status` labels a host as gone
        rather than unreachable; 0 disables the distinction.
      '';
    };

    jitter = lib.mkOption {
      type = lib.types.ints.between 0 50;
      default = 10;
      description = "Random spread applied to the interval, in percent.";
    };

    strategy = lib.mkOption {
      type = lib.types.enum [
        "all"
        "canary"
        "batch"
      ];
      default = "canary";
      description = "Rollout strategy; canary warms one host before the rest.";
    };

    concurrency = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Maximum in-flight hosts.";
    };

    lastHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Hosts deployed after every other target (public ingress, control plane).";
    };

    reconcileProviders = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Also reconcile the providers declared in the flake's `nod` output.
        The declaration is read by nod itself; no config file is rendered here.
      '';
    };

    extraEnvironmentFiles = lib.mkOption {
      type = lib.types.listOf (lib.types.either lib.types.path lib.types.str);
      default = [ ];
      description = ''
        Additional systemd EnvironmentFile paths for nod-daemon, used to pass
        provider credentials by name. The files are rendered from SOPS.
      '';
    };

    desiredStatePaths = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = ''
        Desired-state files the daemon reads. Referencing them here makes them
        part of this host's closure, so a deployment builds them before the
        daemon starts; a daemon that starts first exits on a missing file.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    nod.node.gitops = {
      remote = "origin";
      branch = cfg.branch;
      flakePath = cfg.flakePath;
      intervalSecs = cfg.interval;
      gateIntervalSecs = cfg.gateInterval;
      offlineBackoffSecs = cfg.offlineBackoff;
      offlineBackoffMaxSecs = cfg.offlineBackoffMax;
      goneAfterSecs = cfg.goneAfter;
      jitterPercent = cfg.jitter;
      targets = cfg.targets;
      # Empty targets keeps the pre-nod-5 meaning: the whole discovered fleet.
      all = cfg.targets == [ ];
      strategy = cfg.strategy;
      concurrency = cfg.concurrency;
      lastHosts = cfg.lastHosts;
    };

    nod.node.providers.reconcile = cfg.reconcileProviders;
    # Also satisfies the provider-loop assertion and sets WorkingDirectory.
    nod.daemon.flakePath = cfg.flakePath;
    nod.daemon.environmentFiles = cfg.extraEnvironmentFiles;

    # The checkout is root-owned and the daemon runs as root. Checkout and the
    # desired-state existence checks run before ExecStart; the desired-state
    # paths are part of the closure, so a deployment cannot start the daemon
    # while the file it reads at startup is absent.
    systemd.services.nod-daemon.preStart = ''
      set -eu
      ${lib.concatMapStringsSep "\n" (
        path: "test -e ${lib.escapeShellArg (toString path)}"
      ) cfg.desiredStatePaths}
      ${checkout}
    '';

    # The module sets WorkingDirectory to flakePath, but systemd refuses to
    # start a unit whose WorkingDirectory does not exist before preStart can
    # clone it. The `-` prefix keeps the same directory while tolerating its
    # absence on the first boot; once preStart has cloned, ExecStart runs in it.
    systemd.services.nod-daemon.serviceConfig.WorkingDirectory = lib.mkForce "-${cfg.flakePath}";
  };
}
