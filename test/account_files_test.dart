import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_claude_driver/is_claude_driver.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:test/test.dart';

const _apiKey = {
  'kind': 'api-key',
  'messagesUrl': 'https://api.anthropic.com/v1/messages',
  'key': 'SECRET-MARKER',
  'models': {'claude-opus-5-5': 'claude-opus-5-5'},
};

const _sigV4 = {
  'kind': 'aws-sigv4',
  'region': 'us-east-1',
  'accessKeyId': 'AKIAFAKEFAKEFAKEFAKE',
  'secretAccessKey': 'SECRET-MARKER',
  'models': {'claude-opus-5-5': 'anthropic.claude-opus-5-5'},
};

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('accounts'));
  tearDown(() => folder.deleteSync(recursive: true));

  void write(String name, Object? json) =>
      File('${folder.path}/$name').writeAsStringSync(jsonEncode(json));

  Future<String> refusal() async {
    try {
      await loadAccounts(folder);
    } on FormatException catch (e) {
      return '$e';
    }
    fail('nothing was refused');
  }

  test('reads an account of each kind, named for its file', () async {
    write('one', _apiKey);
    write('two', _sigV4);
    final accounts = await loadAccounts(folder);
    final one = accounts[Account.parse('one')!]!;
    final two = accounts[Account.parse('two')!]!;
    final opus = ModelName.parse('claude-opus-5-5')!;
    expect('${one.messagesUrl}', 'https://api.anthropic.com/v1/messages');
    expect(
      '${two.messagesUrl}',
      'https://bedrock-mantle.us-east-1.api.aws/anthropic/v1/messages',
    );
    expect(one.models[opus]!.id.value, 'claude-opus-5-5');
    expect(two.models[opus]!.id.value, 'anthropic.claude-opus-5-5');
    expect(two.models[opus]!.contextWindow, 1000000);
    expect('$one $two', isNot(contains('MARKER')));
  });

  final wrong = <String, Map<String, Object?>>{
    'an unknown kind': {..._apiKey, 'kind': 'SECRET-MARKER'},
    'a URL in the clear': {
      ..._apiKey,
      'messagesUrl': 'http://SECRET-MARKER.example/v1/messages',
    },
    'a key with a line break': {..._apiKey, 'key': 'SECRET-MARKER\nx: y'},
    'a URL beside a region': {
      ..._sigV4,
      'messagesUrl': 'https://SECRET-MARKER.example/',
    },
    'a region that would move the host': {
      ..._sigV4,
      'region': 'SECRET-MARKER.example/',
    },
    'a field too many': {..._apiKey, 'SECRET-MARKER': 'SECRET-MARKER'},
    'no models': {..._apiKey, 'models': <String, Object?>{}},
    'a model with no known context window': {
      ..._apiKey,
      'models': {'SECRET-MARKER': 'x'},
    },
  };
  for (final MapEntry(key: what, value: json) in wrong.entries) {
    test('refuses $what, naming the file and never what it held', () async {
      write('bad', json);
      final said = await refusal();
      expect(said, contains('bad: '));
      expect(said, isNot(contains('MARKER')));
    });
  }

  test('refuses a file that is not JSON without quoting it', () async {
    File('${folder.path}/bad').writeAsStringSync('SECRET-MARKER');
    expect(await refusal(), allOf(contains('bad: '), isNot(contains('MARK'))));
  });

  test('refuses a file whose name is no account', () async {
    write('Not An Account', _apiKey);
    expect(await refusal(), contains('not an account name'));
  });
}
