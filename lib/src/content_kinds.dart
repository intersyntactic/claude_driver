import 'package:checked_json/checked_json.dart';

import 'loose_fields.dart';

/// The kinds of content block a reply is made of.
enum ContentKind {
  text('text'),
  thinking('thinking'),
  redactedThinking('redacted_thinking'),
  toolUse('tool_use');

  const ContentKind(this.wire);
  final String wire;

  static final _byWire = {for (final k in values) k.wire: k};

  /// The kind [block] says it is, or null for any other.
  static ContentKind? of(JsonObject? block) =>
      _byWire[block?.valueOrNull('type').looseString];
}
