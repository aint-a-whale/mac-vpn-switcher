#!/bin/bash
# Open Grok Bot through Docker Amnezia's loopback HTTP proxy.
proxy="http://127.0.0.1:8888"
no_proxy="localhost,127.0.0.1,::1,.local"

exec /usr/bin/open -a '/Applications/Grok Bot.app' \
  --env "SAND_SYSTEM_PROXY=1" \
  --env "SAND_HTTPS_PROXY=$proxy" \
  --env "NODE_USE_ENV_PROXY=0" \
  --env "HTTP_PROXY=$proxy" --env "http_proxy=$proxy" \
  --env "HTTPS_PROXY=$proxy" --env "https_proxy=$proxy" \
  --env "NO_PROXY=$no_proxy" --env "no_proxy=$no_proxy" \
  --args --proxy-server="$proxy" --disable-quic
