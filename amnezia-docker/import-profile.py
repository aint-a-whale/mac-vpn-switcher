#!/usr/bin/env python3
"""Install a local AmneziaWG profile without placing credentials in the project."""

import base64
import ipaddress
import json
import os
import re
import sys
import tempfile
import zlib
from pathlib import Path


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
    required = (r"\[Interface\]", r"\[Peer\]", r"PrivateKey\s*=.+",
                r"Endpoint\s*=.+", r"DNS\s*=.+", r"AllowedIPs\s*=.*0\.0\.0\.0/0")
    if not all(re.search(rf"(?im)^\s*{field}", profile) for field in required):
        raise ValueError("Expected a native AmneziaWG peer with DNS and a full IPv4 route.")
    return profile.strip() + "\n"


def main():
    source, target = map(Path, sys.argv[1:])
    try:
        profile = read_profile(source)
    except (OSError, ValueError, TypeError, KeyError, StopIteration, zlib.error):
        sys.exit("Could not read an AmneziaWG profile with DNS and a full IPv4 route.")
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, delete=False) as output:
        output.write(profile)
    try:
        os.replace(output.name, target)
    finally:
        Path(output.name).unlink(missing_ok=True)


if __name__ == "__main__":
    main()
