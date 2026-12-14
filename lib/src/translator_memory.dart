/// A relay's translator and its memory: a fold, with the translator's
/// `remember`, over the relay's own entries as the logbook hands them back.
library;

import 'dart:async';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart'
    show
        CaughtUp,
        Entry,
        LogbookReader,
        ReadFailed,
        ReadFailure,
        ReadUnreachable,
        Subscribed;
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart';

import 'relay_server.dart' show LogbookSocket;

/// Where the relay's own entries come from: every entry of its source's
/// kind after [from] (the logbook's start when null), then a [CaughtUp],
/// then each new one, as `LogbookReader.subscribe` gives them.
typedef SubscribesToOwnEntries = Stream<Subscribed> Function(
  RelayedEventSource source,
  ObjectId? from,
);

/// The subscription a deployed relay uses: the logbook's read socket at
/// [readSocket], for its source's kind alone.
SubscribesToOwnEntries subscribeOnLogbook(LogbookSocket readSocket) =>
    (source, from) =>
        LogbookReader(readSocket.path)
            .subscribe(kinds: {source.kind}, from: from);

/// The relay can't rebuild its translator's memory, so it must not serve:
/// an entry of its own it can't remember, or a logbook that refuses or
/// can't read its kind. [why] names the entry, never its content.
final class RelayMemoryBroken implements Exception {
  const RelayMemoryBroken(this.why);

  final String why;

  @override
  String toString() => 'RelayMemoryBroken: $why';
}

/// [translator]'s memory, folded from the relay's own entries.
final class TranslatorMemory<S, L> {
  TranslatorMemory(
    this.translator, {
    required this._subscribe,
    required this._log,
    this.firstRetry = const Duration(milliseconds: 200),
    this.lastRetry = const Duration(seconds: 10),
  }) : _memory = translator.start;

  final TranslatesRelayedEvents<S, L> translator;
  final SubscribesToOwnEntries _subscribe;
  final void Function(String line) _log;

  /// The wait before resubscribing after the logbook went away, doubling
  /// up to [lastRetry] while it stays away.
  final Duration firstRetry;
  final Duration lastRetry;

  S _memory;

  /// The last entry folded, where a resubscription starts after.
  ObjectId? _folded;

  StreamSubscription<Subscribed>? _subscription;
  Completer<void>? _round;
  Completer<void>? _waiting;
  var _stopped = false;

  /// [event] translated against the memory so far, as the learnt line the
  /// entry records. A throw from the translator is its bug, on bytes a
  /// stranger sent: it is recorded as [Unreadable], having learnt nothing,
  /// so the source's retry of the same bytes is decided once rather than
  /// refused for ever.
  (Translations, JsonObject) translate(RelayedEvent event) {
    try {
      final (translations, learnt) = translator.translate(_memory, event);
      return (translations, translator.learntToJson(learnt));
    } on Object catch (e) {
      // Catches an Error too: hostile bytes most often reach a parser's
      // RangeError or StateError, not an Exception.
      _log('${event.source} relay: translator threw ${e.runtimeType}');
      return (
        Translations.one(const Unreadable()),
        translator.learntToJson(translator.nothingLearnt),
      );
    }
  }

  /// Follows the relay's own entries for as long as the relay runs,
  /// completing [caughtUp] when the backlog has been folded.
  ///
  /// Before [caughtUp], any failure is a [RelayMemoryBroken]: the relay
  /// never opens. After it, a logbook that goes away is followed again from
  /// the last entry folded, and only an entry that can't be remembered or a
  /// logbook that refuses or can't read the kind ends the relay. Completes
  /// normally only after [stop].
  Future<void> follow(Completer<void> caughtUp) async {
    var wait = firstRetry;
    while (!_stopped) {
      try {
        await _followOnce(caughtUp, onEntry: () => wait = firstRetry);
        if (_stopped) return;
        if (!caughtUp.isCompleted) {
          throw const RelayMemoryBroken('subscription ended before caught-up');
        }
        _log('${translator.source} relay: subscription ended; following again');
      } on ReadFailure catch (e) {
        final passing = e is ReadUnreachable || e is ReadFailed;
        if (!caughtUp.isCompleted || !passing) {
          throw RelayMemoryBroken('logbook: $e');
        }
        _log('${translator.source} relay: ${e.runtimeType}; following again');
      }
      if (_stopped) return;
      final waiting = _waiting = Completer<void>();
      final timer = Timer(wait, waiting.complete);
      await waiting.future;
      timer.cancel();
      wait = wait * 2 > lastRetry ? lastRetry : wait * 2;
    }
  }

  /// One subscription, from the last entry folded, until it ends.
  Future<void> _followOnce(
    Completer<void> caughtUp, {
    required void Function() onEntry,
  }) {
    final round = _round = Completer<void>();
    void end([Object? error, StackTrace? trace]) {
      if (round.isCompleted) return;
      error == null ? round.complete() : round.completeError(error, trace);
    }

    _subscription = _subscribe(translator.source, _folded).listen(
      (got) {
        if (round.isCompleted) return;
        try {
          switch (got) {
            case final Entry entry:
              _fold(entry);
              onEntry();
            case CaughtUp():
              if (!caughtUp.isCompleted) caughtUp.complete();
          }
        } on Object catch (e, trace) {
          // RelayMemoryBroken, or a throw from the translator's remember:
          // either way [follow] ends with it, and the relay with [follow].
          unawaited(_subscription?.cancel());
          end(e, trace);
        }
      },
      onError: end,
      onDone: end,
      cancelOnError: true,
    );
    return round.future;
  }

  /// [entry] remembered. Its learnt line is the relay's own writing, from
  /// this lifetime, so one this build can't read means a translator changed
  /// its learnt shape within a lifetime: the relay stops rather than serve
  /// on a memory missing it.
  void _fold(Entry entry) {
    final JsonObject? line;
    try {
      line = readRelayedLearnt(entry.kind, entry.body);
    } on RefusalHoldingNoSentText catch (e) {
      throw RelayMemoryBroken('entry ${entry.id.hex}: ${e.message}');
    }
    if (line == null) {
      throw RelayMemoryBroken(
        'entry ${entry.id.hex}: kind ${entry.kind.name} is no relayed delivery',
      );
    }
    final learnt = translator.learntFromJson(line);
    if (learnt == null) {
      throw RelayMemoryBroken(
        'entry ${entry.id.hex}: a learnt line this translator does not read',
      );
    }
    // A throw here is the translator's bug over the relay's own typed
    // data, not a stranger's bytes: it is not caught.
    _memory = translator.remember(_memory, learnt);
    _folded = entry.id;
  }

  /// Stops following: the subscription is cancelled, and [follow]
  /// completes.
  Future<void> stop() async {
    _stopped = true;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
    final round = _round;
    if (round != null && !round.isCompleted) round.complete();
    await _subscription?.cancel();
  }
}
