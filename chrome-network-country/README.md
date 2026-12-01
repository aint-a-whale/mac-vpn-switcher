# Network Country for Chrome

See the public exit country for your Chrome profile in the toolbar. Hover over the two-letter badge for the country name or click it to refresh. The badge updates about once a minute and shows **?** when the lookup fails.

## Install

1. Download this repository with **Code → Download ZIP** and extract it, or use a local checkout.
2. In Chrome, open `chrome://extensions` and enable **Developer mode**.
3. Click **Load unpacked** and select the `chrome-network-country` folder.
4. Open Chrome’s **Extensions** menu and pin **Network Country**.

Repeat these steps in each profile you want to check, such as regular Chrome and the separate Docker Amnezia profile. Keep the unpacked folder in place. [Chrome’s local extension installation guide](https://developer.chrome.com/docs/extensions/get-started/tutorial/hello-world#load-unpacked)

The extension reads the IP-based country code from Cloudflare’s trace endpoint using that profile’s network route. Cloudflare sees the public exit IP as part of the request. The extension sends no account credentials and reads no browsing history.
