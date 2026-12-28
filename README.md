# is_claude_driver

intersyntactic's Claude driver. It answers each model call the flight director
allows by sending it to Claude's Messages API, on Anthropic's own endpoint or on
Amazon Bedrock's `bedrock-mantle`, and writes every byte of the request itself.
The account a call names decides where the request goes.

[doc/design.md](doc/design.md) says how it works and why.

It is not a service yet. What is here:

- `loadAccounts` reads the account files systemd's `LoadCredential=` leaves.
- `ClaudeAccounts.ask` sends one call and answers with its outcome.

Taking calls from the logbook is still to come.
