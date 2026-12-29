# HoldPad

**Hold a key. Slide an edge.**

HoldPad is a macOS menu bar app that uses your built-in trackpad to adjust volume and display brightness or control media playback. Your pointer stays free to move.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/trackpad-settings-dark.png">
  <img src="docs/screenshots/trackpad-settings-light.png" alt="HoldPad Trackpad Settings showing a top media strip above the brightness and volume edges.">
</picture>

*Trackpad Settings with the optional top media strip enabled.*

## Features

- Adjust built-in display brightness from the left edge and volume from the right edge.
- Optionally tap the top edge for Previous Track, Play/Pause, and Next Track.
- Choose a left- or right-side activation modifier and resize either edge zone.
- Set sensitivity and direction for each edge independently, or disable an edge.
- Enable or disable controls from the menu bar. Launch at login is optional, and controls start off on every launch.
- Works locally, with no telemetry and no cursor freezing.

## Requirements

- An Apple silicon Mac running macOS 14 or later, with a built-in trackpad.
- A built-in display for brightness control and an audio output that supports software volume control.
- Input Monitoring permission. Optional media keys also require event-posting permission; the volume and brightness sliders do not.
- Xcode to build from source.

Volume, brightness and media keys were verified on macOS 26.7.3. Media playback was checked in Apple Music and YouTube in Chrome. See the [changelog](CHANGELOG.md) for limitations.

## Install

**[Download HoldPad v0.2.0 for Apple silicon](https://github.com/Nikhil-Tummala/HoldPad/releases/download/v0.2.0/HoldPad-0.2.0-macos-arm64.dmg)** ([SHA-256 checksum](https://github.com/Nikhil-Tummala/HoldPad/releases/download/v0.2.0/HoldPad-0.2.0-macos-arm64.dmg.sha256)). Open the DMG and drag **HoldPad.app** to **Applications**.

The app is **ad-hoc signed and not Apple-notarized**. If Gatekeeper blocks the download, build locally from source instead. With Xcode selected, run:

```sh
git clone --branch v0.2.0 https://github.com/Nikhil-Tummala/HoldPad.git
cd HoldPad
APP="$(sh scripts/build-holdpad.sh)" && open "$APP"
```

The source ZIP and checksum are also on the [release page](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.2.0). See [Installation](docs/INSTALLATION.md) for verification and setup.

## Use HoldPad

1. Click the HoldPad icon in the menu bar and choose **Trackpad Settings…**. HoldPad does not open a window or show a Dock icon at launch.
2. Add HoldPad under **System Settings → Privacy & Security → Input Monitoring**. In Settings, choose **Check Again** or reopen the app if macOS asks.
3. Keep the defaults or configure the edges and choose **Apply Settings**. Then choose **Enable controls**.
4. Hold right Command by itself, then touch down with one finger on an enabled edge and slide. By default, sliding away from you increases the level. Lift your finger or release the modifier to stop adjusting.
5. To use media keys, enable the top strip and apply the layout. Grant media-key access if macOS asks. Hold the same modifier and briefly tap and lift on a segment; no physical click is needed.

Choose **Disable controls** from the menu bar, press Esc three times, or press Control–Option–Command–Esc to turn off controls.

## Documentation

- [Installation](docs/INSTALLATION.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Changelog](CHANGELOG.md)
- [Roadmap](docs/ROADMAP.md)

## Contributing

Bug reports and focused contributions are welcome. Read the [contribution guide](CONTRIBUTING.md) to build the app, run the tests, or propose a change. Use [GitHub Issues](https://github.com/Nikhil-Tummala/HoldPad/issues) for bugs and feature requests.

## License

HoldPad is licensed under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
