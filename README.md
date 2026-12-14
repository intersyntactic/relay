# is_relay

What every Intersyntactic relay shares. A relay is the public entry point for
one outside source. It takes a delivery, checks it with the source's check,
translates it with the source's translator, records the evidence and its
translation as one logbook entry, and only then answers. The logbook is its only way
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

await RelayServer(
  check: ExampleCheck(...),
  translator: ExampleTranslator(),
  logbook: LogbookSocket.parse(env['LOGBOOK_SOCKET'] ?? '')!,
  ownEntries: subscribeOnLogbook(
    LogbookSocket.parse(env['LOGBOOK_READ_SOCKET'] ?? '')!,
  ),
  path: RelayPath.parse('/example/events')!,
  budget: const Duration(milliseconds: 2500), // inside the source's deadline
  rate: WriteRateBound(perMinute: 600, burst: 60),
).run(
  InternetAddress.loopbackIPv4,
  8090,
  onListening: (server) => print('example relay on ${server.port}'),
);
```

`RelayServer`:

- **Catches up before it listens.** It subscribes to its own kind from the
  logbook's start and folds each entry's learnt line into the translator's
  memory with `remember`. Only at the subscription's caught-up does it bind
  the port and call `onListening`, so no request waits on a port nobody
  reads, and a bin can't print its listening line early.

- **Refuses at the door** (wrong path or method, a length over the cap, too
  many requests in flight, or the header check), dropping the connection
  without reading the body.
- **Reads the body** under the cap and the budget.
- **Checks it.** The check sees a view it can't write to, so for a raw
  source the bytes recorded are the bytes checked.
- **Takes room** from the source's write-rate bound.
- **Translates it** against the memory so far. A translator that throws
  (hostile bytes often reach a parser's `RangeError`) is recorded as
  `unreadable`, having learnt its `nothingLearnt`, and answered like any
  recorded delivery: a 5xx would have the source retry the same bytes, which
  would never be recorded.
- **Writes the delivery** as `<source>-event`: one entry holding the
  translations, what the translator learnt, and the evidence, via
  is_relayed_event_vocabulary's `encodeRelayedDelivery`, with the budget that
  remains as the write's timeout.
- **Answers 2xx** only on `Written` or `AlreadyRecorded`. Every other answer
  is a refusal, so the source can send the delivery again.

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

await RelayServer.projecting(check: ExampleProjectingCheck(...), ...).run(...);
```

The relay encodes the projection as JSON and records it where a raw source's
entry holds the body. A projection must keep the identity its translator
builds the `EventKey` from, or two deliveries are
decided as one. Make it versioned and deterministic too. checked_json
refuses a value JSON can't carry where the `JsonObject` is built, so the
check throws and is answered 500. A projection or response nested more than
64 deep is answered 500 too. Either way nothing is written.

A check turns any input into a `Refuse` or, at worst, an `Exception`
(answered 500). It never throws an `Error`: an `Error` is a bug, and
`run` doesn't catch it, so the process ends and the deployment restarts
it. A translator is the exception: see above.

### The translator's memory

The memory is a fold over the relay's own entries as the logbook hands them
back, live or after a restart, so it is the same either way. It is stepped
only from the subscription, never from a write's answer: many deliveries
are in flight at once, and a write answered "unknown" may or may not be in
the log. A delivery taken a few milliseconds after another may not see its
memory yet; no source promises an order.

`remember` reads only the learnt line, the relay's own JSON: the bytes a
stranger sent are parsed once, when they arrive, never again at a restart.

When the logbook goes away after caught-up, the relay follows again from the
last entry it remembered, with backoff. `run` throws `RelayMemoryBroken`,
before binding or after closing the port, when the memory can't be rebuilt:
a learnt line the translator can't read (a learnt shape changed within a
logbook lifetime, which a deploy must not do), or a logbook that refuses or
can't read the kind. The bin exits non-zero, so the deploy fails while the
previous build still runs.

It keeps no record of what it has seen. The docking station decides each
`EventKey` once, so a duplicate costs only a logbook entry.

## Deploy

The relay's user needs two sender-table lines: it writes `<source>-event`,
and `reads: <user> <source>-event`. Without the read grant the subscription
is refused, the relay never catches up, and it never opens its port.

Run it on loopback behind a TLS proxy. The proxy must log no `Authorization`
header and no request body, and must bound header reads and connections:
dart:io's `HttpServer` doesn't time out a sender that trickles its headers.

## Developing

```sh
dart pub get
dart analyze --fatal-infos
dart test
```
