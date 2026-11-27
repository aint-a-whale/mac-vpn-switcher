#!/bin/bash
# Manage Amnezia VPN split-tunnel lists and app proxy settings.
#
# Commands:
#   ./vpn-app-guard.sh status        Show VPN, proxy and app routing status
#   ./vpn-app-guard.sh off           Use the Mac's current route (alias: pause)
#   ./vpn-app-guard.sh on            Require Amnezia VPN again (alias: resume)
#   ./vpn-app-guard.sh backend MODE  Select docker or native Amnezia
#   ./vpn-app-guard.sh update-list   Download fresh amnezia-ip.json & amnezia-ip-lite.json
#   ./vpn-app-guard.sh install       Install / reload the LaunchAgent and Cursor setting
#   ./vpn-app-guard.sh uninstall     Remove LaunchAgent and restore Cursor settings
#   ./vpn-app-guard.sh apps          Manage app routes

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${HOME}/Library/Application Support/vpn-app-guard"
REPO_DIR="$DIR"
if [[ "$DIR" == "$STATE_DIR" && -f "$STATE_DIR/source-dir" ]]; then
  IFS= read -r REPO_DIR < "$STATE_DIR/source-dir" || REPO_DIR="$DIR"
fi
PLIST_DEST="${HOME}/Library/LaunchAgents/local.vpn-app-guard.plist"
PROXY="http://127.0.0.1:8877"
RELEASE_BASE="https://github.com/lib4u/amnezia-tunneling-ru/releases/download/latest"

mkdir -p "$STATE_DIR"

tunnel_iface() {
  /usr/bin/python3 -B "${DIR}/vpn-app-proxy.py" --interface
}

app_routes() {
  /usr/bin/python3 -B "${DIR}/app_routes.py" "$@"
}

status() {
  local iface
  if [[ -f "${STATE_DIR}/DOCKER_BACKEND" ]]; then
    echo "vpn:    Docker backend (check tunnel in Amnezia Switcher)"
  elif iface="$(tunnel_iface)"; then
    echo "vpn:    native up (${iface})"
  else
    echo "vpn:    native down"
  fi
  if [[ -f "${STATE_DIR}/DISABLED" ]]; then
    echo "guard:  off (using the Mac's current network route)"
  else
    echo "guard:  active (VPN-only enforced)"
  fi
  if nc -z -G 1 127.0.0.1 8877 >/dev/null 2>&1; then
    echo "proxy:  listening on ${PROXY}"
  else
    echo "proxy:  stopped"
  fi
  app_routes status
}

restart_proxy() {
  local service="gui/${UID}/local.vpn-app-guard"
  if ! /bin/launchctl kickstart -k "$service"; then
    echo "Saved the setting, but could not restart the proxy. Existing connections may still be open. Retry or run '$0 install'." >&2
    return 1
  fi
}

wait_for_proxy() {
  local service="gui/${UID}/local.vpn-app-guard" attempt pid
  for attempt in {1..20}; do
    pid=$(/bin/launchctl print "$service" 2>/dev/null | /usr/bin/awk '$1 == "pid" && $2 == "=" { print $3; exit }') || pid=""
    if [[ "$pid" =~ ^[0-9]+$ ]] &&
       /usr/sbin/lsof -nP -a -p "$pid" -iTCP@127.0.0.1:8877 -sTCP:LISTEN >/dev/null 2>&1; then
      return 0
    fi
    /bin/sleep 0.25
  done
  echo "The guard did not start listening on 127.0.0.1:8877. Check the guard log and port ownership." >&2
  return 1
}

set_guard_mode() {
  local mode="$1"
  if [[ "$mode" == "off" ]]; then
    touch "${STATE_DIR}/DISABLED" || return 1
  else
    rm -f "${STATE_DIR}/DISABLED" || return 1
  fi

  # Close existing streams so they reconnect using the newly selected route.
  restart_proxy || return 1

  if [[ "$mode" == "off" ]]; then
    echo "Amnezia requirement off. Proxied traffic follows the Mac's current network route."
  else
    echo "Amnezia requirement on. Proxied internet traffic now requires Amnezia VPN."
  fi
}

select_backend() {
  case "$1" in
    docker) touch "${STATE_DIR}/DOCKER_BACKEND" || return 1 ;;
    native) rm -f "${STATE_DIR}/DOCKER_BACKEND" || return 1 ;;
    *) echo "Usage: $0 backend [docker|native]" >&2; return 2 ;;
  esac
  restart_proxy || return 1
  echo "Amnezia backend: $1"
}

update_list() {
  local target_dir="$REPO_DIR"
  [[ -d "$target_dir" ]] || target_dir="$DIR"
  for name in amnezia-ip.json amnezia-ip-lite.json; do
    local tmp="${target_dir}/.${name}.tmp"
    local dest="${target_dir}/${name}"
    curl -fsSL -o "$tmp" "${RELEASE_BASE}/${name}"
    local count
    count=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert isinstance(d, list) and len(d) > 100; print(len(d))' "$tmp")
    mv "$tmp" "$dest"
    echo "Updated ${dest} (${count} CIDRs)"
  done
  echo "Re-import into AmneziaVPN -> Settings -> Connection -> Site-based split tunneling."
}

install_guard() {
  local src_dir="$REPO_DIR"
  if [[ ! -f "$src_dir/local.vpn-app-guard.plist" ]]; then
    echo "Run '$0 install' from the mac-vpn-switcher checkout." >&2
    return 1
  fi
  mkdir -p "$STATE_DIR/launchers" "${HOME}/Library/Logs" "${HOME}/Library/LaunchAgents" || return 1
  /usr/bin/install -m 755 "$src_dir/launchers/open-claude.sh" "$src_dir/launchers/open-grok-bot.sh" \
    "$STATE_DIR/launchers/" || return 1
  /usr/bin/install -m 644 "$src_dir/app_routes.py" "$src_dir/vpn_timezone.py" "$STATE_DIR/" || return 1
  local file
  for file in vpn-app-proxy.py vpn-app-guard.sh; do
    [[ "${src_dir}/${file}" == "${STATE_DIR}/${file}" ]] && continue
    /usr/bin/install -m 755 "${src_dir}/${file}" "${STATE_DIR}/${file}" || return 1
  done

  local staged_dir domain="gui/${UID}" service="gui/${UID}/local.vpn-app-guard"
  staged_dir=$(mktemp -d) || return 1
  (
    trap '/bin/rm -rf "$staged_dir"' EXIT
    /usr/bin/python3 - "$src_dir/local.vpn-app-guard.plist" "$staged_dir/agent.plist" \
      "$STATE_DIR/vpn-app-guard.sh" "$HOME/Library/Logs/vpn-app-guard.log" <<'PY' || exit 1
import plistlib
import sys

source, destination, guard, log = sys.argv[1:]
with open(source, "rb") as template:
    plist = plistlib.load(template)
plist["ProgramArguments"] = [guard]
plist["StandardOutPath"] = log
plist["StandardErrorPath"] = log
with open(destination, "wb") as agent:
    plistlib.dump(plist, agent)
PY
    /bin/launchctl enable "$service" || exit 1
    if ! /usr/bin/cmp -s "$staged_dir/agent.plist" "$PLIST_DEST"; then
      if /bin/launchctl print "$service" >/dev/null 2>&1; then
        /bin/launchctl bootout "$service" || exit 1
      fi
      /usr/bin/install -m 644 "$staged_dir/agent.plist" "$PLIST_DEST" || exit 1
    fi
    if ! /bin/launchctl print "$service" >/dev/null 2>&1; then
      /bin/launchctl bootstrap "$domain" "$PLIST_DEST" || exit 1
    fi
  ) || return 1
  printf '%s\n' "$src_dir" > "$STATE_DIR/source-dir" || return 1
  restart_proxy || return 1
  wait_for_proxy || return 1
  app_routes install-cursor || return 1
  status
}

uninstall() {
  local uid_num="${UID:-$(id -u)}"
  app_routes restore-cursor || return 1
  launchctl bootout "gui/${uid_num}/local.vpn-app-guard" 2>/dev/null || true
  rm -f "$PLIST_DEST" "${STATE_DIR}/DISABLED" "${STATE_DIR}/DOCKER_BACKEND" "$STATE_DIR/source-dir"
  echo "Removed gui/${uid_num}/local.vpn-app-guard"
  echo "Removed ${PLIST_DEST}"
}

watch() {
  exec /usr/bin/python3 -B "${DIR}/vpn-app-proxy.py"
}

case "${1:-watch}" in
  status) status ;;
  off|pause) set_guard_mode off ;;
  on|resume) set_guard_mode on ;;
  backend) select_backend "${2:-}" ;;
  update-list) update_list ;;
  install) install_guard ;;
  uninstall) uninstall ;;
  apps) shift; app_routes "$@" ;;
  watch) watch ;;
  *)
    echo "usage: $0 [status|off|on|pause|resume|backend|update-list|install|uninstall|apps|watch]" >&2
    exit 2
    ;;
esac
