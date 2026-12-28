import 'dart:io';

import 'package:checked_json/checked_json.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

import 'messages_api_account.dart';

/// Every file in [directory], each an account named for its file: what
/// systemd's `LoadCredential=` leaves in `$CREDENTIALS_DIRECTORY`. A
/// [FormatException] names the file that is wrong and why, never its secret.
Future<Map<Account, MessagesApiAccount>> loadAccounts(
  Directory directory,
) async {
  final loaded = <Account, MessagesApiAccount>{};
  await for (final file in directory.list()) {
    if (file is! File) continue;
    final name = file.uri.pathSegments.last;
    final account =
        Account.parse(name) ??
        (throw FormatException('not an account name: $name'));
    final String text;
    try {
      text = await file.readAsString();
    } on FileSystemException {
      throw FormatException('$account: not a file of UTF-8 text');
    }
    try {
      loaded[account] = parseAccount(text);
    } on JsonFieldException catch (e) {
      throw FormatException('$account: ${e.message}');
    } on FormatException {
      // Its message could quote the file.
      throw FormatException('$account: not a JSON object');
    }
  }
  return loaded;
}

/// The kinds of account file.
enum _AccountKind {
  apiKey('api-key'),
  awsSigV4('aws-sigv4');

  const _AccountKind(this.wire);
  final String wire;
}

/// [text], one account file, as the account it holds. A [JsonFieldException]
/// names a field that is wrong, never what it held; any other
/// [FormatException] means [text] is not a JSON object.
MessagesApiAccount parseAccount(String text) =>
    JsonObject.decode(text).strictly((r) {
      switch (r.oneOf('kind', _AccountKind.values, (k) => k.wire)) {
        case _AccountKind.apiKey:
          return ApiKeyAccount(
            messagesUrl: r.parsed(
              'messagesUrl',
              MessagesUrl.parse,
              const WantedPhrase('an https URL with a path and no query'),
            ),
            key: r.parsed(
              'key',
              ApiKey.parse,
              const WantedPhrase('printable ASCII with no spaces'),
            ),
            models: _models(r),
          );
        case _AccountKind.awsSigV4:
          return AwsSigV4Account(
            region: r.parsed(
              'region',
              AwsRegion.parse,
              const WantedPhrase('an AWS region'),
            ),
            accessKeyId: r.parsed(
              'accessKeyId',
              AwsAccessKeyId.parse,
              const WantedPhrase('an AWS access key id'),
            ),
            secretAccessKey: r.parsed(
              'secretAccessKey',
              AwsSecretAccessKey.parse,
              const WantedPhrase('printable ASCII with no spaces'),
            ),
            models: _models(r),
          );
      }
    });

/// [r]'s `models`: each model's name, and its id at the account's endpoint.
Map<ModelName, ServedModel> _models(RecordingJsonReader r) {
  final object = r.object('models');
  final models = <ModelName, ServedModel>{};
  for (final (:where, :key, :value) in object.decodedFields(
    (value) =>
        value.asParsed(EndpointModelId.parse, const WantedPhrase('a model id')),
  )) {
    final model =
        ModelName.parse(key) ??
        (throw JsonFieldException.at(where, const WantedPhrase('a model')));
    models[model] =
        ServedModel.of(model, value) ??
        (throw JsonFieldException.at(
          where,
          const WantedPhrase('a model whose context window is known'),
        ));
  }
  if (models.isEmpty) {
    throw JsonFieldException.at(
      r.value('models').path,
      const WantedPhrase('at least one model'),
    );
  }
  return Map.unmodifiable(models);
}
