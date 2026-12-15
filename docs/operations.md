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

Hosts, zones and addresses are in [architecture.md](architecture.md) §2 and §3. Reach the fleet with
`~/.ssh/nixfiles-deploy-key`. `~/.ssh/deploy-key` is the node tunnel secret and must never address a
fleet host.

## 3. Deploying

```bash
nod plan <host>                                                 # preview
nod switch <host>                                               # fleet deploy: build, transfer, activate
nixos-rebuild switch --flake .#<host> --target-host root@<addr> # one host
nod rollback <host>                                             # rollback
```

`nod` reads `#nixosConfigurations` and the `nodTargets` projection: every deploy target - the five
hosts, the agentless router, access point and Cloudflare reconciler, and each ESPHome device - maps to
the `targetHost` it dials, which for a host is its WireGuard address. An `output-surfaces` check forces
the projection and requires every target to name an address, so a broken deploy surface fails the build
instead of a rollout. There is deliberately no `deploy` output.

Deployment is not coupled to health probes: a rebuild must be fast and atomic, and the monitoring stack
alerts independently of who deployed what.

### Automatic reconciliation

`cld-ops-01` runs `nod daemon` (`my.features.system.nod-sync`). It tracks `main`: a `git ls-remote`
gate every 60 s, a fast-forward-only integration, one drift comparison per host, and a canary rollout
with automatic rollback. Hosts whose closure already matches are skipped, and the host that runs the
daemon is deployed last.

Pushing to `main` is therefore the deploy button; the control is the review before the merge, not the
daemon (ADR-028 in the `nod` repository). Every host is in scope: a machine that is off or off the mesh
is reported as unreachable and skipped, and the next cycle picks it up when it is back.

State and the checkout live in `/var/lib/nod`; `systemctl status nod-sync` and
`journalctl -u nod-sync` show the loop. A refused cycle - dirty checkout, non-fast-forward,
downgrade - touches nothing and is visible in the journal.

`nod switch cloudflare --dry-run` previews orchestration, not DNS changes; preview the actual diff with
`nix run .#sync-cloudflare -- --dry-run --prune` and read it in full before applying.
`checks/cloudflare.nix` exercises the action contract and reconciliation against isolated fixtures,
including idempotency and protection of foreign and ACME records. `inventory/dns.nix` declares the
external-provider DNS requirements (SMTP2GO sender-domain return-path, DKIM and tracking CNAMEs)
separately from the reconciler; reconcile them and confirm their public answers before requesting
sender-domain verification. These records do not configure SMTP credentials or replace existing MX, SPF
and DMARC records.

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

## OpenChamber workspaces

`my.features.dev.openchamber.enable` installs OpenChamber Desktop on `hom-wrk-01` and
`mob-nb-01` (`role = "desktop"`) and the headless OpenChamber runtime on `hom-srv-01`
(`role = "server"`). `role = "both"` runs the desktop and the headless server on
one host, with different ports. Clients use the desktops for local work and the server runtimes for
work that must outlive a laptop.

The desktop's network port is declared once by the feature's `port` option (default 7337).
Activation first checks that the port is free or already served by a running desktop with the
`desktop` runtime; another listener fails the switch instead of letting the app fall back to a
random port. Activation merges the port and network access into writable desktop settings. Existing
UI passwords are retained; if `uiPasswordSecret` names a SOPS secret, its value becomes the desktop
password, otherwise a fresh device gets a random password stored only in its mode-0600 settings file.
The endpoint contract admits the other enabled OpenChamber hosts and every inventory host with
`hostType = "client"` over WireGuard; that includes the phone without giving it a NixOS host entry.
The feature's `autostart` option (default on) writes the XDG autostart entry at
`${XDG_CONFIG_HOME}/autostart/openchamber.desktop`; the desktop's own checkbox reflects the file's
existence, and the next activation restores an entry disabled in the app. The entry points at the Nix
wrapper and the pinned OpenCode CLI is also on the session PATH, because the desktop rewrites
`Exec` to its raw Electron path at startup. A device's desktop must be running to use its
workspace.

### One server, thin clients

The server role is the session authority. Desktop clients seed one host per server-role host
(`nixfiles-server:<name>`) and default to `defaultHost` (the home server), so a session starts on the
server, not locally; `local` remains only as the offline fallback.

Enrollment runs server → desktop, because desktops do not have a primary-user SSH path to the
servers while servers do. `openchamber-server-enroll` (oneshot at boot, then every ten minutes) mints
one client token per declared desktop through the server's UI password and delivers it over SSH as
the primary user; `tug-pair --set-server-token` verifies it against
`/api/config/settings` and writes the host entry. Tokens travel over stdin, never argv or logs, and a
removed desktop is revoked through the existing pending-revocation path.

Mobile clients pair with `openchamber-server-pair` on the server instead of the desktop helper.

The headless role runs `openchamber serve --foreground --port 7338 --lan` as the primary user
through the `openchamber-server` systemd unit: without `--foreground` the command daemonises and
exits, so the unit would report a successful stop instead of a running server. It restarts always,
which turns an unexpected exit into a visible restart loop rather than a silent stop, and generates
a mode-0600 UI password once at `${XDG_STATE_HOME}/openchamber/server-ui-password`, or reads
`server.uiPasswordSecret`; a SOPS secret reaches the process through `LoadCredential`, never argv.
`server.apiOnly = true` (the default) serves the API alone; the published instance on `hom-srv-01`
sets it false so the browser interface assets are served too. The endpoint contract admits the
desktop peers and the phone over WireGuard. `openchamber-server-pair` on a server prints a
one-time QR/link for a desktop or phone; the client imports it in Settings → Remote Instances. The
desktop helper `openchamber-mobile-pair` does the same for a phone connecting to a desktop. Pairing
links are single-use secrets and are never written into the Nix store.

`server.publish.enable = true` puts the server's endpoint on `openchamber.vyrx.de` through the
ingress and Authentik forward-auth. The publication terminates on the ingress alone
(`ingressOnly`) because the outpost answers only there, admits `infra-admins`, and exempts no path
from forward-auth: the browser interface reaches its own API and WebSockets on the same origin.
The UI password and client tokens remain active for direct WireGuard clients and enrollment;
`server.publish.enable` exports the ingress host's WireGuard addresses as
`OPENCHAMBER_PROXY_AUTH_PEERS`, and the proxy-auth patch turns an `X-Authentik-Username` header
from exactly one of those raw TCP peers into a normal UI session. The live transports flush as
they arrive and keep WebSocket reads open for an hour in both directions.

Native device tokens connect desktops directly over WireGuard. `tug-pair --issue`
runs on the target over the existing operator SSH identity and creates one `desktop` client token
through the target's local admin API (`POST /api/client-auth/clients`); the source stores that token
in `desktopHosts`. Only initial enrollment uses SSH. Before issuing, the target ensures its own
`desktop-local` token: if it is missing or rejected, it logs in over loopback with the stored UI
password and creates a permanent `desktop-local` client, so enrollment does not depend on a manual
UI login. UI passwords and local desktop tokens stay on the target. Subsequent connections need
neither SSH nor a relay. A user timer retries enrollment one minute after login and five minutes
after each completed attempt; its oneshot process starts no server and exits after checking the
peers. An offline peer keeps its saved entry. A revoked token is reported and is not automatically
replaced. Remove the managed local entry to request enrollment again, or pair it in the app. The
operator SSH identity must be available for enrollment, for example through an unlocked SSH agent.
The Nix-managed IDs use the `nixfiles:` prefix; personal connections remain untouched.
`defaultHost` selects a peer or `null` (Local) at desktop startup; an offline peer falls back to
Local.

The switch removes managed SSH entries, discards their old tunnel tokens once and registers native
host addresses from the inventory. Native tokens are retained on later switches. Both settings writers
take an exclusive `flock` on `.settings.lock` and atomically replace only a changed document; a peer
that disappears from the declaration is queued for best-effort revocation on the next enrollment
pass. Electron serialises its own writes only inside its process and upstream exposes no external
settings API, so avoid simultaneous device edits during activation or enrollment. Restart the desktop
after migration to release its old SSH sessions.

Go subscriptions are independent of device enrollment. They are listed in
`inventory/opencode-subscriptions.nix`; the personal-computer role selects the
list through `subscriptions`, and the two headless server hosts select it in their own configuration.
The `openchamber-accounts` oneshot runs as the primary user at boot and when its declaration or SOPS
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
cooldowns.

The pinned OpenChamber v2.8.0 does not include OpenCode's `provider.go-limit` in either failover
boundary by itself. `features/dev/openchamber/patch-limit-failover.py` adds it to the server
classifier and to the generated OpenCode plugin in one build phase, and fails when either upstream
block changes shape. `checks/openchamber-failover.nix` exercises both patch boundaries and rejects a
drifted shape. Without this patch the seeded `opencode-go` switch never fires for an OpenCode Go
quota exhaustion.

The same build applies `features/dev/openchamber/patch-proxy-auth.py`, which teaches OpenChamber's
UI auth a forward-auth login from the configured ingress peers. It checks the raw TCP peer address,
never `req.ip` or a forwarded header, requires a non-empty `X-Authentik-Username` (the ingress
strips client-supplied `X-Authentik-*` headers before forward-auth copies the trusted ones), and
mints a normal session cookie with the same JWT so session-only routes, notifications and
WebSocket upgrades all keep working. Without `OPENCHAMBER_PROXY_AUTH_PEERS` the patch is inert, so
desktop runtimes and direct WireGuard clients go through the unchanged password and bearer-token
paths. `checks/openchamber-proxy-auth.nix` guards the patch's shape and rejects trusting
forwarded addresses.

Every immediate directory in `features/dev/openchamber/plugins/` is merged into the app's own
built-in registry; an ID or directory collision with an upstream built-in fails the build instead of
replacing it. Its manifest and runtime assets are validated by OpenChamber's own package inspector
during the build. The manifest requires `openchamber.apiVersion: 1`, a non-empty semver `version`,
and `openchamber.id = openchamber-builtin-<directory>`; the older `panel.id` is accepted when
`openchamber.id` is absent, and both must agree when present. `contributes.panel` is optional:
service-only, background-only, page-only and `opencodePlugin`-only extensions are valid. Panel
entries must point at self-contained HTML with built scripts; service entries must be built JS.
App-shipped extensions trust the permissions declared in the repository and can be disabled in the
UI. Runtime extensions remain supported through Settings → Extensions and `/new-extension`; the
feature does not replace the writable extension catalog. See
[`plugins/README.md`](../features/dev/openchamber/plugins/README.md) for the package contract and how
to promote a runtime extension into the configuration.

`fleet-session-journal` is the panel-less fixture: it ships only a local service and a
`sessionEvents` subscription with content, appends each event to its private data directory, and is
disabled without deleting data. Built-in services run as the primary user with normal process access;
treat their code and data as trusted configuration. `fleet-opencode-tools` is the
`contributes.opencodePlugin` fixture: it adds the `fleet_runtime` tool through the managed OpenCode
config while the extension is enabled, and removes it when the extension is disabled.

Tug is a normal OpenChamber runtime extension, not a built-in. The `tug` input
provides its portable `extensions/openchamber` package unchanged (ID `tug`); the
OpenChamber core is built without it. After the runtime is up, a server system service installs and
approves it through OpenChamber's official `/api/guests` install and capabilities routes; a desktop
user service does the same with the local app's client token. That desktop unit treats an app that is
not running yet as a deferred retry, so a headless switch does not fail Home Manager activation; its
timer installs the extension when the app starts. The installer approves exactly the capabilities the
package requests, so a version that widens its scope shows as needs-approval until the system
deploys the new package. Because the extension is not part of the app build, a Tug
version bump changes only the small extension path and does not rebuild the OpenChamber core.
Every OpenChamber host also installs the `tug` CLI and `tug-agent`; `TUG_AGENT_PATH` names the
stable system profile binary and `TUG_SSH_PATH` names the packaged OpenSSH client. The controller and
the agent pin protocol 1.4 exactly: a Tug version bump moves both through this input in one deploy,
and a mixed pair is refused before a workspace opens, with no fallback.
Hosts are machine-level in `$XDG_CONFIG_HOME/tug/hosts.json`; a project states what it
needs in `workspaces/<project-id>.json`. `requires` names tags every host must carry, and the
optional `hosts` array is an allowlist for exceptions; without it the project uses every host in the
registry, so it never duplicates the machine list. A project file is required: without one the
controller reports `CONFIG_MISSING`; `tug init` or the `tug_init` tool creates it. Excludes are
explicit; there is no implicit `.git`, `.direnv/` or `result*` baseline and no synthesized
workspace. A host's optional
`allow` list limits it to `workspace`, `scratch`, `transfer` or `attach` operations; tags remain
suitability, not authorization. `maxReplicas` (default 4, hard cap 16) bounds the replica pool per
host and workspace, `replicaIdleHours` (default 168) evicts idle derived replicas, and
`attachments` names the remote trees the host exposes. An explicit `allow` list must include
`attach` to bind an attached project; `tug attach add` adds it. The panel edits both local
documents and shows which hosts are eligible; nothing is written into the repository. A legacy
`fleet.json` or `tug.json` is never read: while no split project file exists, loading reports
`config-legacy` with an actionable `tug init` hint, and `tug init` writes the split project beside
it without importing its settings. `tug init --subtree <path>` roots a project at a repository
subpath and gives it its own project file, which every worktree of that repository shares.
A chat without a project uses OpenChamber's internal chat-data directory: Tug loads the project
from `defaults.json` (`tug default /home/philipp/dev/nixfiles`), so the tools work there too.
Without a default it shows “No project selected”; a real unconfigured project still reports
`CONFIG_MISSING` rather than borrowing the default. `tug_hosts` lists the global host registry
even without a project. `tug doctor` reports each state root's filesystem type, writability and free
space, warns on a network filesystem where `flock` and `(dev,ino)` identity are unreliable, and
exits 8 on a warning; `tug_hosts` and `tug hosts --probe` show reachability, agent facts and that
space.

Personal OpenCode directives live in `user/philipp/opencode/directives/*.md`. Home Manager combines
them in lexical order into one generated Markdown bundle and registers that bundle through
`opencode.json`'s `instructions` array. OpenCode loads these instructions after the agent/provider
system prompt and the discovered `AGENTS.md` files; they do not replace either. The generated
`~/.config/opencode/opencode.json` is Nix-owned; further OpenCode settings belong in that module,
not in a UI rewrite of the file. The global `~/.config/opencode/AGENTS.md` remains the user-owned
file edited by OpenChamber's Settings → Behavior page, while the repository `AGENTS.md` stays
project-owned.

The agent tools are `tug_run`, `tug_status`, `tug_sync`, `tug_fetch`, `tug_upload`,
`tug_download`, `tug_read`, `tug_write`, `tug_edit`, `tug_hosts`, `tug_init`, `tug_jobs`,
`tug_job_status`, `tug_job_cancel`, `tug_recover` and `tug_gc`. `tug_run` is the normal path: it
synchronizes when the local tree changed, then executes, with `sync: auto` as the default and
`sync: never|plan|apply` available to the agent per call. There is no user-facing sync switch.
Hosts can carry tags, and `tug_run` accepts `host: auto` with requirements: candidate probes run in
parallel and an unreachable host is skipped with the reason, then the choice prefers a host with a
warm replica at the desired manifest, the most free replica-root space, and finally registry
order. A projectless chat uses an explicit `target: "scratch"` for remote-only work; scratch is a
private per-session remote directory without a source, manifest or generation. `tug_upload` and
`tug_download` move one regular file at a time with streaming, SHA-256 verification, atomic
publish and no overwrite by default. Uploads go only into scratch; downloads read scratch or an
existing replica. The remote text tools follow the same boundary: `tug_write` and `tug_edit`
write into scratch, and in an attached project `tug_write` with `target: "workspace"` writes the
attachment instead, creating parents and refusing an existing path unless `overwrite` is set.
`tug_edit` stays scratch-only and refuses a changed file through `expectedDigest`; `tug_read`
pages UTF-8 text with a digest while it can also read an existing replica. Status,
fetch and sync plan are read-only and never create a replica. A sync plan
returns a `planToken`; `tug_sync --apply` refuses a different plan with `PLAN_STALE`.
`tug_run` with `background: true` returns a job id and resumes the
same session via OpenCode's official synthetic-message API when the job finishes; `tug_jobs` lists
the session's jobs and `tug_job_status` returns their tails. `tug_run` evaluates the combined
sync-and-run descriptor under `tug.run` and the exact command under OpenCode's `shell` permission.
Fetch evaluates `edit` and `external_directory`, and
sync apply/recovery use dedicated Tug actions. Background jobs run in a detached supervisor
launched by the extension service; it owns the SSH connection and writes records under
`~/.local/state/tug`, so an OpenCode runtime restart or plugin reload leaves the job
running. An OpenChamber service stop or machine reboot interrupts it; the remote agent kills the
process group when the SSH session closes. Without the service (plugin-only install) or with
`TUG_SUPERVISOR=off`, jobs fall back to the runtime-bound path and report `supervised: false`.
The supervisor has no listener and no new credential; its state directory is `0700` and its files
are `0600`. A service upgrade replaces an idle supervisor of another version; while a job is active
the old supervisor keeps running and the handover is deferred until it is idle.

An attached project is a third root kind beside managed and scratch: a user-owned remote tree read
and written file by file, never mounted, copied or synced. It is registered with
`tug attach add <host> <name> <root>` (human-only; `accept` re-consents a replaced identity),
listed with `tug attach list`, removed with `tug attach remove`, and bound to an empty local
project directory with `tug init --attach <host>:<attachment>`. The project file carries
`source.kind: "attached"` and refuses `excludes`, `roots` and `scope`. In an attached project the
native tools keep their names and route project paths to the attachment, while paths outside the
project and the metadata files `.opencode/**`, `opencode.json`, `opencode.jsonc`, `AGENTS.md` and
`CLAUDE.md` stay local; `shell` routes by `workdir`; search argv comes from the human-edited
project config. `patch` is local-only: a patch that touches the attachment is refused with
`ROUTE_UNSUPPORTED`, and one that mixes local and attached paths with `ROUTE_PATCH_MIXED`, so use
`edit` or `write` there. `tug_sync` and `tug_recover` are refused, while `tug_run`, `tug_read`,
`tug_write`, `tug_download` and `tug_fetch` with `target: "workspace"` address the attachment, and
`tug status` reports its state. There is no LSP, watcher, snapshot undo or local file explorer; a
broken config fails closed for attached projects.
An attachment may register named secondary roots with `tug attach add-root <host> <name>
<root-name> <root>`; each is its own registration with its own identity and `attachment@root`
permission key, accepted and removed per root with `accept-root` and `remove-root`. A symlink that
leaves one registered root and lands in another root of the same attachment resolves there
explicitly. `tug attach remove` takes the exclusive attachment lock and never touches the root.

OpenChamber's optional shared `opencode serve --service` mode is not enabled. The pinned Nix CLI
registers its service under the channel-specific file while the v2.8.0 desktop client looks for the
generic one; enabling the toggle without aligning that would start a second unreachable daemon.

The upstream Nix build uses import-from-derivation for its Bun dependency catalog. Evaluation can
therefore build the converter. Keep the upstream nixpkgs/Bun pin with the OpenChamber input: its
OpenCode build requires the matching Bun runtime. The feature's server role is evaluated and built
with the same pin. Updates go through the repository gate and a server and desktop build before
activation; the failover patch guard must pass first.
