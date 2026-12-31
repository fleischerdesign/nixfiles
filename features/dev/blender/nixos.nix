# features/dev/blender/nixos.nix - Blender as the workstation DCC.
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.features.dev.blender;
in
{
  options.my.features.dev.blender = {
    enable = lib.mkEnableOption "Blender DCC with Intel oneAPI Cycles support";
  };

  config = lib.mkIf cfg.enable {
    # Purely a Home Manager package feature: the system side is the switch.
    home-manager.sharedModules = [ ./home.nix ];
  };
}
