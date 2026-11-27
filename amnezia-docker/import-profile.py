#!/usr/bin/env python3
"""Install a local AmneziaWG profile without placing credentials in the project."""

import base64
import configparser
import ipaddress
import json
import os
import re
import sys
import tempfile
import zlib
from pathlib import Path


def validate_key(value):
    if len(base64.b64decode(value, validate=True)) != 32:
        raise ValueError("Invalid AmneziaWG profile key")


def validate_profile(profile):
    interfaces = []
    peers = []
    for section in re.split(r"(?m)(?=^[ \t]*\[)", profile):
        config = configparser.ConfigParser(interpolation=None, delimiters=("=",),
                                           inline_comment_prefixes=("#", ";"))
        config.read_string(section)
        if "Interface" in config:
            interfaces.append(config["Interface"])
        if "Peer" in config:
            peers.append(config["Peer"])

    if len(interfaces) != 1 or not peers:
        raise ValueError("Expected an interface and at least one peer")
    interface = interfaces[0]
    validate_key(interface["PrivateKey"])
    for address in interface["Address"].split(","):
        ipaddress.ip_interface(address.strip())
    for address in interface["DNS"].split(","):
        ipaddress.ip_address(address.strip())

    has_default = False
    for peer in peers:
        validate_key(peer["PublicKey"])
        if peer.get("PresharedKey"):
            validate_key(peer["PresharedKey"])
        endpoint = re.fullmatch(r"(\[[^\]]+\]|[A-Za-z0-9._-]+):([0-9]+)", peer.get("Endpoint", ""))
        if endpoint:
            host, port = endpoint.groups()
            if not 1 <= int(port) <= 65535:
                raise ValueError("Invalid endpoint port")
            if host.startswith("["):
                ipaddress.IPv6Address(host[1:-1])
        elif "Endpoint" in peer:
            raise ValueError("Invalid peer endpoint")
        networks = [ipaddress.ip_network(value.strip(), strict=False)
                    for value in peer.get("AllowedIPs", "").split(",") if value.strip()]
        if endpoint and ipaddress.IPv4Network("0.0.0.0/0") in networks:
            has_default = True
    if not has_default:
        raise ValueError("Expected a peer with an endpoint and a full IPv4 route")


def read_profile(path):
    data = path.read_bytes().strip()
    if data.startswith(b"vpn://"):
        key = data[6:]
        packed = base64.urlsafe_b64decode(key + b"=" * (-len(key) % 4))
        exported = json.loads(zlib.decompress(packed[4:]))
        container = next(item for item in exported["containers"]
                         if item["container"] == exported["defaultContainer"])
        profile = json.loads(container["awg"]["last_config"])["config"]
        for placeholder, field in (("$PRIMARY_DNS", "dns1"), ("$SECONDARY_DNS", "dns2")):
            if placeholder in profile:
                profile = profile.replace(placeholder, str(ipaddress.ip_address(exported[field])))
        data = profile.encode()
    profile = data.decode("utf-8-sig")
    validate_profile(profile)
    return profile.strip() + "\n"


def main():
    source, target = map(Path, sys.argv[1:])
    check_only = source == Path("--check")
    try:
        profile = read_profile(target if check_only else source)
    except (OSError, ValueError, TypeError, KeyError, StopIteration, configparser.Error, zlib.error):
        sys.exit("Could not validate the AmneziaWG profile. Check its addresses, keys, DNS, endpoint, and full IPv4 route.")
    if check_only:
        return
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, delete=False) as output:
        output.write(profile)
    try:
        os.replace(output.name, target)
    finally:
        Path(output.name).unlink(missing_ok=True)


if __name__ == "__main__":
    main()
