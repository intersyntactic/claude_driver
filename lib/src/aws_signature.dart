import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'messages_api_account.dart';

/// The headers that sign a POST of [body] to [account]'s URL, sent at [time],
/// with AWS Signature Version 4: `x-amz-date` and `authorization`.
///
/// Every one of [headers] is signed, and `host` with them, so each must be
/// sent exactly as given. Their names are lower case and their values hold no
/// run of spaces. The URL's path needs no escaping and it has no query, which
/// [MessagesUrl.ofMantleIn] makes sure of.
Map<String, String> awsSignatureHeaders(
  AwsSigV4Account account, {
  required Map<String, String> headers,
  required List<int> body,
  required DateTime time,
}) {
  final url = account.messagesUrl.uri;
  final stamp = _stamp(time.toUtc());
  final day = stamp.substring(0, 8);
  final signed = {...headers, 'host': url.host, 'x-amz-date': stamp};
  final names = signed.keys.toList()..sort();
  final signedNames = names.join(';');
  final canonicalRequest = [
    'POST',
    url.path,
    '',
    for (final name in names) '$name:${signed[name]}',
    '',
    signedNames,
    '${sha256.convert(body)}',
  ].join('\n');
  final scope = '$day/${account.region}/$_service/aws4_request';
  final stringToSign = [
    _algorithm,
    stamp,
    scope,
    '${sha256.convert(utf8.encode(canonicalRequest))}',
  ].join('\n');
  List<int> key = utf8.encode('AWS4${account.secretAccessKey.secret}');
  for (final part in [day, '${account.region}', _service, 'aws4_request']) {
    key = _hmac(key, part).bytes;
  }
  return {
    'x-amz-date': stamp,
    'authorization':
        '$_algorithm Credential=${account.accessKeyId}/$scope, '
        'SignedHeaders=$signedNames, '
        'Signature=${_hmac(key, stringToSign)}',
  };
}

const _algorithm = 'AWS4-HMAC-SHA256';
const _service = 'bedrock-mantle';

Digest _hmac(List<int> key, String text) =>
    Hmac(sha256, key).convert(utf8.encode(text));

/// [utc] as `YYYYMMDDTHHMMSSZ`.
String _stamp(DateTime utc) {
  String two(int n) => '$n'.padLeft(2, '0');
  return '${'${utc.year}'.padLeft(4, '0')}${two(utc.month)}${two(utc.day)}'
      'T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}
