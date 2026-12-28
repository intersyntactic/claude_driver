import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:is_claude_driver/is_claude_driver.dart';
import 'package:is_claude_driver/src/messages_request.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:test/test.dart';

final _model = EndpointModelId.parse('anthropic.claude-opus-5-5')!;

OfferedTool _tool(String name) => OfferedTool(
  name: ToolName.of(name),
  description: 'does $name',
  inputSchema: JsonObject.of({'type': 'object'}),
);

ToolCall _call(String id, {String name = 'look', String input = '{}'}) =>
    ToolCall(
      id: ToolCallId.parse(id)!,
      name: CalledToolName.fromSent(name),
      input: ToolInput.parse(input)!,
    );

ToolAnswered _answer(String id, [ToolResult result = const ToolRan('ok')]) =>
    ToolAnswered(callId: ToolCallId.parse(id)!, result: result);

const _thinking = [
  {'type': 'thinking', 'thinking': '', 'signature': 'sig'},
  {'type': 'redacted_thinking', 'data': 'hidden'},
];

String _body(
  List<ModelInputItem> items, {
  List<OfferedTool> tools = const [],
  List<OfferedTool> named = const [],
  String system = 'Be kind.',
  Effort? effort,
}) => messagesBody(
  _model,
  system,
  ModelRequest(tools: tools, namedTools: named, items: items),
  effort: effort,
).body;

Object? _messages(
  List<ModelInputItem> items, {
  List<OfferedTool> tools = const [],
  List<OfferedTool> named = const [],
}) =>
    (jsonDecode(_body(items, tools: tools, named: named))
        as Map<String, Object?>)['messages'];

Map<String, Object?> _text(String text) => {'type': 'text', 'text': text};

void main() {
  test('the whole body, byte for byte', () {
    expect(
      _body(
        const [UserSaid('Hi')],
        tools: [_tool('look')],
        effort: Effort.high,
      ),
      '{"model":"anthropic.claude-opus-5-5","max_tokens":64000,"stream":true,'
      '"cache_control":{"type":"ephemeral"},'
      '"thinking":{"type":"adaptive",'
      '"block_binding":{"prefix_mismatch_behavior":"drop_block"}},'
      '"output_config":{"effort":"high"},'
      '"tools":[{"name":"look","description":"does look",'
      '"input_schema":{"type":"object"}}],'
      '"system":[{"type":"text","text":"Be kind.",'
      '"cache_control":{"type":"ephemeral"}}],'
      '"messages":[{"role":"user","content":[{"type":"text","text":"Hi"}]}]}',
    );
  });

  test('ultra is sent as max, and no effort sends none', () {
    expect(
      _body(const [UserSaid('Hi')], effort: Effort.ultra),
      contains('"effort":"max"'),
    );
    expect(_body(const [UserSaid('Hi')]), isNot(contains('output_config')));
  });

  test('an empty system prompt and no tools leave their keys out', () {
    final body = _body(const [UserSaid('Hi')], system: '');
    expect(body, isNot(contains('"system"')));
    expect(body, isNot(contains('"tools"')));
  });

  test('a tool loop: thinking, text and calls, then every answer', () {
    expect(
      _messages(
        [
          const UserSaid('Look twice'),
          AgentCalledTools(
            text: 'Looking.',
            calls: [
              _call('toolu_1', input: '{"b":1.0,"a":[2]}'),
              _call('toolu_2'),
            ],
            continuation: ProviderContinuation.parse(jsonEncode(_thinking)),
          ),
          _answer('toolu_2', const ToolFailed('broke')),
          _answer('toolu_1'),
          const UserSaid('And?'),
        ],
        tools: [_tool('look')],
      ),
      [
        {
          'role': 'user',
          'content': [_text('Look twice')],
        },
        {
          'role': 'assistant',
          'content': [
            ..._thinking,
            _text('Looking.'),
            {
              'type': 'tool_use',
              'id': 'toolu_1',
              'name': 'look',
              'input': {
                'b': 1.0,
                'a': [2],
              },
            },
            {
              'type': 'tool_use',
              'id': 'toolu_2',
              'name': 'look',
              'input': <String, Object?>{},
            },
          ],
        },
        {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'toolu_2',
              'content': [_text('[tool failed]\nbroke')],
              'is_error': true,
            },
            {
              'type': 'tool_result',
              'tool_use_id': 'toolu_1',
              'content': [_text('[tool ran]\nok')],
            },
            _text('And?'),
          ],
        },
      ],
    );
  });

  test("a call's numbers keep the way the model wrote them", () {
    final body = _body([
      const UserSaid('Hi'),
      AgentCalledTools(
        text: '',
        calls: [_call('t', input: '{"b":1.0,"a":2}')],
      ),
      _answer('t'),
    ]);
    expect(body, contains('"input":{"b":1.0,"a":2}'));
  });

  test('images: a shown one as base64, a withheld one as its placeholder', () {
    final image = ToolImage.fromBytes([
      ...[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
      1,
    ])!;
    final withheld = WithheldImage.of(image);
    final body = _body([
      const UserSaid('Hi'),
      AgentCalledTools(text: '', calls: [_call('t')]),
      _answer('t', ToolRan.withImages('two', [withheld, image])),
    ]);
    expect(
      body,
      contains(
        jsonEncode([
          _text('[tool ran]\ntwo'),
          _text(withheld.placeholder),
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': 'image/png',
              'data': image.base64Text,
            },
          },
        ]),
      ),
    );
  });

  test('named tools are declared deferred, and offered last in their run', () {
    final request = ModelRequest(
      tools: [_tool('look')],
      namedTools: [_tool('fetch'), _tool('send')],
      items: [
        const UserSaid('Hi'),
        NamedToolsDefined([ToolName.of('fetch')]),
        const UserSaid('Still there?'),
        const AgentSaid('Yes.'),
        const UserSaid('Go on'),
      ],
    );
    final (:body, :betas) = messagesBody(_model, '', request);
    final json = jsonDecode(body) as Map<String, Object?>;
    expect(betas, AnthropicBeta.values);
    expect(
      [
        for (final t in json['tools']! as List<Object?>)
          (t! as Map<String, Object?>)['defer_loading'],
      ],
      [null, true, true],
    );
    expect('${json['system']}', contains('fetch, send'));
    expect((json['messages']! as List<Object?>).take(3), [
      {
        'role': 'user',
        'content': [_text('Hi'), _text('Still there?')],
      },
      {
        'role': 'system',
        'content': [
          {
            'type': 'tool_addition',
            'tool': {'type': 'tool_reference', 'name': 'fetch'},
          },
        ],
      },
      {
        'role': 'assistant',
        'content': [_text('Yes.')],
      },
    ]);
  });

  test('without named tools only the thinking beta is asked for', () {
    final request = ModelRequest(tools: const [], items: const [UserSaid('a')]);
    expect(messagesBody(_model, '', request).betas, [
      AnthropicBeta.thinkingBindingControls,
    ]);
  });

  test('a later request starts with every message of the one before', () {
    final first = [const UserSaid('Hi')];
    final second = [
      ...first,
      AgentCalledTools(text: '', calls: [_call('t')]),
      _answer('t'),
    ];
    final before = _messages(first)! as List<Object?>;
    final after = _messages(second)! as List<Object?>;
    expect(after.take(before.length), before);
  });

  test('blank text from either side is left out', () {
    expect(
      _messages(const [
        UserSaid('Hi'),
        AgentSaid(''),
        UserSaid(' '),
        UserSaid('x'),
      ]),
      [
        {
          'role': 'user',
          'content': [_text('Hi'), _text('x')],
        },
      ],
    );
  });

  test('a call by a name no tool can have goes back under a legal one', () {
    String sent(String name) =>
        sentToolName(CalledToolName.fromSent(name)).value;
    expect(sent('look'), 'look');
    expect(sent('web.fetch'), 'web_fetch');
    expect(sent(''), 'unnamed');
    expect(sent('é' * 70), '_' * 64);
    final (:body, betas: _) = messagesBody(
      EndpointModelId.parse('m')!,
      '',
      ModelRequest(
        tools: const [],
        items: [
          const UserSaid('Hi'),
          AgentCalledTools(
            text: '',
            calls: [_call('t', name: 'web.fetch')],
          ),
          _answer('t'),
        ],
      ),
    );
    expect(body, contains('"name":"web_fetch"'));
  });

  group('refuses', () {
    void refused(
      String what,
      List<ModelInputItem> items, {
      List<OfferedTool> named = const [],
    }) => test(what, () {
      expect(() => _body(items, named: named), throwsFormatException);
    });

    refused('no items', const []);
    refused('a last item that is the agent\'s', const [
      UserSaid('Hi'),
      AgentSaid('Hello'),
    ]);
    refused('a call left unanswered', [
      const UserSaid('Hi'),
      AgentCalledTools(text: '', calls: [_call('t')]),
    ]);
    refused('a person speaking before a call is answered', [
      const UserSaid('Hi'),
      AgentCalledTools(text: '', calls: [_call('t')]),
      const UserSaid('Well?'),
      _answer('t'),
    ]);
    refused('an answer to no call', [const UserSaid('Hi'), _answer('t')]);
    refused("another provider's continuation", [
      const UserSaid('Hi'),
      AgentCalledTools(
        text: '',
        calls: [_call('t')],
        continuation: ProviderContinuation.parse('[{"type":"reasoning"}]'),
      ),
      _answer('t'),
    ]);
    refused(
      'named tools with no tool offered in full',
      const [UserSaid('Hi')],
      named: [_tool('fetch')],
    );
  });
}
