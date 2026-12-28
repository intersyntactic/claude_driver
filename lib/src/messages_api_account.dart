import 'package:is_model_vocabulary/is_model_vocabulary.dart';

import 'model_context_windows.dart';

/// Where one account's requests go, how they are signed, and which models it
/// may call. No case prints its secret.
sealed class MessagesApiAccount {
  const MessagesApiAccount(this.models);

  /// The models this account serves, by the name a call uses.
  final Map<ModelName, ServedModel> models;

  MessagesUrl get messagesUrl;
}

/// Sends its key as `x-api-key` to the URL it was given: Anthropic's API, or
/// Mantle with a Bedrock API key.
final class ApiKeyAccount extends MessagesApiAccount {
  const ApiKeyAccount({
    required this.messagesUrl,
    required this.key,
    required Map<ModelName, ServedModel> models,
  }) : super(models);

  @override
  final MessagesUrl messagesUrl;
  final ApiKey key;

  @override
  String toString() => 'an api-key account at $messagesUrl';
}

/// Signs each request with AWS Signature Version 4 for Mantle in [region].
/// The URL is built from the region, so the two can't disagree.
final class AwsSigV4Account extends MessagesApiAccount {
  const AwsSigV4Account({
    required this.region,
    required this.accessKeyId,
    required this.secretAccessKey,
    required Map<ModelName, ServedModel> models,
  }) : super(models);

  final AwsRegion region;
  final AwsAccessKeyId accessKeyId;
  final AwsSecretAccessKey secretAccessKey;

  @override
  MessagesUrl get messagesUrl => MessagesUrl.ofMantleIn(region);

  @override
  String toString() => 'an aws-sigv4 account in $region';
}

/// A model as one endpoint serves it.
final class ServedModel {
  const ServedModel._(this.id, this.contextWindow);

  /// [model] served as [id], or null when [model]'s context window isn't
  /// known.
  static ServedModel? of(ModelName model, EndpointModelId id) =>
      switch (contextWindowOf(model)) {
        final window? => ServedModel._(id, window),
        null => null,
      };

  /// What the endpoint calls the model.
  final EndpointModelId id;

  /// In tokens.
  final int contextWindow;
}

/// A model's id at one endpoint, such as `anthropic.claude-opus-5-5`.
final class EndpointModelId {
  const EndpointModelId._(this.value);

  /// [raw] as an id, or null unless it is letters, digits, `.`, `_`, `:`,
  /// `/`, `@` and `-`.
  static EndpointModelId? parse(String raw) =>
      _rule.hasMatch(raw) ? EndpointModelId._(raw) : null;

  static final _rule = RegExp(r'^[A-Za-z0-9._:/@-]+$');

  final String value;

  @override
  String toString() => value;
}

/// Where a Messages API request is posted: always https, so a credential
/// never crosses a network in the clear.
final class MessagesUrl {
  const MessagesUrl._(this.uri);

  /// [raw] as a messages URL, or null unless it is https with a host and a
  /// path, and no user, query or fragment.
  static MessagesUrl? parse(String raw) => switch (Uri.tryParse(raw)) {
    final uri?
        when uri.isScheme('https') &&
            uri.host.isNotEmpty &&
            uri.path.length > 1 &&
            uri.userInfo.isEmpty &&
            !uri.hasQuery &&
            !uri.hasFragment =>
      MessagesUrl._(uri),
    _ => null,
  };

  factory MessagesUrl.ofMantleIn(AwsRegion region) => MessagesUrl._(
    Uri.https('bedrock-mantle.$region.api.aws', '/anthropic/v1/messages'),
  );

  final Uri uri;

  @override
  String toString() => '$uri';
}

/// An AWS region, such as `us-east-1`. It becomes part of a host name, so
/// nothing but a region's own shape is one.
final class AwsRegion {
  const AwsRegion._(this.value);

  /// [raw] as a region, or null when it doesn't have a region's shape.
  static AwsRegion? parse(String raw) =>
      _rule.hasMatch(raw) ? AwsRegion._(raw) : null;

  static final _rule = RegExp(r'^[a-z]{2,4}(-[a-z]+)+-[0-9]{1,2}$');

  final String value;

  @override
  String toString() => value;
}

/// An API key, sent as a header.
final class ApiKey {
  const ApiKey._(this.secret);

  /// [raw] as a key, or null unless it is printable ASCII with no spaces.
  static ApiKey? parse(String raw) =>
      _printable.hasMatch(raw) ? ApiKey._(raw) : null;

  final String secret;

  @override
  String toString() => 'an API key';
}

/// An AWS access key's id, which is not secret: every signature names it.
final class AwsAccessKeyId {
  const AwsAccessKeyId._(this.value);

  /// [raw] as an access key id, or null unless it is 16 to 128 of `A-Z` and
  /// `0-9`.
  static AwsAccessKeyId? parse(String raw) =>
      _rule.hasMatch(raw) ? AwsAccessKeyId._(raw) : null;

  static final _rule = RegExp(r'^[A-Z0-9]{16,128}$');

  final String value;

  @override
  String toString() => value;
}

/// An AWS access key's secret half, which signs and is never sent.
final class AwsSecretAccessKey {
  const AwsSecretAccessKey._(this.secret);

  /// [raw] as a secret, or null unless it is printable ASCII with no spaces.
  static AwsSecretAccessKey? parse(String raw) =>
      _printable.hasMatch(raw) ? AwsSecretAccessKey._(raw) : null;

  final String secret;

  @override
  String toString() => 'an AWS secret access key';
}

final _printable = RegExp(r'^[\x21-\x7e]+$');
