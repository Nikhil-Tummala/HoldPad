# Installation

HoldPad targets macOS 14 or later on Apple silicon. It uses the built-in trackpad and controls built-in display brightness and supported audio outputs. The beta is source-only; there is no signed, notarized app to download.

## Build from source

Install [Xcode](https://developer.apple.com/xcode/) and make sure its command-line tools are selected. Then run:

```sh
git clone --branch v0.1.0-beta https://github.com/Nikhil-Tummala/HoldPad.git
cd HoldPad
APP="$(sh poc/build-holdpad.sh)" && open "$APP"
```

Alternatively, download the source ZIP and its checksum from [Releases](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta). Keep the two files in the same folder and verify the download before extracting:

```sh
shasum -a 256 -c HoldPad-0.1.0-beta-source.zip.sha256
```

From the extracted folder, run `APP="$(sh poc/build-holdpad.sh)" && open "$APP"`. The script makes a locally signed app. Quit it before moving it to Applications if you prefer to keep it there. Use one copy so macOS can associate permissions with the copy you actually run.

## First launch

1. Open **Trackpad Settings…** from the HoldPad menu bar icon.
2. In **System Settings → Privacy & Security → Input Monitoring**, add and enable the copy of HoldPad you are running. HoldPad can open this pane and reveal its app in Finder. Accessibility permission is not needed.
3. Choose **Check Again** or quit and reopen the same copy if macOS asks. Configure the edge controls, choose **Apply Settings**, and then **Enable controls**.

HoldPad starts with controls off. If you choose **Open at Login** in Trackpad Settings, approve the item in macOS if asked. This opens HoldPad at login but does not enable its controls.

For permission, device, and login issues, see [Troubleshooting](TROUBLESHOOTING.md).

## Uninstall

Remove the login item from Trackpad Settings if you registered one, quit HoldPad, and move the app to Trash. You can also remove its Input Monitoring entry in System Settings.
