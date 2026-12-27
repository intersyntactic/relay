import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_relay/is_relay.dart';
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    show RelayedEvent, RelayedEventSource;
import 'package:test/test.dart';

RelayedEvent _event(String text) => RelayedEvent(
  source: RelayedEventSource.parse('test')!,
  bytes: Uint8List.fromList(utf8.encode(text)),
);

/// sha256("hello"), as `printf hello | shasum -a 256` prints it.
const _helloSha256 =
    '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824';

void main() {
  late Directory root;
  var now = DateTime.utc(2026, 12, 27, 23, 59);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('raw');
    await _chmod('700', root);
    now = DateTime.utc(2026, 12, 27, 23, 59);
  });
  tearDown(() => root.delete(recursive: true));

  RawDeliveriesInDayFolders open() =>
      RawDeliveriesInDayFolders.open(root, now: () => now)!;

  group('opening', () {
    test('refuses a root the group or others can open', () async {
      await _chmod('750', root);
      expect(RawDeliveriesInDayFolders.open(root), isNull);
      await _chmod('701', root);
      expect(RawDeliveriesInDayFolders.open(root), isNull);
    });

    test('refuses a root that does not exist', () {
      expect(
        RawDeliveriesInDayFolders.open(Directory('${root.path}/missing')),
        isNull,
      );
    });

    test('takes a root only its owner can open', () {
      expect(RawDeliveriesInDayFolders.open(root), isNotNull);
    });
  });

  group('keeping', () {
    test(
      "keeps the bytes under their sha256 in the UTC day's folder",
      () async {
        // 23:59 UTC is the next day in Sydney; the folder is the UTC day's.
        await open().keep(_event('hello'));
        final file = File('${root.path}/2026-12-27/$_helloSha256');
        expect(await file.readAsString(), 'hello');
        expect(
          Directory('${root.path}/2026-12-27').listSync().map((e) => e.path),
          [file.path],
        );
      },
    );

    test('the same bytes again are kept once', () async {
      final store = open();
      await store.keep(_event('hello'));
      await store.keep(_event('hello'));
      expect(Directory('${root.path}/2026-12-27').listSync(), hasLength(1));
    });
  });

  group('deleting', () {
    Future<void> day(String name) => Directory('${root.path}/$name').create();

    List<String> left() => [
      for (final e in root.listSync())
        e.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
    ]..sort();

    test('opening deletes day folders past 30 days, and anything that is '
        'not a day folder', () async {
      await day('2026-11-26');
      await day('2026-11-27');
      await day('2026-12-27');
      await File('${root.path}/stray').writeAsString('x');
      open();
      expect(left(), ['2026-11-27', '2026-12-27']);
    });

    test('the first copy of a new day deletes what has expired', () async {
      final store = open();
      await store.keep(_event('hello'));
      now = now.add(const Duration(days: 31));
      await store.keep(_event('later'));
      expect(left(), ['2027-01-27']);
    });
  });
}

Future<void> _chmod(String mode, Directory d) async {
  final r = await Process.run('chmod', [mode, d.path]);
  if (r.exitCode != 0) throw StateError('chmod failed: ${r.stderr}');
}
