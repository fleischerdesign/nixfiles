"""Remove the retired fleet runtime extension and its local state.

The OpenChamber runtime-extension catalog keeps disabled/broken entries until the
guest is uninstalled through its API. This cleanup runs after deployment, tries
the hub and desktop local APIs, and removes the derived Tug/Fleet state once.
"""

import http.cookiejar
import json
import os
from pathlib import Path
import shutil
import sys
import urllib.error
import urllib.request


GUEST_IDS = ("tug", "openchamber-fleet")
LEGACY_PATHS = (
    "~/.config/tug",
    "~/.local/state/tug",
    "~/.cache/tug",
    "~/.cache/openchamber-fleet",
)


def uninstall_guest(port, password):
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(jar)
    )
    base = "http://127.0.0.1:" + str(port)
    try:
        with opener.open(base + "/health", timeout=2) as response:
            runtime = json.load(response).get("runtime")
    except (OSError, ValueError, urllib.error.URLError):
        return False
    if runtime not in ("desktop", "web"):
        return False
    session = urllib.request.Request(
        base + "/auth/session",
        data=json.dumps({"password": password}).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with opener.open(session, timeout=10) as response:
            response.read()
    except (OSError, ValueError, urllib.error.HTTPError, urllib.error.URLError):
        return False
    removed = False
    for guest in GUEST_IDS:
        request = urllib.request.Request(base + "/api/guests/" + guest, method="DELETE")
        try:
            with opener.open(request, timeout=30) as response:
                response.read()
                removed = True
        except urllib.error.HTTPError as error:
            if error.code not in (404, 409):
                print(f"OpenChamber: could not uninstall legacy extension {guest} ({error.code})", file=sys.stderr)
        except (OSError, ValueError, urllib.error.URLError):
            print(f"OpenChamber: could not reach the runtime to uninstall {guest}", file=sys.stderr)
    return removed


def cleanup(settings_path, server_port, server_password_path):
    targets = {}
    settings = {}
    try:
        settings = json.loads(Path(settings_path).read_text())
    except (OSError, ValueError):
        settings = {}
    desktop_password = settings.get("desktopUiPassword")
    desktop_port = settings.get("desktopLocalPort")
    if isinstance(desktop_password, str) and desktop_password and isinstance(desktop_port, int):
        targets[desktop_port] = desktop_password
    if server_port and server_password_path:
        try:
            password = Path(server_password_path).read_text().strip()
        except OSError:
            password = ""
        if password:
            targets.setdefault(int(server_port), password)
    # OpenChamber Desktop and the headless server can share one settings directory; trying
    # both loopback ports lets either runtime uninstall the stale extension entry.
    for port, password in targets.items():
        if uninstall_guest(port, password):
            print(f"OpenChamber legacy extension removed on port {port}")
    for value in LEGACY_PATHS:
        path = Path(os.path.expanduser(value))
        if path.exists():
            try:
                shutil.rmtree(path)
                print(f"OpenChamber legacy state removed: {value}")
            except OSError:
                print(f"OpenChamber: could not remove legacy state {value}", file=sys.stderr)


if __name__ == "__main__":
    cleanup(
        sys.argv[1],
        sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None,
        sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None,
    )
