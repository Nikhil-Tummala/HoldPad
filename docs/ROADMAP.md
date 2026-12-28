# HoldPad roadmap

## Initial beta

Ship a small, native menu bar utility: built-in trackpad volume and built-in display brightness, with a configurable modifier, edge layout, sensitivity and direction. Keep controls off on launch and require an explicit enable. Input remains available to other apps. Distribute source under MIT; the separately signed binary path is described in the [installation guide](INSTALL_HOLDPAD.md).

## After the initial beta

1. Follow up on concrete hardware reports: cancellation, restart, permission recovery, login items, and enabled CPU and memory use. Publish only verified observations for each machine and build.
2. Expand compatibility evidence across supported macOS versions and output devices. Missing APIs or unwritable devices should disable only that action.
3. Consider additional actions and device support after the two current controls are reliable. No dates or features are promised.

Background cursor freezing and cursor crash recovery remain deferred. The foreground experiment is not a production background solution. The beta does not use cursor warping, active suppression or focus stealing.
