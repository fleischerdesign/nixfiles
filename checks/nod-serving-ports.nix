# The nod daemon port and standalone serving range must stay consistent and be admitted only over the
# mesh from fleet hosts; a missing or public rule would break one-shot CLI serving or expose it.
{
  pkgs,
  lib,
  self,
  ...
}:
let
  nodInventory = import ../inventory/nod.nix { inherit lib; };
  accessSources = import ../contracts/topology/lib/access-sources.nix { inherit lib; };
  expectedRange = {
    start = 4101;
    end = 4109;
  };
  expectedPorts = lib.range expectedRange.start expectedRange.end;
  expectedDport = "{ ${lib.concatStringsSep ", " (map toString ([ 4100 ] ++ expectedPorts))} }";
  hosts = lib.attrNames self.nixosConfigurations;
  hostFailures =
    name:
    let
      cfg = self.nixosConfigurations.${name}.config;
      ep = cfg.my.contracts.provides.nod.endpoints.iroh;
      range = cfg.nod.node.transport.iroh.standalonePortRange;
      daemonPort = cfg.nod.node.transport.iroh.port;
      meshInterface = cfg.my.features.system.networking.wireguard.interfaceName;
      lines = lib.splitString "\n" cfg.networking.firewall.extraInputRules;
      dportLines = lib.filter (line: lib.hasInfix "udp dport ${expectedDport}" line) lines;
      expectedSources = accessSources.sourcesOfHosts cfg.my.topology (lib.attrNames nodInventory.hosts);
      sourcesCovered = lib.all (
        source: lib.any (line: lib.hasInfix source line) dportLines
      ) expectedSources;
      onlyMesh = lib.all (
        line:
        lib.hasInfix ''iifname "${meshInterface}"'' line
        && !(lib.hasInfix ''iifname != "${meshInterface}"'' line)
      ) dportLines;
    in
    lib.optional (range != expectedRange)
      "${name}: nod standalonePortRange is ${builtins.toJSON range}, expected ${builtins.toJSON expectedRange}"
    ++ lib.optional (
      daemonPort != 4100
    ) "${name}: nod daemon port is ${toString daemonPort}, expected 4100"
    ++ lib.optional (
      ep.port != 4100
    ) "${name}: nod endpoint primary port is ${toString ep.port}, expected 4100"
    ++ lib.optional (
      ep.additionalPorts != expectedPorts
    ) "${name}: nod endpoint additionalPorts do not match 4101-4109"
    ++ lib.optional (dportLines == [ ]) "${name}: no firewall rule admits UDP ${expectedDport}"
    ++ lib.optional (
      !onlyMesh
    ) "${name}: nod standalone range firewall rule is not scoped to iifname ${meshInterface}"
    ++ lib.optional (
      !sourcesCovered
    ) "${name}: nod standalone range firewall rule does not admit every inventory host source";
  failures = lib.concatMap hostFailures hosts;
in
if failures != [ ] then
  throw "nod serving ports check failed:\n  ${lib.concatStringsSep "\n  " failures}"
else
  pkgs.runCommandLocal "nod-serving-ports-check" { } ''
    echo "ok: nod daemon port 4100 and standalone serving range 4101-4109 are declared and opened only on wg0 to fleet hosts" > "$out"
  ''
