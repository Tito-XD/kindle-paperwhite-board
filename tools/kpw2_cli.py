"""Local KPW2 shell helpers. The HTTP token stays out of process arguments."""

import http.client
import json
import os
from pathlib import Path
import sys

if __package__:
    from .kpw2_ink import private_host, ssh_args
else:
    from kpw2_ink import private_host, ssh_args


def push(host, text, priority):
    host = private_host(host)
    path = Path(os.environ.get("KPW2_TOKEN_FILE", "~/.config/kpw2-board/token")).expanduser()
    token = path.read_text(encoding="ascii").strip()
    if not token or not token.isprintable() or " " in token:
        raise ValueError("Expected a single token")
    body = json.dumps({"text": text, "priority": priority}, ensure_ascii=False).encode()
    # Plain LAN HTTP only. Do not follow redirects or use environment proxies.
    client = http.client.HTTPConnection(host, 8787, timeout=15)
    try:
        client.request("POST", "/api/v1/message", body, {
            "Authorization": "Bearer " + token, "Content-Type": "application/json",
        })
        response = client.getresponse()
        if not 200 <= response.status < 300:
            raise SystemExit(f"KPW2 returned HTTP {response.status}")
        result = json.loads(response.read(1024 * 1024))
        if not isinstance(result, dict) or not isinstance(result.get("memo"), dict):
            raise ValueError("Unexpected KPW2 response")
        memo = {k: result["memo"].get(k) for k in ("id", "text", "priority")}
        return {"ok": result.get("ok"), "memo": memo}
    finally:
        client.close()


def main(args):
    if not args or args[0] not in ("ssh", "push"):
        raise SystemExit("Use kpw2-ssh.sh or kpw2-push.sh")
    if args[0] == "push" and (len(args) not in (2, 3) or len(args) == 3 and args[2] not in ("0", "1", "2")):
        raise SystemExit('Usage: kpw2-push.sh "memo text" [priority: 0|1|2]')
    try:
        host = private_host(os.environ.get("KPW2_HOST", ""))
    except ValueError:
        raise SystemExit("Set KPW2_HOST to the Kindle's private LAN IPv4 address") from None
    if args[0] == "ssh":
        command = ssh_args(host) + args[1:]
        return os.execv(command[0], command)
    try:
        result = push(host, args[1], int(args[2]) if len(args) == 3 else 0)
    except FileNotFoundError:
        raise SystemExit("Configure ~/.config/kpw2-board/token or KPW2_TOKEN_FILE") from None
    except (OSError, ValueError, http.client.HTTPException):
        raise SystemExit("KPW2 memo failed. Check the token file, LAN address and board service.") from None
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1:])
