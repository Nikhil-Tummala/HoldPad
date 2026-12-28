# HoldPad

**Hold a key. Slide an edge.**

HoldPad is a macOS menu bar app that uses your built-in trackpad to adjust volume and display brightness. Your pointer stays free to move.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/trackpad-settings-dark.png">
  <img src="docs/screenshots/trackpad-settings-light.png" alt="HoldPad Trackpad Settings with a right Command activation picker and adjustable brightness and volume edge zones.">
</picture>

*Trackpad Settings: choose a modifier and size the two edge zones.*

## Features

- Adjust built-in display brightness from the left edge and volume from the right edge.
- Choose a left- or right-side activation modifier and resize either edge zone.
- Set sensitivity and direction for each edge independently, or disable an edge.
- Enable or disable controls from the menu bar. Launch at login is optional, and controls start off on every launch.
- Works locally, with no telemetry and no cursor freezing.

## Requirements

- An Apple silicon Mac running macOS 14 or later, with a built-in trackpad.
- A built-in display for brightness control and an audio output that supports software volume control.
- Input Monitoring permission. Accessibility permission is not required.
- Xcode to build from source.

Volume and brightness were verified on macOS 26.7.3. See [known limitations](CHANGELOG.md#known-limitations) for what is not supported or verified.

## Install from source

[v0.1.0-beta](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta) is a source-only pre-release. Clone the release tag or download the verified source ZIP from GitHub:

```sh
git clone --branch v0.1.0-beta https://github.com/Nikhil-Tummala/HoldPad.git
cd HoldPad
APP="$(sh poc/build-holdpad.sh)" && open "$APP"
```

## Use HoldPad

1. Click the HoldPad icon in the menu bar and choose **Trackpad Settings…**. HoldPad does not open a window or show a Dock icon at launch.
2. Add HoldPad under **System Settings → Privacy & Security → Input Monitoring**. In Settings, choose **Check Again** or reopen the app if macOS asks.
3. Keep the defaults or configure the edges and choose **Apply Settings**. Then choose **Enable controls**.
4. Hold right Command by itself, then touch down with one finger on an enabled edge and slide. By default, sliding away from you increases the level. Lift your finger or release the modifier to stop adjusting.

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
