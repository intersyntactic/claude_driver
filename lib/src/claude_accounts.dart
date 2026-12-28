import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';

import 'aws_signature.dart';
import 'direct_http_client.dart';
import 'few_words.dart';
import 'loose_fields.dart';
import 'messages_api_account.dart';
import 'messages_event.dart';
import 'messages_request.dart';
import 'reply.dart';

/// Makes the client one call is sent with, and closed after.
typedef MakesHttpClient = HttpClient Function();

/// Asks Claude through the Messages API, as the account a call names. The
/// account decides where a request goes and how it is signed; everything else
/// is the same for every account. Whoever handed it the call, it knows
/// nothing of.
final class ClaudeAccounts {
  /// Asks as [accounts], on a client from [makeClient], reaching each
  /// endpoint directly by default. A call ends after [silence] with nothing
  /// from the endpoint, or [limit] in all. [now] is the time a request is
  /// signed at. [log] gets what is for whoever runs the driver and not for
  /// the record: a failed call's status and body, and what became of the
  /// thinking blocks sent. Never a credential.
  ClaudeAccounts(
    Map<Account, MessagesApiAccount> accounts, {
    this._makeClient = directHttpClient,
    this._now = DateTime.now,
    this._silence = const Duration(minutes: 2),
    this._limit = const Duration(minutes: 30),
    this._log = _drop,
  }) : _accounts = Map.unmodifiable(accounts);

  final Map<Account, MessagesApiAccount> _accounts;
  final MakesHttpClient _makeClient;
  final DateTime Function() _now;
  final Duration _silence;
  final Duration _limit;
  final void Function(String line) _log;

  static void _drop(String _) {}

  /// Asks [model] as [account], with [systemPrompt] and [request], at
  /// [effort], or the model's own default with none.
  ///
  /// [onText] gets the whole text so far each time it grows, and an empty
  /// text when some was given and the call then came to anything but [Ran],
  /// since none of it stands. An [Exception] from it is logged, and the call
  /// goes on without showing more.
  ///
  /// Until the request is sent every failure is [NothingRan]. From then on it
  /// is [StoppedPartway]: the conversation may have reached the endpoint, and
  /// the account may be charged.
  Future<Outcome<ModelOutput>> ask(
    Account account,
    ModelName model,
    String systemPrompt,
    ModelRequest request, {
    Effort? effort,
    void Function(String textSoFar) onText = _drop,
  }) async {
    final credential = _accounts[account];
    if (credential == null) return NothingRan('no credential for $account');
    final served = credential.models[model];
    if (served == null) return NothingRan('$account does not serve $model');
    final ({String body, List<AnthropicBeta> betas}) built;
    try {
      built = messagesBody(served.id, systemPrompt, request, effort: effort);
    } on FormatException catch (e) {
      return NothingRan('not a request Claude takes: ${e.message}');
    }

    // Nothing is said of a call once it has its outcome.
    var ended = false;
    var shown = false;
    var broken = false;
    void tell(String text) {
      try {
        onText(text);
      } on Exception catch (e) {
        broken = true;
        _log('$account $model: showing its text failed: ${e.runtimeType}');
      }
    }

    void show(String text) {
      if (ended || broken) return;
      shown = true;
      tell(text);
    }

    final call = _Call('$account $model', credential, served, built);
    final client = _makeClient();
    Outcome<ModelOutput> outcome;
    try {
      outcome = await _send(client, call, show).timeout(_limit);
    } on TimeoutException {
      outcome = call.failed('no whole reply in ${_limit.inSeconds}s');
    } finally {
      ended = true;
      client.close(force: true);
    }
    if (shown && outcome is! Ran) tell('');
    return outcome;
  }

  /// Sends [call] and reads its reply. It throws nothing but an [Error].
  Future<Outcome<ModelOutput>> _send(
    HttpClient client,
    _Call call,
    void Function(String textSoFar) show,
  ) async {
    try {
      final body = utf8.encode(call.built.body);
      final post = await client
          .postUrl(call.account.messagesUrl.uri)
          .timeout(_silence);
      // A redirect would carry the credential to another host.
      post.followRedirects = false;
      _headers(call, body).forEach(post.headers.set);
      post
        ..contentLength = body.length
        ..add(body);
      call.sent = true;
      final response = await post.close().timeout(_silence);
      if (response.statusCode != HttpStatus.ok) {
        return await _refused(call, response);
      }
      return await _read(call, response, show);
    } on TimeoutException {
      return call.failed('nothing heard for ${_silence.inSeconds}s');
    } on IOException catch (e) {
      _log('${call.name}: $e');
      return call.failed('lost the endpoint: ${e.runtimeType}');
    } on FormatException {
      return call.failed('a reply that is not UTF-8');
    } on Exception catch (e) {
      _log('${call.name}: ${e.runtimeType}');
      return call.failed('the driver failed: ${e.runtimeType}');
    }
  }

  /// Every header the driver sets, the credential's among them.
  Map<String, String> _headers(_Call call, List<int> body) {
    final headers = {
      'content-type': 'application/json',
      'anthropic-version': '2026-10-21',
      'anthropic-beta': [for (final b in call.built.betas) b.wire].join(','),
    };
    return switch (call.account) {
      ApiKeyAccount(:final key) => {...headers, 'x-api-key': key.secret},
      final AwsSigV4Account account => {
        ...headers,
        ...awsSignatureHeaders(
          account,
          headers: headers,
          body: body,
          time: _now(),
        ),
      },
    };
  }

  /// A reply that isn't 200. Its body goes to the log alone, since AWS's
  /// name accounts and resources.
  Future<Outcome<ModelOutput>> _refused(
    _Call call,
    HttpClientResponse response,
  ) async {
    final status = response.statusCode;
    var text = '';
    try {
      text = await const Utf8Decoder(allowMalformed: true)
          .bind(response)
          .timeout(_silence)
          .join();
    } on TimeoutException {
      text = 'its body never ended';
    } on IOException {
      text = 'its body was lost';
    }
    final requestId = response.headers['request-id']?.join(' ') ?? 'none';
    _log('${call.name}: HTTP $status, request $requestId: ${clipped(text)}');
    final type = ApiError.of(
      decodeReply(text)?.valueOrNull('error').looseObject,
    ).type;
    return call.failed('HTTP $status${type == null ? '' : ': $type'}');
  }

  Future<Outcome<ModelOutput>> _read(
    _Call call,
    HttpClientResponse response,
    void Function(String textSoFar) show,
  ) async {
    final reply = ReplySoFar();
    // The limit is on the bytes, so a ping counts as something heard.
    final chunks = utf8.decoder.bind(response.timeout(_silence));
    await for (final event in messagesEvents(chunks)) {
      switch (event) {
        case final MessageChanged event:
          reply.messageChanged(event);
        case final BlockStarted event:
          reply.blockStarted(event);
        case final BlockGrew event:
          if (!reply.blockGrew(event)) {
            return call.failed('a piece of the reply fits none of its blocks');
          }
          if (event.piece is TextPiece) show(reply.text);
        case MessageStopped():
          _logTransformations(call, reply.transformations);
          return reply.finish(contextWindow: call.served.contextWindow);
        case ErrorEvent(:final error):
          _log('${call.name}: error: ${clipped('${error.message}')}');
          return call.failed(error.type ?? 'an error of no kind');
        case UnreadableEvent():
          return call.failed('part of the reply could not be read');
        case OtherEvent():
          break;
      }
    }
    return call.failed('the stream ended before the reply was whole');
  }

  /// Logs how many of the thinking blocks sent met each fate, so what
  /// dropping them costs can be measured.
  void _logTransformations(_Call call, List<String>? transformations) {
    final counts = <String, int>{};
    for (final t in transformations ?? const <String>[]) {
      counts.update(t, (n) => n + 1, ifAbsent: () => 1);
    }
    final said = switch (transformations) {
      null => 'not reported',
      [] => 'none',
      _ => [
        for (final MapEntry(:key, :value) in counts.entries)
          '$value ${fewWords(key)}',
      ].join(', '),
    };
    _log('${call.name}: input transformations: $said');
  }
}

/// One call on its way out.
final class _Call {
  _Call(this.name, this.account, this.served, this.built);

  /// How the log names it.
  final String name;
  final MessagesApiAccount account;
  final ServedModel served;
  final ({String body, List<AnthropicBeta> betas}) built;

  /// Whether any of the request may have left the machine.
  bool sent = false;

  /// The call failed, for [why].
  Outcome<ModelOutput> failed(String why) => sent
      ? StoppedPartway(why: 'claude: $why', done: null)
      : NothingRan('claude: $why');
}
