"""Coordinate the Docker tunnel with the native macOS AmneziaWG daemon."""

import ctypes
import fcntl
import json
import socket
import subprocess
import sys
from pathlib import Path


NATIVE_APP = Path("/Applications/AmneziaVPN.app")
NATIVE_SOCKET = "/var/run/amneziavpn/daemon.socket"
AWG_MARKER = Path("/var/run/amneziawg/amn0.name")
NATIVE_CONNECTED = 20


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


def main():
    state_dir, action, docker_socket, *compose = sys.argv[1:]
    if action == "native-status":
        print("Connected" if AWG_MARKER.exists() and native_is_active() else "Disconnected")
        return
    if action == "check-native":
        return NATIVE_CONNECTED if native_is_active() else 0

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
            subprocess.run([*compose, "up", "-d", "--force-recreate"], check=True)
        elif action == "disconnect-native":
            native_is_active(disconnect=True)
        elif action == "disconnect":
            subprocess.run([*compose, "stop", "amnezia"], check=True)
        elif action in ("off", "open-native"):
            if action == "open-native" and not NATIVE_APP.is_dir():
                raise RuntimeError(f"Native Amnezia is missing from {NATIVE_APP}.")
            if docker_is_available(docker_socket):
                subprocess.run([*compose, "stop", "--timeout", "2", "amnezia"], check=True, timeout=20)
            if action == "off":
                native_is_active(disconnect=True)
            else:
                subprocess.run(["/usr/bin/open", "-a", str(NATIVE_APP)], check=True, timeout=10)
        elif action == "watch-native" and AWG_MARKER.exists() and native_is_active() and docker_is_available(docker_socket):
            running = subprocess.check_output([*compose, "ps", "--quiet", "--status", "running", "amnezia"], timeout=5)
            if running:
                subprocess.run([*compose, "stop", "--timeout", "2", "amnezia"], check=True, timeout=20)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
