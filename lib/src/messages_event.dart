import 'dart:convert';

import 'package:checked_json/checked_json.dart';

import 'loose_fields.dart';

/// The events of a Messages API stream, oldest first. A chunk boundary can
/// fall anywhere, mid-line included. `event:` lines are skipped, since each
/// payload names its own type.
Stream<MessagesEvent> messagesEvents(Stream<String> chunks) async* {
  await for (final line in chunks.transform(const LineSplitter())) {
    if (!line.startsWith('data:')) continue;
    final payload = line.substring(5).trim();
    if (payload.isEmpty) continue;
    yield MessagesEvent.parse(decodeReply(payload));
  }
}

/// [text], a JSON object the endpoint sent, or null when it is not one. What
/// it sent already happened, so a character JSON can't carry is kept as
/// U+FFFD rather than losing the whole event.
JsonObject? decodeReply(String text) {
  try {
    return JsonObject.decodeReplacingNonInterchangeCharacters(text);
  } on FormatException {
    return null;
  }
}

enum _EventKind {
  messageStart('message_start'),
  blockStart('content_block_start'),
  blockDelta('content_block_delta'),
  messageDelta('message_delta'),
  messageStop('message_stop'),
  error('error');

  const _EventKind(this.wire);
  final String wire;

  static final _byWire = {for (final k in values) k.wire: k};
  static _EventKind? parse(String? wire) => _byWire[wire];
}

enum _DeltaKind {
  text('text_delta'),
  thinking('thinking_delta'),
  signature('signature_delta'),
  input('input_json_delta');

  const _DeltaKind(this.wire);
  final String wire;

  static final _byWire = {for (final k in values) k.wire: k};
  static _DeltaKind? parse(String? wire) => _byWire[wire];
}

/// One event of the stream, read once here so nothing else reads its fields.
sealed class MessagesEvent {
  const MessagesEvent();

  /// The event [json] is. One of no known kind is [OtherEvent], since the API
  /// may add kinds. One of a known kind that lacks what it needs is
  /// [UnreadableEvent]: part of the reply is missing without it.
  static MessagesEvent parse(JsonObject? json) {
    if (json == null) return const UnreadableEvent();
    final index = json.valueOrNull('index').looseInteger;
    switch (_EventKind.parse(json.valueOrNull('type').looseString)) {
      case _EventKind.messageStart:
        final message = json.valueOrNull('message').looseObject;
        return MessageChanged(
          tokens: TokenCounts._of(message),
          transformations: _transformations(message),
        );
      case _EventKind.messageDelta:
        final delta = json.valueOrNull('delta').looseObject;
        return MessageChanged(
          tokens: TokenCounts._of(json),
          transformations: _transformations(json),
          stopReason: delta?.valueOrNull('stop_reason').looseString,
          refusalCategory: delta
              ?.valueOrNull('stop_details')
              .looseObject
              ?.valueOrNull('category')
              .looseString,
        );
      case _EventKind.blockStart:
        final block = json.valueOrNull('content_block').looseObject;
        return index == null || block == null
            ? const UnreadableEvent()
            : BlockStarted(index, block);
      case _EventKind.blockDelta:
        final delta = json.valueOrNull('delta').looseObject;
        if (index == null || delta == null) return const UnreadableEvent();
        final kind = _DeltaKind.parse(delta.valueOrNull('type').looseString);
        if (kind == null) return BlockGrew(index, const UnknownPiece());
        return switch (_piece(kind, delta)) {
          final piece? => BlockGrew(index, piece),
          null => const UnreadableEvent(),
        };
      case _EventKind.messageStop:
        return const MessageStopped();
      case _EventKind.error:
        final error = json.valueOrNull('error').looseObject;
        return ErrorEvent(ApiError.of(error));
      case null:
        return const OtherEvent();
    }
  }

  /// What [delta], of [kind], adds, or null when it doesn't hold it.
  static BlockPiece? _piece(
    _DeltaKind kind,
    JsonObject delta,
  ) => switch (kind) {
    _DeltaKind.text => switch (delta.valueOrNull('text').looseString) {
      final text? => TextPiece(text),
      null => null,
    },
    _DeltaKind.thinking => switch (delta.valueOrNull('thinking').looseString) {
      final text? => ThinkingPiece(text),
      null => null,
    },
    _DeltaKind.signature => switch (delta
        .valueOrNull('signature')
        .looseString) {
      final signature? => SignaturePiece(signature),
      null => null,
    },
    _DeltaKind.input => switch (delta.valueOrNull('partial_json').looseString) {
      final json? => InputPiece(json),
      null => null,
    },
  };

  /// [holder]'s `input_transformations`, each as its type and reason, or null
  /// when it has none to say.
  static List<String>? _transformations(JsonObject? holder) => switch (holder
      ?.valueOrNull('input_transformations')
      .looseList) {
    final entries? => [
      for (final entry in entries)
        [
          entry.looseObject?.valueOrNull('type').looseString ?? 'unnamed',
          entry.looseObject?.valueOrNull('reason').looseString ?? 'no reason',
        ].join(' '),
    ],
    null => null,
  };
}

/// What the message as a whole is so far: at its start, and each time it
/// changes. Null where this event didn't say.
final class MessageChanged extends MessagesEvent {
  const MessageChanged({
    required this.tokens,
    required this.transformations,
    this.stopReason,
    this.refusalCategory,
  });

  final TokenCounts tokens;

  /// What the API did to the thinking blocks sent, one entry a block.
  final List<String>? transformations;

  final String? stopReason;

  /// Why the model refused, when it did and the API says.
  final String? refusalCategory;
}

/// Content block [index] began as [block]; its deltas follow.
final class BlockStarted extends MessagesEvent {
  const BlockStarted(this.index, this.block);
  final int index;
  final JsonObject block;
}

/// Content block [index] grew by [piece].
final class BlockGrew extends MessagesEvent {
  const BlockGrew(this.index, this.piece);
  final int index;
  final BlockPiece piece;
}

/// The reply is whole.
final class MessageStopped extends MessagesEvent {
  const MessageStopped();
}

/// The call failed after it began.
final class ErrorEvent extends MessagesEvent {
  const ErrorEvent(this.error);
  final ApiError error;
}

/// Any other event, such as `ping`.
final class OtherEvent extends MessagesEvent {
  const OtherEvent();
}

/// A payload that is not a JSON object, or an event of a known kind without
/// what that kind holds.
final class UnreadableEvent extends MessagesEvent {
  const UnreadableEvent();
}

/// What a delta adds to its block.
sealed class BlockPiece {
  const BlockPiece();
}

final class TextPiece extends BlockPiece {
  const TextPiece(this.text);
  final String text;
}

final class ThinkingPiece extends BlockPiece {
  const ThinkingPiece(this.text);
  final String text;
}

final class SignaturePiece extends BlockPiece {
  const SignaturePiece(this.signature);
  final String signature;
}

/// A piece of a kind not known here, which the API may add.
final class UnknownPiece extends BlockPiece {
  const UnknownPiece();
}

/// Part of a call's input, as JSON text.
final class InputPiece extends BlockPiece {
  const InputPiece(this.json);
  final String json;
}

/// The token counts an event carries, each the total so far, null where it
/// didn't say.
final class TokenCounts {
  const TokenCounts({
    this.input,
    this.cacheRead,
    this.cacheCreation,
    this.output,
  });

  static const none = TokenCounts();

  /// The counts in [holder]'s `usage`.
  factory TokenCounts._of(JsonObject? holder) {
    final usage = holder?.valueOrNull('usage').looseObject;
    return TokenCounts(
      input: usage?.valueOrNull('input_tokens').looseInteger,
      cacheRead: usage?.valueOrNull('cache_read_input_tokens').looseInteger,
      cacheCreation: usage
          ?.valueOrNull('cache_creation_input_tokens')
          .looseInteger,
      output: usage?.valueOrNull('output_tokens').looseInteger,
    );
  }

  final int? input;
  final int? cacheRead;
  final int? cacheCreation;
  final int? output;

  /// These counts, with [later]'s in place of each it has.
  TokenCounts updatedBy(TokenCounts later) => TokenCounts(
    input: later.input ?? input,
    cacheRead: later.cacheRead ?? cacheRead,
    cacheCreation: later.cacheCreation ?? cacheCreation,
    output: later.output ?? output,
  );
}

/// An error as the API describes it.
final class ApiError {
  const ApiError._(this.type, this.message);

  factory ApiError.of(JsonObject? error) => ApiError._(
    singleWord(error?.valueOrNull('type').looseString),
    error?.valueOrNull('message').looseString,
  );

  /// Such as `overloaded_error`; null when it isn't a single word.
  final String? type;

  /// For the driver's own journal only: AWS's messages can name accounts and
  /// resources.
  final String? message;
}

/// [text] when it is one lower-case word such as `rate_limit_error`, which
/// can go in an outcome; null for anything else, which might quote more.
String? singleWord(String? text) =>
    text != null && _word.hasMatch(text) ? text : null;

final _word = RegExp(r'^[a-z][a-z_]{0,63}$');
