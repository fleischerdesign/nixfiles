"""A switch preserves interactive state and keeps declared OpenChamber state consistent."""
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


settings = load("settings", sys.argv.pop(1))
credentials = load("credentials", sys.argv.pop(1))
hosts = load("hosts", sys.argv.pop(1))


class State(unittest.TestCase):
    def test_switch_preserves_runtime_state_and_retires_legacy_hosts(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            secret = Path(directory) / "password"
            secret.write_text("known-password\n")
            initial = {
                "theme": "custom",
                "desktopDefaultHostId": "nixfiles-server:old",
                "fallbackModel": "custom/model",
                "accountSwitchProviders": ["other"],
                "desktopSshInstances": [
                    {"id": "manual", "sshCommand": "ssh mine"},
                    {"id": "nixfiles:old"},
                    {"id": "nixfiles:peer", "auth": {"sshPassword": "fixture"}},
                ],
                "desktopHosts": [
                    {"id": "manual", "url": "http://mine"},
                    {"id": "nixfiles-server:old", "url": "http://old:7338", "clientToken": "old"},
                    {"id": "nixfiles-server:peer", "url": "http://peer:7338"},
                ],
                "nixfilesPendingRevocations": [{"id": "nixfiles-server:old"}],
            }
            path.write_text(json.dumps(initial))
            desired = {
                "desktopSshInstances": [],
                "desktopLocalPort": 7337,
                "desktopLanAccessEnabled": True,
                "desktopDefaultHostId": "nixfiles-server:hom-srv-01",
                "desktopUiPasswordPath": str(secret),
            }
            settings.reconcile(path, desired)
            first = json.loads(path.read_text())
            inode = path.stat().st_ino
            settings.reconcile(path, desired)
            self.assertEqual(path.stat().st_ino, inode)
            self.assertEqual(first, json.loads(path.read_text()))
            self.assertEqual(first["theme"], "custom")
            self.assertEqual(first["desktopDefaultHostId"], "nixfiles-server:hom-srv-01")
            self.assertEqual(first["fallbackModel"], "custom/model")
            self.assertEqual(first["accountSwitchProviders"], ["other"])
            self.assertEqual(first["desktopSshInstances"], [initial["desktopSshInstances"][0]])
            self.assertEqual(first["desktopHosts"], [initial["desktopHosts"][0]])
            self.assertNotIn("nixfilesPendingRevocations", first)
            self.assertEqual(first["desktopUiPassword"], "known-password")
            self.assertEqual(first["desktopLocalPort"], 7337)
            self.assertTrue(first["desktopLanAccessEnabled"])
            self.assertNotIn("desktopUiPasswordPath", first)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_generated_password_is_stable(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            desired = {
                "desktopSshInstances": [],
                "desktopHosts": [],
                "desktopLocalPort": 7337,
                "desktopLanAccessEnabled": True,
                "desktopDefaultHostId": "local",
            }
            settings.reconcile(path, desired)
            current = json.loads(path.read_text())
            self.assertNotIn("desktopHosts", current)
            password = current["desktopUiPassword"]
            self.assertTrue(password)
            settings.reconcile(path, desired)
            self.assertEqual(json.loads(path.read_text())["desktopUiPassword"], password)

    def test_instance_machine_settings_are_owned_and_null_clears(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text(json.dumps({
                "theme": "custom",
                "nodeAgentSlots": 2,
                "autoIncludesLocal": False,
                "nodeProjectsRoot": "/old",
                "machinePreviewDomain": "https://preview.old.example",
            }))
            desired = {
                "nodeAgentSlots": 4,
                "autoIncludesLocal": True,
                "nodeProjectsRoot": "/home/philipp/dev",
                "machinePreviewDomain": None,
            }
            settings.reconcile(path, desired)
            current = json.loads(path.read_text())
            self.assertEqual(current["theme"], "custom")
            self.assertEqual(current["nodeAgentSlots"], 4)
            self.assertTrue(current["autoIncludesLocal"])
            self.assertEqual(current["nodeProjectsRoot"], "/home/philipp/dev")
            self.assertNotIn("machinePreviewDomain", current)

    def test_invalid_state_is_not_replaced(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.json"
            path.write_text("{broken")
            with self.assertRaises(ValueError):
                settings.reconcile(path, {})
            self.assertEqual(path.read_text(), "{broken")

    def test_credential_rotation_preserves_healthy_selection_and_manual_accounts(self):
        stored = {
            "manual": {"id": "manual", "integrationID": "opencode", "label": "mine", "value": {"type": "key", "key": "manual"}, "active": True},
            "cred_nixfiles_go_one": {"id": "cred_nixfiles_go_one", "label": "one", "value": {"type": "key", "key": "old"}, "active": False},
            "cred_nixfiles_go_retired": {"id": "cred_nixfiles_go_retired", "active": False},
        }
        calls = []
        reject = False

        def run(arguments, payload=None):
            calls.append(arguments)
            if arguments[0] == 'list':
                rows = sorted(stored.values(), key=lambda item: not item['active'])
                return json.dumps([{'id': 'opencode', 'connections': [
                    {'id': item['id'], 'label': item.get('label', ''), 'type': 'credential'}
                    for item in rows]}])
            if arguments[0] == 'import':
                if reject:
                    raise RuntimeError('Import failed')
                for item in json.loads(payload):
                    stored[item['id']] = item
            if arguments[0] == 'logout':
                del stored[arguments[2]]
            if arguments[0] == 'switch':
                for item in stored.values():
                    item['active'] = item['id'] == arguments[2]
            return ''

        with tempfile.TemporaryDirectory() as directory:
            key = Path(directory)/'key'
            key.write_text('rotated\n')
            plan = [{'name': 'one', 'path': str(key)}]
            credentials.reconcile(plan, run)
            replacement = next(item for name, item in stored.items() if name.startswith('cred_nixfiles_go_one_'))
            self.assertEqual(replacement['value']['key'], 'rotated')
            self.assertTrue(stored['manual']['active'])
            self.assertNotIn('cred_nixfiles_go_retired', stored)
            self.assertLess(next(i for i,c in enumerate(calls) if c[0]=='import'),
                            next(i for i,c in enumerate(calls) if c[0]=='logout'))
            calls.clear()
            credentials.reconcile(plan, run)
            self.assertEqual(calls, [['list', '--format', 'json']])
            for item in stored.values():
                item['active'] = item['id'] == replacement['id']
            key.write_text('second')
            credentials.reconcile(plan, run)
            selected = next(item for item in stored.values() if item['active'])
            self.assertEqual(selected['value']['key'], 'second')
            before = json.loads(json.dumps(stored))
            key.write_text('third')
            reject = True
            with self.assertRaises(RuntimeError):
                credentials.reconcile(plan, run)
            self.assertEqual(stored, before)

    def test_device_that_lists_only_the_go_integration_reconciles_there(self):
        stored = {
            "manual": {"id": "manual", "label": "mine", "value": {"type": "key", "key": "manual"}, "active": False},
            "cred_nixfiles_go_one_old": {"id": "cred_nixfiles_go_one_old", "label": "one",
                                         "value": {"type": "key", "key": "old"}, "active": True},
        }
        calls = []

        def run(arguments, payload=None):
            calls.append(arguments)
            if arguments[0] == 'list':
                rows = sorted(stored.values(), key=lambda item: not item['active'])
                return json.dumps([{'id': 'opencode-go', 'connections': [
                    {'id': item['id'], 'label': item.get('label', ''), 'type': 'credential'}
                    for item in rows]}])
            if arguments[0] == 'import':
                for item in json.loads(payload):
                    stored[item['id']] = item
            if arguments[0] == 'switch':
                for item in stored.values():
                    item['active'] = item['id'] == arguments[2]
            if arguments[0] == 'logout':
                del stored[arguments[2]]
            return ''

        with tempfile.TemporaryDirectory() as directory:
            key = Path(directory) / 'key'
            key.write_text('rotated\n')
            credentials.reconcile([{'name': 'one', 'path': str(key)}], run)
            replacement = next(item for item in stored.values()
                               if item['id'].startswith('cred_nixfiles_go_one_')
                               and item['id'] != 'cred_nixfiles_go_one_old')
            self.assertTrue(replacement['active'])
            self.assertNotIn('cred_nixfiles_go_one_old', stored)
            self.assertIn(['switch', 'opencode-go', replacement['id']], calls)
            self.assertIn(['logout', 'opencode-go', 'cred_nixfiles_go_one_old'], calls)

    def test_first_run_prefers_the_console_integration_when_both_are_listed(self):
        stored = {}

        def run(arguments, payload=None):
            if arguments[0] == 'list':
                return json.dumps([
                    {'id': 'opencode-go', 'connections': []},
                    {'id': 'opencode', 'connections': [
                        {'id': item['id'], 'label': item['label'], 'type': 'credential'}
                        for item in stored.values()]},
                ])
            if arguments[0] == 'import':
                for item in json.loads(payload):
                    stored[item['id']] = item
            return ''

        with tempfile.TemporaryDirectory() as directory:
            key = Path(directory) / 'key'
            key.write_text('fresh\n')
            credentials.reconcile([{'name': 'one', 'path': str(key)}], run)
            self.assertEqual([item['integrationID'] for item in stored.values()], ['opencode'])

    def test_device_without_a_go_integration_fails_loudly(self):
        def run(arguments, payload=None):
            return json.dumps([{'id': 'openai', 'connections': []}])

        with tempfile.TemporaryDirectory() as directory:
            key = Path(directory) / 'key'
            key.write_text('key\n')
            with self.assertRaises(RuntimeError):
                credentials.reconcile([{'name': 'one', 'path': str(key)}], run)

    def test_host_reconcile_writes_window_registry_and_preserves_unmanaged_nodes(self):
        plan = {
            "serverPeers": {
                "hom-srv-01": {
                    "id": "nixfiles-server:hom-srv-01",
                    "label": "hom-srv-01",
                    "url": "http://10.10.100.2:7338",
                    "apiUrl": "http://10.10.100.2:7338",
                    "address": "10.10.100.2",
                    "port": 7338,
                }
            }
        }
        with tempfile.TemporaryDirectory() as directory:
            paths = hosts.registry_paths(directory)
            paths["directory"].mkdir(parents=True)
            manual = {
                "id": "abcdefabcdef",
                "name": "manual",
                "serverId": "manual",
                "source": "manual",
                "routes": [],
                "clientId": "",
                "auto": True,
                "agents": False,
                "satellite": [],
                "addedAt": "2026-12-20T00:00:00.000Z",
                "lastSeenAt": None,
                "last": None,
                "windows": [{"hostId": "manual", "url": "http://manual:7338"}],
            }
            paths["nodes"].write_text(json.dumps({"version": 1, "nodes": [manual]}))
            paths["credentials"].write_text(json.dumps({"abcdefabcdef": {"windows": {"manual": {"clientToken": "manual-token"}}}}))
            with mock.patch.object(hosts, "health_server_id", return_value="server-id"):
                count, retired = hosts.reconcile_registry(
                    paths, plan, {"nixfiles-server:hom-srv-01": "hub-token"}
                )
                self.assertEqual((count, retired), (1, []))
                self.assertEqual(paths["nodes"].stat().st_mode & 0o777, 0o600)
                document = json.loads(paths["nodes"].read_text())
                credentials_doc = json.loads(paths["credentials"].read_text())
                self.assertIn("manual", {node["name"] for node in document["nodes"]})
                node = next(node for node in document["nodes"] if node["name"] == "hom-srv-01")
                self.assertRegex(node["id"], r"^[0-9a-f]{12}$")
                self.assertEqual(node["serverId"], "server-id")
                self.assertEqual(node["windows"], [{
                    "hostId": "nixfiles-server:hom-srv-01",
                    "url": "http://10.10.100.2:7338",
                    "apiUrl": "http://10.10.100.2:7338",
                }])
                self.assertEqual(
                    credentials_doc[node["id"]]["windows"]["nixfiles-server:hom-srv-01"]["clientToken"],
                    "hub-token",
                )
                self.assertEqual(credentials_doc["abcdefabcdef"]["windows"]["manual"]["clientToken"], "manual-token")
                self.assertIn("nixfiles-server:hom-srv-01", document["importedDesktopHosts"])
                reconcile_again, _ = hosts.reconcile_registry(paths, plan)
                self.assertEqual(reconcile_again, 1)
                self.assertEqual(json.loads(paths["nodes"].read_text()), document)
                self.assertEqual(json.loads(paths["credentials"].read_text()), credentials_doc)
                self.assertFalse(paths["lock"].exists())
                hosts.reconcile_registry(paths, {"serverPeers": {}})
                document = json.loads(paths["nodes"].read_text())
                self.assertEqual([node["name"] for node in document["nodes"]], ["manual"])
                self.assertEqual(json.loads(paths["credentials"].read_text()), {
                    "abcdefabcdef": {"windows": {"manual": {"clientToken": "manual-token"}}}
                })


unittest.main()
