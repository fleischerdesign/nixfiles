"""Reconcile nixfiles-owned desktop settings without replacing interactive state."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import socket
import sys
import tempfile
import time
import uuid


MANAGED_PREFIXES = ("nixfiles:", "nixfiles-server:")
LOCK_STALE_SECONDS = 300


def is_managed(identifier):
    return isinstance(identifier, str) and identifier.startswith(MANAGED_PREFIXES)


def lock_owner():
    return {
        "pid": os.getpid(),
        "host": socket.gethostname(),
        "at": int(time.time() * 1000),
        "nonce": str(uuid.uuid4()),
    }


def owner_abandoned(owner, status):
    if isinstance(owner, dict) and owner.get("released") is True:
        return True
    if (
        isinstance(owner, dict)
        and isinstance(owner.get("pid"), int)
        and owner.get("pid") > 0
        and owner.get("host") == socket.gethostname()
    ):
        try:
            os.kill(owner["pid"], 0)
            return False
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
    try:
        return time.time() - status.st_mtime > LOCK_STALE_SECONDS
    except OSError:
        return True


@contextmanager
def settings_lock(path):
    """Take the same exclusive settings.json.lock OpenChamber's settings writer uses."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock = path.parent / (path.name + ".lock")
    deadline = time.monotonic() + 10.0
    while True:
        try:
            descriptor = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            try:
                owner = json.loads(lock.read_text())
            except (OSError, ValueError):
                owner = None
            try:
                status = lock.stat()
            except FileNotFoundError:
                continue
            if owner_abandoned(owner, status):
                try:
                    lock.unlink()
                except FileNotFoundError:
                    pass
                continue
            if time.monotonic() >= deadline:
                raise RuntimeError("OpenChamber settings lock is busy")
            time.sleep(0.025)
            continue
        try:
            owned = os.fstat(descriptor)
            with os.fdopen(descriptor, "w") as handle:
                handle.write(json.dumps(lock_owner()) + "\n")
        except Exception:
            lock.unlink(missing_ok=True)
            raise
        break
    try:
        yield
    finally:
        try:
            if lock.stat().st_ino == owned.st_ino:
                lock.unlink()
        except FileNotFoundError:
            pass


def read_settings(path):
    return json.loads(path.read_text()) if path.exists() else {}


def write_settings(path, value):
    if path.exists() and json.loads(path.read_text()) == value:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=".nixfiles-")
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump(value, handle, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        os.chmod(path, 0o600)
    finally:
        Path(temporary).unlink(missing_ok=True)


def reconcile(path, desired):
    desired = dict(desired)
    with settings_lock(path):
        current = read_settings(path)
        if not isinstance(current, dict):
            raise ValueError("OpenChamber settings must be a JSON object")
        original = json.dumps(current, sort_keys=True)
        for key in ("desktopSshInstances", "desktopHosts"):
            if key not in current:
                continue
            if not isinstance(current[key], list):
                raise ValueError(f"OpenChamber {key} must be a list")
            # OpenChamber 2.10 moved window hosts into the machines registry. Nixfiles-owned
            # legacy entries are removed here; interactive entries are left for OpenChamber's
            # one-time import, which marks them imported and never re-reads settings.
            current[key] = [
                item
                for item in current[key]
                if not (isinstance(item, dict) and is_managed(item.get("id")))
            ]
        current.pop("nixfilesPendingRevocations", None)
        for key in ("nodeAgentSlots", "autoIncludesLocal", "nodeProjectsRoot", "machinePreviewDomain"):
            if key not in desired:
                continue
            if desired[key] is None:
                current.pop(key, None)
            else:
                current[key] = desired[key]
        default = current.get("desktopDefaultHostId", "")
        if "desktopDefaultHostId" in desired:
            current["desktopDefaultHostId"] = desired["desktopDefaultHostId"]
        elif is_managed(default):
            current["desktopDefaultHostId"] = "local"
        for key in ("desktopLocalPort", "desktopLanAccessEnabled"):
            if key in desired:
                current[key] = desired[key]
        current.setdefault("accountSwitchProviders", ["opencode-go"])
        ui_password_path = desired.pop("desktopUiPasswordPath", None)
        if ui_password_path:
            password = Path(ui_password_path).read_text().strip()
            if not password:
                raise ValueError("Empty OpenChamber UI password secret")
            current["desktopUiPassword"] = password
        elif current.get("desktopLanAccessEnabled") and not current.get("desktopUiPassword"):
            current["desktopUiPassword"] = secrets.token_urlsafe(32)
        if json.dumps(current, sort_keys=True) == original:
            return
        write_settings(path, current)


if __name__ == "__main__":
    reconcile(Path(sys.argv[1]), json.loads(Path(sys.argv[2]).read_text()))
