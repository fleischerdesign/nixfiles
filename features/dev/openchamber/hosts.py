"""Reconcile this desktop's hub window entries in OpenChamber's machines registry.

OpenChamber 2.10 replaced settings.json desktopHosts with the window half of
~/.config/openchamber/nodes/{nodes.json,credentials.json}. The registry lock is
the same exclusive lock file upstream uses (an O_EXCL owner record), so this
helper coordinates with a running Electron shell and server.
"""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import secrets
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid


MANAGED_PREFIXES = ("nixfiles:", "nixfiles-server:")
LOCK_STALE_SECONDS = 300
LOCK_GUARD_STALE_SECONDS = 10


def is_managed(identifier):
    return isinstance(identifier, str) and identifier.startswith(MANAGED_PREFIXES)


def config_home():
    value = os.environ.get("XDG_CONFIG_HOME")
    return Path(value) if value else Path.home() / ".config"


def registry_paths(root=None):
    directory = (Path(root) if root else config_home() / "openchamber") / "nodes"
    return {
        "directory": directory,
        "nodes": directory / "nodes.json",
        "credentials": directory / "credentials.json",
        "lock": directory / "registry.lock",
    }


def read_json(path, default):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def write_private(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary = tempfile.mkstemp(prefix=".nixfiles-", dir=path.parent)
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


def lock_owner():
    return {
        "pid": os.getpid(),
        "host": socket.gethostname(),
        "at": int(time.time() * 1000),
        "nonce": str(uuid.uuid4()),
    }


def owner_abandoned(path, owner, status):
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
def registry_lock(paths):
    directory = paths["directory"]
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock = paths["lock"]
    my_owner = lock_owner()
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
            if owner_abandoned(lock, owner, status):
                try:
                    lock.unlink()
                except FileNotFoundError:
                    pass
                continue
            if time.monotonic() >= deadline:
                raise RuntimeError("OpenChamber registry lock is busy")
            time.sleep(0.025)
            continue
        try:
            owned = os.fstat(descriptor)
            with os.fdopen(descriptor, "w") as handle:
                handle.write(json.dumps(my_owner) + "\n")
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


def http_json(url, route, token=None, timeout=5):
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(url.rstrip("/") + route, headers=headers)
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def health_server_id(url):
    try:
        answer = http_json(url, "/health", timeout=3)
        value = answer.get("serverId")
        return value if isinstance(value, str) else ""
    except (OSError, ValueError, urllib.error.URLError):
        return ""


def verify_token(url, token):
    try:
        http_json(url, "/api/config/settings", token, timeout=5)
    except urllib.error.HTTPError as error:
        raise ValueError(f"Hub rejected the client token (status {error.code})") from None
    except (OSError, ValueError, urllib.error.URLError):
        raise ValueError("Hub is unreachable for token verification") from None


def read_registry(paths):
    nodes_doc = read_json(paths["nodes"], {"version": 1, "nodes": []})
    credentials = read_json(paths["credentials"], {})
    if not isinstance(nodes_doc, dict) or not isinstance(nodes_doc.get("nodes", []), list):
        raise ValueError("OpenChamber machines registry is not a JSON object")
    if not isinstance(credentials, dict):
        raise ValueError("OpenChamber machines credentials are not a JSON object")
    nodes_doc.setdefault("version", 1)
    nodes_doc.setdefault("nodes", [])
    return nodes_doc, credentials


def new_node_id(taken):
    while True:
        candidate = secrets.token_hex(6)
        if candidate not in taken:
            return candidate


def window_entry(node, host_id):
    for window in node.get("windows", []):
        if isinstance(window, dict) and window.get("hostId") == host_id:
            return window
    return None


def reconcile_registry(paths, plan, tokens=None):
    tokens = tokens or {}
    desired = plan.get("serverPeers", {})
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    with registry_lock(paths):
        nodes_doc, credentials = read_registry(paths)
        nodes = nodes_doc["nodes"]
        changed_nodes = False
        changed_credentials = False
        managed_ids = set()

        for name, peer in desired.items():
            host_id = peer.get("id") or "nixfiles-server:" + name
            managed_ids.add(host_id)
            label = peer.get("label") or name
            url = peer["url"].rstrip("/")
            api_url = (peer.get("apiUrl") or url).rstrip("/")
            server_id = health_server_id(api_url or url)
            node = next(
                (
                    candidate
                    for candidate in nodes
                    if any(
                        isinstance(window, dict) and window.get("hostId") == host_id
                        for window in candidate.get("windows", [])
                    )
                ),
                None,
            )
            if node is None:
                node = {
                    "id": new_node_id({candidate.get("id") for candidate in nodes}),
                    "name": label,
                    "serverId": server_id,
                    "source": "desktop",
                    "routes": [],
                    "clientId": "",
                    "auto": True,
                    "agents": False,
                    "satellite": [],
                    "addedAt": now,
                    "lastSeenAt": None,
                    "last": None,
                    "windows": [],
                }
                nodes.append(node)
                changed_nodes = True
            before = json.dumps(node, sort_keys=True)
            node["name"] = label
            if not node.get("serverId") and server_id:
                node["serverId"] = server_id
            windows = node.setdefault("windows", [])
            entry = window_entry(node, host_id)
            if entry is None:
                entry = {"hostId": host_id, "url": url, "apiUrl": api_url}
                windows.append(entry)
            else:
                entry["url"] = url
                entry["apiUrl"] = api_url
            if json.dumps(node, sort_keys=True) != before:
                changed_nodes = True
            token = tokens.get(host_id)
            if token:
                by_node = credentials.setdefault(node["id"], {})
                windows_secrets = by_node.setdefault("windows", {})
                previous = windows_secrets.get(host_id, {})
                if previous.get("clientToken") != token:
                    windows_secrets[host_id] = previous | {"clientToken": token}
                    changed_credentials = True

        retired = []
        for node in list(nodes):
            windows = node.get("windows", [])
            if not isinstance(windows, list):
                continue
            kept = []
            dropped = []
            for window in windows:
                host_id = window.get("hostId") if isinstance(window, dict) else None
                if is_managed(host_id) and host_id not in managed_ids:
                    dropped.append(host_id)
                else:
                    kept.append(window)
            if not dropped:
                continue
            changed_nodes = True
            if kept:
                node["windows"] = kept
                entry = credentials.get(node["id"], {})
                window_secrets = entry.get("windows")
                if isinstance(window_secrets, dict):
                    for host_id in dropped:
                        window_secrets.pop(host_id, None)
                    if not window_secrets:
                        entry.pop("windows", None)
                    if not entry:
                        credentials.pop(node["id"], None)
                    changed_credentials = True
            elif node.get("clientId"):
                node.pop("windows", None)
                node["removal"] = "pending"
                entry = credentials.get(node["id"], {})
                window_secrets = entry.get("windows")
                if isinstance(window_secrets, dict):
                    for host_id in dropped:
                        window_secrets.pop(host_id, None)
                    if not window_secrets:
                        entry.pop("windows", None)
                    if not entry:
                        credentials.pop(node["id"], None)
                    changed_credentials = True
            else:
                retired.append(node["id"])
                nodes.remove(node)
                if credentials.pop(node["id"], None) is not None:
                    changed_credentials = True

        imported = nodes_doc.get("importedDesktopHosts")
        if not isinstance(imported, list):
            imported = []
        merged_imported = list(dict.fromkeys(imported + sorted(managed_ids)))
        if merged_imported != imported:
            nodes_doc["importedDesktopHosts"] = merged_imported
            changed_nodes = True
        if changed_nodes:
            write_private(paths["nodes"], nodes_doc)
        if changed_credentials:
            write_private(paths["credentials"], credentials)
        return len(desired), retired


def load_plan(path):
    plan = json.loads(Path(path).read_text())
    if not isinstance(plan, dict) or not isinstance(plan.get("serverPeers", {}), dict):
        raise ValueError("OpenChamber host plan is not valid")
    return plan


def set_hub(plan, hub, token):
    peers = plan.get("serverPeers", {})
    if hub not in peers:
        raise ValueError("Unknown OpenChamber hub peer")
    peer = peers[hub]
    host_id = peer.get("id") or "nixfiles-server:" + hub
    token = token.strip()
    if not token:
        raise ValueError("Empty hub client token")
    verify_token(peer["url"], token)
    count, retired = reconcile_registry(registry_paths(), plan, {host_id: token})
    print(f"OpenChamber hub token stored for {hub}" + (f" ({len(retired)} retired)" if retired else ""))
    return count


def reconcile(plan):
    count, retired = reconcile_registry(registry_paths(), plan)
    if retired:
        print(f"OpenChamber removed {len(retired)} retired hub entry(s)")
    return count


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("plan")
    parser.add_argument("--reconcile", action="store_true")
    parser.add_argument("--set-hub")
    args = parser.parse_args()
    try:
        plan = load_plan(args.plan)
        if args.set_hub:
            set_hub(plan, args.set_hub, sys.stdin.read())
        else:
            reconcile(plan)
    except Exception as error:
        # Tokens must never enter the journal.
        print(f"OpenChamber host enrollment failed ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
