{
  config,
  lib,
  pkgs,
  osConfig,
  ...
}:
let
  cfg = osConfig.my.features.dev.openchamber;
  primary = config.home.username == osConfig.my.user.primary;
  hasDesktop = cfg.role != "server";
  file =
    path:
    builtins.path {
      inherit path;
      name = baseNameOf path;
    };
  desired = pkgs.writeText "openchamber-settings.json" (
    builtins.toJSON (
      {
        inherit (cfg.machines.thisComputer)
          nodeAgentSlots
          autoIncludesLocal
          nodeProjectsRoot
          machinePreviewDomain
          ;
      }
      // lib.optionalAttrs hasDesktop {
        desktopSshInstances = [ ];
        desktopLocalPort = cfg.port;
        desktopLanAccessEnabled = true;
        desktopDefaultHostId =
          if cfg.defaultHost == null then "local" else "nixfiles-server:${cfg.defaultHost}";
        desktopUiPasswordPath =
          if cfg.uiPasswordSecret == null then null else osConfig.sops.secrets.${cfg.uiPasswordSecret}.path;
      }
    )
  );
in
{
  config = lib.mkIf primary {
    home.activation.openchamberSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run ${pkgs.python3}/bin/python ${file ./reconcile.py} \
        ${lib.escapeShellArg "${config.xdg.configHome}/openchamber/settings.json"} ${desired}
    '';
  };
}
