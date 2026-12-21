# Hub machine enrollment is idempotent and retires only machines it manages.
{ pkgs, ... }:
let
  file =
    path:
    builtins.path {
      inherit path;
      name = baseNameOf path;
    };
in
pkgs.runCommand "openchamber-machines" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python ${file ./fixtures/openchamber/machines-test.py} \
    ${file ../features/dev/openchamber/machines.py} \
    ${file ../features/dev/openchamber/server_enroll.py}
  python ${file ./fixtures/openchamber/cleanup-test.py} \
    ${file ../features/dev/openchamber/cleanup.py}
  touch "$out"
''
