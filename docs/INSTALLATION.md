# Installation

HoldPad targets macOS 14 or later on Apple silicon. It uses the built-in trackpad and controls built-in display brightness and supported audio outputs.

## Install from the DMG

1. Download the [Apple silicon DMG](https://github.com/Nikhil-Tummala/HoldPad/releases/download/v0.2.0/HoldPad-0.2.0-macos-arm64.dmg) and its [SHA-256 file](https://github.com/Nikhil-Tummala/HoldPad/releases/download/v0.2.0/HoldPad-0.2.0-macos-arm64.dmg.sha256) into the same folder. To verify the download, run this from that folder:

   ```sh
   shasum -a 256 -c HoldPad-0.2.0-macos-arm64.dmg.sha256
   ```

2. Quit any running copy of HoldPad. Open the DMG and drag **HoldPad.app** onto the **Applications** shortcut.
3. Eject the disk image, then open HoldPad from **Applications**.

The app is **ad-hoc signed and not Apple-notarized**. Gatekeeper may warn about or block a downloaded copy. If it blocks HoldPad, use the local source build below. The MIT license and third-party notices are included in the app bundle.

## Build from source

Install [Xcode](https://developer.apple.com/xcode/) and make sure its command-line tools are selected. Clone the release tag and build from the repository root:

```sh
git clone --branch v0.2.0 https://github.com/Nikhil-Tummala/HoldPad.git
cd HoldPad
APP="$(sh scripts/build-holdpad.sh)" && open "$APP"
```

Alternatively, download the source ZIP and its checksum from the [v0.2.0 release](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.2.0). Keep the two files in the same folder and verify the download before extracting:

```sh
shasum -a 256 -c HoldPad-0.2.0-source.zip.sha256
```

Extract the ZIP and run `APP="$(sh scripts/build-holdpad.sh)" && open "$APP"` from its source folder. The script makes a locally signed app. Quit it before moving it to Applications if you prefer to keep it there. Use one copy so macOS can associate permissions with the copy you actually run.

## First launch

1. Open **Trackpad Settings…** from the HoldPad menu bar icon.
2. In **System Settings → Privacy & Security → Input Monitoring**, add and enable the copy of HoldPad you are running. HoldPad can open this pane and reveal its app in Finder. Accessibility permission is not needed for the volume or brightness sliders.
3. Choose **Check Again** or quit and reopen the same copy if macOS asks. Configure the edge controls, choose **Apply Settings**, and then **Enable controls**.

HoldPad starts with controls off. If you choose **Open at Login** in Trackpad Settings, approve the item in macOS if asked. This opens HoldPad at login but does not enable its controls.

## Optional media keys

In Trackpad Settings, turn on **Use the top edge for media controls** and choose **Apply Settings**. If needed, use **Request Media Key Access…** and allow the copy you intend to run in the macOS permission pane. This is separate from Input Monitoring. You can leave media keys off and keep using the sliders without granting event-posting permission.

For permission, device, and login issues, see [Troubleshooting](TROUBLESHOOTING.md).

## Uninstall

Remove the login item from Trackpad Settings if you registered one, quit HoldPad, and move the app to Trash. You can also remove its Input Monitoring entry in System Settings.
