# Release notes

## v0.1.0-beta — initial public source release candidate

- Native SwiftUI/AppKit menu bar app for built-in trackpad volume and display brightness.
- Configurable left and right control zones, side-aware activation modifier, and independent sensitivity and direction. Layout settings are kept locally; controls always start off.
- Input Monitoring onboarding, an explicit Enable/Disable control, an emergency-stop control, and optional launch at login. HoldPad does not request Accessibility, send telemetry, or take over the pointer.

**Verified:** the user confirmed the installed app works on the tested Apple silicon Mac. The Phase 4D diagnostic recorded 163 successful volume writes and 63 brightness writes and restored both values. In the release smoke test, the user confirmed that finger lift, modifier release and second-finger arrival stopped adjustments, and that Esc×3 and ⌃⌥⌘Esc each disabled controls. The log recorded four capture starts, and volume restoration was independently read back. The release suite has 395 passing automated tests, including synthetic capture restarts.

**Limitations:** minimum deployment target macOS 14; the hardware findings are from macOS 26.7.3, not every supported OS or device. Built-in trackpad and built-in display only; some audio outputs have no writable main volume. The built-in brightness adapter and touch capture use private macOS APIs and may be unavailable on another version. Permission-loss and sleep/wake recovery, detailed keyboard/pointer/native gesture pass-through, launch-at-login registration and relaunch, longer restart sequences, and enabled CPU and memory use were not hardware-verified. Background cursor freezing and cursor crash recovery are deferred. The ordinary app keeps the chosen volume and brightness; forced termination is not a hardware restore mechanism.

**Install:** build locally from source using the [installation guide](docs/INSTALL_HOLDPAD.md). The ad-hoc beta archive is a review artifact. A Developer ID–signed, notarized public binary is not part of this source release candidate.
