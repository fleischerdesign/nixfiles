{
  inputs,
  flake,
  pkgs,
  ...
}:
{
  imports = [
    inputs.disko.nixosModules.disko
    ./hardware-configuration.nix
    ./hardware-specific.nix
    ./disk-config.nix
    ../../roles/server.nix
  ];

  networking.hostName = "cld-edge-01";

  # Fleet may execute commands on this host, but only the remote agent is installed here; the
  # OpenChamber server itself stays on hom-srv-01.
  environment.systemPackages = [
    inputs.openchamber-fleet.packages.${pkgs.stdenv.hostPlatform.system}.fleet-agent
  ];

  # D11: the primary user is assigned, not discovered - alphabetical order must never
  # decide who owns a home directory.
  my.user.primary = "philipp";

  my.features.system.networking.cloudflare = {
    enable = true;
  };

  my.features.system.common.geoip.enable = true;

  my.features.services.monitoring = {
    pipeline = {
      enable = true;
      role = "full";
    };
  };
  my.features.services.crowdsec.enable = true;
  my.features.services.crowdsec.role = "master";

  my.features.services.postgresql.enable = true;
  my.features.services.redis.enable = true;
  my.features.services.authentik.server.enable = true;
  my.features.services.authentik.server.provider = flake.nod.providers.authentik;
  my.features.services.authentik.server.nodPackage =
    flake.inputs.nod.packages.${pkgs.stdenv.hostPlatform.system}.default;
  my.features.services.authentik.outpost.ldap.enable = true;

  my.features.services.vyrx-landing.enable = true;
  my.features.services.portfolio.enable = true;
  # The public door of the resolver: this host declares the resolver's name as a public
  # endpoint (DNS record + firewall) and terminates DNS-over-TLS for roaming clients.
  my.features.services.dns = {
    enable = true;
    publicEntry = true;
    # The public door terminates DNS-over-TLS itself, on the ingress address.
    dot = true;
  };

  my.features.services.ntfy.enable = true;
  my.features.system.backups.restic = {
    enable = true;
  };

  system.stateVersion = "24.11";
}
