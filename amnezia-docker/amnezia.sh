#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="$HOME/Library/Application Support/Amnezia Switcher"
GUARD_DIR="$HOME/Library/Application Support/vpn-app-guard"
HTTP_PROXY_URL="http://127.0.0.1:8888"
SOCKS_PROXY_URL="socks5://127.0.0.1:1080"
AMNEZIA_PROFILE="${AMNEZIA_PROFILE:-$STATE_DIR/profile.conf}"
if [[ "$AMNEZIA_PROFILE" != /* ]]; then AMNEZIA_PROFILE="$PWD/$AMNEZIA_PROFILE"; fi
export AMNEZIA_PROFILE
export AMNEZIA_UID="$(id -u)" AMNEZIA_GID="$(id -g)"

docker_cli="${AMNEZIA_DOCKER_CLI:-}"
if [[ -z "$docker_cli" ]]; then
  for candidate in "$HOME/.docker/bin/docker" /usr/local/bin/docker \
    /Applications/Docker.app/Contents/Resources/bin/docker "$(command -v docker || true)"; do
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      docker_cli="$candidate"
      break
    fi
  done
fi
docker_socket="${AMNEZIA_DOCKER_SOCKET:-$HOME/.docker/run/docker.sock}"
if [[ -z "${AMNEZIA_DOCKER_SOCKET:-}" && ! -S "$docker_socket" && -S /var/run/docker.sock ]]; then
  docker_socket=/var/run/docker.sock
fi
DOCKER=(/usr/bin/env -u DOCKER_CONTEXT -u DOCKER_HOST "$docker_cli" --host "unix://$docker_socket")
COMPOSE=("${DOCKER[@]}" compose --project-name amnezia-switcher --file "$DIR/compose.yaml")

docker_paths_available() {
  [[ -f "$docker_cli" && -x "$docker_cli" && "$docker_socket" == /* && -S "$docker_socket" ]]
}

require_docker() {
  if ! docker_paths_available || ! "${DOCKER[@]}" version --format '{{.Server.Version}}' >/dev/null 2>&1; then
    echo "Start Docker Desktop and check its local socket. Run '$0 doctor' for details." >&2
    return 1
  fi
  if ! "${DOCKER[@]}" compose version >/dev/null 2>&1; then
    echo "Docker Compose is unavailable. Run '$0 doctor' for details." >&2
    return 1
  fi
}

tunnel_control() {
  local socket_path=""
  if docker_paths_available; then socket_path="$docker_socket"; fi
  /usr/bin/python3 -B "$DIR/native-control.py" "$STATE_DIR" "$1" "$socket_path" "${COMPOSE[@]}"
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
  if ! docker_paths_available || ! running=$("${COMPOSE[@]}" ps --quiet --status running amnezia 2>/dev/null); then
    echo "Docker unavailable"
  elif [[ -z "$running" ]]; then
    echo "Disconnected"
  elif healthy "$HTTP_PROXY_URL"; then
    echo "Connected"
  else
    echo "Tunnel unavailable"
  fi
}

guard_status() {
  local backend
  if [[ -f "$GUARD_DIR/DISABLED" ]]; then
    backend="Bypass"
  elif [[ -f "$GUARD_DIR/DOCKER_BACKEND" ]]; then
    backend="Docker"
  else
    backend="Native"
  fi
  if ! /bin/launchctl print "gui/$(id -u)/local.vpn-app-guard" >/dev/null 2>&1; then
    echo "Unavailable · $backend selected"
  elif ! /usr/bin/nc -z -G 1 127.0.0.1 8877 >/dev/null 2>&1; then
    echo "Offline · $backend selected"
  else
    echo "$backend"
  fi
}

doctor() {
  local engine compose_version tunnel port expected
  printf 'macOS: %s (%s)\n' "$(/usr/bin/sw_vers -productVersion)" "$(/usr/bin/uname -m)"
  if [[ -f "$docker_cli" && -x "$docker_cli" ]]; then
    echo "Docker CLI: found"
    if compose_version=$("${DOCKER[@]}" compose version --short 2>/dev/null); then
      printf 'Docker Compose: %s\n' "$compose_version"
    else
      echo "Docker Compose: unavailable"
    fi
  else
    echo "Docker CLI: missing. Install Docker Desktop."
  fi
  if [[ "$docker_socket" == /* && -S "$docker_socket" ]]; then
    echo "Local Docker socket: found"
  else
    echo "Local Docker socket: missing. Start Docker Desktop."
  fi
  if docker_paths_available && engine=$("${DOCKER[@]}" version --format '{{.Server.Version}}' 2>/dev/null); then
    printf 'Docker Engine: %s\n' "$engine"
  else
    echo "Docker Engine: unavailable"
  fi
  if [[ ! -f "$AMNEZIA_PROFILE" ]]; then
    echo "Profile: missing. Import an AmneziaWG export."
  elif /usr/bin/python3 -B "$DIR/import-profile.py" --check "$AMNEZIA_PROFILE" >/dev/null 2>&1; then
    echo "Profile: basic validation passed"
  else
    echo "Profile: invalid. Import a valid AmneziaWG export."
  fi
  tunnel=$(status)
  printf 'Docker tunnel: %s\nNative Amnezia: %s\nApp guard: %s\n' \
    "$tunnel" "$(tunnel_control native-status 2>/dev/null || echo 'Status unavailable')" "$(guard_status)"
  for port in 8877 8888 1080; do
    if ! /usr/bin/nc -z -G 1 127.0.0.1 "$port" >/dev/null 2>&1; then
      printf 'Port %s: free\n' "$port"
      continue
    fi
    expected=""
    if [[ "$port" == 8877 ]]; then
      if /bin/launchctl print "gui/$(id -u)/local.vpn-app-guard" >/dev/null 2>&1; then expected="app guard"; fi
    elif [[ "$tunnel" == Connected || "$tunnel" == 'Tunnel unavailable' ]]; then
      expected="Docker Amnezia"
    fi
    if [[ -n "$expected" ]]; then
      printf 'Port %s: in use (expected for %s)\n' "$port" "$expected"
    else
      printf 'Port %s: in use (possible conflict)\n' "$port"
    fi
  done
}

require_profile() {
  if [[ ! -f "$AMNEZIA_PROFILE" ]]; then
    echo "Import a profile first using: $0 import-profile /path/to/profile.conf" >&2
    return 1
  fi
}

connect() {
  require_profile
  require_docker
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

import_profile() (
  umask 077
  local destination_dir candidate_dir candidate result
  if [[ -d "$AMNEZIA_PROFILE" ]]; then
    echo "The profile destination must be a file." >&2
    return 1
  fi
  destination_dir=$(dirname "$AMNEZIA_PROFILE")
  /bin/mkdir -p "$destination_dir"
  candidate_dir=$(/usr/bin/mktemp -d "$destination_dir/.import.XXXXXX")
  trap '/bin/rm -rf "$candidate_dir"' EXIT
  candidate="$candidate_dir/profile.conf"
  /usr/bin/python3 -B "$DIR/import-profile.py" "$1" "$candidate"
  require_docker
  if ! AMNEZIA_PROFILE="$candidate" "${COMPOSE[@]}" build amnezia; then
    echo "Could not build the Amnezia validator. Retry with Docker Desktop running." >&2
    return 1
  fi
  if ! result=$(AMNEZIA_PROFILE="$candidate" tunnel_control validate-docker-profile 2>&1) ||
     ! /usr/bin/grep -Fxq 'Config OK' <<< "$result"; then
    echo "Wireproxy could not validate this profile. Check the export and whether its server hostname resolves, then retry." >&2
    return 1
  fi
  /bin/mv -f "$candidate" "$AMNEZIA_PROFILE"
  echo "Profile validated and saved. Select Off, then Docker to apply it."
)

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
  doctor) doctor ;;
  menu-status)
    status
    tunnel_control native-status 2>/dev/null || echo "Status unavailable"
    if [[ "${2:-}" == --include-guard ]]; then guard_status; fi
    ;;
  connect|reconnect) connect connect ;;
  prepare-app) prepare_app "${2:-}" ;;
  disconnect) require_profile; require_docker; tunnel_control disconnect; echo "Disconnected" ;;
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
    import_profile "$2"
    ;;
  compose) shift; require_docker; exec "${COMPOSE[@]}" "$@" ;;
  open-chrome)
    timezone_command launch "/Applications/Google Chrome.app" \
      /usr/bin/open -na "Google Chrome" --args --user-data-dir="$STATE_DIR/Chrome" \
      --proxy-server="$SOCKS_PROXY_URL" --disable-quic \
      --force-webrtc-ip-handling-policy=disable_non_proxied_udp
    ;;
  open-chrome-default|open-chrome-native)
    # Launch independently so Launch Services does not focus the Docker profile.
    timezone_command launch "/Applications/Google Chrome.app" /usr/bin/open -na "Google Chrome"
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
  *) echo "Usage: $0 [status|doctor|compose|connect|disconnect|reconnect|off|open-native|disconnect-native|import-profile|prepare-app|open-chrome|open-chrome-default|open-telegram|configure-telegram|apps]" >&2; exit 2 ;;
esac
