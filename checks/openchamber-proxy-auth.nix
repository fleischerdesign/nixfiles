# A proxy-auth patch that trusts the wrong peer or skips an auth entry lets a mesh client or an
# unauthenticated caller into the server.
{ pkgs, ... }:
let
  file =
    path:
    builtins.path {
      inherit path;
      name = baseNameOf path;
    };
in
pkgs.runCommand "openchamber-proxy-auth" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python ${file ./fixtures/openchamber/proxy-auth-test.py} \
    ${file ../features/dev/openchamber/patch-proxy-auth.py} \
    ${file ./fixtures/openchamber}
  touch "$out"
''
