{ ... }:
{
  imports = [
    # ./disk-config.nix  # Inactive: Enable when bootstrapping/reinstalling with Disko
    ./hardware-configuration.nix
    ./hardware-specific.nix
    ../../roles/notebook.nix
  ];

  networking.hostName = "mob-nb-01";
  nod.availability = "intermittent";

  # A 32 GiB swapfile on the NVMe root gives large builds memory headroom beyond the swap partition.
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 32768;
    }
  ];

  # D11: the primary user is assigned, not discovered - alphabetical order must never
  # decide who owns a home directory.
  my.user.primary = "philipp";

  # Features
  # The graphical session comes from the personal-computer role (`roles/pc.nix`): Niri and
  # Noctalia, the same as the desktop.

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
  my.features.media.gaming.sunshine.enable = false;

  my.features.services.attic.client = {
    enable = true;
    autoPush = true;
  };

  system.stateVersion = "24.05";
}
