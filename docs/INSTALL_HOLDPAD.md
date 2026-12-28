# Install HoldPad v0.1.0-beta

The [source-only beta](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta) targets Apple silicon and macOS 14 or later. macOS 26.7.3 is the version verified on hardware. No app binary is attached. Build from the official source below; the separately reviewed ad-hoc app remains local.

## Distribution options

**Build from source.** Clone the [official GitHub repository](https://github.com/Nikhil-Tummala/HoldPad) or download the source ZIP and its checksum from the [pre-release](https://github.com/Nikhil-Tummala/HoldPad/releases/tag/v0.1.0-beta). If you downloaded the ZIP, put both files in the same folder and run:

```zsh
shasum -a 256 -c HoldPad-0.1.0-beta-source.zip.sha256
```

Extract the verified ZIP. With Xcode selected, run from the source folder:

```zsh
APP="$(sh poc/build-holdpad.sh)" && open "$APP"
```

This creates an ad-hoc-signed app locally, with no Developer ID credentials needed. Keep that copy stable when granting Input Monitoring. Its MIT license and third-party notices are included in the bundle.

**Public signed binary.** A maintainer can build the intended architecture, sign with **Developer ID Application** and the hardened runtime, notarize via Apple's notary service, staple the ticket to the distributable item, and verify Gatekeeper on a clean Mac. Publish a checksum alongside any approved ZIP or DMG. This is a separate, authorised signing and publishing step; it has not been done for this candidate. See Apple's [customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) and [distributing outside the Mac App Store](https://developer.apple.com/developer-id/) guides. Never place signing credentials in the repository or release files.

## First launch

1. Use the **HoldPad.app** produced by your local build. Move it to **Applications** if you want to test launch at login. Quit any other running copy first and keep one installed copy. If Gatekeeper rejects a transferred binary, build locally or wait for a signed, notarized build; do not remove quarantine or disable system protections.
2. Find the small trackpad icon in the menu bar, then open **Trackpad Settings…**. The app starts with controls off and has no Dock icon.
3. Open **System Settings → Privacy & Security → Input Monitoring** from HoldPad. Add and enable **the running copy** of HoldPad; use **Reveal This App** if you need its location. Quit and reopen the same app if macOS asks. No Accessibility grant is needed. If **Enable controls** stays disabled despite the switch being on, see [Stale Input Monitoring entries](#stale-input-monitoring-entries) below.
4. Configure the edge controls, apply settings, then choose **Enable controls**. By default, hold right ⌘ by itself, wait a beat, and slide one finger along the left (brightness) or right (volume) edge. Move away from you to increase the level. The ordinary app keeps any new levels when stopped.
5. To opt in to launch at login, use **Open at Login** in Trackpad Settings. If macOS requires approval, open **Login Items** and review the entry there. Launching at login never enables trackpad controls automatically.

To remove HoldPad, remove its login item in Trackpad Settings if registered, quit the app, and move it to Trash. You can remove its Input Monitoring entry separately in System Settings. Any removal or permission change is your action. See `LICENSE` and `THIRD_PARTY_NOTICES.md` in the archive.

## Stale Input Monitoring entries

After replacing an ad-hoc-signed build, macOS may still show HoldPad as allowed while rejecting the app's current signature. Turning on Accessibility will not fix this. Quit all HoldPad copies, remove the old **HoldPad** entry under **Input Monitoring**, and add the exact installed `/Applications/HoldPad.app`. Reopen that copy and choose **Check Again**.

If the stale entry survives removal and re-addition, quit HoldPad and run this optional, narrowly scoped reset **only if you intend to clear HoldPad's existing Input Monitoring grant**:

```zsh
tccutil reset ListenEvent org.holdpad.app
```

No `sudo` is needed. This clears consent; it does not grant anything. Older builds with the same bundle identifier may need a new grant if used later. Add the same installed beta back in Input Monitoring and reopen it **without rebuilding or re-signing**. During testing, restart with the attended-mode launch instructions rather than opening the normal app. This process recovered the installed v0.1.0-beta on the development Mac.
