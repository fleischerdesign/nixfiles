# features/desktop/luciole/nixos.nix - the file manager's system half: its switch, the
# upstream Home Manager module, and the portal backend that serves its file picker.
#
# The application itself is per user. The session still owns `xdg.portal.enable` and the
# default backend; this feature adds only Luciole's backend and its FileChooser preference.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.features.desktop.luciole;
  package = inputs.luciole.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  options.my.features.desktop.luciole.enable =
    lib.mkEnableOption "Luciole file manager and file picker";

  config = lib.mkMerge [
    {
      # Shared everywhere so `programs.luciole` is a known option and the user half can be
      # inert where the feature is disabled, the same shape the shell and webapps use.
      home-manager.sharedModules = [
        inputs.luciole.homeModules.default
        ./home.nix
      ];
    }
    (lib.mkIf cfg.enable {
      xdg.portal.extraPortals = [ package ];
      xdg.portal.config.common."org.freedesktop.impl.portal.FileChooser" = [
        "luciole"
        "gtk"
      ];
    })
  ];
}
