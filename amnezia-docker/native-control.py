"""Coordinate the Docker tunnel with the native macOS AmneziaWG daemon."""

import ctypes
import fcntl
import ipaddress
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path


NATIVE_APP = Path("/Applications/AmneziaVPN.app")
NATIVE_EXECUTABLE = NATIVE_APP / "Contents/MacOS/AmneziaVPN"
NATIVE_SETTINGS = "org.amneziavpn.AmneziaVPN"
NATIVE_SOCKET = "/var/run/amneziavpn/daemon.socket"
AWG_MARKER = Path("/var/run/amneziawg/amn0.name")
NATIVE_CONNECTED = 20
PEER_ENDPOINT = re.compile(r"^\s*Endpoint\s*=\s*([A-Za-z0-9._-]+):(\d+)\s*(?:[#;].*)?$", re.I)


def read_native_status(connection, responses):
    connection.sendall(b'{"type":"status"}\n')
    for _ in range(8):
        line = responses.readline(8192)
        if not line:
            break
        response = json.loads(line)
        if isinstance(response, dict) and response.get("type") == "status" and isinstance(response.get("connected"), bool):
            return response["connected"]
    raise RuntimeError("Native Amnezia did not return its tunnel status.")


def native_is_active(disconnect=False):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(3)
        try:
            connection.connect(NATIVE_SOCKET)
        except (FileNotFoundError, ConnectionRefusedError):
            if not AWG_MARKER.exists():
                return False
            raise RuntimeError("The native Amnezia control socket is unavailable.") from None

        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        getpeereid = ctypes.CDLL(None).getpeereid
        if getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid)) or uid.value != 0:
            raise RuntimeError("Could not verify the native Amnezia daemon.")

        with connection.makefile("rb") as responses:
            active = read_native_status(connection, responses)
            if active and disconnect:
                connection.sendall(b'{"type":"deactivate"}\n')
                if read_native_status(connection, responses):
                    raise RuntimeError("Native Amnezia is still active. Disconnect it in the app and try again.")
                return False
            return active


def docker_is_available(socket_path):
    if not socket_path:
        return False
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(2)
        try:
            connection.connect(socket_path)
        except (FileNotFoundError, ConnectionRefusedError):
            return False
        return True


def run_profile_compose(compose, arguments):
    # Resolve on macOS so Docker does not have to bootstrap its DNS during a VPN handoff.
    hosts = {}
    in_peer = False
    for line in Path(os.environ["AMNEZIA_PROFILE"]).read_text(encoding="utf-8-sig").splitlines():
        if line.lstrip().startswith("["):
            in_peer = line.split("]", 1)[0].strip().lower() == "[peer"
        endpoint = PEER_ENDPOINT.fullmatch(line) if in_peer else None
        if endpoint is None:
            continue
        hostname, port = endpoint[1].lower(), int(endpoint[2])
        if hostname in hosts:
            continue
        try:
            ipaddress.ip_address(hostname)
        except ValueError:
            try:
                addresses = socket.getaddrinfo(hostname, port, type=socket.SOCK_DGRAM)
            except socket.gaierror:
                raise RuntimeError(
                    f"macOS could not resolve the Amnezia server {hostname}. Check DNS and try Docker again."
                ) from None
            # Docker Desktop's bridge normally has IPv4 egress.
            address = next((entry for entry in addresses if entry[0] == socket.AF_INET), addresses[0])
            hosts[hostname] = address[4][0]

    if hosts:
        override = {"services": {"amnezia": {"extra_hosts": hosts}}}
        subprocess.run([*compose, "--file", "-", *arguments], input=json.dumps(override), text=True, check=True)
    else:
        subprocess.run([*compose, *arguments], check=True)


def native_auto_connect_enabled():
    preference = subprocess.run(
        ["/usr/bin/defaults", "read", NATIVE_SETTINGS, "Conf.autoConnect"],
        capture_output=True, text=True, timeout=5,
    )
    return preference.returncode == 0 and preference.stdout.strip().lower() in ("1", "true", "yes")


def native_app_processes():
    # Match the GUI executable, excluding AmneziaVPN-service and other users' processes.
    pattern = "^" + str(NATIVE_EXECUTABLE).replace(".", "[.]") + "([[:space:]]|$)"
    result = subprocess.run(["/usr/bin/pgrep", "-f", "-U", str(os.getuid()), pattern],
                            capture_output=True, text=True, timeout=5)
    if result.returncode not in (0, 1):
        result.check_returncode()
    return [int(pid) for pid in result.stdout.split()]


def quit_native_app():
    for pid in native_app_processes():
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            continue
    deadline = time.monotonic() + 6
    while native_app_processes():
        if time.monotonic() >= deadline:
            raise RuntimeError("AmneziaVPN did not quit. Quit it from its menu and retry Native.")
        time.sleep(0.2)


def open_native(auto_connect):
    if auto_connect:
        # AmneziaVPN applies its Auto connect preference on a fresh app launch.
        quit_native_app()
    subprocess.run(["/usr/bin/open", "-g", "-j", "-a", str(NATIVE_APP)], check=True, timeout=10)
    if not auto_connect:
        return
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        if AWG_MARKER.exists() and native_is_active():
            return
        time.sleep(0.5)
    raise RuntimeError("Native AmneziaWG did not connect. Check the selected profile and connection status in AmneziaVPN.")


def main():
    state_dir, action, docker_socket, *compose = sys.argv[1:]
    if action == "native-status":
        print("Connected" if AWG_MARKER.exists() and native_is_active() else "Disconnected")
        return
    if action == "check-native":
        return NATIVE_CONNECTED if native_is_active() else 0
    if action == "validate-docker-profile":
        run_profile_compose(compose, ["run", "--rm", "--no-deps", "-T", "amnezia", "--configtest"])
        return

    state_dir = Path(state_dir)
    state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state_dir / "switch.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action in ("connect", "connect-for-app"):
            if action == "connect":
                native_is_active(disconnect=True)
            elif native_is_active():
                return NATIVE_CONNECTED
            # The importer replaces the profile file. Recreate its bind mount on startup.
            run_profile_compose(compose, ["up", "-d", "--force-recreate"])
        elif action == "disconnect-native":
            native_is_active(disconnect=True)
        elif action == "disconnect":
            subprocess.run([*compose, "stop", "amnezia"], check=True)
        elif action in ("off", "open-native"):
            if action == "open-native" and not NATIVE_EXECUTABLE.is_file():
                raise RuntimeError(f"Native Amnezia is missing from {NATIVE_APP}.")
            auto_connect = action == "open-native" and native_auto_connect_enabled()
            if docker_is_available(docker_socket):
                subprocess.run([*compose, "stop", "--timeout", "2", "amnezia"], check=True, timeout=20)
            if action == "off":
                native_is_active(disconnect=True)
            elif not native_is_active():
                open_native(auto_connect)
        elif action == "watch-native" and AWG_MARKER.exists() and native_is_active() and docker_is_available(docker_socket):
            running = subprocess.check_output([*compose, "ps", "--quiet", "--status", "running", "amnezia"], timeout=5)
            if running:
                subprocess.run([*compose, "stop", "--timeout", "2", "amnezia"], check=True, timeout=20)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
