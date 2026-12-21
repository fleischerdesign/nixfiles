{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.my.features.dev.openchamber;
  systems = (import ../../../lib/fleet-configs.nix { inherit lib; }).systems config;
  peers = lib.filterAttrs (_: system: system.config.my.features.dev.openchamber.enable) systems;
  hasDesktop = cfg.role != "server";
  hasServer = cfg.role != "desktop";
  isHub = cfg.role == "server";
  primary = config.my.user.primary;
  primaryHome = config.users.users.${primary}.home;
  serverPasswordFile =
    if cfg.server.uiPasswordSecret != null then
      config.sops.secrets.${cfg.server.uiPasswordSecret}.path
    else
      "${primaryHome}/.local/state/openchamber/server-ui-password";
  address = config.my.topology.hosts.${config.networking.hostName}.wireguardIpv4 or null;
  ingress = config.my.topology.hosts.${config.my.topology.ingressHost} or { };
  proxyAuthPeers = lib.concatStringsSep "," (
    lib.filter (value: value != null) [
      (ingress.wireguardIpv4 or null)
      (ingress.wireguardIpv6 or null)
    ]
  );
  clientHosts = lib.filter (
    name:
    name != config.networking.hostName
    && (config.my.topology.hosts.${name}.hostType or null) == "client"
    && (config.my.topology.hosts.${name}.wireguardIpv4 or null) != null
  ) (lib.attrNames config.my.topology.hosts);
  endpointClients = lib.unique (
    lib.attrNames cfg.peers ++ lib.attrNames cfg.serverPeers ++ clientHosts
  );
  accountPlan = pkgs.writeText "openchamber-subscriptions.json" (
    builtins.toJSON (
      map (subscription: {
        inherit (subscription) name;
        path = config.sops.secrets.${subscription.apiKeySecret}.path;
      }) cfg.subscriptions
    )
  );
  accountUnit = "openchamber-accounts";
  packages = import ./package.nix {
    inherit pkgs;
    upstream = inputs.openchamber.packages.${pkgs.stdenv.hostPlatform.system};
  };
  serverCommand = pkgs.writeShellScript "openchamber-server" ''
    set -eu
    ${lib.optionalString (cfg.server.uiPasswordSecret != null) ''
      OPENCHAMBER_UI_PASSWORD="$(cat "$CREDENTIALS_DIRECTORY/ui-password")"
      export OPENCHAMBER_UI_PASSWORD
    ''}
    ${lib.optionalString (cfg.server.uiPasswordSecret == null) ''
      password_file="${primaryHome}/.local/state/openchamber/server-ui-password"
      if [ ! -s "$password_file" ]; then
        ${pkgs.coreutils}/bin/install -d -m 700 "$(dirname "$password_file")"
        (umask 077; ${pkgs.openssl}/bin/openssl rand -base64 32 > "$password_file")
      fi
      OPENCHAMBER_UI_PASSWORD="$(cat "$password_file")"
      export OPENCHAMBER_UI_PASSWORD
    ''}
    exec ${packages.server}/bin/openchamber serve --foreground --port ${toString cfg.server.port} --lan${lib.optionalString cfg.server.apiOnly " --api-only"}
  '';
  serverPushPlan = pkgs.writeText "openchamber-server-push.json" (
    builtins.toJSON {
      host = config.networking.hostName;
      desktops = lib.mapAttrs (_: peer: {
        inherit (peer) user address sshPort;
      }) cfg.peers;
    }
  );
  serverPush = pkgs.runCommand "openchamber-server-push" { } ''
    mkdir -p $out
    cp ${./server_enroll.py} $out/server_enroll.py
    cp ${./server_push.py} $out/server_push.py
  '';
  machinesPlan = pkgs.writeText "openchamber-machines.json" (
    builtins.toJSON {
      host = config.networking.hostName;
      machines = lib.mapAttrs (_: peer: {
        destination = "${peer.user}@${peer.address}";
        port = peer.machinePort;
        command = "/run/current-system/sw/bin/openchamber";
      }) cfg.peers;
    }
  );
  serverEnroll = pkgs.writeShellApplication {
    name = "openchamber-server-enroll";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec ${pkgs.python3}/bin/python ${
        builtins.path {
          path = ./server_enroll.py;
          name = "openchamber-server-enroll.py";
        }
      } ${toString cfg.server.port} ${
        if cfg.server.uiPasswordSecret != null then
          config.sops.secrets.${cfg.server.uiPasswordSecret}.path
        else
          "${primaryHome}/.local/state/openchamber/server-ui-password"
      } "$@"
    '';
  };
  serverPair = pkgs.writeShellApplication {
    name = "openchamber-server-pair";
    text = ''
      password_file=${
        if cfg.server.uiPasswordSecret != null then
          config.sops.secrets.${cfg.server.uiPasswordSecret}.path
        else
          "${primaryHome}/.local/state/openchamber/server-ui-password"
      }
      if [ -s "$password_file" ]; then
        OPENCHAMBER_UI_PASSWORD="$(cat "$password_file")"
        export OPENCHAMBER_UI_PASSWORD
      fi
      exec ${packages.server}/bin/openchamber connect-url \
        --port ${toString cfg.server.port} \
        --server ${lib.escapeShellArg "http://${address}:${toString cfg.server.port}"} \
        --qr "$@"
    '';
  };
in
{

  options.my.features.dev.openchamber = {
    enable = lib.mkEnableOption "OpenChamber desktop and hub machines";
    role = lib.mkOption {
      type = lib.types.enum [
        "desktop"
        "server"
        "both"
      ];
      default = "desktop";
      description = ''
        Desktop installs the Electron client. Server installs the headless OpenChamber hub.
        Both runs the desktop and a headless server that can act as a machine.
      '';
    };
    server = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 7338;
        description = "Headless OpenChamber server port.";
      };
      apiOnly = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Serve the API without the browser interface assets. A published instance must set this
          to false so it can serve the browser interface.
        '';
      };
      publish = {
        enable = lib.mkEnableOption "a public name for this server instance, terminated by the ingress";
        subdomain = lib.mkOption {
          type = lib.types.str;
          default = "openchamber";
          description = "Subdomain under the site zone that the published instance answers on.";
        };
      };
      uiPasswordSecret = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          SOPS secret for the headless server UI password. Null generates a password once at
          ~/.local/state/openchamber/server-ui-password.
        '';
      };
    };
    machines = {
      thisComputer = {
        nodeAgentSlots = lib.mkOption {
          type = lib.types.nullOr (lib.types.ints.between 1 64);
          default = null;
          description = ''
            Maximum number of concurrent root agent sessions admitted on this computer. Null uses
            OpenChamber's hardware-derived default.
          '';
        };
        autoIncludesLocal = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Let automatic machine selection choose this computer.";
        };
        nodeProjectsRoot = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Folder where projects another OpenChamber keeps ready on this computer are cloned.
            Null leaves OpenChamber's default (~/projects).
          '';
        };
        machinePreviewDomain = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            HTTPS origin for browser previews of dev servers on other machines. Null removes the
            setting.
          '';
        };
      };
    };
    autostart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Start OpenChamber Desktop at login through the XDG autostart entry. The desktop's own
        toggle reflects the file's existence; the next activation restores a disabled entry.
      '';
    };
    subscriptions = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.strMatching "[a-zA-Z0-9_-]+"; };
            apiKeySecret = lib.mkOption { type = lib.types.str; };
          };
        }
      );
      default = [ ];
      description = "Named Go API keys from SOPS, reconciled into OpenCode's credential store.";
    };
    claudeCode = {
      enable = lib.mkEnableOption "Claude Code CLI for the managed OpenCode server";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 7337;
      description = "Desktop network port, shared by runtime settings and the WireGuard endpoint.";
    };
    defaultHost = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[a-zA-Z0-9_-]+");
      default = null;
      description = ''
        Peer name the desktop selects at startup. Null keeps Local; an offline peer falls back
        to Local through OpenChamber's normal boot probe.
      '';
    };
    uiPasswordSecret = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        SOPS secret holding the desktop UI password. Null generates a random password on the
        first activation and keeps it in the mode-0600 settings file.
      '';
    };
    packages = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      readOnly = true;
      internal = true;
      default = packages;
    };
    peers = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      readOnly = true;
      internal = true;
      default =
        lib.mapAttrs
          (name: system: {
            user = system.config.my.user.primary;
            address = config.my.topology.hosts.${name}.wireguardIpv4;
            port = system.config.my.features.dev.openchamber.port;
            machinePort =
              if system.config.my.features.dev.openchamber.role == "desktop" then
                system.config.my.features.dev.openchamber.port
              else
                system.config.my.features.dev.openchamber.server.port;
            role = system.config.my.features.dev.openchamber.role;
            sshPort = system.config.my.contracts.provides.ssh.endpoints.ssh.port;
          })
          (
            lib.filterAttrs (
              name: system:
              name != config.networking.hostName && system.config.my.features.dev.openchamber.role != "server"
            ) peers
          );
    };
    serverPeers = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      readOnly = true;
      internal = true;
      default =
        lib.mapAttrs
          (name: system: {
            user = system.config.my.user.primary;
            address = config.my.topology.hosts.${name}.wireguardIpv4;
            port = system.config.my.features.dev.openchamber.server.port;
            sshPort = system.config.my.contracts.provides.ssh.endpoints.ssh.port;
          })
          (
            lib.filterAttrs (
              name: system:
              name != config.networking.hostName && system.config.my.features.dev.openchamber.role == "server"
            ) peers
          );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          config.my.features.system.networking.ssh.enable
          && lib.all (peer: peer.address != null) (lib.attrValues cfg.peers);
        message = "OpenChamber native enrollment requires SSH and a WireGuard address for each desktop peer";
      }

      {
        assertion =
          lib.length (lib.unique (map (subscription: subscription.name) cfg.subscriptions))
          == lib.length cfg.subscriptions;
        message = "OpenChamber subscription names must be unique";
      }

      {
        assertion =
          !hasDesktop || cfg.defaultHost == null || builtins.hasAttr cfg.defaultHost cfg.serverPeers;
        message = "OpenChamber defaultHost must name an enabled server peer";
      }

      {
        assertion = !isHub || lib.all (peer: peer.role != "desktop") (lib.attrValues cfg.peers);
        message = "OpenChamber hub machines require role = \"both\" (or server) on every declared desktop peer";
      }

      {
        assertion = !hasServer || address != null;
        message = "OpenChamber server role requires a WireGuard address";
      }

      {
        assertion = cfg.role != "both" || cfg.port != cfg.server.port;
        message = "OpenChamber desktop and server ports must differ when role = \"both\"";
      }

      {
        assertion = !cfg.claudeCode.enable || hasServer;
        message = "OpenChamber Claude Code requires the server or both role";
      }

      {
        assertion = !cfg.server.publish.enable || hasServer;
        message = "OpenChamber can only publish an instance that serves the server role";
      }

      {
        assertion = !cfg.server.publish.enable || !cfg.server.apiOnly;
        message = "OpenChamber server.publish requires server.apiOnly = false to serve the browser interface";
      }

      {
        assertion = !cfg.server.publish.enable || proxyAuthPeers != "";
        message = "OpenChamber server.publish requires the ingress host to declare a WireGuard address";
      }
    ];
    sops.secrets =
      lib.listToAttrs (
        map (
          subscription:
          lib.nameValuePair subscription.apiKeySecret {
            owner = lib.mkDefault config.my.user.primary;
            restartUnits = [ "${accountUnit}.service" ];
          }
        ) cfg.subscriptions
      )
      // lib.optionalAttrs (cfg.uiPasswordSecret != null) {
        ${cfg.uiPasswordSecret} = {
          owner = lib.mkDefault config.my.user.primary;
        };
      }
      // lib.optionalAttrs (hasServer && cfg.server.uiPasswordSecret != null) {
        ${cfg.server.uiPasswordSecret} = {
          owner = lib.mkDefault config.my.user.primary;
        };
      };
    systemd.services.${accountUnit} = {
      description = "Reconcile this device's declared OpenCode accounts";
      wantedBy = [ "multi-user.target" ];
      after = [ "home-manager-${primary}.service" ];
      environment.HOME = primaryHome;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = primary;
        WorkingDirectory = primaryHome;
        UMask = "0077";
        TimeoutStartSec = 180;
        ExecStart = "${pkgs.python3}/bin/python ${
          builtins.path {
            path = ./credentials.py;
            name = "openchamber-credentials.py";
          }
        } ${packages.opencode}/bin/opencode ${accountPlan}";
      };
    };
    systemd.services.openchamber-server-enroll = lib.mkIf isHub {
      description = "Deliver OpenChamber server tokens to declared desktops";
      wantedBy = [ "multi-user.target" ];
      after = [
        "${accountUnit}.service"
        "openchamber-server.service"
      ];
      wants = [ "openchamber-server.service" ];
      path = [ pkgs.openssh ];
      environment.HOME = primaryHome;
      serviceConfig = {
        Type = "oneshot";
        User = primary;
        WorkingDirectory = primaryHome;
        UMask = "0077";
      };
      script = ''
        exec ${pkgs.python3}/bin/python ${serverPush}/server_push.py ${toString cfg.server.port} ${serverPasswordFile} ${serverPushPlan}
      '';
    };
    systemd.timers.openchamber-server-enroll = lib.mkIf isHub {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitInactiveSec = "10m";
      };
    };
    systemd.services.openchamber-machines = lib.mkIf isHub {
      description = "Enroll declared desktops as OpenChamber machines";
      wantedBy = [ "multi-user.target" ];
      after = [
        "${accountUnit}.service"
        "openchamber-server.service"
      ];
      wants = [ "openchamber-server.service" ];
      environment.HOME = primaryHome;
      serviceConfig = {
        Type = "oneshot";
        User = primary;
        WorkingDirectory = primaryHome;
        UMask = "0077";
        TimeoutStartSec = 180;
      };
      script = ''
        exec ${pkgs.python3}/bin/python ${
          builtins.path {
            path = ./machines.py;
            name = "openchamber-machines.py";
          }
        } ${toString cfg.server.port} ${lib.escapeShellArg serverPasswordFile} ${machinesPlan}
      '';
    };
    systemd.timers.openchamber-machines = lib.mkIf isHub {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3m";
        OnUnitInactiveSec = "10m";
      };
    };
    systemd.services.openchamber-legacy-cleanup = {
      description = "Remove retired OpenChamber runtime extension and legacy state";
      wantedBy = [ "multi-user.target" ];
      after = [ "home-manager-${primary}.service" ];
      environment = {
        HOME = primaryHome;
        XDG_CONFIG_HOME = "${primaryHome}/.config";
      };
      serviceConfig = {
        Type = "oneshot";
        User = primary;
        WorkingDirectory = primaryHome;
        UMask = "0077";
        TimeoutStartSec = 120;
      };
      script = ''
        exec ${pkgs.python3}/bin/python ${
          builtins.path {
            path = ./cleanup.py;
            name = "openchamber-legacy-cleanup.py";
          }
        } "${primaryHome}/.config/openchamber/settings.json" ${
          if hasServer then toString cfg.server.port else "''"
        } ${if hasServer then lib.escapeShellArg serverPasswordFile else "''"}
      '';
    };
    systemd.timers.openchamber-legacy-cleanup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitInactiveSec = "10m";
      };
    };
    systemd.services.openchamber-server = lib.mkIf hasServer {
      description = "OpenChamber headless server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "${accountUnit}.service"
      ];
      wants = [
        "network-online.target"
        "${accountUnit}.service"
      ];
      path = lib.optionals cfg.claudeCode.enable [ pkgs.claude-code ];
      environment = {
        HOME = primaryHome;
        XDG_CONFIG_HOME = "${primaryHome}/.config";
      }
      // lib.optionalAttrs cfg.claudeCode.enable {
        OPENCODE_CLAUDE_PATH = "${pkgs.claude-code}/bin/claude";
      }
      // lib.optionalAttrs cfg.server.publish.enable {
        OPENCHAMBER_PROXY_AUTH_PEERS = proxyAuthPeers;
      };
      serviceConfig = {
        Type = "simple";
        User = primary;
        WorkingDirectory = primaryHome;
        UMask = "0077";
        ExecStart = serverCommand;
        Restart = "always";
        RestartSec = 5;
        TimeoutStopSec = 30;
        LoadCredential =
          lib.optional (cfg.server.uiPasswordSecret != null)
            "ui-password:${config.sops.secrets.${cfg.server.uiPasswordSecret}.path}";
      };
    };
    environment.systemPackages =
      lib.optionals hasServer [
        packages.server
        packages.opencode
      ]
      ++ lib.optionals isHub [
        serverPair
        serverEnroll
      ]
      ++ lib.optionals (hasServer && cfg.claudeCode.enable) [ pkgs.claude-code ];
    my.contracts.provides.openchamber.endpoints =
      lib.optionalAttrs hasDesktop {
        desktop = {
          inherit (cfg) port;
          directAccess = {
            enable = endpointClients != [ ];
            interface = "wireguard";
            fromHosts = endpointClients;
          };
        };
      }
      // lib.optionalAttrs hasServer {
        server = {
          inherit (cfg.server) port;
          directAccess = {
            enable = endpointClients != [ ];
            interface = "wireguard";
            fromHosts = endpointClients;
          };
        };
      };
    # The browser interface reaches a published server through the ingress and its Authentik
    # forward-auth. It terminates only on the ingress because the outpost answers only there; the
    # server's own Caddy must not carry the name without a working gate. The instance still keeps
    # its UI password and client tokens for the direct WireGuard clients and never exempts /api/*,
    # since the browser interface itself uses the same origin for API and WebSocket traffic.
    my.contracts.provides.openchamber.publications =
      lib.optionalAttrs (hasServer && cfg.server.publish.enable)
        {
          web = {
            scope = "public";
            endpoint = "server";
            auth = "authentik";
            subdomain = cfg.server.publish.subdomain;
            ingressOnly = true;
            # The instance runs commands and reads files on a real machine, so its audience is the
            # administrators of the fleet, stated rather than inferred.
            accessGroups = [ "infra-admins" ];
            # Live traffic in both directions: terminals and message streams are WebSockets and event
            # feeds are server-sent events. Buffering either turns a live session into one that answers
            # after the fact, so flush as responses arrive and keep reads open well past a request.
            proxyOptions = ''
              flush_interval -1
              transport http {
                read_timeout 3600s
                write_timeout 3600s
              }
            '';
            # Loading the browser interface fans out dozens of GETs to distinct /api endpoints within
            # seconds; CrowdSec's crawl scenario reads that as a crawler and banned a real browser.
            crowdsec.exemptScenarios = [
              "crowdsecurity/http-crawl-non_statics"
            ];
          };
        };
    my.features.system.networking.ssh.admitsHosts = lib.unique (
      lib.attrNames cfg.peers ++ lib.attrNames cfg.serverPeers
    );
    home-manager.sharedModules = [ ./settings.nix ] ++ lib.optionals hasDesktop [ ./home.nix ];
  };
}
