# features/dev/godot/home.nix - the per-user half of the Godot feature.
{ pkgs, ... }:
{
  home.packages = [
    pkgs.godot
    pkgs.godot-export-templates-bin
  ];
}
