import 'package:sink_logger/sink_logger.dart';
import 'package:test/test.dart';

void main() {
  final buffer = LogBuffer.instance;

  List<String> lines() {
    final body = buffer.export(header: '');
    return body.isEmpty ? [] : body.split('\n');
  }

  Future<List<LogEvent>> eventsOf(void Function() action) async {
    final collected = <LogEvent>[];
    final subscription = buffer.events.listen(collected.add);
    action();
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    return collected;
  }

  setUp(() {
    configureLogger(
      const LoggerConfig(tagPrefix: 'App', consoleEnabled: false),
    );
    buffer.clear();
  });

  group('log()', () {
    test('prefixes the tag with App.', () {
      log('hello', name: 'AuthRepo');
      expect(lines().last, contains('[App.AuthRepo] hello'));
    });

    test('an empty tag becomes App', () {
      log('hello', name: '');
      expect(lines().last, contains('[App] hello'));
    });

    test('buffers even when silent', () {
      log('quiet', name: 'Tag', silent: true);
      expect(lines().last, contains('quiet'));
    });

    test('drops a call with no message, error or stack trace', () async {
      final events = await eventsOf(() => log('', name: 'Tag'));
      expect(lines(), isEmpty);
      expect(events, isEmpty);
    });

    test('keeps an empty message that carries an error', () {
      log('', name: 'Tag', error: 'boom');
      expect(lines().last, contains('error: boom'));
    });

    test('emits one event per call', () async {
      final events = await eventsOf(() {
        log('one', name: 'Tag');
        log('two', name: 'Tag');
      });
      expect(events.map((e) => e.message), ['one', 'two']);
      expect(events.map((e) => e.name), ['App.Tag', 'App.Tag']);
    });

    test('survives having no subscriber', () {
      expect(() => log('nobody listens', name: 'Tag'), returnsNormally);
    });
  });

  group('sanitizedMessage', () {
    test('is absent by default and publishes the message itself', () async {
      final events = await eventsOf(() => log('plain', name: 'Tag'));
      expect(events.single.sanitizedMessage, isNull);
      expect(events.single.publishableMessage, 'plain');
    });

    test('replaces the message for subscribers only', () async {
      final events = await eventsOf(
        () => log(
          'token=abcdef',
          name: 'Tag',
          sanitizedMessage: 'token=***',
        ),
      );
      expect(events.single.publishableMessage, 'token=***');
      expect(lines().last, contains('token=abcdef'));
      expect(lines().last, isNot(contains('***')));
    });

    test('an empty value publishes nothing but still buffers', () async {
      final events = await eventsOf(
        () => log('body', name: 'Tag', sanitizedMessage: ''),
      );
      expect(events.single.publishableMessage, isEmpty);
      expect(lines().last, contains('body'));
    });
  });

  group('bufferedMessage', () {
    test('replaces the message in the buffer but not in the event', () async {
      final events = await eventsOf(
        () => log('full body', name: 'Tag', bufferedMessage: 'trimmed'),
      );
      expect(lines().last, contains('trimmed'));
      expect(lines().last, isNot(contains('full body')));
      expect(events.single.message, 'full body');
    });

    test(
      'narrows what a subscriber publishes when nothing else does',
      () async {
        final events = await eventsOf(
          () => log('full', name: 'Tag', bufferedMessage: 'trimmed'),
        );
        expect(events.single.publishableMessage, 'trimmed');
      },
    );

    test('yields to sanitizedMessage for subscribers', () async {
      final events = await eventsOf(
        () => log(
          'full',
          name: 'Tag',
          bufferedMessage: 'trimmed',
          sanitizedMessage: '',
        ),
      );
      expect(events.single.publishableMessage, isEmpty);
      expect(lines().last, contains('trimmed'));
    });
  });

  group('stored line format', () {
    test('starts with the time and the bracketed tag', () {
      buffer.add(
        message: 'msg',
        time: DateTime(2026, 8, 3, 9, 5, 7, 42),
        name: 'App.Tag',
      );
      expect(lines().last, '09:05:07.042 [App.Tag] msg');
    });

    test('omits the brackets when the name is empty', () {
      buffer.add(message: 'msg', time: DateTime(2026, 8, 3, 9, 5, 7, 42));
      expect(lines().last, '09:05:07.042 msg');
    });

    test('appends error and stack trace on their own lines', () {
      buffer.add(
        message: 'failed',
        time: DateTime(2026, 8, 3),
        name: 'App.Tag',
        error: 'boom',
        stackTrace: StackTrace.fromString('frame one\nframe two'),
      );
      expect(lines().sublist(1), [
        '00:00:00.000 [App.Tag] failed',
        '  error: boom',
        '  stackTrace:',
        '  frame one',
        '  frame two',
      ]);
    });

    test('opens with a day marker and repeats it when the date changes', () {
      buffer
        ..add(message: 'first', time: DateTime(2026, 8, 3, 23, 59))
        ..add(message: 'second', time: DateTime(2026, 8, 3, 23, 59, 30))
        ..add(message: 'third', time: DateTime(2026, 8, 4, 0, 1));

      expect(lines().where((l) => l.startsWith('──')), [
        '── 2026-08-03 ──',
        '── 2026-08-04 ──',
      ]);
    });
  });

  group('export()', () {
    test('prepends the header separated by a blank line', () {
      log('entry', name: 'Tag');
      // The header is opaque to export(); nothing parses or reformats it.
      final body = buffer.export(header: 'an opaque header');
      expect(body, startsWith('an opaque header\n\n'));
      expect(body, contains('entry'));
    });

    test('omits the separator when the header is empty', () {
      log('entry', name: 'Tag');
      final bare = buffer.export(header: '');
      expect(buffer.export(header: 'H'), 'H\n\n$bare');
      expect(bare, isNot(startsWith('\n')));
    });

    test('returns the header alone for an empty buffer', () {
      expect(buffer.export(header: 'only'), 'only\n\n');
    });
  });

  group('bounds', () {
    test('keeps at most 10 000 entries', () {
      final time = DateTime(2026, 8, 3);
      for (var i = 0; i < 10005; i++) {
        buffer.add(message: 'entry $i', time: time);
      }
      final stored = lines();
      expect(stored.length, 10001);
      expect(stored.first, '── 2026-08-03 ──');
      expect(stored[1], endsWith('entry 5'));
      expect(stored.last, endsWith('entry 10004'));
    });

    test('evicts the oldest entries once the payload exceeds 5 MB', () {
      final time = DateTime(2026, 8, 3);
      const half = 3 * 1024 * 1024;
      buffer
        ..add(message: 'x' * half, time: time)
        ..add(message: 'y' * half, time: time);

      expect(lines().length, 2);
      expect(lines().first, '── 2026-08-03 ──');
      expect(lines().last, contains('yyy'));
      expect(lines().last, isNot(contains('xxx')));
    });

    test('a single entry over the budget keeps its day marker', () {
      buffer.add(
        message: 'y' * (6 * 1024 * 1024),
        time: DateTime(2026, 8, 3),
      );
      expect(lines().length, 2);
      expect(lines().first, '── 2026-08-03 ──');
    });

    test('re-synthesizes the marker after the day opener was evicted', () {
      configureLogger(const LoggerConfig(maxEntries: 2));
      buffer
        ..add(message: 'old', time: DateTime(2026, 8, 3))
        ..add(message: 'first', time: DateTime(2026, 8, 4))
        ..add(message: 'second', time: DateTime(2026, 8, 4, 0, 1));

      expect(lines(), [
        '── 2026-08-04 ──',
        '00:00:00.000 first',
        '00:01:00.000 second',
      ]);
    });
  });

  group('configureLogger', () {
    test('an empty prefix leaves the tag bare', () {
      configureLogger(const LoggerConfig(consoleEnabled: false));
      log('hello', name: 'Tag');
      expect(lines().last, contains('[Tag] hello'));
    });

    test('reports the console switch, on by default outside product mode', () {
      expect(isConsoleLoggingEnabled, isFalse);
      configureLogger(const LoggerConfig());
      expect(isConsoleLoggingEnabled, isTrue);
    });

    test('falls back to the dart:developer writer', () {
      // The default writer is what every caller gets before a custom one is
      // installed, so exercise it rather than only the injected doubles.
      configureLogger(const LoggerConfig(tagPrefix: 'App'));
      expect(
        () => log('through the default writer', name: 'Tag'),
        returnsNormally,
      );
      expect(lines().last, contains('[App.Tag] through the default writer'));
    });

    test('routes console output through the writer', () {
      final calls = <String>[];
      configureLogger(
        LoggerConfig(
          tagPrefix: 'App',
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  calls.add('[$name] $message'),
        ),
      );
      log('hi', name: 'Tag');
      expect(calls, ['[App.Tag] hi']);
    });

    test('a silent call skips the writer but not the buffer', () {
      var called = false;
      configureLogger(
        LoggerConfig(
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  called = true,
        ),
      );
      log('quiet', name: 'Tag', silent: true);
      expect(called, isFalse);
      expect(lines().last, contains('quiet'));
    });

    test('a disabled console never calls the writer', () {
      var called = false;
      configureLogger(
        LoggerConfig(
          consoleEnabled: false,
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  called = true,
        ),
      );
      log('unseen', name: 'Tag');
      expect(called, isFalse);
    });

    test('applies a custom entry limit', () {
      configureLogger(const LoggerConfig(maxEntries: 4));
      final time = DateTime(2026, 8, 3);
      for (var i = 0; i < 10; i++) {
        buffer.add(message: 'entry $i', time: time);
      }
      final stored = lines();
      expect(stored.length, 5);
      expect(stored.first, '── 2026-08-03 ──');
      expect(stored.last, endsWith('entry 9'));
    });

    test('applies a custom payload budget', () {
      configureLogger(const LoggerConfig(maxPayloadBytes: 64));
      final time = DateTime(2026, 8, 3);
      buffer
        ..add(message: 'a' * 40, time: time)
        ..add(message: 'b' * 40, time: time);
      expect(lines().length, 2);
      expect(lines().last, contains('b'));
    });
  });

  group('clear()', () {
    test('drops entries and re-arms the day marker', () {
      final time = DateTime(2026, 8, 3);
      buffer
        ..add(message: 'before', time: time)
        ..clear();
      expect(lines(), isEmpty);

      buffer.add(message: 'after', time: time);
      expect(lines(), ['── 2026-08-03 ──', '00:00:00.000 after']);
    });
  });

  group('event payload', () {
    test('carries the error, the stack trace and the timestamp', () async {
      final trace = StackTrace.fromString('frame one');
      final events = await eventsOf(
        () => log('boom', name: 'Tag', error: 'E', stackTrace: trace),
      );
      expect(events.single.error, 'E');
      expect(events.single.stackTrace, same(trace));
      expect(lines().last, contains('frame one'));
    });

    test('is stamped with the same time as its buffered line', () async {
      final events = await eventsOf(() => log('x', name: 'Tag'));
      final t = events.single.time;
      String pad(int n, [int width = 2]) => n.toString().padLeft(width, '0');
      final stamp =
          '${pad(t.hour)}:${pad(t.minute)}:${pad(t.second)}'
          '.${pad(t.millisecond, 3)}';
      expect(lines().last, startsWith(stamp));
    });

    test('a silent call still reaches subscribers', () async {
      final events = await eventsOf(
        () => log('quiet', name: 'Tag', silent: true),
      );
      expect(events.single.message, 'quiet');
    });

    test('keeps an empty message that carries only a stack trace', () async {
      final events = await eventsOf(
        () => log('', name: 'Tag', stackTrace: StackTrace.fromString('f1')),
      );
      expect(events, hasLength(1));
      expect(lines().last, contains('f1'));
    });
  });

  group('console tier', () {
    test('sees the raw message, never a redacted variant', () {
      final seen = <String>[];
      configureLogger(
        LoggerConfig(
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  seen.add('$message|$error'),
        ),
      );
      log(
        'secret=abc',
        name: 'Tag',
        error: 'E',
        bufferedMessage: 'redacted',
        sanitizedMessage: '',
      );
      expect(seen, ['secret=abc|E']);
    });

    test('a dropped empty call still reaches the console', () {
      final seen = <String>[];
      configureLogger(
        LoggerConfig(
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  seen.add(message),
        ),
      );
      log('', name: 'Tag');
      expect(seen, ['']);
      expect(lines(), isEmpty);
    });

    test('a throwing writer aborts before the buffer and the stream', () {
      configureLogger(
        LoggerConfig(
          consoleWriter:
              (message, {required time, required name, error, stackTrace}) =>
                  throw StateError('writer failed'),
        ),
      );
      expect(() => log('lost', name: 'Tag'), throwsStateError);
      expect(lines(), isEmpty);
    });
  });

  group('tag composition', () {
    test('a whitespace-only name collapses to the prefix alone', () {
      log('hi', name: '   ');
      expect(lines().last, endsWith('[App] hi'));
    });

    test('with no prefix the name is passed through untouched', () {
      configureLogger(const LoggerConfig(consoleEnabled: false));
      log('hi', name: '  ');
      expect(lines().last, endsWith('[  ] hi'));
    });
  });

  group('payload accounting', () {
    test('eviction gives back the size of the line it dropped', () {
      configureLogger(
        const LoggerConfig(maxPayloadBytes: 60, consoleEnabled: false),
      );
      final time = DateTime(2026, 8, 3);
      for (var i = 0; i < 6; i++) {
        buffer.add(message: 'e$i', time: time);
      }
      // Each line is 15 units, so four fit inside 60. A counter that never
      // reclaims the evicted size starves the buffer down to one entry.
      expect(lines().length, 5);
    });

    test('clear() resets the accounting, not just the queue', () {
      configureLogger(
        const LoggerConfig(maxPayloadBytes: 200, consoleEnabled: false),
      );
      final time = DateTime(2026, 8, 3);
      buffer
        ..add(message: 'a' * 150, time: time)
        ..clear()
        ..add(message: 'b' * 80, time: time)
        ..add(message: 'c' * 80, time: time);
      expect(lines().length, 3);
    });

    test('lowering a bound shrinks the buffer only on the next entry', () {
      final time = DateTime(2026, 8, 3);
      for (var i = 0; i < 5; i++) {
        buffer.add(message: 'e$i', time: time);
      }
      configureLogger(
        const LoggerConfig(maxEntries: 2, consoleEnabled: false),
      );
      expect(lines().length, 6);
      buffer.add(message: 'new', time: time);
      expect(lines().length, 3);
    });

    test('an oversized entry evicts everything else and is still stored', () {
      configureLogger(
        const LoggerConfig(maxPayloadBytes: 100, consoleEnabled: false),
      );
      final time = DateTime(2026, 8, 3);
      buffer
        ..add(message: 'small one', time: time)
        ..add(message: 'small two', time: time)
        ..add(message: 'X' * 500, time: time);
      expect(lines().length, 2);
      expect(lines().last, endsWith('X' * 10));
    });

    test('maxEntries below one still keeps the newest entry', () {
      for (final limit in [1, 0, -5]) {
        buffer.clear();
        configureLogger(
          LoggerConfig(maxEntries: limit, consoleEnabled: false),
        );
        for (var i = 0; i < 4; i++) {
          buffer.add(message: 'e$i', time: DateTime(2026, 8, 3));
        }
        expect(lines(), [
          '── 2026-08-03 ──',
          '00:00:00.000 e3',
        ], reason: 'maxEntries=$limit');
      }
    });

    test('the budget counts UTF-16 code units, not UTF-8 bytes', () {
      configureLogger(
        const LoggerConfig(maxPayloadBytes: 60, consoleEnabled: false),
      );
      final time = DateTime(2026, 8, 3);
      buffer
        ..add(message: '\u{1F600}' * 10, time: time)
        ..add(message: 'z', time: time);
      expect(lines().length, 3, reason: 'byte counting would evict the first');
    });
  });

  group('behaviour fixes', () {
    test(
      'an empty message with a bufferedMessage still reaches the buffer',
      () async {
        final events = await eventsOf(
          () => log('', name: 'Tag', bufferedMessage: 'kept for the export'),
        );
        expect(lines().last, contains('kept for the export'));
        expect(events, hasLength(1));
      },
    );

    test('a call empty in every tier is still dropped', () async {
      final events = await eventsOf(
        () => log('', name: 'Tag', bufferedMessage: ''),
      );
      expect(lines(), isEmpty);
      expect(events, isEmpty);
    });

    test('the day marker pads the year to four digits', () {
      buffer.add(message: 'old', time: DateTime(999, 3, 7));
      expect(lines().first, '── 0999-03-07 ──');
    });

    test('a padded name is trimmed before joining the prefix', () {
      log('hi', name: '  AuthRepo  ');
      expect(lines().last, endsWith('[App.AuthRepo] hi'));
    });
  });

  group('events stream', () {
    test('has delivered nothing by the time log() returns', () async {
      final seen = <LogEvent>[];
      final subscription = buffer.events.listen(seen.add);
      log('x', name: 'Tag');
      expect(seen, isEmpty, reason: 'delivery is a later microtask');
      await Future<void>.delayed(Duration.zero);
      expect(seen, hasLength(1));
      await subscription.cancel();
    });

    test(
      'a late subscriber gets no backlog, but the entry is buffered',
      () async {
        log('before anyone listens', name: 'Tag');
        final seen = <LogEvent>[];
        final subscription = buffer.events.listen(seen.add);
        await Future<void>.delayed(Duration.zero);
        await subscription.cancel();
        expect(seen, isEmpty);
        expect(lines().last, contains('before anyone listens'));
      },
    );
  });
}
