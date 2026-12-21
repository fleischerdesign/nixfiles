# OpenChamber with the ingress forward-auth patch applied to the shared core.
{
  pkgs,
  upstream,
}:
let
  original = upstream.openchamber;
  patchProxyAuth = builtins.path {
    path = ./patch-proxy-auth.py;
    name = "patch-openchamber-proxy-auth.py";
  };
  core = original.passthru.core.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      ${pkgs.python3}/bin/python ${patchProxyAuth} .
    '';
  });
  # The server is a wrapper that changes into the core and starts its CLI, so it has to name this
  # core. Nix attaches the context of every interpolated store path to the whole string, though:
  # rewriting the path inside installPhase would leave the raw core as a build input. Rewrite the
  # text without context and re-attach exactly the dependencies it had, minus the raw core, plus
  # this one.
  server = original.overrideAttrs (
    old:
    let
      raw = original.passthru.core;
      text = builtins.unsafeDiscardStringContext old.installPhase;
      patched =
        builtins.replaceStrings
          [ (builtins.unsafeDiscardStringContext (toString raw)) ]
          [
            (toString core)
          ]
          text;
      dependencies = builtins.removeAttrs (builtins.getContext old.installPhase) [
        (builtins.unsafeDiscardStringContext raw.drvPath)
      ];
    in
    if patched == text then
      throw "OpenChamber: server installPhase no longer references the overridden core"
    else
      {
        installPhase = builtins.appendContext patched (
          dependencies
          // {
            ${builtins.unsafeDiscardStringContext core.drvPath} = {
              outputs = [ "out" ];
            };
          }
        );
        passthru = old.passthru // {
          inherit core;
        };
      }
  );
  desktop = upstream.openchamber-desktop.override { openchamberCore = core; };
in
{
  inherit server desktop;
  opencode = upstream.opencode-cli;
}
