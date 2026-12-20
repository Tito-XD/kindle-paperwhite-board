"""Send Agent Screen display data to the paired KPW2. No inbound network port."""
import http.client
import ipaddress
import json
import os
from pathlib import Path
import select
import subprocess
import time

if __package__:
    from .kpw2_snapshot import compact
else:
    from kpw2_snapshot import compact

HERE = Path(__file__).resolve().parent
TOKEN = Path.home() / "Library/Application Support/Agent Screen/runtime/android/bridge-token"
KEY = Path.home() / ".ssh/kpw2_board_ed25519"
PIN = HERE / "kpw2_known_hosts"
if not PIN.is_file():
    PIN = HERE.parent / "state/kpw2_known_hosts"

# One SSH session. The reader announces visibility before each sample. No payload
# interpolation, shell evaluation, board API, persistent flash writes or cloud sync.
RECEIVER = r"""
set -eu
umask 077
tmp=$(mktemp /tmp/kpw-agent.XXXXXX)
trap 'rm -f "$tmp"' EXIT
while :; do
    if [ -f /tmp/kpw-agent-visible ]; then echo visible; else echo hidden; fi
    IFS= read -r line || break
    if [ -f /tmp/kpw-agent-visible ] && [ -n "$line" ]; then
        printf '%s' "$line" > "$tmp"
        mv -f "$tmp" /tmp/kpw-agent.json
        tmp=$(mktemp /tmp/kpw-agent.XXXXXX)
    fi
done
"""


def private_host(host):
    address = ipaddress.IPv4Address(host)
    networks = ("192.168.0.0/16", "172.16.0.0/12", "10.0.0.0/8")
    if str(address) != host or not any(address in ipaddress.ip_network(net) for net in networks):
        raise ValueError("KPW2_HOST must be a private LAN IPv4 address")
    return str(address)


def ssh_args(host, *, background=False):
    address = private_host(host)
    return [
        "/usr/bin/ssh", "-F", "/dev/null", "-i", str(KEY), "-p", "2222",
        *(["-T", "-o", "BatchMode=yes"] if background else []),
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", "UserKnownHostsFile=" + '"' + str(PIN) + '"',
        "-o", "HostKeyAlias=kpw2-board", "-o", "ConnectTimeout=6",
        "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2",
        "root@" + address,
    ]


def ssh(host):
    return ssh_args(host, background=True) + [RECEIVER]


def sample():
    # http.client uses neither environment proxies nor automatic redirects.
    client = http.client.HTTPConnection("127.0.0.1", 18404, timeout=6)
    try:
        token = TOKEN.read_text().strip()
        if not token:
            raise ValueError("Missing bridge token")
        client.request("GET", "/v1/status", headers={"Authorization": "Bearer " + token})
        response = client.getresponse()
        if response.status != 200:
            raise ValueError("Bridge unavailable")
        status = json.loads(response.read(1024 * 1024))
        if not isinstance(status, dict) or status.get("fixture") is not False:
            raise ValueError("Expected live status")
        return compact(status)
    except (OSError, ValueError, http.client.HTTPException):
        return {"mode": "offline", "pages": []}
    finally:
        client.close()


def frame(snapshot, previous, same_minute):
    # Freeze graphs and cumulative statistics for one minute. Update tasks and
    # privacy transitions on the next check, even when the clock has not ticked.
    if same_minute and previous and snapshot["mode"] == previous["mode"]:
        for key in ("metrics", "stats"):
            if key in snapshot and key in previous:
                snapshot[key] = previous[key]
    return json.dumps(snapshot, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode() + b"\n"


def stream(child):
    previous, minute = None, None
    while select.select([child.stdout], [], [], 20)[0]:
        reply = child.stdout.readline(16)
        if reply == b"visible\n":
            data = sample()
            now = int(time.time()) // 60
            message = frame(data, previous, now == minute)
            previous, minute = data, now
        elif reply == b"hidden\n":
            previous, message = None, b"\n"
        else:
            break
        child.stdin.write(message)
        child.stdin.flush()
        time.sleep(5)


def connect(command):
    # The buffered pipe is flushed again in Popen.__exit__ on Python 3.9.
    # A disconnect can raise EPIPE both in stream() and while leaving 'with'.
    try:
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            try:
                stream(child)
            finally:
                child.terminate()
    except (BrokenPipeError, ConnectionResetError):
        pass


def main():
    try:
        command = ssh(os.environ.get("KPW2_HOST", ""))
    except ValueError:
        raise SystemExit("Set KPW2_HOST to the Kindle's private LAN IPv4 address") from None
    retry = 3
    while True:
        started = time.monotonic()
        connect(command)
        retry = 3 if time.monotonic() - started > 30 else min(30, retry * 2)
        time.sleep(retry)


if __name__ == "__main__":
    main()
