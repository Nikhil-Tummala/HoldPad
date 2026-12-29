# Changelog

Notable changes are recorded here. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.2.0] - 2026-12-29

### Added

- Optional top-edge taps for Previous Track, Play/Pause and Next Track. Set the strip height and outer zone widths, or disable individual zones.
- A Settings control to request media-key posting permission only after opting in. Sliders do not require this permission.

### Changed

- The Swift package is now at the repository root. Build from source using `sh scripts/build-holdpad.sh`. Existing settings are retained; media controls start off.

### Known limitations

- Media controls were verified in Apple Music and YouTube in Chrome on macOS 26.7.3. macOS decides which player receives each event. Spotify and other players have not been verified.
- Individual media cancellation cases, slider coexistence and native gesture pass-through were not separately verified on hardware.
- Background pointer freezing remains deferred. The pointer can move during both adjustments and taps.

This is the first regular HoldPad release. The [release page](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.2.0) includes an Apple silicon DMG and a source ZIP. The app is ad-hoc signed and not Apple-notarized.

## [0.1.0-beta] - 2026-12-28

### Added

- Native macOS menu bar app for adjusting volume and built-in display brightness from the trackpad edges.
- Configurable side-specific modifier, edge widths, sensitivity, and direction, with per-edge enable controls and saved preferences.
- Input Monitoring setup, menu bar enable and disable controls, and emergency stop shortcuts (Esc three times or Control–Option–Command–Esc).
- Optional launch at login. HoldPad starts with controls off whether launched manually or at login.

### Known limitations

- Targets macOS 14 or later on Apple silicon. Volume and brightness were verified on macOS 26.7.3; other versions are not verified.
- Controls use the built-in trackpad and built-in display. Some audio outputs do not support software volume adjustment.
- Touch capture and built-in brightness use private macOS APIs. A macOS update may make those controls unavailable.
- Launch-at-login registration and relaunch, and recovery after sleep or loss of Input Monitoring, have not been verified on hardware.
- HoldPad leaves the pointer free to move. Background cursor freezing is not included.

This is a source-only pre-release. Build locally from the [installation guide](docs/INSTALLATION.md). No signed, notarized app is available for download.

[0.1.0-beta]: https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta
[0.2.0]: https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.2.0
