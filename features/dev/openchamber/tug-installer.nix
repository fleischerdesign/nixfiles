{ pkgs }:
pkgs.writeShellApplication {
  name = "tug-extension-install";
  runtimeInputs = [ pkgs.python3 ];
  text = ''
    exec ${pkgs.python3}/bin/python ${
      builtins.path {
        path = ./tug_install.py;
        name = "tug_install.py";
      }
    } "$@"
  '';
}
