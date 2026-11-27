#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
app="$staging/Amnezia Switcher.app"
installed="$HOME/Applications/Amnezia Switcher.app"
controller="$app/Contents/Resources/controller"
installed_controller="$installed/Contents/Resources/controller/amnezia.sh"

mkdir -p "$app/Contents/MacOS" "$controller" "$HOME/Applications"
cp "$DIR/switcher/Info.plist" "$app/Contents/Info.plist"
cp "$DIR/amnezia.sh" "$DIR/native-control.py" "$DIR/import-profile.py" \
  "$DIR/compose.yaml" "$DIR/proxy.conf" "$DIR/../vpn_timezone.py" "$controller/"
cp -R "$DIR/image" "$controller/image"
printf '%s\n' "$installed_controller" > "$app/Contents/Resources/control-path.txt"
/usr/bin/swiftc -module-cache-path "$staging/swift-cache" -O "$DIR/switcher/main.swift" \
  "$DIR/switcher/AppsWindow.swift" "$DIR/switcher/TimeZoneSettings.swift" \
  -o "$app/Contents/MacOS/AmneziaSwitcher"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/ditto "$app" "$installed"

watch_label=local.amnezia-switcher.native-watch
login_label=local.amnezia-switcher.login
domain="gui/$(id -u)"
agents="$HOME/Library/LaunchAgents"
logs="$HOME/Library/Logs"
mkdir -p "$agents" "$logs"
/usr/bin/python3 - "$staging" "$watch_label" "$login_label" "$installed" "$installed_controller" "$logs" <<'PY'
from pathlib import Path
import plistlib
import sys

staging, watch_label, login_label, app, controller, logs = sys.argv[1:]
jobs = {
    watch_label: {
        "ProgramArguments": ["/bin/bash", controller, "watch-native"],
        "RunAtLoad": True,
        "WatchPaths": ["/var/run/amneziawg"],
        "StartInterval": 5,
        "ThrottleInterval": 2,
        "StandardErrorPath": str(Path(logs) / "amnezia-native-watch.log"),
    },
    login_label: {
        "ProgramArguments": ["/usr/bin/open", "-g", "-a", app],
        "LimitLoadToSessionType": "Aqua",
        "RunAtLoad": True,
        "StandardErrorPath": str(Path(logs) / "amnezia-switcher-login.log"),
    },
}
for label, settings in jobs.items():
    (Path(staging) / f"{label}.plist").write_bytes(plistlib.dumps({"Label": label, **settings}))
PY
for label in "$watch_label" "$login_label"; do
  source="$staging/$label.plist"
  agent="$agents/$label.plist"
  if ! /usr/bin/cmp -s "$source" "$agent"; then
    if /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
      /bin/launchctl bootout "$domain/$label"
    fi
    /usr/bin/install -m 644 "$source" "$agent"
  fi
  /bin/launchctl enable "$domain/$label"
  if ! /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    /bin/launchctl bootstrap "$domain" "$agent"
  elif [[ "$label" == "$login_label" ]]; then
    /bin/launchctl kickstart "$domain/$label"
  fi
done
echo "Installed $installed"
