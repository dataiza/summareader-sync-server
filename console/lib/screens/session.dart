import 'dart:convert';

/// The operator password as the web page keeps it in the browser, so a reload
/// does not ask again, until the page has gone unused for the server's idle
/// limit.
///
/// The JSON keys are the ones the page before this one wrote, so a browser
/// that was signed in to the old page stays signed in to this one.
class Session {
  Session(this.password, this.idle, this.last);

  final String password;
  final Duration idle;

  /// When the page was last used: a click or a key press, never a refresh.
  final DateTime last;

  /// Null for anything that is not a whole session, because a browser's
  /// storage holds whatever was last put there, by whatever put it there.
  static Session? decode(String? stored) {
    if (stored == null) return null;
    try {
      final json = jsonDecode(stored);
      if (json case {
        'password': final String password,
        'idleMs': final num idleMs,
        'last': final num last,
      } when password.isNotEmpty) {
        return Session(
          password,
          Duration(milliseconds: idleMs.toInt()),
          DateTime.fromMillisecondsSinceEpoch(last.toInt()),
        );
      }
    } on FormatException {
      // Falls through to no session.
    } on RangeError {
      // A time outside what DateTime can hold; no session either.
    } on UnsupportedError {
      // A number too large to be a whole one, such as 1e999; likewise.
    }
    return null;
  }

  String encode() => jsonEncode({
    'password': password,
    'idleMs': idle.inMilliseconds,
    'last': last.millisecondsSinceEpoch,
  });

  /// Expired at the limit itself, not a moment after, as the old page decided.
  bool expired(DateTime now) => !(now.difference(last) < idle);

  Session touched(DateTime now) => Session(password, idle, now);
}
