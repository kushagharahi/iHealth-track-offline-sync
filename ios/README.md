# BPTrack for iPhone (KN-550BT → Apple Health)

![Lock Screen Sync Notification](./notification_screenshot.png)

Native SwiftUI iOS app that connects directly to the **iHealth Track (KN-550BT)** blood pressure cuff over Bluetooth LE, calibrates the cuff's clock, downloads offline readings, filters out factory-reset dates & duplicates, and writes **Blood Pressure (Systolic/Diastolic)**, **Heart Rate**, and **Arrhythmia** metadata/symptoms directly into **Apple Health**.

<p align="center">
  <img src="./app_screenshot.png" width="300" alt="BP Track App Screenshot" />
</p>

## Day-to-Day Workflow
1. Take your blood pressure as normal (the cuff automatically activates Bluetooth on the result screen when finished) or press **M** once on the cuff.
2. **Even with your iPhone locked nearby**, iOS `CoreBluetooth` (`bluetooth-central` background mode) detects your paired cuff, downloads new readings in ~3 seconds, writes them straight into Apple Health, and shows a confirmation banner.
3. You can also open **BP Track** anytime and tap **Sync Cuff Now**.

> **Important iOS Background Rule:** Leave **BP Track** suspended in the background (swipe home / lock your phone—it uses 0% CPU while suspended). Do **not** swipe-kill it up in the iOS App Switcher (or hit Xcode's **Stop `■`** button), as iOS disables background Bluetooth wakeups for force-closed apps until you open the app once from the Home Screen.

### Built-in Safeguards
- **Zero duplicates**: Checks both a lock-safe local ledger (`synced_ledger.json`) *and* queries `HKHealthStore` (`±2s` window) before writing, so even deleting/reinstalling the app won't re-log old readings.
- **Skips factory-reset dates**: Automatically ignores readings taken before the cuff's clock was set (checks both the cuff's hardware `TIME_CALIBRATION` flag `record[10] & 0x01` and years `≤ 2024` like `2023-01-01`), while calibrating the cuff's clock on every sync.
- **Keeps cuff screen history intact**: Does not send `0x47` clear-memory, so you can still browse readings on the physical LCD.

---

## One-Time Setup (Free Apple ID + Wireless Auto-Resign)

### 1. Install Xcode & First Build (Wired Once)
1. Install **Xcode** (via Mac App Store or `brew install --cask xcodes-app`) and point CLI tools to it:
   ```bash
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   ```
2. Open `ios/BPTrack.xcodeproj` in Xcode.
3. Go to **Xcode → Settings → Accounts** and sign in with your free Apple ID.
4. Create `ios/LocalSigning.xcconfig` (gitignored) with your Team ID and a unique Bundle Identifier—or select your **Personal Team** directly under **BPTrack → Signing & Capabilities**:
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_TEAM_ID
   PRODUCT_BUNDLE_IDENTIFIER = com.yourname.ihealth.bptrack
   ```
5. On your iPhone, enable **Developer Mode** (`Settings → Privacy & Security → Developer Mode`).
6. Plug your iPhone into your Mac via USB **once**:
   - Trust the computer when prompted.
   - Press **Run (`⌘R`)** once to install **BP Track**, trust your developer certificate on iPhone (`Settings → General → VPN & Device Management`), open the app from your Home Screen, grant **Bluetooth** & **Apple Health** permissions, and press **M** on your cuff once to pair.
7. Unplug the USB cable!

### 2. Automate Weekly 7-Day Refresh via iPhone Shortcut (Zero Cables)
1. On your Mac, turn on SSH: **System Settings → General → Sharing → Remote Login (On)**.
2. Test wireless refresh from Terminal (with your iPhone unlocked on the same Wi-Fi):
   ```bash
   ./ios/resign.sh --force
   ```
3. Open **Shortcuts** on your iPhone → **Automation** tab → **`+`** → **App** (e.g., *When Safari or Mail is Opened*, **Is Opened**, **Run Immediately**):
   - Add action: **Run Script over SSH**
     - **Host**: `<your-mac-hostname>.local` (or your Mac's LAN IP)
     - **User / Auth**: your Mac login (SSH key recommended)
     - **Script**:
       ```bash
       /path/to/ihealth-track/ios/resign.sh
       ```
   - Because `resign.sh` checks `~/.bptrack_last_resign`, it exits in `<0.1s` on days 0–4 and only runs a ~4-second wireless refresh once every 5 days while your phone is already unlocked in your hand.
