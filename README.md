# mac-vpn-switcher

A macOS menu-bar app for switching between native and Docker-based Amnezia VPN and routing selected apps through the VPN.

- Switch between **Off**, **Docker**, and **Native** from the menu bar.
- Manage app-specific proxy routes and open a dedicated Chrome profile through Docker Amnezia.
- Optionally switch to a configured time zone while selected apps are running.

To get started, see the [installation and usage guide](amnezia-docker/README.md). The Docker tunnel requires Docker Desktop and an AmneziaWG client profile. The desktop app integrations are optional.

[Network Country for Chrome](chrome-network-country) shows the public exit country of each Chrome profile. It also works without the switcher.

## Screenshots

**Menu-bar switcher**

<img src="docs/screenshots/switcher-menu.png" alt="Amnezia Switcher menu in light mode with Docker selected and a time-zone badge on Chrome" width="366">

**App routing controls**

<img src="docs/screenshots/app-routing.png" alt="Apps via Amnezia window with per-app routing switches and a Chrome shortcut" width="570">

[MIT License](LICENSE)
