## 0.25.0

- **Breaking: one entry per translated event.** Requires is_relayed_event_vocabulary ^0.13.0. A delivery is written as one `<source>-event` entry per translated event, via `encodeRelayedTranslations`, each naming the delivery by the sha256 of the bytes its translator read. No entry holds the delivery's bytes or a clock, so a delivery sent again writes the same entries and gets `AlreadyRecorded`. The 2xx waits for every entry.
- Requires is_logbook_vocabulary ^0.12.0 and is_logbook_client ^0.17.0 (were ^0.11.0 and ^0.16.0). `Kind.parse` now refuses `kinds-each-user-may-send`, a kind only the logbook writes. is_relay's own code is unchanged by it.
- **A delivery with no translated event writes nothing and is answered 200**: nothing to admit, unreadable, a translator that throws, or translations the vocabulary refuses to encode. A retry would fail the same way.
- **A translator that runs out of time is a 503**, with the write-rate room kept, since a loaded host may finish it on the retry. In 0.24.0 it was recorded as unreadable.
- **Breaking: a required `rawDeliveries: KeepsRawDeliveries`.** `RawDeliveriesInDayFolders` keeps the bytes the translator read under `<root>/<UTC day>/<sha256>` and deletes day folders 30 days after their day, and nothing else. `openFromEnvironment` reads the root from `RAW_DELIVERIES_ROOT` (`rootVariable`), the one name every relay uses. Opening gives `Opened` or `RootRefused` with a `RootRefusal`: unset, not absolute, missing, a file or link rather than a directory, open to the group or others, not listable by this user, or holding anything but day folders. So a root set by mistake to a folder in use, such as a home folder, is refused at start, never swept.
- The raw copy is made only on the 2xx path, the one the source won't resend, and awaited before the answer within what the budget leaves (at least 50ms). So only deliveries that spent rate room are kept. A copy that fails or hangs is logged as `RAW DELIVERY NOT KEPT <sha256>` and never refuses the delivery. At most `maxInFlight` timed-out copies are left running; past that, copies are skipped and logged.
- Expired day folders are swept at open and every hour after (`sweepEvery`), off any request's path, whatever the traffic. A folder that can't be deleted is logged as `RAW DELIVERIES NOT DELETED` and the rest are still swept. `close()` stops the sweeps.
- Every 200 that drops part or all of an authentic delivery is logged loudly with the sha256 naming its raw copy: `UNREADABLE <n> of <m>`, `TRANSLATOR THREW`, `NOT ENCODABLE`, `TRANSLATOR BUG`. Nothing to admit stays quiet.
- A translation naming another platform than the source's (relayed_event's `TranslationNamesAnotherPlatform`) is a translator bug: nothing of the delivery is written, the relay logs `TRANSLATOR BUG`, and it answers 200, since a retry would fail the same way.
- The write-rate bound counts each accepted delivery, not each entry. A delivery that writes nothing still spends it.
- If the first entry is certainly not written, the rate room is given back. A later entry's failure keeps the room spent, since the delivery is partly in.

## 0.24.0

- **A translator's time is bounded.** Each delivery is translated and encoded in an isolate of its own, given half of the budget left after the answer's reserve. Past that the isolate is killed and the delivery is recorded as unreadable and answered 200. Before, a translator that looped stopped the relay, and one that spent the write's time had every retry refused with a 503.
- A slow translation no longer holds up other requests in flight.
- If less than 50ms remains to translate (a slow body can leave a sliver), the relay answers 503 and gives the rate room back, so the source retries with a whole budget rather than having an honest delivery recorded as unreadable for good. The same happens if the translator's isolate can't be started.
- **Breaking:** a budget under `RelayServer.leastBudget` (350ms) is refused at construction with an `ArgumentError`, since it would leave no time to translate and every delivery would be refused.
- `serve` sends the translator to an isolate before the first request, and fails if it can't (one holding a port, socket or native resource). Only the translator is sent, so a check or `log` that holds a port doesn't stop `serve`. A translator was already required to keep nothing between deliveries; it must now also be sendable.
- A translator that runs out of memory still ends the process: its isolate shares the relay's heap.

## 0.23.0

- Requires is_relayed_event_vocabulary ^0.12.0 (was ^0.11.0), for r4's move from sign-in to account. The entry's head is now format 3, and format 2 is refused. A relay moves with it, since the vocabulary's types are in this package's API: its translator builds `ModelAndAccount` where it built `ModelAndSignIn`. is_relay's own code is unchanged.

## 0.22.0

- **The relay runs its source's translator** (https://github.com/intersyntactic/docking_station/blob/main/doc/translators-in-relays-station.md). `RelayServer` and `RelayServer.projecting` take a `translator`, is_relayed_event_vocabulary's `TranslatesRelayedEvents`, which keeps nothing between deliveries. Each delivery becomes one entry, a head line holding `receivedAt` and the translations followed by the evidence, as the vocabulary's `encodeRelayedDelivery` writes it. It replaces the `{"at","bytes"}` entry.
- A translator that throws, `Error` included, is recorded as unreadable and answered 200.
- Translations the vocabulary can't encode (more values than checked_json holds, or an object a translator built outside `ReceivedText` with a lone surrogate or noncharacter) are recorded as unreadable, with the evidence, and answered 200. Before, the request went unanswered.
- A translator for a different source than the check's is refused at construction with an `ArgumentError`.
- `serve(server)` and `handle(req)` are unchanged, and the relay still reads nothing from the logbook: its user needs only the line that lets it write `<source>-event`.
- Requires is_relayed_event_vocabulary ^0.11.0 (was ^0.7.0), is_logbook_client ^0.16.0 (was ^0.13.0) and checked_json ^0.7.5 (was ^0.6.0), and depends directly on is_logbook_vocabulary ^0.11.0 for `SenderWritableKind`. is_content_id is a dev dependency only.

## 0.21.1

- A write the logbook refuses for good (`WriteRefusal.retryLater` false, such as `kind ... for user ...` or `kind-may-not-be-root`) now logs that every retry will be refused until the relay's user or the logbook's sender table changes. Still answered 503 with the rate room given back: the refusal comes from the relay's setup or the logbook's, never from what the source sent, so a retry is what records the delivery once the setup is fixed.

## 0.21.0

- Requires is_logbook_client ^0.13.0 (was ^0.12.0) and is_relayed_event_vocabulary ^0.7.0 (was ^0.6.0), both on is_logbook_format ^0.6.0. The vocabulary's library is unchanged; the move is the format's major range, which a program can resolve only one of. The relayed entry is unchanged. A minor bump: `ChecksDeliveries.source` is the vocabulary's `RelayedEventSource`, so a source moves to is_relayed_event_vocabulary ^0.7.0 with it.
- The format's new refusal, `reads-not-on-trajectory`, is for an Allow, which only the airlock writes. The three final refusals added in 0.5.2 (`take-body`, `take-user-not-sender`, `driver-version-expected-body`) are for requests is_relay never sends. Any of them would reach is_relay as a write refused, answered 503 with the rate room given back, as before.

## 0.20.0

- Requires is_relayed_event_vocabulary ^0.6.0 (was ^0.5.0). Its one change is that `EventKey.parse` accepts only 1 to 600 printable ASCII characters (`!` to `~`). is_relay never builds or reads an `EventKey`, and the relayed entry is unchanged. A minor bump: `ChecksDeliveries.source` is the vocabulary's `RelayedEventSource`, so a source moves to is_relayed_event_vocabulary ^0.6.0 with it.

## 0.19.0

- Requires checked_json ^0.6.0 (was ^0.5.0), is_logbook_client ^0.12.0 (was ^0.11.0) and is_relayed_event_vocabulary ^0.5.0 (was ^0.4.0); the last two move only to is_shapes ^0.8.0 and checked_json ^0.6.0, and their libraries are unchanged. A minor bump: `Record` and `RecordProjection` hold checked_json's `JsonObject`, so a source moves to checked_json ^0.6.0 with it.
- What a check may hand back is unchanged: `JsonObject.of` accepts the same values, within the same depth. checked_json 0.6.0's stricter number reading (it refuses `1e400`, a fraction whose double is whole, and on a web build a whole number at or past 2^53) is in its decoder, which a source's check calls, not is_relay. A check's refusal text changes as checked_json's does; is_relay logs it as before.

## 0.18.0

- Requires is_logbook_client ^0.11.0 (was ^0.10.0) and is_relayed_event_vocabulary ^0.4.0 (was ^0.2.0), both on is_logbook_format ^0.5.0. Neither package's library changed; the move is the format's major range, which a program can resolve only one of. The relayed entry is unchanged. A minor bump: `ChecksDeliveries.source` is the vocabulary's `RelayedEventSource`, so a source moves to is_relayed_event_vocabulary ^0.4.0 with it.
- The format renames and splits write refusals (`not-the-slot` becomes `not-in-the-driver-unit` and `taking-driver-process-alive`; `pool-body` becomes `driver-line`; `not-pool-member` becomes `not-a-user-of-the-driver`) and makes `kind-may-not-follow` and `once-kind-again` bare. Each reaches is_relay as a write refused, answered 503 with the rate room given back, as before; is_relay never switches on which.

## 0.17.0

- Requires is_logbook_client ^0.10.0 (was ^0.8.0) and is_relayed_event_vocabulary ^0.2.0 (was ^0.1.0), both on is_logbook_format ^0.3.0. Neither package's library changed; the move is the format's major range, which a program can resolve only one of. The wire is unchanged. A minor bump: `ChecksDeliveries.source` is the vocabulary's `RelayedEventSource`, so a source moves to is_relayed_event_vocabulary ^0.2.0 and is_docking_station_api ^0.21.0 with it.
- The format's two new write refusals, `pool-body` and `not-pool-member`, reach is_relay as a write refused without detail, like every other reason; is_relay never switches on which.

## 0.16.0

- `RelayServer` and `RelayServer.projecting` take an optional `refusalHeaders`: headers added to refusals of the final statuses a source chooses, at the door, on the headers and on the body alike. For a sender that retries every non-2xx, such as Slack, which honours `x-slack-no-retry: 1`. Keys are `FinalRefusalStatus`, which holds only statuses whose `worthAnotherTry` is false, so a no-retry header can't be put on a 408, 429 or 5xx. Values are `ResponseHeader`s, built with `ResponseHeader.parse`, which refuses a name that isn't a token or is one the relay writes itself, and a value that could break its line. No `RefusalStatus` case is added, so a switch over every case still compiles. A minor bump for the new API.
- A body whose stream breaks mid-read is now refused 408, worth another try, where it was 400. The bytes never all arrived, so sending them again may be recorded, and a no-retry header on 400 must not reach it.
- Every 405 now carries `allow: POST`, as HTTP requires, whether the relay or a check refused.
- `RefusalStatus.worthAnotherTry` is now derived from `FinalRefusalStatus`: true for every status not in it. Its values are unchanged, and there is one list of final statuses instead of two kept in step.
- A `refusalHeaders` list that names one header twice for a status throws `ArgumentError` at construction.

## 0.15.1

- Requires is_logbook_client ^0.8.0 (was ^0.7.0), so a relay is on the client that reads is_logbook 0.7.2's `nochain` answer before any service runs 0.7.2. The client's only change is on the read side: `LogbookReader.tip` returns `ObjectId?`, null for an entry in no chain. is_relay only writes, and its library names no client type, so a patch: a program on is_relay ^0.15.0 takes it with `dart pub upgrade`.

## 0.15.0

- Depends on is_relayed_event_vocabulary ^0.1.0 in place of is_docking_station_api. is_relay took only `RelayedEventSource` and `encodeRelayedEvent` from the api, and both now live in the vocabulary, which changes only when the relayed entry's wire does. So a break in the docking station's decisions no longer needs an is_relay release. The wire is unchanged. A minor bump: `ChecksDeliveries.source` is now the vocabulary's `RelayedEventSource`, so a source needs is_docking_station_api ^0.19.0, which uses the same type, and imports `RelayedEventSource` from the vocabulary.
- Requires is_logbook_client ^0.7.0 (was ^0.6.0). 0.7.0's breaking changes are on the read side, and is_relay only writes.
- Six packages is_relay never used are no longer in its graph: is_docking_station_api, is_annotation_shapes, is_conversation_vocabulary, is_model_vocabulary, is_outcome_vocabulary and is_web_address_vocabulary.

## 0.14.0

- Requires is_logbook_client ^0.6.0 (was ^0.5.0), which no longer re-exports `Kind`, `ObjectId`, `EntryId` or `TrajectoryId`. is_relay's library names none of them, and the client's write path is unchanged. Its tests now import `Kind` from is_logbook_format and `ObjectId` from is_content_id, both dev dependencies. A minor bump, so a program on is_logbook_client 0.6 can hold is_relay.

## 0.13.0

- Requires checked_json ^0.5.0 (was ^0.4.2), is_docking_station_api ^0.18.0 (was ^0.16.0) and is_logbook_client ^0.5.0 (was ^0.4.0), all three on is_shapes ^0.7.0. checked_json 0.5.0 adds `JsonObject.strictly` and new field readers; its decoder and `JsonObject.parse`, the one function is_relay calls, are byte for byte those of 0.4.2. is_docking_station_api 0.17.0 moved to checked_json ^0.5.0, and some of its decoders now refuse with `RefusalHoldingNoSentText`, a `FormatException`, where they threw `JsonFieldException`; is_relay decodes none of them. 0.18.0 names a started mission or trajectory with `startedBy`, which is_relay never does. is_logbook_client 0.5.0 adds read-only `EntryId` getters and re-exports `EntryId`; how it writes is unchanged. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`, and a check builds a `JsonObject`.

## 0.12.0

- Requires is_docking_station_api ^0.16.0 (was ^0.15.0), which adds call-settings choices: `PersonChoseCallSettings`, `CallSettingsChosen`, and a new case in `TranslatedEvent`, `EventAboutEarlierMessage`, `EventNotAdmittedToMission` and `DecisionReadForTrajectoryFollowers`. is_relay switches over none of them. 0.16.0 brings in is_model_vocabulary and is_outcome_vocabulary as transitive dependencies. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.11.0

- Requires is_docking_station_api ^0.15.0 (was ^0.14.0). 0.15.0 changed decisions only: the sealed `EventAdmittedToMission`, `DockingStationEntryKind`, decision format 2, and `EventAboutEarlierMessage` over `MessageChanged` and `ShownMessageJudged`. is_relay names none of them. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.10.0

- Requires is_docking_station_api ^0.14.0 (was ^0.12.0), which is on is_conversation_vocabulary ^0.3.0, so a module moving to vocabulary 0.3.0 can hold is_relay. is_relay never reads a `ReplyEndpoint`, so 0.14.0's third case, `RepliesThroughDriverToAddress`, doesn't reach it, and it never used `path_start.dart`, which 0.13.0 removed. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.9.0

- Requires is_docking_station_api ^0.12.0 (was ^0.11.0) and checked_json ^0.4.2 (was ^0.4.0), whose decoders refuse JSON nested past 512 levels with a `FormatException` where 0.4.0 overflowed the stack. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged; is_relay never used `AddressInExternalSystem`. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.
- `at` is still the relay's clock when the delivery arrives, as DESIGN.md's Storage section sets out.

## 0.8.0

- Requires is_docking_station_api ^0.11.0 (was ^0.10.0), so a module on 0.11, whose `MessageSaid` carries `forTheAgent`, can hold is_relay. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged; 0.11.0 changed only decision and translated-event entries. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.7.0

- Requires checked_json ^0.4.0 (was ^0.3.0) and is_docking_station_api ^0.10.0 (was ^0.9.0). `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry are unchanged. A minor bump: `ChecksDeliveries.source` exposes `RelayedEventSource`.
- checked_json 0.4.0 refuses a value JSON can't carry where a `JsonObject` is built, so a check that builds one (a `DateTime` in a projection or response) now throws a `JsonFieldException` inside the check. It is still answered 500 before anything is written, logged as `body check threw JsonFieldException`. Before, the relay found it when encoding.
- The relay's own encode guard keeps only its 64-level depth bound. The non-JSON checks and the 2^20-value bound are gone: checked_json copies a `JsonObject` all the way down, so nothing in one is shared and it is exactly as large as what the check built.
- A check that wrote `const JsonObject.of(...)` drops the `const`, as checked_json 0.4.0 requires.

## 0.6.0

- Requires checked_json ^0.3.0 (was ^0.2.1) and is_docking_station_api ^0.9.0 (was ^0.8.0), so a tree that holds is_relay can move to the checked_json that refuses duplicate keys. is_relay never decodes JSON text, so checked_json's new refusals don't reach it. `RelayedEventSource`, `encodeRelayedEvent` and the relayed entry's `{"at","bytes"}` are unchanged, and the logbook entry is the same. A minor bump for the same reason as 0.3.0: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.5.1

- Requires is_logbook_client ^0.4.0 (was ^0.3.0), so a tree that holds is_relay can lock the client that reads an is_logbook 0.5.0 service. is_relay only writes, and 0.4.0 changed only `subscribe`, `get` and `Entry`; the write and its `WriteResult` cases are the same. No is_logbook_client type is in is_relay's API, so this is a patch.

## 0.5.0

- `ChecksAndProjectsDeliveries` and `RelayServer.projecting`, for a source whose deliveries mustn't be recorded as they arrived because they can carry credentials in fields no list could name (a Teams activity's open `value`). Its `checkBody` returns a `ProjectedVerdict`: `RecordProjection(projection, response:)` or `Refuse`. It has no `Record`, so a projecting source can't fall back to recording the raw body. The relay encodes the projection as JSON, and the logbook entry keeps its shape.
- `ChecksDeliveryHeaders`, the header half both kinds of check share. `ChecksDeliveries` now implements it; its members are unchanged.
- A projection or `Record` response that JSON can't carry (a `DateTime`, a non-finite double, nesting past 64 levels) is answered 500 before anything is written. It used to throw an `Error` from `jsonEncode` and end the process, and a response was encoded only after the write.
- The body read keeps back the 250 ms an answer needs, as the write already did, so a refusal after a slow body lands inside the budget.
- `RelayServer.defaultMaxBodyBytes` and `defaultMaxInFlight`, shared by both constructors.
- Breaking: `RelayServer.check` is now typed `ChecksDeliveryHeaders<V>`, and `Record` and `Refuse` implement their sealed verdict types instead of extending `BodyVerdict`. A relay that only implements `ChecksDeliveries` and constructs `RelayServer(check: ...)` needs no change.

## 0.4.0

- Requires is_docking_station_api ^0.8.0 (was ^0.7.0). 0.8.0 depends on is_conversation_reply_vocabulary, the renamed is_reply_vocabulary, so a tree that holds is_relay can now move to the new name. Nothing is_relay uses changed, and the logbook entry is the same. A minor bump for the same reason as 0.3.0: `ChecksDeliveries.source` exposes `RelayedEventSource`.

## 0.3.0

- Requires is_docking_station_api ^0.7.0 (was ^0.4.0), so a relay can share a dependency graph with modules that use 0.7.0's reply endpoints. Nothing is_relay uses changed: `RelayedEventSource` and `encodeRelayedEvent` are the same, and the logbook entry it writes is byte-for-byte the same. A minor bump because `ChecksDeliveries.source` exposes `RelayedEventSource`, so a relay moving to this version moves its own is_docking_station_api too.

## 0.2.0

- `RefusalStatus.worthAnotherTry` says whether sending the same bytes again may be recorded (408, 429, 500 and 503 yes; the rest no), and `RefusalStatus.ofCode` reads a status back. `RelayServer` now answers only 200 or a `RefusalStatus`, so a redelivery sweep can read these instead of guessing from the number.
- `constantTimeEquals`, for comparing a signature a sender offered with the one computed. Relays had their own copies.

## 0.1.0

- `ChecksDeliveries`, the check a source supplies, and `RelayServer`, which refuses at the door, reads under a cap and a budget, checks, records in the logbook through is_logbook_client, and answers 2xx only once the delivery is recorded.
- `WriteRateBound`, a per-source bound on recorded deliveries.
