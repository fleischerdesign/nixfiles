"""Push a server client token to every declared desktop and retire stale ones.

The server is the authority: it mints one token per desktop and delivers it over the SSH path the
fleet already has (server -> desktop as the primary user). The desktop helper stores it in
OpenChamber's machines registry; tokens never appear in process arguments or logs.
"""

import json
import subprocess
import sys
from pathlib import Path

from server_enroll import bootstrap_token, issue, prune


def shell_quote(value):
    return "'" + value.replace("'", "'\\''") + "'"


def push(port, password_path, plan):
    host = plan["host"]
    desktops = plan.get("desktops", {})
    bootstrap = bootstrap_token(port, password_path)
    for name in prune(port, password_path, set(desktops), bootstrap):
        print(f"OpenChamber retired server token for {name}")
    for name, desktop in desktops.items():
        try:
            token = issue(port, password_path, name, bootstrap)["clientToken"]
        except Exception as error:
            print(f"OpenChamber token for {name} failed ({type(error).__name__})", file=sys.stderr)
            continue
        command = "bash -lc " + shell_quote("exec openchamber-host-enroll --set-hub " + host)
        result = subprocess.run(
            [
                "ssh",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=5",
                "-p", str(desktop["sshPort"]),
                desktop["user"] + "@" + desktop["address"],
                command,
            ],
            input=token,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if result.returncode:
            print(f"OpenChamber token push to {name} failed", file=sys.stderr)
        else:
            print(f"OpenChamber server token delivered to {name}")


if __name__ == "__main__":
    try:
        port = int(sys.argv[1])
        password_path = sys.argv[2]
        plan = json.loads(Path(sys.argv[3]).read_text())
        push(port, password_path, plan)
    except Exception as error:
        print(f"OpenChamber server push failed ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
