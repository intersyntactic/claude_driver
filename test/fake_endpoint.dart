import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_claude_driver/is_claude_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

final opus = ModelName.parse('claude-opus-5-5')!;
final keyed = Account.parse('keyed')!;
final signed = Account.parse('signed')!;

const fakeSecret = 'fake/secret+key0000000000000000000000000';

/// Both kinds of account, with credentials that open nothing.
final fakeAccounts = {
  keyed: parseAccount(
    jsonEncode({
      'kind': 'api-key',
      'messagesUrl': 'https://api.anthropic.com/v1/messages',
      'key': 'fake-key',
      'models': {'claude-opus-5-5': 'claude-opus-5-5'},
    }),
  ),
  signed: parseAccount(
    jsonEncode({
      'kind': 'aws-sigv4',
      'region': 'us-east-1',
      'accessKeyId': 'AKIAFAKEFAKEFAKEFAKE',
      'secretAccessKey': fakeSecret,
      'models': {'claude-opus-5-5': 'anthropic.claude-opus-5-5'},
    }),
  ),
};

/// One request as the endpoint got it.
typedef Got = ({
  String method,
  String path,
  Map<String, String> headers,
  List<int> body,
});

/// A server on this machine that every client from [client] reaches, whatever
/// host it asks for, in the clear.
final class FakeEndpoint {
  FakeEndpoint._(this._server);

  static Future<FakeEndpoint> start(
    Future<void> Function(HttpResponse response) answer,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final endpoint = FakeEndpoint._(server);
    server.listen((request) async {
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name] = values.join(',');
      });
      endpoint.got.add((
        method: request.method,
        path: request.uri.path,
        headers: headers,
        body: [for (final chunk in await request.toList()) ...chunk],
      ));
      try {
        await answer(request.response);
        await request.response.close();
      } on IOException {
        // The driver hung up first, as some tests mean it to.
      }
    });
    return endpoint;
  }

  final HttpServer _server;
  final got = <Got>[];

  int get port => _server.port;

  HttpClient client() => HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (_, _, _) =>
        Socket.startConnect(InternetAddress.loopbackIPv4, port);

  Future<void> close() => _server.close(force: true);
}

/// [events] as a server-sent event stream.
String sse(List<Map<String, Object?>> events) =>
    [for (final e in events) 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n']
        .join();

Map<String, Object?> start({List<Object?>? transformations}) => {
  'type': 'message_start',
  'message': {
    'usage': {
      'input_tokens': 25,
      'cache_read_input_tokens': 100,
      'cache_creation_input_tokens': 7,
      'output_tokens': 1,
    },
    'input_transformations': ?transformations,
  },
};

Map<String, Object?> blockStart(int index, Map<String, Object?> block) => {
  'type': 'content_block_start',
  'index': index,
  'content_block': block,
};

Map<String, Object?> grow(int index, Map<String, Object?> delta) => {
  'type': 'content_block_delta',
  'index': index,
  'delta': delta,
};

List<Map<String, Object?>> textBlock(int index, List<String> pieces) => [
  blockStart(index, {'type': 'text', 'text': ''}),
  for (final p in pieces) grow(index, {'type': 'text_delta', 'text': p}),
  {'type': 'content_block_stop', 'index': index},
];

List<Map<String, Object?>> thinkingBlock(int index, String signature) => [
  blockStart(index, {'type': 'thinking', 'thinking': '', 'signature': ''}),
  grow(index, {'type': 'thinking_delta', 'thinking': ''}),
  grow(index, {'type': 'signature_delta', 'signature': signature}),
  {'type': 'content_block_stop', 'index': index},
];

List<Map<String, Object?>> callBlock(
  int index,
  List<String> json, {
  String id = 'toolu_1',
  String name = 'look',
}) => [
  blockStart(index, {
    'type': 'tool_use',
    'id': id,
    'name': name,
    'input': <String, Object?>{},
  }),
  for (final j in json)
    grow(index, {'type': 'input_json_delta', 'partial_json': j}),
  {'type': 'content_block_stop', 'index': index},
];

List<Map<String, Object?>> stop(
  String? reason, {
  Map<String, Object?>? details,
}) => [
  {
    'type': 'message_delta',
    'delta': {'stop_reason': reason, 'stop_details': details},
    'usage': {'output_tokens': 15},
  },
  {'type': 'message_stop'},
];

final hello = ModelRequest(tools: const [], items: const [UserSaid('Hi')]);
