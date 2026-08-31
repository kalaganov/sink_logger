# sink_logger — maintainer notes

The contract itself lives in [README.md](README.md) and in the dartdoc on every
public member. This file holds only what neither of those says: decisions that
look like oversights, and things a change would quietly break.

## Deliberate — do not "fix"

- **`maxPayloadBytes` counts UTF-16 code units**, not bytes. Equal for ASCII
  logs, which is the case it is tuned for. Switching to a real byte count means
  encoding every line twice.
- **`LogBuffer.add` is `@visibleForTesting`.** Tests need to inject `time`; it
  writes straight to the buffer, bypassing the console and `events`, and applies
  no `tagPrefix`. Production code logs through `log()`.
- **Day markers are not stored.** Entries carry an `int` date stamp and
  `export()` synthesizes `── YYYY-MM-DD ──` on the way out, so an export opens
  with the right day even after the entry that introduced it was evicted.
- **`_eventsController` is never closed.** It is a process-lifetime singleton;
  closing it would break every late subscriber for no gain.

## Frozen

- Public names are part of the published API: `LoggerConfig`, `configureLogger`,
  `log`, `LogBuffer`, `LogEvent`, `ConsoleWriter`, `isConsoleLoggingEnabled`.
- The only dependency is `meta`. The one environment declaration it reads is the
  built-in `dart.vm.product`, for the `consoleEnabled` default; no custom
  `--dart-define` values and no `Platform.environment`.
- `LoggerConfig` defaults are load-bearing: code that runs before
  `configureLogger`, or in an isolate that never called it, runs on them. Keep
  them equal to what a typical app installs.

## Settled

**No cross-isolate buffer merging.** Isolates talk only over
`SendPort`/`ReceivePort`, and an isolate spawned by a plugin or the OS has
nobody to hand the main isolate's port. The one discovery mechanism,
`IsolateNameServer`, lives in `dart:ui` and would force a Flutter dependency.
The answer to "my background logs disappear" is a forwarder per isolate — see
the README section on background isolates.

## Backlog — discuss one at a time, do not batch

- Replace the `ConsoleWriter` typedef with a `ConsoleSink` interface, **if** a
  second real sink ever appears. Breaking change; that is why the package
  starts at 0.1.0.
- A companion package (`sink_logger_flutter`) bridging isolates through
  `IsolateNameServer` — only if real demand shows up.

## Diagrams

`assets/*.mmd` are the source. Regenerate with `./tool/render_diagrams.sh` and
never hand-edit the SVG — the script also pins width and height, which mermaid
omits. The SVG is committed and the README links it by absolute URL because
pub.dev does not render mermaid fences ([pub-dev#5763][mermaid]).

[mermaid]: https://github.com/dart-lang/pub-dev/issues/5763

## Release gate

All four, before `dart pub publish`:

```sh
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos                    # zero issues, infos included
dart test --coverage=coverage
dart run coverage:format_coverage --lcov --in=coverage \
  --out=coverage/lcov.info --report-on=lib --base-directory=. \
  --packages=.dart_tool/package_config.json   # must be 100%
dart pub global run pana --no-warning .       # must stay 160/160
```

CI runs the first three on every push to `main`. The workflow lives in
`.github/workflows/test.yml` in the repository — pub excludes it from the
published archive, so the path is not a link here.
