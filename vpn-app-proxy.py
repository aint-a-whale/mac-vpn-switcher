#!/usr/bin/env python3
"""Local HTTP/HTTPS proxy for Cursor and Claude with native and Docker backends.

- Binds all public outbound connections to the configured AmneziaWG interface
  via macOS IP_BOUND_IF / IPV6_BOUND_IF so packets can never fall back to Wi-Fi/LAN.
- Monitors the tunnel every 1.5s: as soon as Amnezia disconnects, marks the
  proxy offline and drops open sockets immediately (apps stay open and behave
  as if internet was unplugged; zero DNS lookups while VPN is down).
- Relaunches Claude and Grok Bot with their proxy settings after a normal launch.
  Grok Bot uses the Docker HTTP proxy directly.
"""

import ipaddress
import os
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path
from plistlib import InvalidFileException

from app_routes import DOCKER_PROXY as DOCKER_PROXY_URL
from app_routes import bundle_info, load_state, main_processes, process_snapshot

LISTEN = ("127.0.0.1", 8877)
PROXY_URL = f"http://{LISTEN[0]}:{LISTEN[1]}"

AWG_RUNTIME_DIR = Path("/var/run/amneziawg")
LAUNCHER_DIR = Path(__file__).parent

STATE_DIR = os.path.expanduser("~/Library/Application Support/vpn-app-guard")
DISABLED = os.path.join(STATE_DIR, "DISABLED")
DOCKER_BACKEND = os.path.join(STATE_DIR, "DOCKER_BACKEND")
DOCKER_PROXY = ("127.0.0.1", 8888)
POLL_SECONDS = 1.5

IP_BOUND_IF = 25
IPV6_BOUND_IF = 125

_state_lock = threading.Lock()
_sockets_lock = threading.Lock()
_active = set()
_state = {
    "iface": None,
    "initialized": False,
}
_last_relaunch = {}
_ignored_pids = {}


def log(message):
    print(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {message}", flush=True)


def notify(message):
    script = f'display notification "{message}" with title "Amnezia VPN"'
    subprocess.run(
        ["osascript", "-e", script],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def disabled():
    return os.path.exists(DISABLED)


def docker_backend():
    return os.path.isfile(DOCKER_BACKEND)


def tunnel_interface():
    # AmneziaWG records the kernel interface it created alongside its control socket.
    # The routing table can also contain utun interfaces belonging to WireGuard.
    name_file = AWG_RUNTIME_DIR / "amn0.name"
    try:
        name_info = name_file.lstat()
        if name_info.st_uid != 0 or not stat.S_ISREG(name_info.st_mode):
            return None
        iface = name_file.read_text(encoding="ascii").strip()
        if re.fullmatch(r"utun[0-9]+", iface) is None:
            return None
        socket_info = (AWG_RUNTIME_DIR / f"{iface}.sock").lstat()
        if socket_info.st_uid != 0 or not stat.S_ISSOCK(socket_info.st_mode):
            return None
        socket.if_nametoindex(iface)
    except (OSError, UnicodeError):
        return None
    return iface


def track(sock):
    with _sockets_lock:
        _active.add(sock)


def untrack(sock):
    with _sockets_lock:
        _active.discard(sock)


def drop_open_connections():
    with _sockets_lock:
        socks = list(_active)
        _active.clear()
    for sock in socks:
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            sock.close()
        except OSError:
            pass
    return len(socks)


def refresh_tunnel_state():
    iface = tunnel_interface()
    to_drop = False
    msg_log = None
    msg_notify = None

    with _state_lock:
        prev = _state["iface"]
        was_init = _state["initialized"]
        _state["iface"] = iface
        _state["initialized"] = True

        if not was_init:
            msg_log = f"initial tunnel state: {iface or 'down'}"
        elif prev != iface:
            if iface is None:
                to_drop = True
                msg_log = f"tunnel {prev} went down; dropping open connections"
                if not disabled():
                    msg_notify = "Amnezia disconnected — Cursor & Claude are offline."
            elif prev is None:
                msg_log = f"tunnel is up on {iface}"
                if not disabled():
                    msg_notify = "Amnezia connected — Cursor & Claude are back online."
            else:
                to_drop = True
                msg_log = f"tunnel switched {prev} -> {iface}; resetting open connections"

    if msg_log:
        log(msg_log)
    if to_drop and not disabled():
        drop_open_connections()
    if msg_notify:
        notify(msg_notify)
    return iface


def current_outbound_iface():
    """Return a utun interface name, 'DIRECT' when paused, or None when offline."""
    if disabled():
        return "DIRECT"
    return tunnel_interface()


def ensure_app_uses_proxy(processes, path, proxy_url, launch):
    try:
        bundle_id, main_bin = bundle_info(path)
    except (OSError, ValueError, InvalidFileException):
        return
    app = path.stem
    current = list(main_processes(processes, main_bin))
    ignored_pids = _ignored_pids.setdefault(bundle_id, set())
    ignored_pids.intersection_update(pid for pid, _ in current)
    unproxied_pids = []
    for pid, flags in current:
        if f"--proxy-server={proxy_url}" in flags:
            return
        if pid not in ignored_pids:
            unproxied_pids.append(pid)

    if not unproxied_pids:
        return

    now = time.monotonic()
    if now - _last_relaunch.get(bundle_id, float("-inf")) < 15.0:
        ignored_pids.update(unproxied_pids)
        log(f"skipping repeated {app} relaunch for pids {unproxied_pids}")
        return

    _last_relaunch[bundle_id] = now
    log(f"{app} started without VPN proxy (pid {unproxied_pids}); relaunching through {proxy_url}")

    subprocess.run(
        ["osascript", "-e", f'with timeout of 3 seconds\n tell application id "{bundle_id}" to quit\nend timeout'],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=5,
    )
    deadline = time.time() + 3.0
    while time.time() < deadline:
        alive = False
        for pid in unproxied_pids:
            try:
                os.kill(pid, 0)
                alive = True
            except OSError:
                pass
        if not alive:
            subprocess.run(launch, check=True)
            return
        time.sleep(0.2)

    for pid in unproxied_pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    time.sleep(0.4)

    subprocess.run(launch, check=True)


def monitor_loop():
    while True:
        try:
            if not docker_backend():
                refresh_tunnel_state()
            processes = process_snapshot()
            state = load_state()
            if state["enabled"].get("claude", True) and not disabled():
                ensure_app_uses_proxy(processes, Path("/Applications/Claude.app"), PROXY_URL,
                                      ["/bin/bash", str(LAUNCHER_DIR / "open-claude.sh")])
            if state["enabled"].get("grok", True):
                ensure_app_uses_proxy(processes, Path("/Applications/Grok Bot.app"), DOCKER_PROXY_URL,
                                      ["/bin/bash", str(LAUNCHER_DIR / "open-grok-bot.sh")])
        except Exception as error:
            log(f"monitor error: {error}")
        time.sleep(POLL_SECONDS)


def is_private_host(host):
    name = host.strip("[]").rstrip(".").lower()
    if name in {"localhost", "127.0.0.1", "::1"} or name.endswith(".local"):
        return True
    try:
        address = ipaddress.ip_address(name)
    except ValueError:
        return False
    return address.is_private or address.is_loopback or address.is_link_local


def dial(host, port, iface):
    families = (socket.AF_INET, socket.AF_INET6)
    last_error = None
    for family in families:
        try:
            infos = socket.getaddrinfo(host, port, family, socket.SOCK_STREAM)
        except socket.gaierror as error:
            last_error = error
            continue
        for _family, socktype, proto, _canon, address in infos:
            sock = socket.socket(_family, socktype, proto)
            sock.settimeout(15)
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                if iface != "DIRECT":
                    if tunnel_interface() != iface:
                        raise OSError("AmneziaWG interface changed during connection setup")
                    index = socket.if_nametoindex(iface)
                    if _family == socket.AF_INET:
                        sock.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, index)
                    else:
                        sock.setsockopt(socket.IPPROTO_IPV6, IPV6_BOUND_IF, index)
                sock.connect(address)
                sock.settimeout(None)
                return sock
            except OSError as error:
                last_error = error
                sock.close()
    if last_error is None:
        last_error = OSError(f"no address for {host}")
    raise last_error


def splice(client, remote):
    pair = (client, remote)
    for sock in pair:
        track(sock)
    sockets = [client, remote]
    try:
        while True:
            readable, _, errored = select.select(sockets, [], sockets, 60)
            if errored:
                break
            if not readable:
                # Idle stream: keep alive as long as VPN is still up (or host was private).
                if not disabled() and not docker_backend() and _state["iface"] is None:
                    break
                continue
            for sock in readable:
                other = remote if sock is client else client
                try:
                    data = sock.recv(65536)
                except OSError:
                    return
                if not data:
                    return
                try:
                    other.sendall(data)
                except OSError:
                    return
    finally:
        for sock in pair:
            untrack(sock)
            try:
                sock.close()
            except OSError:
                pass


def reject(client, status=b"503 Service Unavailable"):
    try:
        client.sendall(
            b"HTTP/1.1 "
            + status
            + b"\r\nContent-Length: 0\r\nConnection: close\r\nX-VPN-Guard: offline\r\n\r\n"
        )
    except OSError:
        pass
    client.close()


def read_headers(client):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = client.recv(4096)
        if not chunk:
            return None, None
        data += chunk
        if len(data) > 65536:
            return None, None
    head, rest = data.split(b"\r\n\r\n", 1)
    lines = head.decode("iso-8859-1", "replace").split("\r\n")
    return lines, rest


def split_host_port(target, default_port):
    if target.startswith("["):
        host, _, port = target[1:].partition("]:")
        return host, int(port or default_port)
    host, sep, port = target.rpartition(":")
    if not sep:
        return target, default_port
    return host, int(port)


def relay_via_docker(client, lines, rest):
    try:
        remote = socket.create_connection(DOCKER_PROXY, timeout=3)
    except OSError:
        reject(client)
        return

    with remote:
        request = "\r\n".join(lines).encode("iso-8859-1") + b"\r\n\r\n" + rest
        remote.sendall(request)
        remote.settimeout(None)
        splice(client, remote)


def handle(client):
    try:
        client.settimeout(30)
        lines, rest = read_headers(client)
        if not lines:
            client.close()
            return
        try:
            method, target, proto = lines[0].split(" ", 2)
        except ValueError:
            client.close()
            return

        if method.upper() == "CONNECT":
            host, port = split_host_port(target, 443)
            payload = rest
        else:
            without_scheme = target.split("://", 1)[-1]
            hostport, sep, path = without_scheme.partition("/")
            host, port = split_host_port(hostport, 80)
            path = "/" + path if sep else "/"
            rebuilt = [f"{method} {path} {proto}"]
            rebuilt.extend(line for line in lines[1:] if not line.lower().startswith("proxy-"))
            payload = ("\r\n".join(rebuilt) + "\r\n\r\n").encode("iso-8859-1") + rest

        client.settimeout(None)
        if is_private_host(host):
            iface = "DIRECT"
        elif not disabled() and docker_backend():
            relay_via_docker(client, lines, rest)
            return
        else:
            iface = current_outbound_iface()
            if iface is None:
                reject(client)
                return

        try:
            remote = dial(host, port, iface)
        except OSError as error:
            log(f"dial {host}:{port} via {iface} failed: {error}")
            reject(client, b"502 Bad Gateway")
            return

        if method.upper() == "CONNECT":
            client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            if payload:
                remote.sendall(payload)
        elif payload:
            remote.sendall(payload)
        splice(client, remote)
    except Exception as error:
        log(f"client error: {error}")
        try:
            client.close()
        except OSError:
            pass


def serve():
    if docker_backend():
        log(f"using Docker upstream at {DOCKER_PROXY[0]}:{DOCKER_PROXY[1]}")
    else:
        refresh_tunnel_state()
    threading.Thread(target=monitor_loop, daemon=True).start()

    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(LISTEN)
    server.listen(256)
    log(f"listening on {LISTEN[0]}:{LISTEN[1]}")
    while True:
        client, _addr = server.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


def check():
    iface = tunnel_interface()
    if not iface:
        print("vpn: down")
        return 1
    sock = dial("example.com", 443, iface)
    sock.close()
    print(f"vpn: up via {iface}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--interface":
        iface = tunnel_interface()
        if iface is None:
            sys.exit(1)
        print(iface)
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "--check":
        sys.exit(check())
    os.makedirs(STATE_DIR, exist_ok=True)
    serve()
