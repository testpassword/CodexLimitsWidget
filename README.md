# CodexLimitsWidget[^vibe]

![preview](Resources/preview.jpeg)

A native macOS app with WidgetKit desktop widgets that show Codex limits and
credit details without opening an interactive Codex CLI session.

The widget uses `codex app-server` and the `account/rateLimits/read` method, so
it reads the same source of data that backs `/status` in the Codex CLI.

**CodexLimitsWidget is an independent project and is not affiliated with,
endorsed by, or sponsored by OpenAI.**

## Contents

- `Sources/CodexLimitsHost.swift` - a small host app that syncs an auth snapshot.
- `Sources/CodexLimitsWidget.swift` - the WidgetKit extension that reads and renders limits.
- `Sources/WidgetStorage.swift` - shared access to the widget's local state.
- `Resources` - `Info.plist`, entitlements, and the app/widget icon.
- `codex-limits` - a CLI script for printing limits without the interactive TUI.
- `build-widget.sh` - builds the `.app` bundle.
- `install-widget.sh` - builds, installs into `/Applications`, and registers the widget.

## Requirements

- macOS with WidgetKit desktop widget support.
- Apple Silicon target (`arm64-apple-macosx14.0` in `build-widget.sh`).
- Installed `swiftc` / `Xcode Command Line Tools`.
- Installed and authenticated [`Codex CLI`](https://developers.openai.com/codex/cli).

## Build

```sh
./build-widget.sh
```

The app bundle is created at:

```text
build/Codex Limits.app
```

## Install

```sh
./install-widget.sh
```

The script:

- rebuilds the app;
- installs it to `/Applications/Codex Limits.app`;
- removes the old `/Applications/CodexLimits.app` bundle if it is still present;
- registers the app through Launch Services;
- opens the host app.

After installation, open the macOS widget gallery and search for `Codex Limits`.
The app provides three square widgets: `Codex Limits`, which shows relative reset
times; `Codex Reset Times`, which shows the clock time or date when limits reset;
and `Codex Credits`, which shows the credit balance and available rate-limit
resets. The wide `Codex Overview` widget shows all of those details together.[^gatekeeper]

## Authentication

The WidgetKit extension runs in a sandbox and does not read the user's
`~/.codex/auth.json` directly. Instead, the host app copies a short auth snapshot
into the widget extension's Application Support directory on launch and when the
`Refresh Widget` button is pressed. The container location is resolved at runtime
from the bundled widget extension.

The snapshot stores only:

- access token;
- account id;
- plan type;
- update timestamp.

The refresh token is not copied.

## Refresh cadence

The widget asks WidgetKit to refresh its timeline every 5 minutes. macOS may
delay or throttle widget updates, so this is a requested cadence rather than a
strict timer. Opening the host app normally requests an earlier timeline reload.

By default, HTTP 401 or 403 pauses polling across all four widgets. The widget keeps the
last successful limits and credits for the same account and adds the error code
to the original update time, for example `Updated 14:32 · 401`. If no data is
cached, it shows `Updated — · 401`. The pause survives restarts.

Press `Refresh Widget` in the host app to sync credentials and retry. Opening the
app alone leaves the pause in place. Another 401 or 403 pauses polling again.

Turn on `Retry automatically after 401 or 403` to resume a paused widget and
keep trying on the normal refresh schedule. The last successful data and error
code remain visible after a 401 or 403 in either mode. Turning retries off while
the error is active stops further requests. The setting persists across restarts.

## Test refresh behavior

The tests use temporary storage and simulated responses. They do not contact
the server.

```sh
mkdir -p build
swiftc -D WIDGET_TESTS -parse-as-library -target arm64-apple-macosx14.0 \
  Sources/WidgetStorage.swift Sources/CodexLimitsWidget.swift \
  Tests/WidgetRefreshTests.swift -o build/WidgetRefreshTests
build/WidgetRefreshTests
```

## CLI

Print limits in the terminal:

```sh
./codex-limits
```

Print the raw JSON response:

```sh
./codex-limits --json
```

Show all buckets if the Codex CLI returns more than one:

```sh
./codex-limits --all
```

## Troubleshooting

If the widget appears but does not show limits:

1. Open `/Applications/Codex Limits.app`.
2. Press `Refresh Widget`.
3. Make sure the `codex` CLI is authenticated and available from `PATH`.
4. Rebuild and reinstall:

```sh
./install-widget.sh
```

## Contributors

- [Artemy Kulbako](https://github.com/testpassword) maintains Codex Limits.
- [OpenAI Codex](https://github.com/openai/codex) contributed code, tests, and Russian localization for version 0.4.0.

## License

The source code is licensed under the MIT License. See [LICENSE](LICENSE).
This license does not apply to `Resources/CodexLimits.icns`, which is a
third-party brand asset and is not sublicensed under MIT.

[^vibe]: This project is fully vibe-coded, from development to publication.
[^gatekeeper]: Release builds are ad-hoc signed and not Apple-notarized, so macOS Gatekeeper may show a warning the first time the downloaded app is opened.
