# Operations

> **Audience:** operators and autonomous agents. How to deploy, reach a host, verify a change, recover
> one you locked yourself out of, and keep the fleet updated. This document states the present; a
> resolved incident belongs in the commit that resolved it.

## 1. Golden rules

1. **Never remove your out-of-band path.** Before any network change, keep at least one working path
   that does not depend on what you change: public-address SSH on the cloud hosts, the WireGuard mesh, a
   wired client with a static address in the affected subnet, or a physical console.
2. **Exactly one DHCP server per segment.** Never run the box DHCP and Kea on the same subnet at once.
3. **Never point DNS at a host that is not serving DNS yet.** The box may resolve through `10.10.10.10`
   only once the resolver answers.
4. **The box is the WAN modem.** The reconciler manages its DNS, DHCP toggle and port forwards only -
   never its LAN address, subnet or Wi-Fi.
5. **Backups and a rollback path first.** Record the current generation before you touch anything.
6. **Preview before activating**, and keep the working tree clean (`nod plan`, `--dry-run`).
7. **Home network changes are maintenance windows.** Do them on site or with guaranteed wired access.

## 2. Reaching a host

| Situation | Use |
|---|---|
| cloud host, any time | public address: `root@173.249.22.211`, `root@37.114.55.91` - the lifeline that survives a broken mesh, a bad route or a lockout |
| everything else | the mesh: `root@10.10.100.x` |

Hosts, zones and addresses are in [architecture.md](architecture.md) §2 and §3. SSH is the out-of-band
operator path: reach the fleet with `~/.ssh/nixfiles-deploy-key`. `~/.ssh/deploy-key` is the node tunnel
secret and must never address a fleet host. `nod` deploys over the node protocol (Iroh on UDP 4100 over the
WireGuard interface), not SSH.

## 3. Deploying

```bash
nod plan <host>                                                 # preview
nod switch <host>                                               # fleet deploy: build, transfer, activate
nixos-rebuild switch --flake .#<host> --target-host root@<addr> # one host
nod rollback <host>                                             # rollback
```

`nod` reads `#nixosConfigurations`; every NixOS host carries its `nodeId` and Iroh `peerEndpoint` ticket
in `inventory/nod.nix` and runs `nod-daemon` (`my.features.system.nod`). `nod` is pinned to the release
tag in `flake.nix` (bump it to the release shipping the integration rollout/worker surface with this
migration). Trust anchors, core store-path trust and the target policy derive from that
inventory. Closures are distributed path-by-path over `store-path-v1`: the coordinator serves closures
with `store.serve` and grants each active target `storeServe` in `nod.node.peers`; targets trust the
coordinator in `store.trust.trustedNodes` and pull only missing paths with `store.pull`. Unsigned
locally built closures set `store.trust.requireNixSignatures = false`; `[artifacts]` and `[cache]` stay
disabled and no builder role is configured. The node transport listens on UDP 4100 on the host's overlay
address, and the firewall admits that port over `wg0` only from the NixOS hosts in `inventory/nod.nix`.
The flake's `nod` output carries the integration declarations from `cld-ops-01`; there is no separate
target projection.

Deployment is not coupled to health probes: a rebuild must be fast and atomic, and the monitoring stack
alerts independently of who deployed what.

### Automatic reconciliation

`cld-ops-01` runs `nod-daemon` (`my.features.system.nod` and `my.features.system.nod-sync`). It tracks
`main`: a `git ls-remote` gate every 60 s, a fast-forward-only integration, one drift comparison per host,
and a canary rollout with automatic rollback. Hosts whose closure already matches are skipped, and the
coordinator and public ingress deploy in the final wave with the coordinator last.

Pushing to `main` is therefore the deploy button; the control is the review before the merge, not the
daemon (ADR-028 in the `nod` repository). The target list is the host declaration; a target that is off or
off the mesh is reported as unreachable and skipped, and the next cycle picks it up when it is back.

State and the checkout live in `/var/lib/nod`: `shared/state.json` (schema v3, including bounded
`verified_history`) is the reconciler state, `shared/gitops-rollout.json` (schema v3) the persisted
rollout, `private/node.key` and `private/identity-state.json` the node identity, `private/audit.*` the
signed audit log/key/head, `shared/events.jsonl` the event journal, `shared/integrations/` the
integration ownership, rollback plan, lock and verified declaration history
(`<name>.revisions.json`) files, `shared/store/` the core store-path
staging/leases/roots/locks/`published.json`, and `/var/lib/nod/nixfiles` the checkout. The VYRX portal
reads `last_applied_rev` from `/var/lib/nod/shared/state.json` when it exists and reports `unknown`
before the first sync. `systemctl status nod-daemon` and `journalctl -u nod-daemon` show the loop. A
refused cycle - dirty checkout, non-fast-forward, downgrade - touches nothing and is visible in the
journal. The integration loop (`nod.node.integrations.reconcile`) reconciles the declarations in the
flake's `nod` output; each integration names its own `env_files` so secrets stay out of the daemon's
environment. `cld-edge-01` alone reconciles Authentik: the declaration is placed there with `runsOn`
and its `authentik-provider-directory.service`/timer (300 s) owns the shared `/var/lib/nod`
lock/state, while a failed rollout rolls applied integration nodes back to their previous verified
declaration. `nod sync rollback --target <host>` converges hosts and rollout-coupled integrations to
the previous verified revision. Generic artifact, target pull-permit, build-campaign and cache state
are not used by this store-path deployment; legacy nod 5 `shared/artifacts/` data is unused once
migration is verified.

`nod integration plan cloudflare --flake .` previews the integration plan, not DNS changes; review the
plan before applying with `nod integration apply cloudflare --flake . --plan-hash <hash>`. `inventory/dns.nix`
declares the external-provider DNS requirements (SMTP2GO sender-domain return-path, DKIM and tracking
CNAMEs) separately from the reconciler; reconcile them and confirm their public answers before
requesting sender-domain verification. These records do not configure SMTP credentials or replace
existing MX, SPF and DMARC records.

**Pre-flight, every session**

- `git status` clean, changes committed;
- `nix flake check` passes;
- the required SOPS secrets are present and decryptable on the target;
- a backup exists and the current generation is recorded (`readlink -f /run/current-system`);
- out-of-band access is confirmed; for a network change, a second device with a static address in the
  affected subnet is online.

**Order.** Servers first (they carry the contracts, outposts and relay hubs), the home LAN core before
the clients that depend on its DHCP and DNS, clients after, embedded network devices last - they change
connectivity and need the servers healthy for a rollback.

## 4. Onboarding a roaming client

A device that cannot run NixOS joins the mesh as a node: one `my.topology.hosts` entry with
`hostType = "client"`, an overlay address and its WireGuard public key. Its private key lives in SOPS at
`infra/wireguard/<name>_private_key`, like every host. The host that declares
`my.features.system.networking.wireguard.clientConfigs = [ "<name>" ]` renders the wg-quick file at
activation, with the key injected by sops-nix (Nix cannot read a SOPS value at build time). Scan it once:

```bash
sudo qrencode -t ansiutf8 -r /run/secrets/rendered/wg-<name>.conf
```

Use `-r`, not a shell redirect: the file is root-only, and `< file` would be opened by the operator shell
before `qrencode` runs.

The profile carries the mesh resolvers as `DNS =`, which is what makes the VPN network able to resolve a
name at all. It is the bootstrap, not the setting: the resolver the device actually uses is still a
choice of its own (Android: *Settings - Network - Private DNS*, hostname `dns.vyrx.de`), and both are
needed - private DNS is global and covers the networks the tunnel is not up on. Verify on the device: a
blocked name must answer `127.0.0.1`, the cloud door must show the client on port 853, and the VPN network
must carry a DNS address rather than an empty list.

An Android client bound to a split-tunnel VPN network gets no `INTERNET` capability, so an app that
requires it (Google push transport) will not use that network - notifications stall until the tunnel is
off. The answer is a per-device declaration: `excludedApplications = [ "com.google.android.gms" ]` on the
host entry, rendered as `ExcludedApplications` in `[Interface]`. The key exists only in the Android client
(`com.wireguard.config.Interface`), so iOS must not set it. Revocation is the inverse, plus the key
rotation in [identity.md](identity.md) §2.

## 5. Verification

```bash
ssh root@<addr>  'systemctl --failed; readlink -f /run/current-system'
ssh root@10.10.10.10 'dig +short @127.0.0.1 vyrx.de; journalctl -u kea-dhcp4-server -n 20'
ssh root@173.249.22.211 'wg show'
nix run .#network-audit                              # every host, on the path it actually uses
nix run .#exposure-audit -- --strict                 # every listening socket, decision or question
```

A deploy is verified when `systemctl --failed` is empty on the host and the activation returned `exit 0`.

## 6. Emergency recovery

Stop as soon as one path works.

1. **Key-based user login**, no password involved: `ssh -i ~/.ssh/id_rsa philipp@173.249.22.211`,
   `…@37.114.55.91`, `…@10.10.10.10`. On the home server this is root already:
   `ssh -i ~/.ssh/id_rsa root@10.10.10.10`.
2. **The mesh:** `ssh root@10.10.100.x`, if peers handshake.
3. **Wired LAN** from a static-address client: `ssh root@10.10.10.10`, box UI `http://10.10.10.1`, AP UI
   `http://10.10.10.20`.
4. **Physical console** for home hardware.

**Which key root trusts.** `hom-srv-01`, `cld-ops-01` and `hom-wrk-01` trust the operator key and the
fleet deploy key (`~/.ssh/nixfiles-deploy-key`, authorised through
`my.features.system.networking.ssh.deployKeys`). The operator key stays authorised everywhere as the
fallback, and `~/.ssh/config` sets no `IdentitiesOnly`, so a mistake here cannot lock the fleet out.

**A bad configuration.** `ssh root@<reachable> 'nixos-rebuild --rollback switch'`, or reboot and pick the
previous generation in the bootloader.

**A lost account password.** `root` is not an option: `PermitRootLogin = prohibit-password` and no root
password is declared. Servers set `users.mutableUsers = false`, so the declared hash is the source of
truth and a hand-set password is overwritten at the next activation.

- *The old password, without touching the host.* Check candidates against a hash from history:
  `git show <rev>^:secrets/secrets.yaml > /tmp/old.yaml`, extract the salt, then
  `openssl passwd -6 -salt "$salt" '<candidate>'` and compare.
- *GRUB over the provider console* (fastest; GRUB has no password): reboot, at the menu press `e`, append
  `init=/bin/sh` to the `linux` line, Ctrl-X, then `mount -o remount,rw /`, `passwd <user>`, `reboot -f`.
- *The provider rescue system:* mount the root filesystem, bind `dev proc sys`, `chroot`, `passwd`.

After a manual change, **fix the declaration too**: with `mutableUsers = false` the next activation writes
the declared hash back, so the password in SOPS is the source of truth and the host is a copy of it.

**A lost network service.** DHCP gone: configure a client statically, re-enable the box DHCP, stop Kea.
DNS gone: point the client at `1.1.1.1`, re-point the box DNS, fix the resolver. Box unreachable: its
default LAN `10.10.10.1` remains the anchor and it is still the modem. Complete loss at home: the box is
still the modem, so recover through it rather than around it.

## 7. Known hazards

Standing conditions that will bite an operator who does not know them.

| Hazard | Why it matters |
|---|---|
| The box DHCP is **off** in the desired state | enabling Kea before reconciling the box gives two DHCP servers on one segment, or none |
| Applying the access-point reconciler unifies the SSIDs to the fleet name on both bands and needs the AP at its current address | it changes the WLAN for everyone, including microcontrollers that store the SSID |
| The remote forward-auth outpost is reached at an overlay address (`10.10.100.1:9055`) | logins on LAN hosts break while the mesh is down |
| The resolver blocklist refresh must not claim the resolver directories | declaring `RuntimeDirectory`/`StateDirectory` for it makes systemd re-own `/run/knot-resolver` and `/var/lib/knot-resolver` as root and kills both resolvers; the refresh writes one file and reloads through systemd |
| The box IPv6 settings are set by hand | a firmware update or reset brings back router advertisements and DHCPv6, and with them a second resolver that answers our names with the public address - silently. Check with `rdisc6 -1 <iface>`: nobody must answer |
| Nothing forces a device to use our resolver | DHCP offers only ours and the box no longer announces itself, but the segment is flat, so a hand-configured device can still bypass it. The remedy is a second segment, not a firewall rule |
| `nod switch` writes the boot entry but advances no profile generation | systemd-boot derives its default from the profile generation, so a reboot can bring a host back on an older configuration. Pin it by hand after a deploy: `nix-env -p /nix/var/nix/profiles/system --set <closure> && switch-to-configuration boot` |
| Nothing may write shell commands into the firewall | the policy is data, projected into the firewall rule options under nftables, which renders and applies one ruleset atomically. A command-shaped policy once flushed a zone NAT mid-reload and left a withdrawn rule in the chain forever |
| A public name gets its certificate only once the name exists in DNS | the CA's resolvers cache the answer it saw before the name was created, so a challenge can keep failing until that cache expires - the zone's SOA minimum, 1800 s here. Order a deployment that introduces a public name the other way round - record first, vhost second - and read the ACME log instead of the site's silence |
| The Bluetooth adapter on `hom-srv-01` can return on a different `hci` index | a replug can bring it back as `hci1` while Home Assistant still looks for `hci0`, leaving the integration in `setup_retry` until the service restarts |
| An OIDC identity link can move under a service | a changed `auth_id` makes the service read the login as a new account and the sync fail. Repair the one row, never delete the user - and derive role names from the publication (`adminGroups`), because a hand-written name that does not exist silently makes everyone a Viewer |

## 8. Maintaining the fleet

`.github/workflows/update.yml` updates `flake.lock`, runs the manifest updater, checks the flake and
builds every inventory host before committing. A failed preparation or host build prevents publication;
the workflow stages the whole working-tree change the updater produced and carries it as one patch, so it
keeps no list of manifest paths of its own.

```fish
nix run .#update-custom-packages                 # discover and update every manifest
nix run .#update-custom-packages -- composio     # a single package
```

Manifests under `packages/custom` and `features` select their upstream with `upstream.type` (release,
revision, PyPI, npm, GitHub release). Source updates measure fixed-output hashes
from the package derivations and verify them with a second build; `github-release` can select exactly one
named asset via `upstream.assetTemplate`. The mutable `latest` download is never a package source. A
failed refresh restores the previous manifest and leaves errors on stderr.

### Major nod runtime upgrades

1. Record each host's current generation with `readlink -f /run/current-system` and back up the node
   state outside `/var/lib/nod`: `shared/state.json`, `shared/integrations/`, the coordinator's
   `shared/gitops-rollout.json`, and `private/node.key`, `private/identity-state.json` and
   `private/audit.*`. Keep the old generations and backups for rollback.
2. Stop `nod-daemon` on all active hosts, coordinator first, so the old coordinator cannot start a
   mixed-protocol rollout after the branch moves.
3. Update the `nod` input and module configuration, run the repository gate (`nix fmt`,
   `deadnix --fail`, `statix check`, `nix flake check`) and build every active host closure before
   pushing `main`.
4. Fast-forward the coordinator's `/var/lib/nod/nixfiles` checkout while stopped, then activate
   targets before the coordinator with `nixos-rebuild switch --flake /home/philipp/dev/nixfiles#<host>
   --target-host root@<addr>` (locally on the workstation) and confirm `nod --version`,
   `nod-daemon`, identity, trust and provider health.
5. After the backup, move aside state that the new major version rejects: schema v1
   `shared/gitops-rollout.json`, target `private/pull-permits.json`, builder
   `private/build/state.json`, `shared/build-campaigns/` and `shared/cache/`. Keep
   `shared/state.json`, node keys/identity, audit files, events, `shared/integrations/` and the
   checkout.
6. Let the coordinator reconcile GitOps and verify a controlled closure rollout over the node
   protocol before removing legacy artifact state. Do not force-push or delete the previous system
   generations.

## OpenChamber workspaces

`my.features.dev.openchamber.enable` installs OpenChamber Desktop on `hom-wrk-01` and
`mob-nb-01` (`role = "both"`) and the headless OpenChamber hub on `hom-srv-01`
(`role = "server"`). A `both` host runs the desktop on `port` (default 7337) and a headless
OpenChamber server on `server.port` (default 7338); the server is an API machine endpoint for the
hub, so the workstation and notebook stay usable as compute machines after boot even without a
graphical login. The desktop windows still connect to the hub as clients.

The desktop's network port is declared once by the feature's `port` option. Activation first checks
that the port is free or already served by a running desktop with the `desktop` runtime; another
listener fails the switch instead of letting the app fall back to a random port. Activation merges
the port and network access into writable desktop settings. Existing UI passwords are retained; if
`uiPasswordSecret` names a SOPS secret, its value becomes the desktop password, otherwise a fresh
device gets a random password stored only in its mode-0600 settings file. The endpoint contract
admits the other enabled OpenChamber hosts (machine peers and server peers) and every inventory
host with `hostType = "client"` over WireGuard; that includes the phone without giving it a NixOS
host entry. `ssh.admitsHosts` likewise admits the declared OpenChamber peers. The feature's
`autostart` option (default on) writes the XDG autostart entry at
`${XDG_CONFIG_HOME}/autostart/openchamber.desktop`; the desktop's own checkbox reflects the file's
existence, and the next activation restores an entry disabled in the app. The entry points at the
Nix wrapper and the pinned OpenCode CLI is also on the session PATH, because the desktop rewrites
`Exec` to its raw Electron path at startup.

OpenChamber's machines feature is a hub-and-spoke topology: clients (desktop windows, browser,
phone) talk only to the hub, and the hub holds the machine registry and routes machine requests
under `/api/openchamber/nodes/<id>/…`. Machines answer only their hub (no transit). The registry is
OpenChamber's runtime state under `~/.config/openchamber/nodes/` (`nodes.json`,
`credentials.json` and the upstream exclusive `registry.lock`); a machine is another OpenChamber
server identified by its `serverId`, with one `hub` client token per hub. The hub's `openchamber`
server is the published instance on `openchamber.vyrx.de` and the authoritative web UI; the
desktops' windows default to it through `defaultHost`.

The hub's machine list is declared implicitly by the feature: on a `role = "server"` host,
`cfg.peers` is every other enabled host whose role is not `server`, and every such peer is a
machine of the hub. A hub machine peer must run the headless server (`role = "both"` here, never a
desktop-only host), because the machine endpoint uses `server.port` and the hub connects through
OpenChamber's own SSH enrollment route. The `openchamber-machines` system service (oneshot at boot
and every ten minutes, as the primary user) runs `features/dev/openchamber/machines.py` against the
local hub API. It logs in with the hub UI password, calls `POST /api/openchamber/nodes` with
`{ method: "ssh", destination, port, command: "/run/current-system/sw/bin/openchamber" }` for each
declared machine. When it creates a machine it PATCHes `{ name, agents: true, auto: true }`
once; later runs leave the runtime's agent/auto switches, satellite projects and window
connections alone. The command runs on the machine as the primary user, calls
`openchamber connect-url --json --kind hub --port 7338`
for a single-use pairing link, and redeems it over the same SSH route; no machine password or
token is stored in nixfiles. Nodes this helper creates are tracked in
`~/.local/state/openchamber/nixfiles-machines.json`; a retired declaration calls
`DELETE /api/openchamber/nodes/<id>`, which revokes the hub token on the machine as well. An offline
machine is retried by the timer and does not fail the unit. The machine's own `openchamber` binary
is installed system-wide by the headless role, so the absolute command is stable. New machines
start with agents off; the helper turns agents and auto placement on when it enrolls them.

Project satellites belong to the OpenChamber runtime, not to Nixfiles: which hub projects a machine
keeps ready, which checkout or clone they use and which gitignored files travel with them are bound
and unbound in the UI and stored in OpenChamber's own state. The hub must already have the project
registered (the binding uses its git repository identity and origin). The machine uses a matching
existing checkout or clones once into its `nodeProjectsRoot` (declared per host under
`machines.thisComputer`, here `/home/philipp/dev` instead of the upstream default `~/projects`),
registers the project, fetches it every ten minutes and before new sessions, and starts new
sessions in a worktree from the default branch. Boundary files are optional gitignored files sent
over the sealed file route; Nixfiles sends neither bindings nor file lists and leaves existing
runtime bindings untouched. Projects on the hub and the machine share notes, todos, plans and
memory by repository identity.

The reverse direction — desktop windows connecting to the hub — uses the window half of the same
registry. `openchamber-server-enroll` and its timer on the hub
(`features/dev/openchamber/server_push.py`) mint one `desktop` client token per declared desktop
through the hub's own admin API, cache the token and its client id in
`~/.local/state/openchamber/server-client-tokens.json`, and deliver it over SSH to the desktop's
`openchamber-host-enroll --set-hub <hub>` helper. The helper verifies the token against the hub,
then reconciles the window entry (`hostId: nixfiles-server:<hub>`, the WireGuard URL, and the token
in `credentials.json`) in `~/.config/openchamber/nodes/` using the upstream exclusive registry lock
and atomic mode-0600 writes. Its reconcile pass runs at activation and through the
`openchamber-enrollment` user timer; it preserves unmanaged window entries, keeps tokens across
switches, updates URLs and retires managed entries that are no longer declared. A desktop no longer
declared on the hub has its cached client token revoked through the hub admin API.
`features/dev/openchamber/settings.nix` and `reconcile.py` (activation only on every role) strip
nixfiles-owned legacy `desktopHosts`/`desktopSshInstances` entries from `settings.json`, leave
interactive legacy entries for OpenChamber's one-time import, remove the old pending-revocation
key, and own the instance settings declared under `machines.thisComputer`: `nodeAgentSlots`,
`autoIncludesLocal`, `nodeProjectsRoot` and `machinePreviewDomain` (null removes the key). On
desktop hosts they also own the desktop settings that Nixfiles declares: local port, LAN access,
`desktopDefaultHostId` and the mode-0600 UI password. OpenChamber 2.10+ imports legacy hosts once
and never re-reads them from settings, so the registry is the single source after migration. The
helpers never write tokens into the Nix store or process arguments; SSH delivery uses stdin. The
`openchamber-legacy-cleanup` oneshot and timer remove the retired Tug/Fleet runtime extension through the local OpenChamber API
and delete only its derived legacy state (`~/.config/tug`, `~/.local/state/tug`, `~/.cache/tug`,
`~/.cache/openchamber-fleet`).

Mobile clients pair with `openchamber-server-pair` on the hub instead of the desktop helper.
`server.publish.enable = true` puts the hub on `openchamber.vyrx.de` through the ingress and
Authentik forward-auth. The publication terminates on the ingress alone (`ingressOnly`) because the
outpost answers only there, admits `infra-admins`, and exempts no path from forward-auth: the
browser interface reaches its own API and WebSockets on the same origin. The UI password and client
tokens remain active for direct WireGuard clients and enrollment; `server.publish.enable` exports
the ingress host's WireGuard addresses as `OPENCHAMBER_PROXY_AUTH_PEERS`, and the proxy-auth patch
turns an `X-Authentik-Username` header from exactly one of those raw TCP peers into a normal UI
session. The live transports flush as they arrive and keep WebSocket reads open for an hour in both
directions.

The headless role runs `openchamber serve --foreground --port 7338 --lan` as the primary user
through the `openchamber-server` systemd unit (plus `--api-only` unless `server.apiOnly = false`):
without `--foreground` the command daemonises and exits, so the unit would report a successful stop
instead of a running server. It restarts always, which turns an unexpected exit into a visible
restart loop rather than a silent stop, and generates a mode-0600 UI password once at
`${XDG_STATE_HOME}/openchamber/server-ui-password`, or reads `server.uiPasswordSecret`; a SOPS
secret reaches the process through `LoadCredential`, never argv. The hub sets `apiOnly = false` so
the browser interface assets are served too; machine endpoints keep the API-only default. The
endpoint contract admits the other enabled OpenChamber hosts and the phone over WireGuard.

Go subscriptions are independent of device enrollment. They are listed in
`inventory/opencode-subscriptions.nix`; the personal-computer role selects the
list through `subscriptions` (so the workstation and notebook machines have the same accounts as
the hub's desktop role), and the headless server hosts select it in their own configuration. The
`openchamber-accounts` oneshot runs as the primary user at boot and when its declaration or SOPS
keys change. It reconciles OpenCode's own credential store with the supported `auth list`,
`import`, `switch` and `logout` commands. Every command uses `--standalone`: its private helper
ends with the command and does not create a background service. Key values reach `auth import`
through stdin and never enter the Nix store or process arguments. Stable IDs preserve selections;
rotated keys are imported before an active declared account is switched and retired declared
credentials are removed. Manually added accounts remain. The reconciliation writes into the
integration that already holds the declared keys and fails loudly rather than guessing on a device
that lists none; a first run prefers `opencode` and falls back to `opencode-go`, because a device
only exposes the integrations its provider catalog knows. Restart OpenCode in the app after changing
credentials if its running integration still shows the previous state. The feature seeds
`accountSwitchProviders: ["opencode-go"]` only when the key is absent; an existing preference remains
owned by OpenChamber.

Account switching defaults to the `opencode-go` provider. OpenChamber rotates stored credentials when
quota or budget exhaustion, or a rate limit of at least a minute, stops a turn. Reset hints control
cooldowns; without a hint the default is one hour, and cooldowns are forgotten on restart. The
active credential belongs to a credential integration, not an individual session. OpenCode shows
its Console as `opencode` and its Go plan as `opencode-go`; which of the two carries the declared
keys depends on the provider catalog the device knows, so the reconciliation follows the existing
store instead of naming one. Switching changes the account used by that integration. A separate
fallback model is an interactive preference; the feature does not configure one. OpenChamber
runtimes on different devices consume the same subscription limits and maintain independent
cooldowns. OpenChamber v2.11.1 already includes OpenCode's `provider.go-limit` and the ChatGPT
workspace limit types in both failover boundaries, so no failover patch is built.

The build applies `features/dev/openchamber/patch-proxy-auth.py`, which teaches OpenChamber's UI
auth a forward-auth login from the configured ingress peers. It checks the raw TCP peer address,
never `req.ip` or a forwarded header, requires a non-empty `X-Authentik-Username` (the ingress
strips client-supplied `X-Authentik-*` headers before forward-auth copies the trusted ones), and
mints a normal session cookie with the same JWT so session-only routes, notifications and
WebSocket upgrades all keep working, including account-aware session validation. Without
`OPENCHAMBER_PROXY_AUTH_PEERS` the patch is inert, so desktop runtimes and direct WireGuard clients
go through the unchanged password and bearer-token paths. `checks/openchamber-proxy-auth.nix`
guards the patch's shape and rejects trusting forwarded addresses.

Personal OpenCode directives live in `user/philipp/opencode/directives/*.md`. Home Manager combines
them in lexical order into one generated Markdown bundle and registers that bundle through
`opencode.json`'s `instructions` array. OpenCode loads these instructions after the agent/provider
system prompt and the discovered `AGENTS.md` files; they do not replace either. The generated
`~/.config/opencode/opencode.json` is Nix-owned; further OpenCode settings belong in that module,
not in a UI rewrite of the file. The global `~/.config/opencode/AGENTS.md` remains the user-owned
file edited by OpenChamber's Settings → Behavior page, while the repository `AGENTS.md` stays
project-owned. `01-compute.md` describes machine placement for heavy work: sessions on a machine
run their builds there, and sessions on the hub delegate to a machine session instead of building
on the control-plane host. `03-builds.md` covers bounded builds: on memory-limited machines such as
`mob-nb-01`, and in any agent shell, heavy builds, test suites and Nix checks run through
`capped-run`, which starts a transient systemd user unit with `MemoryMax=10G` and
`MemorySwapMax=0` by default (`--mem` and `--swap` override them), sets `CARGO_BUILD_JOBS` and
`RUST_TEST_THREADS` to 2 (`--jobs`), inherits the caller's working directory, `HOME` and `PATH`,
writes combined output to `${TMPDIR:-/tmp}/opencode/capped-run-<unique>.log` or `--log PATH`, blocks
until exit and returns the command's status (`--quiet` omits the tail). Agent sessions start long
work once and wait for the completion notification instead of polling. `mob-nb-01` carries a 32 GiB
swapfile at `/var/lib/swapfile` and bounds Nix to `max-jobs = 2` and `cores = 4`. `hom-wrk-01`
(46 GB) remains the preferred machine for the heaviest builds when online, while `hom-srv-01` stays
control-plane only.

OpenChamber's optional shared `opencode serve --service` mode is not enabled. The pinned Nix CLI
registers its service under the channel-specific file while the desktop client looks for the
generic one; enabling the toggle without aligning that would start a second unreachable daemon.

The upstream Nix build uses import-from-derivation for its Bun dependency catalog. Evaluation can
therefore build the converter. Keep the upstream nixpkgs/Bun pin with the OpenChamber input: its
OpenCode build requires the matching Bun runtime. The feature's server role is evaluated and built
with the same pin. Updates go through the repository gate and a server and desktop build before
activation; the proxy-auth patch guard must pass first.
