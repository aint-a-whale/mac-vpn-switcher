#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
LABEL=local.amnezia-switcher.claude-timezone
STATE="$HOME/Library/Application Support/Amnezia Switcher"
HELPER="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
ROOT_STATE="/var/db/$LABEL"
SETTINGS="$DIR/../vpn_timezone.py"
action=${1:-install}
timezone=${2:-}
case "$action" in
  install)
    [[ $# -le 2 ]] || exit 2
    if [[ -n "$timezone" ]]; then
      /usr/bin/python3 -B "$SETTINGS" validate "$timezone" || exit 2
    fi
    ;;
  uninstall) [[ $# -eq 1 ]] || exit 2 ;;
  *) echo "Usage: $0 [install [time-zone] | uninstall]" >&2; exit 2 ;;
esac

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
/usr/bin/install -m 600 "$DIR/vpn-timezone.sh" "$stage/helper"
/usr/bin/install -m 600 "$SETTINGS" "$stage/settings.py"
/usr/bin/python3 - "$stage/job.plist" "$LABEL" "$HELPER" "$(id -u)" "$STATE" <<'PY'
import plistlib
import sys

path, label, helper, uid, state = sys.argv[1:]
with open(path, "wb") as output:
    plistlib.dump({
        "Label": label,
        "ProgramArguments": ["/bin/bash", helper, "watch", uid, state, "configured-apps"],
        "RunAtLoad": True,
        "StartInterval": 2,
        "ThrottleInterval": 1,
    }, output)
PY
/usr/bin/plutil -lint "$stage/job.plist"

cat > "$stage/install-root" <<'BASH'
set -euo pipefail
action=$1 stage=$2 label=$3 helper=$4 plist=$5 root_state=$6
if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
  /bin/launchctl bootout "system/$label"
fi

if [[ "$action" == uninstall ]]; then
  if [[ -f "$helper" ]] && ! /bin/bash "$helper" restore; then
    /bin/launchctl bootstrap system "$plist"
    echo 'The helper could not restore the previous time zone.' >&2
    exit 1
  fi
  /bin/rm -f "$helper" "$plist" "$root_state/settings.py"
  exit 0
fi

/usr/bin/install -d -o root -g wheel -m 700 "$root_state"
/usr/bin/install -o root -g wheel -m 644 "$stage/settings.py" "$root_state/settings.py"
/usr/bin/install -o root -g wheel -m 755 "$stage/helper" "$helper"
/usr/bin/install -o root -g wheel -m 644 "$stage/job.plist" "$plist"
/bin/launchctl enable "system/$label"
/bin/launchctl bootstrap system "$plist"
BASH

if [[ "$action" == uninstall ]]; then
  /usr/bin/python3 -B "$SETTINGS" disable
  /bin/rm -f "$STATE/claude-timezone-enabled" "$STATE/claude-timezone-launch"
fi
if [[ -t 0 ]]; then
  /usr/bin/sudo /bin/bash "$stage/install-root" "$action" "$stage" "$LABEL" "$HELPER" "$PLIST" "$ROOT_STATE"
else
  /usr/bin/osascript - "$stage/install-root" "$action" "$stage" "$LABEL" "$HELPER" "$PLIST" "$ROOT_STATE" <<'APPLESCRIPT'
on run arguments
    set command to "/bin/bash"
    repeat with argument in arguments
        set command to command & " " & quoted form of (contents of argument)
    end repeat
    do shell script command with administrator privileges
end run
APPLESCRIPT
fi

if [[ "$action" == install ]]; then
  /usr/bin/python3 -B "$SETTINGS" initialize "$timezone"
  /bin/rm -f "$STATE/claude-timezone-enabled" "$STATE/claude-timezone-launch"
  echo "Installed the helper. Choose a time zone and apps from VPN Time Zone in the switcher."
else
  echo "Removed the VPN time-zone helper."
fi
