# A service that reads a credential from a file must name that file in the ExecStart argument
# directly before the credential it feeds. Move or drop the reference and systemd finds nothing at
# start, so the service runs unauthenticated instead of failing. The order is a runtime property.
{
  lib,
  pkgs,
  self,
  ...
}:
let
  systems = self.nixosConfigurations;
  server = systems.cld-edge-01.config;
  consumers = server.my.features.services.authentik.server.httpConsumerHosts;
  endpoint = server.my.contracts.provides.authentik.endpoints.web;
  sources = import ../contracts/topology/lib/access-sources.nix { inherit lib; };
  rules = lib.filter (line: lib.hasInfix "tcp dport ${toString endpoint.port} " line) (
    lib.splitString "\n" server.networking.firewall.extraInputRules
  );
  metadata = pkgs.writeText "authentication-paths.json" (
    builtins.toJSON (
      lib.mapAttrs (name: system: {
        inherit name;
        required = system.config.my.features.services.caddy.forwardAuthRequired;
        address = system.config.my.features.services.caddy.authentikOutpostAddress;
      }) (lib.filterAttrs (_: system: system.config.my.features.services.caddy.enable) systems)
    )
  );
in
assert
  consumers == [
    "cld-ops-01"
    "hom-srv-01"
  ];
assert endpoint.directAccess.enable && endpoint.directAccess.interface == "wireguard";
assert endpoint.directAccess.from == [ ] && endpoint.directAccess.fromHosts == consumers;
assert lib.all (source: lib.any (rule: lib.hasInfix source rule) rules) (
  sources.sourcesOfHosts server.my.topology (consumers ++ [ server.my.topology.ingressHost ])
);
assert !lib.any (rule: lib.hasInfix server.my.topology.hosts.hom-wrk-01.wireguardIpv4 rule) rules;
pkgs.runCommand "authentication-paths-check"
  {
    nativeBuildInputs = [
      pkgs.caddy
      pkgs.python3
    ];
  }
  ''
    set -euo pipefail
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        name: system:
        lib.optionalString system.config.my.features.services.caddy.enable ''
          caddy adapt --config ${system.config.services.caddy.configFile} --adapter caddyfile > ${name}.json
        ''
      ) systems
    )}
    python3 ${./authentication-paths.py} ${metadata}
    touch $out
  ''
