# claude_driver: design

The driver answers each model call the flight director allows by sending it to
Claude's Messages API, and writes the outcome back to the logbook. It does what
claude_code_driver does, but it never runs Claude Code: the driver writes every
byte of the request itself, as chat_gpt_driver does for OpenAI.

The account a call names decides where the request goes. The driver has no
Bedrock code path, no Anthropic code path, and no list of providers.

## One request shape, two places to send it

Two endpoints accept the same Messages API request and stream back the same
server-sent events:

| | Anthropic's API | Amazon Bedrock (bedrock-mantle) |
|---|---|---|
| Messages URL | `https://api.anthropic.com/v1/messages` | `https://bedrock-mantle.{region}.api.aws/anthropic/v1/messages` |
| Body | Messages API | the same |
| Stream | SSE | SSE, the same events |
| Model id | `claude-opus-5-5` | `anthropic.claude-opus-5-5` |
| Credential | API key in `x-api-key` | AWS SigV4 signature (service `bedrock-mantle`), or a Bedrock API key in `x-api-key` |

Source: https://platform.claude.com/docs/en/build-with-claude/claude-in-amazon-bedrock

Bedrock's older endpoint, bedrock-runtime (InvokeModel), carries the model in the
URL path and the API version in the body, and frames its stream in AWS's binary
event-stream encoding. The driver does not support bedrock-runtime. Only three
things differ between the two supported endpoints: the base URL, how a request
is signed, and what each model is called there. So those three are the whole
account.

## The account

A call names an account (is_account_vocabulary's `Account`, a name only). The
driver's credentials table maps that name to one of two cases:

```dart
sealed class MessagesApiAccount {
  Uri get messagesUrl;
  Map<ModelName, EndpointModelId> get modelIds; // the driver's name -> this endpoint's id
}

/// Sends `x-api-key: <key>` to the URL it was given.
final class ApiKeyAccount extends MessagesApiAccount { /* messagesUrl, key */ }

/// Signs for service bedrock-mantle in [region], and builds messagesUrl from [region].
final class AwsSigV4Account extends MessagesApiAccount { /* region, accessKeyId, secretAccessKey */ }
```

Only the API-key case holds a URL. The SigV4 case holds a region and derives the
URL from it, so the signature and the URL cannot disagree. A Bedrock API key is
an `ApiKeyAccount` whose URL points at Mantle.

A model the account does not map is refused before anything is sent.

### On disk

The account files follow claude_code_driver's layout. systemd's `LoadCredential=`
puts one file per account in `$CREDENTIALS_DIRECTORY`, and each file is named for
its account. A file has exactly one of these two shapes:

```json
{"kind": "api-key",
 "messagesUrl": "https://api.anthropic.com/v1/messages",
 "key": "<key>",
 "models": {"claude-opus-5-5": "claude-opus-5-5"}}
```

```json
{"kind": "aws-sigv4",
 "region": "<region>",
 "accessKeyId": "<id>",
 "secretAccessKey": "<secret>",
 "models": {"claude-opus-5-5": "anthropic.claude-opus-5-5"}}
```

An `aws-sigv4` file has no URL, for the reason above. Any other shape stops the
service at start. The error names what is wrong, never the secret.

A response that is not 2xx goes to the driver's own journal with its status and
body. The logbook gets only the failure, because an AWS error body carries
account and resource ARNs.

## What the driver must not rely on

bedrock-mantle lacks some features that Anthropic's API has, so the driver uses
none of them on either endpoint and both stay alike:

- **No server-side `fallbacks`.** If the driver handles a `refusal` stop reason,
  it does so itself.
- **No server tools** (web search, web fetch, code execution, advisor). Tools are
  the call's own; the flight director decides whether they run.
- **No Files API, URL sources, Batches or Models endpoint.**
- **No model that only bedrock-runtime serves.** Supporting one would mean a
  second wire format.

## One call, from the logbook and back

1. The take loop (is_driver_unit_take_loop) sees a decision that allows a model
   call to `claude-driver`, and writes its take.
2. The driver reads the system prompt and the `ModelRequest` from the logbook,
   each piece on the call's own trajectory and checked against its sha256.
3. It builds the body, signs it for the account and sends one streamed POST.
4. While Claude answers, and only when the allow says the call streams, the driver
   passes the whole reply so far through the logbook service, which hands it on and
   doesn't store it. An empty text takes back what was shown.
5. The outcome entry carries the whole `ModelOutput`.

Steps 1, 2, 4 and 5 are the same in chat_gpt_driver and claude_code_driver, whose
`logbook_model_calls.dart` files differ almost only in names. They move to one
shared package that takes the driver's name and a function that asks the model.
This repo holds step 3 alone.

A model call changes nothing in the world, so a restarted driver asks an
unfinished call again.

## The request

The headers are `content-type: application/json` and
`anthropic-version: 2026-10-21`, plus the betas named below. The body, with keys
always in this order:

```
{"model": <the account's id for the model>,
 "max_tokens": 64000,
 "stream": true,
 "cache_control": {"type": "ephemeral"},
 "thinking": {"type": "adaptive",
              "block_binding": {"prefix_mismatch_behavior": "drop_block"}},
 "output_config": {"effort": <the grant's>},
 "tools": [...],
 "system": [...],
 "messages": [...]}
```

The body is a function of the call and the account's model id, with no clock and
no random value, so the same request makes the same bytes. The SigV4 signature
covers those bytes and the time, and is in the headers only.

- **Effort** is the grant's, with `ultra` sent as `max`. With none granted,
  `output_config` is left out and the model uses its own default, which is
  `medium` on Opus 5.5.
- **`tool_choice` is never sent.** Opus 5.5 rejects a forced tool.
- **Caching.** The top-level `cache_control` caches up to the end of the
  conversation. A second marker on the last `system` block keeps the tools and
  system prompt cached when the messages after them change.

### Items to messages

| Item | Sent as |
|---|---|
| `UserSaid` | a `text` block in a `user` message; nothing when blank |
| `ToolAnswered` | a `tool_result` block in a `user` message; `is_error` unless the tool ran; the same first lines as the other two drivers (`[tool ran]` and so on); images as base64 |
| `AgentSaid` | a `text` block in an `assistant` message; nothing when blank |
| `AgentCalledTools` | an `assistant` message: the continuation's thinking blocks, then the text if any, then one `tool_use` per call |
| `NamedToolsDefined` | a `tool_addition` per name, in a `system` message |

Items of one side in a row make one message. A request that breaks the API's
rules is `NothingRan`, before anything is sent: a call left unanswered, an answer
to no call, or a last item that is the agent's.

A call by a name no tool could have, such as `web.fetch`, goes back as
`web_fetch`. The API refuses the name as it was, and the call stays in the history,
so refusing it here would end the trajectory.

### Tools known by name

Every tool goes in `tools` from the first request, the named ones with
`defer_loading: true`, so the array never changes. Their names go in a second
`system` block, since a deferred tool is invisible to the model. The driver sends
the beta `mid-conversation-tool-changes-2026-07-01` when a request has named
tools. It is the only tool-change beta Mantle takes.

- The API wants a `system` message straight after a `user` message and straight
  before an `assistant` one. So the driver places it last in its run of user-side
  items, even when a person spoke after the item. No answer came in between, so
  no thinking block is affected.
- The API refuses a request whose tools are all deferred, so named tools with no
  tool offered in full are `NothingRan`.

## Thinking blocks

Opus 5.5 always thinks. Its thinking blocks are encrypted, and must go back
unchanged with the tool results they led to.

- **Going out:** a `ProposedToolCalls` carries the reply's `thinking` and
  `redacted_thinking` blocks as its `ProviderContinuation`, a JSON array of them
  as they arrived, empty text included.
- **Coming back:** the driver puts them first in the assistant message, where the
  API put them. A continuation with any other kind of block is another provider's,
  and is `NothingRan`.
- **A reply with no tool calls loses its thinking**, because `AgentSaid` has no
  continuation. The API allows that outside a tool loop. The model starts the next
  turn without that reasoning. Keeping it needs a change to is_model_vocabulary.

### Why `drop_block`

A thinking block is valid only while everything before it is what the model saw.
An account that first used Claude on Bedrock on or after 31 August 2026 gets a 400
for a block that isn't; other accounts may.

The agent loop does change earlier items, in three places:

- a long tool result is shortened once a new turn starts;
- the result of a call that waited for approval replaces the answer already there;
- a summary replaces the items it covers, and later ones are kept.

With `drop_block` the API drops only the blocks after the change, and the call goes
on. Blocks made since the change stay valid, so a tool loop keeps its own
reasoning unless an approval lands in the middle of it. The cost is the lost
reasoning and a cache miss from that point. The driver sends the beta
`thinking-binding-controls-2026-08-01` on every call and logs the count of each
`input_transformations` reason, so the cost can be measured. Making the loop
append-only would remove it.

## The reply

| `stop_reason` | Outcome |
|---|---|
| `end_turn`, `stop_sequence` | `Ran`, `FinishedModelOutput` |
| `tool_use` | `Ran`, `ProposedToolCalls` |
| `max_tokens`, `model_context_window_exceeded` | `Ran`, `CutOffModelOutput`; calls in it are dropped, since they may be partial |
| `refusal` | `StoppedPartway`, naming the category |
| `pause_turn`, or one not known | `StoppedPartway`, naming it |

- **Text already shown.** When a call comes to anything but `Ran`, an empty live
  text takes back what was shown, since none of it stands.
- **Order.** A tool-calling reply is thinking, then at most one text block, then
  calls. Any other order can't be rebuilt from `ProposedToolCalls`, so it is
  `StoppedPartway`.
- **A call's input** is its `input_json_delta` pieces joined, unchanged, or `{}`
  when they are empty. Input that isn't a JSON object is `StoppedPartway`,
  and so is one is_model_vocabulary can't carry: an integer past 2^53, or a key
  given twice.
- **Did anything leave the machine?** Until a connection is open every failure is
  `NothingRan`. From the POST on it is `StoppedPartway`: an HTTP error, an `error`
  event, a lost connection, or a stream that ends before `message_stop`. The
  outcome names the status and the API's error type; the message goes to the
  journal alone. A redirect is an HTTP error, never followed, since it would carry
  the credential to another host.
- **Unknown events and fields** are ignored, as the API asks. An event that can't
  be read, or a known one without its contents, is `StoppedPartway`, since part of
  the reply is missing.
- **Time.** A call ends after 2 minutes with nothing sent, a `ping` included (the
  API sends some while Claude thinks), or 30 minutes in total.
- **Usage.** `input_tokens`, `cache_read_input_tokens`,
  `cache_creation_input_tokens` and `output_tokens` map straight across.
- **Context window.** Mantle has no Models endpoint to ask, so the driver holds a
  table by model name: 1,000,000 for `claude-opus-5-5`. The agent loop never
  summarises without this number, so a model missing from the table is refused
  when the account file is read.

## Not checked against a live endpoint

- That Mantle takes both beta headers, and `cache_control` at the top level. The
  docs say it does.
- That a tool-calling reply never has thinking after its text. The docs say
  thinking comes first.
- How often `drop_block` drops something in real trajectories.
