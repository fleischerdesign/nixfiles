# features/dev/godot/home.nix - the per-user half of the Godot feature.
{ pkgs, lib, ... }:
let
  templates = pkgs.godot-export-templates-bin;
  # Godot expects export templates under ~/.local/share/godot/export_templates/<version>,
  # using dots in the version (4.7.2.stable), while nixpkgs reports 4.7.2-stable.
  templateVersion = lib.replaceStrings [ "-" ] [ "." ] pkgs.godot.version;
in
{
  home.packages = [
    pkgs.godot
    templates
  ];

  xdg.dataFile."godot/export_templates/${templateVersion}".source =
    "${templates}/share/godot/export_templates/${templateVersion}";
}
