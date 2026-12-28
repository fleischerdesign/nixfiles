{
  config,
  inputs,
  flake,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    inputs.disko.nixosModules.disko
    inputs.nod.nixosModules.fleet
    ./hardware-configuration.nix
    ./hardware-specific.nix
    ./disk-config.nix
    ../../roles/server.nix
  ];

  networking.hostName = "cld-ops-01";

  # D11: the primary user is assigned, not discovered - alphabetical order must never
  # decide who owns a home directory.
  my.user.primary = "philipp";

  my.features.services.monitoring = {
    pipeline = {
      enable = true;
      role = "collector";
    };
  };

  my.features.services.attic.server.enable = true;

  # The host is the fleet's control plane, so it runs the GitOps
  # coordinator: it tracks main, deploys by drift, rolls back unhealthy hosts
  # and deploys itself after the public ingress. Pushing to main is therefore
  # the deploy button, which is why main still needs review before a merge.
  #
  # All NixOS hosts are in scope, including the roaming notebook. An
  # unreachable host is reported as unreachable and skipped, never treated as a
  # failed deployment; it catches up on a later sweep once back online.
  my.features.system.nod-sync = {
    enable = true;
    strategy = "canary";
    # Each host evaluation retains several GiB; serialize them on this 15 GiB controller.
    concurrency = 1;
    targets = [
      "cld-edge-01"
      "cld-ops-01"
      "hom-srv-01"
      "hom-wrk-01"
      "mob-nb-01"
    ];
    # The public entry point is deployed last: a canary that starts with the
    # ingress turns a rollout mistake into an outage. `nod.dependsOn` below
    # orders the coordinator after that host in the last wave.
    lastHosts = [ config.my.topology.ingressHost ];
    # The example provider runs in dry-run; the declaration lives in the
    # flake's `nod` output and is read by the daemon itself.
    reconcileProviders = true;
    extraEnvironmentFiles = [
      config.sops.templates."nod-cloudflare.env".path
      config.sops.templates."nod-authentik.env".path
    ];
    # The daemon reads these at startup; naming them here builds them with this
    # host, so a rollout cannot restart the daemon before its desired state exists.
    # Only file-backed declarations have a path to check at startup; an inline
    # declaration is already part of the flake evaluation.
    desiredStatePaths = builtins.filter (desired: !builtins.isAttrs desired) (
      map (provider: provider.desired) (builtins.attrValues config.services.nod.providers)
    );
  };

  # The coordinator is deployed after the ingress host within the final wave
  # (both are ordered last: cld-ops-01 is the executing host and cld-edge-01 is
  # in lastHosts).
  nod.dependsOn = [ config.my.topology.ingressHost ];

  # One builder group at a time keeps the 15 GiB controller viable; distributed
  # builds stay off and verification keeps its trusted-builder default.
  nod.node.gitops.build.maxParallel = 1;

  # Rollout safety: a failed host aborts the rollout, and the canary must be
  # observed healthy before the remaining waves (including this coordinator's
  # self-switch) are promoted.
  nod.node.gitops.failFast = true;
  nod.node.gitops.requireCanaryHealthy = true;

  # One derivation at a time keeps the 15 GiB controller viable; cores=4 lets that derivation use
  # every vCPU. This environment is the only source of these settings: a systemd drop-in under
  # /run would shadow it, so a change here would look ineffective until the drop-in is gone.
  # Fixed-output npm fetches need network; ordinary derivations stay sandboxed.
  systemd.services.nod-daemon.environment.NIX_CONFIG = "max-jobs = 1\ncores = 4\nsandbox = relaxed";

  # The fleet declaration, typed by nod's `services.nod` module. The daemon
  # reads `config.services.nod.fleet` through the flake output; the provider
  # entries below are the only hand-written part, and every field is checked at
  # evaluation.

  # A `command` string does not put a binary in the closure: nod spawns each provider itself, and
  # only packages on this host's PATH can be spawned. Without this list the providers could not
  # start at all, so no service record was ever reconciled.
  systemd.services.nod-daemon.path = lib.mkAfter [
    inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-cloudflare
    inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-example
    inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-authentik
  ];

  services.nod.providers = {
    example = {
      command = "${
        inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-example
      }/bin/nod-provider-example";
      settings.state = "/var/lib/nod/example-state.json";
      desired = "${pkgs.writeText "nod-example-desired.json" (
        builtins.toJSON {
          resources = [
            {
              kind = "example.record";
              id = "demo";
              attributes.value = "dry-run";
            }
          ];
        }
      )}";
      apply = true;
      interval = 300;
      policy = {
        # The example record is never deleted, and this provider may not
        # delete at all: a declaration that wants to remove records has to
        # say so explicitly.
        protect = [ "demo" ];
        maxDeletions = 0;
      };
    };

    # The real zone. The declaration lives on the control-plane host, which also
    # projects it for the observer; the daemon reads the same store path. nod is
    # the only writer.
    cloudflare = {
      command = "${
        inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-cloudflare
      }/bin/nod-provider-cloudflare";
      settings = {
        zone = config.my.features.system.networking.cloudflare.domain;
        token_env = "CLOUDFLARE_API_TOKEN";
      };
      desired = config.my.features.system.networking.cloudflare.nodDesiredStateFile;
      apply = true;
      interval = 300;
      timeout = 120;
      env = [ "CLOUDFLARE_API_TOKEN" ];
      policy = {
        # The apex and the mail/delegation records are never deleted. The cap
        # bounds an accidental mass deletion; four is what a deliberate removal
        # of a service needs when it owned a name, a preview name, its wildcard
        # and a sandbox name (openclaw, measured 2026-12-12: those four orphaned
        # records blocked every later DNS change, the aiostreams record included,
        # because a plan over the cap is refused whole rather than trimmed).
        protect = [
          "A:vyrx.de"
          "MX:*"
          "NS:*"
        ];
        maxDeletions = 4;
      };
    };

    # Authentik's directory and proxy stack. The provider is the only writer.
    authentik = {
      command = "${
        inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.nod-provider-authentik
      }/bin/nod-provider-authentik";
      settings = {
        url = "http://10.10.100.1:9055";
        token_env = "AUTHENTIK_TOKEN";
        # The fleet's existing ownership marker; another installation chooses
        # its own key and value.
        marker_key = "vyrx";
        marker_value = "owned";
      };
      desired =
        flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.nodDesired;
      apply = true;
      interval = 300;
      timeout = 60;
      # Nod passes only these names to the provider process. The token alone
      # sufficed while every provider already existed; creating one needs its
      # client secret present as well, so the list is every OIDC secret the
      # declaration names - derived, never hand-listed (measured 2026-12-12:
      # with only the token, the first create failed on the missing variable
      # even though both hosts rendered it into their environment files).
      env = [
        "AUTHENTIK_TOKEN"
      ]
      ++ builtins.attrNames flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.nodOidcSecrets;
      policy = {
        # The bootstrap and default groups are never deleted, and this provider
        # may not delete at all: a declaration that wants to remove a group has
        # to say so explicitly.
        protect = [
          "authentik Admins"
          "authentik Read-only"
          "authentik Users"
          "nod-provider"
        ];
        # Back to 0 after the 14 owned orphans from removed services (media
        # stack, jellyseerr, openclaw) were cleared under a temporary raise on
        # 2026-12-13. A deliberate removal raises this in its own commit, applies,
        # and restores it - at 0 a plan with deletions is refused whole.
        maxDeletions = 0;
      };
    };
  };

  # The provider's token is the same secret the access blueprint creates on the
  # edge host: SOPS is the single source, and the daemon reads it from the
  # environment, never from argv or the store.
  sops.secrets = lib.mergeAttrsList [
    # The OIDC client secrets the reconciler must be able to present when it
    # creates a provider on a fresh install. This host already holds a
    # superuser token, which can read every client secret through the API, so
    # rendering them here widens no boundary - it only removes the second
    # writer the blueprint used to be.
    (lib.genAttrs
      (builtins.attrValues flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.nodOidcSecrets)
      (_: { })
    )
    # The signing keypair's two PEMs. The declaration names these files; the
    # provider reads them once, on create, and never reports them (ADR-044).
    # The secret *name* is a path, the file holds two flat keys, so each secret
    # names the key it selects.
    {
      ${flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.oidcSigningKeySecrets.certificate} =
        {
          sopsFile = ../../secrets/authentik-signing.yaml;
          key = "certificate";
          mode = "0400";
        };
      ${flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.oidcSigningKeySecrets.key} =
        {
          sopsFile = ../../secrets/authentik-signing.yaml;
          key = "key";
          mode = "0400";
        };
    }
    {
      "services/authentik/nod_provider_token" = {
        sopsFile = ../../secrets/nod-provider.yaml;
        key = "token";
      };
    }
  ];

  sops.templates."nod-authentik.env" = {
    content = ''
      AUTHENTIK_TOKEN=${config.sops.placeholder."services/authentik/nod_provider_token"}
    ''
    + lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        env: path: "${env}=${config.sops.placeholder.${path}}"
      ) flake.nixosConfigurations.cld-edge-01.config.my.features.services.authentik.server.nodOidcSecrets
    )
    + "\n";
    restartUnits = [ "nod-daemon.service" ];
  };

  my.features.system.networking.cloudflare.enable = true;

  my.features.services.crowdsec = {
    enable = true;
    role = "agent";
    excludeLogPatterns = [
      ".*cache.*"
      ".*ai.*"
    ];
  };

  my.features.services.authentik.outpost.proxy = {
    enable = true;
  };

  my.features.services.searxng = {
    enable = true;
    port = 8888;
    # No domain here: the endpoint's subdomain plus the topology's root domain already derive
    # search.vyrx.de, which is what this line used to repeat.
    auth = true;
    openMeshFirewall = true;
    enableJsonApi = true;
  };

  # Personal gateway state and locally edited vaults require offsite backup. The repository
  # credential is shared with the edge; Restic retention groups snapshots by host and paths.
  my.features.system.backups.restic = {
    enable = true;
    environmentFile = "backups/restic/cld-edge-01";
    paths = [ ];
  };

  system.stateVersion = "24.11";
}
