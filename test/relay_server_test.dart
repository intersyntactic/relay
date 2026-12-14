import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart'
    show CaughtUp, Entry, ReadRefused, ReadUnreachable, Subscribed;
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    hide Unreadable;
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    as vocabulary
    show Unreadable;
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_relay/is_relay.dart';
import 'package:test/test.dart';

/// A source whose header check wants `x-test-key: good` and whose body check
/// refuses a body of `refuse`.
final class _TestCheck implements ChecksDeliveries<String> {
  final seenBodies = <Uint8List>[];
  String reason = 'bad key';

  @override
  RelayedEventSource get source => RelayedEventSource.parse('test')!;

  /// A key of `throw` makes the header check throw, as a source parser that
  /// throws `FormatException` on a malformed header would.
  @override
  HeaderCheck<String> checkHeaders(DeliveryHeaders headers, DateTime now) =>
      switch (headers['X-Test-Key']) {
        'good' => const HeadersVouch('good'),
        'throw' => throw const FormatException('bad header'),
        _ => HeadersRefused(RefusalStatus.unauthorized, reason),
      };

  @override
  BodyVerdict checkBody(String vouched, Uint8List body) {
    seenBodies.add(body);
    return switch (utf8.decode(body)) {
      'refuse' => const Refuse(RefusalStatus.forbidden, 'refused body'),
      'refuse 405' => const Refuse(
        RefusalStatus.methodNotAllowed,
        'refused body',
      ),
      'bad response' => Record(response: JsonObject.of({'at': DateTime(2026)})),
      _ => Record(response: JsonObject.of({'ok': vouched})),
    };
  }
}

/// A source that projects: the same header check as [_TestCheck], and a body
/// check that keeps only a JSON body's `text`, so its `token` is never
/// recorded. A body of `refuse` is refused, `throw` makes it throw,
/// `non-json` builds a projection checked_json refuses, and `deep` one
/// nested past the relay's depth bound.
final class _ProjectingCheck implements ChecksAndProjectsDeliveries<String> {
  final seenBodies = <Uint8List>[];

  @override
  RelayedEventSource get source => RelayedEventSource.parse('test')!;

  @override
  HeaderCheck<String> checkHeaders(DeliveryHeaders headers, DateTime now) =>
      headers['X-Test-Key'] == 'good'
      ? const HeadersVouch('good')
      : const HeadersRefused(RefusalStatus.unauthorized, 'bad key');

  @override
  ProjectedVerdict checkBody(String vouched, Uint8List body) {
    seenBodies.add(body);
    final text = utf8.decode(body);
    if (text == 'refuse') {
      return const Refuse(RefusalStatus.forbidden, 'refused body');
    }
    if (text == 'throw') throw const FormatException('unreadable');
    if (text == 'non-json') {
      return RecordProjection(JsonObject.of({'at': DateTime(2026)}));
    }
    if (text == 'deep') {
      Object? nested = 'bottom';
      for (var i = 0; i < 100; i++) {
        nested = {'down': nested};
      }
      return RecordProjection(JsonObject.of({'nested': nested}));
    }
    final activity = JsonObject.parse(jsonDecode(text))!;
    return RecordProjection(
      JsonObject.of({'projection': 1, 'text': activity.string('text')}),
      response: JsonObject.of({'ok': vouched}),
    );
  }
}

/// A translator whose memory is every body it has learnt, in order. It
/// learns a body's text, translates every body as nothing to admit, and
/// throws on a body of `crash`, as a parser would on hostile bytes. Each
/// call records the memory it translated against.
final class _WordTranslator
    implements TranslatesRelayedEvents<List<String>, String> {
  final memories = <List<String>>[];

  @override
  RelayedEventSource get source => RelayedEventSource.parse('test')!;

  @override
  List<String> get start => const [];

  @override
  String get nothingLearnt => '';

  @override
  (Translations, String) translate(List<String> memory, RelayedEvent event) {
    memories.add(memory);
    final text = utf8.decode(event.bytes);
    if (text == 'crash') throw RangeError('crafted input');
    return (Translations.one(const NothingToAdmit()), text);
  }

  @override
  List<String> remember(List<String> memory, String learnt) =>
      learnt.isEmpty ? memory : [...memory, learnt];

  @override
  String? learntFromJson(JsonObject json) => json.stringOrNull('word');

  @override
  JsonObject learntToJson(String learnt) => JsonObject.of({'word': learnt});
}

/// The entry for a delivery of [text] that taught [learnt], as the logbook
/// would hand it back to the relay that wrote it.
Entry _ownEntry(String text, {JsonObject? learnt}) {
  final translator = _WordTranslator();
  final (kind, body) = encodeRelayedDelivery(
    RelayedEvent(
      source: translator.source,
      receivedAt: DateTime.utc(2026),
      bytes: utf8.encode(text),
    ),
    translations: Translations.one(const NothingToAdmit()),
    learnt: learnt ?? translator.learntToJson(text),
  );
  final recorded = Uint8List.fromList([
    ...utf8.encode('${kind.name}\n\n'),
    ...body,
  ]);
  return Entry(
    id: ObjectId.of(recorded),
    kind: kind,
    previous: null,
    trajectory: null,
    recorded: recorded,
  );
}

/// How the fake logbook answers a write.
enum _Answer { ok, duplicate, refusedKind, notYet, failed, notTip, silent }

/// A logbook write service on a Unix socket, speaking its wire protocol:
/// the request `<kind>\n<previous>\n<body>` to the end of the stream, then
/// one line back naming the request's hash.
final class _FakeLogbook {
  _FakeLogbook._(this._server, this.socket, this._dir);

  static Future<_FakeLogbook> start() async {
    final dir = await Directory.systemTemp.createTemp('relay');
    final path = '${dir.path}/w.sock';
    final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    final logbook = _FakeLogbook._(server, LogbookSocket.parse(path)!, dir);
    server.listen(logbook._serve);
    return logbook;
  }

  final ServerSocket _server;
  final Directory _dir;
  final LogbookSocket socket;
  final _open = <Socket>[];

  _Answer answer = _Answer.ok;

  /// Each request, in full, as it arrived.
  final requests = <Uint8List>[];

  /// Completes when the first request has arrived.
  final called = Completer<void>();

  /// While set, no answer is sent until it completes.
  Completer<void>? hold;

  /// The entries the relay's subscription hands on before its caught-up.
  final backlog = <Entry>[];

  /// While set, the subscription's caught-up waits until it completes.
  Completer<void>? holdCaughtUp;

  /// Where each subscription the relay opened started after.
  final subscribedFrom = <ObjectId?>[];

  /// The subscription open now.
  StreamController<Subscribed>? live;

  /// The relay's subscription to its own entries: [backlog] after `from`,
  /// a caught-up, then each entry written while it is open.
  Stream<Subscribed> subscribe(RelayedEventSource source, ObjectId? from) {
    subscribedFrom.add(from);
    final out = live = StreamController<Subscribed>();
    Future<void>(() async {
      final after = from == null
          ? 0
          : backlog.indexWhere((e) => e.id == from) + 1;
      backlog.skip(after).forEach(out.add);
      await holdCaughtUp?.future;
      if (!out.isClosed) out.add(const CaughtUp(null));
    });
    return out.stream;
  }

  Future<void> _serve(Socket s) async {
    _open.add(s);
    final b = BytesBuilder();
    try {
      await s.forEach(b.add);
    } on SocketException {
      return;
    }
    final request = b.takeBytes();
    requests.add(request);
    if (!called.isCompleted) called.complete();
    await hold?.future;
    final id = ObjectId.of(request).hex;
    if (answer == _Answer.ok) {
      final (kind, _) = parse(request);
      final echoed = Entry(
        id: ObjectId.of(request),
        kind: kind,
        previous: null,
        trajectory: null,
        recorded: request,
      );
      backlog.add(echoed);
      final open = live;
      if (open != null && !open.isClosed) open.add(echoed);
    }
    final line = switch (answer) {
      _Answer.ok => 'ok $id',
      _Answer.duplicate => 'refused duplicate $id',
      _Answer.refusedKind => 'refused kind test-event for user 1000',
      _Answer.notYet => 'refused not-yet',
      _Answer.failed => 'failed disk',
      _Answer.notTip => 'refused not-tip ${ObjectId.of(Uint8List(2)).hex}',
      _Answer.silent => null,
    };
    if (line == null) return;
    try {
      s.write('$line\n');
      await s.close();
    } on SocketException {
      // The relay gave up and destroyed its end.
    }
  }

  /// The entry's kind and body, read back from [request].
  static (Kind, Uint8List) parse(Uint8List request) {
    final first = request.indexOf(0x0a);
    final second = request.indexOf(0x0a, first + 1);
    return (
      Kind.parse(utf8.decode(request.sublist(0, first)))!,
      Uint8List.sublistView(request, second + 1),
    );
  }

  bool _stopped = false;

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    for (final s in _open) {
      s.destroy();
    }
    await _server.close();
    await _dir.delete(recursive: true);
  }
}

void main() {
  late HttpServer server;
  late _TestCheck check;
  late _WordTranslator translator;
  late Future<void> running;
  late _ProjectingCheck projector;
  late _FakeLogbook logbook;
  late List<String> logged;
  late Uri url;
  var started = false;
  var bound = false;

  Future<void> start({
    Duration budget = const Duration(seconds: 2),
    int burst = 100,
    int maxBodyBytes = 1024,
    int maxInFlight = 8,
    bool projecting = false,
    Map<FinalRefusalStatus, List<ResponseHeader>> refusalHeaders = const {},
    void Function(_FakeLogbook logbook)? before,
  }) async {
    started = true;
    bound = false;
    check = _TestCheck();
    projector = _ProjectingCheck();
    translator = _WordTranslator();
    logbook = await _FakeLogbook.start();
    before?.call(logbook);
    logged = [];
    final listening = Completer<void>();
    final relayPath = RelayPath.parse('/in')!;
    final rate = WriteRateBound(perMinute: 1, burst: burst);
    running =
        (projecting
                ? RelayServer.projecting(
                    check: projector,
                    translator: translator,
                    logbook: logbook.socket,
                    ownEntries: logbook.subscribe,
                    path: relayPath,
                    budget: budget,
                    rate: rate,
                    maxBodyBytes: maxBodyBytes,
                    maxInFlight: maxInFlight,
                    refusalHeaders: refusalHeaders,
                    log: logged.add,
                  )
                : RelayServer(
                    check: check,
                    translator: translator,
                    logbook: logbook.socket,
                    ownEntries: logbook.subscribe,
                    path: relayPath,
                    budget: budget,
                    rate: rate,
                    maxBodyBytes: maxBodyBytes,
                    maxInFlight: maxInFlight,
                    refusalHeaders: refusalHeaders,
                    log: logged.add,
                  ))
            .run(
              InternetAddress.loopbackIPv4,
              0,
              onListening: (boundServer) {
                server = boundServer;
                bound = true;
                url = Uri.parse('http://127.0.0.1:${boundServer.port}/in');
                listening.complete();
              },
            );
    // A run that ends before listening (a broken memory) ends the wait too.
    await Future.any([listening.future, running]);
  }

  tearDown(() async {
    if (!started) return;
    started = false;
    if (bound) await server.close(force: true);
    await running.catchError((Object _) {});
    await logbook.stop();
  });

  Future<(int, String)> post(String body) async {
    final client = HttpClient();
    try {
      final req = await client.postUrl(url);
      req.headers.set('x-test-key', 'good');
      req.write(body);
      final res = await req.close();
      return (res.statusCode, await utf8.decodeStream(res));
    } finally {
      client.close(force: true);
    }
  }

  /// The whole response to a request written to a raw socket: a refusal
  /// sent unread drops the connection after it, which an HttpClient still
  /// writing can report as a broken pipe instead of a status.
  Future<String> rawResponse({
    String method = 'POST',
    String path = '/in',
    String key = 'good',
    String body = 'x',
    int? declaredLength,
  }) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    socket.write(
      '$method $path HTTP/1.1\r\nhost: x\r\nx-test-key: $key\r\n'
      'connection: close\r\n'
      'content-length: ${declaredLength ?? body.length}\r\n\r\n$body',
    );
    // Read to the end; a reset after the status line (the relay destroys the
    // socket with the body unread) ends the read like a close.
    final received = BytesBuilder();
    final done = Completer<void>();
    socket.listen(
      received.add,
      onDone: done.complete,
      onError: (Object _) {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    await done.future;
    socket.destroy();
    return utf8.decode(received.takeBytes());
  }

  /// The status of [rawResponse].
  Future<int> rawStatus({
    String method = 'POST',
    String path = '/in',
    String key = 'good',
    String body = 'x',
    int? declaredLength,
  }) async => int.parse(
    (await rawResponse(
      method: method,
      path: path,
      key: key,
      body: body,
      declaredLength: declaredLength,
    )).split(' ')[1],
  );

  group('records, then answers', () {
    setUp(start);

    test(
      'an authentic delivery is written, then 200 with its response',
      () async {
        final (status, body) = await post('hello');
        expect(status, 200);
        expect(jsonDecode(body), {'ok': 'good'});
        final (kind, entry) = _FakeLogbook.parse(logbook.requests.single);
        expect(kind.name, 'test-event');
        final delivery = RelayedDelivery.read(
          ObjectId.of(Uint8List(1)),
          kind,
          entry,
        );
        expect(utf8.decode(delivery!.event.bytes), 'hello');
      },
    );

    test('already recorded is also a 200', () async {
      logbook.answer = _Answer.duplicate;
      expect((await post('again')).$1, 200);
    });

    test('a response checked_json refuses to build is a 500 before anything '
        'is written, and the relay keeps serving', () async {
      expect((await post('bad response')).$1, 500);
      expect(logged.last, contains('body check threw JsonFieldException'));
      expect(logbook.requests, isEmpty);
      expect((await post('after')).$1, 200);
    });

    for (final answer in [
      _Answer.failed,
      _Answer.refusedKind,
      _Answer.notYet,
      _Answer.notTip,
    ]) {
      test('a write answered ${answer.name} is a 503, no body', () async {
        logbook.answer = answer;
        expect(await post('x'), (503, ''));
      });
    }

    test('a refusal every retry would get says so in the log', () async {
      logbook.answer = _Answer.refusedKind;
      expect((await post('x')).$1, 503);
      expect(logged.last, contains('will refuse every retry'));
    });

    test('a refusal a retry can get past does not', () async {
      logbook.answer = _Answer.notYet;
      expect((await post('x')).$1, 503);
      expect(logged.last, contains('refused not-yet'));
      expect(logged.last, isNot(contains('will refuse every retry')));
    });

    test('no logbook listening is a 503', () async {
      await File(logbook.socket.path).delete();
      expect((await post('x')).$1, 503);
    });

    test('the check sees a body it cannot write to', () async {
      await post('hello');
      expect(() => check.seenBodies.single[0] = 0, throwsUnsupportedError);
    });

    test('a duplicate is written again: no seen set', () async {
      await post('same');
      await post('same');
      expect(logbook.requests, hasLength(2));
    });
  });

  group('refuses without writing', () {
    setUp(start);

    test('a header refusal answers its status and writes nothing', () async {
      expect(await rawStatus(key: 'bad'), 401);
      expect(logbook.requests, isEmpty);
      expect(check.seenBodies, isEmpty);
      expect(logged.single, contains('401 bad key'));
    });

    test('a body refusal answers its status and writes nothing', () async {
      expect(await rawStatus(body: 'refuse'), 403);
      expect(logbook.requests, isEmpty);
    });

    test('another path is 404', () async {
      expect(await rawStatus(path: '/else'), 404);
    });

    test('another method is 405, naming the one allowed', () async {
      expect(
        await rawResponse(method: 'PUT'),
        startsWith('HTTP/1.1 405 Method Not Allowed\r\nallow: POST\r\n'),
      );
    });

    test('a declared length over the cap is 413', () async {
      expect(await rawStatus(body: 'x' * 2000), 413);
      expect(logbook.requests, isEmpty);
    });

    test(
      'a header check that throws is a 500, sent without the body',
      () async {
        // Declares 10 bytes and sends none: an answer that waited on the body
        // would never come.
        expect(
          await rawStatus(key: 'throw', body: '', declaredLength: 10),
          500,
        );
        expect(logbook.requests, isEmpty);
      },
    );

    test('a sender gone mid-body leaves the relay serving', () async {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      socket.write(
        'POST /in HTTP/1.1\r\nhost: x\r\nx-test-key: good\r\n'
        'content-length: 10\r\n\r\nab',
      );
      await socket.flush();
      socket.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await post('after')).$1, 200);
      expect(logbook.requests, hasLength(1));
    });
  });

  group('the write-rate bound', () {
    test('refuses past the burst with 429', () async {
      await start(burst: 1);
      expect((await post('one')).$1, 200);
      expect((await post('two')).$1, 429);
      expect(logbook.requests, hasLength(1));
    });

    test('is not spent by deliveries that fail the check', () async {
      await start(burst: 1);
      await rawStatus(key: 'bad');
      await rawStatus(body: 'refuse');
      expect((await post('one')).$1, 200);
    });

    test('is given back when the write certainly did not record', () async {
      await start(burst: 1);
      logbook.answer = _Answer.refusedKind;
      expect((await post('one')).$1, 503);
      logbook.answer = _Answer.ok;
      expect((await post('one')).$1, 200);
    });

    test('stays spent when the write failed partway: it may be in', () async {
      await start(burst: 1);
      logbook.answer = _Answer.failed;
      expect((await post('one')).$1, 503);
      logbook.answer = _Answer.ok;
      expect((await post('two')).$1, 429);
    });

    test('stays spent when the write went unanswered', () async {
      await start(budget: const Duration(milliseconds: 300), burst: 1);
      logbook.answer = _Answer.silent;
      expect((await post('one')).$1, 503);
      logbook.answer = _Answer.ok;
      expect((await post('two')).$1, 429);
    });

    test('refills by elapsed time, not the wall clock', () {
      var elapsed = Duration.zero;
      final bound = WriteRateBound(
        perMinute: 60,
        burst: 1,
        elapsed: () => elapsed,
      );
      expect(bound.take(), isTrue);
      expect(bound.take(), isFalse);
      elapsed += const Duration(seconds: 1);
      expect(bound.take(), isTrue);
    });
  });

  test('a reason cannot start a log line of its own', () async {
    await start();
    check.reason = 'tenant a\nforged line';
    await rawStatus(key: 'bad');
    expect(logged.single, isNot(contains('\n')));
    expect(logged.single, contains(r'tenant a\x0aforged line'));
  });

  test('a path is a slash and no whitespace or query', () {
    expect(RelayPath.parse('/api/messages')?.value, '/api/messages');
    expect(RelayPath.parse('api'), isNull);
    expect(RelayPath.parse('/a b'), isNull);
    expect(RelayPath.parse('/a?b'), isNull);
  });

  test('a logbook socket is an absolute path', () {
    expect(
      LogbookSocket.parse('/run/logbook/write.sock')?.path,
      '/run/logbook/write.sock',
    );
    expect(LogbookSocket.parse('write.sock'), isNull);
  });

  group('refusal headers', () {
    final noRetry = ResponseHeader.parse('X-No-Retry', '1')!;
    final chosen = {
      FinalRefusalStatus.forbidden: [noRetry],
      FinalRefusalStatus.methodNotAllowed: [noRetry],
      FinalRefusalStatus.unauthorized: [noRetry],
    };

    test('a door refusal of a chosen status carries them', () async {
      await start(refusalHeaders: chosen);
      expect(
        await rawResponse(method: 'PUT'),
        startsWith(
          'HTTP/1.1 405 Method Not Allowed\r\nallow: POST\r\nx-no-retry: 1\r\n',
        ),
      );
    });

    test('a header refusal of a chosen status carries them', () async {
      await start(refusalHeaders: chosen);
      expect(await rawResponse(key: 'bad'), contains('\r\nx-no-retry: 1\r\n'));
    });

    for (final projecting in [false, true]) {
      test('a body refusal of a chosen status carries them '
          '(projecting: $projecting)', () async {
        await start(refusalHeaders: chosen, projecting: projecting);
        final response = await rawResponse(body: 'refuse');
        expect(response, startsWith('HTTP/1.1 403'));
        expect(response, contains('\r\nx-no-retry: 1\r\n'));
      });
    }

    test('a 405 from the check also names the method allowed', () async {
      await start(refusalHeaders: chosen);
      final response = await rawResponse(body: 'refuse 405');
      expect(response, startsWith('HTTP/1.1 405'));
      expect(response, contains('\r\nallow: POST\r\n'));
      expect(response, contains('\r\nx-no-retry: 1\r\n'));
    });

    test('a status not chosen carries none', () async {
      await start(refusalHeaders: chosen);
      final response = await rawResponse(path: '/else');
      expect(response, startsWith('HTTP/1.1 404'));
      expect(response, isNot(contains('x-no-retry')));
    });

    test('a 200 carries none', () async {
      await start(refusalHeaders: chosen);
      final response = await rawResponse(body: 'hello');
      expect(response, startsWith('HTTP/1.1 200'));
      expect(response, isNot(contains('x-no-retry')));
    });

    test('a name given twice for one status is refused at construction', () {
      expect(
        () => RelayServer(
          check: _TestCheck(),
          translator: _WordTranslator(),
          logbook: LogbookSocket.parse('/x')!,
          ownEntries: subscribeOnLogbook(LogbookSocket.parse('/y')!),
          path: RelayPath.parse('/in')!,
          budget: const Duration(seconds: 1),
          rate: WriteRateBound(perMinute: 1, burst: 1),
          refusalHeaders: {
            FinalRefusalStatus.forbidden: [noRetry, noRetry],
          },
        ),
        throwsArgumentError,
      );
    });

    test('a header name is a lowercased token the relay does not write', () {
      expect(noRetry.name, 'x-no-retry');
      expect(ResponseHeader.parse('bad name', '1'), isNull);
      expect(ResponseHeader.parse('x:y', '1'), isNull);
      expect(ResponseHeader.parse('', '1'), isNull);
      expect(ResponseHeader.parse('Content-Length', '1'), isNull);
      for (final name in [
        'allow',
        'connection',
        'content-encoding',
        'content-type',
        'keep-alive',
        'proxy-connection',
        'te',
        'trailer',
        'transfer-encoding',
        'Upgrade',
      ]) {
        expect(ResponseHeader.parse(name, 'x'), isNull, reason: name);
      }
    });

    test('a header value cannot break its line', () {
      expect(ResponseHeader.parse('x-a', '1\r\nset-cookie: a'), isNull);
      expect(ResponseHeader.parse('x-a', '1\n'), isNull);
      expect(ResponseHeader.parse('x-a', ''), isNull);
      expect(ResponseHeader.parse('x-a', ' 1'), isNull);
      expect(ResponseHeader.parse('x-a', 'é'), isNull);
      expect(ResponseHeader.parse('x-a', 'a b')?.value, 'a b');
    });
  });

  group('the budget', () {
    test('a logbook that never answers is a 503, in time', () async {
      await start(budget: const Duration(milliseconds: 300));
      logbook.answer = _Answer.silent;
      final clock = Stopwatch()..start();
      expect((await post('slow')).$1, 503);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a body trickled past the budget is refused inside it', () async {
      await start(budget: const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      expect(await rawStatus(body: 'ab', declaredLength: 10), 408);
      // The read keeps back the answer's time, so the refusal lands before
      // the budget ends, not after it.
      // Lands near 50 ms; without the reserve, at 300 ms or later.
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 200)));
      expect(logbook.requests, isEmpty);
    });

    test('nothing a request starts holds its place past the budget', () async {
      await start(budget: const Duration(milliseconds: 300), maxInFlight: 1);
      logbook.answer = _Answer.silent;
      expect((await post('slow')).$1, 503);
      // The silent write ended with the budget, so the place is free.
      logbook.answer = _Answer.ok;
      expect((await post('after')).$1, 200);
    });
  });

  group('a projecting relay', () {
    setUp(() => start(projecting: true));

    const withToken = '{"text":"hi","token":"SECRET-AAD-JWT"}';

    test('records the projection, not the body, then 200', () async {
      final (status, body) = await post(withToken);
      expect(status, 200);
      expect(jsonDecode(body), {'ok': 'good'});
      final (kind, entry) = _FakeLogbook.parse(logbook.requests.single);
      expect(kind.name, 'test-event');
      final delivery = RelayedDelivery.read(
        ObjectId.of(Uint8List(1)),
        kind,
        entry,
      );
      expect(jsonDecode(utf8.decode(delivery!.event.bytes)), {
        'projection': 1,
        'text': 'hi',
      });
    });

    test('a field the projection leaves out is not recorded', () async {
      await post(withToken);
      final request = logbook.requests.single;
      final (kind, entry) = _FakeLogbook.parse(request);
      final delivery = RelayedDelivery.read(
        ObjectId.of(Uint8List(1)),
        kind,
        entry,
      );
      expect(utf8.decode(delivery!.event.bytes), isNot(contains('SECRET')));
      expect(utf8.decode(request), isNot(contains('SECRET')));
    });

    test('a projection checked_json refuses to build is a 500, nothing '
        'written, and the relay keeps serving', () async {
      expect((await post('non-json')).$1, 500);
      expect(logged.last, contains('body check threw JsonFieldException'));
      expect(logbook.requests, isEmpty);
      expect((await post(withToken)).$1, 200);
    });

    test('a projection nested too deep is a 500, nothing written', () async {
      expect((await post('deep')).$1, 500);
      expect(logged.last, contains('nested past 64 levels'));
      expect(logbook.requests, isEmpty);
    });

    test('a refusal is answered and nothing is written', () async {
      expect((await post('refuse')).$1, 403);
      expect(logbook.requests, isEmpty);
    });

    test('a check that throws is a 500, nothing written', () async {
      expect((await post('throw')).$1, 500);
      expect(logbook.requests, isEmpty);
    });

    test('the check sees a body it cannot write to', () async {
      await post(withToken);
      expect(() => projector.seenBodies.single[0] = 0, throwsUnsupportedError);
    });

    test('no 2xx without the write: a failed write is a 503', () async {
      logbook.answer = _Answer.failed;
      expect(await post(withToken), (503, ''));
    });
  });

  test('the in-flight cap counts a request until it is answered', () async {
    await start(maxInFlight: 1);
    logbook.hold = Completer();
    final first = post('first');
    await logbook.called.future;
    expect(await rawStatus(), 503);
    expect(logged.last, contains('busy'));
    logbook.hold!.complete();
    expect((await first).$1, 200);
    expect((await post('third')).$1, 200);
  });
  group("the translator's memory", () {
    /// The recorded delivery of the [n]th write.
    RelayedDelivery written(int n) {
      final (kind, body) = _FakeLogbook.parse(logbook.requests[n]);
      return RelayedDelivery.read(ObjectId.of(Uint8List(1)), kind, body)!;
    }

    test(
      'records the translation and what was learnt beside the evidence',
      () async {
        await start();
        expect((await post('hello')).$1, 200);
        final delivery = written(0);
        expect(delivery.translation.translations.items, [
          isA<NothingToAdmit>(),
        ]);
        expect(delivery.learnt, JsonObject.of({'word': 'hello'}));
        expect(utf8.decode(delivery.event.bytes), 'hello');
      },
    );

    test('folds the backlog before the port opens', () async {
      await start(
        before: (l) => l.backlog.addAll([_ownEntry('a'), _ownEntry('b')]),
      );
      await post('c');
      expect(translator.memories.single, ['a', 'b']);
    });

    test('binds nothing until caught up', () async {
      final hold = Completer<void>();
      final starting = start(before: (l) => l.holdCaughtUp = hold);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bound, isFalse);
      hold.complete();
      await starting;
      expect(bound, isTrue);
    });

    test("remembers its own writes as the logbook hands them back", () async {
      await start();
      await post('first');
      await post('second');
      expect(translator.memories, [
        <String>[],
        ['first'],
      ]);
    });

    test('a translator that throws is recorded as unreadable, having '
        'learnt nothing, and answered 200', () async {
      await start();
      expect((await post('crash')).$1, 200);
      final delivery = written(0);
      expect(delivery.translation.translations.items, [
        isA<vocabulary.Unreadable>(),
      ]);
      expect(delivery.learnt, JsonObject.of({'word': ''}));
      expect(utf8.decode(delivery.event.bytes), 'crash');
      expect(logged, contains('test relay: translator threw RangeError'));
    });

    test('a recorded throw does not stop the relay starting again', () async {
      await start(
        before: (l) => l.backlog.add(
          _ownEntry('crash', learnt: JsonObject.of({'word': ''})),
        ),
      );
      await post('after');
      expect(translator.memories.single, isEmpty);
    });

    test(
      'a learnt line it cannot read refuses to start, binding nothing',
      () async {
        await expectLater(
          start(
            before: (l) => l.backlog.add(
              _ownEntry('a', learnt: JsonObject.of({'other': 1})),
            ),
          ),
          throwsA(isA<RelayMemoryBroken>()),
        );
        expect(bound, isFalse);
      },
    );

    test('a logbook that goes away is followed again from the last entry '
        'remembered', () async {
      final first = _ownEntry('a');
      await start(before: (l) => l.backlog.add(first));
      logbook.live!.addError(const ReadUnreachable('gone'));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(logbook.subscribedFrom, [null, first.id]);
      await post('b');
      expect(translator.memories.single, ['a']);
    });

    test('a logbook that refuses the kind after caught up ends the run and '
        'closes the port', () async {
      await start();
      final port = server.port;
      logbook.live!.addError(const ReadRefused('not-granted test-event'));
      await expectLater(running, throwsA(isA<RelayMemoryBroken>()));
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, port),
        throwsA(isA<SocketException>()),
      );
    });
  });
}
