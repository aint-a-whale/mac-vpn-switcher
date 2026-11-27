#!/bin/bash
# Installed as a root-owned launchd helper. The user's files are signals only.
set -euo pipefail
umask 077

AUTO_DOMAIN=/Library/Preferences/com.apple.timezone.auto
SNAPSHOT=/var/db/local.amnezia-switcher.claude-timezone/previous
SETTINGS=/var/db/local.amnezia-switcher.claude-timezone/settings.py

current_zone() {
  local target zone
  target=$(/usr/bin/readlink /etc/localtime) || return 1
  zone=${target#*/zoneinfo/}
  [[ "$zone" != "$target" ]] || return 1
  printf '%s\n' "$zone"
}

current_automatic() {
  /usr/bin/defaults read "$AUTO_DOMAIN" Active 2>/dev/null || printf 'unset\n'
}

set_automatic() {
  [[ "$(current_automatic)" != "$1" ]] || return 0
  case "$1" in
    0) /usr/bin/defaults write "$AUTO_DOMAIN" Active -bool false ;;
    1) /usr/bin/defaults write "$AUTO_DOMAIN" Active -bool true ;;
    unset) /usr/bin/defaults delete "$AUTO_DOMAIN" Active ;;
    *) return 1 ;;
  esac
}

set_zone() {
  local zone=$1
  if [[ "$(current_zone)" != "$zone" ]]; then
    /usr/sbin/systemsetup -settimezone "$zone" || return 1
    if [[ "$(current_zone)" != "$zone" ]]; then
      echo "macOS did not adopt time zone $zone." >&2
      return 1
    fi
  fi
}

restore() {
  [[ -f "$SNAPSHOT" ]] || return 0
  local zone automatic
  { IFS= read -r zone && IFS= read -r automatic; } < "$SNAPSHOT" || return 1
  set_zone "$zone" || return 1
  set_automatic "$automatic" || return 1
  /bin/rm -f "$SNAPSHOT"
}

watch() {
  local uid=$1 state=$2 zone previous_zone previous_automatic
  zone=$(/usr/bin/python3 -I -B "$SETTINGS" desired "$state" "$uid") || return 1
  if [[ -z "$zone" ]]; then
    restore
    return
  fi

  if [[ ! -f "$SNAPSHOT" ]]; then
    previous_zone=$(current_zone) || { echo "Could not save the current macOS time zone." >&2; return 1; }
    previous_automatic=$(current_automatic)
    printf '%s\n%s\n' "$previous_zone" "$previous_automatic" > "$SNAPSHOT.tmp"
    /bin/mv -f "$SNAPSHOT.tmp" "$SNAPSHOT"
  fi
  set_automatic 0
  set_zone "$zone"
}

case "$1" in
  watch) watch "$2" "$3" ;;
  restore) restore ;;
  *) exit 2 ;;
esac
