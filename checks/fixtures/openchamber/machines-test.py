"""Hub machine enrollment is idempotent and only removes machines it manages."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
import unittest.mock


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


machines = load("machines", sys.argv.pop(1))
enroll = load("server_enroll", sys.argv.pop(1))


class FakeApi:
    def __init__(self, nodes=None):
        self.nodes = nodes or []
        self.calls = []
        self.counter = 10

    def request(self, route, payload=None, method=None):
        verb = method or ("POST" if payload is not None else "GET")
        self.calls.append((verb, route, payload))
        if route == "/api/openchamber/nodes" and verb == "GET":
            return {"nodes": list(self.nodes)}
        if route == "/api/openchamber/nodes" and verb == "POST":
            self.counter += 1
            node = {"id": f"{self.counter:012x}", "name": payload["destination"].split("@")[1]}
            self.nodes.append(node)
            return {"node": node, "updated": False}
        if route.startswith("/api/openchamber/nodes/") and verb == "PATCH":
            return {"ok": True}
        if route.endswith("/satellite") and verb == "PUT":
            return {"satellite": []}
        if route.startswith("/api/openchamber/nodes/") and verb == "DELETE":
            node_id = route.rsplit("/", 1)[1]
            self.nodes = [node for node in self.nodes if node.get("id") != node_id]
            return {"removed": True, "revoked": True}
        raise AssertionError((verb, route, payload))


PLAN = {
    "machines": {
        "hom-wrk-01": {
            "destination": "philipp@10.10.100.20",
            "port": 7338,
            "command": "/run/current-system/sw/bin/openchamber",
            "projects": ["/home/philipp/dev/zunft"],
        }
    }
}


class Machines(unittest.TestCase):
    def test_retired_desktop_tokens_are_revoked_and_kept_sources_stay(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / "cache.json"
            cache.write_text(json.dumps({
                "kept": {"token": "kept-token", "clientId": "id-kept"},
                "retired": {"token": "retired-token", "clientId": "id-retired"},
                "legacy": "legacy-token",
            }))
            calls = []

            def fake_request(base, route, token=None, payload=None, method=None):
                calls.append((route, token, method))
                if route == "/api/client-auth/clients":
                    return {"clients": [
                        {"id": "id-kept", "label": "kept", "clientKind": "desktop"},
                        {"id": "id-legacy", "label": "legacy", "clientKind": "desktop"},
                    ]}
                if route.startswith("/api/client-auth/clients/") and method == "DELETE":
                    return {"revoked": True}
                raise AssertionError(route)

            enroll.CACHE_PATH = cache
            with unittest.mock.patch.object(enroll, "request", fake_request):
                revoked = enroll.prune(7338, "/unused", {"kept"}, ("http://127.0.0.1:7338", "short"))
            self.assertEqual(revoked, ["retired", "legacy"])
            self.assertIn(("/api/client-auth/clients/id-retired", "short", "DELETE"), calls)
            self.assertIn(("/api/client-auth/clients/id-legacy", "short", "DELETE"), calls)
            self.assertEqual(json.loads(cache.read_text()), {"kept": {"token": "kept-token", "clientId": "id-kept"}})

    def test_enroll_configure_bind_and_remove_retired_machine(self):
        api = FakeApi()
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "nixfiles-machines.json"
            machines.reconcile(api, PLAN, state)
            created = [node for node in api.nodes if node["name"] == "10.10.100.20"]
            self.assertEqual(len(created), 1)
            node_id = created[0]["id"]
            calls = api.calls
            self.assertIn(
                (
                    "POST",
                    "/api/openchamber/nodes",
                    {
                        "method": "ssh",
                        "destination": "philipp@10.10.100.20",
                        "port": 7338,
                        "command": "/run/current-system/sw/bin/openchamber",
                        "install": False,
                    },
                ),
                calls,
            )
            self.assertIn(("PATCH", f"/api/openchamber/nodes/{node_id}", {
                "name": "hom-wrk-01", "agents": True, "auto": True,
            }), calls)
            self.assertIn(("PUT", f"/api/openchamber/nodes/{node_id}/satellite", {
                "directory": "/home/philipp/dev/zunft", "files": [],
            }), calls)
            saved = json.loads(state.read_text())
            self.assertEqual(saved["machines"]["hom-wrk-01"], node_id)
            self.assertEqual(state.stat().st_mode & 0o777, 0o600)
            api.calls.clear()
            machines.reconcile(api, PLAN, state)
            self.assertNotIn("POST", [call[0] for call in api.calls])
            self.assertEqual(json.loads(state.read_text())["machines"]["hom-wrk-01"], node_id)
            api.calls.clear()
            machines.reconcile(api, {"machines": {}}, state)
            self.assertIn(("DELETE", f"/api/openchamber/nodes/{node_id}", None), api.calls)
            self.assertEqual(json.loads(state.read_text())["machines"], {})

    def test_offline_machine_failure_does_not_drop_tracked_state(self):
        class OfflineApi(FakeApi):
            def request(self, route, payload=None, method=None):
                verb = method or ("POST" if payload is not None else "GET")
                self.calls.append((verb, route, payload))
                if route == "/api/openchamber/nodes" and verb == "GET":
                    return {"nodes": []}
                raise OSError("offline")

        api = OfflineApi()
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            machines.reconcile(api, PLAN, state)
            self.assertFalse(state.exists())


unittest.main()
