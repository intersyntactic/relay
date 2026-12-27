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

  /// The store at [root], which must exist and be closed to the group and
  /// others (mode 0700 or tighter); null when it isn't, since its folders
  /// would then be open to other users. Folders past [keepFor] are deleted
  /// before it is returned.
  static RawDeliveriesInDayFolders? open(
    Directory root, {
    Duration keepFor = const Duration(days: 30),
    DateTime Function() now = DateTime.now,
  }) {
    final stat = root.statSync();
    if (stat.type != FileSystemEntityType.directory) return null;
    if (stat.mode & 0x3f != 0) return null;
    return RawDeliveriesInDayFolders._(root, keepFor, now)..deleteExpired();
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
  /// anything else under the root that isn't a day folder.
  void deleteExpired() {
    final now = _now().toUtc();
    final oldestKept = _dayOf(now.subtract(keepFor));
    for (final entry in root.listSync(followLinks: false)) {
      final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
      final isDay = _dayForm.hasMatch(name);
      if (!isDay || name.compareTo(oldestKept) < 0) {
        entry.deleteSync(recursive: true);
      }
    }
    _sweptOn = _dayOf(now);
  }

  static final _dayForm = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  /// [t]'s UTC day as `YYYY-MM-DD`, which sorts as the days do.
  static String _dayOf(DateTime t) {
    final u = t.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}';
  }
}
