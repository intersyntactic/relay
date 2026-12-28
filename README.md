# is_relay

What every Intersyntactic relay shares. A relay is the public entry point for
one outside source. It takes a delivery, checks it with the source's check,
translates it with the source's translator, records each translated event
as a logbook entry of its own, keeps the delivery's bytes for 30 days
outside the logbook, and only then answers. The logbook is its only way
out: downstream reads the logbook.

is_relay names no source. Each relay package's README says how its source
meets the list in [DESIGN.md](DESIGN.md#what-a-source-must-supply).

[DESIGN.md](DESIGN.md) says why it is shaped this way. [TEMPER.md](TEMPER.md)
records the three design reviews it went through.

## A relay

A source supplies its check and its translator (is_relayed_event_vocabulary's
`TranslatesRelayedEvents`), and is_relay does the rest:

```dart
final class ExampleCheck implements ChecksDeliveries<ExampleSignature> {
  @override
  RelayedEventSource get source => RelayedEventSource.parse('example')!;

  @override
  HeaderCheck<ExampleSignature> checkHeaders(DeliveryHeaders h, DateTime now) =>
      ...; // HeadersVouch(signature) or HeadersRefused(status, reason)

  @override
  BodyVerdict checkBody(ExampleSignature signature, Uint8List body) =>
      ...; // Record(response: ...) or Refuse(status, reason)
}

final env = Platform.environment;
// RAW_DELIVERIES_ROOT: a folder of its own, outside the logbook's folder and
// its backups, owned by the relay's user, mode 0700. Anything else in it, a
// link, or looser modes, and the relay refuses to start.
final rawDeliveries =
    switch (RawDeliveriesInDayFolders.openFromEnvironment(env)) {
      Opened(:final store) => store,
      RootRefused(:final reason) => () {
        stderr.writeln('example relay: ${reason.why}');
        exit(78); // EX_CONFIG
      }(),
    };
final relay = RelayServer(
  check: ExampleCheck(...),
  translator: ExampleTranslator(), // for the same source as the check
  rawDeliveries: rawDeliveries,
  logbook: LogbookSocket.parse(env['LOGBOOK_SOCKET'] ?? '')!,
  path: RelayPath.parse('/example/events')!,
  budget: const Duration(milliseconds: 2500), // inside the source's deadline
  rate: WriteRateBound(perMinute: 600, burst: 60),
);
final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8090);
print('example relay on ${server.port}');
await relay.serve(server);
```

`RelayServer`:

- **Refuses at the door** (wrong path or method, a length over the cap, too
  many requests in flight, or the header check), dropping the connection
  without reading the body.
- **Reads the body** under the cap and the budget.
- **Checks it.** The check sees a view it can't write to, so for a raw
  source the bytes recorded are the bytes checked.
- **Takes room** from the source's write-rate bound.
- **Translates it.** The translator keeps nothing between deliveries. One
  that throws (hostile bytes often reach a parser's `RangeError`) writes
  nothing and is answered 200, as a delivery with nothing to admit is: a
  5xx would have the source retry the same bytes, which would throw again.
  It runs in an isolate of its own, killed if it passes half of the time
  left, and that is a 503, since a loaded host may finish it on the retry.
  So the translator must be sendable to an isolate: `serve` refuses to
  start with one that holds a port or socket. The budget must be at least
  `RelayServer.leastBudget` (350ms), so the translator always gets 50ms.
- **Writes each translated event** as a `<source>-event` entry of its own,
  in the delivery's order, via is_relayed_event_vocabulary's
  `encodeRelayedTranslations`. Each names the delivery by the sha256 of the
  bytes the translator read, and holds no clock, so a delivery sent again
  writes the same entries and gets `AlreadyRecorded`.
- **Keeps the bytes** its translator read in the raw-delivery store, named
  by their sha256, for 30 days, only when it is about to answer 2xx: a
  refused delivery is kept on its retry. A copy that fails is logged as
  `RAW DELIVERY NOT KEPT` and never refuses the delivery.
- **Answers 2xx** only once every entry is `Written` or `AlreadyRecorded`.
  Every other answer is a refusal, so the source can send the delivery
  again.

### A source that mustn't be recorded raw

When a source's deliveries can carry credentials in fields no list could
name, or are mostly fields nothing reads, its check implements
`ChecksAndProjectsDeliveries` and returns `RecordProjection` with only the
fields its translator reads. Run it with `RelayServer.projecting`. Its
verdict has no `Record`, so it can't record the raw body on any path:

```dart
@override
ProjectedVerdict checkBody(ExampleToken token, Uint8List body) =>
    ...; // RecordProjection(activity.projection(), response: ...) or Refuse(...)

await RelayServer.projecting(check: ExampleProjectingCheck(...), ...).serve(server);
```

**A source whose deliveries include card presses must project.** An approval
card carries a secret, and a press sends it back, so the raw body would sit
in the raw-delivery store for 30 days, while the card may still be open.
Compute the secret's sha256 in the check and project that in its place.

The relay encodes the projection as JSON. Those bytes are what the
translator reads and the raw-delivery store keeps, in place of the body. A
projection must keep the identity its translator
builds the `EventKey` from, or two deliveries are
decided as one. Make it versioned and deterministic too. checked_json
refuses a value JSON can't carry where the `JsonObject` is built, so the
check throws and is answered 500. A projection or response nested more than
64 deep is answered 500 too. Either way nothing is written.

A check turns any input into a `Refuse` or, at worst, an `Exception`
(answered 500). It never throws an `Error`: an `Error` is a bug, and
`serve` doesn't catch it, so the process ends and the deployment restarts
it. A translator is the exception: see above.

It keeps no record of what it has seen. A delivery sent again writes the
same entries, which the logbook answers `AlreadyRecorded`, so a duplicate
adds nothing.

## Deploy

The relay's user needs one sender-table line: it writes `<source>-event`.
It reads nothing from the logbook.

Run it on loopback behind a TLS proxy. The proxy must log no `Authorization`
header and no request body, and must bound header reads and connections:
dart:io's `HttpServer` doesn't time out a sender that trickles its headers.

## Developing

```sh
dart pub get
dart analyze --fatal-infos
dart test
```
