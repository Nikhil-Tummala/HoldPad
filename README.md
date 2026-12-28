# HoldPad

**Hold a key. Slide an edge.** HoldPad is a native macOS menu bar utility for controlling volume and built-in display brightness with the built-in trackpad. Hold right Command by default, then slide one finger along the right edge for volume or the left edge for brightness. The pointer remains free to move.

**[v0.1.0-beta](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta) is a source-only pre-release.** It targets macOS 14+ on Apple silicon. Volume, built-in brightness, and restoration were demonstrated on macOS 26.7.3. See the [release notes](CHANGELOG.md) for what is verified and what is still open.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/trackpad-settings-dark.png">
  <img src="docs/screenshots/trackpad-settings-light.png" alt="HoldPad Trackpad Settings with a right Command activation picker and adjustable brightness and volume edge zones.">
</picture>

*Trackpad Settings, rendered off-screen from the native view and cropped to the activation and layout controls.*

## Install or build

- **Source build:** clone the [official HoldPad repository](https://github.com/Nikhil-Tummala/HoldPad) or download the verified ZIP from the [GitHub pre-release](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta). From the source folder, use the installed Xcode toolchain to build a locally ad-hoc-signed app:

  ```zsh
  APP="$(sh poc/build-holdpad.sh)" && open "$APP"
  ```

- **Binary options:** no app binary is attached to this pre-release. A public macOS binary is deferred until clean packaging, Developer ID signing, and notarization. See the [installation and distribution guide](docs/INSTALL_HOLDPAD.md).

## Set up

1. Click the **HoldPad icon in the menu bar** and choose **Trackpad Settings…**. HoldPad does not open a window or show a Dock icon at launch.
2. Add **HoldPad** in **System Settings → Privacy & Security → Input Monitoring**. The Settings window can open the pane and reveal the exact running app in Finder. If macOS asks, quit and reopen that same copy, then check again. HoldPad does not request Accessibility or record keyboard text.
3. Configure the modifier, edge widths, sensitivity and direction, then choose **Apply Settings**. **Enable controls** when ready. Quit or disable from the menu bar; Esc three times or ⌃⌥⌘Esc stops controls. Launch at login is optional, and controls begin **off** on every launch.

HoldPad runs locally, with no telemetry. External display brightness, background cursor freezing and media-key actions are outside this beta. Some audio outputs do not support native volume adjustment.

## Development and license

Run the safe automated suite with `cd poc && swift test`. The original icon is drawn by `poc/branding/DrawHoldPadIcon.swift`. Local release packaging is `sh poc/package-holdpad.sh`; it does not publish or install anything. See the [roadmap](docs/ROADMAP.md) and the [verified and unverified beta behaviour](CHANGELOG.md).

HoldPad is licensed under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for references used by the project.
