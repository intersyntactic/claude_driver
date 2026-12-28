import 'package:is_model_vocabulary/is_model_vocabulary.dart';

/// Each model's context window in tokens, by the name a call uses. Mantle has
/// no Models endpoint to ask, and the agent loop never summarises a
/// conversation without this number.
const _contextWindows = {'claude-opus-5-5': 1000000};

/// [model]'s context window in tokens, or null when it isn't known here.
int? contextWindowOf(ModelName model) => _contextWindows[model.value];
