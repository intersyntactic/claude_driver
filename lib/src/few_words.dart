import 'package:checked_json/checked_json.dart'
    show replaceNonInterchangeCharacters;

/// At most 200 UTF-16 code units of [text], ending in `…` when cut, with
/// U+FFFD in place of each character JSON can't carry.
String fewWords(String text) => _cut(text, 200);

/// At most 2,000 UTF-16 code units of [text], for the driver's own journal.
String clipped(String text) => _cut(text, 2000);

String _cut(String text, int most) => replaceNonInterchangeCharacters(
  text.length <= most ? text : '${text.substring(0, most)}…',
);
