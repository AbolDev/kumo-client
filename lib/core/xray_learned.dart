import 'dart:convert';

/// The servers that sing-box could not reach and Xray could (found by a real delay test): from then on they run on
/// Xray, as if the link had asked for it. A Reality server whose side refuses what sing-box sends ("reality
/// verification failed") is the usual one; the user would otherwise have to change the core by hand for it.
///
/// Kept in a file of the app (see [restore] and [onChange]); a server is known by its link without the name.
class XrayLearned {
  XrayLearned._();

  static final _links = <String>{};

  /// Called with the text to keep whenever the set grows; set by the app.
  static void Function(String text)? onChange;

  static String _id(String link) => link.split('#').first;

  /// Whether the server of [link] was found to need Xray.
  static bool has(String link) => _links.isNotEmpty && _links.contains(_id(link));

  /// Takes the saved [text] back (nothing happens when it cannot be read).
  static void restore(String? text) {
    if (text == null || text.trim().isEmpty) return;
    try {
      final list = jsonDecode(text);
      if (list is List) _links.addAll(list.whereType<String>());
    } catch (_) {}
  }

  /// Notes that the server of [link] needs Xray.
  static void learn(String link) {
    if (!_links.add(_id(link))) return;
    onChange?.call(jsonEncode(_links.toList()));
  }

  /// Forgets everything (tests).
  static void clear() => _links.clear();
}
