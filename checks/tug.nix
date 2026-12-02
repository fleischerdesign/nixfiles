# Catch Tug being embedded in the OpenChamber core again, a broken portable extension, or an
# installer regression. Tug is a runtime extension: the app's built-in registry must stay clean.
{
  pkgs,
  inputs,
  ...
}:
let
  system = pkgs.stdenv.hostPlatform.system;
  extension = inputs.tug.packages.${system}.extension;
  app = "${inputs.openchamber.packages.${system}.openchamber.passthru.core}/lib/openchamber";
  installer = ../features/dev/openchamber/tug_install.py;
  installerTest = ../features/dev/openchamber/tug_install_test.py;
in
pkgs.runCommand "tug-check"
  {
    nativeBuildInputs = [
      pkgs.nodejs_22
      pkgs.python3
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"

    builtins="$TMPDIR/builtins"
    mkdir -p "$builtins"
    registry="${app}/packages/web/build/server/built-in-extensions/registry.json"
    if [ ! -f "$registry" ]; then
      echo "OpenChamber built-in registry is missing: $registry" >&2
      exit 1
    fi
    cp "$registry" "$builtins/registry.json"
    python3 - "$builtins/registry.json" <<'PY'
    import json
    import sys

    registry = json.load(open(sys.argv[1], encoding='utf-8'))
    entries = registry.get('extensions', [])
    if any(entry.get('id') == 'openchamber-builtin-tug' or entry.get('directory') == 'tug' for entry in entries):
        raise SystemExit(
            'Tug must be a runtime extension; it must not be copied into the OpenChamber core'
        )
    PY

    cp -r ${extension} "$TMPDIR/extension"
    chmod -R u+w "$TMPDIR/extension"
    EXT="$TMPDIR/extension" PLUGIN="$TMPDIR/extension/plugin/dist/plugin/index.js" APP="${app}" \
      node --input-type=module - <<'JS'
    import fs from 'node:fs';

    const manifest = JSON.parse(fs.readFileSync(process.env.EXT + '/package.json', 'utf8'));
    if (manifest.openchamber?.id !== 'tug') {
      throw new Error(`portable extension id is ''${manifest.openchamber?.id}, expected tug`);
    }
    const { parseManifestJson } = await import(process.env.APP + '/packages/sdk/dist/schemas.js');
    const parsed = parseManifestJson(JSON.stringify(manifest));
    if (!parsed.ok) throw new Error(parsed.message);
    const panel = parsed.manifest.contributes.panel;
    if (panel.id !== 'tug') {
      throw new Error(`parsed panel id is ''${panel.id}, expected tug`);
    }
    if (parsed.manifest.contributes.opencodePlugin !== 'plugin') {
      throw new Error('portable extension does not contribute the OpenCode plugin');
    }
    if (!parsed.manifest.contributes.service) {
      throw new Error('portable extension does not contribute the local service');
    }

    const { default: plugin } = await import(process.env.PLUGIN);
    const tools = [];
    const cleanup = await plugin.setup({
      location: { directory: process.env.HOME },
      tool: { transform: async (edit) => edit({ add: (tool) => tools.push(tool) }) },
      session: {
        get: async () => ({ location: { directory: process.env.HOME } }),
        synthetic: async () => ({}),
      },
    });
    const names = tools.map((tool) => tool.name).sort();
    const expected = [
      'tug_download',
      'tug_exec',
      'tug_fetch',
      'tug_gc',
      'tug_hosts',
      'tug_init',
      'tug_job_cancel',
      'tug_job_status',
      'tug_jobs',
      'tug_recover',
      'tug_run',
      'tug_status',
      'tug_sync',
      'tug_upload',
    ];
    if (JSON.stringify(names) !== JSON.stringify(expected)) {
      throw new Error('Tug plugin tools mismatch: ' + names.join(', '));
    }
    await cleanup();
    JS

    python3 ${installerTest} ${installer}

    echo "Tug runtime extension and installer passed; the OpenChamber core stays free of Tug" > "$out"
  ''
