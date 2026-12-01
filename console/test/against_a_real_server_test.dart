import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/service.dart';

/// The one test that runs a server.
///
/// Everything else here is pure: strings in, strings out. This is the part
/// that cannot be checked that way — the console reads its numbers out of the
/// server's own HTTP endpoints, authorised by a token it minted and wrote into
/// the config file the server is started from, and that only works while four
/// things agree: the file's keys, the endpoints' paths, the bearer scheme and
/// the metric names. Nothing else would notice if one of them changed. The pane would go
/// on showing zero devices for ever, which reads exactly like a server nobody
/// has paired with.
///
/// Runs only when SUMMAREADER_SYNC_BIN names a server binary, and is skipped
/// otherwise:
///
///     go build -o /tmp/summareader-sync .
///     SUMMAREADER_SYNC_BIN=/tmp/summareader-sync flutter test
///
/// Named rather than searched for, because the binaries lying around a
/// checkout — the one run.sh builds, the ones in dist/ — are whatever age
/// they happen to be, and a suite that goes red because somebody has a
/// three-week-old build in their working tree teaches everyone to ignore it.
void main() {
  test('the console reads the counts out of a server it started', () async {
    final exe = _serverBinary();
    if (exe == null) {
      markTestSkipped('SUMMAREADER_SYNC_BIN names no server binary');
      return;
    }

    final dir = Directory.systemTemp.createTempSync('console-server');
    addTearDown(() => dir.deleteSync(recursive: true));

    // The config file somewhere else than the database, which is how a
    // window whose library was moved runs it: the file's `dir` says where.
    final conf = Directory.systemTemp.createTempSync('console-server-conf');
    addTearDown(() => conf.deleteSync(recursive: true));

    final server = SyncServer(
      exe: exe,
      dir: dir.path,
      configDir: conf.path,
      tokens: const Tokens(
        metrics: 'a-token-nothing-else-knows',
        operator: 'and-another-nobody-knows',
      ),
      // A port unlikely to be the one a developer has a real server on.
      addr: '127.0.0.1:8123',
      // Never systemd here: this test owns the process it started, and a unit
      // installed on the machine running the suite must not be touched by it.
      managedBy: () => false,
    );

    await server.start();
    addTearDown(server.stop);
    final overview = await _eventually(server.overview);

    expect(overview, isNotNull, reason: 'the server never answered /overview');
    // Card 713: the server made its certificate on first start, and the
    // answer above came over https pinned to it — a plain request to a
    // server that is TLS-only is refused, so there was no other way in.
    expect(server.fingerprint, isNotNull);
    expect(overview!['devices'], isEmpty);

    final metrics = await server.metrics();
    expect(metrics, isNotNull, reason: '/metrics refused the minted token');
    expect(gauge(metrics!, 'summareader_server_devices'), 0);

    // The first library comes from a server code, spent as a device spends
    // it: no bearer, and the code. Card 1199.
    final (_, issued) = await server.invite();
    expect(issued?['code'], isA<String>());
    final client = IOClient(pinnedClient(server.fingerprint));
    addTearDown(client.close);
    final spent = await client.post(
      Uri.parse('https://127.0.0.1:8123/accounts'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'invite': issued!['code'], 'label': 'Phone'}),
    );
    expect(spent.statusCode, 200, reason: spent.body);
    final device = jsonDecode(spent.body) as Map<String, dynamic>;
    final deviceId = device['device_id'] as String;
    expect(device['token'], isNotEmpty);

    final after = await _eventually(server.overview);
    expect(after!['devices'], hasLength(1));
    expect(
      (after['devices'] as List<dynamic>).first,
      containsPair('account', device['account_id']),
    );

    // 716: the operator controls answer the operator token, and the metrics
    // token — the one a scraper may be given — is refused them.
    expect(await server.rename(deviceId, 'Renamed'), isNull);
    final scraper = SyncServer(
      exe: exe,
      dir: dir.path,
      tokens: const Tokens(
        metrics: 'a-token-nothing-else-knows',
        operator: 'a-token-nothing-else-knows',
      ),
      addr: '127.0.0.1:8123',
      managedBy: () => false,
    );
    expect(await scraper.rename(deviceId, 'Hijacked'), isNotNull);
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// Retries until the server is listening. PocketBase runs its migrations
/// first, which on an empty directory is a second or two — a single request
/// straight after start would be testing how fast this machine is.
Future<T?> _eventually<T>(Future<T?> Function() ask) async {
  for (var attempt = 0; attempt < 30; attempt++) {
    final answer = await ask();
    if (answer != null) return answer;
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return null;
}

String? _serverBinary() {
  final named = Platform.environment['SUMMAREADER_SYNC_BIN'] ?? '';
  if (named.isEmpty || !File(named).existsSync()) return null;
  return File(named).absolute.path;
}
