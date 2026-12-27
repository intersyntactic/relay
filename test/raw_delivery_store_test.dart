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
  final logged = <String>[];
  var now = DateTime.utc(2026, 12, 27, 23, 59);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('raw');
    await _chmod('700', root);
    now = DateTime.utc(2026, 12, 27, 23, 59);
    logged.clear();
  });
  tearDown(() => root.delete(recursive: true));

  RawDeliveriesInDayFolders open({
    Duration sweepEvery = const Duration(hours: 1),
  }) => switch (RawDeliveriesInDayFolders.open(
    root,
    now: () => now,
    sweepEvery: sweepEvery,
    log: logged.add,
  )) {
    Opened(:final store) => () {
      addTearDown(store.close);
      return store;
    }(),
    RootRefused(:final reason) => fail('refused: ${reason.why}'),
  };

  RootRefusal? refusalOf(OpeningRawDeliveries opening) => switch (opening) {
    Opened() => null,
    RootRefused(:final reason) => reason,
  };

  group('opening', () {
    test('refuses a root the group or others can open', () async {
      await _chmod('750', root);
      expect(
        refusalOf(RawDeliveriesInDayFolders.open(root)),
        RootRefusal.openToOthers,
      );
      await _chmod('701', root);
      expect(
        refusalOf(RawDeliveriesInDayFolders.open(root)),
        RootRefusal.openToOthers,
      );
    });

    test('refuses a root that does not exist', () {
      expect(
        refusalOf(
          RawDeliveriesInDayFolders.open(Directory('${root.path}/missing')),
        ),
        RootRefusal.missing,
      );
    });

    test('refuses a link to a directory, even a 0700 one', () async {
      final link = Link('${root.path}-link');
      await link.create(root.path);
      addTearDown(link.delete);
      expect(
        refusalOf(RawDeliveriesInDayFolders.open(Directory(link.path))),
        RootRefusal.notADirectory,
      );
    });

    test('refuses a root holding a file that is not a day folder, and '
        'deletes nothing', () async {
      final stray = File('${root.path}/.bashrc');
      await stray.writeAsString('kept');
      await Directory('${root.path}/2026-01-01').create();
      expect(
        refusalOf(RawDeliveriesInDayFolders.open(root, now: () => now)),
        RootRefusal.notTheStores,
      );
      expect(await stray.readAsString(), 'kept');
      expect(await Directory('${root.path}/2026-01-01').exists(), isTrue);
    });

    test('refuses a root holding a folder that is not a day folder, and '
        'deletes nothing', () async {
      final stray = File('${root.path}/projects/notes');
      await stray.create(recursive: true);
      expect(
        refusalOf(RawDeliveriesInDayFolders.open(root, now: () => now)),
        RootRefusal.notTheStores,
      );
      expect(await stray.exists(), isTrue);
    });

    test('takes a root only its owner can open', () {
      expect(refusalOf(RawDeliveriesInDayFolders.open(root)), isNull);
    });

    test('from the environment: unset, relative, then the root', () {
      expect(
        refusalOf(RawDeliveriesInDayFolders.openFromEnvironment({})),
        RootRefusal.unset,
      );
      expect(
        refusalOf(
          RawDeliveriesInDayFolders.openFromEnvironment({
            RawDeliveriesInDayFolders.rootVariable: 'raw',
          }),
        ),
        RootRefusal.notAbsolute,
      );
      expect(
        refusalOf(
          RawDeliveriesInDayFolders.openFromEnvironment({
            'RAW_DELIVERIES_ROOT': root.path,
          }),
        ),
        isNull,
      );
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

    test('opening deletes day folders past 30 days, and only those', () async {
      await day('2026-11-26');
      await day('2026-11-27');
      await day('2026-12-27');
      // Joins the sweep opening started.
      await open().deleteExpired();
      expect(left(), ['2026-11-27', '2026-12-27']);
    });

    test('a quiet store still sweeps on its timer', () async {
      final store = open(sweepEvery: const Duration(milliseconds: 20));
      await store.keep(_event('hello'));
      now = now.add(const Duration(days: 31));
      // No copy is made: only the timer can delete it.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(left(), isEmpty);
    });

    test(
      'a folder it cannot delete is logged, and the rest are swept',
      () async {
        await day('2026-11-01');
        await day('2026-11-02');
        final stuck = Directory('${root.path}/2026-11-01');
        await File('${stuck.path}/held').writeAsString('x');
        await _chmod('500', stuck);
        addTearDown(() => _chmod('700', stuck));
        await open().deleteExpired();
        expect(left(), ['2026-11-01']);
        expect(logged, contains(startsWith('RAW DELIVERIES NOT DELETED')));
      },
    );
  });
}

Future<void> _chmod(String mode, Directory d) async {
  final r = await Process.run('chmod', [mode, d.path]);
  if (r.exitCode != 0) throw StateError('chmod failed: ${r.stderr}');
}
