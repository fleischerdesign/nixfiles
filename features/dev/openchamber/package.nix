# Declarative extensions use OpenChamber's built-in catalog; runtime installs keep their own catalog.
{
  lib,
  pkgs,
  upstream,
}:
let
  entries = builtins.readDir ./plugins;
  names = lib.attrNames (lib.filterAttrs (_: kind: kind == "directory") entries);
  staticPlugins = map (
    name:
    let
      source = builtins.path {
        path = ./plugins + "/${name}";
        name = "openchamber-plugin-${name}";
      };
      manifest = builtins.fromJSON (builtins.readFile (source + "/package.json"));
      openchamber = manifest.openchamber or { };
      panelId = openchamber.contributes.panel.id or null;
      id = openchamber.id or panelId;
      expected = "openchamber-builtin-${name}";
    in
    # Tug and its former name are runtime extensions installed through the app's own catalog. As a
    # built-in they would be copied into the core, where every extension update needs a rebuild and
    # the runtime installer stops owning them. Catch it where the registry is composed.
    if
      builtins.elem name [
        "fleet"
        "openchamber-fleet"
        "tug"
      ]
    then
      throw "OpenChamber: ${name} is a runtime extension; it must not be built into the core"
    else if builtins.match "[a-z][a-z0-9-]*" name == null then
      throw "OpenChamber: plugins/${name} must use a lowercase name with letters, digits and hyphens"
    else if (openchamber.apiVersion or null) != 1 then
      throw "OpenChamber: plugins/${name}/package.json must declare openchamber.apiVersion = 1"
    else if id == null then
      throw "OpenChamber: plugins/${name}/package.json must declare openchamber.id (or contributes.panel.id)"
    else if id != expected then
      throw "OpenChamber: plugins/${name}/package.json must declare openchamber.id = ${expected}"
    else if panelId != null && panelId != id then
      throw "OpenChamber: plugins/${name}/package.json declares different openchamber.id and contributes.panel.id"
    else
      { inherit name source id; }
  ) names;
  plugins = staticPlugins;
  registry = pkgs.writeText "openchamber-builtins.json" (
    builtins.toJSON {
      version = 1;
      extensions = map (plugin: {
        inherit (plugin) id;
        directory = plugin.name;
      }) plugins;
    }
  );
  original = upstream.openchamber;
  mergeRegistry = builtins.path {
    path = ./merge-registry.py;
    name = "merge-openchamber-registry.py";
  };
  patchLimitFailover = builtins.path {
    path = ./patch-limit-failover.py;
    name = "patch-openchamber-limit-failover.py";
  };
  patchProxyAuth = builtins.path {
    path = ./patch-proxy-auth.py;
    name = "patch-openchamber-proxy-auth.py";
  };
  # Upstream overrides installPhase; this stdenv does not run postInstall for a custom phase, so
  # append the extension injection here rather than relying on the hook.
  core = original.passthru.core.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      ${pkgs.python3}/bin/python ${patchLimitFailover} .
      ${pkgs.python3}/bin/python ${patchProxyAuth} .
    '';
    installPhase = old.installPhase + ''
      root="$out/lib/openchamber/packages/web/build/server/built-in-extensions"
      mkdir -p "$root"
      ${pkgs.python3}/bin/python ${mergeRegistry} "$root/registry.json" ${registry}
      cd "$out/lib/openchamber"
      ${lib.concatMapStringsSep "\n" (plugin: ''
        if [ -e "$root/${plugin.name}" ]; then
          echo "OpenChamber: built-in extension directory already exists: ${plugin.name}" >&2
          exit 1
        fi
        cp -R ${plugin.source} "$root/${plugin.name}"
      '') plugins}
      ${pkgs.bun}/bin/bun ${
        builtins.path {
          path = ./validate-plugins.mjs;
          name = "validate-openchamber-plugins.mjs";
        }
      } "$out/lib/openchamber" "$root"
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
