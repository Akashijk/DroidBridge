<p align="center">
  <img src="desktop/Assets/banner.png" alt="DroidBridge" width="680">
</p>

<h1 align="center">DroidBridge</h1>

<p align="center">
  <strong>A fast, native macOS two-pane file manager for Android over USB ADB — no MTP, no companion app, no cloud.</strong>
</p>

<p align="center">
  <a href="https://github.com/Akashijk/DroidBridge/releases/latest">
    <img src="https://img.shields.io/github/v/release/Akashijk/DroidBridge?style=for-the-badge&color=2ea44f" alt="Latest Release">
  </a>
  <img src="https://img.shields.io/badge/macOS-12.0%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 12.0+">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-blue?style=for-the-badge" alt="Universal">
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-MIT-yellow?style=for-the-badge" alt="MIT License">
  </a>
</p>

<p align="center">
  <strong><a href="https://github.com/Akashijk/DroidBridge/releases/latest">Download DroidBridge for macOS</a></strong>
  <br>
  Free and open source · No subscriptions · Apple Silicon and Intel
</p>

---

## Why DroidBridge?

DroidBridge started as a personal project to make transferring ROMs, media, and backups between my Mac and my AYN Thor less frustrating. If you have struggled with MTP on macOS, DroidBridge offers an alternative: a native file manager that uses USB ADB instead.

**DroidBridge** talks directly to your Android device over USB ADB using a lightweight native macOS interface:

- **Native macOS app** — built in Swift & AppKit (~3 MB universal binary for Apple Silicon and Intel).
- **No Android app required** — works out of the box with standard USB Debugging.
- **Built for big transfers** — handles files over 4 GiB, nested folders, Unicode filenames, and removable SD cards.
- **Data protection by design** — transfers copy rather than move files, replacements are staged and SHA-256 verified, and interrupted transfers can recover at the file level without retransferring verified completed files.
- **Local & private** — no accounts, no telemetry, no cloud servers.

---

## Screenshots

<p align="center">
  <img src="docs/screenshots/main-window-dark.png" alt="DroidBridge dual-pane interface in Dark Mode" width="820">
</p>

<details>
<summary><strong>More screenshots (Light Mode &amp; Finder "Copy to Android" picker)</strong></summary>
<br>
<p align="center">
  <img src="docs/screenshots/main-window-light.png" alt="DroidBridge dual-pane interface in Light Mode" width="820">
</p>
<p align="center">
  <img src="docs/screenshots/finder-copy-to-android.png" alt="Finder Copy to Android destination chooser" width="540">
</p>
</details>

---

## Download & Install

1. Download the latest **macOS universal DMG** (for 1.0, `DroidBridge-1.0.0-macos-universal.dmg`) from [**Releases**](https://github.com/Akashijk/DroidBridge/releases/latest).
2. Open the DMG and drag **DroidBridge.app** into **Applications**.
3. Open **DroidBridge** and follow **Help → Setup and ADB** if `adb` isn't already installed on your Mac.

> **First launch (macOS Gatekeeper):** DroidBridge is ad-hoc signed (`codesign --sign -`) rather than Apple-notarized. On first launch, macOS may say the app cannot be verified. Open **System Settings → Privacy & Security**, scroll to the **DroidBridge** notice, and click **Open Anyway** (or right-click **DroidBridge.app → Open**). Only approve a copy you trust and obtained from the official release page. There is no need to disable Gatekeeper system-wide.

### Requirements
- **macOS 12.0+** (Apple Silicon or Intel)
- **Android Platform-Tools (`adb`)** — DroidBridge's built-in setup wizard can detect an existing install, install via Homebrew, or import Google's official `platform-tools` ZIP.
- An Android device with **USB Debugging** enabled and a USB **data** cable.

### Connect your Android device

1. Enable Developer Options and USB Debugging in your Android device's settings.
2. Connect the device to your Mac using a USB data cable.
3. Unlock the device and accept the USB debugging authorization prompt for your trusted Mac, if prompted.
4. Open DroidBridge, select your device, and begin browsing or copying files.

USB debugging grants your computer additional access to the device. Only authorize computers you trust. You can disable USB debugging when you are finished using DroidBridge.

### Device compatibility

| Device or platform | Status |
| --- | --- |
| AYN Thor Max | Primary development device |
| Other AYN, Retroid, and Android handhelds | Community compatibility reports welcome |
| Android phones and tablets | Intended to work with supported ADB-accessible storage; compatibility may vary |
| Apple Silicon Mac | Native arm64 build |
| Intel Mac | Native x86_64 build |

The application targets macOS 12.0 and later. Universal build support does not mean every macOS version, Mac model, or Android device has been physically validated. Please include your device and OS versions when reporting compatibility results.

---

## Features

### Dual-Pane File Management
- Side-by-side **Mac** and **Android** panes with **Details** (expandable folders), **List**, **Grid**, and **Large Icons** views.
- Storage usage bars for both Mac and Android volumes, including an internal/removable SD storage switcher.
- Bookmarks, live search filtering, show/hide hidden files, sorting by name/size/type/modified, and an optional **Details Inspector** with on-demand folder size & SHA-256 checksums.
- **Quick Look** (`Space`) for both Mac and Android files (regular files up to 64 MiB).
- Full **System / Light / Dark** appearance support.

### Native Finder Integration
- Drag and drop files and folders directly between Finder and DroidBridge.
- Copy/paste with `⌘C` / `⌘V`, plus **Copy to Finder Clipboard** for Android files.
- Optional **Finder Services (`Copy to Android`)** — right-click any files or folders in Finder to pick an Android device and destination folder, even when DroidBridge is closed. Enable or remove anytime from **DroidBridge → Finder Services…**.

### Dependable Transfers & Recovery
- **Copy-only transfers** — originals are never deleted automatically. Use **Rename**, **New Folder**, or confirmed **Delete** explicitly when needed.
- **Transfer queue & file-level resume** — pause, resume, or recover after an unplug/restart without retransferring verified completed files.
- **Retry Failed Files** — localized errors don't abort healthy files; retry just the failed items in one click.
- **Balanced verification** — file-size verification on ordinary copies, optional full **Verify SHA-256**, and **mandatory SHA-256 verification** before replacing any existing file.
- **Conflict handling** — **Replace** (staged & verified), **Skip**, **Keep Both**, or apply to remaining conflicts.

---

## Data Protection & Privacy

DroidBridge does not automatically delete source files after copying. Explicit file-management actions, such as Delete and Rename, remain available.

Ordinary copies are checked by file size; full SHA-256 verification is available as an option and is required for replacing existing files. Replacements are staged before the existing destination is replaced. Interrupted jobs can recover at file boundaries, and failed files can be retried individually.

DroidBridge does not require an account, upload files to a cloud service, or collect telemetry. Transfers take place locally over ADB. As with any file-management tool, keep independent backups of irreplaceable data.

## Known Limitations

- USB debugging is required; DroidBridge is not an MTP client.
- Transfers are copy-only. File-level recovery may restart an incomplete file rather than resume at its last byte.
- Android permissions and storage restrictions still apply. Not every protected directory is accessible through standard ADB.
- Transfer speed depends on the USB connection, device, storage medium, and verification settings.
- Quick Look is limited to regular files up to 64 MiB.
- Releases are ad-hoc signed, not Apple-notarized. See the first-launch instructions above.

## Troubleshooting & Bug Reports

**Device not detected?** Check that USB debugging is enabled, the device is unlocked, the cable supports data, and the Mac has been authorized. Use **Help → Setup and ADB** to check the ADB installation.

You can also run `adb devices -l` in Terminal if ADB is installed and available on your PATH. A device listed as `unauthorized` needs authorization on the Android device.

**Transfer interrupted?** Reconnect the same device and use the transfer queue's recovery or retry controls. Review any conflict or recovery messages before continuing.

For bugs, feature requests, and compatibility reports, please [open a GitHub issue](https://github.com/Akashijk/DroidBridge/issues) with:

- DroidBridge version and macOS version (including Apple Silicon or Intel)
- Android device model and Android version
- Internal storage or removable SD card
- Steps to reproduce, expected behavior, and actual behavior
- Relevant error messages or logs, with personal paths, device identifiers, and other sensitive information removed

---

## Build from Source

Requires Apple Command Line Tools (`xcode-select --install`). Full Xcode is not required.

```bash
# Build universal build/DroidBridge.app
./build.sh

# Or build and install directly to ~/Applications
bash "Install DroidBridge.command"

# Build universal DMG + ZIP in dist/
./package.sh
```

---

## AI Development Transparency

DroidBridge is an openly AI-assisted software project. The majority of the codebase was generated with AI coding assistants, including OpenAI Codex, Google Gemini, and locally hosted models.

I directed the product design, feature requirements, scope, architectural decisions, and release decisions. Development included multiple rounds of AI-assisted code review, defect remediation, automated regression testing, and physical-device testing efforts.

These reviews and tests are not a formal third-party security audit and do not guarantee that the software is free of defects. The released source code is publicly available for inspection, and independent reviews, contributions, and bug reports are welcome.

AI assistance is disclosed as part of my commitment to transparency about how DroidBridge was developed and maintained.

---

## Support & License

<p align="center">
  <img src="desktop/Assets/mascot.png" alt="Opposite of Serious" width="120">
</p>

Made by **Opposite of Serious**. Released under the [MIT License](LICENSE).

DroidBridge is free to use. If it saves you time and you would like to support continued development, you can [buy me a beer on Ko-fi](https://ko-fi.com/akashijk). Donations are entirely optional.
