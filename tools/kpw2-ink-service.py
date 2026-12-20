#!/usr/bin/python3
"""Install, stop until next login, or remove the current user's KPW2 sender."""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

from kpw2_ink import private_host


LABEL = "cafe.tito.kpw2-ink"
FILES = ("tools/kpw2_ink.py", "tools/kpw2_snapshot.py", "state/kpw2_known_hosts")


def launchctl(*args, check=True):
    return subprocess.run(["/bin/launchctl", *args], check=check, stdout=subprocess.DEVNULL,
                          stderr=None if check else subprocess.DEVNULL).returncode


def replace(path, data):
    if data is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.close()
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def manage(action, host):
    library = Path.home() / "Library"
    folder = library / "Application Support/Tito KPW Board/ink"
    plist = library / "LaunchAgents" / (LABEL + ".plist")
    files = {folder / Path(name).name: name for name in FILES}
    args = ["/usr/bin/python3", "-B", str(folder / "kpw2_ink.py")]
    domain = f"gui/{os.getuid()}"
    service = f"{domain}/{LABEL}"

    for path in (folder.parent, folder, plist, *files):
        if path.is_symlink():
            raise ValueError(f"refusing to manage symlink {path}")
    if plist.exists():
        existing = plistlib.loads(plist.read_bytes())
        if not isinstance(existing, dict) or existing.get("Label") != LABEL or existing.get("ProgramArguments") != args:
            raise ValueError(f"unrecognized LaunchAgent {plist}")
    elif action != "install":
        return

    running = launchctl("print", service, check=False) == 0
    if action != "install":
        if running:
            launchctl("bootout", service)
        if action == "uninstall":
            for path in (*files, plist):
                path.unlink(missing_ok=True)
            if folder.is_dir() and not any(folder.iterdir()):
                folder.rmdir()
        return

    if not plist.exists() and (running or any(path.exists() for path in files)):
        raise ValueError("refusing to overwrite an unmanaged KPW2 sender")
    root = Path(__file__).resolve().parents[1]
    # Read all sources before interrupting an existing sender. Never stage keys or tokens.
    desired = {}
    for path, name in files.items():
        source = root / name
        if source.is_symlink() or not source.is_file() or not source.stat().st_size:
            raise ValueError(f"missing or invalid {name}")
        desired[path] = source.read_bytes()
    desired[plist] = plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": args,
        "EnvironmentVariables": {"KPW2_HOST": host},
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 20,
        "StandardOutPath": "/dev/null",
        "StandardErrorPath": "/dev/null",
    })
    old = {path: path.read_bytes() if path.exists() else None for path in desired}
    if running:
        if old == desired:
            return
        launchctl("bootout", service)
    changed = []
    try:
        for path, data in desired.items():
            if old[path] != data:
                replace(path, data)
                changed.append(path)
        launchctl("bootstrap", domain, str(plist))
    except (OSError, subprocess.CalledProcessError):
        for path in reversed(changed):
            replace(path, old[path])
        if running:
            launchctl("bootstrap", domain, str(plist))
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "stop", "uninstall"))
    parser.add_argument("--host", type=private_host, help="KPW2 private LAN IPv4 address for install")
    options = parser.parse_args()
    if options.action == "install" and not options.host:
        parser.error("install requires --host with the Kindle's private LAN IPv4 address")
    try:
        manage(options.action, options.host)
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{LABEL}: {error}\n")


if __name__ == "__main__":
    main()
