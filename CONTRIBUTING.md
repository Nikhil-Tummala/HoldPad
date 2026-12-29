# Contributing to HoldPad

HoldPad welcomes focused fixes, documentation improvements, and reports from different Mac models and macOS versions. For larger changes, open an issue before writing the implementation so we can agree on the behaviour and scope.

## Build and test

Fork and clone the repository. With Xcode selected, run from the project root:

```sh
APP="$(sh scripts/build-holdpad.sh)" && open "$APP"
```

Run the automated tests from the project root:

```sh
swift test
```

The automated tests do not need Input Monitoring or change sound or display levels. To try the app manually, follow the [installation guide](docs/INSTALLATION.md). Keep a record of any system settings you change so you can restore them afterward.

## Issues and pull requests

- **Bug:** report the HoldPad and macOS versions, Mac model, reproduction steps, and what you expected versus what happened. Include only relevant, redacted output. Do not upload personal logs, keyboard input, or credentials.
- **Feature:** describe the task you want to accomplish and your current workaround. A proposal is welcome even if you don't have an implementation in mind.
- **Pull request:** keep it focused and link a relevant issue. Explain the change and how you checked it. Update tests and user-facing docs where applicable; distinguish automated checks from observations on a real Mac.

Contributions are covered by the [MIT License](LICENSE). If your change uses third-party material, explain where it came from and check its license before including it. Keep existing [third-party notices](THIRD_PARTY_NOTICES.md) intact.
