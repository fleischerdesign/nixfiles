{ ... }:
{
  imports = [
    # ./disk-config.nix  # Inactive: Enable when bootstrapping/reinstalling with Disko
    ./hardware-configuration.nix
    ./hardware-specific.nix
    ../../roles/desktop.nix
  ];

  networking.hostName = "hom-wrk-01";
  nod.availability = "intermittent";

  # D11: the primary user is assigned, not discovered - alphabetical order must never
  # decide who owns a home directory.
  my.user.primary = "philipp";

  # The workstation onboards the roaming mobile clients: it renders their WireGuard configuration from
  # the topology and its own SOPS access, so the private key never has to be copied by hand. Scan it
  # from the rendered file (see docs/operations.md).
  my.features.system.networking.wireguard.clientConfigs = [
    "mob-ph-01"
    "mob-tb-01"
  ];

  # Features
  my.features.dev.openchamber = {
    enable = true;
    role = "both";
    defaultHost = "hom-srv-01";
    claudeCode.enable = true;
    machines.thisComputer = {
      nodeAgentSlots = 8;
      autoIncludesLocal = true;
      nodeProjectsRoot = "/home/philipp/dev";
    };
  };
  my.features.dev.containers.enable = true;
  my.features.dev.android.enable = true;
  my.features.dev.blender.enable = true;
  my.features.dev.godot.enable = true;
  # The session comes from the desktop role; only the output layout is a fact of this host.
  my.features.desktop.niri.outputs = {
    "DP-1".position = {
      x = 320;
      y = 0;
    };
    "HDMI-A-2" = {
      position = {
        x = 0;
        y = 1080;
      };
      focus-at-startup = true;
    };
  };

  my.features.services.attic.client = {
    enable = true;
    autoPush = true;
  };

  system.stateVersion = "24.05";
}
