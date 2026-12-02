import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:summareader_sync_console/screens/pairing.dart';
import 'package:summareader_sync_console/screens/session.dart';
import 'package:summareader_sync_console/screens/version.dart';
import 'package:summareader_sync_console/screens/web_console.dart';

final _t = DateTime.fromMillisecondsSinceEpoch(1764500000000);

Map<String, dynamic> _wipe({
  bool running = false,
  bool done = false,
  int entries = 0,
  int blobs = 0,
  String? library,
}) => {
  'running': running,
  'done': done,
  'library': ?library,
  'entries_total': 4,
  'entries_removed': entries,
  'blobs_total': 1,
  'blobs_removed': blobs,
};

/// The server as the page sees it: answers by path, and only to the bearer
/// `good`.
class _Server {
  List<Map<String, dynamic>> devices = [
    {
      'id': 'd1',
      'label': 'Phone',
      'entries': 3,
      'last_seen': '2026-11-30T09:00:00Z',
    },
    {
      'id': 'd2',
      'label': 'Laptop',
      'entries': 1,
      'last_seen': '2026-11-30T09:30:00Z',
    },
  ];

  /// The libraries `/operator/devices` lists; one, so no heading, unless a
  /// test says otherwise.
  List<Map<String, dynamic>> libraryRows = [
    {'id': 'l1', 'label': 'Home', 'devices': 2, 'entries': 4, 'bytes': 2048},
  ];

  /// What `/operator/devices` does instead of answering: a status, or null
  /// for an unreachable server.
  int? devicesStatus = 200;

  /// One-time server codes `/operator/devices` says are unspent.
  int invites = 0;

  /// How many times `DELETE /operator/invites` was asked.
  int cancelledInvites = 0;

  (int, Map<String, dynamic>)? pairAnswer;

  /// Answers to `GET /operator/wipe`, in turn; the last one repeats.
  List<Map<String, dynamic>> wipes = [_wipe()];

  final posts = <(String, Object?)>[];

  /// The operator token; changing it makes every later request a 401.
  String password = 'good';

  /// Awaited before `/operator/devices` answers, when set, to hold a request
  /// in flight while the test presses again.
  Future<void>? hold;

  late final http.Client client = MockClient((request) async {
    if (request.url.path == '/operator/devices') await hold;
    if (request.headers['Authorization'] != 'Bearer $password') {
      return http.Response('{"error":"unauthorized"}', 401);
    }
    final path = request.url.path;
    if (request.method == 'POST' || request.method == 'DELETE') {
      posts.add((path, jsonDecode(request.body)));
    }
    if (request.method == 'DELETE' && path == '/operator/invites') {
      cancelledInvites++;
    }
    final (status, body) = switch ((request.method, path)) {
      ('GET', '/operator/pairing') => (
        200,
        <String, dynamic>{'fingerprint': 'ab' * 32},
      ),
      ('GET', '/operator/devices') => switch (devicesStatus) {
        null => throw http.ClientException('down'),
        200 => (
          200,
          <String, dynamic>{
            'devices': devices,
            'entries': 4,
            'bytes': 2048,
            'computed_at': '2026-11-30T10:00:00Z',
            'accounts': 1,
            'libraries': libraryRows,
            'invites': invites,
          },
        ),
        final other => (other, <String, dynamic>{}),
      },
      ('POST', '/operator/invites') => pairAnswer!,
      ('DELETE', '/operator/invites') => (200, <String, dynamic>{'ok': true}),
      ('POST', '/operator/remove') => (200, <String, dynamic>{}),
      ('POST', '/operator/wipe') => (202, _wipe(running: true)),
      ('DELETE', final library)
          when library.startsWith('/operator/libraries/') =>
        () {
          // Gone from the list from here on, as it is when the server ends.
          final id = library.split('/').last;
          libraryRows = [
            for (final row in libraryRows)
              if (row['id'] != id) row,
          ];
          return (202, _wipe(running: true, library: id));
        }(),
      ('GET', '/operator/wipe') => (
        200,
        wipes.length > 1 ? wipes.removeAt(0) : wipes.single,
      ),
      _ => (404, <String, dynamic>{}),
    };
    return http.Response.bytes(utf8.encode(jsonEncode(body)), status);
  });
}

class _Harness {
  _Harness(this.server, {this.stored});

  final _Server server;
  String? stored;
  final saves = <String?>[];
  var clock = _t;

  Widget get widget => MaterialApp(
    home: Scaffold(
      body: WebConsole(
        client: server.client,
        base: Uri.parse('https://sync.example:8099/'),
        load: () => stored,
        save: (value) {
          saves.add(value);
          stored = value;
        },
        now: () => clock,
      ),
    ),
  );
}

Future<_Harness> _open(
  WidgetTester tester, {
  _Server? server,
  String? stored,
}) async {
  // Tall enough that the wipe section is on screen without scrolling.
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final h = _Harness(server ?? _Server(), stored: stored);
  await tester.pumpWidget(h.widget);
  await tester.pump();
  // Unmounted before the test ends, so the page's timers are stopped.
  addTearDown(() => tester.pumpWidget(const SizedBox()));
  return h;
}

Future<void> _login(WidgetTester tester, String password) async {
  await tester.enterText(find.byType(TextField), password);
  await tester.tap(find.text('Continue'));
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('cancelling unused codes removes only the unseen ones', (
    tester,
  ) async {
    final server = _Server()
      ..devices = [
        {'id': 'seen', 'label': 'Phone', 'last_seen': '2026-11-30T09:00:00Z'},
        {'id': 'u1', 'label': 'A new device'},
        {'id': 'u2', 'label': 'A new device'},
        {'id': 'stopped', 'label': 'A new device', 'revoked': true},
      ];
    await _open(tester, server: server);
    await _login(tester, 'good');
    expect(find.text('2 codes shown but not used yet'), findsOneWidget);

    await tester.tap(find.text('Cancel unused codes'));
    await tester.pump();
    await tester.pump();

    final removed = [
      for (final (path, body) in server.posts)
        if (path == '/operator/remove') (body as Map)['device'],
    ];
    expect(removed, ['u1', 'u2']);
  });

  testWidgets('cancelling asks afresh and runs once at a time', (tester) async {
    final server = _Server()
      ..devices = [
        {'id': 'u1', 'label': 'A new device'},
        {'id': 'u2', 'label': 'A new device'},
      ];
    await _open(tester, server: server);
    await _login(tester, 'good');
    expect(find.text('2 codes shown but not used yet'), findsOneWidget);

    // A phone used u1 since the page last asked, and the removal is not one
    // that can be taken back.
    server.devices = [
      {'id': 'u1', 'label': 'Phone', 'last_seen': '2026-11-30T10:00:00Z'},
      {'id': 'u2', 'label': 'A new device'},
    ];
    final held = Completer<void>();
    server.hold = held.future;
    await tester.tap(find.text('Cancel unused codes'));
    await tester.pump();
    await tester.tap(find.text('Cancel unused codes'));
    await tester.pump();
    server.hold = null;
    held.complete();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final removed = [
      for (final (path, body) in server.posts)
        if (path == '/operator/remove') (body as Map)['device'],
    ];
    expect(removed, ['u2']);
  });

  testWidgets('the page lists each library by its name (card 1201)', (
    tester,
  ) async {
    final server = _Server()
      ..devices = [
        {
          'id': 'd1',
          'account': 'l1',
          'label': 'Phone',
          'last_seen': '2026-11-30T09:00:00Z',
        },
        {
          'id': 'd2',
          'account': 'l2',
          'label': 'Laptop',
          'last_seen': '2026-11-30T09:00:00Z',
        },
      ]
      ..libraryRows = [
        {
          'id': 'l1',
          'label': '<b>Home</b>',
          'devices': 1,
          'entries': 0,
          'bytes': 0,
        },
        {'id': 'l2', 'devices': 1, 'entries': 0, 'bytes': 0},
      ];
    await _open(tester, server: server);
    await _login(tester, 'good');
    // As text: a name is whatever somebody typed.
    expect(find.text('<b>Home</b>'), findsOneWidget);
    expect(find.text('Unnamed'), findsOneWidget);
    expect(find.text('Laptop'), findsNothing);
    await tester.tap(find.text('Unnamed'));
    await tester.pump();
    expect(find.text('Laptop'), findsOneWidget);
  });

  testWidgets('the login screen has the page\'s own header', (tester) async {
    await _open(tester);
    expect(find.text('SummaReader Sync Server'), findsOneWidget);
    expect(find.text(consoleVersion), findsOneWidget);
    expect(find.textContaining('Your own library'), findsOneWidget);
    double y(Finder f) => tester.getTopLeft(f).dy;
    expect(y(find.text(consoleVersion)), lessThan(y(find.byType(TextField))));
  });

  test('the tab is named with the version', () {
    expect(pageTitle, 'SummaReader Sync Server $consoleVersion');
  });

  testWidgets('the wrong password is refused and forgotten', (tester) async {
    final h = await _open(tester);
    await _login(tester, 'bad');
    expect(find.text('Wrong password.'), findsOneWidget);
    expect(h.saves.last, isNull);
  });

  testWidgets('the right one opens the page', (tester) async {
    final h = await _open(tester);
    await _login(tester, 'good');
    expect(find.text('Libraries'), findsOneWidget);
    expect(find.text('Phone'), findsOneWidget);
    expect(find.text('Laptop'), findsOneWidget);
    final kept = Session.decode(h.saves.last)!;
    expect(kept.password, 'good');
    expect(kept.idle, const Duration(minutes: 60));
  });

  testWidgets('a kept password within the idle limit opens without asking', (
    tester,
  ) async {
    await _open(
      tester,
      stored: Session(
        'good',
        const Duration(minutes: 60),
        _t.subtract(const Duration(minutes: 10)),
      ).encode(),
    );
    await tester.pump();
    expect(find.text('Continue'), findsNothing);
    expect(find.text('Phone'), findsOneWidget);
  });

  testWidgets('an expired one asks again', (tester) async {
    final h = await _open(
      tester,
      stored: Session(
        'good',
        const Duration(minutes: 60),
        _t.subtract(const Duration(minutes: 61)),
      ).encode(),
    );
    await tester.pump();
    expect(find.text('Continue'), findsOneWidget);
    expect(find.text('Phone'), findsNothing);
    expect(h.saves.last, isNull);
  });

  testWidgets('a 401 on any later request logs out', (tester) async {
    final server = _Server();
    final h = await _open(tester, server: server);
    await _login(tester, 'good');
    server.devicesStatus = 401;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text('Continue'), findsOneWidget);
    expect(h.saves.last, isNull);
  });

  testWidgets('an unreachable server keeps the list and does not log out', (
    tester,
  ) async {
    final server = _Server();
    final h = await _open(tester, server: server);
    await _login(tester, 'good');
    server.devicesStatus = null;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text('Phone'), findsOneWidget);
    expect(find.text('The server did not answer.'), findsOneWidget);
    expect(h.saves, isNot(contains(null)));
  });

  testWidgets('refreshing is not activity', (tester) async {
    final h = await _open(tester);
    await _login(tester, 'good');
    for (var i = 0; i < 3; i++) {
      h.clock = h.clock.add(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
    }
    expect(Session.decode(h.saves.last)!.last, _t);
  });

  testWidgets('a click is activity', (tester) async {
    final h = await _open(tester);
    await _login(tester, 'good');
    h.clock = _t.add(const Duration(minutes: 1));
    await tester.tap(find.text('Libraries'));
    expect(Session.decode(h.saves.last)!.last, h.clock);
  });

  testWidgets('a 401 behind Stop it logs out and leaves the login card', (
    tester,
  ) async {
    final server = _Server();
    final h = await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.tap(find.text('Stop').first);
    await tester.pump(const Duration(milliseconds: 300));
    // The token was changed while the dialog was open.
    server.password = 'changed';
    await tester.tap(find.text('Stop it'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Continue'), findsOneWidget);
    expect(h.saves.last, isNull);
  });

  testWidgets('a 401 behind Forget it logs out and leaves the login card', (
    tester,
  ) async {
    final server = _Server();
    final h = await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.tap(find.text('Remove').first);
    await tester.pump(const Duration(milliseconds: 300));
    // The token was changed while the dialog was open.
    server.password = 'changed';
    await tester.tap(find.text('Forget it'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Continue'), findsOneWidget);
    expect(h.saves.last, isNull);
  });

  testWidgets('idle logout happens with the tab open', (tester) async {
    final h = await _open(tester);
    await _login(tester, 'good');
    h.clock = _t.add(const Duration(minutes: 61));
    await tester.pump(const Duration(seconds: 30));
    await tester.pump();
    expect(find.text('Continue'), findsOneWidget);
    expect(h.saves.last, isNull);
  });

  testWidgets('pairing draws the server\'s code', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final payload = invitePayload(
      'https://sync.example:8099',
      'ABCDEFGH',
      fingerprint: 'ab' * 32,
    );
    final server = _Server()
      ..devices = []
      ..pairAnswer = (
        200,
        {
          'code': 'ABCDEFGH',
          'expires_at': '2026-12-01T10:15:00Z',
          'payload': payload,
          'qr_svg': '<svg/>',
          'fingerprint': 'ab' * 32,
        },
      );
    final h = await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.tap(find.text('Connect a library'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(server.posts.single.$1, '/operator/invites');
    expect(find.text('ABCD-EFGH'), findsOneWidget);
    // QrImageView keeps its data private, so the code is read where the same
    // value is copied: the button beside it.
    await tester.tap(find.text('Copy code'));
    await tester.pump();
    expect(copied.single, payload);
    await tester.pump(const Duration(seconds: 61));

    // Signed out with the code still on screen: the code goes too.
    h.clock = _t.add(const Duration(minutes: 61));
    await tester.pump(const Duration(seconds: 30));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Copy code'), findsNothing);
    expect(find.text('Continue'), findsOneWidget);
  });

  testWidgets('a 401 while pairing leaves no error behind', (tester) async {
    final server = _Server()..devices = [];
    await _open(tester, server: server);
    await _login(tester, 'good');
    server.password = 'changed';
    await tester.tap(find.text('Connect a library'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Continue'), findsOneWidget);
    server.password = 'good';
    await _login(tester, 'good');
    expect(find.text('unauthorized'), findsNothing);
  });

  testWidgets('a refused code is said', (tester) async {
    final server = _Server()
      ..pairAnswer = (500, {'error': 'could not make a code'});
    await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.tap(find.text('Connect a library'));
    await tester.pump();
    await tester.pump();
    expect(find.text('could not make a code'), findsOneWidget);
  });

  // Card 1199: unspent server codes are counted on a line of their own, and
  // Cancel unused codes cancels them with the unused device tokens.
  // Review fix: with none to cancel, nothing is asked, so a server that does
  // not serve the route does not fail every Cancel unused codes.
  testWidgets('no unspent server codes, no DELETE', (tester) async {
    final server = _Server()
      ..devices = [
        {'id': 'u1', 'label': 'A new device'},
      ];
    await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.tap(find.text('Cancel unused codes'));
    await tester.pump();
    await tester.pump();
    expect(server.cancelledInvites, 0);
    expect(find.textContaining('refused'), findsNothing);
  });

  testWidgets('unspent server codes are counted and cancelled', (tester) async {
    final server = _Server()..invites = 3;
    await _open(tester, server: server);
    await _login(tester, 'good');
    expect(find.text('3 server codes not used yet'), findsOneWidget);
    await tester.tap(find.text('Cancel unused codes'));
    await tester.pump();
    await tester.pump();
    expect(server.cancelledInvites, 1);
  });

  testWidgets('a wipe asks for the word, then follows the progress', (
    tester,
  ) async {
    final server = _Server()
      ..wipes = [
        _wipe(),
        _wipe(running: true, entries: 2),
        _wipe(done: true, entries: 4, blobs: 1),
      ];
    await _open(tester, server: server);
    await _login(tester, 'good');

    Future<void> answer(String word) async {
      await tester.tap(find.text('Delete synced data…'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(TextField),
        ),
        word,
      );
      await tester.tap(find.text('Delete'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    await answer('nope');
    expect(find.textContaining('Not deleted'), findsOneWidget);
    expect(server.posts.where((p) => p.$1 == '/operator/wipe'), isEmpty);

    await answer('delete');
    expect(server.posts.last.$1, '/operator/wipe');
    expect(server.posts.last.$2, {'confirm': 'delete'});
    expect(
      find.text('Deleted 2 of 4 entries, 0 of 1 picture.'),
      findsOneWidget,
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.text('Deleted 4 entries and 1 picture.'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('a wipe already running is followed on entry', (tester) async {
    final server = _Server()..wipes = [_wipe(running: true, entries: 1)];
    await _open(tester, server: server);
    await _login(tester, 'good');
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  group('deleting one library (card 1203)', () {
    _Server withTwo() => _Server()
      ..devices = [
        {
          'id': 'd1',
          'account': 'w0rk1234abcdefg',
          'label': 'Phone',
          'last_seen': '2026-11-30T09:00:00Z',
        },
      ]
      ..libraryRows = [
        {'id': 'w0rk1234abcdefg', 'label': 'Work', 'devices': 1},
        {'id': 'h0me5678abcdefg', 'label': 'Home'},
      ];

    Future<void> answer(WidgetTester tester, String typed) async {
      await tester.tap(find.text('Delete this library from the server…'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(TextField),
        ),
        typed,
      );
      await tester.tap(find.text('Delete'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('it wants the library\'s short ID, then follows', (
      tester,
    ) async {
      // One look each for the two sections on entry, then the deletion.
      final server = withTwo()
        ..wipes = [
          _wipe(),
          _wipe(),
          _wipe(running: true, entries: 2, library: 'w0rk1234abcdefg'),
          _wipe(done: true, entries: 4, blobs: 1, library: 'w0rk1234abcdefg'),
        ];
      await _open(tester, server: server);
      await _login(tester, 'good');
      await tester.tap(find.text('Work'));
      await tester.pump();
      expect(find.text('Delete this library from the server…'), findsOneWidget);

      // Not delete, and not another library's ID.
      for (final wrong in ['delete', 'h0me·5678']) {
        await answer(tester, wrong);
        expect(find.textContaining('Not deleted'), findsOneWidget);
      }
      expect(
        server.posts.where((p) => p.$1.startsWith('/operator/libraries/')),
        isEmpty,
      );

      await answer(tester, 'w0rk·1234');
      expect(server.posts.last.$1, '/operator/libraries/w0rk1234abcdefg');
      expect(server.posts.last.$2, {'confirm': 'w0rk·1234'});
      expect(
        find.text('Deleted 2 of 4 entries, 0 of 1 picture.'),
        findsOneWidget,
      );
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      // The view closes with the library; the list says what went.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump();
      expect(find.text('Libraries'), findsOneWidget);
      expect(find.text('Deleted Work (4 entries).'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget);
    });

    testWidgets('the whole-server section does not follow a library\'s', (
      tester,
    ) async {
      final server = withTwo()
        ..wipes = [_wipe(running: true, library: 'w0rk1234abcdefg')];
      await _open(tester, server: server);
      await _login(tester, 'good');
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('Work'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });
  });
}
