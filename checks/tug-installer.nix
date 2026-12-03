# The declarative runtime-extension installer's own test suite. It drives a mock of the app's
# extension API (install, approve, idempotency, no secrets on the wire); OpenChamber's own tests own
# the real HTTP surface. The installer lives in `features/dev/openchamber/`, so its test does too.
{ pkgs, ... }:
pkgs.runCommandLocal "tug-installer-check"
  {
    nativeBuildInputs = [ pkgs.python3 ];
  }
  ''
    python3 ${../features/dev/openchamber/tug_install_test.py} ${../features/dev/openchamber/tug_install.py}
    touch $out
  ''
