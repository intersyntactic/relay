/// What a source can add to a refusal: headers, on statuses that are final.
library;

import 'checks_deliveries.dart';

/// A [RefusalStatus] the same delivery would be refused with again, by the
/// relay or by the check. This list is what makes a status final:
/// `RefusalStatus.worthAnotherTry` is true for every status not in it. Only these can carry a source's
/// refusal headers, so a header telling a sender not to retry can't reach
/// a refusal that came from the relay's own state (busy, rate bound, the
/// logbook), where a retry is what recovers the delivery.
enum FinalRefusalStatus {
  badRequest(RefusalStatus.badRequest),
  unauthorized(RefusalStatus.unauthorized),
  forbidden(RefusalStatus.forbidden),
  notFound(RefusalStatus.notFound),
  methodNotAllowed(RefusalStatus.methodNotAllowed),
  payloadTooLarge(RefusalStatus.payloadTooLarge);

  const FinalRefusalStatus(this.status);

  /// The refusal this is.
  final RefusalStatus status;
}

/// One header a relay adds to a refusal: a lowercase HTTP token as its
/// name, and a value of visible ASCII with no line break in it, so neither
/// can end the header line or start another.
final class ResponseHeader {
  const ResponseHeader._(this.name, this.value);

  /// [name] and [value] as a header, or null when [name] isn't an HTTP
  /// token, is one the relay writes or a proxy reads (framing, encoding,
  /// hop-by-hop, `allow`), or
  /// [value] is empty, has a control or non-ASCII character, or starts or
  /// ends with a space.
  static ResponseHeader? parse(String name, String value) {
    final lower = name.toLowerCase();
    if (!_token.hasMatch(lower) || _relayWrites.contains(lower)) return null;
    if (!_value.hasMatch(value)) return null;
    return ResponseHeader._(lower, value);
  }

  static final _token = RegExp(r"^[!#$%&'*+\-.^_`|~0-9a-z]+$");
  static final _value = RegExp(r'^[\x21-\x7e]([\x20-\x7e]*[\x21-\x7e])?$');

  /// Framing, encoding and hop-by-hop headers, and `allow`, which the
  /// relay sets on a 405 itself.
  static const _relayWrites = {
    'allow',
    'connection',
    'content-encoding',
    'content-length',
    'content-type',
    'keep-alive',
    'proxy-connection',
    'te',
    'trailer',
    'transfer-encoding',
    'upgrade',
  };

  final String name;
  final String value;

  @override
  String toString() => '$name: $value';
}
