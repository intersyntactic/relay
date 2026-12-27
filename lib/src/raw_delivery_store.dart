/// Where a relay keeps the bytes its translator read, for a while, outside
/// the logbook.
library;

import 'dart:io';

import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    show RelayedEvent;

/// Keeps a delivery's bytes under their sha256, so a translation's entry,
/// which names that hash, can be checked against them by translating them
/// again.
abstract interface class KeepsRawDeliveries {
  /// Keeps [event]'s bytes. Completes when they are kept; throws when they
  /// can't be.
  Future<void> keep(RelayedEvent event);
}

/// Each delivery's bytes in a file named by their sha256, in a folder for
/// the UTC day it came, under a root only the relay's OS user can open.
/// Day folders older than [keepFor] are deleted, so nothing is kept for
/// good.
///
/// The root must live outside the logbook's folder and its backups: what it
/// holds is what strangers sent, which only deleting can take back.
final class RawDeliveriesInDayFolders implements KeepsRawDeliveries {
  RawDeliveriesInDayFolders._(this.root, this.keepFor, this._now);

  /// The environment variable naming the store's root, which every relay
  /// reads through [openFromEnvironment].
  static const rootVariable = 'RAW_DELIVERIES_ROOT';

  /// The store at the absolute path [environment] gives under
  /// [rootVariable], opened as [open] opens it.
  static OpeningRawDeliveries openFromEnvironment(
    Map<String, String> environment, {
    Duration keepFor = const Duration(days: 30),
    DateTime Function() now = DateTime.now,
  }) => switch (environment[rootVariable]) {
    null || '' => const RootRefused(RootRefusal.unset),
    final path when !path.startsWith('/') => const RootRefused(
      RootRefusal.notAbsolute,
    ),
    final path => open(Directory(path), keepFor: keepFor, now: now),
  };

  /// The store at [root], which must be a directory itself (not a link to
  /// one), closed to the group and others (mode 0700 or tighter), and
  /// listable by this process, which under that mode means it is the
  /// owner's, and holding nothing but day folders, so a root set by mistake
  /// to a folder in use is refused rather than swept. Folders past [keepFor]
  /// are deleted before it is returned.
  static OpeningRawDeliveries open(
    Directory root, {
    Duration keepFor = const Duration(days: 30),
    DateTime Function() now = DateTime.now,
  }) {
    switch (FileSystemEntity.typeSync(root.path, followLinks: false)) {
      case FileSystemEntityType.notFound:
        return const RootRefused(RootRefusal.missing);
      case FileSystemEntityType.directory:
        break;
      case FileSystemEntityType.file:
      case FileSystemEntityType.link:
      case FileSystemEntityType.pipe:
      case FileSystemEntityType.unixDomainSock:
        return const RootRefused(RootRefusal.notADirectory);
    }
    if (root.statSync().mode & 0x3f != 0) {
      return const RootRefused(RootRefusal.openToOthers);
    }
    final List<FileSystemEntity> held;
    try {
      held = root.listSync(followLinks: false);
    } on FileSystemException {
      return const RootRefused(RootRefusal.notThisUsers);
    }
    // A root holding anything but day folders is some other folder, set by
    // mistake: the sweep must never get to delete what it holds.
    final ours = held.every(
      (e) => e is Directory && _dayForm.hasMatch(_nameOf(e)),
    );
    if (!ours) return const RootRefused(RootRefusal.notTheStores);
    return Opened(
      RawDeliveriesInDayFolders._(root, keepFor, now)..deleteExpired(),
    );
  }

  final Directory root;

  /// How long a day's folder is kept after its day ends.
  final Duration keepFor;

  final DateTime Function() _now;

  String? _sweptOn;

  @override
  Future<void> keep(RelayedEvent event) async {
    final day = _dayOf(_now());
    if (day != _sweptOn) deleteExpired();
    final folder = Directory('${root.path}/$day');
    await folder.create();
    final name = event.bytesSha256.hex;
    final file = File('${folder.path}/$name');
    if (await file.exists()) return;
    // Written aside and renamed, so a file under the hash's name is whole.
    final partial = File('${folder.path}/.$name.partial');
    await partial.writeAsBytes(event.bytes, flush: true);
    await partial.rename(file.path);
  }

  /// Deletes every day folder whose day ended more than [keepFor] ago, and
  /// nothing else.
  void deleteExpired() {
    final now = _now().toUtc();
    final oldestKept = _dayOf(now.subtract(keepFor));
    for (final entry in root.listSync(followLinks: false)) {
      final name = _nameOf(entry);
      if (entry is Directory &&
          _dayForm.hasMatch(name) &&
          name.compareTo(oldestKept) < 0) {
        try {
          entry.deleteSync(recursive: true);
        } on PathNotFoundException {
          // Another sweep of the same root got there first.
        }
      }
    }
    _sweptOn = _dayOf(now);
  }

  static String _nameOf(FileSystemEntity e) =>
      e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);

  static final _dayForm = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  /// [t]'s UTC day as `YYYY-MM-DD`, which sorts as the days do.
  static String _dayOf(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}';
  }
}

/// What became of opening a raw-delivery store.
sealed class OpeningRawDeliveries {
  const OpeningRawDeliveries();
}

/// The store, open.
final class Opened extends OpeningRawDeliveries {
  const Opened(this.store);
  final RawDeliveriesInDayFolders store;
}

/// The root was refused, for [reason].
final class RootRefused extends OpeningRawDeliveries {
  const RootRefused(this.reason);
  final RootRefusal reason;
}

/// Why a raw-delivery store's root was refused.
enum RootRefusal {
  unset('${RawDeliveriesInDayFolders.rootVariable} is not set'),
  notAbsolute(
    '${RawDeliveriesInDayFolders.rootVariable} is not an absolute path',
  ),
  missing('the root does not exist'),
  notADirectory('the root is not a directory itself (a file or a link)'),
  openToOthers('the root is open to its group or others: it must be 0700'),
  notThisUsers('the root cannot be listed by this user, so is not its own'),
  notTheStores(
    'the root holds something other than day folders, so it is some other '
    "folder: give the store a folder of its own",
  );

  const RootRefusal(this.why);

  /// What to tell whoever deploys the relay.
  final String why;
}
