{
  config,
  lib,
  fleetConfigs,
  ...
}:
let
  cfg = config.my.features.services.aiostreams;
  contract = config.my.contracts.provides.aiostreams;
  integration = contract.identity.oidc.web;
  coreLib = import ../authentik/lib/core.nix { inherit fleetConfigs; };
  core = (fleetConfigs.systems config).${coreLib.hostName (fleetConfigs.systems config)}.config;
  endpointIdentifiers = import ../../../contracts/endpoints/lib/identifiers.nix { };
  applicationSlug = endpointIdentifiers.endpointName "aiostreams" integration.publication;
  # The image pin is data, not code: the nightly updater bumps version and digest
  # together (see manifest.json), so an update is a reviewed data change, never a
  # floating `latest`/`nightly` tag pulled at activation time.
  manifest = builtins.fromJSON (builtins.readFile ./manifest.json);
  image = "${manifest.upstream.repository}:${manifest.upstream.tagPrefix}${manifest.version}@${manifest.digest}";
  containerUnit = "${config.virtualisation.oci-containers.backend}-aiostreams.service";
  operatorUser = config.my.user.name;
  oidcSecretPath = "services/apps/aiostreams_oidc_secret";
in
{
  options.my.features.services.aiostreams = {
    enable = lib.mkEnableOption "AIOStreams (Stremio addon aggregator for Nuvio)";
  };

  config = lib.mkIf cfg.enable {
    sops.secrets."services/apps/aiostreams_secret_key".restartUnits = [ containerUnit ];
    sops.secrets."services/apps/aiostreams_operator_password".restartUnits = [ containerUnit ];
    sops.secrets.${oidcSecretPath}.restartUnits = [ containerUnit ];

    # Only bootstrap values and deliberate locks live in the environment. Everything else is a
    # runtime setting in the instance database (backed up with /var/lib, together with
    # SECRET_KEY - losing one without the other loses every stored configuration).
    #
    # The locks are the point of running a private instance:
    # - AIOSTREAMS_AUTH_REQUIRED: the configure page and dashboard are never public; the
    #   per-configuration manifest URL stays a bearer secret, which is what Nuvio needs.
    # - TORRENT_ENGINE=false: the built-in engine would join swarms from this host's address
    #   and seed. Debrid (TorBox) is the only intended playback path, so P2P cannot start
    #   by accident - reinforced by DISABLED_STREAM_TYPES below, which keeps plain torrent
    #   results out of every client's stream list in the first place.
    # - OIDC is an env lock so the SSO mapping is code-reviewed GitOps, while one local
    #   operator account stays enabled as the recovery path if Authentik is unreachable.
    sops.templates."aiostreams.env" = {
      content = ''
        BASE_URL=${contract.publications.web.publicUrl}
        SECRET_KEY=${config.sops.placeholder."services/apps/aiostreams_secret_key"}
        PORT=3001
        DATABASE_URI=sqlite://./data/db.sqlite
        AIOSTREAMS_AUTH=${operatorUser}:${
          config.sops.placeholder."services/apps/aiostreams_operator_password"
        }
        AIOSTREAMS_AUTH_PERMISSIONS=${operatorUser}=admin
        AIOSTREAMS_AUTH_REQUIRED=true
        AIOSTREAMS_OIDC_ENABLED=true
        AIOSTREAMS_OIDC_ISSUER=${core.my.contracts.provides.authentik.publications.web.publicUrl}/application/o/${applicationSlug}/
        AIOSTREAMS_OIDC_CLIENT_ID=${integration.clientId}
        AIOSTREAMS_OIDC_CLIENT_SECRET=${config.sops.placeholder.${oidcSecretPath}}
        AIOSTREAMS_OIDC_SCOPES=openid,profile,email,groups
        AIOSTREAMS_OIDC_GROUP_PERMISSIONS=infra-admins=admin,media-users=createConfig
        AIOSTREAMS_OIDC_USERNAME_CLAIM=sub
        AIOSTREAMS_OIDC_ALLOW_LOCAL_LOGIN=true
        AIOSTREAMS_OIDC_AUTO_REDIRECT=false
        TORRENT_ENGINE=false
        DISABLED_STREAM_TYPES=p2p
        STREAMS_HISTORY_RETENTION_DAYS=30
        TEMPLATE_URLS=["https://git.tamtaro.de/complete.json"]
        SEL_SYNC_ACCESS=all
        REGEX_FILTER_ACCESS=all
      '';
    };

    # Host networking like the other containers on this host: the fleet firewall's forward
    # chain has policy `drop` and declares no rule for a container bridge, so a bridged
    # container would reach neither the mesh ingress nor its addons.
    virtualisation.oci-containers.backend = "podman";
    virtualisation.oci-containers.containers."aiostreams" = {
      inherit image;
      extraOptions = [ "--network=host" ];
      environmentFiles = [ config.sops.templates."aiostreams.env".path ];
      volumes = [ "/var/lib/aiostreams:/app/data" ];
    };

    # The upstream image runs as root; the state directory is its data in full
    # (SQLite database and disk cache under /app/data).
    systemd.tmpfiles.rules = [
      "d /var/lib/aiostreams 0750 root root - -"
    ];

    my.contracts.provides.aiostreams = {
      publications."web" = {
        scope = "public";
        endpoint = "web";
        auth = "oidc";
        accessGroups = [
          "media-users"
          "infra-admins"
        ];
        adminGroups = [ "infra-admins" ];
        subdomain = "aiostreams";
        # Native OIDC performs the login; Caddy must not add a second forward-auth layer.
        # The manifest path stays bearer-authenticated by the configuration password.
        # Ingress reaches this over the WireGuard mesh (invariant I10).
      };
      identity.oidc.web = {
        enable = true;
        publication = "web";
        clientId = "aiostreams";
        secretPath = oidcSecretPath;
        redirectPaths = [ "/api/v1/auth/oidc/callback" ];
        # The groups claim is declared, not borrowed from Authentik's shipped mappings:
        # group membership decides AIOStreams permissions (see GROUP_PERMISSIONS above).
        scopeMappings.groups = {
          scopeName = "groups";
          expression = ''
            return {"groups": [group.name for group in request.user.groups]}
          '';
        };
      };
      presentation.tiles."web" = {
        endpoint = "web";
        description = {
          de = "Stremio-Addons für Nuvio gebündelt, mit TorBox-Debrid.";
          en = "Stremio addons bundled for Nuvio, with TorBox debrid.";
        };
        show = true;
        displayName = "AIOStreams";
        category = "Media";
        icon = "globe";
      };
      telemetry.probes."web-http".endpoint = "web";
      telemetry.probes."web-http".kind = "http";
      endpoints.web = {
        # 3001, not the app's default 3000: that port is OpenChamber's on this host.
        port = 3001;
        protocol = "tcp";
        directAccess = {
          enable = true;
          protocol = "tcp";
          interface = "wireguard";
        };
      };
      storage = {
        stateDirs = [ "/var/lib/aiostreams" ];
      };
      # The disk cache (downloaded segments, grabbed NZBs, torrent metadata) regenerates.
      backup = {
        exclude = [ "/var/lib/aiostreams/cache" ];
      };
    };
  };
}
