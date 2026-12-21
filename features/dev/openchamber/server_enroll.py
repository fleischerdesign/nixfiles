"""Mint an OpenChamber client token for a desktop that asks over SSH.

The server owns the UI password; the desktop never sees it. `openchamber-server-enroll --issue NAME`
prints one JSON object with a client token, which the desktop stores in its machines registry.
"""

import json
import os
from pathlib import Path
import sys
import time
import urllib.error
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


http = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

CACHE_PATH = Path(os.environ.get("HOME", "")) / ".local/state/openchamber/server-client-tokens.json"
DESKTOP_PREFIX = "nixfiles-server:"


def load_cache():
    try:
        value = json.loads(CACHE_PATH.read_text())
    except Exception:
        return {}
    return value if isinstance(value, dict) else {}


def save_cache(value):
    CACHE_PATH.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    CACHE_PATH.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
    CACHE_PATH.chmod(0o600)


def cache_entry(value):
    if isinstance(value, str):
        return {"token": value}
    if isinstance(value, dict) and isinstance(value.get("token"), str):
        return value
    return {}


def request(base, route, token=None, payload=None, method=None):
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(
        base + route,
        headers=headers,
        data=json.dumps(payload).encode() if payload is not None else None,
        method=method or ("POST" if payload is not None else "GET"),
    )
    with http.open(req, timeout=5) as response:
        return json.load(response)


def password_from(path):
    value = Path(path).read_text().strip()
    if not value:
        raise ValueError("Empty server UI password")
    return value


def base_url(port):
    return "http://127.0.0.1:" + str(port)


def wait_for_server(port, timeout=120.0):
    base = base_url(port)
    deadline = time.monotonic() + timeout
    last = None
    while True:
        try:
            if request(base, "/health").get("runtime") in ("web", "desktop"):
                return base
            raise ValueError("Server is not running")
        except (OSError, ValueError, urllib.error.URLError) as error:
            last = error
        if time.monotonic() >= deadline:
            raise last or ValueError("Server is not running")
        time.sleep(2)


def bootstrap_token(port, password_path):
    base = wait_for_server(port)
    password = password_from(password_path)
    short = request(
        base,
        "/auth/session",
        payload={
            "password": password,
            "trustDevice": False,
            "issueClientToken": True,
            "clientLabel": "nixfiles-enrollment",
            "clientKind": "desktop-local",
            "dedupeKey": "nixfiles-server-bootstrap",
        },
    ).get("clientToken")
    if not short:
        raise ValueError("Server did not issue a bootstrap token")
    return base, short


def issue(port, password_path, source, bootstrap=None):
    if bootstrap is None:
        wait_for_server(port)
    base = base_url(port)
    cache = load_cache()
    stored = cache_entry(cache.get(source))
    if stored.get("token"):
        try:
            request(base, "/api/config/settings", stored["token"])
            return {"clientToken": stored["token"]}
        except urllib.error.HTTPError as error:
            if error.code not in (401, 403):
                raise
            cache.pop(source, None)
        except Exception:
            cache.pop(source, None)
    base, short = bootstrap or bootstrap_token(port, password_path)
    result = request(
        base,
        "/api/client-auth/clients",
        short,
        {
            "label": source,
            "clientKind": "desktop",
            "dedupeKey": DESKTOP_PREFIX + source,
        },
    )
    token = result.get("token")
    if not token:
        raise ValueError("Server did not create a client token")
    client_id = (result.get("client") or {}).get("id")
    cache[source] = {"token": token} | ({"clientId": client_id} if client_id else {})
    save_cache(cache)
    return {"clientToken": token}


def prune(port, password_path, keep_sources, bootstrap=None):
    cache = load_cache()
    removed = [source for source in cache if source not in keep_sources]
    if not removed:
        return []
    if bootstrap is None:
        wait_for_server(port)
    base, short = bootstrap or bootstrap_token(port, password_path)
    clients = request(base, "/api/client-auth/clients", short).get("clients", [])
    revoked = []
    for source in removed:
        entry = cache_entry(cache.get(source))
        client_id = entry.get("clientId")
        if not client_id:
            matches = [
                client.get("id")
                for client in clients
                if isinstance(client, dict)
                and client.get("label") == source
                and client.get("clientKind") == "desktop"
            ]
            if len(matches) == 1:
                client_id = matches[0]
        if not client_id:
            print(f"OpenChamber token for retired desktop {source} has no client id", file=sys.stderr)
            continue
        try:
            request(base, "/api/client-auth/clients/" + client_id, short, method="DELETE")
            cache.pop(source, None)
            save_cache(cache)
            revoked.append(source)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                cache.pop(source, None)
                save_cache(cache)
                revoked.append(source)
            else:
                print(
                    f"OpenChamber token for retired desktop {source} failed (status {error.code})",
                    file=sys.stderr,
                )
    return revoked


if __name__ == "__main__":
    try:
        port = int(sys.argv[1])
        password_path = sys.argv[2]
        if len(sys.argv) == 5 and sys.argv[3] == "--issue":
            print(json.dumps(issue(port, password_path, sys.argv[4])))
        else:
            raise ValueError("usage: openchamber-server-enroll --issue NAME")
    except Exception as error:
        # A token or password must never enter the journal.
        print(f"OpenChamber server enrollment failed ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
