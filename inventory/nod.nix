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
# placeholder node ids are filtered out of every derived trust-anchor list,
# active target list and peer grant, so an unfilled host is never trusted or
# added to the coordinator's store-path serving grants. Replace each host's
# `nodeId` and `peerEndpoint` after bootstrap; trust anchors, store-path trust,
# peer serving grants and the target policy derive from this file and update
# together.
{ lib }:
let
  placeholderNodeId = "0000000000000000000000000000000000000000000000000000000000000000";
  placeholderPeerEndpoint = "nod-iroh:v1:REPLACE_AFTER_BOOTSTRAP";
  coordinator = "cld-ops-01";

  hosts = {
    cld-ops-01 = {
      nodeId = "5473f51fca98aee7e23db8f29c781599b9e12cc86a98f57bfc365f965502028a";
      peerEndpoint = "nod-iroh:v1:eyJpZCI6IjU0NzNmNTFmY2E5OGFlZTdlMjNkYjhmMjljNzgxNTk5YjllMTJjYzg2YTk4ZjU3YmZjMzY1Zjk2NTUwMjAyOGEiLCJhZGRycyI6W3siSXAiOiIxMC4xMC4xMDAuMjo0MTAwIn1dfQ";
    };
    cld-edge-01 = {
      nodeId = "62894b33d4a2d70788eb887489d0861e861c0146c97473e80386aeda91b458bb";
      peerEndpoint = "nod-iroh:v1:eyJpZCI6IjYyODk0YjMzZDRhMmQ3MDc4OGViODg3NDg5ZDA4NjFlODYxYzAxNDZjOTc0NzNlODAzODZhZWRhOTFiNDU4YmIiLCJhZGRycyI6W3siSXAiOiIxMC4xMC4xMDAuMTo0MTAwIn1dfQ";
    };
    hom-srv-01 = {
      nodeId = "e4546c99723bf68e6c0fc3e3ea5fb49cde7f566cb87effb47528b94b77ccf050";
      peerEndpoint = "nod-iroh:v1:eyJpZCI6ImU0NTQ2Yzk5NzIzYmY2OGU2YzBmYzNlM2VhNWZiNDljZGU3ZjU2NmNiODdlZmZiNDc1MjhiOTRiNzdjY2YwNTAiLCJhZGRycyI6W3siSXAiOiIxMC4xMC4xMDAuMTA6NDEwMCJ9XX0";
    };
    hom-wrk-01 = {
      nodeId = "8d136aee98024ca95da3d57a0ad12dffbf3b00064a13888bc4c2110f1a2a0706";
      peerEndpoint = "nod-iroh:v1:eyJpZCI6IjhkMTM2YWVlOTgwMjRjYTk1ZGEzZDU3YTBhZDEyZGZmYmYzYjAwMDY0YTEzODg4YmM0YzIxMTBmMWEyYTA3MDYiLCJhZGRycyI6W3siSXAiOiIxMC4xMC4xMDAuMjA6NDEwMCJ9XX0";
    };
    mob-nb-01 = {
      nodeId = "e779bb4f484c5114e82936b8a9529e46e758b2a02d21cc737155f5a31554c206";
      peerEndpoint = "nod-iroh:v1:eyJpZCI6ImU3NzliYjRmNDg0YzUxMTRlODI5MzZiOGE5NTI5ZTQ2ZTc1OGIyYTAyZDIxY2M3MzcxNTVmNWEzMTU1NGMyMDYiLCJhZGRycyI6W3siSXAiOiIxMC4xMC4xMDAuMzA6NDEwMCJ9XX0";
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

  # Non-coordinator hosts with a bootstrapped identity. Placeholder hosts stay
  # out of coordinator peer grants until their identity is recorded.
  activeTargets = lib.filter (name: (hostOf name).nodeId != placeholderNodeId) targetHosts;

  # A placeholder node id is valid syntax but grants nothing; never let one
  # become a trust anchor or store-path serving source.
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
    activeTargets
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

  # Trust anchors and core store-path trusted nodes: targets trust the
  # coordinator, and the coordinator trusts every active target in this
  # inventory. Placeholder identities are filtered out.
  trustAnchorsFor = name: knownNodeIds (if name == coordinator then targetHosts else [ coordinator ]);
}
