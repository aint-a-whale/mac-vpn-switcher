# Amnezia Switcher on macOS

This guide reproduces the working setup on a fresh Mac using a checkout of mac-vpn-switcher. It starts with Docker Desktop and an AmneziaWG client profile, then installs the menu bar switcher and connects Cursor, Claude Desktop, Grok Bot, Telegram, and a dedicated Chrome profile to the tunnel. Codex and the work VPNs stay on macOS networking.

## Contents

- [What you are building](#what-you-are-building)
- [1. Prepare macOS and Docker Desktop](#1-prepare-macos-and-docker-desktop)
- [2. Put the source files in place](#2-put-the-source-files-in-place)
- [3. Get and import an AmneziaWG profile](#3-get-and-import-an-amneziawg-profile)
- [4. Build and start the Docker tunnel](#4-build-and-start-the-docker-tunnel)
- [5. Install the Cursor and Claude app guard](#5-install-the-cursor-and-claude-app-guard)
- [6. Install the macOS menu bar switcher](#6-install-the-macos-menu-bar-switcher)
- [7. Open and configure the apps](#7-open-and-configure-the-apps)
- [8. Verify the complete setup](#8-verify-the-complete-setup)
- [Daily controls](#daily-controls)
- [Maintenance and changes](#maintenance-and-changes)
- [Troubleshooting](#troubleshooting)
- [Rollback and removal](#rollback-and-removal)
- [What was verified on the original Mac](#what-was-verified-on-the-original-mac)

## What you are building

| App or component | Connection path |
| --- | --- |
| Codex | Existing macOS network and work VPN configuration |
| WireGuard and Rutoll | Their existing macOS VPN clients and profiles |
| Cursor and Claude Desktop | HTTP proxy at `127.0.0.1:8877` → app guard → Docker HTTP proxy at `127.0.0.1:8888` → AmneziaWG |
| Grok Bot | Docker HTTP proxy at `127.0.0.1:8888` → AmneziaWG |
| Chrome launched from the switcher | Dedicated Chrome profile → SOCKS5 at `127.0.0.1:1080` → AmneziaWG |
| Telegram with its proxy enabled | SOCKS5 at `127.0.0.1:1080` → AmneziaWG |
| Safari, regular Chrome, and other unconfigured apps | Their existing macOS network settings |

```text
macOS
  Codex, work apps, WireGuard, Rutoll
    → existing macOS routes and DNS

  Cursor and Claude
    → 127.0.0.1:8877  macOS LaunchAgent
    → 127.0.0.1:8888  Docker HTTP proxy ─┐
                                        ├→ AmneziaWG → Internet
  Dedicated Chrome profile and Telegram  │
    → 127.0.0.1:1080  Docker SOCKS5 ─────┘
```

The container uses [Wireproxy-AWG](https://github.com/artem-russkikh/wireproxy-awg) and its userspace AmneziaWG network stack. It gets its own tunnel and DNS configuration inside Docker Desktop. Its published proxy ports bind to macOS loopback. The container runs as the local user's numeric UID and GID, with a read-only root filesystem, a read-only profile mount, and all Linux capabilities dropped. Docker still uses the Mac's network to reach the remote Amnezia peer, so verify that the peer is reachable with each work VPN you use. [Docker Desktop networking](https://docs.docker.com/desktop/features/networking/)

The guard covers traffic sent to the app proxy. Its loopback and private-network exceptions use macOS routing. Chrome's dedicated profile uses the SOCKS proxy for HTTP and HTTPS browsing, with QUIC disabled and non-proxied WebRTC UDP restricted. Check Telegram calls, browser calls, app extensions, and other UDP-dependent features individually if they matter to you. [Chromium SOCKS proxy behavior](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

There are **two independent controls**. The shield starts or stops the Docker tunnel. The separate app guard controls whether Cursor and Claude proxy traffic must use Amnezia or may follow the Mac's current routes. Leave the app guard **on** for the Amnezia-only behavior described below.

## 1. Prepare macOS and Docker Desktop

Use a normal Terminal window in an active macOS desktop login. The guard is a per-user LaunchAgent in that login session. Run the project commands as your user.

1. Install a supported Docker Desktop release for your Mac's processor and open it. Wait for the engine to start. On a fresh setup, use a current Docker Desktop release. Docker documents a same-network reachability issue for loopback-published ports on older Engine releases. Keep the configured host bindings at `127.0.0.1`. [Install Docker Desktop on Mac](https://docs.docker.com/desktop/setup/install/mac-install/) · [Docker port publishing](https://docs.docker.com/engine/network/port-publishing/)
2. In Docker Desktop's advanced settings, make the CLI tools available in `/usr/local/bin` and enable the default Docker socket at `/var/run/docker.sock`. The controller uses those exact paths to select the local engine. If your Mac uses user-directory CLI tools and a user socket, update `COMPOSE` in [amnezia.sh](amnezia.sh), `DOCKER_SOCKET` in [native-control.py](native-control.py), and the Docker examples in this guide to those local paths. [Docker Desktop CLI and socket settings](https://docs.docker.com/desktop/setup/install/mac-permission-requirements/#installing-symlinks)
3. Install Apple's Command Line Tools if `swiftc` or `/usr/bin/python3` is unavailable. Terminal may prompt you to complete the installation. [Apple Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)

   ```sh
   xcode-select --install
   ```

4. Install any desktop apps you want to route through the VPN. The switcher can run with none of them installed. It shows shortcuts for the supported apps it finds in `/Applications`. If you install Cursor later, rerun the guard installer or turn Cursor’s Amnezia setting off and back on in **Apps via Amnezia…**.
5. Set up the work VPN profiles separately using the configuration supplied for WireGuard and Rutoll. Confirm that you can get a Codex reply with your intended work VPN connected and the native Amnezia connection off. This gives you a baseline for the coexistence check in step 8.

Check the tools and engine.

```sh
uname -m
/usr/bin/python3 --version
/usr/bin/swiftc --version
/usr/local/bin/docker --host unix:///var/run/docker.sock version
/usr/local/bin/docker --host unix:///var/run/docker.sock compose version
```

The Docker version command should show both a client and a server. A separate host Go installation is unnecessary because the image builds Wireproxy inside Docker.

## 2. Put the source files in place

Clone the repository into your Documents folder. If you already have a checkout, use its location in the commands below.

```sh
git clone https://github.com/aint-a-whale/mac-vpn-switcher.git "$HOME/Documents/mac-vpn-switcher"
cd "$HOME/Documents/mac-vpn-switcher"
```

The installers derive user paths from your macOS account and use the checkout you run them from. Keep your AmneziaWG client export in private storage and use the importer in the next section.

## 3. Get and import an AmneziaWG profile

1. Use an existing working AmneziaWG connection, or provision one by following Amnezia's self-hosted setup guide. On a managed server, use a client profile supplied by its administrator. [Set up a self-hosted Amnezia server](https://docs.amnezia.org/documentation/instructions/install-vpn-on-server/)
2. In the Amnezia app, open **Share**, select the AmneziaWG connection, and export in **AmneziaWG native format**. Save the `.conf` file privately. Use a separate client profile if you plan to have the same server connected from another client at the same time. [Export a native AmneziaWG profile](https://docs.amnezia.org/documentation/alternative-clients/#apps-for-amneziawg)
3. Disconnect the native Amnezia app on macOS before starting this setup. The Docker container will make the Amnezia connection. Leave the appropriate work VPN connected for the coexistence test.
4. Import the export. Replace the example path with your own file.

   ```sh
   cd "$HOME/Documents/mac-vpn-switcher"
   ./amnezia-docker/amnezia.sh import-profile "$HOME/Downloads/amnezia-docker.conf"
   ```

The importer also accepts an Amnezia `.vpn` export that starts with `vpn://` and contains an embedded native AmneziaWG client configuration. For this export type, it fills the DNS placeholders with the addresses saved in the export. A native profile must have an interface, a peer, a private key, a peer endpoint, DNS, and an IPv4 default route in the peer's `AllowedIPs`, expressed as `0.0.0.0/0`. This route belongs to the userspace tunnel in the container.

The importer writes the private copy at `~/Library/Application Support/Amnezia Switcher/profile.conf`. Keep the original export and the installed copy private. Both may contain key material. Check permissions without printing the profile.

```sh
/usr/bin/stat -f '%Sp %N' \
  "$HOME/Library/Application Support/Amnezia Switcher/profile.conf"
```

Expect `-rw-------`. The profile is mounted read-only at container startup. The Docker build context is the separate `image/` directory, which contains only the Dockerfile and its ignore file.

## 4. Build and start the Docker tunnel

```sh
cd "$HOME/Documents/mac-vpn-switcher"
/usr/local/bin/docker --host unix:///var/run/docker.sock build \
  --tag local/amnezia-app-proxy:1.0.18 amnezia-docker/image
./amnezia-docker/amnezia.sh connect
./amnezia-docker/amnezia.sh status
```

The build downloads the pinned Go builder and compiles Wireproxy-AWG `v1.0.18` into a small runtime image. The connect command starts the `amnezia` service in the `amnezia-switcher` Compose project. Later connects reuse the image. Wait for `Connected`. The controller checks HTTPS through the Docker HTTP proxy before reporting success. [Pinned Wireproxy-AWG release](https://github.com/artem-russkikh/wireproxy-awg/releases/tag/v1.0.18)

Run both proxy probes.

```sh
trace_url='https://www.cloudflare.com/cdn-cgi/trace'

/usr/bin/curl -qfsS --noproxy '' --max-time 10 \
  --proxy http://127.0.0.1:8888 -o /dev/null \
  -w 'Docker HTTP: %{http_code}\n' "$trace_url"

/usr/bin/curl -qfsS --noproxy '' --max-time 10 \
  --proxy socks5h://127.0.0.1:1080 -o /dev/null \
  -w 'Docker SOCKS5: %{http_code}\n' "$trace_url"
```

Both should return `200`. The `h` in curl's `socks5h://` tells curl to send the destination hostname to the SOCKS proxy for resolution. Start with these probes when debugging an app.

## 5. Install the Cursor and Claude app guard

The guard listens on `127.0.0.1:8877`. It keeps Cursor and Claude's proxy address stable while allowing a choice of Docker or native Amnezia backend.

1. Quit Cursor with **⌘Q** before editing its settings. Create the user settings directory if needed and save a dated backup of any existing file.

   ```sh
   cd "$HOME/Documents/mac-vpn-switcher"
   cursor_dir="$HOME/Library/Application Support/Cursor/User"
   mkdir -p "$cursor_dir"

   if [ -f "$cursor_dir/settings.json" ]; then
     backup="$cursor_dir/settings.json.pre-amnezia.$(date +%Y%m%d-%H%M%S)"
     cp -p "$cursor_dir/settings.json" "$backup"
     printf 'Cursor settings backup: %s\n' "$backup"
     /usr/bin/python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("Cursor settings JSON is valid")' \
       "$cursor_dir/settings.json"
   fi
   ```

   The installer parses strict JSON, rewrites the file, and sets three proxy-related keys. If the check reports comments, trailing commas, or a syntax error, convert the live file to strict JSON after backing it up. Continue once the check succeeds.

2. Install the user LaunchAgent and select the Docker backend. The final `on` command removes any saved bypass state.

   ```sh
   ./vpn-app-guard.sh install
   ./vpn-app-guard.sh backend docker
   ./vpn-app-guard.sh on
   ```

3. Check the installed service. Allow a moment for the listener to start after `backend docker` or `on`, both of which restart the proxy.

   ```sh
   ./vpn-app-guard.sh status
   launchctl print "gui/$(id -u)/local.vpn-app-guard"
   tail -n 12 "$HOME/Library/Logs/vpn-app-guard.log"
   ```

   Look for the Docker backend, an active guard, a listener on `http://127.0.0.1:8877`, and Cursor listed as routed there. The log should include `using Docker upstream at 127.0.0.1:8888` and `listening on 127.0.0.1:8877`. A report that Claude is closed is expected at this stage.

4. Test the bridge from the Mac proxy to Docker.

   ```sh
   /usr/bin/curl -qfsS --noproxy '' --max-time 10 \
     --proxy http://127.0.0.1:8877 -o /dev/null \
     -w 'App guard CONNECT: %{http_connect}, HTTPS: %{http_code}\n' \
     'https://www.cloudflare.com/cdn-cgi/trace'
   ```

   Expect CONNECT `200` and HTTPS `200`. If port `8877` is present but the response is `503`, check whether port `8888` is listening and whether the Docker tunnel is running.

## 6. Install the macOS menu bar switcher

```sh
cd "$HOME/Documents/mac-vpn-switcher"
./amnezia-docker/install-switcher.sh
/usr/bin/codesign --verify "$HOME/Applications/Amnezia Switcher.app"
```

The installer compiles the Swift/AppKit app, signs it locally, and installs it under `~/Applications`. It opens the switcher and registers a LaunchAgent that opens it at each macOS login. Look for a compact **shield with a lock** on the right side of the menu bar near the clock.

| Menu item or indicator | Meaning |
| --- | --- |
| Green shield | The Docker HTTPS check succeeded |
| Orange shield | Native AmneziaWG is active. Orange takes priority during a brief overlap. |
| Outline shield | The tunnel is disconnected, the check is pending, or a dependency is unavailable. Open the menu for the exact status. |
| **Off** | Stops Docker Amnezia and disconnects native AmneziaWG |
| **Docker** | Disconnects native AmneziaWG before starting Docker Amnezia |
| **Native** | Stops Docker and opens AmneziaVPN so you can choose a profile and connect |
| **Refresh Status** | Runs the connection check immediately |
| App icons | Open an app and start Docker Amnezia if its route needs Docker. If Native is connected, the switcher asks before switching |
| **Apps via Amnezia…** | Manage app routing and configure Telegram’s SOCKS5 proxy |
| **Quit Switcher** | Closes the menu bar app until you reopen it or log in again. The native AmneziaWG watcher continues running. |

If the shield is hidden, exit full screen or show the macOS menu bar, make room among the menu items near the clock, and reopen **Amnezia Switcher** from Spotlight.

A user LaunchAgent stops this Docker service when you connect AmneziaWG directly in the native app. It checks when the native interface marker changes and about every five seconds, so a direct connection can briefly overlap with Docker. Select **Native** to stop Docker before connecting. The status line prompts you to connect in AmneziaVPN, and the shield turns orange once the native tunnel is active. Cursor and Claude use whichever backend you selected in the app guard. Grok Bot, the dedicated Chrome profile, and Telegram with the local SOCKS proxy require Docker.

The switcher refreshes both statuses about every eight seconds. The app guard and switcher start at macOS login. Docker Desktop must be running to use the tunnel controls. Select **Docker** or open a shortcut that requires Docker to start the tunnel if it is off.

## 7. Open and configure the apps

Open **Apps via Amnezia…** from the shield menu. Use the switches for Claude, Cursor, and Grok Bot, then quit and reopen an app to apply a change. Cursor’s switch changes its proxy settings. Claude and Grok Bot’s switches control whether the app guard relaunches them with proxy flags.

Opening an app that uses Docker from the switcher starts Docker Amnezia if needed and waits for the tunnel check. If Native Amnezia is connected, the switcher asks before disconnecting it. For Chrome and Telegram, **Keep Native** opens the app using the Mac’s current routing. Chrome opens its regular profile. Telegram keeps its saved settings, so turn off the Docker SOCKS5 proxy inside Telegram if it is enabled. Native Amnezia’s split-tunnel rules on macOS apply by destination IP. [Amnezia split tunneling](https://docs.amnezia.org/documentation/instructions/vpn-split-tunneling/)

Use **Add App…** to select an Electron app, then use **Open** on its row to launch it with the Docker HTTP proxy. If it is already running, quit it first. Switch the row off or use **Remove**, then quit and open the app normally to clear those launch settings. The proxy covers requests that use Electron’s proxy or honor the proxy environment, including standard HTTP and HTTPS traffic. [Electron proxy options](https://www.electronjs.org/docs/latest/api/command-line-switches#--proxy-serveraddressport)

### Cursor

Open Cursor normally after installing the guard. Its user settings now use `http.proxy` set to `http://127.0.0.1:8877` and `http.proxySupport` set to `override`. The installer also supplies local and private IPv4 entries in `http.noProxy`. Try a short Cursor Agent request. If it still reconnects after all proxy probes succeed, use **Cursor Settings → Network → Run Diagnostics**. Cursor documents HTTP/1.1 compatibility mode as a further check for proxy-related streaming problems. [Cursor network troubleshooting](https://cursor.com/help/troubleshooting/network)

### Claude Desktop

Quit Claude with **⌘Q** if an instance is already running, then use the launcher.

```sh
"$HOME/Documents/mac-vpn-switcher/open-claude.sh"
```

The launcher sets the proxy environment and Electron proxy flags. The guard uses the same launcher when it relaunches Claude from the Dock or Spotlight while the requirement is active. Quit Claude with **⌘Q** before relaunching to apply a startup change. Check `./vpn-app-guard.sh status` and then try a signed-in request within Claude. An unauthenticated curl request to `claude.ai` may receive a Cloudflare challenge after the proxy CONNECT succeeds. Use the desktop app to judge signed-in behavior.

### VPN time zone for selected apps

Install the optional helper with an administrator account. You can pass an initial IANA time zone such as `Europe/Stockholm` for a Swedish VPN exit.

```sh
./amnezia-docker/install-vpn-timezone.sh install Europe/Stockholm
```

From the shield menu, open **VPN Time Zone…**. Set the time zone for your exit, use **Choose Apps…** to select one or more installed apps, and save. The setting applies system-wide while any selected app runs. The helper saves the previous time zone and automatic detection setting and restores them when the last selected app quits or you turn switching off. Quit an app with **⌘Q** if closing its window leaves it running.

The helper detects apps launched from the Dock or Finder. Switcher shortcuts wait for the time-zone change before opening a selected app. Update the chosen zone in the menu if you change VPN exits.

To remove the helper and restore the saved settings, run `./amnezia-docker/install-vpn-timezone.sh uninstall`.

### Grok Bot

Install Grok Bot at `/Applications/Grok Bot.app` and open it from the Dock or Spotlight. The app guard relaunches it with its app-level and Electron proxy settings pointed at Docker Amnezia on `127.0.0.1:8888`. This route requires the Docker tunnel even when the app guard is paused for Cursor and Claude or set to the native backend.

To open it with the proxy settings immediately, quit an existing instance with **⌘Q** and use the launcher.

```sh
"$HOME/Documents/mac-vpn-switcher/open-grok-bot.sh"
```

Run `./vpn-app-guard.sh status` and look for `grok bot: running via http://127.0.0.1:8888`. Then try a signed-in Grok request. If the Docker tunnel is off, turn it on in the switcher and retry.

### Chrome for Amnezia browsing

Click the **Chrome** icon in the shield menu. This starts Chrome with its own user data directory at `~/Library/Application Support/Amnezia Switcher/Chrome`. Its first-run prompts, cookies, sign-ins, extensions, and bookmarks belong to that profile. Use its window for the sites you want to browse through Amnezia. Open regular Chrome normally for your usual Chrome profile. Removing the dedicated profile directory would remove the data stored in that profile.

SOCKS5 resolves proxied web destinations through the proxy. Chrome's background activity can still issue DNS queries through macOS. If a Chrome session still shows the warning about the old `--host-resolver-rules` flag, quit the Amnezia Chrome instance with **⌘Q** and reopen it from the shield. [Chromium SOCKS proxy behavior](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

### Safari for the macOS route

Open Safari from the Dock or Spotlight. Safari uses the current macOS network settings in either switcher state, including any work VPN routes that apply to the sites you visit. You can keep it open beside the Amnezia Chrome profile.

### Telegram

In **Apps via Amnezia…**, click **Configure SOCKS5…** beside **Telegram**, then accept the local proxy in Telegram. To enter it manually or turn it off, open **Settings → Advanced → Connection Type** in Telegram Desktop. In the native macOS edition, use **Settings → Data and Storage → Use Proxy**. Choose **SOCKS5**, enter host `127.0.0.1` and port `1080`, leave username and password empty, and enable the proxy. Check the proxy indicator and load a chat while Amnezia is connected. [Telegram proxy settings](https://core.telegram.org/proxy#adding-a-proxy) · [Telegram SOCKS5 links](https://core.telegram.org/api/links#socks5-proxy-links)

## 8. Verify the complete setup

### A. Compare exit addresses without printing them

Use this check with the Docker tunnel connected, the Docker backend selected, and the app guard on. It compares what an external test service sees for each path. The Mac and Amnezia exits differed on the original setup. If your network intentionally uses the same public exit for both paths, use the stop test and app checks as the additional evidence.

```sh
(
  set -euo pipefail
  trace_url='https://www.cloudflare.com/cdn-cgi/trace'
  exit_ip() {
    /usr/bin/curl -qfsS --noproxy '' --max-time 10 --proxy "$1" "$trace_url" |
      awk -F= '$1 == "ip" { print $2 }'
  }

  host_ip=$(exit_ip '')
  tunnel_ip=$(exit_ip 'http://127.0.0.1:8888')
  socks_ip=$(exit_ip 'socks5h://127.0.0.1:1080')
  guard_ip=$(exit_ip 'http://127.0.0.1:8877')

  if [ -z "$host_ip" ] || [ -z "$tunnel_ip" ]; then
    echo "The test service did not report an exit address." >&2
    exit 1
  fi
  if [ "$tunnel_ip" != "$socks_ip" ] || [ "$tunnel_ip" != "$guard_ip" ]; then
    echo "The Docker HTTP, SOCKS5, and app guard paths disagree." >&2
    exit 1
  fi
  echo "The Docker HTTP, SOCKS5, and app guard paths have the same exit."
  if [ "$host_ip" = "$tunnel_ip" ]; then
    echo "macOS and the tunnel show the same public exit."
  else
    echo "The Amnezia and macOS paths have different exits."
  fi
)
```

The connection check in the switcher also contacts this HTTPS test service through the proxy. It discards the response body.

### B. Test the menu toggle and blocked fallback

This briefly interrupts apps using Amnezia. Start with the guard **on** and the Docker backend selected.

1. Click the shield and select **Off**. Wait for **Disconnected**.
2. Check both Docker proxy ports and the app guard.

   ```sh
   /usr/bin/nc -z -G 1 127.0.0.1 8888
   /usr/bin/nc -z -G 1 127.0.0.1 1080

   /usr/bin/curl -qsS --noproxy '' --max-time 5 \
     --proxy http://127.0.0.1:8877 -o /dev/null \
     -w 'Guard CONNECT: %{http_connect}\n' \
     'https://www.cloudflare.com/cdn-cgi/trace'
   ```

   The two Docker port checks should fail. The app guard should still answer on `8877` and refuse the public CONNECT with `503`. Curl also reports a tunnel error and exits nonzero in this expected case.

3. Select **Docker**. Wait for a green shield or confirm `Connected` with `./amnezia-docker/amnezia.sh status`. Then retry an app or probe.

### C. Check coexistence with your work VPNs

Run this once with WireGuard and again with Rutoll if you use both. Start from a working work connection for each test.

```sh
/usr/sbin/scutil --nc list
./amnezia-docker/amnezia.sh status
./vpn-app-guard.sh status
```

With the work VPN active, connect Amnezia in the switcher. Send a short Codex prompt and check that a reply streams. Load a site in the dedicated Chrome profile, check Telegram, and try an authorized Cursor or Claude request. To test the reverse order, start Amnezia first and connect the work VPN at a convenient time. Verify work resources and the Amnezia proxy again after both are up.

## Daily controls

| Goal | Control |
| --- | --- |
| Start Docker Amnezia | Shield menu → **Docker** |
| Open AmneziaVPN to connect natively | Shield menu → **Native** |
| Disconnect both Amnezia modes | Shield menu → **Off** |
| Restart the Docker tunnel after sleep or a network change | Shield menu → **Off**, then **Docker** |
| Browse through Amnezia | Shield menu → **Chrome** icon |
| Browse using the macOS route | Open Safari or regular Chrome normally |
| Use the Mac's route for Cursor and Claude proxy traffic | `./vpn-app-guard.sh off` |
| Require Amnezia for Cursor and Claude proxy traffic again | `./vpn-app-guard.sh on` |
| Choose the work connection for Codex and other macOS apps | Use the normal WireGuard or Rutoll controls |

When the guard is off, public traffic it receives follows the Mac's current routes. Those routes can use Wi-Fi, Ethernet, or another VPN depending on the destination. The guard commands recycle the local listener so established streams reconnect. The dedicated Chrome profile and Telegram's configured SOCKS proxy still use the Docker port. For a normal browsing session, open regular Chrome. For normal Telegram routing, disable its proxy in Telegram.

The following terminal controls use the same controller as the menu.

```sh
cd "$HOME/Documents/mac-vpn-switcher"
./amnezia-docker/amnezia.sh status
./amnezia-docker/amnezia.sh connect
./amnezia-docker/amnezia.sh disconnect
```

## Maintenance and changes

### Change the Amnezia server or client profile

Keep a private copy of the previous export for rollback. Import the new export, then select **Off** followed by **Docker** or run the commands below. Starting Docker recreates the container so the bind mount uses the imported profile.

```sh
cd "$HOME/Documents/mac-vpn-switcher"
./amnezia-docker/amnezia.sh import-profile "/path/to/new-profile.conf"
./amnezia-docker/amnezia.sh off
./amnezia-docker/amnezia.sh connect
./amnezia-docker/amnezia.sh status
```

Repeat the HTTPS proxy probes. To return to the previous profile, reimport its export and select **Off**, then **Docker**.

### Know which file to edit

| To change | Source file or location |
| --- | --- |
| VPN server, peer, AmneziaWG options, or tunnel DNS | Import a new profile with `amnezia.sh import-profile` |
| Docker service, ports, mounts, and process privileges | [compose.yaml](compose.yaml) |
| HTTP and SOCKS5 listeners inside the container | [proxy.conf](proxy.conf) |
| Wireproxy version or Go builder | [image/Dockerfile](image/Dockerfile) and the image tag in [compose.yaml](compose.yaml) |
| Connect, disconnect, probes, or Chrome and Telegram shortcuts | [amnezia.sh](amnezia.sh) |
| Native AmneziaWG control and Docker handoff | [native-control.py](native-control.py) |
| Menu items, shield, and status polling | [switcher/main.swift](switcher/main.swift) |
| macOS proxy logic for Cursor and Claude | [vpn-app-proxy.py](../vpn-app-proxy.py) |
| Proxy installation and bypass commands | [vpn-app-guard.sh](../vpn-app-guard.sh) |
| Claude process startup options | [open-claude.sh](../open-claude.sh) |

If you change ports, keep the Compose host bindings, container listeners, controller URLs, guard upstream, and affected app settings in sync. Retain the loopback bind addresses. The local proxies use unauthenticated app connections.

### Use Compose directly for maintenance

The controller sets the private profile path and numeric IDs before invoking Compose. Define this helper from the project root when you need Compose inspection, an explicit build, or a config check.

```sh
cd "$HOME/Documents/mac-vpn-switcher"
vpn_root="$PWD"

amnezia_compose() {
  AMNEZIA_PROFILE="$HOME/Library/Application Support/Amnezia Switcher/profile.conf" \
  AMNEZIA_UID="$(id -u)" \
  AMNEZIA_GID="$(id -g)" \
    /usr/local/bin/docker --host unix:///var/run/docker.sock compose \
      --project-name amnezia-switcher \
      --file "$vpn_root/amnezia-docker/compose.yaml" "$@"
}

amnezia_compose ps
amnezia_compose port amnezia 8888
amnezia_compose port amnezia 1080
```

Expected port bindings are `127.0.0.1:8888` and `127.0.0.1:1080`. After editing the Dockerfile, run `amnezia_compose build amnezia` and then `./amnezia-docker/amnezia.sh connect`. To check whether Wireproxy accepts the current profile, run `amnezia_compose run --rm --no-deps amnezia --configtest`. Review config errors locally before sharing diagnostics because malformed fields can appear in an error.

### Update the menu or guard

- For controller, Compose, or Swift edits, choose **Quit Switcher**, then run `./amnezia-docker/install-switcher.sh`. The installer copies the controller and its dependencies into the app, updates the LaunchAgents, and reopens the switcher.
- The installed user guard runs copies of the shell and Python files under `~/Library/Application Support/vpn-app-guard`. After modifying their source, run `./vpn-app-guard.sh install` from the project root and recheck its status. Back up Cursor settings before reinstalling if you have customized its proxy keys. Use `./vpn-app-guard.sh backend docker` and `./vpn-app-guard.sh on` if you need to reselect that mode.

### Move the project folder

Quit the switcher, stop the Docker service, and move the checkout. From its new location, reinstall the guard and switcher. The private profile and Chrome data live under Application Support.

## Troubleshooting

| Symptom | Check and recovery |
| --- | --- |
| **Profile needed** | Import the saved client export. Check that the default private file exists with `stat`. If a different Terminal session overrides `AMNEZIA_PROFILE`, the menu app normally uses the default path. |
| **Could not read an AmneziaWG profile** | Re-export in native AmneziaWG format. Check that the file is a client profile with DNS, an endpoint and `0.0.0.0/0` among the allowed IPs. A short subscription URL needs to be exported as a client configuration first. |
| **Docker unavailable**, CLI not found, or socket error | Start Docker Desktop and repeat the version and Compose checks in step 1. Check the exact CLI and socket paths used by the controller. |
| Port binding error during connect | Inspect the owner of the affected port with `lsof -nP -iTCP:1080 -iTCP:8888 -iTCP:8877 -sTCP:LISTEN`. Resolve the conflict or update all references to that port together. |
| **Tunnel unavailable** | The service may be running while the tunnel check fails. Select **Off**, then **Docker**. Inspect `amnezia_compose ps` and `amnezia_compose logs --tail 40 amnezia` with the helper above. Verify that the peer hostname resolves and the peer's UDP endpoint is reachable with the active work VPN. If the same Amnezia peer profile is active elsewhere, disconnect that client or switch to a separate client profile. |
| Docker port works, `8877` refuses connections | Run `./vpn-app-guard.sh status` and `launchctl print "gui/$(id -u)/local.vpn-app-guard"`. Check the guard log and the LaunchAgent's paths. Use the active desktop user's Terminal and reinstall if needed. |
| `8877` returns `503` for public HTTPS | In Docker mode with the guard on, this is the expected result when the local Docker HTTP listener is down. Start Amnezia and test `8888` first. |
| Cursor reports a proxy error or reconnects repeatedly | Confirm `8877` returns CONNECT `200`, quit and reopen Cursor, and check its network diagnostics. Confirm the three proxy keys were written to the intended Cursor settings file. |
| Claude runs without the proxy | Quit Claude with **⌘Q**, launch through `./open-claude.sh`, and check guard status. Test a signed-in session inside the app. |
| Chrome uses the wrong exit | Open it via the shield menu. In that window, open `chrome://version` and check the profile path for `Amnezia Switcher/Chrome` and the command line for `socks5://127.0.0.1:1080`. |
| Telegram cannot connect | Check the SOCKS5 HTTPS probe, then check that Telegram's active proxy is SOCKS5 at `127.0.0.1:1080`. A previously saved proxy may still be selected. |
| Shield is missing or appears out of date | Reopen **Amnezia Switcher** from Spotlight. If it is missing after login, check `launchctl print "gui/$(id -u)/local.amnezia-switcher.login"` and rerun the switcher installer if the job is missing. |
| Codex stalls when Amnezia starts | Confirm the native macOS Amnezia connection is off and the work VPN is still connected. Compare `scutil --nc list` and `scutil --dns` before and after. If needed, turn the Docker tunnel off to recover and retest with one work VPN at a time. Codex requires an HTTPS/WebSocket path to `chatgpt.com`. [OpenAI network requirements](https://help.openai.com/en/articles/9247338-network-recommendations-for-chatgpt-errors-on-web-and-apps#websocket-requirements-for-chatgpt-and-codex) |

## Rollback and removal

### Pause Docker Amnezia

Run `./amnezia-docker/amnezia.sh disconnect` from the project root to stop the Docker tunnel. Select **Off** in the shield menu to disconnect both modes. For a temporary work session that needs Cursor or Claude to use macOS routing, separately run `./vpn-app-guard.sh off`. Use `on` when you want to require Amnezia again.

### Return Cursor and Claude to native Amnezia

Stop the Docker tunnel before connecting the same client profile in native Amnezia. From the project root, run the following commands and connect the native Amnezia app.

```sh
./amnezia-docker/amnezia.sh disconnect
./vpn-app-guard.sh backend native
./vpn-app-guard.sh on
./vpn-app-guard.sh status
```

The native backend expects the macOS AmneziaWG interface marker. Chrome's dedicated profile and the Telegram SOCKS configuration are tied to the Docker port. Open your normal browser profile and disable Telegram's local SOCKS proxy as needed. To return to the Docker setup, close the native tunnel, start Docker Amnezia, and choose `./vpn-app-guard.sh backend docker` again.

### Remove the setup

1. In Telegram, disable or remove the local SOCKS proxy. Quit the dedicated Chrome session. Quit Claude and reopen it normally if you want to clear its launch flags.
2. Quit the switcher. Stop and remove the Docker service with `amnezia_compose down` using the maintenance helper above. This removes this Compose project's container and network. The built image and private profile remain available for reuse.
3. Quit Cursor, then run `./vpn-app-guard.sh uninstall`. The command unloads the LaunchAgent, clears the guard's state markers, and removes its proxy settings from Cursor when Cursor is still configured for `127.0.0.1:8877`. If you had a prior proxy configuration, restore its original keys from the dated backup. Copy the whole backup over the current settings only if you want to discard settings changes made since that backup.
4. Unload the login launcher and native watcher with `launchctl bootout "gui/$(id -u)/local.amnezia-switcher.login"` and `launchctl bootout "gui/$(id -u)/local.amnezia-switcher.native-watch"`. Move their `.plist` files from `~/Library/LaunchAgents` and `~/Applications/Amnezia Switcher.app` to Trash in Finder.
5. To remove retained local data, review `~/Library/Application Support/Amnezia Switcher` first. It contains the private profile and the dedicated Chrome profile. The guard's installed files and log are under `~/Library/Application Support/vpn-app-guard` and `~/Library/Logs/vpn-app-guard.log`. Keep anything needed for backup or diagnostics before removing those files.

## What was verified on the original Mac

The setup was built on an Apple Silicon Mac running macOS 26.5.1, with Python 3.9.6, Swift 6.1.2, Docker Engine 20.10.14, and Compose v2.5.1. Those versions describe the original validation environment. For a fresh Docker installation, follow step 1's current-version guidance.

- The Docker HTTP proxy, Docker SOCKS5 proxy, and macOS app guard had matching Amnezia exits. The Mac's own exit address differed.
- WireGuard stayed connected while the Docker tunnel ran. Rutoll was disconnected during validation. Use the coexistence checks above to validate Rutoll separately.
- Both Docker proxy ports closed on disconnect, and the app guard returned `503`. In a separate test with a synthetic profile and an unreachable peer, both proxy listeners stayed open and their HTTPS requests failed.
- Cursor established connections to the guard and its API endpoint answered through it. Telegram established a connection to the SOCKS5 listener. Chrome launched with the dedicated profile and proxy flags. Claude launched with the app proxy flags. A signed-in Claude request and the UDP-dependent app features still need their own checks.
- The updated menu bar application launched and the live controller reported `Connected`. The menu bar inspection timed out during the original check. Open the shield and run step 8 to verify the visual control on your Mac.
