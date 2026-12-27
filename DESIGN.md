# is_relay: design

A relay is the public entry point for one outside source. It takes a
delivery, checks that the source sent it, translates it, records each
translated event in the logbook as an entry of its own that names the
delivery by the sha256 of its bytes, keeps those bytes for 30 days outside
the logbook, and only then answers. The logbook is its only way out: nothing is handed to
anything in-process, and downstream reads the logbook.

is_relay holds what every relay shares. A relay package keeps only its
source's check, its source's parse and its translator. is_relay depends on no relay
package, and this document describes none of them. It states what is_relay
does and what a source must supply. Each source says how it meets
"What a source must supply", below, in its own README.

After three strikes (TEMPER.md). Round 3's findings are folded in.

## Why the translator runs in the relay

A translator reads bytes a stranger wrote. In the relay, a translator that
throws, loops or eats memory on crafted input stops that one source's
relay, which already faces that input and holds that source's one secret;
in the docking station it would stop every source. The docking station's
side is
https://github.com/intersyntactic/docking_station/blob/main/doc/translators-in-relays-station.md.

**A throw is answered, not refused.** It is caught, `Error` included, and
the delivery writes no entry and is answered 200, as one with nothing to
admit is. A 5xx would have the source retry the same bytes, which would
throw the same way for ever. So does a translation the vocabulary refuses
to encode, and one naming another platform than the source's, which is
logged as a `TRANSLATOR BUG`. The delivery's bytes stay in the raw-delivery store, and the
relay's log says why.

**So is a loop.** Each delivery is translated and encoded in an isolate of
its own, given half of the budget that remains after the answer's reserve,
so the writes keep the other half. Past that, the isolate is killed and the
relay answers 503, keeping the write-rate room spent. Unlike a throw, a
timeout need not repeat: a translator that ran out of time on a loaded host
may finish on the retry, and a 200 would leave a real message only in the
raw-delivery store. A delivery that runs out every time is bounded by the
platform's retry limit and the write-rate bound. Without the limit, a
translator that looped would stop the relay. With less than 50ms left for the
translator, which a slow body can leave, the relay answers 503 instead,
so the retry gets a whole budget; a budget too short to ever leave 50ms
(`RelayServer.leastBudget`, 350ms) is refused at construction. Running in its own isolate also means a slow translation holds up no
other request. A translator must be sendable to an isolate (no ports,
sockets or native resources); `serve` checks this before the first
request.

**A memory blow-up is a known limit:** the relay dies, the source retries
after the restart, and it dies again. The translator's isolate shares the
relay's heap, and Dart has no per-isolate heap cap.

**The translator keeps nothing between deliveries.** It reads one
delivery's bytes and says what the platform shows in them, never a
conclusion that needs an earlier delivery. Anything that needs context,
such as whether a reaction lands on one of the agent's own messages, is
decided downstream, by the docking station, which reads every entry in the
logbook's order. A relay that remembered would have to rebuild its memory
from its own entries before serving, would lag its own writes by a round
trip to the logbook, and would serve on stale memory whenever that read
went away; a stateless relay has none of these. The constructor refuses a
translator for a different source than the check's.

## What the relay owns, and what it doesn't

The relay owns **authenticity**: this delivery came from the source. It
does not own **idempotence**, meaning a delivery is not acted on twice. The
docking station already does: each module's translator gives every event an
`EventKey`, "what 'not decided twice' compares … the same for two events
that record one thing, as a redelivery does" (is_relayed_event_vocabulary).
A relay restarts and answers 5xx, so it could never own idempotence anyway.
An in-memory seen set makes things worse: a duplicate answered 2xx from
"seen" while the original's write is still pending can end the source's
retries for an event that then fails to record.

So is_relay has **no seen set, no replay key and no wake filter.** Every
authentic delivery is written and answered on its own write. Deciding what
is worth acting on belongs to the translator, which returns `NothingToAdmit`
for what it ignores. A duplicate costs one logbook entry, or none when its
bytes match an earlier entry exactly (see "Storage").

## What a relay does, in order

Each request runs inside **one monotonic budget**, which the source sets
shorter than its own deadline for an answer. The budget bounds the whole
request, and nothing a request starts outlives it:

- **Nothing is fetched on a request.** Anything a check needs from the
  network, such as a key set, is refreshed in the background and read from
  memory. A check with nothing to check against yet refuses at the door.
- **The body read is cancelled** at the budget: the socket is destroyed.
- **The check is synchronous, CPU-bound work** on a body no larger than the
  cap, such as an HMAC or a signature verify and a parse. Its time is bounded
  by the cap, not by a timer.
- **The write's timeout is the budget remaining**, passed to
  is_logbook_client, so the client destroys the socket when the budget
  ends. A write the logbook commits just before that may still land after
  the 5xx. A retry, if any, then leaves a second entry with the same
  `EventKey`, which the docking station decides once.

So a request's in-flight permit is released when its budget ends at the
latest, and the in-flight cap bounds all unfinished work.

1. **Refuse at the door**, with a non-2xx, without reading the body: wrong
   path or method, a declared length over the cap, the in-flight cap full,
   or a header check that fails. Answer and drop the connection
   (`_refuseUnread` in `relay_server.dart`; dart:io's `response.close()`
   would wait for the whole body). A body refused partway (too large, too
   slow, broken) is dropped the same way. Its subscription is paused, not
   cancelled, because cancelling separates dart:io's request from its
   response and the socket can no longer be taken. The paused subscription
   still holds what was read, but nothing keeps it once the socket is
   destroyed, so that buffer is freed with it. This was measured on all
   three paths: 50 refused bodies of nearly the 1 MiB cap each left the heap
   flat after a GC, while a copy of the relay that kept each buffer grew by
   50 MiB a batch. So refused bodies hold at most
   `maxInFlight × maxBodyBytes` (64 MiB at the defaults), and only while
   they are in flight.
2. **Read the body** under the cap and the budget into a buffer the relay
   owns. The check gets an unmodifiable view of it (`asUnmodifiableView()`),
   so the bytes written are the bytes checked.
3. **Check** it with the source's check (below). Then take room from the
   source's **write-rate bound**, or answer 429. This comes after the check
   so that only authentic deliveries spend the bound. At the door, an
   unauthenticated sender could use it up and shut out the source.
4. **Translate** it, and **write** one entry per translated event, in the
   delivery's order, through is_logbook_client's `LogbookWriter.write`, as
   `<source>-event` via `encodeRelayedTranslations`.
5. **Keep** the bytes the translator read in the raw-delivery store, only
   when the answer will be 2xx: a refused delivery is kept on its retry.
6. **Answer.** `Written` or `AlreadyRecorded` for every entry → 2xx, with
   the check's response body if it gave one; a delivery with no translated
   event has nothing to write and is answered 2xx too. Any write failing,
   the translator running out of time, or the budget running out → 5xx.
   `Refuse` → its status, never 2xx. Those are the only answers: **no 2xx
   before every entry is written.**

is_relay owns every step and the order. The source supplies the check, the
translator and the settings in "What a source must supply".

## The delivery check

```dart
abstract interface class ChecksDeliveryHeaders<V extends Object> {
  /// What the headers alone decide, before the body is read.
  HeaderCheck<V> checkHeaders(DeliveryHeaders headers, DateTime now);
}

/// Records each delivery exactly as it arrived.
abstract interface class ChecksDeliveries<V> implements ChecksDeliveryHeaders<V> {
  BodyVerdict checkBody(V vouched, Uint8List body);
}

/// Records a projection of each delivery in place of what arrived.
abstract interface class ChecksAndProjectsDeliveries<V> implements ChecksDeliveryHeaders<V> {
  ProjectedVerdict checkBody(V vouched, Uint8List body);
}

sealed class BodyVerdict {}
sealed class ProjectedVerdict {}
final class Record implements BodyVerdict { final JsonObject? response; }
final class RecordProjection implements ProjectedVerdict { final JsonObject projection; final JsonObject? response; }
final class Refuse implements BodyVerdict, ProjectedVerdict { final RefusalStatus status; final String reason; }
```

`RelayServer(check: …)` takes the first kind and `RelayServer.projecting(check: …)`
the second. After the check everything is the same: the rate bound, the
write, a 2xx only after `Written` or `AlreadyRecorded`, a refusal that
records nothing.

Every authentic delivery is recorded, including ones that exist only for
the source's own handshake: each is written, and its translator returns
`NothingToAdmit`. A response body goes out only with a `Written` or
`AlreadyRecorded`.

**A source that records raw** (`ChecksDeliveries`) returns a verdict, never
bytes. On `Record`, the relay writes **the buffer it read**, which the check
saw only through a view it couldn't write to. The relay is the only thing
that holds a writer and the buffer, so no source package can substitute or
alter what the source sent. That isn't a proof the check did its
cryptography right. That's what review is for.

**A source that projects** (`ChecksAndProjectsDeliveries`) chooses what is
recorded. Its `RecordProjection` carries the fields its translator reads,
built fresh, and the relay records them encoded as JSON in place of the
body. Its verdict has no `Record`, so a projecting source can't fall back
to recording the raw body on any path. The cost: the entry's bytes are what
the source's code kept from an authentic delivery, not what arrived, so the
entry no longer carries whatever proof the raw bytes did. The type stops a
projecting source falling back to the raw body; it doesn't stop one copying
a credential into its projection on purpose. Which fields it names is that
source's code and review.

**Which kind to use.** Project when a delivery can carry a credential or
personal data in a field no list could name. A denylist of such fields is
the wrong tool: there is always a field it didn't list. Project also when
most of a delivery is fields no translator reads, and keeping them would
only grow the logbook and its backups. Record raw when the raw bytes are
worth keeping as they arrived and hold nothing that must not be stored.

The entries are the same for both kinds: a translated event and the sha256
of the bytes the translator read. Those bytes, the raw body or the
projection, are what the raw-delivery store keeps, so a projecting relay's
store never holds what its projection drops. A projection must:

- **keep what tells two deliveries apart**: the identity the translator
  builds its `EventKey` from. Two different deliveries that projected to the
  same identity would be decided as one, silently, because the relay has
  already answered 2xx;
- **carry a version**, so a translator knows which shape it is reading;
- **be deterministic**, so the same delivery records the same bytes.

A projection or response can't hold a value JSON can't carry: checked_json
refuses a `DateTime`, `NaN` or non-string key where the `JsonObject` is
built, with a `JsonFieldException`, so that mistake surfaces inside the
check and is answered 500 as any check that throws. It also copies the
object all the way down, so nothing in it is shared and it is exactly as
large as what the check built. What checked_json doesn't bound is depth,
and `jsonEncode` recurses, so the relay refuses with 500, before anything
is written, one nested more than 64 deep. That limit catches a check's
honest mistake (runaway nesting). It doesn't defend the relay against a
check written to exhaust it: a check is trusted code from the source's own
package, as it already is when it returns `Record`, and a check that
misbehaves on purpose is a bug in that package, like one that throws an
`Error`. Input from a sender can't build such a value: `jsonDecode` makes
finite trees no larger than the body.

## What a check vouches for

A check vouches for exactly what the source's signature covers, and no
more. Sources differ in three ways, and each source's README says which
applies:

- **Whether it covers the body.** A signature over the body makes the body
  the source's word. A token that names only the sender doesn't bind the
  body: anyone holding the token can send any body under it. With such a
  source, every field is the token holder's, including fields that look like
  an identity.
- **Whether it covers a time.** A signature with no time in it can be
  replayed whenever it is captured. One with a time and a freshness window
  can't be replayed after the window.
- **What it leaves uncovered.** Headers outside the signature are the
  sender's choice, not the source's.

Coverage is a fixed fact of each source, so the entry's kind
(`<source>-event`) already says it. The relay doesn't carry a separate
enum. What matters is how the docking station reads it, and that goes in
the source's translator.

Two rules follow, and is_relay keeps them:

- **Nothing outside the check reads uncovered data.** The relay has no wake
  filter, so the only code that reads a delivery before it is recorded is
  the check. A check may read uncovered data only to decide authenticity,
  for example to match the token's claims against the delivery. **What is
  recorded, and what a translator classifies by, must come from covered
  data alone.** Classifying by an uncovered header would let a replayer
  relabel a signed body, so that whichever label arrived first chose its
  meaning. A body that isn't unambiguously one shape the translator knows
  is `NothingToAdmit`, and `NothingToAdmit` carries no `EventKey`, so a
  delivery that admitted nothing consumes nothing.
- **A source that covers only the sender names its accepted risk.** If
  downstream reads any recorded field as who did something, that source's
  module says so in its README, with who accepted the risk and why. It is
  that module's risk, not the relay's.

## What a source must supply

is_relay checks none of these itself. Each relay's README answers each one
for its source.

1. **The check**, as `ChecksDeliveries` or `ChecksAndProjectsDeliveries`,
   chosen by the rule in "Which kind to use". If it projects, the
   projection keeps the identity the `EventKey` is built from, carries a
   version, and is deterministic.
2. **The budget**: the source's own deadline for an answer, minus a margin
   for the write and the answer to leave.
3. **The body cap and the write-rate bound**, sized to the source's honest
   traffic, since the proxy bounds neither (see "Named tradeoffs").
4. **What happens to a delivery that gets a non-2xx.** Say which answers
   the source retries (some retry a 5xx only, some retry any non-2xx,
   refusals included), how often and for how long, and whether repeated
   failures have a cost at the source, such as disabling delivery. If it
   doesn't retry, the source's module runs a
   **sweep** that asks the source to deliver again. The sweep holds whatever
   credential that takes, so it runs in its own process, never in the relay.
   Its redeliveries arrive through the same front door and the same check.
5. **What the signature covers** (body, time, sender) and what that leaves:
   for a signature with no time, how a captured body is handled; for a
   sender-only token, the accepted risk above.
6. **That nothing outside the signature decides what is recorded.** Name
   the headers the check reads and say that each one decides only
   authenticity.
7. **That redelivery is harmless**: the `EventKey` comes from the source's
   own id for what happened, so a resend, a sweep's redelivery or a replay
   of a delivered body is decided once, even if its bytes differ.
8. **Configuration that fails closed**: with a secret missing or empty, the
   relay either refuses to start (exit 78, `EX_CONFIG`) or starts and
   refuses everything. It never accepts a delivery it can't check. Say
   which, for each setting. Something a check fetches at run time, such as
   a key set, is the second kind: until it arrives, the relay refuses at
   the door.
9. **The translator**, as `TranslatesRelayedEvents`, for the same source
   as the check (the relay refuses another at construction). It keeps
   nothing between deliveries and reports only what the platform shows in
   this one. Received text goes through `ReceivedText`, so a lone
   surrogate or noncharacter becomes U+FFFD rather than refusing the
   message. Say what it does with bytes it can't read: return
   `Unreadable`, or throw. Either writes nothing and is answered 2xx.
10. **A folder for the raw-delivery store**, outside the logbook's folder
    and its backups, owned by the relay's OS user with mode 0700.

## Storage

**In the logbook**, one is_relayed_event_vocabulary entry per translated
event: `{"event", "relayedEventBytesSha256", "translationFormat"}`. It holds
no clock and no bytes a stranger sent beyond what the translator made of
them. The relay writes `previous` as `-`, so each entry starts its own chain
and its id is a function of the event and the hash alone.

So a delivery written again writes the same entries, and the logbook
answers each `AlreadyRecorded`. A delivery cut off after some of its
entries is whole after its retry: the entries already in come back
`AlreadyRecorded`, and the rest are written. This holds because every
translator is a function of the bytes and its fixed configuration;
relayed_event's `compareEventIdentities` is how a translator's tests show
it. The docking station deciding each `EventKey` once stays the guard if a
translator ever isn't.

**Outside the logbook**, the bytes the translator read, in
`RawDeliveriesInDayFolders`: `<root>/<UTC day>/<sha256>`, for checking a
translation by translating its bytes again. Every relay reads the root
from `RAW_DELIVERIES_ROOT`. A day folder is deleted 30 days after its day
ends, by a sweep at start and every hour after, whatever the traffic, off
any request's path; the sweep deletes nothing else, and a folder it can't
delete is logged as `RAW DELIVERIES NOT DELETED`. Opening refuses a root that is a link or a file, is open to
the group or others, can't be listed by the relay's user, or holds anything
but day folders: a root set by mistake to a folder in use fails at start
rather than being swept. A copy that fails or hangs is logged as `RAW
DELIVERY NOT KEPT` with the hash and never refuses the delivery: the copy is
for checking later, and losing one must not lose the message. It is made
only on the 2xx path, the one the source won't resend, and awaited before
the answer within what the budget leaves (at least 50ms), so the log line
belongs to the delivery that was answered, and only deliveries that spent
write-rate room are kept. A timed-out copy can't be cancelled, so at most
the in-flight cap's worth are left running; past that, copies are skipped
and logged.

**A known limit: a delivery of very many events.** Its entries are written
one after another, so its order in the logbook is the delivery's, inside
the half of the budget the translator leaves. One that can't all be
written in time is a 503, and its retry finds the first entries
`AlreadyRecorded`, which the logbook answers before its disk sync, so each
retry gets further. Measured against is_logbook 0.17.4 run locally (macOS,
APFS, one connection per write as the relay makes them, ~500-byte
entries, 1,000 of each): a new entry takes 16.9ms on average (p50 16.3ms,
p99 28.6ms) and an `AlreadyRecorded` 0.25ms (p99 0.47ms). With a 2.5s
budget the writes get about 1.1s, so about 65 new entries land per try, and
re-confirming those already in costs a quarter of a millisecond each. A
delivery of 1,000 events therefore lands over about 16 tries: it converges,
within a platform that retries for long enough (WhatsApp's is said to be
up to 7 days), but slowly. Linux on the relay's host is unmeasured.

**Every 200 that drops part or all of an authentic delivery is logged
loudly**, with the sha256 that names its copy in the raw-delivery store, so
it can be found and translated again within 30 days: `UNREADABLE <n> of
<m> in <sha256>`, `TRANSLATOR THREW <type> in <sha256>`, `NOT ENCODABLE
<type> in <sha256>` and `TRANSLATOR BUG: … in <sha256>`. A delivery with
nothing to admit stays quiet. The store is
deletable by design: it holds what strangers sent, which the logbook could
never delete.

## Named tradeoffs

**Where a capture happens.** TLS from each source ends at the box's TLS
proxy, and the hop from the proxy to the relay on loopback is cleartext. So
the place a token or a body can be captured is **the box**: the proxy, its
logs, and the loopback hop. Breaking TLS on the internet is not the only
way. The deploy therefore requires that the proxy keeps no `Authorization`
header and no request body in any log. Only root and the relay's user can
read that hop. For a source whose signature covers no time, this is the
whole defence against replay.

The proxy also bounds what the relay can't. dart:io's `HttpServer` has no
timeout on reading request headers. A sender that trickles headers never
reaches the relay's handler, so the in-flight cap can't count it, and enough
such senders would exhaust the box's sockets. The proxy's header-read
timeout and connection limits are the bound.

**What the proxy actually does** (Caddy v2.11.7, audited on 2026-11-24
against `enspyrco/infra` `caddy/Caddyfile` and 14 days of logs).
The relay vhosts are bare `reverse_proxy` blocks, and no access log is
configured. Caddy logs a request's headers only when a handler errors, and it
redacts `Authorization` by default (`log_credentials` is unset). Other
headers, signature headers among them, do appear in clear, but no body ever
does, so a captured signature can't be replayed without its body. No body is
logged, mirrored or buffered. Since
https://github.com/enspyrco/infra/pull/439 these bounds are config: the
Caddyfile's global `servers` block sets `read_header 10s` and `idle 2m`, the
image is pinned by digest (`caddy:2.11.7-alpine`), and the docker logs
rotate. `max_header_size` is still Caddy's default of 16 KiB.

**The proxy does not bound bodies.** `read_body` is server-wide, and other
sites on the box take large uploads, so it stays unset. A relay's own
`budget` and `maxBodyBytes` are the only bound on a body, and a relay must
set them.

**Floods write permanent entries; exact replays don't** (owner: is_relay).
An exact replay writes the entries already there, `AlreadyRecorded`, so it
adds nothing. A captured sender-only token can still write distinct ones,
and the logbook only grows. A coarse per-source write-rate bound, checked
after the check, caps both. It counts each accepted delivery, not each
write, so deliveries that translate to nothing spend it too: each still
costs a translator run and a copy in the raw-delivery store, whose size is
then bounded by the rate, the body cap and 30 days. Its cost is
the cost of any flood bound: while one source is flooded, its honest
deliveries are refused too, and they are left to that source's retries or
sweep. Don't "fix" that by raising the bound until it means nothing.

## The HTTP front

`RelayServer`: listens on loopback (default 127.0.0.1, port from config)
behind the TLS proxy, one path, POST only. It takes a `ChecksDeliveries` (or,
through `RelayServer.projecting`, a `ChecksAndProjectsDeliveries`), the
logbook's write socket (a `LogbookSocket`), the raw-delivery store (a
`KeepsRawDeliveries`), a clock, the budget, the body cap,
the cap on requests in flight (each held until its budget ends), the
per-source write-rate bound, and a log. It logs one line per request: the
status and the reason, never the content.

A source can also pass headers to add to refusals, keyed by
`FinalRefusalStatus`: only statuses whose `worthAnotherTry` is false, so a
header telling a sender not to retry can never reach a 408, 429 or 5xx,
where the retry is what recovers the delivery. The source chooses which
final statuses, because whether a retry helps depends on the sender: Slack
retries only authentic deliveries, so its 401 means our secret or clock is
wrong, and the retries after the fix are what bring the events back. Slack
therefore sends `x-slack-no-retry: 1` on 403 and 413 only. A header's name
is a lowercase token the relay doesn't write itself, and its value can't
break its line (`ResponseHeader.parse`). Headers are never added to a 2xx.

The relay writes through its own `LogbookWriter`, not an injected function.
That writer's timeout is the budget remaining, and it destroys its socket
when the timeout runs out, so no write outlives its request. An injected
writer can't promise that. Tests run a fake logbook on a Unix socket that
speaks the real wire protocol.

No `/ws`, no `onEvent`. Those existed for when Intersyntactic ran on Nick's
laptop.

## Deploy

One shape for every relay: a `bin/` entry that builds the source's check from
the environment, a Dockerfile, and a workflow publishing a pinned image to
GHCR for the box to pull. Each relay keeps its own; is_relay ships no
template. Missing configuration fails closed (point 8 above).

## Not in is_relay

- Parsing a source's deliveries into events, and choosing each event's
  `EventKey`. Both belong to the source's module, and its translator reads
  the logbook's bytes.
- Anything a particular source does: its signature scheme, its deadline,
  its retries or sweep, its projection. Those live in the source's package
  and its README.
- The sender table that lets each relay's user write its `<source>-event`
  kind. That belongs to the logbook.

## Versions

A release is a patch or a minor by what a dependent has to change, not by
what changed inside is_relay.

- **Patch**: nothing a dependent compiles against changed. A dependency
  moving to a breaking version is a patch when none of that dependency's
  types appear in is_relay's library: a program on `^0.N.0` takes it with
  `dart pub upgrade` and releases nothing itself. Today that holds for
  is_logbook_client, which is_relay only writes through.
- **Minor**: anything a dependent compiles against changed. That includes a
  dependency whose types are in is_relay's API, moving to a breaking
  version: checked_json (a check builds a `JsonObject`) and
  is_relayed_event_vocabulary (`ChecksDeliveries.source` is a
  `RelayedEventSource`). It also includes adding a `RefusalStatus` case,
  because a source that switches over every case (github_relay's sweep)
  stops compiling. Tell github-relay's session before a release that adds
  one.

Releasing a minor where a patch would do forces every dependent to release
too: 0.14.0 (is_logbook_client ^0.6.0) should have been 0.13.1, and
github_relay, slack_relay and teams_module each re-released for it.

To release: bump `version` in pubspec.yaml, add the CHANGELOG entry saying
which kind it is and why, merge, then tag `is_relay-v<version>` (annotated)
on the merge commit and publish. A fix for an older minor goes on its
`release/0.N.x` branch, made from that minor's tag.

## Review

`/cage-match` on every PR.

## Open questions

1. Whether a source's resends are byte-identical isn't needed for
   correctness, but it decides whether the storage optimisation would help
   that source.
