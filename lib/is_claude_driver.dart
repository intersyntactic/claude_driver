/// Asks Claude through the Messages API, on Anthropic's own endpoint or
/// Amazon Bedrock's, writing every byte the model sees. Holds each account's
/// credential, so no loop or record ever sees one.
library;

export 'src/account_files.dart' show loadAccounts, parseAccount;
export 'src/claude_accounts.dart' show ClaudeAccounts, MakesHttpClient;
export 'src/messages_api_account.dart'
    show
        ApiKey,
        ApiKeyAccount,
        AwsAccessKeyId,
        AwsRegion,
        AwsSecretAccessKey,
        AwsSigV4Account,
        EndpointModelId,
        MessagesApiAccount,
        MessagesUrl,
        ServedModel;
