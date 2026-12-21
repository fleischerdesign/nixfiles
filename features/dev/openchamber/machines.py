"""Enroll the declared desktops as OpenChamber machines on this hub.

The hub owns the machine registry under ~/.config/openchamber/nodes. Enrollment
uses OpenChamber's own SSH route: the hub asks the machine's openchamber CLI for
a single-use hub pairing link, redeems it over ssh -W and stores only the token
in its registry. This helper also keeps the agents/auto switches and satellite
project bindings of the managed machines in line with the fleet declaration.
"""

import http.cookiejar
import json
import os
from pathlib import Path
import pwd
import sys
import tempfile
import time
import urllib.error
import urllib.request


class NodeApi:
    def __init__(self, port, password_file):
        self.base = "http://127.0.0.1:" + str(port)
        self.password = Path(password_file).read_text().strip()
        if not self.password:
            raise ValueError("Empty OpenChamber server UI password")
        self.cookies = http.cookiejar.CookieJar()
        self.http = urllib.request.build_opener(
            urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(self.cookies)
        )
        deadline = time.monotonic() + 120.0
        while True:
            try:
                self.request("/auth/session", {"password": self.password})
                break
            except urllib.error.HTTPError as error:
                if error.code in (401, 403):
                    raise
                failure = error
            except (OSError, ValueError, urllib.error.URLError) as error:
                failure = error
            if time.monotonic() >= deadline:
                raise failure
            time.sleep(2)

    def request(self, route, payload=None, method=None):
        headers = {"Accept": "application/json"}
        data = None
        if payload is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(payload).encode()
        request = urllib.request.Request(
            self.base + route, headers=headers, data=data, method=method
        )
        with self.http.open(request, timeout=60) as response:
            body = response.read()
            return json.loads(body) if body else {}


def home_state_path():
    home = os.environ.get("HOME") or pwd.getpwuid(os.getuid()).pw_dir
    return Path(home) / ".local/state/openchamber/nixfiles-machines.json"


def read_state(path):
    try:
        value = json.loads(path.read_text())
    except FileNotFoundError:
        return {}
    except ValueError:
        return {}
    machines = value.get("machines") if isinstance(value, dict) else None
    return machines if isinstance(machines, dict) else {}


def write_state(path, machines):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, temporary = tempfile.mkstemp(prefix=".nixfiles-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump({"version": 1, "machines": machines}, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(temporary, path)
        os.chmod(path, 0o600)
    finally:
        Path(temporary).unlink(missing_ok=True)


def error_detail(error):
    try:
        body = json.loads(error.read())
        code = body.get("code")
        return code or f"status {error.code}"
    except Exception:
        return f"status {error.code}"


def reconcile(api, plan, state_path):
    declared = plan.get("machines", {})
    if not isinstance(declared, dict):
        raise ValueError("OpenChamber machines plan is not valid")
    previous = read_state(state_path)
    nodes = api.request("/api/openchamber/nodes").get("nodes", [])
    by_id = {node.get("id"): node for node in nodes if isinstance(node, dict)}
    by_name = {node.get("name"): node.get("id") for node in nodes if isinstance(node, dict)}
    next_state = {}
    changed = False
    failures = []

    for name, machine in declared.items():
        node_id = previous.get(name)
        if node_id not in by_id:
            node_id = by_name.get(name)
        if node_id is None:
            try:
                answer = api.request(
                    "/api/openchamber/nodes",
                    {
                        "method": "ssh",
                        "destination": machine["destination"],
                        "port": machine["port"],
                        "command": machine["command"],
                        "install": False,
                    },
                )
                node_id = answer.get("node", {}).get("id")
                if not node_id:
                    raise ValueError("Hub did not return a machine id")
                print(f"OpenChamber machine enrolled: {name}")
            except (OSError, ValueError, urllib.error.HTTPError, urllib.error.URLError) as error:
                detail = error_detail(error) if isinstance(error, urllib.error.HTTPError) else type(error).__name__
                failures.append(f"machine {name}: enrollment failed ({detail})")
                if node_id:
                    next_state[name] = node_id
                continue
        else:
            print(f"OpenChamber machine present: {name}")
        try:
            api.request(
                f"/api/openchamber/nodes/{node_id}",
                {"name": name, "agents": True, "auto": True},
                method="PATCH",
            )
        except (OSError, ValueError, urllib.error.HTTPError, urllib.error.URLError) as error:
            detail = error_detail(error) if isinstance(error, urllib.error.HTTPError) else type(error).__name__
            failures.append(f"machine {name}: settings failed ({detail})")
        for directory in machine.get("projects", []):
            try:
                answer = api.request(
                    f"/api/openchamber/nodes/{node_id}/satellite",
                    {"directory": directory, "files": []},
                    method="PUT",
                )
                for status in answer.get("satellite", []) if isinstance(answer, dict) else []:
                    if isinstance(status, dict) and status.get("state") in ("failed", "needs_sign_in"):
                        failures.append(
                            f"machine {name}: project {directory} is {status['state']}"
                            + (f" ({status['error']})" if status.get("error") else "")
                        )
            except urllib.error.HTTPError as error:
                failures.append(
                    f"machine {name}: project {directory} not bound ({error_detail(error)})"
                )
            except (OSError, ValueError, urllib.error.URLError) as error:
                failures.append(f"machine {name}: project {directory} failed ({type(error).__name__})")
        next_state[name] = node_id
        if previous.get(name) != node_id:
            changed = True

    for name, node_id in previous.items():
        if name in declared:
            continue
        if node_id not in by_id:
            changed = True
            continue
        try:
            api.request(f"/api/openchamber/nodes/{node_id}", method="DELETE")
            print(f"OpenChamber machine removed: {name}")
            changed = True
        except urllib.error.HTTPError as error:
            if error.code == 404:
                changed = True
            else:
                failures.append(f"machine {name}: removal failed ({error_detail(error)})")
                next_state[name] = node_id
        except (OSError, ValueError, urllib.error.URLError) as error:
            failures.append(f"machine {name}: removal failed ({type(error).__name__})")
            next_state[name] = node_id

    if changed or next_state != previous:
        write_state(state_path, next_state)
    for failure in failures:
        print("OpenChamber: " + failure, file=sys.stderr)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 4:
            raise ValueError("usage: machines.py <port> <password-file> <plan>")
        port = int(sys.argv[1])
        plan = json.loads(Path(sys.argv[3]).read_text())
        api = NodeApi(port, sys.argv[2])
        reconcile(api, plan, home_state_path())
    except Exception as error:
        print(f"OpenChamber machine enrollment failed ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
