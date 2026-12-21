"""The proxy-auth patch must trust only the configured raw peer and fail loudly on shape drift."""
import importlib.util
from pathlib import Path
import shutil
import sys
import tempfile
import unittest


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


patch = load("patch", sys.argv.pop(1))
fixtures = Path(sys.argv.pop(1))


class ProxyAuthPatch(unittest.TestCase):
    def apply(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        destination = root / "packages/web/server/lib/ui-auth/ui-auth.ts"
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(fixtures / "proxy-auth.ts", destination)
        patch.main(root)
        return root, destination

    def test_patch_requires_raw_peer_and_covers_every_auth_entry(self):
        _, destination = self.apply()
        text = destination.read_text()
        self.assertIn("OPENCHAMBER_PROXY_AUTH_PEERS", text)
        self.assertIn("requestPeerAddress", text)
        self.assertIn("x-authentik-username", text)
        self.assertIn("socket", text)
        self.assertNotIn("req.ip", text)
        self.assertNotIn("x-forwarded-for", text.lower())
        # requireAuth, requireSessionAuth, session status, auth context and the WebSocket
        # token resolution all reach the same proxy login helper.
        self.assertGreaterEqual(text.count("proxySessionToken"), 6)
        self.assertIn("createSessionToken", text)
        self.assertIn("isSessionValid(existing, req)", text)
        self.assertIn("accountLogin = null", text)

    def test_second_run_is_a_no_op(self):
        root, destination = self.apply()
        before = destination.read_text()
        patch.main(root)
        self.assertEqual(before, destination.read_text())

    def test_changed_shape_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            destination = root / "packages/web/server/lib/ui-auth/ui-auth.ts"
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_text("export const createUiAuth = ({ password }) => ({});\n")
            with self.assertRaises(SystemExit):
                patch.main(root)


unittest.main()
