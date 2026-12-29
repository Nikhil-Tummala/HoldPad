# Troubleshooting

## HoldPad opens without a window

HoldPad runs in the menu bar. Click its icon and choose **Trackpad Settings…**. There is no Dock icon.

## Input Monitoring appears enabled, but controls are off

Check **System Settings → Privacy & Security → Input Monitoring**. If the listed copy is correct, choose **Check Again** in HoldPad, or quit and reopen that copy if macOS asks.

After rebuilding or replacing a locally signed copy, macOS may still show the old permission while rejecting the app you just opened:

1. Use **Reveal This App** in Trackpad Settings to identify the running copy, then quit HoldPad.
2. Remove the old HoldPad entry from Input Monitoring. Add and enable the copy you intend to run.
3. Reopen that copy without rebuilding, then choose **Check Again**. Accessibility is not needed to recover Input Monitoring or use the sliders.

If the stale entry persists, quit HoldPad and reset only its Input Monitoring entry. Run this only if you intend to clear the existing grant:

```sh
tccutil reset ListenEvent org.holdpad.app
```

Add the same app to Input Monitoring again and reopen it. The reset clears consent; it does not grant access. Older builds with the same bundle identifier may also need to be granted access again.

## Sliding an edge does nothing

- Check that controls and the intended edge are enabled. Choose **Apply Settings** after changing the layout.
- Hold the configured modifier by itself before setting down one finger on the edge. A finger already on the pad and a two-finger gesture do not start an adjustment.
- Brightness support is limited to the built-in display. Some audio outputs, such as HDMI devices, do not offer a writable volume control. After changing audio output, disable and re-enable controls to pick up the new device.

## HoldPad does not open at login

Check **Launch at login** in Trackpad Settings and **System Settings → General → Login Items & Extensions**. If macOS is waiting for approval, review the entry there. Use one copy of HoldPad in Applications. Logging in never enables trackpad controls automatically.

## Tapping a media zone does nothing

- Enable the top strip and the individual zone, choose **Apply Settings**, then re-enable controls. Hold the chosen modifier before touching the trackpad and use a quick tap, not a held finger or slide.
- Check the media permission status in Trackpad Settings. **Request Media Key Access…** is for sending system media keys, not for detecting the modifier. On supported macOS versions, the grant may appear under Accessibility. It is not required for volume or brightness.
- macOS routes media keys to the current player. Start playback in the intended app; Previous and Next need a queue or playlist. Pause other players if the wrong one responds. Apple Music and YouTube in Chrome were verified on macOS 26.7.3; other players may behave differently.
