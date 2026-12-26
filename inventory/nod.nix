# inventory/nod.nix - node identity and bootstrap facts for the nod runtime.
#
# One entry per NixOS host. `nodeId` is the 64-character lowercase hex Ed25519
# public key (the node's identity and Iroh endpoint id). `peerEndpoint` is the
# Iroh endpoint ticket (`nod-iroh:v1:...`) the node advertises after its key is
# generated. The live bootstrap generates both on the host by starting a
# provisional `nod daemon`; record the printed values in the host's entry below.
#
# The placeholders evaluate cleanly and are valid identifiers (an all-zero
# 64-hex node id and a ticket-shaped placeholder). They are not identities:
# placeholder node ids are filtered out of every derived trust-anchor list, so
# an unfilled host is never trusted. Replace each host's `nodeId` and
# `peerEndpoint` after bootstrap; trust anchors, artifact trust and the target
# policy derive from this file and update together.
{ lib }:
let
  placeholderNodeId = "0000000000000000000000000000000000000000000000000000000000000000";
  placeholderPeerEndpoint = "nod-iroh:v1:REPLACE_AFTER_BOOTSTRAP";
  coordinator = "cld-ops-01";

  hosts = {
    cld-ops-01 = {
      nodeId = placeholderNodeId;
      peerEndpoint = placeholderPeerEndpoint;
    };
    cld-edge-01 = {
      nodeId = placeholderNodeId;
      peerEndpoint = placeholderPeerEndpoint;
    };
    hom-srv-01 = {
      nodeId = placeholderNodeId;
      peerEndpoint = placeholderPeerEndpoint;
    };
    hom-wrk-01 = {
      nodeId = placeholderNodeId;
      peerEndpoint = placeholderPeerEndpoint;
    };
    # Offline during the server rollout; fill its identity at bootstrap and add
    # it to the coordinator's GitOps target list once it can answer.
    mob-nb-01 = {
      nodeId = placeholderNodeId;
      peerEndpoint = placeholderPeerEndpoint;
    };
  };

  targetHosts = lib.filter (name: name != coordinator) (builtins.attrNames hosts);

  # Enabled capabilities by role. The NixOS module appends `desired.gitops`
  # when a GitOps worker is configured on the coordinator; targets only accept
  # pushed work and never run a GitOps worker.
  capabilities = {
    coordinator = [
      "transport.iroh"
      "store.serve"
      "store.pull"
    ];
    target = [
      "transport.iroh"
      "store.pull"
      "exec.activate"
      "exec.rollback"
      "exec.health"
      "exec.probe"
      "exec.status"
    ];
  };

  capabilitiesFor =
    name: if name == coordinator then capabilities.coordinator else capabilities.target;

  hostOf = name: hosts.${name} or (throw "inventory/nod.nix: no node identity for host '${name}'");

  # A placeholder node id is valid syntax but grants nothing; never let one
  # become a trust anchor or artifact source.
  knownNodeIds =
    names:
    lib.unique (
      lib.filter (nodeId: nodeId != placeholderNodeId) (map (name: (hostOf name).nodeId) names)
    );
in
{
  inherit
    coordinator
    placeholderNodeId
    placeholderPeerEndpoint
    hosts
    capabilities
    capabilitiesFor
    ;

  nodeIdOf = name: (hostOf name).nodeId;
  peerEndpointOf = name: (hostOf name).peerEndpoint;
  isCoordinator = name: name == coordinator;

  # `expectedCapabilities` names what remote callers may request from a node;
  # transport is how they reach it, not a request capability.
  expectedCapabilitiesFor =
    name: lib.filter (capability: capability != "transport.iroh") (capabilitiesFor name);

  # Trust anchors and artifact trusted nodes: targets trust the coordinator,
  # and the coordinator trusts every other NixOS node in this inventory.
  trustAnchorsFor = name: knownNodeIds (if name == coordinator then targetHosts else [ coordinator ]);
}
