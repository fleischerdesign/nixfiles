# features/system/nod/nixos.nix
# The nod node runtime on every NixOS host: one node identity from
# `inventory/nod.nix`, trust anchors derived from the same inventory, Iroh over
# the WireGuard mesh, core store-path distribution and the runtime daemon.
# Coordinator GitOps settings live in `features/system/nod-sync`.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.my.features.system.nod;
  hostName = config.networking.hostName;
  nodInventory = import ../../../inventory/nod.nix { inherit lib; };
  isCoordinator = nodInventory.isCoordinator hostName;
  ownHost = config.my.topology.hosts.${hostName} or null;
  nodeId = nodInventory.nodeIdOf hostName;
  trustAnchors = nodInventory.trustAnchorsFor hostName;
  wireguardService = "wireguard-${config.my.features.system.networking.wireguard.interfaceName}.service";

  # Every NixOS host runs the same node runtime capabilities the coordinator
  # expects from it: targets accept pushed work and pull closures, the
  # coordinator builds locally and serves them through core store-path
  # distribution (`store-path-v1`).
  capabilities = nodInventory.capabilitiesFor hostName;

  # Target policy: default deny, with the coordinator's node actor (and local
  # root for operator recovery) allowed the push-GitOps capabilities the
  # coordinator invokes. A target that runs local integration reconciliation as
  # root (the edge host's Authentik provider directory unit and timer) also
  # needs root's integration CLI capabilities, granted in the second rule. The
  # coordinator itself has no system policy file, so its local sweeps and
  # integration loop run as root without a policy restriction; peer requests to
  # targets are authorized by the policy installed there.
  targetPolicy = pkgs.writeText "nod-policy.toml" ''
    version = 1
    default = "deny"

    [[rules]]
    id = "coordinator-gitops"
    actors = [ "user:root", "node:${nodInventory.nodeIdOf nodInventory.coordinator}" ]
    capabilities = [
      "store.pull",
      "store_pull",
      "exec.activate",
      "exec.rollback",
      "exec.health",
      "exec.probe",
      "exec.status",
      "fleet_status",
      "fleet_plan",
      "deploy_apply",
      "rollback_apply"
    ]
    effect = "allow"

    # A target that runs local integration reconciliation as root (the edge
    # host's Authentik provider unit and timer) needs the integration CLI
    # capabilities.
    [[rules]]
    id = "local-integration-reconcile"
    actors = [ "user:root" ]
    capabilities = [
      "integration_plan",
      "integration_apply",
      "integration_rollback"
    ]
    effect = "allow"

    # Local root may inspect the daemon (read-only) for bootstrap and operator
    # verification without changing policy.
    [[rules]]
    id = "local-operator-status"
    actors = [ "user:root" ]
    capabilities = [ "daemon_status" ]
    effect = "allow"
  '';
in
{
  options.my.features.system.nod.enable =
    lib.mkEnableOption "the nod node runtime (Iroh, trust, store-path distribution, policy and daemon)";

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = ownHost != null && ownHost.wireguardIpv4 != null;
          message = "my.features.system.nod: host '${hostName}' has no wireguardIpv4 in my.topology.hosts";
        }
      ];

      # One-shot nod CLI commands (for example `nod sync status --drift`)
      # inspect the checkout with git from non-interactive root SSH shells;
      # the daemon unit already carries its own pkgs.git path.
      environment.systemPackages = [ pkgs.git ];

      nod = {
        peerEndpoint = nodInventory.peerEndpointOf hostName;
        nodeId = nodeId;
        expectedCapabilities = nodInventory.expectedCapabilitiesFor hostName;

        node = {
          roles = config.nod.roles;
          tags = config.nod.tags;

          identity = {
            keyPath = "/var/lib/nod/private/node.key";
            nodeId = nodeId;
          };

          state.root = "/var/lib/nod";

          trust = {
            tenant = "vyrx";
            trustDomain = "default";
            trustAnchors = trustAnchors;
          };

          capabilities.enabled = capabilities;

          transport.iroh = {
            enabled = true;
            relayMode = "direct_only";
            bindAddr =
              if ownHost != null && ownHost.wireguardIpv4 != null then ownHost.wireguardIpv4 else "127.0.0.1";
            ipv4 = true;
            ipv6 = false;
            port = 4100;
            standalonePortRange = {
              start = 4101;
              end = 4109;
            };
          };

          store.trust = {
            # Targets fetch closures from the coordinator; the coordinator
            # trusts its active targets as peer sources. Fleet closures are not
            # signed by a Nix signing key; transport identity and the signed
            # store-path manifest still verify every path.
            trustedNodes = trustAnchors;
            requireNixSignatures = false;
          };
        };

        daemon = {
          enable = true;
          package = inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.default;
          stateDir = "/var/lib/nod";
          # Root by design: the daemon activates the local system through
          # switch-to-configuration and nix-env, and every host's existing nod
          # state is root-owned. A `nod` service account could not self-activate
          # without sudo/systemd-run.
          user = "root";
          group = "root";
          # nod 6.0.4 bounds service shutdown (5 s grace for active activity,
          # then abort and clean exit). Keep a generous systemd stop safety
          # margin, but do not hide a future shutdown bug behind a 15-minute
          # stop-sigterm hang during self-activation.
          timeoutStopSec = 120;
        };
      };

      # Inbound Iroh transport: daemon UDP 4100 plus the bounded standalone
      # CLI serving range 4101-4109 on the mesh interface only, and only from
      # the NixOS hosts in the node inventory (no public exposure).
      my.contracts.provides.nod = {
        endpoints.iroh = {
          port = 4100;
          additionalPorts = [
            4101
            4102
            4103
            4104
            4105
            4106
            4107
            4108
            4109
          ];
          protocol = "udp";
          applicationProtocol = "iroh";
          directAccess = {
            enable = true;
            interface = "wireguard";
            fromHosts = lib.attrNames nodInventory.hosts;
          };
        };
      };

      systemd.services.nod-daemon = {
        after = [ wireguardService ];
        wants = [ wireguardService ];
        # systemctl/systemd-run drive local health checks and self-activation.
        path = lib.mkAfter [ pkgs.systemd ];
      };
    })

    (lib.mkIf (cfg.enable && isCoordinator) {
      # The coordinator builds target closures locally and serves them through
      # core store-path distribution; targets pull over `store.pull`. Dynamic
      # GitOps publications need no static `servePaths`, and each active target
      # receives an explicit peer grant to pull published closures.
      nod.node.store.serve.enabled = true;
      nod.node.peers = lib.genAttrs nodInventory.activeTargets (name: {
        nodeId = nodInventory.nodeIdOf name;
        storeServe = true;
      });
    })

    (lib.mkIf (cfg.enable && !isCoordinator) {
      nod.daemon.policyFile = "${targetPolicy}";
    })
  ];
}
