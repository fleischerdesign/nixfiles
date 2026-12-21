"""Legacy extension cleanup only removes the retired state and uninstalls known guests."""
import importlib.util
import json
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


cleanup = load("cleanup", sys.argv.pop(1))


class Cleanup(unittest.TestCase):
    def test_removes_legacy_state_and_tries_both_runtime_ports(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            settings = root / "openchamber" / "settings.json"
            settings.parent.mkdir(parents=True)
            settings.write_text(json.dumps({
                "desktopUiPassword": "desktop-password",
                "desktopLocalPort": 7337,
            }))
            password = root / "server-password"
            password.write_text("server-password\n")
            legacy = root / "legacy"
            for name in ("config", "state", "cache", "fleet-cache"):
                path = legacy / name
                path.mkdir(parents=True)
                (path / "file").write_text("stale")
            calls = []

            def fake_uninstall(port, candidate):
                calls.append((port, candidate))
                return True

            with mock.patch.object(cleanup, "LEGACY_PATHS", tuple(str(legacy / name) for name in ("config", "state", "cache", "fleet-cache"))):
                with mock.patch.object(cleanup, "uninstall_guest", fake_uninstall):
                    cleanup.cleanup(str(settings), "7338", str(password))
            self.assertEqual(sorted(calls, key=lambda call: call[0]), [
                (7337, "desktop-password"),
                (7338, "server-password"),
            ])
            self.assertEqual([path.name for path in legacy.iterdir()], [])

    def test_uninstall_guest_only_targets_known_extension_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            visited = []

            class Response:
                def __init__(self, payload):
                    self.payload = payload

                def read(self):
                    return self.payload

                def __enter__(self):
                    return self

                def __exit__(self, *_):
                    return False

            class Opener:
                def open(self, request, timeout=None):
                    url = request.full_url if hasattr(request, "full_url") else request
                    if url.endswith("/health"):
                        return Response(b'{"runtime":"web"}')
                    if url.endswith("/auth/session"):
                        return Response(b'{"authenticated":true}')
                    visited.append((url, getattr(request, "method", "GET")))
                    return Response(b"{}")

            with mock.patch.object(cleanup.urllib.request, "build_opener", return_value=Opener()):
                self.assertTrue(cleanup.uninstall_guest(7338, "pw"))
            self.assertEqual(visited, [
                ("http://127.0.0.1:7338/api/guests/tug", "DELETE"),
                ("http://127.0.0.1:7338/api/guests/openchamber-fleet", "DELETE"),
            ])


unittest.main()
