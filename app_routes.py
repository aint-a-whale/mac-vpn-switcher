"""Persist the app list and manage app-specific proxy settings."""

import fcntl
import json
import os
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

from vpn_timezone import launch as launch_with_timezone


STATE_DIR = Path.home() / "Library/Application Support/vpn-app-guard"
STATE_FILE = STATE_DIR / "apps.json"
LAUNCHER_DIR = Path(__file__).with_name("launchers")
CURSOR_SETTINGS = Path.home() / "Library/Application Support/Cursor/User/settings.json"
GUARD_PROXY = "http://127.0.0.1:8877"
DOCKER_PROXY = "http://127.0.0.1:8888"
CURSOR_PROXY = {
    "http.proxy": GUARD_PROXY,
    "http.proxySupport": "override",
    "http.noProxy": ["localhost", "127.0.0.1", "::1", "10.*", "192.168.*",
                     *[f"172.{n}.*" for n in range(16, 32)]],
}
BUILTINS = {
    "claude": ("Claude", "com.anthropic.claudefordesktop"),
    "cursor": ("Cursor", "com.todesktop.230313mzl4w4u92"),
    "grok": ("Grok Bot", "com.anysphere.sand"),
}
SPECIAL_IDS = {bundle_id for _, bundle_id in BUILTINS.values()} | {
    "com.google.Chrome", "com.tdesktop.Telegram", "ru.keepcoder.Telegram",
}


def builtin_path(key):
    name, _ = BUILTINS[key]
    return Path("/Applications") / f"{name}.app"


def read_json(path, default):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def write_json(path, data):
    path = path.resolve()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(data, output, indent=4)
            output.write("\n")
            output.flush()
            os.fchmod(output.fileno(), mode)
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def load_state():
    return read_json(STATE_FILE, {"enabled": {}, "electron": {}})


def app_rows(state):
    for key, (name, _) in BUILTINS.items():
        yield dict(id=key, name=name, path=str(builtin_path(key)), kind=key,
                   enabled=state["enabled"].get(key, True))
    for key, app in sorted(state["electron"].items(), key=lambda item: item[1]["name"].casefold()):
        yield dict(id=key, kind="electron", **app)


def cursor_settings():
    try:
        data = read_json(CURSOR_SETTINGS, {})
    except ValueError as error:
        raise ValueError("Cursor settings must be valid JSON before changing its proxy.") from error
    if not isinstance(data, dict):
        raise ValueError("Cursor settings must contain a JSON object.")
    return data


def configure_cursor(state, enabled):
    if enabled and not builtin_path("cursor").is_dir():
        return
    data = cursor_settings()
    managed = all(data.get(key) == value for key, value in CURSOR_PROXY.items())
    legacy_proxy = data.get("http.proxy") == GUARD_PROXY
    if enabled:
        if "cursor_previous" not in state:
            # Older installs already applied these settings without keeping a snapshot.
            state["cursor_previous"] = {
                key: data[key] for key, value in CURSOR_PROXY.items()
                if key in data and (not legacy_proxy or data[key] != value)
            }
            write_json(STATE_FILE, state)
        if not managed:
            data.update(CURSOR_PROXY)
            write_json(CURSOR_SETTINGS, data)
        return

    if "cursor_previous" in state or legacy_proxy:
        previous = state.get("cursor_previous", {})
        original = data.copy()
        for key, value in CURSOR_PROXY.items():
            if data.get(key) != value:
                continue
            if key in previous:
                data[key] = previous[key]
            else:
                data.pop(key, None)
        if original != data:
            write_json(CURSOR_SETTINGS, data)
        state.pop("cursor_previous", None)


def bundle_info(path):
    with (path / "Contents/Info.plist").open("rb") as info:
        bundle = plistlib.load(info)
    bundle_id = bundle.get("CFBundleIdentifier")
    executable = bundle.get("CFBundleExecutable")
    if (not isinstance(bundle_id, str) or not re.fullmatch(r"[\w.-]+", bundle_id)
            or not isinstance(executable, str) or not executable or Path(executable).name != executable):
        raise ValueError("This app bundle is missing its identifier or executable.")
    main_bin = path / "Contents/MacOS" / executable
    if not main_bin.is_file():
        raise ValueError("The selected app’s executable could not be found.")
    return bundle_id, str(main_bin)


def add_electron(state, selection):
    path = Path(selection).resolve()
    if path.suffix.lower() != ".app" or any(character in str(path) for character in "\r\n"):
        raise ValueError("Choose a macOS app bundle.")
    bundle_id, _ = bundle_info(path)
    if bundle_id in SPECIAL_IDS or bundle_id in state["electron"]:
        raise ValueError("This app already has a row in the Apps via Amnezia list.")
    if not (path / "Contents/Frameworks/Electron Framework.framework").is_dir():
        raise ValueError("Adding apps supports Electron. For apps with their own proxy settings, use the app’s proxy controls.")
    state["electron"][bundle_id] = dict(path=str(path), name=path.stem, enabled=True)


def electron_launch(path):
    no_proxy = "localhost,127.0.0.1,::1,.local"
    return ["/usr/bin/open", "-a", path,
            "--env", f"HTTP_PROXY={DOCKER_PROXY}", "--env", f"http_proxy={DOCKER_PROXY}",
            "--env", f"HTTPS_PROXY={DOCKER_PROXY}", "--env", f"https_proxy={DOCKER_PROXY}",
            "--env", f"NO_PROXY={no_proxy}", "--env", f"no_proxy={no_proxy}",
            "--env", "NODE_USE_ENV_PROXY=1",
            "--args", f"--proxy-server={DOCKER_PROXY}", "--disable-quic",
            "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"]


def main_processes(processes, main_bin):
    for line in processes.splitlines():
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        pid, command = parts
        if pid.isdigit() and (command == main_bin or command.startswith(main_bin + " ")):
            flags = command[len(main_bin):].split()
            if not any(flag.startswith("--type=") for flag in flags):
                yield int(pid), flags


def process_snapshot():
    return subprocess.check_output(["/bin/ps", "-xww", "-o", "pid=,args="], text=True)


def open_app(app, use_default=False):
    if not app["enabled"]:
        raise ValueError("Turn on the Amnezia switch for this app first.")
    path = app["path"]
    if not Path(path).is_dir():
        raise ValueError(f"Install {app['name']} before opening it through Amnezia.")
    kind = app["kind"]
    if use_default:
        if kind != "electron":
            raise ValueError("Default launch routing is available for manually added Electron apps.")
        _, main_bin = bundle_info(Path(path))
        if any(f"--proxy-server={DOCKER_PROXY}" in flags for _, flags in main_processes(process_snapshot(), main_bin)):
            raise ValueError(f"Quit {app['name']} with ⌘Q, then open it here again to use its default network settings.")
        command = ["/usr/bin/open", "-a", path]
    elif kind == "cursor":
        if cursor_settings().get("http.proxy") != GUARD_PROXY:
            raise ValueError("Turn Cursor’s Amnezia switch off and back on to apply its proxy settings.")
        command = ["/usr/bin/open", "-a", path]
    else:
        _, main_bin = bundle_info(Path(path))
        proxy = GUARD_PROXY if kind == "claude" else DOCKER_PROXY
        if any(f"--proxy-server={proxy}" not in flags for _, flags in main_processes(process_snapshot(), main_bin)):
            raise ValueError(f"Quit {app['name']} with ⌘Q, then open it here again to apply its proxy.")
        launchers = {"claude": "open-claude.sh", "grok": "open-grok-bot.sh"}
        command = (["/bin/bash", str(LAUNCHER_DIR / launchers[kind])]
                   if kind in launchers else electron_launch(path))
    if kind == "claude":
        # Its launcher also sets the process environment.
        subprocess.run(command, check=True)
    else:
        launch_with_timezone(path, command)


def app_status(state):
    processes = process_snapshot()
    for app in app_rows(state):
        kind = app["kind"]
        name = app["name"].lower()
        if not Path(app["path"]).is_dir():
            status = "app unavailable"
        elif kind == "cursor":
            try:
                configured = cursor_settings().get("http.proxy") == GUARD_PROXY
                status = f"routed via {GUARD_PROXY}" if configured else "not configured"
            except (OSError, ValueError):
                status = "proxy settings unavailable"
        else:
            proxy = GUARD_PROXY if kind == "claude" else DOCKER_PROXY
            try:
                _, main_bin = bundle_info(Path(app["path"]))
            except (OSError, ValueError, plistlib.InvalidFileException):
                print(f"{name}: app unavailable")
                continue
            reports = list(main_processes(processes, main_bin))
            if any(f"--proxy-server={proxy}" in flags for _, flags in reports):
                status = f"running via {proxy}"
            else:
                status = "running without proxy" if reports else "not running"
        if not app["enabled"]:
            status += " (Amnezia disabled for this app)"
        print(f"{name}: {status}")


def main(command="list", *args):
    if command == "list":
        print(json.dumps(list(app_rows(load_state()))))
        return
    if command == "status":
        app_status(load_state())
        return
    if command in ("open", "open-default") and len(args) == 1:
        app = next((entry for entry in app_rows(load_state()) if entry["id"] == args[0]), None)
        if app is None:
            raise KeyError(args[0])
        open_app(app, use_default=command == "open-default")
        return

    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE_DIR / "apps.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = load_state()
        if command == "set" and len(args) == 2 and args[1] in ("on", "off"):
            key, value = args
            enabled = value == "on"
            if key == "cursor":
                configure_cursor(state, enabled)
            if key in BUILTINS:
                state["enabled"][key] = enabled
            else:
                state["electron"][key]["enabled"] = enabled
        elif command == "add" and len(args) == 1:
            add_electron(state, args[0])
        elif command == "remove" and len(args) == 1:
            del state["electron"][args[0]]
        elif command == "install-cursor" and not args:
            if not state["enabled"].get("cursor", True):
                return
            configure_cursor(state, True)
        elif command == "restore-cursor" and not args:
            configure_cursor(state, False)
        else:
            raise ValueError("Unknown app settings command.")
        write_json(STATE_FILE, state)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except KeyError:
        sys.exit("That app is no longer in the Apps via Amnezia list.")
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        sys.exit(str(error))
