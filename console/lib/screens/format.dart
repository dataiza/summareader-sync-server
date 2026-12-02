/// How long ago something was, in the roughest terms that are still true.
///
/// Minutes are the finest resolution the server records, so a seconds figure
/// here would be a precision the data does not have.
String ago(String stamp, {DateTime? now}) {
  if (stamp.isEmpty) return 'never synced';
  final when = DateTime.tryParse(stamp);
  if (when == null) return stamp;

  final since = (now ?? DateTime.now()).difference(when);
  if (since.inMinutes < 2) return 'just now';
  if (since.inHours < 1) return '${since.inMinutes} minutes ago';
  if (since.inHours < 48) return '${since.inHours} hours ago';
  return '${since.inDays} days ago';
}

/// Keeps the pane from saying "1 devices". Two words of English rather than a
/// pluralisation library, because these are the only nouns it counts.
String plural(num n, String noun) {
  if (n == 1) return '1 $noun';
  return '${n.round()} ${noun == 'entry' ? 'entries' : '${noun}s'}';
}

/// A byte count as the megabytes a person reads off a disk.
String megabytes(int bytes) => '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';

/// A moment as the hours and minutes of the local clock, which is all "as of"
/// needs: the counts it qualifies are at most a minute old.
String clock(DateTime when) {
  final local = when.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}';
}

/// The same value for a person to compare against what a device shows: upper
/// case, in pairs.
String displayFingerprint(String fingerprint) {
  final upper = fingerprint.toUpperCase();
  return [
    for (var i = 0; i + 1 < upper.length; i += 2) upper.substring(i, i + 2),
  ].join(':');
}

/// A library's short ID: the first eight characters of the server's id for
/// it, in two fours. Unique on one server, and what the app shows for the
/// same library, so the two can be matched by eye. Card 1201.
String shortId(String id) =>
    id.length < 8 ? id : '${id.substring(0, 4)}·${id.substring(4, 8)}';
