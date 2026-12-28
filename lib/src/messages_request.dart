import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

import 'content_kinds.dart';
import 'messages_api_account.dart';

/// The most output tokens one call may use, thinking included.
const maxOutputTokens = 64000;

/// The Messages API betas a request can ask for, sent as `anthropic-beta`.
enum AnthropicBeta {
  /// Lets a request set what happens to a thinking block that something
  /// before it no longer matches.
  thinkingBindingControls('thinking-binding-controls-2026-08-01'),

  /// Lets a `system` message offer a tool declared as deferred. The only
  /// tool-change beta Mantle takes.
  toolChanges('mid-conversation-tool-changes-2026-07-01');

  const AnthropicBeta(this.wire);
  final String wire;
}

/// The whole Messages API body for one call, and the betas it needs. The
/// same arguments give the same bytes every time, since a replay is matched
/// byte for byte.
///
/// [effort] is the grant's; with none the model works at its own default. A
/// [FormatException] says which rule of the API [request] breaks.
({String body, List<AnthropicBeta> betas}) messagesBody(
  EndpointModelId model,
  String systemPrompt,
  ModelRequest request, {
  Effort? effort,
}) {
  if (request.tools.isEmpty && request.namedTools.isNotEmpty) {
    throw const FormatException(
      'tools known by name need at least one tool offered in full',
    );
  }
  final system = [
    if (!isBlank(systemPrompt)) systemPrompt,
    if (request.namedTools.isNotEmpty) namedToolsNote(request.namedTools),
  ];
  final messages = _messagesOf(request.items);
  final body = jsonEncode({
    'model': model.value,
    'max_tokens': maxOutputTokens,
    'stream': true,
    'cache_control': _cached,
    'thinking': {
      'type': 'adaptive',
      'block_binding': {'prefix_mismatch_behavior': 'drop_block'},
    },
    if (effort != null) 'output_config': {'effort': _effortWire(effort)},
    if (request.tools.isNotEmpty)
      'tools': [
        for (final tool in request.tools) _tool(tool),
        for (final tool in request.namedTools)
          {..._tool(tool), 'defer_loading': true},
      ],
    if (system.isNotEmpty)
      'system': [
        for (final (i, text) in system.indexed)
          {
            ..._text(text),
            // Keeps the tools and system prompt cached when the messages
            // after them change.
            if (i == system.length - 1) 'cache_control': _cached,
          },
      ],
    'messages': messages,
  });
  return (
    body: body,
    betas: [
      AnthropicBeta.thinkingBindingControls,
      if (request.namedTools.isNotEmpty) AnthropicBeta.toolChanges,
    ],
  );
}

const _cached = {'type': 'ephemeral'};

/// `ultra` is no level of Claude's, so it is sent as the most Claude takes.
String _effortWire(Effort effort) =>
    (effort == Effort.ultra ? Effort.max : effort).wire;

Map<String, Object?> _tool(OfferedTool tool) => {
  'name': tool.name.value,
  'description': tool.description,
  'input_schema': tool.inputSchema,
};

/// What tells the model [namedTools] by name, since it is shown nothing of a
/// deferred tool.
String namedToolsNote(List<OfferedTool> namedTools) =>
    'These tools exist but are not defined yet, so they cannot be called '
    'until they are defined later in this conversation: '
    '${[for (final t in namedTools) t.name.value].join(', ')}.';

/// Who says a message, its name the wire spelling.
enum _Role { user, assistant, system }

/// [items] as messages, oldest first, items of one side in a row one message.
///
/// The tools a run of user-side items defines go in one `system` message at
/// the end of the run, wherever in it they were defined: the API takes one
/// only straight after a `user` message and straight before an `assistant`
/// one.
List<Object> _messagesOf(List<ModelInputItem> items) {
  final messages = <Object>[];
  var said = <Object>[];
  var defined = <Object>[];
  var agent = <Object>[];

  void add(_Role role, List<Object> content) {
    if (content.isEmpty) return;
    messages.add({'role': role.name, 'content': content});
  }

  void endSaid() {
    add(_Role.user, said);
    add(_Role.system, defined);
    said = [];
    defined = [];
  }

  void endAgent() {
    add(_Role.assistant, agent);
    agent = [];
  }

  final waiting = <ToolCallId>{};
  var calledAt = -1;
  for (final (i, item) in items.indexed) {
    if (waiting.isNotEmpty && item is! ToolAnswered) {
      throw FormatException(
        'item $i comes before every call of item $calledAt is answered',
      );
    }
    switch (item) {
      // The API refuses a blank text block, and one says nothing.
      case UserSaid(:final text) || AgentSaid(:final text) when isBlank(text):
        break;
      case UserSaid(:final text):
        endAgent();
        said.add(_text(text));
      case ToolAnswered(:final callId, :final result):
        if (!waiting.remove(callId)) {
          throw FormatException('item $i answers a call that is not waiting');
        }
        endAgent();
        said.add(_toolResult(callId, result));
      case AgentSaid(:final text):
        endSaid();
        agent.add(_text(text));
      case AgentCalledTools(:final text, :final calls, :final continuation):
        endSaid();
        // Thinking after text in one message would not be where it was made.
        if (agent.isNotEmpty && continuation != null) {
          throw FormatException('item $i thinks after the agent has spoken');
        }
        agent.addAll([
          ...?_thinkingOf(continuation, i),
          if (!isBlank(text)) _text(text),
        ]);
        for (final call in calls) {
          if (!waiting.add(call.id)) {
            throw FormatException('item $i makes one call twice');
          }
          agent.add(_toolUse(call, i));
        }
        calledAt = i;
      case NamedToolsDefined(:final names):
        defined.addAll([
          for (final name in names)
            {
              'type': 'tool_addition',
              'tool': {'type': 'tool_reference', 'name': name.value},
            },
        ]);
    }
  }
  if (waiting.isNotEmpty) {
    throw FormatException('a call of item $calledAt is left unanswered');
  }
  if (said.isEmpty) {
    throw const FormatException(
      'the request does not end with something for the model to answer',
    );
  }
  endSaid();
  return messages;
}

/// Whether [text] says nothing. The API refuses a text block of it.
bool isBlank(String text) => text.trim().isEmpty;

Map<String, Object?> _text(String text) => {'type': 'text', 'text': text};

/// The thinking blocks [continuation] holds, as they came. A
/// [FormatException] when it holds anything else, which another provider
/// made.
List<Object>? _thinkingOf(ProviderContinuation? continuation, int item) {
  if (continuation == null) return null;
  final Object? decoded = decodeJsonRefusingDuplicateKeysAndUnsafeIntegers(
    continuation.text,
  );
  final blocks = [
    if (decoded case final List<Object?> list)
      for (final block in list) JsonObject.parse(block),
  ];
  if (blocks.isEmpty || !blocks.every(_isThinking)) {
    throw FormatException(
      'item $item carries a continuation that is not thinking blocks',
    );
  }
  return blocks.nonNulls.toList();
}

bool _isThinking(JsonObject? block) => switch (ContentKind.of(block)) {
  ContentKind.thinking || ContentKind.redactedThinking => true,
  ContentKind.text || ContentKind.toolUse || null => false,
};

/// Whether the Messages API takes [id] back.
bool isClaudesCallId(ToolCallId id) => _callId.hasMatch(id.value);

final _callId = RegExp(r'^[a-zA-Z0-9_-]+$');

/// The name [called] goes back under. The API refuses one no tool could have,
/// and the call is in the history for good, so each character it doesn't take
/// becomes `_`. The call's answer is where the model reads what was wrong.
ToolName sentToolName(CalledToolName called) => switch (called) {
  WellFormedName(:final name) => name,
  IllFormedName(:final asSent) => switch (asSent.replaceAll(
    RegExp('[^a-zA-Z0-9_-]'),
    '_',
  )) {
    '' => ToolName.of('unnamed'),
    final legal => ToolName.of(
      legal.length <= 64 ? legal : legal.substring(0, 64),
    ),
  },
};

Object _toolUse(ToolCall call, int item) {
  if (!isClaudesCallId(call.id)) {
    throw FormatException('item $item has a call id Claude does not take');
  }
  // Not ToolInput.object, which writes 1.0 as 1.
  final Object? input = jsonDecode(call.input.text);
  return {
    'type': ContentKind.toolUse.wire,
    'id': call.id.value,
    'name': sentToolName(call.name).value,
    'input': input,
  };
}

/// The first line of every tool result, written by the driver alone, so a
/// fetched page that says "refused" can't pass for the flight director
/// refusing. The same lines as the other model drivers'.
const ranLine = '[tool ran]';
const failedLine = '[tool failed]';
const refusedLine = '[refused by the flight director: nothing ran]';

Object _toolResult(ToolCallId callId, ToolResult result) => {
  'type': 'tool_result',
  'tool_use_id': callId.value,
  'content': switch (result) {
    ToolRan(:final text, :final images) => [
      _text('$ranLine\n$text'),
      for (final image in images)
        switch (image) {
          ToolImage(:final format, :final base64Text) => {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': format.mediaType,
              'data': base64Text,
            },
          },
          WithheldImage(:final placeholder) => _text(placeholder),
        },
    ],
    ToolFailed(:final text) => [_text('$failedLine\n$text')],
    ToolRefused(:final why) => [_text('$refusedLine\n$why')],
  },
  if (result is! ToolRan) 'is_error': true,
};
