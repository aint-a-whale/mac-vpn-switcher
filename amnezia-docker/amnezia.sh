#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="$HOME/Library/Application Support/Amnezia Switcher"
GUARD_DIR="$HOME/Library/Application Support/vpn-app-guard"
HTTP_PROXY_URL="http://127.0.0.1:8888"
SOCKS_PROXY_URL="socks5://127.0.0.1:1080"
export AMNEZIA_PROFILE="${AMNEZIA_PROFILE:-$STATE_DIR/profile.conf}"
export AMNEZIA_UID="$(id -u)" AMNEZIA_GID="$(id -g)"
COMPOSE=(/usr/local/bin/docker --host unix:///var/run/docker.sock compose
  --project-name amnezia-switcher --file "$DIR/compose.yaml")

tunnel_control() {
  /usr/bin/python3 -B "$DIR/native-control.py" "$STATE_DIR" "$1" "${COMPOSE[@]}"
}

timezone_command() {
  local script="$DIR/vpn_timezone.py"
  [[ -f "$script" ]] || script="$DIR/../vpn_timezone.py"
  /usr/bin/python3 -B "$script" "$@"
}

healthy() {
  /usr/bin/curl -q --fail --silent --noproxy '' --max-time 4 --proxy "$1" \
    --output /dev/null https://www.cloudflare.com/cdn-cgi/trace
}

status() {
  if [[ ! -f "$AMNEZIA_PROFILE" ]]; then
    echo "Profile needed"
    return
  fi
  local running
  if ! running=$("${COMPOSE[@]}" ps --quiet --status running amnezia 2>/dev/null); then
    echo "Docker unavailable"
  elif [[ -z "$running" ]]; then
    echo "Disconnected"
  elif healthy "$HTTP_PROXY_URL"; then
    echo "Connected"
  else
    echo "Tunnel unavailable"
  fi
}

require_profile() {
  if [[ ! -f "$AMNEZIA_PROFILE" ]]; then
    echo "Import a profile first using: $0 import-profile /path/to/profile.conf" >&2
    return 1
  fi
}

connect() {
  require_profile
  tunnel_control "$1" || return $?
  for attempt in {1..6}; do
    if healthy "$HTTP_PROXY_URL"; then
      echo "Connected"
      return
    fi
    sleep 1
  done
  echo "Docker Amnezia did not pass its connectivity check. Check the switcher status." >&2
  return 1
}

prepare_app() {
  if [[ "$1" == guard ]]; then
    if [[ -f "$GUARD_DIR/DISABLED" ]]; then return 0; fi
    if [[ ! -f "$GUARD_DIR/DOCKER_BACKEND" ]]; then
      local native_status=0
      tunnel_control check-native || native_status=$?
      case "$native_status" in
        20) return 0 ;;
        0) echo "Connect Native Amnezia first. This app’s guard is set to the Native backend." >&2; return 1 ;;
        *) return "$native_status" ;;
      esac
    fi
  elif [[ "$1" != docker ]]; then
    echo "Unknown app proxy route." >&2
    return 2
  fi

  # A connected native VPN requires an explicit switch, even if Docker is also running.
  tunnel_control check-native || return $?
  case "$(status)" in
    Connected) return 0 ;;
    'Docker unavailable') echo "Start Docker Desktop and try again." >&2; return 1 ;;
    *) connect connect-for-app ;;
  esac
}

case "${1:-status}" in
  status) status ;;
  menu-status)
    status
    tunnel_control native-status 2>/dev/null || echo "Status unavailable"
    ;;
  connect|reconnect) connect connect ;;
  prepare-app) prepare_app "${2:-}" ;;
  disconnect) require_profile; tunnel_control disconnect; echo "Disconnected" ;;
  off|open-native|disconnect-native) tunnel_control "$1" ;;
  watch-native)
    if [[ -e /var/run/amneziawg/amn0.name ]]; then
      tunnel_control watch-native
    fi
    ;;
  import-profile)
    if [[ $# != 2 ]]; then
      echo "Usage: $0 import-profile /path/to/export.conf" >&2
      exit 2
    fi
    /usr/bin/python3 -B "$DIR/import-profile.py" "$2" "$AMNEZIA_PROFILE"
    echo "Profile saved. Select Off, then Docker to apply it."
    ;;
  open-chrome)
    timezone_command launch "/Applications/Google Chrome.app" \
      /usr/bin/open -na "Google Chrome" --args --user-data-dir="$STATE_DIR/Chrome" \
      --proxy-server="$SOCKS_PROXY_URL" --disable-quic \
      --force-webrtc-ip-handling-policy=disable_non_proxied_udp
    ;;
  open-chrome-native)
    timezone_command launch "/Applications/Google Chrome.app" /usr/bin/open -a "Google Chrome"
    ;;
  configure-telegram)
    timezone_command launch "/Applications/Telegram.app" \
      /usr/bin/open -a Telegram 'tg://socks?server=127.0.0.1&port=1080'
    ;;
  open-telegram)
    timezone_command launch "/Applications/Telegram.app" /usr/bin/open -a Telegram
    ;;
  timezone)
    if ! /bin/launchctl print system/local.amnezia-switcher.claude-timezone >/dev/null 2>&1; then
      echo "Run install-vpn-timezone.sh to set up automatic time-zone switching." >&2
      exit 1
    fi
    helper_plist=/Library/LaunchDaemons/local.amnezia-switcher.claude-timezone.plist
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:5' "$helper_plist" 2>/dev/null)" != configured-apps ]]; then
      echo "Run install-vpn-timezone.sh to upgrade the Claude time-zone helper." >&2
      exit 1
    fi
    shift
    timezone_command "$@"
    ;;
  apps)
    shift
    if [[ ! -f "$GUARD_DIR/app_routes.py" ]] || ! /bin/launchctl print "gui/$(id -u)/local.vpn-app-guard" >/dev/null 2>&1; then
      echo "Install or update the VPN app guard to manage app routes." >&2
      exit 1
    fi
    exec /usr/bin/python3 -B "$GUARD_DIR/app_routes.py" "$@"
    ;;
  *) echo "Usage: $0 [status|connect|disconnect|reconnect|off|open-native|disconnect-native|import-profile|prepare-app|open-chrome|open-chrome-native|open-telegram|configure-telegram|apps]" >&2; exit 2 ;;
esac
