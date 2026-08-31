/// A logger whose single [log] call fans out to three sinks: the developer
/// console, a bounded in-memory buffer that [LogBuffer.export] turns into
/// shareable text, and a broadcast stream of [LogEvent]s for forwarders that
/// ship data off-device.
///
/// Each sink can be handed a narrower version of the same message, which is
/// how secrets stay on the device:
///
/// * the console receives `message`;
/// * the buffer, and so the export, stores `bufferedMessage ?? message`;
/// * subscribers of [LogBuffer.events] may publish
///   `sanitizedMessage ?? bufferedMessage ?? message`.
///
/// Configuration and buffered state are per-isolate. Call [configureLogger]
/// from every isolate entry point, not just `main()`.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:developer' as developer show log;

import 'package:meta/meta.dart';

/// Signature of the console sink.
///
/// Invoked at most once per [log] call, and only when the console is enabled
/// and the call did not pass `silent: true`. It receives the message
/// verbatim: the console is the one sink that never sees a redacted variant,
/// so it must not be wired to anything that leaves the device.
///
/// [name] arrives already joined to [LoggerConfig.tagPrefix].
///
/// Two obligations follow from [log] calling this synchronously, before it
/// reaches the other two sinks:
///
/// * do not throw — the exception propagates out of [log], and that entry is
///   then neither buffered nor emitted;
/// * do not call [log] — the recursion has no base case.
///
/// The default forwards to `dart:developer`'s `log`. Replace it with a
/// `stdout` writer for a command-line program, or with a capturing closure in
/// tests.
typedef ConsoleWriter =
    void Function(
      String message, {
      required DateTime time,
      required String name,
      Object? error,
      StackTrace? stackTrace,
    });

void _developerLogWriter(
  String message, {
  required DateTime time,
  required String name,
  Object? error,
  StackTrace? stackTrace,
}) {
  developer.log(
    message,
    time: time,
    name: name,
    error: error,
    stackTrace: stackTrace,
  );
}

/// An immutable snapshot of logger behaviour, installed by [configureLogger].
///
/// The defaults are load-bearing rather than placeholders. Code that logs
/// before [configureLogger] runs — or inside an isolate that never called it —
/// silently runs on them, so keep them equal to what you actually install.
final class LoggerConfig {
  /// Creates a configuration; every field falls back to its documented
  /// default.
  const LoggerConfig({
    this.tagPrefix = '',
    this.maxEntries = 10000,
    this.maxPayloadBytes = 5 * 1024 * 1024,
    this.consoleEnabled = !const bool.fromEnvironment('dart.vm.product'),
    this.consoleWriter = _developerLogWriter,
  });

  /// Prepended to every tag, joined with a dot: prefix `App` and name
  /// `AuthRepo` produce the tag `App.AuthRepo`.
  ///
  /// The name is trimmed before joining, and a blank one collapses to the
  /// prefix alone. An empty prefix — the default — passes the name through
  /// untouched, trimming included.
  final String tagPrefix;

  /// How many entries the buffer keeps before evicting the oldest.
  ///
  /// Day markers are not entries; [LogBuffer.export] synthesizes them, so they
  /// never consume the budget. Values below 1 still keep the newest entry.
  ///
  /// Enforced on insert: lowering it through a later [configureLogger] does
  /// not shrink an already-filled buffer until the next entry arrives.
  final int maxEntries;

  /// How large the buffer may grow before evicting the oldest entries.
  ///
  /// Measured in UTF-16 code units of the whole formatted line — timestamp,
  /// tag, message, and any error and indented stack trace — which equals bytes
  /// for ASCII logs only. Non-ASCII text encodes to more UTF-8 bytes than this
  /// counts, so treat the cap as approximate there.
  ///
  /// One entry that exceeds the budget on its own is still stored: eviction
  /// never discards the entry currently being added.
  ///
  /// Enforced on insert, with the same lazy behaviour as [maxEntries].
  final int maxPayloadBytes;

  /// Whether [log] forwards to [consoleWriter] at all.
  ///
  /// Defaults to `!dart.vm.product`, so the console is live everywhere except
  /// release builds. It gates the console only — the buffer and the event
  /// stream receive the call either way.
  final bool consoleEnabled;

  /// Where console output goes; see [ConsoleWriter] for the contract it owes.
  final ConsoleWriter consoleWriter;
}

LoggerConfig _config = const LoggerConfig();

/// Installs [config], replacing the previous one wholesale — fields are never
/// merged, and the last call wins.
///
/// Run this as the first statement of every isolate entry point. Both the
/// configuration and [LogBuffer.instance] are per-isolate state, and a
/// background isolate never passes through `main()`, so one that skips this
/// call keeps its own buffer and logs on the defaults.
///
/// Entries already buffered are left alone. Narrower bounds take effect on the
/// next entry, not retroactively.
void configureLogger(LoggerConfig config) {
  _config = config;
}

/// Whether the console sink is currently live.
///
/// Use it to skip building a message the console would discard, then still
/// call [log] with whatever you did build. Guarding the [log] call itself
/// instead would also drop the entry from the buffer and the event stream,
/// which is rarely what you want.
bool get isConsoleLoggingEnabled => _config.consoleEnabled;

/// Records one entry, fanning it out to up to three sinks.
///
/// The call is synchronous, and a single timestamp taken on entry is shared by
/// the buffered line and the emitted [LogEvent], so the two agree to the
/// millisecond. The fan-out runs in order:
///
/// 1. the console — skipped when [silent] is set or the console is disabled —
///    receiving [message] as given;
/// 2. the buffer, storing `bufferedMessage ?? message`;
/// 3. [LogBuffer.events], carrying a [LogEvent] whose
///    [LogEvent.publishableMessage] resolves to
///    `sanitizedMessage ?? bufferedMessage ?? message`.
///
/// Pass `sanitizedMessage: ''` to let an entry be buffered and exported while
/// publishing nothing off-device.
///
/// **[bufferedMessage] must always narrow [message], never widen it.** Despite
/// its name it is not device-only: with no [sanitizedMessage] alongside it, it
/// is exactly what subscribers publish off-device. Detail that must not leave
/// the device belongs in [message], with `sanitizedMessage: ''` to silence the
/// subscribers.
///
/// A call carrying no payload is dropped after step 1: it can still reach the
/// console as a blank line, but nothing is buffered and no event is emitted.
/// Emptiness is judged on what the buffer would store — `bufferedMessage ??
/// message` — so an empty [message] carrying a non-empty [bufferedMessage]
/// survives, while [error] or [stackTrace] alone is payload enough either way.
///
/// Subscribers are notified in a later microtask; none of them will have run
/// by the time this returns.
///
/// [error] and [stackTrace] bypass redaction. They are appended to the
/// buffered line and carried on the event untouched, so neither
/// [bufferedMessage] nor [sanitizedMessage] can contain a secret that an
/// exception's `toString()` exposes — redact the object itself instead.
///
/// [name] identifies the source and is joined to [LoggerConfig.tagPrefix].
void log(
  String message, {
  required String name,
  Object? error,
  StackTrace? stackTrace,
  bool silent = false,
  String? bufferedMessage,
  String? sanitizedMessage,
}) {
  final now = DateTime.now();
  final prefixedName = _prefixedName(name);

  if (!silent && _config.consoleEnabled) {
    _config.consoleWriter(
      message,
      time: now,
      name: prefixedName,
      error: error,
      stackTrace: stackTrace,
    );
  }

  if ((bufferedMessage ?? message).isEmpty &&
      error == null &&
      stackTrace == null) {
    return;
  }

  LogBuffer.instance.add(
    message: bufferedMessage ?? message,
    time: now,
    name: prefixedName,
    error: error,
    stackTrace: stackTrace,
  );

  LogBuffer.instance._emit(
    LogEvent(
      message: message,
      name: prefixedName,
      time: now,
      error: error,
      stackTrace: stackTrace,
      sanitizedMessage: sanitizedMessage ?? bufferedMessage,
    ),
  );
}

String _prefixedName(String name) {
  final prefix = _config.tagPrefix;
  if (prefix.isEmpty) return name;
  final trimmed = name.trim();
  return trimmed.isEmpty ? prefix : '$prefix.$trimmed';
}

/// One record handed to [LogBuffer.events], emitted once per [log] call that
/// survives the empty-payload guard.
final class LogEvent {
  /// Creates an event. [log] builds these itself; construct one directly only
  /// to feed a subscriber under test.
  const LogEvent({
    required this.message,
    required this.name,
    required this.time,
    this.error,
    this.stackTrace,
    this.sanitizedMessage,
  });

  /// The unredacted text, exactly as passed to [log] — the same tier the
  /// console saw, and not necessarily what the buffer stored.
  ///
  /// A forwarder must publish [publishableMessage] instead of this.
  final String message;

  /// The source tag, already joined to [LoggerConfig.tagPrefix].
  final String name;

  /// When [log] was called, shared with the matching buffered line.
  final DateTime time;

  /// The error passed to [log], if any, untouched by redaction.
  final Object? error;

  /// The stack trace passed to [log], if any, untouched by redaction.
  final StackTrace? stackTrace;

  /// What a subscriber that ships data off-device may publish instead of
  /// [message]. `null` — publish [message] as is; empty — publish nothing.
  ///
  /// On events built by [log] this already folds in `bufferedMessage`: it
  /// holds the caller's `sanitizedMessage`, or the `bufferedMessage` when the
  /// caller gave no sanitized variant.
  final String? sanitizedMessage;

  /// The only text a forwarder may ship off-device.
  ///
  /// An empty result means the entry is buffer-only; publish nothing at all
  /// rather than an empty record. Note that it covers the message alone —
  /// [error] and [stackTrace] are never redacted.
  String get publishableMessage => sanitizedMessage ?? message;
}

/// The bounded in-memory sink, and the owner of the event stream.
///
/// Reached through [instance]; entries arrive by way of [log] rather than
/// directly.
final class LogBuffer {
  LogBuffer._internal();

  /// The buffer for the current isolate.
  ///
  /// Each isolate gets its own, so an export reflects only the isolate that
  /// produced it. It lives for the whole process and is never disposed.
  static final LogBuffer instance = LogBuffer._internal();

  final _queue = ListQueue<({int dateStamp, String line})>();
  final _eventsController = StreamController<LogEvent>.broadcast();
  int _currentPayloadSize = 0;

  /// A broadcast stream carrying one [LogEvent] per surviving [log] call — the
  /// hook for forwarding logs to a crash reporter or an analytics backend.
  ///
  /// Events raised while nobody listens are dropped, as broadcast streams do,
  /// so a subscriber never receives backlog. The stream is never closed and so
  /// never fires a done event.
  ///
  /// Forward [LogEvent.publishableMessage] and nothing else.
  ///
  /// A subscriber owes the same two obligations a [ConsoleWriter] does, and
  /// here they bite harder, because delivery happens in a later microtask:
  ///
  /// * it must not call [log] — every delivery would schedule the next one in
  ///   an unbounded microtask chain, and the event loop never gets another
  ///   turn, so timers and I/O stop for good. A `catch` that logs the failure
  ///   is the usual way in;
  /// * it must not throw — the error surfaces as unhandled in the zone that
  ///   called `listen`, so a guard around the original [log] call cannot catch
  ///   it. Wrap the body in its own try/catch.
  Stream<LogEvent> get events => _eventsController.stream;

  void _emit(LogEvent event) => _eventsController.add(event);

  /// Formats an entry and appends it to the buffer, evicting the oldest ones
  /// as [LoggerConfig.maxEntries] or [LoggerConfig.maxPayloadBytes] requires.
  ///
  /// Exposed so tests can inject [time], which [log] otherwise reads from the
  /// clock. It writes to the buffer alone, reaching neither the console nor
  /// [events], and — unlike [log] — applies no [LoggerConfig.tagPrefix], so
  /// [name] must already be the finished tag.
  @visibleForTesting
  void add({
    required String message,
    required DateTime time,
    String name = '',
    Object? error,
    StackTrace? stackTrace,
  }) {
    final buf = StringBuffer()
      ..write(_formatTime(time))
      ..write(name.isEmpty ? ' ' : ' [$name] ')
      ..write(message);
    if (error != null) {
      buf
        ..write('\n')
        ..write('  error: $error');
    }
    if (stackTrace != null) {
      buf
        ..write('\n')
        ..write('  stackTrace:\n  ')
        ..write(
          stackTrace.toString().replaceAll('\n', '\n  '),
        );
    }

    _addEntry(_dateStamp(time), buf.toString());
  }

  /// Renders the buffer as newline-joined text, ready to attach to a bug
  /// report.
  ///
  /// A `── YYYY-MM-DD ──` marker opens the output and repeats wherever the
  /// date changes. Markers are synthesized here from each entry's own date,
  /// never stored, so an export opens with the right day even after the entry
  /// that introduced it was evicted.
  ///
  /// A non-empty [header] is placed first, separated by a blank line; an empty
  /// one is omitted along with the separator. An empty buffer therefore yields
  /// `'$header\n\n'`, or the empty string when the header is empty too.
  ///
  /// The whole result is built in memory, so it can approach
  /// [LoggerConfig.maxPayloadBytes] in size.
  String export({required String header}) {
    final lines = <String>[];
    var lastDateStamp = 0;
    for (final entry in _queue) {
      if (entry.dateStamp != lastDateStamp) {
        lastDateStamp = entry.dateStamp;
        lines.add(_dayMarker(entry.dateStamp));
      }
      lines.add(entry.line);
    }
    final body = lines.join('\n');
    if (header.isEmpty) return body;
    return '$header\n\n$body';
  }

  /// Discards every buffered entry.
  ///
  /// Touches the buffer only: the configuration stands, [events] keeps its
  /// subscribers, and the next entry re-opens the export with a day marker.
  void clear() {
    _queue.clear();
    _currentPayloadSize = 0;
  }

  void _addEntry(int dateStamp, String line) {
    final size = line.length;

    while (_queue.isNotEmpty &&
        (_queue.length + 1 > _config.maxEntries ||
            _currentPayloadSize + size > _config.maxPayloadBytes)) {
      final removed = _queue.removeFirst();
      _currentPayloadSize -= removed.line.length;
    }

    _queue.addLast((dateStamp: dateStamp, line: line));
    _currentPayloadSize += size;
  }

  static int _dateStamp(DateTime t) => t.year * 10000 + t.month * 100 + t.day;

  static String _dayMarker(int dateStamp) =>
      '── ${_pad4(dateStamp ~/ 10000)}'
      '-${_pad2(dateStamp ~/ 100 % 100)}'
      '-${_pad2(dateStamp % 100)} ──';

  static String _formatTime(DateTime t) =>
      '${_pad2(t.hour)}:${_pad2(t.minute)}'
      ':${_pad2(t.second)}.${_pad3(t.millisecond)}';

  static String _pad2(int n) => n.toString().padLeft(2, '0');

  static String _pad3(int n) => n.toString().padLeft(3, '0');

  static String _pad4(int n) => n.toString().padLeft(4, '0');
}
