#!/bin/bash
# Open Claude Desktop routed strictly through the Amnezia VPN proxy.
# (Even if you open Claude normally from Dock or Spotlight, the background
# guard automatically restarts it through this launcher.)

DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLAUDE=/Applications/Claude.app
trap '/usr/bin/python3 -B "$DIR/vpn_timezone.py" clear-launch "$CLAUDE"' EXIT
timezone=$(/usr/bin/python3 -B "$DIR/vpn_timezone.py" prepare "$CLAUDE") || exit 1
timezone_env=()
if [[ -n "$timezone" ]]; then
  timezone_env=(--env "TZ=$timezone")
fi

/usr/bin/open -a "$CLAUDE" \
  "${timezone_env[@]}" \
  --env "HTTP_PROXY=http://127.0.0.1:8877" \
  --env "HTTPS_PROXY=http://127.0.0.1:8877" \
  --env "NO_PROXY=localhost,127.0.0.1,::1,.local,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16" \
  --args \
  --proxy-server="http://127.0.0.1:8877" \
  --proxy-bypass-list="localhost;127.0.0.1;::1;<local>;10.*;192.168.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*" \
  "$@"
