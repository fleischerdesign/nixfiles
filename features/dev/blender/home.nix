# features/dev/blender/home.nix - the per-user half of the Blender DCC feature.
{ pkgs, ... }:
{
  home.packages = [ pkgs.blender-oneapi ];
}
