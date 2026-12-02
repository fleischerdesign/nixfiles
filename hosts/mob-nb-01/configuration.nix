{ inputs, ... }:
{
  imports = [
    # ./disk-config.nix  # Inactive: Enable when bootstrapping/reinstalling with Disko
    ./hardware-configuration.nix
    ./hardware-specific.nix
    ../../roles/notebook.nix
    inputs.tug.nixosModules.tug-connector
  ];

  networking.hostName = "mob-nb-01";

  # D11: the primary user is assigned, not discovered - alphabetical order must never
  # decide who owns a home directory.
  my.user.primary = "philipp";

  # Features
  # The graphical session comes from the personal-computer role (`roles/pc.nix`): Niri and
  # Noctalia, the same as the desktop.

  my.features.dev.openchamber = {
    enable = true;
    defaultHost = "hom-srv-01";
    serverOnlyClients = true;
  };
  my.features.dev.containers.enable = true;
  my.features.dev.android.enable = true;
  my.features.media.gaming.sunshine.enable = false;

  my.features.services.attic.client = {
    enable = true;
    autoPush = true;
  };

  # iroh transport for the fleet controller on hom-srv-01. Sessions run as
  # philipp so they see the same home, replicas and toolchain as SSH. The
  # allowlist pins the controller endpoint; there is no trust on first use.
  services.tug-connector = {
    enable = true;
    user = "philipp";
    group = "users";
    createUser = false;
    allowlist = [
      "5ce75b55e9fafeec4d0180f2d8e4259a679fa643df3c9130e39bcff61ee6b487 hom-srv-01"
    ];
    agentEnv = {
      HOME = "/home/philipp";
      PATH = "/run/current-system/sw/bin:/run/wrappers/bin";
    };
  };

  system.stateVersion = "24.05";
}
