import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

import 'content_kinds.dart';
import 'loose_fields.dart';
import 'messages_event.dart';
import 'messages_request.dart';

/// One reply, put together from its stream's events.
final class ReplySoFar {
  final _blocks = <int, _Block>{};
  var _tokens = TokenCounts.none;
  String? _stopReason;
  String? _refusalCategory;

  /// What the API said it did to the thinking blocks sent, one entry a
  /// block; null when it said nothing.
  List<String>? get transformations => _transformations;
  List<String>? _transformations;

  /// All the text so far.
  String get text => [
    for (final block in _inOrder)
      if (block case _TextBlock(:final text)) '$text',
  ].join();

  Iterable<_Block> get _inOrder {
    final indexes = _blocks.keys.toList()..sort();
    return [for (final i in indexes) _blocks[i]!];
  }

  void messageChanged(MessageChanged event) {
    _tokens = _tokens.updatedBy(event.tokens);
    _transformations = event.transformations ?? _transformations;
    _stopReason = event.stopReason ?? _stopReason;
    _refusalCategory = event.refusalCategory ?? _refusalCategory;
  }

  void blockStarted(BlockStarted event) =>
      _blocks[event.index] = _Block.from(event.block);

  /// Adds [event]'s piece to its block, and says whether it belonged there: a
  /// piece of the wrong kind, or for a block that never started, does not. A
  /// block of a kind not known takes any, and a piece of a kind not known is
  /// skipped, except in a call, whose input could be missing without it.
  bool blockGrew(BlockGrew event) {
    switch ((_blocks[event.index], event.piece)) {
      case (_TextBlock(:final text), TextPiece(text: final more)):
        text.write(more);
      case (final _ThinkingBlock block, ThinkingPiece(:final text)):
        block.thinking.write(text);
      case (final _ThinkingBlock block, SignaturePiece(:final signature)):
        block.signature.write(signature);
      case (_ToolUseBlock(:final input), InputPiece(:final json)):
        input.write(json);
      case (_OtherBlock(), _):
      case (_TextBlock() || _ThinkingBlock(), UnknownPiece()):
        break;
      case _:
        return false;
    }
    return true;
  }

  /// What the whole reply came to, for a model with [contextWindow].
  Outcome<ModelOutput> finish({required int contextWindow}) {
    final usage = _usage(contextWindow);
    return switch (StopReason.parse(_stopReason)) {
      StopReason.endTurn || StopReason.stopSequence =>
        _inOrder.any((b) => b is _ToolUseBlock)
            ? _stopped('the reply ended its turn, yet calls tools')
            : Ran(FinishedModelOutput(text: text, usage: usage)),
      StopReason.toolUse => _proposal(usage),
      // Calls in a cut-off reply may be partial, so only its text counts.
      StopReason.maxTokens || StopReason.contextWindowExceeded => Ran(
        CutOffModelOutput(text: text, usage: usage),
      ),
      StopReason.refusal => _stopped(switch (singleWord(_refusalCategory)) {
        final category? => 'the model refused: $category',
        null => 'the model refused',
      }),
      StopReason.pauseTurn || StopReason.unknown => _stopped(
        'the reply stopped for a reason the driver has no answer to: '
        '${singleWord(_stopReason) ?? 'none it can name'}',
      ),
    };
  }

  /// A reply that calls tools. It goes back as its thinking, then its text,
  /// then its calls, so one in any other order can't go back as it came.
  Outcome<ModelOutput> _proposal(ModelUsage? usage) {
    final thinking = <JsonObject>[];
    String? said;
    final calls = <ToolCall>[];
    for (final block in _inOrder) {
      switch (block) {
        case _ThinkingBlock() || _RedactedThinkingBlock()
            when said != null || calls.isNotEmpty:
          return _stopped('the reply thinks after it has spoken');
        case final _ThinkingBlock block:
          thinking.add(block.asSent);
        case _RedactedThinkingBlock(:final asSent):
          thinking.add(asSent);
        // It says nothing, and is not sent back.
        case _TextBlock(:final text) when isBlank('$text'):
          break;
        case _TextBlock(:final text):
          if (said != null || calls.isNotEmpty) {
            return _stopped('the reply speaks twice, or after a call');
          }
          said = '$text';
        case final _ToolUseBlock block:
          final id = ToolCallId.parse(block.id ?? '');
          if (id == null || !isClaudesCallId(id)) {
            return _stopped('a call has no usable id');
          }
          final input = _inputOf(block);
          if (input == null) {
            return _stopped(
              _isJsonObject('${block.input}')
                  ? 'a call has an input the logbook cannot carry: an integer '
                        'past 2^53, or a key given twice'
                  : 'a call has an input that is not a JSON object',
            );
          }
          calls.add(
            ToolCall(
              id: id,
              name: CalledToolName.fromSent(block.name ?? ''),
              input: input,
            ),
          );
        case _OtherBlock():
          return _stopped('the reply holds a block of a kind not asked for');
      }
    }
    if (calls.isEmpty) return _stopped('the reply stopped for calls it lacks');
    return Ran(
      ProposedToolCalls(
        text: said ?? '',
        calls: calls,
        continuation: thinking.isEmpty
            ? null
            : ProviderContinuation.parse(jsonEncode(thinking)),
        usage: usage,
      ),
    );
  }

  /// [block]'s input as it came, or with U+FFFD in place of what JSON can't
  /// carry, since the model has already sent it. Null when it is not an
  /// object.
  static ToolInput? _inputOf(_ToolUseBlock block) {
    final json = '${block.input}';
    if (json.trim().isEmpty) {
      return ToolInput.parse(jsonEncode(block.startInput ?? const {}));
    }
    return ToolInput.parse(json) ??
        switch (decodeReply(json)) {
          final replaced? => ToolInput.parse(jsonEncode(replaced)),
          null => null,
        };
  }

  static bool _isJsonObject(String text) {
    try {
      final Object? decoded = jsonDecode(text);
      return decoded is Map;
    } on FormatException {
      return false;
    }
  }

  ModelUsage? _usage(int contextWindow) =>
      switch ((_tokens.input, _tokens.output)) {
        (final input?, final output?) => ModelUsage(
          input: input,
          cacheRead: _tokens.cacheRead ?? 0,
          cacheCreation: _tokens.cacheCreation,
          output: output,
          contextWindow: contextWindow,
        ),
        _ => null,
      };

  static StoppedPartway<ModelOutput> _stopped(String why) =>
      StoppedPartway(why: 'claude: $why', done: null);
}

/// One content block as far as it has arrived.
sealed class _Block {
  const _Block();

  factory _Block.from(JsonObject block) => switch (ContentKind.of(block)) {
    ContentKind.text => _TextBlock(block),
    ContentKind.thinking => _ThinkingBlock(block),
    ContentKind.redactedThinking => _RedactedThinkingBlock(block),
    ContentKind.toolUse => _ToolUseBlock(
      block.valueOrNull('id').looseString,
      block.valueOrNull('name').looseString,
      block.valueOrNull('input').looseObject,
    ),
    null => const _OtherBlock(),
  };
}

final class _TextBlock extends _Block {
  _TextBlock(JsonObject start)
    : text = StringBuffer(start.valueOrNull('text').looseString ?? '');

  final StringBuffer text;
}

final class _ThinkingBlock extends _Block {
  _ThinkingBlock(this._start)
    : thinking = StringBuffer(_start.valueOrNull('thinking').looseString ?? ''),
      signature = StringBuffer(
        _start.valueOrNull('signature').looseString ?? '',
      );

  final JsonObject _start;
  final StringBuffer thinking;
  final StringBuffer signature;

  /// The block as the API sent it, for sending back.
  JsonObject get asSent =>
      _start.withFields({'thinking': '$thinking', 'signature': '$signature'});
}

/// Thinking the API hid, which arrives whole.
final class _RedactedThinkingBlock extends _Block {
  const _RedactedThinkingBlock(this.asSent);
  final JsonObject asSent;
}

final class _ToolUseBlock extends _Block {
  _ToolUseBlock(this.id, this.name, this.startInput);
  final String? id;
  final String? name;

  /// The input the block began with: empty when pieces are to follow.
  final JsonObject? startInput;
  final input = StringBuffer();
}

final class _OtherBlock extends _Block {
  const _OtherBlock();
}
