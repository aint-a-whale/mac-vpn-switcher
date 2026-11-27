"""Manage the optional VPN time zone and tell launchd when a selected app is open."""

import json
import os
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path


STATE = Path.home() / "Library/Application Support/Amnezia Switcher"
DEFAULT_ZONE = "Europe/Stockholm"
CLAUDE = "/Applications/Claude.app"
CONFIG_FILE = "vpn-timezone.json"
REQUEST_FILE = "vpn-timezone-launch.json"


def validate_zone(zone):
    if not re.fullmatch(r"[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*", zone) or not (
        Path("/var/db/timezone/zoneinfo") / zone
    ).is_file():
        raise ValueError("Enter a valid IANA time zone, such as Europe/Stockholm.")
    return zone


def read_json(path, uid):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None, 0
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != uid or info.st_size > 65536:
            raise ValueError("Invalid VPN time-zone settings file.")
        data = json.loads(source.read(65537))
    if not isinstance(data, dict):
        raise ValueError("VPN time-zone settings must be a JSON object.")
    return data, info.st_mtime


def write_json(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(data, output)
            output.flush()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def app_record(path):
    path = Path(path).resolve()
    with (path / "Contents/Info.plist").open("rb") as info:
        bundle = plistlib.load(info)
    executable = bundle.get("CFBundleExecutable", "")
    if path.suffix.lower() != ".app" or not executable or Path(executable).name != executable:
        raise ValueError("Choose a valid macOS app.")
    binary = path / "Contents/MacOS" / executable
    if not binary.is_file():
        raise ValueError(f"The executable for {path.stem} is missing.")
    return {"name": path.stem, "path": str(path), "executable": str(binary)}


def save_settings(settings):
    zone = validate_zone(settings["zone"])
    if not isinstance(settings["enabled"], bool) or len(settings["apps"]) > 50:
        raise ValueError("Choose up to 50 apps for VPN time-zone switching.")
    installed = [app_record(app["path"]) for app in settings["apps"] if Path(app["path"]).is_dir()]
    write_json(STATE / CONFIG_FILE, {"zone": zone, "apps": installed, "enabled": settings["enabled"]})


def active_zone(state, uid):
    try:
        settings, _ = read_json(state / CONFIG_FILE, uid)
        if not settings or settings.get("enabled") is not True:
            return ""
        zone = validate_zone(settings["zone"])
        executables = {app["executable"] for app in settings["apps"]}
        request, requested_at = read_json(state / REQUEST_FILE, uid)
    except (OSError, ValueError, KeyError, TypeError):
        return ""
    requested = request.get("executable") if request else None
    if isinstance(requested, str) and requested in executables and 0 <= time.time() - requested_at <= 12:
        return zone
    if executables:
        running = subprocess.check_output(["/bin/ps", "-ax", "-o", "uid=,comm="], text=True)
        for row in running.splitlines():
            fields = row.split(None, 1)
            if len(fields) == 2 and fields[0] == str(uid) and fields[1] in executables:
                return zone
    return ""


def prepare_launch(path, settings):
    if not settings:
        # An earlier installed helper used these Claude-specific signal files.
        if path == CLAUDE and (STATE / "claude-timezone-enabled").is_file():
            (STATE / "claude-timezone-launch").touch()
            wait_for_zone(DEFAULT_ZONE)
            return DEFAULT_ZONE
        return ""
    zone = validate_zone(settings["zone"])
    executable = next((app["executable"] for app in settings["apps"] if app["path"] == path), None)
    if settings["enabled"] and executable:
        write_json(STATE / REQUEST_FILE, {"executable": executable, "app": path})
        wait_for_zone(zone)
        return zone
    return ""


def wait_for_zone(zone):
    for _ in range(16):
        try:
            if os.readlink("/etc/localtime").endswith(f"/zoneinfo/{zone}"):
                return
        except FileNotFoundError:
            # macOS replaces this symlink during a time-zone change.
            pass
        time.sleep(0.5)
    raise ValueError(f"The Mac did not switch to {zone}. Check the VPN time-zone helper.")


def clear_launch(path):
    if path == CLAUDE:
        (STATE / "claude-timezone-launch").unlink(missing_ok=True)
    request, _ = read_json(STATE / REQUEST_FILE, os.getuid())
    if request and request.get("app") == path:
        (STATE / REQUEST_FILE).unlink(missing_ok=True)


def launch(path, command):
    settings, _ = read_json(STATE / CONFIG_FILE, os.getuid())
    try:
        prepare_launch(path, settings)
        subprocess.run(command, check=True)
    finally:
        clear_launch(path)


def main(action, *args):
    if action == "desired":
        print(active_zone(Path(args[0]), int(args[1])))
        return
    if action == "validate":
        validate_zone(args[0])
        return
    if action == "launch":
        launch(args[0], args[1:])
        return
    if action == "clear-launch":
        clear_launch(args[0])
        return
    settings, _ = read_json(STATE / CONFIG_FILE, os.getuid())
    if action == "settings":
        print(json.dumps(settings or {"zone": DEFAULT_ZONE, "apps": [], "enabled": False}))
    elif action == "save":
        save_settings(json.loads(args[0]))
    elif action == "initialize":
        if settings is None:
            apps = [{"path": CLAUDE}] if Path(CLAUDE).is_dir() else []
            save_settings({"zone": args[0] or DEFAULT_ZONE, "apps": apps, "enabled": True})
        elif args[0]:
            settings["zone"] = validate_zone(args[0])
            write_json(STATE / CONFIG_FILE, settings)
    elif action == "disable":
        if settings:
            settings["enabled"] = False
            write_json(STATE / CONFIG_FILE, settings)
    elif action == "prepare":
        print(prepare_launch(args[0], settings))
    else:
        raise ValueError("Unknown VPN time-zone command.")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        sys.exit(str(error))
