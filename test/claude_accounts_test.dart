import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_claude_driver/is_claude_driver.dart';
import 'package:is_claude_driver/src/aws_signature.dart';
import 'package:is_claude_driver/src/messages_request.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:test/test.dart';

import 'fake_endpoint.dart';

void main() {
  late List<String> log;
  late List<String> shown;
  setUp(() => (log, shown) = ([], []));

  final now = DateTime.utc(2026, 1, 2, 3, 4, 5);

  /// Asks a fake endpoint that answers with [answer].
  Future<({Outcome<ModelOutput> outcome, List<Got> got})> ask(
    Future<void> Function(HttpResponse response) answer, {
    Account? account,
    ModelRequest? request,
    Duration silence = const Duration(seconds: 10),
    Duration limit = const Duration(seconds: 20),
  }) async {
    final endpoint = await FakeEndpoint.start(answer);
    addTearDown(endpoint.close);
    final accounts = ClaudeAccounts(
      fakeAccounts,
      makeClient: endpoint.client,
      now: () => now,
      silence: silence,
      limit: limit,
      log: log.add,
    );
    final outcome = await accounts.ask(
      account ?? keyed,
      opus,
      'Be kind.',
      request ?? hello,
      onText: shown.add,
    );
    return (outcome: outcome, got: endpoint.got);
  }

  Future<Outcome<ModelOutput>> reply(List<Map<String, Object?>> events) async =>
      (await ask((r) async => r.write(sse(events)))).outcome;

  Matcher stoppedPartway(String why) => isA<StoppedPartway<ModelOutput>>()
      .having((o) => o.why, 'why', contains(why))
      .having((o) => o.done, 'done', isNull);

  ModelOutput ran(Outcome<ModelOutput> outcome) => switch (outcome) {
    Ran(:final output) => output,
    NothingRan(:final why) || StoppedPartway(:final why) => fail(why),
  };

  test('a finished reply, its text shown whole each time it grows', () async {
    final output = ran(
      await reply([
        start(transformations: []),
        ...thinkingBlock(0, 'sig'),
        {'type': 'ping'},
        {'type': 'a_kind_from_the_future', 'index': 9},
        ...textBlock(1, ['Hel', 'lo']),
        ...stop('end_turn'),
      ]),
    );
    expect(output, isA<FinishedModelOutput>());
    expect(output.text, 'Hello');
    expect(
      output.usage,
      const ModelUsage(
        input: 25,
        cacheRead: 100,
        cacheCreation: 7,
        output: 15,
        contextWindow: 1000000,
      ),
    );
    expect(shown, ['Hel', 'Hello']);
    expect(log, ['keyed claude-opus-5-5: input transformations: none']);
  });

  test(
    'proposed calls carry their thinking, and go back as they came',
    () async {
      final output = ran(
        await reply([
          start(),
          ...thinkingBlock(0, 'sig'),
          blockStart(1, {'type': 'redacted_thinking', 'data': 'hidden'}),
          ...textBlock(2, ['Looking.']),
          ...callBlock(3, ['', '{"a": ', '1.0}']),
          ...callBlock(4, [''], id: 'toolu_2', name: 'web.fetch'),
          ...stop('tool_use'),
        ]),
      );
      final proposed = output as ProposedToolCalls;
      expect(proposed.text, 'Looking.');
      expect(
        [for (final c in proposed.calls) c.input.text],
        ['{"a": 1.0}', '{}'],
      );
      expect(proposed.calls.last.name, isA<IllFormedName>());
      expect(jsonDecode(proposed.continuation!.text), [
        {'type': 'thinking', 'thinking': '', 'signature': 'sig'},
        {'type': 'redacted_thinking', 'data': 'hidden'},
      ]);
      // What a later request sends is what this reply was.
      final (:body, betas: _) = messagesBody(
        EndpointModelId.parse('m')!,
        '',
        ModelRequest(
          tools: const [],
          items: [
            const UserSaid('Hi'),
            AgentCalledTools(
              text: proposed.text,
              calls: [proposed.calls.first],
              continuation: proposed.continuation,
            ),
            ToolAnswered(
              callId: proposed.calls.first.id,
              result: const ToolRan(''),
            ),
          ],
        ),
      );
      final messages =
          (jsonDecode(body) as Map<String, Object?>)['messages']!
              as List<Object?>;
      expect(messages[1], {
        'role': 'assistant',
        'content': [
          {'type': 'thinking', 'thinking': '', 'signature': 'sig'},
          {'type': 'redacted_thinking', 'data': 'hidden'},
          {'type': 'text', 'text': 'Looking.'},
          {
            'type': 'tool_use',
            'id': 'toolu_1',
            'name': 'look',
            'input': {'a': 1.0},
          },
        ],
      });
    },
  );

  for (final reason in ['max_tokens', 'model_context_window_exceeded']) {
    test('$reason keeps the text and drops the calls', () async {
      final output = ran(
        await reply([
          start(),
          ...textBlock(0, ['Half']),
          ...callBlock(1, ['{"a"']),
          ...stop(reason),
        ]),
      );
      expect(output, isA<CutOffModelOutput>());
      expect(output.text, 'Half');
    });
  }

  test('a refusal names its category and takes back what was shown', () async {
    final outcome = await reply([
      start(),
      ...textBlock(0, ['Well']),
      ...stop('refusal', details: {'type': 'refusal', 'category': 'cyber'}),
    ]);
    expect(outcome, stoppedPartway('the model refused: cyber'));
    expect(shown, ['Well', '']);
  });

  final stopped = <String, (List<Map<String, Object?>>, String)>{
    'a paused turn': ([start(), ...stop('pause_turn')], 'pause_turn'),
    'a reason from the future': ([start(), ...stop('novel')], 'novel'),
    'no reason': ([start(), ...stop(null)], 'none it can name'),
    'thinking after text': (
      [
        start(),
        ...textBlock(0, ['a']),
        ...thinkingBlock(1, 's'),
        ...callBlock(2, []),
        ...stop('tool_use'),
      ],
      'thinks after it has spoken',
    ),
    'two texts and a call': (
      [
        start(),
        ...textBlock(0, ['a']),
        ...textBlock(1, ['b']),
        ...callBlock(2, []),
        ...stop('tool_use'),
      ],
      'speaks twice',
    ),
    'a call with broken input': (
      [
        start(),
        ...callBlock(0, ['[1]']),
        ...stop('tool_use'),
      ],
      'not a JSON object',
    ),
    'a call with an integer JSON readers disagree on': (
      [
        start(),
        ...callBlock(0, ['{"id": 3856380378147192832}']),
        ...stop('tool_use'),
      ],
      'past 2^53',
    ),
    'a delta with nothing in it': (
      [
        start(),
        ...textBlock(0, ['a']),
        grow(0, {'type': 'text_delta'}),
        ...stop('end_turn'),
      ],
      'could not be read',
    ),
    'a block with no index': (
      [
        start(),
        {
          'type': 'content_block_start',
          'content_block': {'type': 'text', 'text': ''},
        },
        ...stop('end_turn'),
      ],
      'could not be read',
    ),
    'a piece of an unknown kind in a call': (
      [
        start(),
        ...callBlock(0, ['{}']),
        grow(0, {'type': 'input_from_the_future'}),
        ...stop('tool_use'),
      ],
      'fits none of its blocks',
    ),
    'a piece for a block that never began': (
      [
        start(),
        grow(3, {'type': 'text_delta', 'text': 'a'}),
        ...stop('end_turn'),
      ],
      'fits none of its blocks',
    ),
    'a stop for calls it lacks': (
      [start(), ...stop('tool_use')],
      'calls it lacks',
    ),
    'a stream that ends early': (
      [
        start(),
        ...textBlock(0, ['a']),
      ],
      'ended before the reply was whole',
    ),
    'an error event': (
      [
        start(),
        {
          'type': 'error',
          'error': {'type': 'overloaded_error', 'message': 'arn:aws:MARKER'},
        },
      ],
      'overloaded_error',
    ),
  };
  for (final MapEntry(key: what, value: (events, why)) in stopped.entries) {
    test('$what is stopped partway', () async {
      final outcome = await reply(events);
      expect(outcome, stoppedPartway(why));
      expect((outcome as StoppedPartway).why, isNot(contains('MARKER')));
    });
  }

  test('a payload that is not JSON ends the call', () async {
    final (:outcome, got: _) = await ask((r) async {
      r
        ..write(
          sse([
            start(),
            ...textBlock(0, ['a']),
          ]),
        )
        ..write('data: {"type": "content_block_del\n\n')
        ..write(sse(stop('end_turn')));
    });
    expect(outcome, stoppedPartway('could not be read'));
  });

  test('an input that comes with the block, and no pieces, is kept', () async {
    final output = ran(
      await reply([
        start(),
        blockStart(0, {
          'type': 'tool_use',
          'id': 'toolu_1',
          'name': 'look',
          'input': {'a': 'b'},
        }),
        ...textBlock(1, []),
        grow(1, {'type': 'citations_delta'}),
        ...stop('tool_use'),
      ]),
    );
    expect((output as ProposedToolCalls).calls.single.input.text, '{"a":"b"}');
  });

  test('blank text beside a call says nothing, wherever it stands', () async {
    final output = ran(
      await reply([
        start(),
        ...textBlock(0, ['\n\n']),
        ...thinkingBlock(1, 'sig'),
        ...textBlock(2, ['Looking.']),
        ...callBlock(3, ['{}']),
        ...stop('tool_use'),
      ]),
    );
    expect(output, isA<ProposedToolCalls>());
    expect(output.text, 'Looking.');
  });

  test('a failure to show the text leaves the outcome as it is', () async {
    for (final (reason, whole) in [('end_turn', true), ('refusal', false)]) {
      final endpoint = await FakeEndpoint.start(
        (r) async => r.write(
          sse([
            start(),
            ...textBlock(0, ['Hel', 'lo']),
            ...stop(reason),
          ]),
        ),
      );
      addTearDown(endpoint.close);
      final outcome =
          await ClaudeAccounts(
            fakeAccounts,
            makeClient: endpoint.client,
            log: log.add,
          ).ask(
            keyed,
            opus,
            '',
            hello,
            onText: (_) => throw const SocketException('gone'),
          );
      if (whole) {
        expect(ran(outcome).text, 'Hello');
      } else {
        expect(outcome, stoppedPartway('the model refused'));
      }
    }
    expect(log, contains(contains('showing its text failed')));
  });

  test('an HTTP error keeps its body for the log alone', () async {
    final (:outcome, got: _) = await ask((r) async {
      r.statusCode = 403;
      r.write('{"error":{"type":"permission_error","message":"arn:MARKER"}}');
    });
    expect(outcome, stoppedPartway('HTTP 403: permission_error'));
    expect((outcome as StoppedPartway).why, isNot(contains('MARKER')));
    expect(log.single, allOf(contains('HTTP 403'), contains('arn:MARKER')));
    expect(log.single, isNot(contains('fake-key')));
  });

  test('a redirect is not followed', () async {
    final (:outcome, :got) = await ask((r) async {
      r.statusCode = 303;
      r.headers.set('location', 'https://elsewhere.example/');
    });
    expect(outcome, stoppedPartway('HTTP 303'));
    expect(got, hasLength(1));
  });

  test('counts what became of the thinking blocks sent', () async {
    const dropped = {
      'type': 'thinking_dropped',
      'path': 'messages.1.content.0',
      'reason': 'prefix_binding_mismatch',
    };
    await reply([
      start(transformations: [dropped, dropped]),
      ...stop('end_turn'),
    ]);
    expect(
      log.single,
      endsWith('transformations: 2 thinking_dropped prefix_binding_mismatch'),
    );
  });

  test('silence ends the call', () async {
    final (:outcome, got: _) = await ask((r) async {
      r.bufferOutput = false;
      r.write(
        sse([
          start(),
          ...textBlock(0, ['a']),
        ]),
      );
      await r.flush();
      await Future<void>.delayed(const Duration(seconds: 2));
    }, silence: const Duration(milliseconds: 300));
    expect(outcome, stoppedPartway('nothing heard'));
    expect(shown, ['a', '']);
  });

  test(
    'pings hold off the silence, and the limit still ends the call',
    () async {
      final (:outcome, got: _) = await ask(
        (r) async {
          r.bufferOutput = false;
          for (var i = 0; i < 30; i++) {
            r.write(
              sse([
                {'type': 'ping'},
              ]),
            );
            await r.flush();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        },
        silence: const Duration(milliseconds: 700),
        limit: const Duration(milliseconds: 1500),
      );
      expect(outcome, stoppedPartway('no whole reply'));
    },
  );

  test('a key goes as x-api-key to its own URL', () async {
    final (outcome: _, :got) = await ask((r) async {});
    final request = got.single;
    expect((request.method, request.path), ('POST', '/v1/messages'));
    expect(request.headers, containsPair('host', 'api.anthropic.com'));
    expect(request.headers, containsPair('x-api-key', 'fake-key'));
    expect(request.headers, containsPair('anthropic-version', '2026-10-21'));
    expect(
      request.headers,
      containsPair('anthropic-beta', 'thinking-binding-controls-2026-08-01'),
    );
    expect(request.headers, isNot(contains('authorization')));
    expect(utf8.decode(request.body), contains('"model":"claude-opus-5-5"'));
  });

  test('a signed request arrives as it was signed', () async {
    final (outcome: _, :got) = await ask((r) async {}, account: signed);
    final request = got.single;
    expect(request.path, '/anthropic/v1/messages');
    expect(
      request.headers,
      containsPair('host', 'bedrock-mantle.us-east-1.api.aws'),
    );
    expect(request.headers, isNot(contains('x-api-key')));
    // Signed again from what arrived, so a header changed on the way shows.
    final again = awsSignatureHeaders(
      fakeAccounts[signed]! as AwsSigV4Account,
      headers: {
        for (final name in [
          'content-type',
          'anthropic-version',
          'anthropic-beta',
        ])
          name: request.headers[name]!,
      },
      body: request.body,
      time: now,
    );
    expect(request.headers['authorization'], again['authorization']);
    expect(
      utf8.decode(request.body),
      contains('"model":"anthropic.claude-opus-5-5"'),
    );
  });

  group('nothing ran', () {
    test(
      'when the account or model is unknown, or the request is bad',
      () async {
        final accounts = ClaudeAccounts(
          fakeAccounts,
          makeClient: () => fail('a client was made'),
        );
        for (final outcome in [
          await accounts.ask(Account.parse('other')!, opus, '', hello),
          await accounts.ask(keyed, ModelName.parse('gpt')!, '', hello),
          await accounts.ask(
            keyed,
            opus,
            '',
            ModelRequest(tools: const [], items: const []),
          ),
        ]) {
          expect(outcome, isA<NothingRan>());
        }
      },
    );

    test('when no connection opens', () async {
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = free.port;
      await free.close();
      final outcome = await ClaudeAccounts(
        fakeAccounts,
        makeClient: () =>
            HttpClient()
              ..connectionFactory = (_, _, _) =>
                  Socket.startConnect(InternetAddress.loopbackIPv4, port),
      ).ask(keyed, opus, '', hello);
      expect(outcome, isA<NothingRan>());
    });
  });
}
