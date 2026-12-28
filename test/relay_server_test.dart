import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        AddressInExternalSystem,
        ConversationKind,
        ReceivedText,
        UserSaid,
        SourceMessageId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show ActorId;
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show Kind;
import 'package:is_relay/is_relay.dart';
import 'package:test/test.dart';

/// A source whose header check wants `x-test-key: good` and whose body check
/// refuses a body of `refuse` and blocks for 400ms on `stall`.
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
      'stall' => _stall(),
      _ => Record(response: JsonObject.of({'ok': vouched})),
    };
  }

  static Record _stall() {
    sleep(const Duration(milliseconds: 400));
    return Record(response: JsonObject.of({'ok': 'stalled'}));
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

final _room = AddressInExternalSystem.parse('test:room')!;
final _person = ActorId.parse('test:person')!;

/// [text] said in the test platform's one room, keyed by [n].
MessageSaid _said(String text, [int n = 1]) => MessageSaid(
  addressInExternalSystem: _room,
  containingAddress: null,
  addressedTo: null,
  postEndpoint: null,
  key: EventKey.parse('message:$n')!,
  node: UserSaid(
    author: _person,
    source: SourceMessageId.parse('room|$n')!,
    text: ReceivedText.withBadCharactersReplaced(text),
  ),
  conversationKind: ConversationKind.groupChat,
  forTheAgent: WhetherForTheAgent.mentionsTheAgent,
  byAPerson: WhetherSaidByAPerson.saidByAPerson,
);

/// A translator that translates every body as one message saying it, and:
/// `nothing` as nothing to admit; `unreadable` as a message and an item it
/// can't read; `two` as two messages; `crash` by
/// throwing, as a parser would on hostile bytes; `elsewhere` as a message
/// here and one in another platform's room; `flood` as an event with
/// more values than checked_json holds, which can't be encoded; and `loop`
/// by never returning.
final class _TestTranslator implements TranslatesRelayedEvents {
  _TestTranslator([String source = 'test'])
    : source = RelayedEventSource.parse(source)!;

  @override
  final RelayedEventSource source;

  @override
  Translations translate(RelayedEvent event) => switch (utf8.decode(
    event.bytes,
  )) {
    'nothing' => Translations.one(const NothingToAdmit()),
    'unreadable' => Translations.of([
      Translated(_said('read')),
      const Unreadable(),
    ])!,
    'two' => Translations.of([
      Translated(_said('one', 1)),
      Translated(_said('two', 2)),
    ])!,
    'crash' => throw RangeError('crafted input'),
    'flood' => Translations.one(
      Translated(
        ActorsJoinedAddress.of(
          addressInExternalSystem: _room,
          containingAddress: null,
          addressedTo: null,
          postEndpoint: null,
          from: null,
          key: EventKey.parse('joined:1')!,
          joiners: List.filled(jsonValueCountLimit + 1, _person),
        )!,
      ),
    ),
    'loop' => _spin(),
    'elsewhere' => Translations.of([
      Translated(_said('here', 1)),
      Translated(
        MessageSaid(
          addressInExternalSystem: AddressInExternalSystem.parse('other:room')!,
          containingAddress: null,
          addressedTo: null,
          postEndpoint: null,
          key: EventKey.parse('message:2')!,
          node: _said('there', 2).node,
          conversationKind: ConversationKind.groupChat,
          forTheAgent: WhetherForTheAgent.mentionsTheAgent,
          byAPerson: WhetherSaidByAPerson.saidByAPerson,
        ),
      ),
    ])!,
    final text => Translations.one(Translated(_said(text))),
  };

  static Never _spin() {
    for (var i = 0; ; i++) {}
  }
}

/// A raw-delivery store in memory, which fails every copy while [failing]
/// and never finishes one while [hanging].
final class _KeptInMemory implements KeepsRawDeliveries {
  final kept = <String, Uint8List>{};
  var failing = false;
  var hanging = false;

  @override
  Future<void> keep(RelayedEvent event) async {
    if (hanging) return Completer<void>().future;
    if (failing) throw const FileSystemException('disk full');
    kept[event.bytesSha256.hex] = event.bytes;
  }

  /// The bytes kept, as text, in the order they came.
  List<String> get texts => [for (final b in kept.values) utf8.decode(b)];
}

/// A translator holding a port, which no isolate can be sent.
final class _PortHoldingTranslator implements TranslatesRelayedEvents {
  final _port = ReceivePort();

  @override
  RelayedEventSource get source => RelayedEventSource.parse('test')!;

  @override
  Translations translate(RelayedEvent event) {
    _port.sendPort.send(null);
    return Translations.one(const NothingToAdmit());
  }

  void close() => _port.close();
}

/// The translation [entry] holds, failing the test when it doesn't read.
RelayedTranslation _read(Kind kind, Uint8List entry) =>
    switch (RelayedTranslation.read(ObjectId.of(Uint8List(1)), kind, entry)) {
      EntryRead(:final value) => value,
      final other => throw StateError('entry did not read: $other'),
    };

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

  /// Answers for the next writes, one each, before [answer] again.
  final answers = <_Answer>[];

  /// Each request, in full, as it arrived.
  final requests = <Uint8List>[];

  /// Completes when the first request has arrived.
  final called = Completer<void>();

  /// While set, no answer is sent until it completes.
  Completer<void>? hold;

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
    final line = switch (answers.isEmpty ? answer : answers.removeAt(0)) {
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
  late _ProjectingCheck projector;
  late _FakeLogbook logbook;
  late List<String> logged;
  late _KeptInMemory raw;
  late Uri url;
  var started = false;

  Future<void> start({
    Duration budget = const Duration(seconds: 2),
    int burst = 100,
    int maxBodyBytes = 1024,
    int maxInFlight = 8,
    bool projecting = false,
    Map<FinalRefusalStatus, List<ResponseHeader>> refusalHeaders = const {},
  }) async {
    started = true;
    check = _TestCheck();
    projector = _ProjectingCheck();
    final translator = _TestTranslator();
    logbook = await _FakeLogbook.start();
    logged = [];
    raw = _KeptInMemory();
    final relayPath = RelayPath.parse('/in')!;
    final rate = WriteRateBound(perMinute: 1, burst: burst);
    final relay = projecting
        ? RelayServer.projecting(
            check: projector,
            translator: translator,
            rawDeliveries: raw,
            logbook: logbook.socket,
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
            rawDeliveries: raw,
            logbook: logbook.socket,
            path: relayPath,
            budget: budget,
            rate: rate,
            maxBodyBytes: maxBodyBytes,
            maxInFlight: maxInFlight,
            refusalHeaders: refusalHeaders,
            log: logged.add,
          );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = Uri.parse('http://127.0.0.1:${server.port}/in');
    unawaited(relay.serve(server));
  }

  tearDown(() async {
    if (!started) return;
    started = false;
    await server.close(force: true);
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
        final translation = _read(kind, entry);
        expect(translation.event, isA<MessageSaid>());
        // The entry names the delivery by the hash its bytes are kept under.
        expect(raw.kept.keys, [translation.relayedEventBytesSha256.hex]);
        expect(raw.texts, ['hello']);
        // sha256("hello"), as `printf hello | shasum -a 256` prints it.
        expect(
          translation.relayedEventBytesSha256.hex,
          '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
        );
      },
    );

    test('already recorded is also a 200', () async {
      logbook.answer = _Answer.duplicate;
      expect((await post('again')).$1, 200);
    });

    test('a retry whose entries are all already recorded is a 200', () async {
      expect((await post('two')).$1, 200);
      logbook.answer = _Answer.duplicate;
      expect((await post('two')).$1, 200);
      expect(logbook.requests, hasLength(4));
      // The same bytes again: an entry holds no clock.
      expect(logbook.requests[2], logbook.requests[0]);
      expect(logbook.requests[3], logbook.requests[1]);
    });

    test('a refused delivery keeps no copy: its retry will', () async {
      logbook.answer = _Answer.refusedKind;
      expect((await post('hello')).$1, 503);
      expect(raw.texts, isEmpty);
      logbook.answer = _Answer.ok;
      expect((await post('hello')).$1, 200);
      expect(raw.texts, ['hello']);
    });

    test('copies left hanging are capped at the in-flight cap, and past it '
        'skipped and logged', () async {
      await server.close(force: true);
      await logbook.stop();
      await start(budget: const Duration(milliseconds: 600), maxInFlight: 2);
      raw.hanging = true;
      for (final body in ['a', 'b', 'c']) {
        expect((await post(body)).$1, 200);
      }
      expect(logged, contains(endsWith(': 2 copies still running')));
    });

    test('a copy that hangs is logged loudly before the 200, inside the '
        'budget', () async {
      raw.hanging = true;
      final clock = Stopwatch()..start();
      expect((await post('hello')).$1, 200);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(
        logged,
        contains(startsWith('test relay: RAW DELIVERY NOT KEPT 2cf24dba')),
      );
    });

    test('a copy the raw store fails is logged loudly and the delivery is '
        'still recorded and answered 200', () async {
      raw.failing = true;
      expect((await post('hello')).$1, 200);
      expect(logbook.requests, hasLength(1));
      expect(
        logged,
        contains(startsWith('test relay: RAW DELIVERY NOT KEPT 2cf24dba')),
      );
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

    test('stays spent when a later entry is certainly not written: the '
        'first is in', () async {
      await start(burst: 1);
      logbook.answers.addAll([_Answer.ok, _Answer.refusedKind]);
      expect((await post('two')).$1, 503);
      expect((await post('two')).$1, 429);
    });

    test('is spent once per delivery, not once per entry', () async {
      await start(burst: 2);
      expect((await post('two')).$1, 200);
      expect((await post('nothing')).$1, 200);
      expect((await post('hello')).$1, 429);
    });

    test('stays spent when the write failed partway: it may be in', () async {
      await start(burst: 1);
      logbook.answer = _Answer.failed;
      expect((await post('one')).$1, 503);
      logbook.answer = _Answer.ok;
      expect((await post('two')).$1, 429);
    });

    test('stays spent when the write went unanswered', () async {
      await start(budget: const Duration(milliseconds: 600), burst: 1);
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
          translator: _TestTranslator(),
          rawDeliveries: _KeptInMemory(),
          logbook: LogbookSocket.parse('/x')!,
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
      await start(budget: const Duration(milliseconds: 600));
      logbook.answer = _Answer.silent;
      final clock = Stopwatch()..start();
      expect((await post('slow')).$1, 503);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a check that spends the budget is a 503 before translating, '
        'and gives the rate back', () async {
      await start(budget: const Duration(milliseconds: 600), burst: 1);
      expect(await rawStatus(body: 'stall'), 503);
      expect(logbook.requests, isEmpty);
      expect(logged, contains(contains('budget spent before translate')));
      expect((await post('one')).$1, 200);
    });

    test('a body trickled past the budget is refused inside it', () async {
      await start(budget: const Duration(milliseconds: 400));
      final clock = Stopwatch()..start();
      expect(await rawStatus(body: 'ab', declaredLength: 10), 408);
      // The read keeps back the answer's time, so the refusal lands before
      // the budget ends, not after it.
      // Lands near 150 ms; without the reserve, at 400 ms or later.
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 300)));
      expect(logbook.requests, isEmpty);
    });

    test('nothing a request starts holds its place past the budget', () async {
      await start(budget: const Duration(milliseconds: 600), maxInFlight: 1);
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
      final translation = _read(kind, entry);
      // The projection is what the translator read, so it is what is kept
      // and what the entry names.
      expect(raw.kept.keys, [translation.relayedEventBytesSha256.hex]);
      expect(jsonDecode(raw.texts.single), {'projection': 1, 'text': 'hi'});
    });

    test('a field the projection leaves out is not recorded', () async {
      await post(withToken);
      final request = logbook.requests.single;
      final (kind, entry) = _FakeLogbook.parse(request);
      _read(kind, entry);
      expect(raw.texts.single, isNot(contains('SECRET')));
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
  group('the translator', () {
    /// The recorded delivery of the [n]th write.
    RelayedTranslation written(int n) {
      final (kind, body) = _FakeLogbook.parse(logbook.requests[n]);
      return _read(kind, body);
    }

    test('each translated event is its own entry, in order, all naming '
        'the delivery', () async {
      await start();
      expect((await post('two')).$1, 200);
      expect(logbook.requests, hasLength(2));
      final (first, second) = (written(0), written(1));
      expect(
        [first.event.key.value, second.event.key.value],
        ['message:1', 'message:2'],
      );
      expect(first.relayedEventBytesSha256, second.relayedEventBytesSha256);
      expect(raw.kept.keys, [first.relayedEventBytesSha256.hex]);
    });

    /// Lines that say an authentic delivery was answered 200 but dropped.
    Iterable<String> loud() => logged.where(
      RegExp('UNREADABLE|TRANSLATOR THREW|NOT ENCODABLE|TRANSLATOR BUG')
          .hasMatch,
    );

    test(
      'nothing to admit writes nothing, is answered 200, and stays quiet',
      () async {
        await start();
        expect((await post('nothing')).$1, 200);
        expect(logbook.requests, isEmpty);
        expect(raw.texts, ['nothing']);
        expect(loud(), isEmpty);
      },
    );

    test('an unreadable item is logged loudly with the hash that names its '
        'raw copy', () async {
      // sha256("unreadable"), as `printf unreadable | shasum -a 256` prints.
      const sha =
          'da3c01050b1f352b33853bf17e408ba64e0b14423d4f7137a20906ed2e58e679';
      await start();
      expect((await post('unreadable')).$1, 200);
      expect(logbook.requests, hasLength(1));
      expect(raw.kept.keys, [sha]);
      expect(loud(), ['test relay: UNREADABLE 1 of 2 in $sha']);
    });

    test('a throw writes nothing and is answered 200', () async {
      await start();
      expect((await post('crash')).$1, 200);
      expect(logbook.requests, isEmpty);
      expect(raw.texts, ['crash']);
      expect(loud(), [
        'test relay: TRANSLATOR THREW RangeError in ${raw.kept.keys.single}',
      ]);
    });

    test('a translation naming another platform writes nothing of the '
        'delivery, is logged as a translator bug and answered 200', () async {
      await start();
      expect((await post('elsewhere')).$1, 200);
      expect(logbook.requests, isEmpty);
      expect(raw.texts, ['elsewhere']);
      expect(loud(), [
        'test relay: TRANSLATOR BUG: item 1 names another platform, so '
            'nothing of the delivery is written, in ${raw.kept.keys.single}',
      ]);
    });

    test('translations that cannot be encoded write nothing and are '
        'answered 200', () async {
      // Encoding a million values is slow on a loaded machine, and the
      // deadline is not what this tests.
      await start(budget: const Duration(seconds: 25));
      expect((await post('flood')).$1, 200);
      expect(logbook.requests, isEmpty);
      expect(loud(), [startsWith('test relay: NOT ENCODABLE ')]);
      expect(loud().single, endsWith(' in ${raw.kept.keys.single}'));
    });

    test('one that runs past its time is killed and refused 503 inside the '
        'budget, and the room stays spent', () async {
      await start(burst: 1);
      final clock = Stopwatch()..start();
      expect((await post('loop')).$1, 503);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(logbook.requests, isEmpty);
      // Refused, so kept on the retry that is answered, not now.
      expect(raw.texts, isEmpty);
      expect(logged, contains(startsWith('test relay: translator ran past')));
      expect((await post('hello')).$1, 429);
    });

    test('one that runs past its time holds up no other delivery', () async {
      await start();
      var loopAnswered = false;
      final looping = post('loop').whenComplete(() => loopAnswered = true);
      // Let the looping delivery reach its translator first.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await post('hello')).$1, 200);
      expect(loopAnswered, isFalse);
      expect((await looping).$1, 503);
    });

    test('serve starts when what the relay holds besides the translator '
        'cannot be sent to an isolate', () async {
      final logbook = await _FakeLogbook.start();
      addTearDown(logbook.stop);
      final held = ReceivePort();
      addTearDown(held.close);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final relay = RelayServer(
        check: _TestCheck(),
        translator: _TestTranslator(),
        rawDeliveries: _KeptInMemory(),
        logbook: logbook.socket,
        path: RelayPath.parse('/in')!,
        budget: const Duration(seconds: 2),
        rate: WriteRateBound(perMinute: 1, burst: 1),
        log: (line) => held.sendPort.send(line),
      );
      final serving = relay.serve(server);
      var failed = false;
      unawaited(serving.catchError((Object _) => failed = true));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${server.port}/in'),
      );
      req.headers.set('X-Test-Key', 'good');
      req.write('hello');
      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain<void>();
      expect(failed, isFalse);
      expect(res.statusCode, 200);
    });

    test(
      'one that cannot be sent to an isolate stops serve at start',
      () async {
        final logbook = await _FakeLogbook.start();
        addTearDown(logbook.stop);
        final translator = _PortHoldingTranslator();
        addTearDown(translator.close);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final relay = RelayServer(
          check: _TestCheck(),
          translator: translator,
          rawDeliveries: _KeptInMemory(),
          logbook: logbook.socket,
          path: RelayPath.parse('/in')!,
          budget: const Duration(seconds: 1),
          rate: WriteRateBound(perMinute: 1, burst: 1),
        );
        await expectLater(relay.serve(server), throwsArgumentError);
      },
    );

    test('one that cannot be sent, driven without serve, is a 503 that '
        'gives the rate back', () async {
      final logbook = await _FakeLogbook.start();
      addTearDown(logbook.stop);
      final translator = _PortHoldingTranslator();
      addTearDown(translator.close);
      final logged = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final relay = RelayServer(
        check: _TestCheck(),
        translator: translator,
        rawDeliveries: _KeptInMemory(),
        logbook: logbook.socket,
        path: RelayPath.parse('/in')!,
        budget: const Duration(seconds: 2),
        rate: WriteRateBound(perMinute: 1, burst: 1),
        log: logged.add,
      );
      server.listen((req) => unawaited(relay.handle(req)));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<int> post() async {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.port}/in'),
        );
        req.headers.set('X-Test-Key', 'good');
        req.write('hello');
        final res = await req.close().timeout(const Duration(seconds: 3));
        await res.drain<void>();
        return res.statusCode;
      }

      expect(await post(), 503);
      // 503 again, not 429: the room was given back.
      expect(await post(), 503);
      expect(logbook.requests, isEmpty);
      expect(
        logged,
        contains(startsWith('test relay: translator not started')),
      );
    });

    test('one for another source is refused at construction', () async {
      final logbook = await _FakeLogbook.start();
      addTearDown(logbook.stop);
      RelayServer<String> build() => RelayServer(
        check: _TestCheck(),
        translator: _TestTranslator('other'),
        rawDeliveries: _KeptInMemory(),
        logbook: logbook.socket,
        path: RelayPath.parse('/in')!,
        budget: const Duration(seconds: 1),
        rate: WriteRateBound(perMinute: 1, burst: 1),
      );
      expect(build, throwsArgumentError);
    });

    test('a budget that leaves no time to translate is refused at '
        'construction', () async {
      final logbook = await _FakeLogbook.start();
      addTearDown(logbook.stop);
      RelayServer<String> build(Duration budget) => RelayServer(
        check: _TestCheck(),
        translator: _TestTranslator(),
        rawDeliveries: _KeptInMemory(),
        logbook: logbook.socket,
        path: RelayPath.parse('/in')!,
        budget: budget,
        rate: WriteRateBound(perMinute: 1, burst: 1),
      );
      expect(
        () => build(RelayServer.leastBudget - const Duration(milliseconds: 1)),
        throwsArgumentError,
      );
      expect(build(RelayServer.leastBudget).budget, RelayServer.leastBudget);
    });
  });
}
