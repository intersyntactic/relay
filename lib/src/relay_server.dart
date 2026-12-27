/// The HTTP front every relay shares: refuse at the door, read the body,
/// check it, translate it, record it in the logbook, and only then answer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    show
        EntriesToWrite,
        RelayedEvent,
        TranslatesRelayedEvents,
        TranslationNamesAnotherPlatform,
        Translations,
        Unreadable,
        encodeRelayedTranslations;
import 'package:is_logbook_client/is_logbook_client.dart' hide Unreadable;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show SenderWritableKind;

import 'checks_deliveries.dart';
import 'raw_delivery_store.dart';
import 'refusal_headers.dart';
import 'write_rate_bound.dart';

/// Where one of a logbook service's sockets is: an absolute filesystem path.
final class LogbookSocket {
  const LogbookSocket._(this.path);

  /// [s] as a socket path, or null when it isn't an absolute path.
  static LogbookSocket? parse(String s) =>
      s.startsWith('/') && !s.contains('\x00') ? LogbookSocket._(s) : null;

  final String path;

  @override
  String toString() => path;
}

/// The one path a relay takes: starts with `/`, no whitespace, no query.
final class RelayPath {
  const RelayPath._(this.value);

  /// [s] as a path, or null when it isn't one.
  static RelayPath? parse(String s) =>
      _form.hasMatch(s) ? RelayPath._(s) : null;

  static final _form = RegExp(r'^/[^\s?#]*$');

  /// The path, as a request's `uri.path` spells it.
  final String value;

  @override
  String toString() => value;
}

/// The one endpoint a source posts to.
///
/// Every request runs inside [budget], which must be shorter than the
/// source's own deadline for an answer. Nothing a
/// request starts outlives it: the body read is cut off, the logbook
/// write's timeout is what remains (and the client destroys its socket
/// then), and the answer has what remains to go out. A 2xx is sent only
/// after the logbook says `Written` or `AlreadyRecorded` for every entry the
/// delivery's translations make; everything else is a refusal, so the
/// source can send it again.
///
/// It keeps no record of what it has seen. A delivery sent again is
/// translated and written again, and since an entry holds no clock, its
/// entries come back `AlreadyRecorded`.
///
/// It answers 200 once a delivery is recorded and a [RefusalStatus]
/// otherwise, never another status: a sender reads
/// `RefusalStatus.ofCode(status)?.worthAnotherTry` to decide whether to send
/// the same bytes again. A source whose sender retries every non-2xx can
/// pass `refusalHeaders` to add headers, such as one telling it not to
/// retry, to every refusal with a final status it chooses: the relay's own
/// (404, 405, 413 at the door) as well as its check's.
///
/// It runs its source's translator on every authentic delivery and writes
/// one entry for each translated event, naming the delivery by the sha256
/// of its bytes. Those bytes go to [KeepsRawDeliveries], outside the
/// logbook, for checking a translation later; a copy that fails is logged
/// and never refuses the delivery. The translator keeps nothing between
/// deliveries, so neither does the relay.
final class RelayServer<V extends Object> {
  /// A relay that records each authentic delivery exactly as it arrived.
  RelayServer({
    required ChecksDeliveries<V> check,
    required TranslatesRelayedEvents translator,
    required KeepsRawDeliveries rawDeliveries,
    required LogbookSocket logbook,
    required RelayPath path,
    required Duration budget,
    required WriteRateBound rate,
    int maxBodyBytes = defaultMaxBodyBytes,
    int maxInFlight = defaultMaxInFlight,
    Map<FinalRefusalStatus, List<ResponseHeader>> refusalHeaders = const {},
    DateTime Function() now = DateTime.now,
    void Function(String line) log = _stderr,
  }) : this._(
         check: check,
         decide: (vouched, body) =>
             switch (check.checkBody(vouched, body.asUnmodifiableView())) {
               Record(:final response) => _recording(body, response),
               final Refuse refusal => _Refusing(refusal),
             },
         translator: translator,
         rawDeliveries: rawDeliveries,
         logbook: logbook,
         path: path,
         budget: budget,
         rate: rate,
         maxBodyBytes: maxBodyBytes,
         maxInFlight: maxInFlight,
         refusalHeaders: refusalHeaders,
         now: now,
         log: log,
       );

  /// A relay that records a projection of each authentic delivery in place
  /// of what arrived, so a field the projection doesn't name is never
  /// recorded.
  RelayServer.projecting({
    required ChecksAndProjectsDeliveries<V> check,
    required TranslatesRelayedEvents translator,
    required KeepsRawDeliveries rawDeliveries,
    required LogbookSocket logbook,
    required RelayPath path,
    required Duration budget,
    required WriteRateBound rate,
    int maxBodyBytes = defaultMaxBodyBytes,
    int maxInFlight = defaultMaxInFlight,
    Map<FinalRefusalStatus, List<ResponseHeader>> refusalHeaders = const {},
    DateTime Function() now = DateTime.now,
    void Function(String line) log = _stderr,
  }) : this._(
         check: check,
         decide: (vouched, body) =>
             switch (check.checkBody(vouched, body.asUnmodifiableView())) {
               RecordProjection(:final projection, :final response) =>
                 _recording(_encode(projection), response),
               final Refuse refusal => _Refusing(refusal),
             },
         translator: translator,
         rawDeliveries: rawDeliveries,
         logbook: logbook,
         path: path,
         budget: budget,
         rate: rate,
         maxBodyBytes: maxBodyBytes,
         maxInFlight: maxInFlight,
         refusalHeaders: refusalHeaders,
         now: now,
         log: log,
       );

  RelayServer._({
    required this.check,
    required this._decide,
    required TranslatesRelayedEvents translator,
    required this.rawDeliveries,
    required this.logbook,
    required this.path,
    required this.budget,
    required this.rate,
    required this.maxBodyBytes,
    required this.maxInFlight,
    required Map<FinalRefusalStatus, List<ResponseHeader>> refusalHeaders,
    required this._now,
    required this.log,
  }) : _refusalHeaders = _distinctNames(refusalHeaders),
       _translator = translator.source == check.source
           ? translator
           : throw ArgumentError.value(
               translator.source,
               'translator',
               'translates ${translator.source} but the check is for '
                   '${check.source}',
             ) {
    if (budget < leastBudget) {
      throw ArgumentError.value(
        budget,
        'budget',
        'leaves no time to translate: the least is $leastBudget',
      );
    }
  }

  /// The shortest [budget] a relay takes: the 250ms kept back to answer and
  /// the 50ms least a translator is given, twice over, since the write keeps
  /// as much as the translator gets. With less, every delivery is refused.
  static const leastBudget = Duration(milliseconds: 350);

  /// [chosen] by status. A name given twice for one status is a bug in the
  /// source's bin: the raw path would send two lines and dart:io would fold
  /// them into one, so the two refusal paths would disagree.
  static Map<RefusalStatus, List<ResponseHeader>> _distinctNames(
    Map<FinalRefusalStatus, List<ResponseHeader>> chosen,
  ) => {
    for (final MapEntry(:key, :value) in chosen.entries)
      key.status: value.map((h) => h.name).toSet().length == value.length
          ? List.unmodifiable(value)
          : throw ArgumentError.value(
              value,
              'refusalHeaders',
              'names a header twice for ${key.name}',
            ),
  };

  /// The body cap both constructors default to.
  static const defaultMaxBodyBytes = 1024 * 1024;

  /// The in-flight cap both constructors default to.
  static const defaultMaxInFlight = 64;

  /// How deep a check's JSON may nest. Deeper is refused, not encoded.
  static const _maxJsonDepth = 64;

  /// [o] as the bytes the relay records or sends, or null when it nests
  /// past [_maxJsonDepth]. A `JsonObject` holds only values `jsonEncode`
  /// can write, but nothing bounds its depth, and `jsonEncode` recurses.
  static Uint8List? _encode(JsonObject o) {
    bool within(Object? v, int depth) =>
        depth <= _maxJsonDepth &&
        switch (v) {
          final List<Object?> l => l.every((e) => within(e, depth + 1)),
          _ => switch (JsonObject.parse(v)) {
            final JsonObject o => o.keys.every(
              (k) => within(o.raw(k), depth + 1),
            ),
            null => true,
          },
        };
    return within(o, 0) ? utf8.encode(jsonEncode(o)) : null;
  }

  /// What to record and send, both encoded before the write, or
  /// [_TooDeep] when either nests too deep.
  static _Decided _recording(Uint8List? bytes, JsonObject? response) {
    final sent = response == null ? null : _encode(response);
    if (bytes == null || (response != null && sent == null)) {
      return const _TooDeep();
    }
    return _Recording(bytes, sent);
  }

  /// The source's check. Its body half is held in [_decide], which is the
  /// only thing that chooses the bytes recorded.
  final ChecksDeliveryHeaders<V> check;

  /// The body check, given the relay's own buffer: what to record and the
  /// response to send, both already encoded, or the refusal. A check sees
  /// only an unmodifiable view of the buffer.
  final _Decided Function(V vouched, Uint8List body) _decide;

  /// The logbook service's write socket. The relay writes through its own
  /// `LogbookWriter`, whose timeout ends every write inside the budget.
  final LogbookSocket logbook;

  /// The only path taken, such as `/api/messages`.
  final RelayPath path;

  /// The whole request's time, from arrival to answer.
  final Duration budget;

  /// The bound on how fast this source's deliveries are recorded.
  final WriteRateBound rate;

  final int maxBodyBytes;

  /// The most requests handled at once. Nothing a request starts outlives
  /// its budget, so this bounds all unfinished work.
  final int maxInFlight;

  /// The headers the source adds to every refusal with a status it chose,
  /// such as one telling the sender not to retry, whether the relay or the
  /// source's check refused. Never on a 2xx, and never on a refusal worth
  /// another try.
  final Map<RefusalStatus, List<ResponseHeader>> _refusalHeaders;

  /// One line per request: the status and why, never the content.
  final void Function(String line) log;

  final DateTime Function() _now;
  int _inFlight = 0;

  /// Where each authentic delivery's bytes are kept, outside the logbook.
  final KeepsRawDeliveries rawDeliveries;

  /// The source's translator, for the same source as [check].
  final TranslatesRelayedEvents _translator;

  /// The time kept back for an answer to go out. The write's timeout leaves
  /// it, so an answer after a write fits inside the budget; an answer is
  /// never given less, so a refusal can still reach the sender.
  static const _leastToAnswer = Duration(milliseconds: 250);

  /// The least time a raw copy is given, out of the answer's reserve when
  /// the writes have spent the rest.
  static const _leastToKeep = Duration(milliseconds: 50);

  /// Copies to [rawDeliveries] started and not yet finished, timed out or
  /// not.
  var _copiesRunning = 0;

  /// The least time a translator is given. With less left, the delivery is
  /// answered 503 for the source to retry with a whole budget, rather than
  /// timed out because a slow body left a sliver.
  static const _leastToTranslate = Duration(milliseconds: 50);

  /// Serves [server] until it closes, each request on its own.
  ///
  /// An `Error` from a request is a bug, in the relay or in the source's
  /// check, and is not caught: it ends the process, and the deployment
  /// restarts it. So a check must turn any input into a [Refuse] or an
  /// `Exception` (answered 500), never an `Error`. A translator's throw is
  /// different: it writes nothing and is answered 200.
  ///
  /// Before the first request it sends the translator to an isolate once,
  /// so one holding something an isolate can't take (a port, a socket)
  /// fails here, at start, rather than on a delivery.
  Future<void> serve(HttpServer server) async {
    await _sendToIsolate(_translator);
    await server.forEach((req) => unawaited(handle(req)));
  }

  /// Sends [translator], and nothing else, to an isolate and back. Static, so
  /// the closure's context can't hold `this` and send the whole server.
  static Future<void> _sendToIsolate(TranslatesRelayedEvents translator) =>
      Isolate.run(() => translator.source);

  /// Handles one request.
  Future<void> handle(HttpRequest req) async {
    final clock = Stopwatch()..start();
    Duration left() {
      final rest = budget - clock.elapsed;
      return rest < _leastToAnswer ? _leastToAnswer : rest;
    }

    final full = _inFlight >= maxInFlight;
    if (!full) _inFlight++;
    try {
      await (full
          ? _refuseUnread(req, RefusalStatus.serviceUnavailable, 'busy', left)
          : _handle(req, clock, left));
    } on Exception catch (e) {
      // The checks and the write turn their exceptions into answers, so
      // only answering throws here, on a connection the sender closed or
      // stopped reading: there is no one left to answer.
      log('${check.source} relay: answer not sent: ${e.runtimeType}');
    } finally {
      if (!full) _inFlight--;
    }
  }

  Future<void> _handle(
    HttpRequest req,
    Stopwatch clock,
    Duration Function() left,
  ) async {
    // Read once, as the request arrives: the header check's clock.
    final arrived = _now();
    // wire-ok: the HTTP method, checked against the one we accept.
    if (req.method != 'POST') {
      return _refuseUnread(req, RefusalStatus.methodNotAllowed, 'method', left);
    }
    if (req.uri.path != path.value) {
      return _refuseUnread(req, RefusalStatus.notFound, 'path', left);
    }
    if (req.contentLength > maxBodyBytes) {
      return _refuseUnread(req, RefusalStatus.payloadTooLarge, 'length', left);
    }

    final headers = <String, String>{};
    req.headers.forEach((name, values) => headers[name] = values.join(','));
    final HeaderCheck<V> onHeaders;
    try {
      onHeaders = check.checkHeaders(DeliveryHeaders(headers), arrived);
    } on Exception catch (e) {
      // Unread like every other refusal before the body: answering with
      // `close()` would wait on whatever body the sender chooses to send.
      return _refuseUnread(
        req,
        RefusalStatus.internalServerError,
        'header check threw ${e.runtimeType}',
        left,
      );
    }
    final V vouched;
    switch (onHeaders) {
      case HeadersRefused(:final status, :final reason):
        return _refuseUnread(req, status, reason, left);
      case HeadersVouch(vouched: final v):
        vouched = v;
    }

    final Uint8List bytes;
    // The read keeps back the time an answer needs, as the write does, so a
    // refusal after a slow body still goes out inside the budget.
    switch (await _read(req, budget - clock.elapsed - _leastToAnswer)) {
      case _TooLarge():
        return _refuseUnread(req, RefusalStatus.payloadTooLarge, 'body', left);
      case _TooSlow():
        return _refuseUnread(
          req,
          RefusalStatus.requestTimeout,
          'body slow',
          left,
        );
      // Worth another try: the bytes never all arrived, so the same delivery
      // sent again may be recorded.
      case _Broken(:final error):
        return _refuseUnread(
          req,
          RefusalStatus.requestTimeout,
          'body broken ${error.runtimeType}',
          left,
        );
      case _Read(bytes: final b):
        bytes = b;
    }

    // From here the body is read, so `close()` has nothing left to wait on.
    final _Decided decided;
    try {
      decided = _decide(vouched, bytes);
    } on Exception catch (e) {
      return _refuse(
        req,
        RefusalStatus.internalServerError,
        'body check threw ${e.runtimeType}',
        left,
      );
    }
    final _Recording recording;
    switch (decided) {
      case _Refusing(refusal: Refuse(:final status, :final reason)):
        return _refuse(req, status, reason, left);
      case _TooDeep():
        return _refuse(
          req,
          RefusalStatus.internalServerError,
          'body check returned JSON nested past $_maxJsonDepth levels',
          left,
        );
      case final _Recording r:
        recording = r;
    }

    // After the check, so only authentic deliveries spend the bound: an
    // unauthenticated sender can't use it up and shut out the source.
    if (!rate.take()) {
      return _refuse(req, RefusalStatus.tooManyRequests, 'rate bound', left);
    }

    final event = RelayedEvent(source: check.source, bytes: recording.bytes);
    // Half of what remains, so the writes keep the other half.
    final within = (budget - clock.elapsed - _leastToAnswer) ~/ 2;
    if (within < _leastToTranslate) {
      rate.giveBack();
      return _refuse(
        req,
        RefusalStatus.serviceUnavailable,
        'budget spent before translate',
        left,
      );
    }
    final List<(SenderWritableKind, Uint8List)> entries;
    switch (await _entriesOf(event, within)) {
      case _Entries(entries: final e):
        entries = e;
      case _NotStarted():
        // Nothing was translated, so the retry may be: give the room back.
        rate.giveBack();
        return _refuse(
          req,
          RefusalStatus.serviceUnavailable,
          'translator not started',
          left,
        );
      case _RanOut():
        // A loaded host may finish it on the retry, and a 200 here would
        // leave a real message only in the raw store. The room stays
        // spent, so a delivery that runs out every time is bounded by the
        // rate as well as the platform's retry limit.
        return _refuse(
          req,
          RefusalStatus.serviceUnavailable,
          'translator ran out of time',
          left,
        );
    }
    final whys = <String>[];
    for (final (i, (kind, entry)) in entries.indexed) {
      final (outcome, why) = await _write(kind, entry, clock);
      switch (outcome) {
        case _Outcome.recorded:
          whys.add(why);
        case _Outcome.absent when i == 0:
          // Certainly nothing of it in the logbook: give the room back, or
          // an outage would leave the bound spent on the retries.
          rate.giveBack();
          return _refuse(req, RefusalStatus.serviceUnavailable, why, left);
        case _Outcome.absent || _Outcome.unknown:
          // Some of it may be in, so the room stays spent: the bound counts
          // what could be recorded, not what was confirmed. The retry's
          // entries already written come back AlreadyRecorded.
          return _refuse(req, RefusalStatus.serviceUnavailable, why, left);
      }
    }
    // Only now, on the one path the source won't resend: a refused delivery
    // is kept on its retry, so the store grows only with spent rate room.
    final leftToKeep = budget - clock.elapsed - _leastToAnswer;
    await _keepRaw(
      event,
      leftToKeep > _leastToKeep ? leftToKeep : _leastToKeep,
    );
    return _send(
      req,
      200,
      whys.isEmpty ? 'nothing to record' : whys.join(', '),
      left,
      response: recording.response,
    );
  }

  /// Keeps [event]'s bytes in [rawDeliveries] [within] that time, logging
  /// loudly when it can't: the copy is for checking later, and losing one
  /// must never lose the delivery. A timed-out copy can't be cancelled, so
  /// at most [maxInFlight] are left running; past that, copies are skipped
  /// and logged until the store answers again.
  Future<void> _keepRaw(RelayedEvent event, Duration within) async {
    if (_copiesRunning >= maxInFlight) {
      log(
        '${check.source} relay: RAW DELIVERY NOT KEPT '
        '${event.bytesSha256.hex}: $_copiesRunning copies still running',
      );
      return;
    }
    _copiesRunning++;
    final copy = rawDeliveries.keep(event).whenComplete(() => _copiesRunning--);
    try {
      await copy.timeout(within);
    } on Object catch (e) {
      // Catches an Error too: a store's bug must not end the process.
      log(
        '${check.source} relay: RAW DELIVERY NOT KEPT '
        '${event.bytesSha256.hex}: ${e.runtimeType}',
      );
    }
  }

  /// The entries recording [event]'s translated events, translated and
  /// encoded in an isolate of its own that is killed if it runs past
  /// [within]: [_RanOut] then, and [_NotStarted] when the isolate couldn't
  /// be started. Translations that the translator throws on, or that the
  /// vocabulary refuses to encode, make no entries, as an unreadable
  /// delivery's don't: a retry of the same bytes would fail the same way,
  /// so the delivery is answered rather than refused for ever.
  ///
  /// The isolate shares this one's heap, so a translator that runs out of
  /// memory still ends the process; only its time is bounded.
  Future<_Translation> _entriesOf(RelayedEvent event, Duration within) async {
    final clock = Stopwatch()..start();
    final port = ReceivePort();
    final Isolate isolate;
    try {
      // An exit or an uncaught error arrives on the same port, so a dead
      // isolate ends the wait as a reply would.
      isolate = await Isolate.spawn(
        _translateIn,
        (port.sendPort, _translator, event),
        onExit: port.sendPort,
        onError: port.sendPort,
        debugName: '${check.source} translator',
      );
    } on Object catch (e) {
      // Catches an Error too: a translator that can't be sent throws an
      // ArgumentError when [handle] is driven without [serve]'s check.
      port.close();
      log('${check.source} relay: translator not started ${e.runtimeType}');
      return const _NotStarted();
    }
    final _Reply reply = switch (await port.first.timeout(
      within - clock.elapsed,
      onTimeout: () => const _RanPast(),
    )) {
      final _Reply r => r,
      // null from onExit, or onError's [error, stack].
      _ => const _EndedSilent(),
    };
    // Names the raw-store copy, for finding and translating it again.
    final sha = event.bytesSha256.hex;
    switch (reply) {
      case _Translated(:final entries, :final unreadable, :final of):
        if (unreadable > 0) {
          log('${check.source} relay: UNREADABLE $unreadable of $of in $sha');
        }
        return _Entries(entries);
      case _TranslatorThrew(:final error):
        log('${check.source} relay: TRANSLATOR THREW $error in $sha');
      case _NotEncodable(:final error):
        log('${check.source} relay: NOT ENCODABLE $error in $sha');
      case _NamesAnotherPlatform(:final item):
        log(
          '${check.source} relay: TRANSLATOR BUG: item $item names another '
          'platform, so nothing of the delivery is written, in $sha',
        );
      case _RanPast():
        isolate.kill(priority: Isolate.immediate);
        log(
          '${check.source} relay: translator ran past '
          '${within.inMilliseconds}ms',
        );
        return const _RanOut();
      case _EndedSilent():
        log('${check.source} relay: translator isolate ended without a reply');
    }
    return const _Entries([]);
  }

  /// Runs in the translator's isolate: [job]'s event translated and
  /// encoded, or how that failed, sent back as the isolate exits.
  static void _translateIn(
    (SendPort, TranslatesRelayedEvents, RelayedEvent) job,
  ) {
    final (reply, translator, event) = job;
    final Translations translations;
    try {
      translations = translator.translate(event);
    } on Object catch (e) {
      // Catches an Error too: hostile bytes most often reach a parser's
      // RangeError or StateError, not an Exception.
      Isolate.exit(reply, _TranslatorThrew(e.runtimeType));
    }
    final _Reply encoded;
    try {
      encoded = switch (encodeRelayedTranslations(event, translations)) {
        EntriesToWrite(:final entries) => _Translated(
          entries,
          unreadable: translations.items.whereType<Unreadable>().length,
          of: translations.items.length,
        ),
        TranslationNamesAnotherPlatform(:final item) => _NamesAnotherPlatform(
          item,
        ),
      };
    } on Object catch (e) {
      // Catches an Error too: what is encoded is the translator's output,
      // built from bytes a stranger sent.
      Isolate.exit(reply, _NotEncodable(e.runtimeType));
    }
    Isolate.exit(reply, encoded);
  }

  /// Writes [entry] as [kind] in what remains of the budget by [clock],
  /// keeping back the time an answer needs, and says what became of it.
  ///
  /// The relay's own `LogbookWriter`, whose timeout is that remainder: it
  /// destroys its socket when that runs out, so the write ends inside the
  /// budget and nothing waits on it after.
  Future<(_Outcome, String)> _write(
    SenderWritableKind kind,
    Uint8List entry,
    Stopwatch clock,
  ) async {
    final remaining = budget - clock.elapsed - _leastToAnswer;
    if (remaining <= Duration.zero) {
      return (_Outcome.absent, 'budget spent before write');
    }
    final WriteResult result;
    try {
      result = await LogbookWriter(
        logbook.path,
        timeout: remaining,
      ).write(kind, entry);
    } on Exception catch (e) {
      // The client turns its own failures into Unanswered; anything else
      // it lets through may have reached the logbook all the same.
      return (_Outcome.unknown, 'writer threw ${e.runtimeType}');
    }
    return switch (result) {
      Written(:final entry) => (_Outcome.recorded, 'recorded ${entry.hex}'),
      AlreadyRecorded(:final entry) => (
        _Outcome.recorded,
        'already ${entry.hex}',
      ),
      // A chain start has no tip to be behind: the writer isn't one we know.
      NotTip(:final tip) => (_Outcome.absent, 'not-tip ${tip.hex}'),
      // A 503 either way: whatever made the logbook refuse is the relay's
      // setup or the logbook's, and once it changes a retry is recorded.
      WriteRefused(:final refusal) when !refusal.retryLater => (
        _Outcome.absent,
        'refused ${refusal.why}, and will refuse every retry until the '
            "relay's user or the logbook's sender table changes",
      ),
      WriteRefused(:final why) => (_Outcome.absent, 'refused $why'),
      // The writer's own words: failed partway, and may be in.
      WriteFailed(:final why) => (_Outcome.unknown, 'failed $why'),
      Unanswered(:final why) => (_Outcome.unknown, 'unanswered $why'),
    };
  }

  /// The body, read until it ends, passes the cap, or [within] runs out.
  Future<_Body> _read(HttpRequest req, Duration within) async {
    if (within <= Duration.zero) return const _TooSlow();
    final builder = BytesBuilder(copy: false);
    final done = Completer<_Body>();
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(within, () {
      if (!done.isCompleted) done.complete(const _TooSlow());
    });
    sub = req.listen(
      (chunk) {
        if (builder.length + chunk.length > maxBodyBytes) {
          if (!done.isCompleted) done.complete(const _TooLarge());
          return;
        }
        builder.add(chunk);
      },
      onDone: () {
        if (!done.isCompleted) done.complete(_Read(builder.takeBytes()));
      },
      onError: (Object e) {
        if (!done.isCompleted) done.complete(_Broken(e));
      },
    );
    final body = await done.future;
    timer.cancel();
    // Paused, not cancelled: cancelling the body detaches dart:io's request
    // from its response, and the refusal then can't take the socket to
    // drop it. Destroying the socket ends the subscription.
    if (body is! _Read) sub.pause();
    return body;
  }

  /// Answers a request whose body has been read. The response's deadline is
  /// what remains of the budget: a sender that stops reading can't hold the
  /// request past it. (Not set earlier: a deadline that fired during the
  /// body read would destroy the socket under it.)
  Future<void> _refuse(
    HttpRequest req,
    RefusalStatus status,
    String reason,
    Duration Function() left,
  ) => _send(req, status.code, reason, left, added: _headersOf(status));

  /// Every header a refusal of [status] carries beyond framing, on either
  /// path: `allow` on a 405, as HTTP requires, then the source's own.
  List<(String, String)> _headersOf(RefusalStatus status) => [
    if (status == RefusalStatus.methodNotAllowed) ('allow', 'POST'),
    for (final h in _refusalHeaders[status] ?? const <ResponseHeader>[])
      (h.name, h.value),
  ];

  /// [_refuse] and the recorded answer's shared body. Only those two call
  /// it, so every status a relay answers is 200 or a [RefusalStatus].
  Future<void> _send(
    HttpRequest req,
    int status,
    String reason,
    Duration Function() left, {
    Uint8List? response,
    List<(String, String)> added = const [],
  }) async {
    _log(status, reason);
    req.response
      ..deadline = left()
      ..statusCode = status;
    for (final (name, value) in added) {
      req.response.headers.add(name, value);
    }
    if (response != null) {
      req.response.headers.contentType = ContentType.json;
      req.response.add(response);
    }
    await req.response.close();
  }

  /// Answers [status] and drops the connection, leaving the rest of the
  /// body unread. dart:io's `response.close()` reads the whole request body
  /// before it sends a byte, so a refusal sent with it would still wait on
  /// whatever the sender chooses to send.
  ///
  /// The socket is taken before anything is written to it, so no output is
  /// pending when it is handed over, and the status line is written to it
  /// directly. The flush gets what remains of the budget, and the socket is
  /// destroyed whatever it does.
  Future<void> _refuseUnread(
    HttpRequest req,
    RefusalStatus status,
    String reason,
    Duration Function() left,
  ) async {
    _log(status.code, reason);
    final socket = await req.response.detachSocket(writeHeaders: false);
    try {
      socket.write(
        'HTTP/1.1 ${status.code} ${status.phrase}\r\n'
        '${_headersOf(status).map((h) => '${h.$1}: ${h.$2}\r\n').join()}'
        'content-length: 0\r\nconnection: close\r\n\r\n',
      );
      await socket.flush().timeout(left());
    } on TimeoutException {
      // The sender isn't reading; it gets no answer, as a dropped one.
    } finally {
      socket.destroy();
    }
  }

  /// One line per request. A reason can carry what a sender sent (a header
  /// value in a source's refusal), so control characters are escaped and a
  /// sender can't start a line of its own.
  void _log(int status, String reason) => log(
    '${check.source} relay: $status '
    '${reason.replaceAllMapped(_control, (m) => '\\x${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(2, '0')}')}',
  );

  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  static void _stderr(String line) => stderr.writeln(line);
}

sealed class _Body {
  const _Body();
}

final class _Read extends _Body {
  const _Read(this.bytes);
  final Uint8List bytes;
}

final class _TooLarge extends _Body {
  const _TooLarge();
}

final class _TooSlow extends _Body {
  const _TooSlow();
}

/// The body stream failed: the sender went away mid-body.
final class _Broken extends _Body {
  const _Broken(this.error);

  /// What the stream failed with; only its type is logged.
  final Object error;
}

/// What a body check decided, whichever kind of check it was.
sealed class _Decided {
  const _Decided();
}

/// Record [bytes], then answer 2xx with [response]. Both are encoded before
/// the write, so nothing after it can fail on what a check returned.
final class _Recording extends _Decided {
  const _Recording(this.bytes, this.response);
  final Uint8List bytes;
  final Uint8List? response;
}

/// The check returned a projection or response nested past
/// [RelayServer._maxJsonDepth]: its bug, answered 500 before anything is
/// written.
final class _TooDeep extends _Decided {
  const _TooDeep();
}

final class _Refusing extends _Decided {
  const _Refusing(this.refusal);
  final Refuse refusal;
}

/// What became of translating a delivery.
sealed class _Translation {
  const _Translation();
}

/// The entries to write: one per translated event, perhaps none.
final class _Entries extends _Translation {
  const _Entries(this.entries);
  final List<(SenderWritableKind, Uint8List)> entries;
}

/// The translator's isolate couldn't be started.
final class _NotStarted extends _Translation {
  const _NotStarted();
}

/// The translator ran past its time and was killed.
final class _RanOut extends _Translation {
  const _RanOut();
}

/// What the translator's isolate came to: only types, never what the
/// translator was reading.
sealed class _Reply {
  const _Reply();
}

/// The entries, translated and encoded: one per translated event, from a
/// delivery of [of] items, [unreadable] of them unreadable.
final class _Translated extends _Reply {
  const _Translated(this.entries, {required this.unreadable, required this.of});
  final List<(SenderWritableKind, Uint8List)> entries;
  final int unreadable;
  final int of;
}

/// The translator threw an [error] of this type.
final class _TranslatorThrew extends _Reply {
  const _TranslatorThrew(this.error);
  final Type error;
}

/// The vocabulary refused the translations with an [error] of this type.
final class _NotEncodable extends _Reply {
  const _NotEncodable(this.error);
  final Type error;
}

/// The translation at [item] names an address or actor on another platform
/// than the source's: the translator is wrong.
final class _NamesAnotherPlatform extends _Reply {
  const _NamesAnotherPlatform(this.item);
  final int item;
}

/// The isolate ran past its time.
final class _RanPast extends _Reply {
  const _RanPast();
}

/// The isolate ended, or failed uncaught, without sending a reply.
final class _EndedSilent extends _Reply {
  const _EndedSilent();
}

/// What became of a write.
enum _Outcome {
  /// The logbook holds it.
  recorded,

  /// The logbook certainly doesn't hold it.
  absent,

  /// It may or may not be in.
  unknown,
}
