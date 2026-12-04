# features/desktop/luciole/home.nix - the per-user half: the application, its declared
# defaults and the default handler for directories.
#
# The Noctalia palette is not configured here: the shell feature selects the built-in
# `luciole` template and owns the generated `colors.toml` (integrations/luciole.nix).
# `config.toml` stays declarative; settings changed in the UI go to `settings.toml`.
{
  config,
  lib,
  osConfig ? { },
  ...
}:
{
  config = lib.mkIf (osConfig.my.features.desktop.luciole.enable or false) {
    programs.luciole = {
      enable = true;
      # The template writes `[colors]`, not the dark and light tables, so automatic is what
      # makes the shell's palette apply. A GUI override can still pick a fixed scheme, at
      # the cost of following the shell.
      settings.browser = {
        color_scheme = "auto";
      }
      // lib.optionalAttrs (config.my.desktop.surfaceOpacity < 1.0) {
        background_opacity = config.my.desktop.surfaceOpacity;
      };
    };

    xdg.mimeApps.defaultApplications."inode/directory" = [ "dev.noctalia.luciole.desktop" ];
  };
}
