# PhoneBox for iPad

Automatic iPad/iPhone builds of the experimental **iOS app** from
[ersinkoc/phonebox](https://github.com/ersinkoc/phonebox). This lets you turn an iPad into a PhoneBox desk panel
using only a Windows PC: no Mac or Xcode needed.

**How it works**

- Every 6 hours, [a GitHub Actions workflow](.github/workflows/build.yml) checks PhoneBox for new commits.
- If the iOS app (`ios/`), the panel it shows (`android/app/src/main/assets/www/`) or this repo's iPad additions
  changed, it builds a new `PhoneBox.ipa` on a GitHub Mac runner and publishes it under [Releases](../../releases).
- It also updates [`altstore.json`](altstore.json). AltStore on the iPad follows this file, so it sees each new
  build and offers it as an update.

The IPA is unsigned. AltStore (or Sideloadly) signs it with your own Apple ID when it installs it.

## iPad additions

Each build adds a few things to upstream's iOS app that its Android app already has. They're in
[`patches/`](patches) and get applied by [`scripts/apply_patches.py`](scripts/apply_patches.py):

| Addition | What it does |
| --- | --- |
| **Keep awake** (`extras`) | Keeps the screen on while PhoneBox is open, so the iPad doesn't dim or lock on your desk. |
| **Live stream** (`stream`) | Opens the agent's live connection. Claude Code Allow/Deny prompts, notifications, page switches and stats arrive instantly instead of on the next one-second check. |
| **Native bridge** (`extras`) | Night screen and brightness rules set the real screen brightness, which goes back to normal when you leave the app. Also reports the iPad's battery to the PC (charge guard, battery widgets), follows your 12/24-hour setting, and plays haptics on iPhones. |
| **Dictation** (`dictation`) | The Dictation widget uses iOS speech recognition. iOS asks for microphone and speech permission the first time. |
| **App icon** (`icon`) | The PhoneBox icon instead of a blank one. Dropped automatically once upstream ships its own. |

**How each addition is applied:**

- Each addition finds its place by matching a line of upstream code. If an upstream change removes that line, the
  addition is skipped and the rest still go in.
- If the app doesn't compile with the additions, the workflow builds plain upstream instead.
- In both cases you still get the update. An issue titled **"iPad additions need attention"** opens in this repo,
  saying what was left out. It closes itself once every addition applies again.

> These builds are unofficial, and upstream calls the iOS app experimental. Some Android-only features are still
> missing, such as the light and proximity sensors, volume-key page flipping and screen pinning. Report app bugs to
> [ersinkoc/phonebox](https://github.com/ersinkoc/phonebox/issues) only if they also happen without the iPad
> additions below.

---

## One-time setup (Windows)

### 1. PhoneBox on the PC

1. Install the PhoneBox desktop agent if you haven't yet. In a normal PowerShell, run:
   `irm https://raw.githubusercontent.com/ersinkoc/phonebox/main/setup.ps1 | iex`
2. Open the settings page (tray icon, or <http://127.0.0.1:8765>). Under **General → Wi-Fi & Tailscale**, turn on
   **Let the phone connect without the USB cable**. Click **Save** and restart the agent if it asks.

### 2. AltStore on the iPad

AltStore installs apps under your Apple ID and re-signs them before they expire. With a free Apple ID, sideloaded
apps expire every 7 days, and AltStore refreshes them for you in the background.

1. On the PC, install **AltServer for Windows** from <https://altstore.io>. Follow its page for the iTunes and
   iCloud versions it needs; it lists them. Start AltServer. It runs in the system tray.
2. Connect the iPad with a cable, unlock it and tap **Trust**. In iTunes, open the iPad and tick
   **Sync with this iPad over Wi-Fi**. AltServer needs this to refresh apps without the cable.
3. AltServer tray icon → **Install AltStore** → your iPad. Sign in with your Apple ID.
4. On the iPad:
   - **Settings → General → VPN & Device Management**: trust your Apple ID.
   - On iPadOS 16 or later, turn on **Settings → Privacy & Security → Developer Mode** and restart when asked.

### 3. PhoneBox on the iPad

1. Open **AltStore → Sources → +** and add:

   ```
   https://raw.githubusercontent.com/HanishDasari/phonebox-ipad/main/altstore.json
   ```

2. Open the **PhoneBox for iPad** source and tap **Free** / **Install** on PhoneBox.
3. Open PhoneBox. Allow **Local Network** access when iOS asks; without it, the app can't reach your PC.
4. On the PC, go to PhoneBox settings → **Wi-Fi & Tailscale → Pair a phone over Wi-Fi**. On the iPad, tap
   **Scan the pairing QR code**. Check that the check code matches the one on the PC, then tap **Pair**.

A USB cable also works once you've paired over Wi-Fi. On Windows, the cable link needs **Apple Mobile Device
Support**, which iTunes installs.

---

## Staying up to date

- **New PhoneBox builds:** AltStore shows them under **My Apps → Updates**. Tap **Update**, or turn on automatic
  updates in AltStore's settings if your version has them.
- **The 7-day expiry:** keep AltServer running on the PC, with the iPad on the same Wi-Fi. AltStore refreshes
  apps in the background before they expire. If one does expire, open AltStore with the iPad near the PC and tap
  **Refresh All**.
- **If the builds stop:** GitHub emails you when a scheduled build fails. The [Actions tab](../../actions) shows
  each run. **Run workflow** (tick *force*) builds the latest PhoneBox right away.

### Without AltStore (manual)

Download `PhoneBox.ipa` from [Releases](../../releases) and install it with [Sideloadly](https://sideloadly.io)
using your Apple ID. You'll need to repeat this for each update, and every 7 days with a free Apple ID.

## Limits

- **Free Apple ID:** sideloaded apps expire after 7 days, and you can have at most 3 sideloaded apps at once
  (AltStore counts as one). A paid Apple Developer account ($99/yr) raises the expiry to a year.
- **Version numbers:** upstream keeps the app at `0.1.0`, so each build adds its run number (`0.1.0.<run>`).
  That's what lets AltStore see a newer version.

## License

PhoneBox is MIT licensed, © Ersin Koç. See [its LICENSE](https://github.com/ersinkoc/phonebox/blob/main/LICENSE).
The workflow and scripts in this repository are also MIT licensed.
