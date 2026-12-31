# features/dev/godot/nixos.nix - Godot Engine as the Wildbound runtime/editor.
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.features.dev.godot;
in
{
  options.my.features.dev.godot = {
    enable = lib.mkEnableOption "Godot Engine 4 (editor and runtime)";
  };

  config = lib.mkIf cfg.enable {
    # Purely a Home Manager package feature: the system side is the switch.
    home-manager.sharedModules = [ ./home.nix ];
  };
}
