{
  config,
  lib,
  pkgs,
  fleetConfigs,
  inputs,
  ...
}:

let
  serviceAddressLib = import ../../../../contracts/topology/lib/service-address.nix { };
  cfg = config.my.features.services.authentik.server;
  smtp = config.my.features.system.smtp;
  systems = fleetConfigs.systems config;
  # Admit actual HTTP consumers, not a trust level named after their transport. Caddy's predicate
  # is shared with its route generation; independent outposts also consume this core API listener.
  httpConsumerHosts = lib.attrNames (
    lib.filterAttrs (
      name: system:
      let
        consumer = system.config;
        caddy = consumer.my.features.services.caddy;
        outposts = consumer.my.features.services.authentik.outpost;
        address = "${
          serviceAddressLib.serviceAddress {
            topology = config.my.topology;
            consumer = config.my.topology.hosts.${name};
            peer = config.my.topology.hosts.${config.networking.hostName};
          }
        }:${toString cfg.listenPort}";
      in
      name != config.networking.hostName
      && (
        (caddy.forwardAuthRequired && caddy.authentikOutpostAddress == address)
        || lib.any (outpost: outpost.enable && outpost.coreAddress == "http://${address}") [
          outposts.proxy
          outposts.ldap
        ]
      )
    ) systems
  );

  # Constructors for blueprint entries. They belong to this feature, not to the framework: they encode
  # authentik's rules, and they exist so that a model name, a reference kind and the placement of a field
  # cannot be mistyped into an entry that is silently skipped.
  blueprintLib = import ../lib/blueprint.nix { inherit lib; };

  # The core as this host reaches it: the LAN address while both sides are at home, otherwise the overlay
  # address (the topology contract).

  # Blueprint application is asynchronous upstream: the API's apply endpoint and the hourly discovery both
  # only queue a task. The unit below queues the same task and then waits for the effect, so a deploy is
  # finished when the objects exist, not when a file was written.
  blueprintsApplyTimeoutSeconds = 900;

  # Where the drift report publishes its finding count for the node-exporter textfile collector. The
  # directory is authentik's, so the writer creates it; the monitoring feature points its collector at the
  # same path, and the coupling is the file rather than an import (docs/identity.md §11.6).
  metricsTextfileDir = "/var/lib/authentik-metrics";

  # Blueprint data: discovery, checks, the four documents and the directory they assemble into. It lives
  # in its own module because it has its own owner - authentik's object model and the fleet contracts.
  blueprints = import ./blueprints.nix {
    inherit
      config
      lib
      pkgs
      blueprintLib
      fleetConfigs
      ;
    nodLib = inputs.nod.lib.nod;
  };

  # The fleet integration declaration rendered as the one file
  # `nod integration apply` reads on this host. It is the same projected entry
  # from the fleet declaration, so the bootstrap, timer and coordinator cannot
  # disagree about fields.
  providerConfig =
    if cfg.provider == null then
      null
    else
      (pkgs.formats.toml { }).generate "authentik-provider.toml" {
        integrations.authentik = lib.filterAttrs (_: value: value != null) cfg.provider;
      };

  # `nod integration apply` stores integration ownership under
  # `<state-dir>/shared/integrations`.
  #
  # With the system policy installed, the CLI records its signed audit entry
  # through the local nod-daemon control socket. The unit is ordered after
  # `nod-daemon.service`, but Type=simple has no readiness notification, so wait
  # for the socket before invoking the CLI.
  waitForNodDaemon = pkgs.writeShellScript "wait-nod-daemon" ''
    set -eu
    attempts=0
    while [ "$attempts" -lt 60 ]; do
      if [ -S /run/nod/daemon.sock ]; then
        exit 0
      fi
      attempts=$((attempts + 1))
      ${pkgs.coreutils}/bin/sleep 0.5
    done
    echo "wait-nod-daemon: /run/nod/daemon.sock did not appear" >&2
    exit 1
  '';

  # What the feature depends on, checked after every apply. A successful apply is not the same as a world
  # that matches the declaration: the object permission that lets a consumer read the directory lives in the
  # database rather than in a blueprint, so a fresh install would come up looking healthy while Jellyfin could
  # not search. These are the invariants the design rests on, and a deploy that breaks one must fail.

  # Apply path: queue the task and wait for the effect, then check the invariants above. Only the blueprints
  # this repository owns are sent - the ownership label, not `enabled`, decides. Applying authentik's own
  # defaults would silently revert an administrator's edit to their objects at every deploy (see E1). It
  # asserts on `last_applied` rather than on `status` alone: status describes the last attempt, so a failed
  # apply leaves the previous value behind and a blueprint can read `successful` while the object it declares
  # does not exist.
  # A Python script that is compiled as part of its own build. The script runs on the host, but a
  # syntax error must fail the build here, not the deploy there: a derived artifact validates itself
  # (AGENTS.md, "Where an assertion belongs").
  pythonScript =
    name: text:
    pkgs.runCommandLocal name { nativeBuildInputs = [ pkgs.python3 ]; } ''
      cat > "$out" <<'PY'
      ${text}
      PY
      python3 -c 'import py_compile, sys; py_compile.compile(sys.argv[1], cfile="/tmp/script.pyc", doraise=True)' "$out"
    '';

  blueprintsApplyScript = pythonScript "authentik-apply-blueprints.py" ''
    import os
    import sys
    import time
    from pathlib import Path

    from yaml import YAMLError, load

    from django.apps import apps

    from authentik.blueprints.models import BlueprintInstance
    from authentik.blueprints.v1.common import BlueprintEntryDesiredState, BlueprintLoader, YAMLTag
    from authentik.blueprints.v1.importer import Importer
    from authentik.blueprints.v1.tasks import apply_blueprint
    from authentik.core.models import Token, User
    from authentik.lib.config import CONFIG
    from authentik.providers.ldap.models import LDAPProvider

    EXPECTED = ${builtins.toJSON blueprints.expectations}
    OWNER_LABEL = ("${blueprintLib.ownerLabelName}", "${blueprintLib.ownerLabelValue}")
    root = Path(CONFIG.get("blueprints_dir"))
    deadline = time.monotonic() + ${toString blueprintsApplyTimeoutSeconds}

    ${ownershipPython}

    ${relationsPython}

    ${directoryPython}

    paths = owned_paths()
    if not paths:
        print("FAILED: no owned blueprints in " + str(CONFIG.get("blueprints_dir")))
        sys.exit(1)

    # Two phases: the credential must exist before the provider can run, and the
    # provider must create the directory before the blueprints that reference it
    # apply. The bootstrap phase applies only the access blueprint and skips the
    # checks that need the full world; the rest phase runs the full verification.
    phase = os.environ.get("AUTHENTIK_BLUEPRINT_PHASE", "all")
    if phase == "bootstrap":
        paths = [path for path in paths if path == "00-system/provider-access.yaml"]
    elif phase == "rest":
        paths = [path for path in paths if path != "00-system/provider-access.yaml"]
    if not paths:
        print(f"FAILED: no owned blueprints for phase {phase}")
        sys.exit(1)

    if phase != "bootstrap":
        preflight = directory_observations()
        if preflight["failures"]:
            for failure in preflight["failures"]:
                print("FAILED directory preflight: " + failure, file=sys.stderr)
            sys.exit(1)
        for category in ("pending", "inactive"):
            for observation in preflight[category]:
                print(f"DIRECTORY {category}: {observation}")

    # The worker's discovery creates the instance rows, asynchronously and not necessarily before this unit
    # starts on a fresh database. Wait for every owned file to be instantiated before applying any of them.
    while True:
        instances = list(BlueprintInstance.objects.filter(enabled=True, path__in=paths))
        missing = sorted(set(paths) - {instance.path for instance in instances})
        if not missing:
            break
        if time.monotonic() > deadline:
            print("FAILED, discovery did not instantiate: " + ", ".join(missing))
            sys.exit(1)
        time.sleep(3)

    before = {i.name: i.last_applied for i in instances}

    def send(targets):
        for instance in targets:
            apply_blueprint.send_with_options(args=(instance.pk,), rel_obj=instance)

    def settle(targets):
        """Wait until every target reports a fresh, successful apply; return the names still waiting."""
        while True:
            time.sleep(3)
            waiting = []
            for instance in targets:
                instance.refresh_from_db()
                if instance.status == "error":
                    continue
                previous = before[instance.name]
                if not (
                    instance.last_applied is not None
                    and instance.status == "successful"
                    and (previous is None or instance.last_applied > previous)
                ):
                    waiting.append(instance.name)
            if not waiting:
                return []
            if time.monotonic() > deadline:
                return waiting

    # The order across blueprint files is not guaranteed by authentik, so the dependency is declared with the
    # meta model rather than retried here: `ldapDependencies` makes the outposts blueprint apply the
    # consumers blueprint first, because the provider carries a permission for the consumer's roles. A deploy
    # that breaks such a dependency fails loudly instead of being papered over by a second pass.
    send(instances)
    waiting = settle(instances)

    if waiting:
        print("FAILED apply, still not settled: " + ", ".join(sorted(waiting)))
        sys.exit(1)

    if phase == "bootstrap":
        print("applied and verified: " + ", ".join(sorted(before)))
        sys.exit(0)

    failures = []

    def expect(description, condition):
        if not condition:
            failures.append(description)

    # Derived invariants. The existential level parses every owned blueprint with the importer - the same
    # source the apply uses - and queries the database for each declared object, so a missing object fails
    # the deploy instead of hiding behind a `successful` status (the failure mode of §6.2). Entry types
    # whose identifiers contain a YAML tag (stage and policy bindings) are covered by the cardinal checks
    # below. A tombstone must resolve to nothing: that is the rename discipline of §11.3, enforced.
    for path in paths:
        blueprint = Importer.from_string((root / path).read_text(encoding="utf-8"), {}).blueprint
        for entry in blueprint.iter_entries():
            model_name = entry.get_model(blueprint)
            if model_name == "authentik_blueprints.metaapplyblueprint":
                continue
            identifiers = entry.identifiers or {}
            if any(isinstance(value, YAMLTag) for value in identifiers.values()):
                continue
            model = apps.get_model(*model_name.split("."))
            exists = model.objects.filter(**identifiers).exists()
            state = entry.get_state(blueprint)
            if state == BlueprintEntryDesiredState.ABSENT:
                expect(f"tombstone {model_name} {identifiers} is gone", not exists)
            else:
                expect(f"{model_name} {identifiers} resolves to an object", exists)

    for identifier in EXPECTED["sopsBackedTokens"]:
        token = Token.objects.filter(identifier=identifier).first()
        expect(f"token {identifier} exists", token is not None)
        if token is not None:
            expect(f"token {identifier} is unmanaged (managed={token.managed!r})", token.managed is None)
            expect(f"token {identifier} does not expire (expiring={token.expiring!r})", token.expiring is False)

    # Relation ownership: the declared relation sets are derived from the blueprints themselves (see
    # relation_diffs), so a relation this repository does not declare - like the 2026-09-20 orphaned
    # bindings on the shared authorization flow - fails the deploy instead of denying every login.
    failures.extend(relation_diffs(paths))
    # The preflight is an observation, not a lock against concurrent UI updates.
    failures.extend(directory_observations()["failures"])

    provider = LDAPProvider.objects.first()
    expect("an LDAP provider exists", provider is not None)
    for username in EXPECTED["searchFullDirectoryAccounts"]:
        user = User.objects.filter(username=username).first()
        expect(f"service account {username} exists", user is not None)
        if user is not None and provider is not None:
            expect(
                f"{username} may search the full directory",
                user.has_perm("search_full_directory", provider)
                or user.has_perm("authentik_providers_ldap.search_full_directory"),
            )

    if failures:
        for failure in failures:
            print(f"FAILED invariant: {failure}")
        sys.exit(1)

    print("applied and verified: " + ", ".join(sorted(before)))
    sys.exit(0)
  '';

  # Drift report: report only, never correct. The apply only runs when the deployment changed, so a
  # change made in the interface is invisible until the next deploy - exactly the window in which the
  # ownership rule needs a voice. It compares the declared scalar fields against the objects and lists
  # the recent interface events, and it changes nothing in authentik: the only file it writes is the
  # finding count for the monitoring stack. Only `state: present` entries declare a field the repository
  # owns; a seed (`state: created`) supplies an initial value the interface owns afterwards, so a
  # difference there is not drift and reporting it would be a false alarm that never clears
  # (docs/identity.md §11, practices.md §6.14).
  driftReportScript = pythonScript "authentik-drift-report.py" ''
    import sys
    import time
    from pathlib import Path

    from django.apps import apps
    from yaml import YAMLError, load

    from authentik.blueprints.v1.common import BlueprintEntryDesiredState, BlueprintLoader, YAMLTag
    from authentik.blueprints.v1.importer import Importer
    from authentik.events.models import Event
    from authentik.lib.config import CONFIG

    OWNER_LABEL = ("${blueprintLib.ownerLabelName}", "${blueprintLib.ownerLabelValue}")
    root = Path(CONFIG.get("blueprints_dir"))

    ${ownershipPython}

    ${relationsPython}

    ${directoryPython}

    def scalar(value):
        """Only plain values are compared. References, files, lists and FKs are not drift."""
        return isinstance(value, (str, bool, int)) and not isinstance(value, YAMLTag)

    findings = []
    paths = owned_paths()
    for rel in paths:
        blueprint = Importer.from_string((root / rel).read_text(encoding="utf-8"), {}).blueprint
        for entry in blueprint.iter_entries():
            model_name = entry.get_model(blueprint)
            if model_name == "authentik_blueprints.metaapplyblueprint":
                continue
            identifiers = entry.identifiers or {}
            if any(isinstance(value, YAMLTag) for value in identifiers.values()):
                continue
            model = apps.get_model(*model_name.split("."))
            instance = model.objects.filter(**identifiers).first()
            state = entry.get_state(blueprint)
            if instance is None:
                if state != BlueprintEntryDesiredState.ABSENT:
                    findings.append(f"MISSING {model_name} {identifiers}: declared but not in the database")
                continue
            if state == BlueprintEntryDesiredState.ABSENT:
                findings.append(f"STALE {model_name} {identifiers}: tombstoned but still present")
                continue
            # Only `present` declares a field the repository owns and the apply overwrites. A `created`
            # entry is a seed: its value was written once, when the object was created, and the interface
            # owns it from then on. A `must_created` entry cannot reach this line for an existing object.
            if state != BlueprintEntryDesiredState.PRESENT:
                continue
            for field, declared in (entry.attrs or {}).items():
                if not scalar(declared):
                    continue
                current = getattr(instance, field, None)
                if scalar(current) and current != declared:
                    findings.append(
                        f"RESET {model_name} {identifiers} field {field}: "
                        f"database {current!r}, declared {declared!r}"
                    )

    # The same derived relation inventory the apply enforces, reported instead of corrected.
    findings.extend(relation_diffs(paths))
    findings.extend(directory_observations()["failures"])

    def publish_metric(count):
        """Publish the finding count for the node-exporter textfile collector.

        A report nobody can query is a report nobody reads - which is how a person's e-mail address was
        reverted for weeks while the finding sat in a journal. This is the only thing the report writes, it
        corrects nothing, and a failure to write it must never change the report's exit code.
        """
        try:
            body = (
                "# HELP authentik_blueprint_drift_findings Differences between the declared blueprints and the database\n"
                "# TYPE authentik_blueprint_drift_findings gauge\n"
                f"authentik_blueprint_drift_findings {count}\n"
                "# HELP authentik_blueprint_drift_last_run_timestamp_seconds Unix time of the last drift report\n"
                "# TYPE authentik_blueprint_drift_last_run_timestamp_seconds gauge\n"
                f"authentik_blueprint_drift_last_run_timestamp_seconds {int(time.time())}\n"
            )
            target = Path("${metricsTextfileDir}") / "authentik-blueprint-drift.prom"
            temporary = target.with_name(target.name + ".tmp")
            temporary.write_text(body, encoding="utf-8")
            temporary.replace(target)
        except OSError as error:
            print(f"metric publish failed (ignored): {error}", file=sys.stderr)

    publish_metric(len(findings))

    print(f"drift report: {len(findings)} finding(s)")
    for finding in findings:
        print("DRIFT " + finding)

    recent = list(
        Event.objects.filter(
            action__in=["model_updated", "model_created", "model_deleted"],
        ).order_by("-created")[:50]
    )
    print(f"interface events: {len(recent)} recent")
    for event in recent:
        user = (event.user or {}).get("username", "<system>")
        print(f"EVENT {event.created.isoformat()} {event.action} user={user} {event.context}")
    sys.exit(0)
  '';

  directoryPython = ''
    import json

    ${builtins.readFile ../../../../contracts/directory/lib/preflight.py}

    def directory_observations():
        from authentik.core.models import Group, User, UserTypes

        def users(username):
            return [
                {"human": user.type in (UserTypes.INTERNAL, UserTypes.EXTERNAL), "active": user.is_active}
                for user in User.objects.filter(username=username)[:2]
            ]

        def groups(name):
            return list(Group.objects.filter(name=name).values_list("pk", flat=True)[:2])

        directory = json.loads(${builtins.toJSON (builtins.toJSON config.my.directory)})
        return directory_preflight(directory, users, groups)
  '';

  directoryReportScript = pythonScript "authentik-directory-report.py" ''
    import sys

    ${directoryPython}

    result = directory_observations()
    print(json.dumps(result, sort_keys=True))
    sys.exit(1 if any(result.values()) else 0)
  '';

  # The environment every authentik process shares. Defined once so the four units cannot drift apart;
  # `authentikBlueprintEnvironment` holds what a process needs while it applies or bootstraps.
  authentikEnvironmentFiles = [
    config.sops.secrets."services/authentik/core_env".path
    config.sops.templates."authentik_secrets.env".path
    config.sops.templates."authentik-smtp.env".path
  ];

  authentikDatabaseEnvironment = [
    "AUTHENTIK_REDIS__HOST=127.0.0.1"
    "AUTHENTIK_REDIS__PORT=6379"
    "AUTHENTIK_POSTGRESQL__HOST=/run/postgresql"
    "AUTHENTIK_POSTGRESQL__NAME=authentik"
    "AUTHENTIK_POSTGRESQL__USER=authentik"
  ];

  authentikBlueprintEnvironment = [
    "AUTHENTIK_BOOTSTRAP_EMAIL=${cfg.adminEmail}"
    "AUTHENTIK_RECOVERY_FROM_ADDRESS=${smtp.fromAddress}"
    "AUTHENTIK_BLUEPRINTS_DIR=${cfg.blueprintsDir}"
  ];

  authentikShellServiceConfig = {
    Type = "oneshot";
    User = "authentik";
    Group = "authentik";
    WorkingDirectory = "/var/lib/authentik";
    EnvironmentFile = authentikEnvironmentFiles;
    Environment = authentikDatabaseEnvironment;
    ExecStart = "${lib.getExe authentikPackage} shell";
  };

  # The ownership reader, defined once and interpolated into both scripts, so the apply and the drift
  # report can never disagree about which blueprints this repository owns.
  ownershipPython = ''
    def owned_paths():
        """The paths of the blueprints this repository owns, read from the deployed files themselves.

        The label is the ownership marker. Reading it from the directory rather than from
        `instance.metadata` closes a chicken-and-egg on a fresh database: metadata is only written once an
        instance is applied, so selecting on it would apply nothing exactly while the world is being built.
        The files are the declaration the deploy just shipped, so they are the authority on who we are.
        """
        owned = []
        for path in sorted(root.rglob("*.yaml")):
            if any(part.startswith(".") for part in path.parts):
                continue
            with open(path, encoding="utf-8") as handle:
                try:
                    raw = load(handle.read(), BlueprintLoader)
                except YAMLError as exc:
                    print(f"FAILED parse {path}: {exc}")
                    sys.exit(1)
            metadata = (raw or {}).get("metadata") or {}
            if (metadata.get("labels") or {}).get(OWNER_LABEL[0]) == OWNER_LABEL[1]:
                owned.append(str(path.relative_to(root)))
        return owned
  '';

  # Relation ownership: the repository owns the *set* of relations on every object its blueprints
  # declare or reference, and the blueprints are the single source for that set. This derives the
  # expected counts from the same entries that generate the YAML - no hand-written model or slug list -
  # and returns what differs from the database. The apply fails on a non-empty result; the drift report
  # prints it. Only objects our entries touch are asserted, because upstream owns its own bindings.
  relationsPython = ''
    def relation_diffs(paths):
        """Declared-vs-actual relation differences for the owned blueprints; empty means they match."""
        from django.apps import apps

        from authentik.blueprints.v1.common import BlueprintEntryDesiredState, Find, KeyOf
        from authentik.blueprints.v1.importer import Importer
        from authentik.flows.models import Flow, FlowStageBinding
        from authentik.policies.models import PolicyBinding, PolicyBindingModel

        flow_model = "authentik_flows.flow"
        binding_model = "authentik_policies.policybinding"
        stage_binding_model = "authentik_flows.flowstagebinding"

        def tags(value):
            if isinstance(value, (Find, KeyOf)):
                yield value
            elif isinstance(value, dict):
                for inner in value.values():
                    yield from tags(inner)
            elif isinstance(value, list):
                for inner in value:
                    yield from tags(inner)

        def key_of(tag, index):
            if isinstance(tag, KeyOf):
                return index.get(tag.id_from)
            if isinstance(tag, Find) and len(tag.conditions) == 1:
                field, value = tag.conditions[0]
                return (tag.model_name, field, value)
            return None

        def resolve(key):
            if key is None:
                return None
            model, field, value = key
            return apps.get_model(*model.split(".")).objects.filter(**{field: value}).first()

        def label(key):
            return f"{key[0]} {key[1]}={key[2]}"

        diffs = []

        for path in paths:
            blueprint = Importer.from_string((root / path).read_text(encoding="utf-8"), {}).blueprint
            index = {}
            for entry in blueprint.iter_entries():
                identifiers = entry.identifiers or {}
                if entry.id and len(identifiers) == 1:
                    field, value = next(iter(identifiers.items()))
                    index[entry.id] = (entry.get_model(blueprint), field, value)

            # A target is keyed by the foreign key the database actually holds: `pbm_uuid` for a policy
            # binding, `flow_uuid` for a stage binding. A Flow carries both, and a reference through the
            # base model and one through the flow resolve to different pks, so comparing model names or
            # object pks would silently count the wrong thing.
            policy_targets = {}
            stage_targets = {}
            declared_policy = {}
            declared_stage = {}
            for entry in blueprint.iter_entries():
                model = entry.get_model(blueprint)
                identifiers = entry.identifiers or {}
                # A tombstone declares that an object must not exist; it neither declares a relation nor
                # contributes a target to assert on.
                if entry.get_state(blueprint) == BlueprintEntryDesiredState.ABSENT:
                    continue
                # An object we declare: we own its relation sets.
                if len(identifiers) == 1 and not any(isinstance(v, (Find, KeyOf)) for v in identifiers.values()):
                    field, value = next(iter(identifiers.items()))
                    key = (model, field, value)
                    obj = resolve(key)
                    if isinstance(obj, PolicyBindingModel):
                        policy_targets.setdefault(obj.pbm_uuid, label(key))
                    if model == flow_model and obj is not None:
                        stage_targets.setdefault(obj.flow_uuid, label(key))
                # An object we merely reference: we own its policy bindings, not its upstream stage shape.
                for container in (entry.identifiers or {}), (entry.attrs or {}):
                    for value in container.values():
                        for tag in tags(value):
                            key = key_of(tag, index)
                            obj = resolve(key)
                            if isinstance(obj, PolicyBindingModel):
                                policy_targets.setdefault(obj.pbm_uuid, label(key))
                if model == binding_model:
                    obj = resolve(key_of(identifiers.get("target"), index))
                    if isinstance(obj, PolicyBindingModel):
                        declared_policy[obj.pbm_uuid] = declared_policy.get(obj.pbm_uuid, 0) + 1
                elif model == stage_binding_model:
                    obj = resolve(key_of(identifiers.get("target"), index))
                    if isinstance(obj, Flow):
                        declared_stage[obj.flow_uuid] = declared_stage.get(obj.flow_uuid, 0) + 1

            for target, description in sorted(policy_targets.items(), key=lambda item: item[1]):
                expected = declared_policy.get(target, 0)
                found = PolicyBinding.objects.filter(target_id=target).count()
                if found != expected:
                    diffs.append(
                        f"policy bindings on {description}: {found} in the database, {expected} declared"
                    )
            for target, description in sorted(stage_targets.items(), key=lambda item: item[1]):
                expected = declared_stage.get(target, 0)
                found = FlowStageBinding.objects.filter(target_id=target).count()
                if found != expected:
                    diffs.append(
                        f"stage bindings on {description}: {found} in the database, {expected} declared"
                    )
        return diffs
  '';

  # The directory's structure comes from the fleet-wide contract, never from a literal here.

  # One rule for the name of every consumer's service account, taken from the directory contract so
  # that a consumer on another host composes exactly the same DN without reading anything of ours.
  authentikPackage = pkgs.authentik;

  # Single listener for the API *and* the embedded proxy outpost (authentik serves
  # both on the same HTTP listener). Kept here so every projection stays in sync.
  # Only the trusted ingress networks may inject authentication headers.
  trustedProxyCidrs = lib.concatStringsSep "," (
    [
      "127.0.0.0/8"
      "100.64.0.0/10"
    ]
    ++ lib.optional (config.my.topology.subnets ? mesh) config.my.topology.subnets.mesh.cidr
  );

  # Cluster-wide endpoint discovery across all hosts for forward-auth proxy services
  # Apply path: blueprint changes ship inside the system closure. `nod switch
  # cld-edge-01` installs the new blueprints.dir; the service
  # restartTriggers pick it up and the worker discovers and applies the blueprints
  # natively. There is intentionally no separate API push target.
in
{
  options.my.features.services.authentik.server = {
    enable = lib.mkEnableOption "Authentik Identity Provider (Server)";
    adminEmail = lib.mkOption {
      type = lib.types.str;
      default = "philipp@vyrx.de";
      description = "Email address applied to the bootstrapped `akadmin` account.";
    };
    superuserGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Present directory groups whose members receive Authentik superuser privileges; this mapping does not grant Linux or fleet SSH access.";
    };
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 9055;
      description = "HTTP listen port of the core and its embedded outpost; read by outposts fleet-wide instead of a literal.";
    };
    httpConsumerHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = httpConsumerHosts;
      description = "Inventory hosts consuming the core HTTP listener through generated forward-auth or native outposts.";
    };
    embeddedOutpostAddress = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default =
        let
          systems = fleetConfigs.systems config;
          coreLib = import ../lib/core.nix { inherit fleetConfigs; };
          serverHost = coreLib.hostName systems;
        in
        if serverHost == config.networking.hostName then
          "127.0.0.1:${toString cfg.listenPort}"
        else
          "${
            serviceAddressLib.serviceAddress {
              topology = config.my.topology;
              consumer = config.my.topology.hosts.${config.networking.hostName} or null;
              peer = config.my.topology.hosts.${serverHost};
            }
          }:${toString cfg.listenPort}";
      description = "Address of the central embedded outpost as reachable from this host.";
    };
    blueprintsDir = lib.mkOption {
      type = lib.types.package;
      default = blueprints.dir;
      readOnly = true;
      description = "Compiled directory of static and dynamically compiled Authentik blueprints";
    };
    nodDesired = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      default = blueprints.nodDesired;
      description = "The directory and proxy stack as a nod declaration value (schema 2).";
    };
    nodDesiredStateFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${blueprints.nodDesiredState}";
      description = "The directory's group declaration in nod's provider format.";
    };
    nodDesiredStatePackage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = blueprints.nodDesiredState;
      description = "The group declaration as a buildable package, so a consumer can put it in its closure.";
    };
    nodOidcSecrets = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      default = lib.mapAttrs' (
        name: ep: lib.nameValuePair (blueprints.oidcSecretEnv name ep) ep.oidc.secretPath
      ) (lib.filterAttrs (_: ep: ep.oidc.secretPath != null) blueprints.oidcEndpoints);
      description = ''
        Environment variable → SOPS path for every OIDC client secret. The
        reconciler names the variable in the provider declaration, so a host that
        owns the providers must be able to render the secret as well. It is the
        same value the blueprint worker reads; a fresh install therefore needs no
        second writer for the credential.
      '';
    };
    oidcSigningKeySecrets = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      default = blueprints.oidcSigningKeySecrets;
      description = ''
        SOPS names of the OIDC signing keypair's certificate and private key.
        The declaration names the files they are rendered to, so every host that
        creates or holds the keypair declares the same two names (ADR-044).
      '';
    };
    provider = lib.mkOption {
      type = lib.types.nullOr lib.types.attrs;
      default = null;
      description = ''
        The projected fleet integration declaration for the directory provider
        (`flake.nod.integrations.authentik`). When set, this host reconciles the
        directory after the credential and before the remaining blueprints, and
        a timer keeps it converged; the coordinator skips it via `runsOn`.
      '';
    };
    nodPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "The nod binary that runs the directory provider on this host.";
    };
  };

  config = lib.mkIf cfg.enable {
    my.features.system.smtp.enable = true;
    sops.templates."authentik-smtp.env" = {
      owner = "authentik";
      restartUnits = [
        "authentik-server.service"
        "authentik-worker.service"
      ];
      content = ''
        AUTHENTIK_EMAIL__HOST=${smtp.host}
        AUTHENTIK_EMAIL__PORT=${toString smtp.port}
        AUTHENTIK_EMAIL__USE_TLS=${if smtp.tls == "starttls" then "true" else "false"}
        AUTHENTIK_EMAIL__USE_SSL=${if smtp.tls == "implicit" then "true" else "false"}
        AUTHENTIK_EMAIL__FROM=${smtp.fromAddress}
        AUTHENTIK_EMAIL__USERNAME=${config.sops.placeholder.${smtp.usernameSecret}}
        AUTHENTIK_EMAIL__PASSWORD=${config.sops.placeholder.${smtp.passwordSecret}}
      '';
    };
    # The directory's structure is not projected from here: the provider and its consumers usually run
    # on different hosts, so anything a consumer needs must live in the directory contract itself.

    # 1. User & Group
    users.users.authentik = {
      isSystemUser = true;
      group = "authentik";
      home = "/var/lib/authentik";
      createHome = true;
    };
    users.groups.authentik = { };

    # The service WorkingDirectory/home must survive a database wipe: createHome is
    # only honoured on user creation, so ensure it declaratively on every activation.
    systemd.tmpfiles.rules = [
      "d /var/lib/authentik 0700 authentik authentik -"
      # The drift report publishes its finding count here for the node-exporter textfile collector. The
      # directory is world-readable and world-traversable on purpose: the collector runs as its own user
      # and has to reach the file, while authentik's own home stays 0700.
      "d ${metricsTextfileDir} 0755 authentik authentik -"
    ];

    # 2. Authentik Server Service
    systemd.services.authentik-server = {
      description = "Authentik Server";
      wantedBy = [ "multi-user.target" ];
      after = [
        "postgresql.service"
        "redis.service"
      ];

      serviceConfig = {
        ExecStart = "${lib.getExe authentikPackage} server";
        User = "authentik";
        Group = "authentik";
        WorkingDirectory = "/var/lib/authentik";
        # Environment
        EnvironmentFile = authentikEnvironmentFiles;
        Environment =
          authentikDatabaseEnvironment
          ++ [
            # The embedded proxy outpost and the API share this listener.
            "AUTHENTIK_LISTEN__HTTP=0.0.0.0:${toString cfg.listenPort}"
            "AUTHENTIK_LISTEN__METRICS=0.0.0.0:9300"
            "AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS=${trustedProxyCidrs}"
            "AUTHENTIK_DISABLE_STARTUP_ANALYTICS=true"
            "AUTHENTIK_AVATARS=gravatar"
            "AUTHENTIK_EVENTS__CONTEXT_PROCESSORS__GEOIP=/var/lib/GeoIP/GeoLite2-City.mmdb"
          ]
          # Populate the bootstrap admin on first start. The plaintext break-glass password lives in the
          # core_env secret as `AUTHENTIK_BOOTSTRAP_PASSWORD`; it is only consumed while `akadmin` does
          # not exist yet, so it never resets a password that has already been changed.
          ++ authentikBlueprintEnvironment;
        Restart = "always";
      };
      restartTriggers = [
        cfg.blueprintsDir
        config.sops.templates."authentik-smtp.env".file
      ];
    };

    # 3. Authentik Worker Service
    systemd.services.authentik-worker = {
      description = "Authentik Worker";
      wantedBy = [ "multi-user.target" ];
      after = [
        "postgresql.service"
        "redis.service"
      ];

      serviceConfig = {
        ExecStart = "${lib.getExe authentikPackage} worker";
        User = "authentik";
        Group = "authentik";
        WorkingDirectory = "/var/lib/authentik";
        EnvironmentFile = authentikEnvironmentFiles;
        Environment =
          authentikDatabaseEnvironment
          ++ [
            # The worker exposes its own metrics listener; keep it off the server's
            # scrape port (9300), otherwise the second bind fails and the worker
            # supervisor tears the task runner down on startup.
            "AUTHENTIK_LISTEN__METRICS=127.0.0.1:9301"
            # Serialize blueprint application. On a fresh install authentik applies all
            # blueprints concurrently; the upstream default flow blueprints then
            # deadlock on authentik_flows_stage (PostgreSQL), and our application
            # blueprints additionally apply those same flow blueprints via
            # metaapplyblueprint. One thread removes the lock-order inversion
            # deterministically. The documented "<2 not recommended" caveat targets
            # throughput on scaled-out replicas; this instance is single-replica.
            "AUTHENTIK_WORKER__THREADS=1"
          ]
          ++ authentikBlueprintEnvironment;
        Restart = "always";
      };
      restartTriggers = [
        cfg.blueprintsDir
        config.sops.templates."authentik-smtp.env".file
      ];
    };

    # Blueprint application, tied to the deployment.
    #
    # The documented trigger for file-based blueprints is a modification event in the blueprint directory;
    # under Nix that directory is an immutable store path a deploy replaces wholesale, so no file inside it
    # is ever modified and the watcher cannot fire. Measured: after a deploy that changed the blueprints, the
    # worker started, applied nothing, and the objects appeared only at the next hourly discovery - which is
    # why a blueprint could read `successful` for a whole hour while the object it declared did not exist.
    #
    # This unit uses the mechanism this repository already relies on for "act when the deployment changed":
    # restartTriggers content-hashes the blueprints directory into the unit, so systemd starts it exactly
    # when a deploy produced different blueprints - and on boot, where authentik applies nothing by itself.
    # It queues the task the API's apply endpoint queues and waits for every instance to settle.
    # The credential must exist before the provider can authenticate, and the
    # provider must create the directory before the blueprints that reference it
    # apply. Three units make that order explicit on a fresh database.
    sops.templates."authentik-nod-provider.env" = {
      # The token alone sufficed while every OAuth2 provider already existed: the
      # reconciler only observed them. Creating one (AIOStreams, 2026-12-12) needs
      # its client secret in this process's environment - the declaration names it
      # by variable (client_secret_env), so the variable must be rendered here too,
      # from the same map the blueprint worker reads (nodOidcSecrets).
      content = ''
        AUTHENTIK_TOKEN=${config.sops.placeholder."services/authentik/nod_provider_token"}
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            envName: secretPath: "${envName}=${config.sops.placeholder.${secretPath}}"
          ) cfg.nodOidcSecrets
        )}
      '';
      restartUnits = [ "authentik-provider-directory.service" ];
    };

    systemd.services.authentik-blueprints-bootstrap = {
      description = "Apply the provider credential blueprint";
      wantedBy = [ "multi-user.target" ];
      after = [ "authentik-worker.service" ];
      requires = [ "authentik-worker.service" ];
      restartTriggers = [ cfg.blueprintsDir ];
      serviceConfig = authentikShellServiceConfig // {
        TimeoutStartSec = toString (blueprintsApplyTimeoutSeconds + 60);
        Environment =
          authentikDatabaseEnvironment
          ++ authentikBlueprintEnvironment
          ++ [ "AUTHENTIK_BLUEPRINT_PHASE=bootstrap" ];
        StandardInput = "file:${blueprintsApplyScript}";
      };
    };

    systemd.services.authentik-provider-directory = lib.mkIf (cfg.provider != null) {
      description = "Reconcile the Authentik directory before the blueprints";
      wantedBy = [ "multi-user.target" ];
      after = [
        "authentik-blueprints-bootstrap.service"
        # With the system policy present, the CLI records its signed audit entry
        # through the local nod control socket.
        "nod-daemon.service"
      ];
      wants = [ "nod-daemon.service" ];
      requires = [ "authentik-blueprints-bootstrap.service" ];
      before = [ "authentik-blueprints-apply.service" ];
      restartTriggers = [
        providerConfig
        cfg.nodPackage
      ];
      path = [ pkgs.nix ];
      preStart = lib.optionalString config.nod.daemon.enable "${waitForNodDaemon}";
      serviceConfig = {
        Type = "oneshot";
        WorkingDirectory = "/var/lib/authentik";
        EnvironmentFile = config.sops.templates."authentik-nod-provider.env".path;
        # Persistent shared lock/state beside the node runtime. The edge unit is
        # the single writer; runsOn keeps the coordinator off this declaration.
        ExecStart = "${cfg.nodPackage}/bin/nod integration apply authentik --config ${providerConfig} --state-dir /var/lib/nod";
      };
    };

    # Periodic drift convergence through the same unit, lock and state. The
    # oneshot is intentionally not RemainAfterExit so the timer can start it
    # again after each run.
    systemd.timers.authentik-provider-directory = lib.mkIf (cfg.provider != null) {
      description = "Periodically converge the Authentik directory declaration";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        Unit = "authentik-provider-directory.service";
        OnBootSec = "300s";
        OnUnitInactiveSec = "300s";
        Persistent = true;
      };
    };

    systemd.services.authentik-blueprints-apply = {
      description = "Apply the generated authentik blueprints";
      wantedBy = [ "multi-user.target" ];
      after = [
        "authentik-worker.service"
      ]
      ++ lib.optional (cfg.provider != null) "authentik-provider-directory.service";
      requires = [
        "authentik-worker.service"
      ]
      ++ lib.optional (cfg.provider != null) "authentik-provider-directory.service";

      restartTriggers = [ cfg.blueprintsDir ];

      serviceConfig = authentikShellServiceConfig // {
        TimeoutStartSec = toString (blueprintsApplyTimeoutSeconds + 60);
        Environment = authentikDatabaseEnvironment ++ authentikBlueprintEnvironment;
        StandardInput = "file:${blueprintsApplyScript}";
      };
    };

    # On-demand, read-only directory diagnosis. It neither starts nor requires the apply unit.
    systemd.services.authentik-directory-report = {
      description = "Diagnose declared directory references, creation and suspension without applying";
      after = [ "authentik-worker.service" ];
      unitConfig.Requisite = "authentik-worker.service";
      serviceConfig = authentikShellServiceConfig // {
        StandardInput = "file:${directoryReportScript}";
      };
    };

    # Drift report, report only. It runs when a deploy changes the blueprints (so the report lands next to
    # the apply) and daily (so a change made in the interface is reported even when nobody deploys). It
    # always exits 0: a report that fails would be an alarm, and the intent is to name the drift without
    # changing anything.
    systemd.services.authentik-drift-report = {
      description = "Report drift between the declared blueprints and the database";
      wantedBy = [ "multi-user.target" ];
      # Run after the apply, not beside it: a report that reads the database while the apply is still
      # settling reported the SOPS tokens as missing on 2026-09-20 (a transient false positive).
      after = [
        "authentik-worker.service"
        "authentik-blueprints-apply.service"
      ];
      requires = [
        "authentik-worker.service"
        "authentik-blueprints-apply.service"
      ];
      restartTriggers = [ cfg.blueprintsDir ];
      serviceConfig = authentikShellServiceConfig // {
        Environment = authentikDatabaseEnvironment ++ [ "AUTHENTIK_BLUEPRINTS_DIR=${cfg.blueprintsDir}" ];
        StandardInput = "file:${driftReportScript}";
      };
    };

    systemd.timers.authentik-drift-report = {
      description = "Daily drift report for the declared blueprints";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
      };
    };

    # The deploy is not finished when the apply unit was started, only when it succeeded. `nod` runs
    # custom probes after activation; this one observes the asynchronous apply unit and asserts its
    # result, so a red apply fails the deploy instead of only the journal.
    nod.healthChecks = {
      timeoutSecs = blueprintsApplyTimeoutSeconds + 120;
      customProbes = [
        {
          name = "authentik-blueprints-applied";
          timeoutSecs = blueprintsApplyTimeoutSeconds + 60;
          command = ''
            while [ "$(systemctl show -p ActiveState --value authentik-blueprints-apply.service)" = "activating" ]; do
              sleep 3
            done
            test "$(systemctl show -p Result --value authentik-blueprints-apply.service)" = success
          '';
        }
      ];
    };

    # 4. Inversion of Control: Declare PostgreSQL requirement
    my.contracts.consumes.authentik.postgresql.main = {
      database = "authentik";
      user = "authentik";
      ensureDBOwnership = true;
    };

    # 5. Reverse Proxy & Monitoring via Service Contract
    my.contracts.provides.authentik = {
      publications."web" = {
        scope = "public";
        endpoint = "web";
        auth = "none";
        subdomain = "auth";
        publicExempt = "identity provider - it cannot sit behind its own forward-auth";

      };
      telemetry.probes."http-http".endpoint = "http";
      telemetry.probes."http-http".kind = "http";
      telemetry.scrapes."metrics-metrics".endpoint = "metrics";
      telemetry.scrapes."metrics-metrics".jobName = "authentik";
      telemetry.probes."web-http".endpoint = "web";
      telemetry.probes."web-http".kind = "http";
      # Auxiliary HTTP/HTTPS faces are not remote integration endpoints. The configurable `web`
      # listener below carries the published core, embedded forward-auth and native outpost API traffic.
      endpoints.http = {
        port = 9000;
        protocol = "tcp";
        directAccess = {
          enable = true;
          interface = "local";
          protocol = "tcp";
        };
      };
      endpoints.https = {
        port = 9443;
        protocol = "tcp";
        directAccess = {
          enable = true;
          interface = "local";
          protocol = "tcp";
        };
        # authentik's own TLS face uses its internal certificate: a plain-HTTP probe could not verify it,
        # and nothing proxies it. The HTTP face below is what is actually asked.
        applicationProtocol = "https";
      };
      endpoints.metrics = {
        port = 9300;
        protocol = "tcp";
        directAccess = {
          enable = true;
          interface = "local";
          protocol = "tcp";
        };
        # Scraped as metrics (see the endpoint below); it is not a health page, so no HTTP probe.

      };
      endpoints.web = {
        port = cfg.listenPort;
        protocol = "tcp";
        directAccess = lib.optionalAttrs (httpConsumerHosts != [ ]) {
          enable = true;
          interface = "wireguard";
          fromHosts = httpConsumerHosts;
        };
      };
    };

    # 6. Secrets (Dynamic OIDC Secret Registration - Open-Closed Principle)
    sops.secrets = lib.mkMerge [
      {
        "services/authentik/core_env" = {
          owner = "authentik";
        };
        # The provider's own token: the worker reads it through !File when it
        # applies the access blueprint, so it must be readable as `authentik`.
        "services/authentik/nod_provider_token" = {
          sopsFile = ../../../../secrets/nod-provider.yaml;
          key = "token";
          owner = "authentik";
        };
        # The OIDC signing keypair: the same material the reconciler sends when
        # it creates the keypair. Declared here as well because this module
        # names its path in the declaration; the identity server holds the
        # private key in its own database in any case (ADR-044).
        ${blueprints.oidcSigningKeySecrets.certificate} = {
          sopsFile = ../../../../secrets/authentik-signing.yaml;
          key = "certificate";
          mode = "0400";
        };
        ${blueprints.oidcSigningKeySecrets.key} = {
          sopsFile = ../../../../secrets/authentik-signing.yaml;
          key = "key";
          mode = "0400";
        };
      }
      # Per-outpost LDAP tokens are declared on the server as well so the worker can
      # read them through !File when applying the outpost blueprint.
      (lib.listToAttrs (
        map (o: {
          name = o.tokenSecretName;
          value = {
            owner = "authentik";
          };
        }) blueprints.ldapOutposts
      ))
      (lib.listToAttrs (
        map (ep: {
          name = ep.oidc.secretPath;
          value = { };
        }) (lib.filter (ep: ep.oidc.secretPath != null) (builtins.attrValues blueprints.oidcEndpoints))
      ))
      # The consumers' app passwords are read by the worker at apply time (the token's `key` comes
      # from that file), so they are declared here as well - the same inversion as the outpost tokens.
      (lib.listToAttrs (
        map (name: {
          name = blueprints.ldapConsumerSecretPath name blueprints.ldapEndpoints.${name};
          value = {
            owner = "authentik";
          };
        }) blueprints.sortedLdapEndpointNames
      ))
    ];

    sops.templates."authentik_secrets.env" = {
      owner = "authentik";
      content = lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          name: ep: "${blueprints.oidcSecretEnv name ep}=${config.sops.placeholder.${ep.oidc.secretPath}}"
        ) (lib.filterAttrs (_: ep: ep.oidc.secretPath != null) blueprints.oidcEndpoints)
      );
    };
  };
}
