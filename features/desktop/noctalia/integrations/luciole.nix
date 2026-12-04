# Luciole. Noctalia's built-in template writes the palette to `~/.config/luciole/colors.toml`
# and Luciole reloads it live; selecting the template is the only seam. It is selected only
# while the file manager is installed, so a host without Luciole writes no orphan palette.
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.features.desktop.noctalia;
in
{
  config = lib.mkIf (cfg.enable && config.programs.luciole.enable) {
    my.features.desktop.noctalia.settings.theme.templates.builtin_ids = [ "luciole" ];
  };
}
