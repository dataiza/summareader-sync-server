import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // The same screens are compiled for the browser, where dart:io and the
  // desktop shell do not exist, so a stray import would break only that build.
  test('screens are web-safe', () {
    final files = Directory('lib/screens')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();
    expect(files, isNotEmpty);

    final banned = [
      RegExp(r"^import 'dart:(io|ffi|isolate)"),
      RegExp(r"^import '\.\./src/"),
      RegExp(r'package:summareader_sync_console/src/'),
    ];
    final offenders = [
      for (final f in files)
        for (final line in f.readAsLinesSync())
          if (banned.any((b) => b.hasMatch(line))) '${f.path}: $line',
    ];
    expect(offenders, isEmpty);
  });
}
