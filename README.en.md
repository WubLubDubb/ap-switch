# APSwitch

[简体中文](README.md) | **English**

A native macOS menu bar utility for inspecting the current Wi-Fi access point (BSSID), manually switching to another access point under the same SSID, and monitoring network health. Built with Swift 6, SwiftUI, CoreWLAN, and CoreLocation.

## Key Features

- **Strictly Manual Switching**: Performs a single switch only after you select a target AP, confirm the brief disconnect risk, and submit the Wi-Fi password. Never disconnects, reconnects, or retries automatically in the background.
- **Optional Network Health Monitor**: Runs lightweight read-only checks every 8 seconds (gateway ping latency, Wi-Fi DNS resolution, and direct HTTPS reachability without proxy). The menu bar antenna icon turns red after **3 consecutive failed checks** to balance fast feedback with noise filtering (toggleable anytime; never triggers automatic switching).
- **Optional AP Lock Guard**: Off by default. Click the lock icon on any AP row to lock by full BSSID. Silent with zero extra scanning while on the locked AP; if macOS roams away on the same SSID, APSwitch watches and automatically switches back once `target RSSI ≥ current RSSI` (with a 20s cooldown, auto-paused on other networks, one-click unlock).
- **Isolated Keychain Option**: Passwords live only in memory for a single association by default. Optionally check "Remember password in APSwitch Keychain" (off by default) to store credentials in an app-private Keychain service keyed by `SHA256(ssidData) + securityKind`, with a one-click **Forget Password** action. Never reads macOS system Wi-Fi Keychain entries.
- **Zero System Configuration Changes**: Never alters VPN, system proxies, DNS settings, preferred network order, or MDM profiles. Uses only public Apple frameworks with no privileged helpers.

## Requirements & Build

### Requirements

- macOS 15.0+ (verified on macOS 15.3 with Xcode 16.4 / Swift 6.1.2)
- Xcode 16+

### Build with Xcode

Open `APSwitch.xcodeproj`, select the `APSwitch` scheme, and run (`⌘R`) or execute the unit tests (`⌘U`).

### Build & Test via CLI

Use a dedicated `DerivedData` path to keep build artifacts out of the repository:

```zsh
# Run all mock unit tests (no Wi-Fi disconnection or real password required)
xcodebuild test \
  -project APSwitch.xcodeproj \
  -scheme APSwitch \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/APSwitch-DerivedData

# Build Release app bundle
xcodebuild build \
  -project APSwitch.xcodeproj \
  -scheme APSwitch \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/APSwitch-DerivedData
```

Install the built app into `/Applications`:

```zsh
cp -R /tmp/APSwitch-DerivedData/Build/Products/Release/APSwitch.app /Applications/
open /Applications/APSwitch.app
```

To launch at login, open **Settings** in the bottom-left corner of the APSwitch panel and toggle **Launch at Login** (uses native `SMAppService`, synced with **System Settings → Login Items & Extensions**).

### Signing & Build Configuration

- **Bundle ID**: `local.apswitch.APSwitch`
- **App Sandbox**: Disabled (`ENABLE_APP_SANDBOX = NO`), required for CoreWLAN scanning, disassociation, association, and Location Services authorization.
- **Code Signing**: Defaults to local ad-hoc signing (`CODE_SIGN_IDENTITY = "-"`), with no hardcoded personal Development Team ID.

## Usage

### 1. First-Time Location Authorization

macOS requires Location Services permission for CoreWLAN to expose SSID and BSSID values:

1. Launch `APSwitch.app` and click the antenna icon in the menu bar.
2. Click **Request Location Permission** and allow access in the system prompt.
3. If previously denied, click **Open Location Settings** and enable `APSwitch` under **System Settings → Privacy & Security → Location Services**.

> Location permission is used solely to read Wi-Fi access point identifiers and verify switch outcomes. Geographic coordinates are never collected or uploaded.

### 2. Inspect Access Points & Network Health

- Opening the panel shows the latest cached state immediately and refreshes asynchronously.
- The currently connected AP is pinned at the top; other candidates sharing the same SSID are sorted by descending RSSI with full BSSID, band, channel, and signal strength. Expand any row to view its security mode.
- When **Anomaly Monitor** is enabled, the panel shows live gateway latency and probe status. Any gateway timeout, high latency (≥ 300 ms), DNS failure, or direct HTTPS probe failure turns the menu bar icon red.

### 3. Manual Switch & "Wait for Stronger Signal"

1. Click any non-current candidate row to open the native confirmation dialog showing source/target BSSID, channel, live RSSI, and brief disconnect notice.
2. Enter the current Wi-Fi password (optionally check **Remember in APSwitch Keychain**, off by default) and choose:
   - **Switch Now**: Immediately execute a single standard switch;
   - **Wait for Stronger Signal**: Poll every 2.5s within a bounded window and automatically trigger a switch once `target RSSI ≥ current RSSI` (automatically stops on success, timeout, or max attempts; both timeout 30–120s and max attempts 1–3 are configurable in **Settings**, and you can cancel or switch immediately at any time);
   - **Cancel**: Preserve the current connection without disconnecting.
3. Each switch executes strictly once:
   `Pre-disconnect re-validation → Single disassociate → Wait for offline → Fresh rescan → Single associate → 5 consecutive 1-second verification hits (up to 15s)`
4. The candidate list merges same-SSID APs seen within the last 2 minutes to prevent 5 GHz DFS channels (such as channel 64) from disappearing due to occasional passive-scan misses. Closing the panel never cancels an active switch or wait task.

### 4. Failure Recovery

- If the target disappears after disassociation, scanning fails, or the Mac remains offline after the 15-second verification window, APSwitch reports the actual state and provides **Open Wi-Fi Settings** and **Re-check** buttons.
- Reconnect manually via the macOS Wi-Fi menu if needed; APSwitch never silently issues a second association attempt.

## Uninstall (Clean & Transparent Footprint)

APSwitch keeps all local data strictly within well-defined locations:
- App bundle: `/Applications/APSwitch.app`
- 7-day rolling diagnostic logs: `~/Library/Logs/APSwitch/` (`apswitch-YYYY-MM-DD.jsonl`, recording only anomalies, roaming events, and switch outcomes — never passwords; files older than 7 days are automatically pruned)
- App-private Keychain entries (only if you opted in): `local.apswitch.APSwitch.wifi-password`
- Login item (only if enabled): native `SMAppService`

**One-click clean uninstall**: Open **Settings → Clean Data & Uninstall…** in the panel. After confirmation, APSwitch unregisters Launch at Login, deletes all app-private Keychain passwords, removes `~/Library/Logs/APSwitch`, clears preferences, moves the app bundle to Trash, and quits. No system network settings need to be rolled back.

## Known Limitations

- Initial support targets personal passphrase Wi-Fi networks (e.g., WPA/WPA2 Personal Mixed and WPA2/WPA3 Personal). Enterprise 802.1X, open networks, and unknown security modes are read-only, and security downgrades are strictly blocked.
- APSwitch cannot permanently lock a BSSID or block enterprise wireless controllers from steering macOS via 802.11v BTM later. If macOS roams, APSwitch simply updates the displayed AP without auto-reconnecting.
- Under macOS 15 public CoreWLAN APIs, the kernel's `WCLJoinCandidateSelector` still ranks same-SSID candidates by live RSSI during association. If a chosen target AP is significantly weaker than another nearby AP on the same band, macOS may re-associate to the stronger AP; APSwitch honestly reports the miss and displays the actual connected AP.
- Five consecutive BSSID hits verify short-term Wi-Fi association only; verify internet or intranet reachability separately.

## License

Released under the [MIT License](LICENSE).
