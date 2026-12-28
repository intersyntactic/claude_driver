import 'dart:convert';
import 'dart:io';

import 'package:is_claude_driver/is_claude_driver.dart';
import 'package:is_claude_driver/src/aws_signature.dart';
import 'package:test/test.dart';

import 'fake_endpoint.dart';

void main() {
  test('signs a request as curl --aws-sigv4 signs the same one', () async {
    final endpoint = await FakeEndpoint.start((r) async => r.write('{}'));
    addTearDown(endpoint.close);
    final folder = Directory.systemTemp.createTempSync('signature');
    addTearDown(() => folder.deleteSync(recursive: true));
    final body = utf8.encode('{"model":"m","text":"naïve 🌊"}');
    final file = File('${folder.path}/body')..writeAsBytesSync(body);

    final account = fakeAccounts[signed]! as AwsSigV4Account;
    final url = account.messagesUrl.uri;
    const headers = {
      'content-type': 'application/json',
      'anthropic-version': '2026-10-21',
      'anthropic-beta': 'one-2026-01-01,two-2026-01-01',
    };
    final curl = await Process.run('curl', [
      '--silent',
      '--show-error',
      '--noproxy',
      '*',
      '--connect-to',
      '${url.host}:80:127.0.0.1:${endpoint.port}',
      '--aws-sigv4',
      'aws:amz:us-east-1:bedrock-mantle',
      '--user',
      '${account.accessKeyId}:$fakeSecret',
      for (final MapEntry(:key, :value) in headers.entries) ...[
        '--header',
        '$key: $value',
      ],
      '--data-binary',
      '@${file.path}',
      'http://${url.host}${url.path}',
    ]);
    expect(curl.exitCode, 0, reason: '${curl.stderr}');

    final got = endpoint.got.single;
    expect(got.body, body);
    final stamp = got.headers['x-amz-date']!;
    final ours = awsSignatureHeaders(
      account,
      headers: headers,
      body: body,
      time: DateTime.parse(stamp),
    );
    expect(ours['x-amz-date'], stamp);
    expect(
      _parts(ours['authorization']!),
      _parts(got.headers['authorization']!),
    );
  });

  test('the signature covers the body, the time and every header', () {
    final account = fakeAccounts[signed]! as AwsSigV4Account;
    String sign({String body = 'a', String beta = 'b', int second = 1}) =>
        awsSignatureHeaders(
          account,
          headers: {'anthropic-beta': beta},
          body: utf8.encode(body),
          time: DateTime.utc(2026, 1, 2, 3, 4, second),
        )['authorization']!;
    expect({
      sign(),
      sign(body: 'x'),
      sign(beta: 'x'),
      sign(second: 2),
    }, hasLength(4));
    expect(sign(), sign());
    expect(sign(), isNot(contains(fakeSecret)));
  });
}

/// An authorization header's parts, whatever the spacing between them.
List<String> _parts(String authorization) => [
  for (final part in authorization.split(RegExp('[, ]+'))) part,
];
