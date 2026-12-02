import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:summareader_sync_console/screens/focusable.dart';
import 'package:summareader_sync_console/screens/wipe_section.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:summareader_ui/summareader_ui.dart';
import 'package:summareader_sync_console/screens/addresses.dart';
import 'package:summareader_sync_console/src/lan.dart';
import 'package:summareader_sync_console/src/config.dart';
import 'package:summareader_sync_console/src/console_screen.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/src/first_run.dart';
import 'package:summareader_sync_console/screens/format.dart';
import 'package:summareader_sync_console/screens/pairing.dart';
import 'package:summareader_sync_console/screens/pairing_dialogs.dart';
import 'package:summareader_sync_console/screens/api.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/service.dart';

void main() {
  _theTwoPages();
  _leavingAField();
  _whereThingsAre();
  _theFirstRun();
  _changingTheDirectory();
  _deviceControls();
  _librariesAreListed();
  _startingWithTheWindow();
  _serverIssuedCode();
  _polling();
  _enterPresses();

  test('the container unit passes the bind in as two variables', () {
    final unit = renderUnit(
      const ServiceConfig(
        exe: '/home/you/.local/bin/summareader-sync',
        addr: '10.10.20.1:9000',
        dir: '/home/you/pb_data',
        tokens: Tokens(metrics: 'sesame', operator: 'open'),
        compose: '/home/you/src/sync/docker-compose.yml',
        uid: 1000,
        gid: 1000,
      ),
    );

    // A container's own port is fixed by the image and only the mapping moves,
    // so the bind chosen in the console reaches compose as variables.
    for (final want in [
      'ExecStart=docker compose -f /home/you/src/sync/docker-compose.yml up',
      'ExecStop=docker compose -f /home/you/src/sync/docker-compose.yml down',
      'Environment="SYNC_BIND=10.10.20.1"',
      'Environment="SYNC_PORT=9000"',
      'Environment="SYNC_UID=1000"',
      'Environment="SUMMAREADER_METRICS_TOKEN=sesame"',
      'WorkingDirectory=/home/you/src/sync',
    ]) {
      expect(unit, contains(want));
    }

    // ProtectSystem=strict on the Docker path is a unit that cannot reach the
    // socket it needs. The image confines itself; this would only break it.
    expect(unit, isNot(contains('ProtectSystem')));

    // What the console reads back on the next launch, so it reopens on the
    // server that is actually running rather than on its own defaults.
    expect(serviceBindIn(unit), '10.10.20.1:9000');
  });

  // A console that mints a fresh token per window reports zero devices against
  // a server full of them, which reads exactly like a server nobody has paired
  // with. So the token is read back out of the unit that is already installed.
  test('the tokens are read out of an installed unit, not minted again', () {
    // As a console before 3.4 wrote it, with the tokens in the unit.
    const unit =
        'Environment="SUMMAREADER_METRICS_TOKEN=the-one-it-has"\n'
        'Environment="SUMMAREADER_OPERATOR_TOKEN=and-the-other"\n'
        'ExecStart=/bin/summareader-sync serve --http=127.0.0.1:8099 '
        '--dir=/data\n';

    final tokens = resolveTokens(const {}, unit);
    expect(tokens.metrics, 'the-one-it-has');
    expect(tokens.operator, 'and-the-other');
    expect(serviceBindIn(unit), '127.0.0.1:8099');
    // Two calls to the minter never agree, which is why reading matters.
    expect(newToken(), isNot(newToken()));
  });

  // 716: a scraper handed the metrics token must not be able to enrol a
  // device, so the console's two are never one value.
  test('a console with nothing installed mints two different tokens', () {
    final tokens = resolveTokens(const {}, '');
    expect(tokens.metrics, isNotEmpty);
    expect(tokens.operator, isNotEmpty);
    expect(tokens.metrics, isNot(tokens.operator));
  });

  // The file is what the server reads, so a token there is the one to hold.
  test("the config file's metrics token wins over the unit's", () {
    const installed =
        'Environment="SUMMAREADER_METRICS_TOKEN=old"\n'
        'Environment="SUMMAREADER_OPERATOR_TOKEN=op"\n';
    final tokens = resolveTokens(const {'metrics_token': ' mine '}, installed);

    expect(tokens.metrics, 'mine');
    expect(tokens.operator, 'op');
  });

  test('the unit is written readable by its owner alone', () async {
    final home = Directory.systemTemp.createTempSync('console-mode');
    addTearDown(() => home.deleteSync(recursive: true));

    // Over a file an older console left readable by everybody, too.
    final file = File('${home.path}/$unitName')..writeAsStringSync('old');
    await Process.run('chmod', ['644', file.path]);

    await writePrivate(file, 'Environment="SUMMAREADER_OPERATOR_TOKEN=x"\n');

    expect(file.statSync().mode & 0x1ff, 0x180, reason: 'want 0600');
    expect(file.readAsStringSync(), contains('OPERATOR_TOKEN=x'));
    expect(File('${file.path}.tmp').existsSync(), isFalse);
  });

  // Card 1011. An AppImage console finds its server in the image's mount,
  // which is gone once the console closes. A unit rewritten with that path is
  // a service that does not come back at the next login.
  group('the binary a rewritten unit runs', () {
    const installed = '/home/u/.local/bin/summareader-sync';
    const mounted = '/tmp/.mount_x/usr/bin/summareader-sync';
    String unitFor(String exe) =>
        'ExecStart=$exe serve --config=/home/u/pb_data/summareader-sync.json\n';

    test('an AppImage console keeps the one the unit names', () {
      final exe = unitServer(
        console: mounted,
        unit: unitFor(installed),
        image: true,
        outside: const [],
        exists: (path) => path == installed || path == mounted,
      );

      expect(exe, installed);
    });

    test('a mount path an older console wrote is not kept', () {
      const stale = '/tmp/.mount_old/usr/bin/summareader-sync';
      const onPath = '/usr/local/bin/summareader-sync';
      bool exists(String path) => path == onPath || path == mounted;

      expect(
        unitServer(
          console: mounted,
          unit: unitFor(stale),
          image: true,
          outside: const [onPath, installed],
          exists: exists,
        ),
        onPath,
      );
      // Nothing outside the image: no path rather than the mount.
      expect(
        unitServer(
          console: mounted,
          unit: unitFor(stale),
          image: true,
          outside: const [installed],
          exists: exists,
        ),
        isNull,
      );
    });

    test('a console that is not an AppImage writes its own', () {
      expect(
        unitServer(
          console: '/opt/sync/summareader-sync',
          unit: unitFor(installed),
          image: false,
          outside: const [],
          exists: (_) => true,
        ),
        '/opt/sync/summareader-sync',
      );
    });
  });

  // The exact bytes the QR carries, because they are a contract with the app.
  //
  // A renamed field or a stray one shows up nowhere on this side: the code
  // still draws, still scans, and the phone quietly refuses it. And the
  // missing key is the point — the app's own pairing code carries the
  // library key, this one must not, because the server has never had it.
  // Card 1199: an address, a fingerprint and a one-time code — never a token,
  // never a key. The server's own payload (invites.go) is the same bytes.
  test('the pairing code carries the address and the server code only', () {
    final payload = invitePayload('https://192.168.1.24:8099', 'ABCDEFGH');

    expect(
      payload,
      '{"version":3,"server":"https://192.168.1.24:8099",'
      '"invite":"ABCDEFGH"}',
    );
    expect(
      invitePayload('https://h:1', 'ABCDEFGH', fingerprint: 'ab'),
      '{"version":3,"server":"https://h:1","invite":"ABCDEFGH",'
      '"server_fingerprint":"ab"}',
    );
    expect(payload, isNot(contains('token')));
    expect(payload, isNot(contains('key')));
    expect(groupedInvite('ABCDEFGH'), 'ABCD-EFGH');
  });

  // A machine with Docker on it holds several private addresses and only some
  // of them lead anywhere a phone can follow. Ordered against a written-down
  // list rather than against whatever this machine happens to have plugged in,
  // which is a different list on every machine that runs this.
  test('the virtual interfaces are offered last', () {
    final ordered = orderLanAddrs(const [
      LanAddr('172.18.0.1', 'br-27ee9d724738'),
      LanAddr('172.17.0.1', 'docker0'),
      LanAddr('10.10.20.1', 'enp7s0'),
      LanAddr('192.168.122.1', 'virbr0'),
      LanAddr('10.30.0.100', 'enp5s0f0'),
      LanAddr('192.168.1.24', 'wlan0'),
      LanAddr('172.20.0.2', 'veth7f21a3c'),
      LanAddr('10.96.0.1', 'k8s-mgmt'),
      LanAddr('10.42.0.1', 'cni0'),
      LanAddr('10.244.0.0', 'flannel.1'),
      LanAddr('192.168.5.1', 'cali4f2a9e1b'),
    ]);

    expect(ordered.map((a) => a.iface), [
      'enp7s0',
      'enp5s0f0',
      'wlan0',
      'br-27ee9d724738',
      'docker0',
      'virbr0',
      'veth7f21a3c',
      'k8s-mgmt',
      'cni0',
      'flannel.1',
      'cali4f2a9e1b',
    ]);

    // The address is what goes in the code; the interface is only how the
    // person tells them apart, so both have to reach the dialog.
    expect(ordered.first.toString(), '10.10.20.1 (enp7s0)');
  });

  // A code is only worth drawing at an address the scanning phone can open,
  // and the console's own default is the one address it cannot.
  test('the code address is never loopback', () {
    const lan = [LanAddr('192.168.1.24', 'wlan0')];

    for (final addr in ['127.0.0.1:8099', '0.0.0.0:8099', '[::]:8099']) {
      expect(reachableUrl(addr, lan), 'http://192.168.1.24:8099');
    }
    // Nothing to reach it by is said out loud rather than guessed at.
    expect(reachableUrl('127.0.0.1:8099', const []), '');

    // An address someone chose is left alone: they know where they put it.
    expect(reachableUrl('192.168.1.24:8099', lan), 'http://192.168.1.24:8099');
    expect(reachableUrl('sync.example:8099', lan), 'http://sync.example:8099');

    // Loopback is the whole 127/8 block and ::1, not just 127.0.0.1.
    expect(reachableUrl('127.5.0.1:8099', lan), 'http://${lan.first.ip}:8099');
    expect(reachableUrl('[::1]:8099', lan), 'http://${lan.first.ip}:8099');
    // A hostname is kept as it is, even one that would resolve to loopback.
    expect(pairingHosts('localhost:8099', lan).first.ip, 'localhost');
  });

  // The browser has no resolver, so these read literal addresses only.
  test('loopback and unspecified hosts are told apart by literal', () {
    for (final h in ['127.0.0.1', '127.5.0.1', '::1']) {
      expect(isLoopbackHost(h), isTrue, reason: h);
      expect(isUnspecifiedHost(h), isFalse, reason: h);
    }
    for (final h in ['0.0.0.0', '::']) {
      expect(isUnspecifiedHost(h), isTrue, reason: h);
      expect(isLoopbackHost(h), isFalse, reason: h);
    }
    for (final h in ['localhost', 'sync.example', '192.168.1.24']) {
      expect(isLoopbackHost(h), isFalse, reason: h);
      expect(isUnspecifiedHost(h), isFalse, reason: h);
    }
  });

  // An address someone typed is a decision, and the dialog opens on it rather
  // than on whatever this machine's first interface happens to be.
  test('the chosen bind address is offered first', () {
    const lan = [LanAddr('192.168.1.24', 'wlan0'), LanAddr('10.0.0.5', 'eth0')];

    expect(pairingHosts('10.30.0.100:8099', lan).first.ip, '10.30.0.100');
    expect(pairingHosts('sync.example:8099', lan).first.ip, 'sync.example');
    for (final addr in ['127.0.0.1:8099', '0.0.0.0:8099', '[::]:8099']) {
      expect(pairingHosts(addr, lan), lan);
    }
  });

  // Loopback and everything are decisions rather than addresses, so they are
  // offered even though no interface answers to them — and an address already
  // in use survives the list not containing it.
  test('the address menu offers both decisions and keeps an unknown bind', () {
    const lan = [LanAddr('192.168.1.24', 'wlan0')];

    expect(bindHosts('127.0.0.1', lan).map((h) => h.ip).take(2), [
      '127.0.0.1',
      '0.0.0.0',
    ]);
    expect(bindHosts('sync.example', lan).first.ip, 'sync.example');

    expect(splitBind('10.10.20.1:8099'), ('10.10.20.1', '8099'));
    expect(splitBind('[::1]:8099'), ('::1', '8099'));
  });

  // The two ways a bridge address can be spelled, and the one that is not
  // private at all: 172.16-31 is the block, 172.32 is somebody's server.
  test('only private addresses are offered to a phone', () {
    expect(privateV4(InternetAddress('10.1.2.3')), isTrue);
    expect(privateV4(InternetAddress('172.16.0.1')), isTrue);
    expect(privateV4(InternetAddress('172.31.255.1')), isTrue);
    expect(privateV4(InternetAddress('172.32.0.1')), isFalse);
    expect(privateV4(InternetAddress('8.8.8.8')), isFalse);
  });

  // Card 1199: one button, whatever the server holds. A device makes its own
  // library with the code; the window no longer makes one for it.
  testWidgets('the add button wants a running server', (tester) async {
    Future<void> show(bool running) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleView(
            state: ConsoleState(
              dir: '/d',
              addr: '127.0.0.1:8099',
              running: running,
              serverBinary: '/bin/summareader-sync',
            ),
            onPair: () {},
          ),
        ),
      ),
    );
    PillButton button() => tester.widget<PillButton>(
      find.widgetWithText(PillButton, 'Connect a library'),
    );

    await show(false);
    expect(button().onTap, isNull);
    expect(find.text('Start the server to connect a library.'), findsOneWidget);

    await show(true);
    expect(button().onTap, isNotNull);
    expect(find.text('Start the server to connect a library.'), findsNothing);
  });

  group('the web page address', () {
    test('the web page address is https on the bind host', () {
      expect(
        webPageUrl(addr: '127.0.0.1:8099', fingerprint: 'ab', lan: []),
        'https://127.0.0.1:8099/',
      );
    });

    test('0.0.0.0 gives a LAN address', () {
      expect(
        webPageUrl(addr: '0.0.0.0:8099', fingerprint: 'ab', lan: ['10.0.0.5']),
        'https://10.0.0.5:8099/',
      );
      expect(
        webPageUrl(addr: '0.0.0.0:8099', fingerprint: 'ab', lan: []),
        'https://127.0.0.1:8099/',
      );
    });

    test('no certificate, no web page', () {
      expect(
        webPageUrl(addr: '127.0.0.1:8099', fingerprint: null, lan: []),
        isNull,
      );
    });

    test("a system service's link wins", () {
      expect(
        webPageUrl(
          addr: '127.0.0.1:8099',
          fingerprint: null,
          lan: [],
          link: 'https://nas:8099',
        ),
        'https://nas:8099/',
      );
    });

    for (final system in [false, true]) {
      testWidgets('the buttons sit on How it is reached (system: $system)', (
        tester,
      ) async {
        Future<void> pump({required bool on}) async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ConsoleView(
                  key: ValueKey(on),
                  state: const ConsoleState(
                    dir: '/data',
                    addr: '127.0.0.1:8099',
                    password: 'abc',
                  ),
                  onCopyPassword: () {},
                  onCopyWebPage: on ? () {} : null,
                  onOpenWebPage: on ? () {} : null,
                  systemSettings: system ? const SizedBox() : null,
                ),
              ),
            ),
          );
          await tester.tap(find.text('Configuration'));
          await tester.pumpAndSettle();
        }

        await pump(on: true);
        expect(find.text('Copy web page address'), findsOneWidget);
        expect(find.text('Open web page'), findsOneWidget);
        await pump(on: false);
        expect(find.text('Copy web page address'), findsNothing);
        expect(find.text('Open web page'), findsNothing);
      });
    }
  });

  // Docker and cluster bridges made the row a wall of chips nobody binds to.
  testWidgets('Bind address shows the usual choices, the rest on request', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleView(
            state: ConsoleState(
              dir: '/data',
              addr: '0.0.0.0:8099',
              hosts: bindHosts('0.0.0.0', const [
                LanAddr('10.10.20.1', 'enp7s0'),
                LanAddr('10.30.0.100', 'enp5s0f0'),
                LanAddr('172.17.0.1', 'docker0'),
              ]),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Configuration'));
    await tester.pumpAndSettle();

    for (final shown in ['127.0.0.1', '0.0.0.0', '10.10.20.1 (enp7s0)']) {
      expect(find.text(shown), findsOneWidget);
    }
    expect(find.text('10.30.0.100 (enp5s0f0)'), findsNothing);
    expect(find.text('172.17.0.1 (docker0)'), findsNothing);

    await tester.tap(find.text('Other addresses'));
    await tester.pump();
    expect(find.text('10.30.0.100 (enp5s0f0)'), findsOneWidget);
    expect(find.text('172.17.0.1 (docker0)'), findsOneWidget);
    expect(find.text('Other addresses'), findsNothing);

    await tester.ensureVisible(find.text('Fewer addresses'));
    await tester.tap(find.text('Fewer addresses'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('10.30.0.100 (enp5s0f0)'), findsNothing);
    expect(find.text('172.17.0.1 (docker0)'), findsNothing);
    expect(find.text('Fewer addresses'), findsNothing);
    expect(find.text('Other addresses'), findsOneWidget);
  });

  test('the window offers Delete synced data for its own server', () {
    Uri? own(bool running, String? fp, [String addr = '127.0.0.1:8099']) =>
        ownServerUri(running: running, fingerprint: fp, addr: addr);
    expect(own(true, 'ab').toString(), 'https://127.0.0.1:8099');
    // Bound to every interface is not an address to ask on.
    expect(
      own(true, 'ab', '0.0.0.0:8099').toString(),
      'https://127.0.0.1:8099',
    );
    // Operator routes 404 over plain http, and nothing answers when stopped.
    expect(own(false, 'ab'), isNull);
    expect(own(true, null), isNull);
  });

  Future<List<String>> pumpWipe(
    WidgetTester tester, {
    bool system = false,
    bool own = false,
    Future<void> Function()? done,
  }) async {
    final seen = <String>[];
    ServerApi api(String base) => ServerApi(
      MockClient((request) async {
        seen.add('${request.method} ${request.url.host} ${request.url.path}');
        final body = request.method == 'POST'
            ? {'running': true}
            : {'running': false, 'done': true};
        return http.Response(
          jsonEncode(body),
          request.method == 'POST' ? 202 : 200,
        );
      }),
      Uri.parse(base),
      't',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: wipeFooter(
            system: system ? api('https://system.example:8099') : null,
            own: own ? api('https://127.0.0.1:8099') : null,
            done: done ?? () async {},
          ),
        ),
      ),
    );
    await tester.pump();
    return seen;
  }

  testWidgets('no api, no Delete synced data', (tester) async {
    expect(wipeFooter(done: () async {}), isNull);
  });

  test('a library\'s view deletes that library alone (card 1203)', () {
    final api = ServerApi(http.Client(), Uri.parse('https://h'), 't');
    const library = ServerLibrary(id: 'w0rk1234abcdefg');
    final section = wipeFooter(own: api, done: () async {}, library: library);
    expect((section! as WipeSection).library, library);
    expect(section.key, isNot(wipeFooter(own: api, done: () async {})!.key));
  });

  testWidgets('a system service\'s wipe goes to its link', (tester) async {
    final seen = await pumpWipe(tester, system: true, own: true);
    expect(seen, ['GET system.example /operator/wipe']);
  });

  testWidgets('after a wipe the window reads the server again at once', (
    tester,
  ) async {
    var refreshed = 0;
    final seen = await pumpWipe(
      tester,
      own: true,
      done: () async => refreshed++,
    );
    expect(find.byType(WipeSection), findsOneWidget);
    expect(seen, ['GET 127.0.0.1 /operator/wipe']);
    await tester.tap(find.text('Delete synced data…'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byType(TextField),
      ),
      'delete',
    );
    await tester.tap(find.text('Delete'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(seen.first, 'GET 127.0.0.1 /operator/wipe');
    expect(seen, contains('POST 127.0.0.1 /operator/wipe'));
    expect(refreshed, 1, reason: 'no waiting for the next poll');
  });

  group('the delete dialog from the keyboard', () {
    // [pushed] puts the section on a route above another, as the web page
    // does, so a pop too many shows as the section going away.
    Future<List<String>> open(
      WidgetTester tester,
      String word, {
      bool pushed = false,
    }) async {
      final seen = await pumpWipe(tester, own: true);
      if (pushed) {
        final section = tester.widget<WipeSection>(find.byType(WipeSection));
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(body: section),
                  ),
                ),
                child: const Text('go'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('go'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Delete synced data…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(TextField),
        ),
        word,
      );
      return seen;
    }

    testWidgets('Enter after delete submits', (tester) async {
      final seen = await open(tester, 'delete');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(seen, contains('POST 127.0.0.1 /operator/wipe'));
    });

    testWidgets('Tab reaches Delete and Enter presses it', (tester) async {
      final seen = await open(tester, 'delete');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focus = FocusManager.instance.primaryFocus!;
      expect(
        focus.context!.findAncestorWidgetOfExactType<FocusableActionDetector>(),
        isNotNull,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(seen, contains('POST 127.0.0.1 /operator/wipe'));
    });

    testWidgets('Escape closes without a wipe or a message', (tester) async {
      final seen = await open(tester, 'delete');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(seen, isNot(contains('POST 127.0.0.1 /operator/wipe')));
      expect(find.textContaining('Not deleted'), findsNothing);
      expect(find.textContaining('Deleting'), findsNothing);
    });

    testWidgets('Enter twice sends one wipe and keeps the screen', (
      tester,
    ) async {
      final seen = await open(tester, 'delete', pushed: true);
      // Straight at the handler: a key repeat can land before the field
      // has lost its connection, and the test input drops it once it has.
      final submit = tester
          .widget<TextField>(find.byType(TextField))
          .onSubmitted!;
      submit('delete');
      submit('delete');
      await tester.pumpAndSettle();
      expect(seen.where((e) => e.startsWith('POST')), hasLength(1));
      expect(find.byType(WipeSection), findsOneWidget);
    });

    testWidgets('Enter with another word does not wipe', (tester) async {
      final seen = await open(tester, 'nope');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(seen, isNot(contains('POST 127.0.0.1 /operator/wipe')));
      expect(find.textContaining('Not deleted'), findsOneWidget);
    });
  });

  // Who owns the server, said in the one place that decides it. With a unit
  // installed the console drives systemctl and never starts a child of its
  // own: two processes writing one SQLite file is how a sync server corrupts
  // itself, and neither of them would notice.
  test('a unit on disk makes systemd the owner', () async {
    final home = Directory.systemTemp.createTempSync('console-unit');
    addTearDown(() => home.deleteSync(recursive: true));

    expect(serviceInstalled(home.path), isFalse);
    File(unitPath(home.path))
      ..createSync(recursive: true)
      ..writeAsStringSync('[Unit]\n');
    expect(serviceInstalled(home.path), isTrue);
    // Where systemd looks, and nowhere else.
    expect(unitPath(home.path), '${home.path}/systemd/user/$unitName');

    final server = SyncServer(
      // Deliberately without a binary: with a unit installed, Start must go
      // to systemctl and must never reach for one. Two processes writing one
      // SQLite file is how a sync server corrupts itself.
      exe: null,
      dir: '/data',
      tokens: const Tokens(metrics: 'sesame', operator: 'open'),
      addr: '127.0.0.1:8099',
      managedBy: () => serviceInstalled(home.path),
    );
    expect(server.managed, isTrue);
    await expectLater(
      server.start(),
      throwsA(
        predicate<Object>((e) => !'$e'.contains('No summareader-sync binary')),
      ),
    );
  });

  test('the counts come out of the Prometheus text', () {
    const text =
        '# HELP summareader_server_devices Devices\n'
        'summareader_server_devices 3\n'
        'summareader_server_log_entries 1284\n';

    expect(gauge(text, 'summareader_server_devices'), 3);
    expect(gauge(text, 'summareader_server_log_entries'), 1284);
    expect(gauge(text, 'summareader_server_nothing'), 0);
  });

  test('the counts read as English', () {
    expect(plural(1, 'device'), '1 device');
    expect(plural(3, 'device'), '3 devices');
    expect(plural(1, 'entry'), '1 entry');
    expect(plural(0, 'entry'), '0 entries');

    final now = DateTime.parse('2026-08-19T12:00:00Z');
    expect(ago('', now: now), 'never synced');
    expect(ago('2026-08-19T11:59:00Z', now: now), 'just now');
    expect(ago('2026-08-19T11:30:00Z', now: now), '30 minutes ago');
    expect(ago('2026-08-19T09:00:00Z', now: now), '3 hours ago');
    expect(ago('2026-08-10T12:00:00Z', now: now), '9 days ago');
  });

  // A device with no label is still a device, and a revoked one is still
  // somebody's — leaving either off the list hides the two cases worth seeing.
  test('the device list shows the unlabelled and the revoked', () {
    const state = ConsoleState(
      dir: '/data',
      addr: '127.0.0.1:8099',
      running: true,
      serverBinary: '/bin/summareader-sync',
      paired: [
        PairedDevice(id: 'k7d', entries: 0),
        PairedDevice(id: 'x1', label: 'Old laptop', revoked: true, entries: 4),
      ],
    );

    expect(state.statusLine, 'Running on http://127.0.0.1:8099');
    expect(state.paired.first.label, isEmpty);
    expect(state.countsLine, '0 devices · 0 entries · 0.0 MB');
  });

  // Card 1004: which build each device runs, under its name; nothing at all
  // for a device that has not said.
  testWidgets('a device row names the build it runs', (tester) async {
    final phone = PairedDevice.fromJson({
      'id': 'p1',
      'label': 'Pixel 8',
      'last_seen': '2026-12-01T10:00:00Z',
      'client': 'SummaReader 0.137.2 · Android · premium',
    });
    expect(phone.client, 'SummaReader 0.137.2 · Android · premium');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleView(
            state: ConsoleState(
              dir: '/data',
              addr: '127.0.0.1:8099',
              running: true,
              serverBinary: '/bin/summareader-sync',
              paired: [
                phone,
                const PairedDevice(
                  id: 'k7d',
                  label: 'Laptop',
                  lastSeen: '2026-12-01T10:00:00Z',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    expect(
      find.text('SummaReader 0.137.2 · Android · premium'),
      findsOneWidget,
    );
    expect(find.textContaining('SummaReader 0.'), findsOneWidget);
  });

  // Card 713: the fingerprint is what somebody compares against the question
  // a device asks on first contact, so the window shows it where the address
  // is.
  testWidgets('the window shows the fingerprint and says https', (
    tester,
  ) async {
    const fingerprint =
        'f32b2c8bd7968e71a17942945566c256da5c3603e57f3ab6f4c288efc57c50ae';
    const state = ConsoleState(
      dir: '/data',
      addr: '10.10.20.1:8099',
      running: true,
      serverBinary: '/bin/summareader-sync',
      fingerprint: fingerprint,
    );
    expect(state.statusLine, 'Running on https://10.10.20.1:8099');

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: ConsoleView(state: state)),
      ),
    );
    expect(
      find.text(
        'Certificate fingerprint (SHA-256): ${displayFingerprint(fingerprint)}',
      ),
      findsOneWidget,
    );
  });

  // Card 723: a desktop cannot scan its own screen, and the token alone is
  // not a pairing code, so the whole code has to be copyable as text.
  group('the pairing window', () {
    const fingerprint =
        'f32b2c8bd7968e71a17942945566c256da5c3603e57f3ab6f4c288efc57c50ae';
    final expires = DateTime(2026, 12, 1, 10, 15);

    Future<List<String>> open(
      WidgetTester tester,
      String addr, {
      String? certificate = fingerprint,
      List<LanAddr> lan = const [],
    }) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          if (call.method == 'Clipboard.getData') {
            return {'text': copied.isEmpty ? null : copied.last};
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
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showInvite(
                context,
                code: 'ABCDEFGH',
                expires: expires,
                addr: addr,
                lan: lan,
                fingerprint: certificate,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return copied;
    }

    testWidgets('copies the whole code, fingerprint and all', (tester) async {
      final copied = await open(tester, '10.10.20.1:8099');

      await tester.tap(find.text('Copy code'));
      await tester.pump();

      final code = jsonDecode(copied.single) as Map<String, dynamic>;
      expect(code['version'], 3);
      expect(code['server'], 'https://10.10.20.1:8099');
      expect(code['invite'], 'ABCDEFGH');
      expect(code['server_fingerprint'], fingerprint);

      // Card 1033: the code is a password, and the clipboard keeps it for any
      // program that asks. A minute later it is gone.
      await tester.pump(const Duration(seconds: 61));
      expect(copied.last, isEmpty);
    });

    testWidgets('shows the code as text, with its expiry', (tester) async {
      await open(tester, '10.10.20.1:8099');
      expect(find.text('ABCD-EFGH'), findsOneWidget);
      expect(find.textContaining('until 10:15'), findsOneWidget);
      expect(find.text('Copy token'), findsNothing);
    });

    // Card 1033: without a certificate the code would name http://, and the
    // code would cross the network in the clear.
    testWidgets('with no certificate, draws no code for the network', (
      tester,
    ) async {
      await open(tester, '10.10.20.1:8099', certificate: null);

      expect(find.text('Copy code'), findsNothing);
      expect(find.byType(QrImageView), findsNothing);
      expect(find.textContaining('first start'), findsOneWidget);
    });

    testWidgets('with no address to name, offers the code alone', (
      tester,
    ) async {
      await open(tester, '127.0.0.1:8099');

      expect(find.text('Copy code'), findsNothing);
      expect(find.text('ABCD-EFGH'), findsOneWidget);
    });

    // Card 1205: a desktop with Docker and Kubernetes on it had nineteen
    // addresses to choose from. The first is offered alone, chosen, and the
    // rest wait behind a button.
    testWidgets('offers one address and keeps the others behind a button', (
      tester,
    ) async {
      const lan = [
        LanAddr('192.168.1.24', 'wlan0'),
        LanAddr('172.17.0.1', 'docker0'),
        LanAddr('10.42.0.1', 'cni0'),
      ];
      await open(tester, '0.0.0.0:8099', lan: lan);

      Finder chip(LanAddr a) => find.text(a.toString());
      expect(chip(lan[0]), findsOneWidget);
      expect(chip(lan[1]), findsNothing);
      expect(chip(lan[2]), findsNothing);

      await tester.ensureVisible(find.text('Other addresses'));
      await tester.tap(find.text('Other addresses'));
      await tester.pump();

      for (final a in lan) {
        expect(chip(a), findsOneWidget);
      }
      expect(find.text('Other addresses'), findsNothing);
      expect(
        tester
            .widget<Segment>(
              find.ancestor(of: chip(lan[0]), matching: find.byType(Segment)),
            )
            .selected,
        isTrue,
      );
    });

    testWidgets('with one address, offers no button', (tester) async {
      await open(
        tester,
        '0.0.0.0:8099',
        lan: const [LanAddr('192.168.1.24', 'wlan0')],
      );

      expect(find.text('Other addresses'), findsNothing);
      expect(find.text('Which address the code names:'), findsNothing);
    });
  });

  // Card 1033: a release build runs nothing it found in whatever folder it
  // was started from, because that binary is handed both tokens and that
  // compose file is re-run at every login.
  group('what is looked for in the working folder', () {
    test('no server binary outside debug builds', () {
      final release = serverCandidates(
        '/opt/c',
        'summareader-sync',
        debug: false,
      );
      expect(release, everyElement(startsWith('/opt/c/')));
      expect(
        serverCandidates('/opt/c', 'summareader-sync', debug: true),
        contains('./summareader-sync'),
      );
    });

    test('and no compose file either', () {
      final was = Directory.current;
      final here = Directory.systemTemp.createTempSync('console-cwd');
      addTearDown(() {
        Directory.current = was;
        here.deleteSync(recursive: true);
      });
      File('${here.path}/docker-compose.yml').writeAsStringSync('');
      Directory.current = here;

      const exe = '/nonexistent/bin/summareader-sync';
      expect(composeFile(exe, '/nonexistent/data', debug: false), isNull);
      expect(composeFile(exe, '/nonexistent/data', debug: true), isNotNull);
    });
  });

  // The complaint this file exists for: the address is changed in the window,
  // the window is closed, and it is back to the default. It has to survive.
  group('the config file', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('console-config'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a rebind written here comes back on the next open', () {
      saveConfig(dir.path, {'http': '10.10.20.1:9000'});
      expect(configBind(dir.path), '10.10.20.1:9000');
    });

    test('nothing configured is not an error, just nothing', () {
      expect(configBind(dir.path), isEmpty);
    });

    test('keys this version does not know are kept', () {
      File(configPath(dir.path)).writeAsStringSync(
        '{"_comment":"hands off","http":"old:1","future":42}',
      );
      saveConfig(dir.path, {'http': 'new:2'});

      final values = readConfig(dir.path);
      expect(values['_comment'], 'hands off');
      expect(values['future'], 42);
      expect(values['http'], 'new:2');
    });

    test('a malformed file is refused, not overwritten', () {
      const broken = '{"http": "1.2.3.4:1",}';
      final file = File(configPath(dir.path))..writeAsStringSync(broken);

      expect(() => saveConfig(dir.path, {'http': 'new:2'}), throwsException);
      expect(file.readAsStringSync(), broken);
    });

    // Card 1029: the file holds the tokens, and a port change used to leave
    // it at the umask's 0644 for every local user to read.
    test('a save leaves the file readable by its owner alone', () {
      final file = File(configPath(dir.path))
        ..writeAsStringSync('{"operator_token":"secret"}');
      Process.runSync('chmod', ['644', file.path]);

      saveConfig(dir.path, {'http': 'a:1'});

      expect(file.statSync().mode & 0x1ff, 0x180, reason: 'not 0600');
      expect(readConfig(dir.path)['operator_token'], 'secret');
    }, testOn: '!windows');

    test('the metrics token is never written by a rebind', () {
      saveConfig(dir.path, {'http': 'a:1'});
      expect(readConfig(dir.path).containsKey('metrics_token'), isFalse);
    });
  });
}

void _deviceControls() {
  group('what an operator can do to a device', () {
    // Not running, so the server's own Start/Stop button says "Start" and
    // cannot be confused with the Stop on a device row.
    ConsoleState stateWith(List<PairedDevice> paired) =>
        ConsoleState(dir: '/tmp', addr: '127.0.0.1:8099', paired: paired);

    // A code shown and closed issues a token, but the device is not paired
    // until the server has heard from it (owner, 2026-12-01).
    ConsoleState withUnused() => ConsoleState(
      dir: '/tmp',
      addr: '127.0.0.1:8099',
      devices: 1,
      paired: const [
        PairedDevice(id: 'a', label: 'A new device'),
        PairedDevice(id: 'b', label: 'Phone', lastSeen: '2026-12-01T10:00:00Z'),
      ],
    );

    testWidgets('a code nobody has used is not a paired device', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ConsoleView(state: withUnused())),
        ),
      );

      expect(find.text('Phone'), findsOneWidget);
      expect(find.text('A new device'), findsNothing);
      expect(find.textContaining('1 device ·'), findsOneWidget);
    });

    testWidgets('unused codes are said and can be cancelled', (tester) async {
      var cancelled = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: withUnused(),
              onCancelUnused: () => cancelled++,
            ),
          ),
        ),
      );

      expect(find.text('1 code shown but not used yet'), findsOneWidget);
      await tester.ensureVisible(find.text('Cancel unused codes'));
      await tester.tap(find.text('Cancel unused codes'));
      expect(cancelled, 1);
    });

    testWidgets('two unused codes are plural; none draws nothing', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/tmp',
                addr: '127.0.0.1:8099',
                paired: const [
                  PairedDevice(id: 'a'),
                  PairedDevice(id: 'b'),
                  PairedDevice(id: 'c', revoked: true),
                ],
              ),
              onCancelUnused: () {},
            ),
          ),
        ),
      );
      expect(find.text('2 codes shown but not used yet'), findsOneWidget);
      expect(find.text('No devices paired yet.'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/tmp',
                addr: '127.0.0.1:8099',
                paired: const [
                  PairedDevice(id: 'b', lastSeen: '2026-12-01T10:00:00Z'),
                ],
              ),
              onCancelUnused: () {},
            ),
          ),
        ),
      );
      expect(find.textContaining('shown but not used'), findsNothing);
      expect(find.text('Cancel unused codes'), findsNothing);
    });

    testWidgets('a stopped device offers Resume, not Stop', (tester) async {
      // Stopping was one-way in the window though never in the data: the
      // column has always been a boolean, and a device stopped by mistake
      // needed pairing again from scratch to come back.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: stateWith([
                const PairedDevice(
                  id: 'd1',
                  label: 'Phone',
                  revoked: true,
                  lastSeen: '2026-12-01T10:00:00Z',
                ),
              ]),
              onResume: (_) {},
              onRemove: (_) {},
            ),
          ),
        ),
      );

      expect(find.text('Resume'), findsOneWidget);
      expect(find.text('Stop'), findsNothing);
      expect(find.text('Remove'), findsOneWidget);
    });

    testWidgets('a working device offers Stop and Rename', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: stateWith([
                const PairedDevice(
                  id: 'd1',
                  label: 'Phone',
                  lastSeen: '2026-12-01T10:00:00Z',
                ),
              ]),
              onRename: (_) {},
              onRevoke: (_) {},
              onRemove: (_) {},
            ),
          ),
        ),
      );

      expect(find.text('Stop'), findsOneWidget);
      expect(find.text('Rename'), findsOneWidget);
      expect(find.text('Resume'), findsNothing);
      // Whichever state it is in: a device worth forgetting is usually one
      // that was stopped first.
      expect(find.text('Remove'), findsOneWidget);
    });
  });
}

// Card 953: the console asked for the server's counts every two seconds, and
// every answer read the whole database. It now asks every thirty, only while
// the window can be seen, and says how old the counts are.
void _polling() {
  group('polling', () {
    testWidgets('it ticks every thirty seconds, not every two', (tester) async {
      var ticks = 0;
      final poll = Poll(() => ticks++)..start();

      await tester.pump(const Duration(seconds: 29));
      expect(ticks, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(ticks, 1);
      await tester.pump(const Duration(seconds: 60));
      expect(ticks, 3);
      // Stopped here, not in a tear-down: the pending-timer check runs first.
      poll.stop();
    });

    testWidgets(
      'it stops while the window is hidden and catches up on return',
      (tester) async {
        var ticks = 0;
        final poll = Poll(() => ticks++)..start();

        // Unfocused but still on screen keeps polling.
        poll.lifecycle(AppLifecycleState.inactive);
        await tester.pump(pollEvery);
        expect(ticks, 1);

        poll.lifecycle(AppLifecycleState.hidden);
        expect(poll.active, isFalse);
        await tester.pump(pollEvery * 4);
        expect(ticks, 1, reason: 'a minimised window polled');

        // Back on screen: one refresh at once, then the interval again.
        poll.lifecycle(AppLifecycleState.inactive);
        expect(ticks, 2);
        poll.lifecycle(AppLifecycleState.resumed);
        expect(ticks, 2, reason: 'inactive to resumed is not a second return');
        await tester.pump(pollEvery);
        expect(ticks, 3);
        poll.stop();
      },
    );

    test('the counts line says when the counts were taken', () {
      final state = ConsoleState(
        dir: '/data',
        addr: '127.0.0.1:8099',
        devices: 2,
        entries: 5,
        statsAt: DateTime(2026, 10, 17, 9, 5),
      );
      expect(
        state.countsLine,
        '2 devices · 5 entries · 0.0 MB · counts as of 09:05',
      );
      // Carried through the one-field copies, or the first error would
      // drop it until the next poll.
      expect(state.withError('x').statsAt, state.statsAt);
    });
  });
}

void _serverIssuedCode() {
  group('the code the server can draw', () {
    testWidgets('the window draws the code its own server issues', (
      tester,
    ) async {
      // The window's own server has no system link, so the code names the
      // address the window binds rather than the loopback it asked on.
      final dir = Directory.systemTemp.createTempSync('console-pair');
      addTearDown(() => dir.deleteSync(recursive: true));
      final asked = <String>[];
      final server = _UpServer(
        dir.path,
        MockClient((request) async {
          asked.add('${request.method} ${request.url.path}');
          if (request.method == 'POST' &&
              request.url.path == '/operator/invites') {
            return http.Response(
              jsonEncode({
                'code': 'ABCDEFGH',
                'expires_at': '2026-12-01T10:15:00Z',
                'payload': invitePayload('https://127.0.0.1:8099', 'ABCDEFGH'),
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ConsoleScreen(
            dir: dir.path,
            configDir: dir.path,
            addr: '127.0.0.1:8099',
            environment: {'HOME': dir.path, 'XDG_DATA_HOME': ''},
            server: server,
          ),
        ),
      );
      await tester.pump();

      tester.widget<ConsoleView>(find.byType(ConsoleView)).onPair!();
      await tester.pumpAndSettle();

      expect(asked, contains('POST /operator/invites'));
      expect(asked, isNot(contains('POST /operator/pairing')));
      expect(find.text('Connect a library'), findsWidgets);
      expect(find.text('ABCD-EFGH'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancelling unused codes asks afresh and runs once at a time', (
      tester,
    ) async {
      final dir = Directory.systemTemp.createTempSync('console-cancel');
      addTearDown(() => dir.deleteSync(recursive: true));
      var devices = <Map<String, dynamic>>[
        {'id': 'u1', 'label': 'A new device'},
        {'id': 'u2', 'label': 'A new device'},
      ];
      var invites = 0;
      Future<void>? hold;
      final removed = <Object?>[];
      final server = _UpServer(
        dir.path,
        MockClient((request) async {
          final path = request.url.path;
          // With a certificate the window lists its own server from the
          // operator's route, which names the libraries (card 1197).
          if (path == '/operator/devices') {
            await hold;
            return http.Response(
              jsonEncode({'devices': devices, 'invites': invites}),
              200,
            );
          }
          if (path == '/operator/remove') {
            removed.add((jsonDecode(request.body) as Map)['device']);
            return http.Response('{}', 200);
          }
          if (request.method == 'DELETE' && path == '/operator/invites') {
            removed.add('server codes');
            return http.Response('{"ok":true}', 200);
          }
          return http.Response('', 404);
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ConsoleScreen(
            dir: dir.path,
            configDir: dir.path,
            addr: '127.0.0.1:8099',
            environment: {'HOME': dir.path, 'XDG_DATA_HOME': ''},
            server: server,
          ),
        ),
      );
      // The first refresh lists the network's addresses for real, which
      // no pump finishes.
      ConsoleView view() =>
          tester.widget<ConsoleView>(find.byType(ConsoleView));
      for (var i = 0; i < 100 && view().state.paired.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(view().state.paired.where((d) => d.unused), hasLength(2));

      // A phone used u1 since the window last asked, and the removal is not
      // one that can be taken back.
      devices = [
        {'id': 'u1', 'label': 'Phone', 'last_seen': '2026-11-30T10:00:00Z'},
        {'id': 'u2', 'label': 'A new device'},
      ];
      invites = 1;
      final held = Completer<void>();
      hold = held.future;
      view().onCancelUnused!();
      view().onCancelUnused!();
      hold = null;
      held.complete();
      await tester.pump();
      await tester.pump();

      // The server codes too, and once. Card 1199.
      expect(removed, ['u2', 'server codes']);

      // With none left to cancel, the route is not asked at all.
      invites = 0;
      view().onCancelUnused!();
      await tester.pump();
      await tester.pump();
      expect(removed.where((r) => r == 'server codes'), hasLength(1));
    });
  });
}

/// The window's own server, up and holding a certificate, answered by
/// [client] rather than by a process this test would have to start.
class _UpServer extends SyncServer {
  _UpServer(String dir, http.Client client)
    : super(
        exe: null,
        dir: dir,
        tokens: const Tokens(metrics: 'sesame', operator: 'open'),
        addr: '127.0.0.1:8099',
        client: client,
        managedBy: () => false,
      );

  @override
  Future<bool> get running async => true;

  @override
  String? get fingerprint => 'ab' * 32;
}

/// The window's own convenience, which is not the systemd unit above it.
///
/// A start nobody watched is the one start that has to be checked rather than
/// trusted, so what is asserted here is mostly the refusals: which of them is
/// given, what it names, and that nothing was started when one was.
void _startingWithTheWindow() {
  group('starting the server when the window opens', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('console-autostart'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('the switch survives the window being closed', () {
      File(configPath(dir.path)).writeAsStringSync('{"http":"1.2.3.4:9"}');
      saveConfig(dir.path, {'autostart': true});

      final values = readConfig(dir.path);
      expect(values['autostart'], isTrue);
      // One key, merged into whatever else is in there. A setting that took
      // the bind address with it would be a worse bug than the one it fixes.
      expect(values['http'], '1.2.3.4:9');

      saveConfig(dir.path, {'autostart': false});
      expect(readConfig(dir.path)['autostart'], isFalse);
    });

    test('everything present is a start', () async {
      var started = false;
      final said = await autostart(
        exe: '/usr/bin/summareader-sync',
        dir: '/data',
        addr: '127.0.0.1:8099',
        managed: false,
        alreadyUp: () async => false,
        start: () async => started = true,
      );

      expect(said, isNull);
      expect(started, isTrue);
    });

    test('what is absent is named, and nothing is started', () async {
      var started = false;
      Future<String?> tryIt({
        String? exe,
        String dir = '/data',
        String addr = '127.0.0.1:8099',
      }) => autostart(
        exe: exe,
        dir: dir,
        addr: addr,
        managed: false,
        alreadyUp: () async => false,
        start: () async => started = true,
      );

      expect(
        await tryIt(),
        allOf(
          contains('no summareader-sync binary'),
          contains('Nothing has been started.'),
        ),
      );
      expect(
        await tryIt(exe: '/usr/bin/summareader-sync', dir: '  '),
        contains('nowhere to keep the library'),
      );
      expect(
        await tryIt(exe: '/usr/bin/summareader-sync', addr: ''),
        contains('no address to listen on'),
      );
      // The one thing every refusal has to have in common.
      expect(started, isFalse);
    });

    test('a server already up is left where it is', () async {
      var started = false;
      final said = await autostart(
        exe: '/usr/bin/summareader-sync',
        dir: '/data',
        addr: '127.0.0.1:8099',
        managed: false,
        alreadyUp: () async => true,
        start: () async => started = true,
      );

      // Nothing to say and nothing done: a unit that came back at login, or
      // another console left open, is not something to start a second copy
      // beside — and it is certainly not something to stop.
      expect(said, isNull);
      expect(started, isFalse);
    });

    test('a unit brings its own argv, so nothing here can be missing', () {
      expect(
        autostartRefusal(exe: null, dir: '', addr: '', managed: true),
        isNull,
      );
    });

    // 433: the console's own child is told whose going it should notice, and
    // the unit's server is told nothing of the kind. A server that outlives the
    // window that started it holds the address nobody can see or free; a unit
    // that stopped when a window closed would be the same mistake in reverse.
    test(
      'the console\'s own child is given a supervisor and a unit is not',
      () {
        final argv = supervisedArgv('/bin/summareader-sync', '/d/c.json', 42);

        expect(
          argv,
          containsAllInOrder(serveArgv('/bin/summareader-sync', '/d/c.json')),
        );
        expect(argv.last, '--supervisor-pid=42');
        // What a service runs, which the `service` command spells the same.
        expect(
          serveArgv('/bin/summareader-sync', '/d/c.json'),
          everyElement(isNot(startsWith('--supervisor-pid'))),
        );
      },
    );

    // 434: the button asked `running` and nothing else, so a press against an
    // address another server held started a child that could not bind and left
    // the window reading Stopped with no reason given.
    group('pressing Start against an address already in use', () {
      test('refuses, names the address, and starts nothing', () async {
        final refusal = await startRefusal(
          addr: '10.0.0.4:8099',
          healthy: () async => true,
        );

        expect(refusal, isNotNull);
        expect(refusal, contains('10.0.0.4:8099'));
        // Whatever is there is left alone, which is the other half of the
        // decision: it may be a unit somebody installed on purpose.
        expect(refusal, contains('Nothing has been started.'));
      });

      test('nothing answering is no refusal at all', () async {
        expect(
          await startRefusal(addr: '10.0.0.4:8099', healthy: () async => false),
          isNull,
        );
      });

      test('an address that never answers does not keep the button', () async {
        // The press is a refusal to hang on, not a hang. Timing out where a
        // real half-answering server would is deliberately not simulated with a
        // real clock: what is asserted is that the wait has an end.
        final refusal = await startRefusal(
          addr: '10.0.0.4:8099',
          healthy: () => Completer<bool>().future,
        ).timeout(const Duration(seconds: 10), onTimeout: () => 'hung');

        expect(refusal, isNull);
      }, timeout: const Timeout(Duration(seconds: 20)));
    });

    testWidgets('the switch is on the settings page, beside the service', (
      tester,
    ) async {
      const state = ConsoleState(
        dir: '/data',
        addr: '127.0.0.1:8099',
        serverBinary: '/bin/summareader-sync',
        autostart: true,
      );
      var asked = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(state: state, onAutostart: asked.add),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      await tester.tap(configPill('When it starts'));
      await tester.pumpAndSettle();

      final switched = find.byWidgetPredicate(
        (widget) =>
            widget is ArSwitch && widget.label == 'Start with this window',
      );
      expect(switched, findsOneWidget);
      expect(tester.widget<ArSwitch>(switched).value, isTrue);

      // The page scrolls, and this section is below the fold at the size a
      // widget test renders at.
      await tester.ensureVisible(switched);
      await tester.pumpAndSettle();
      await tester.tap(switched);
      await tester.pumpAndSettle();
      expect(asked, [false]);
    });
  });
}

/// The Configuration page chooser's pill for [title], as distinct from the
/// section heading of the same name on the page it opens — which is the whole
/// point of asserting by page rather than by label.
Finder configPill(String title) => find.byWidgetPredicate(
  (widget) => widget is Segment && widget.label == title,
);

void _theTwoPages() {
  group('the window and what Configuration keeps off it', () {
    // Linux and a binary present, which is the only state in which every
    // control this checks for is drawn at all.
    const state = ConsoleState(
      dir: '/data',
      addr: '127.0.0.1:8099',
      serverBinary: '/bin/summareader-sync',
    );

    Future<void> pumpConsole(WidgetTester tester) => tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: ConsoleView(state: state)),
      ),
    );

    testWidgets('the window is Status and Libraries', (tester) async {
      await pumpConsole(tester);

      expect(find.text('Status'), findsOneWidget);
      expect(find.text('Libraries'), findsOneWidget);
      // The sections that were a form: they are still reachable, just not in
      // the way of the two questions the window is opened to answer.
      expect(find.text('How it is reached'), findsNothing);
      expect(find.text('Start at login'), findsNothing);
      // What is pressed rather than read stays with the card it acts on.
      expect(find.text('Start'), findsOneWidget);
      expect(find.text('Open PocketBase dashboard'), findsOneWidget);
      expect(find.text('Connect a library'), findsOneWidget);
      expect(
        find.text('Start the server to connect a library.'),
        findsOneWidget,
      );
    });

    testWidgets('one press reaches everything that moved', (tester) async {
      // One press, not two. This was a MenuAnchor holding a single item, so
      // reaching the settings meant opening a menu to choose the only thing in
      // it — and the app spells the same control as a plain pill.
      await pumpConsole(tester);

      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      // Nothing was cut on the way across, and each control is on the page
      // whose subject it belongs to. Asserted by page rather than by label:
      // finding a control anywhere in Configuration passes whichever page it
      // ended up on, which is how one of them once ended up on two.
      for (final (page, controls) in [
        (
          'How it is reached',
          ['Name', 'Bind address', 'Port', 'Data directory'],
        ),
        (
          'When it starts',
          [
            'Start with this window',
            'Start when this opens',
            'Start at login',
            'Keep it running',
          ],
        ),
      ]) {
        await tester.tap(configPill(page));
        await tester.pumpAndSettle();
        for (final control in controls) {
          expect(find.text(control), findsWidgets, reason: '$control on $page');
        }
        // And nowhere else: the other page's controls are off screen, not
        // merely further down the same column.
        for (final elsewhere in const ['Data directory', 'Keep it running']) {
          if (!controls.contains(elsewhere)) {
            expect(find.text(elsewhere), findsNothing, reason: elsewhere);
          }
        }
      }
      expect(find.text('Libraries'), findsNothing);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Libraries'), findsOneWidget);
    });

    testWidgets('only the pages that have something on them are offered', (
      tester,
    ) async {
      // How the empty page is avoided: outside an AppImage there is neither
      // an image to replace nor a menu entry to write, so the pill is not
      // there rather than opening on a paragraph explaining itself.
      await pumpConsole(tester);
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      expect(configPill('How it is reached'), findsOneWidget);
      expect(configPill('When it starts'), findsOneWidget);
      expect(configPill('This program'), findsNothing);

      // And the address is what it opens on, because that is what most of
      // Configuration is.
      expect(find.text('Bind address'), findsOneWidget);
    });

    testWidgets('an AppImage is offered the third page', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/data',
                addr: '127.0.0.1:8099',
                serverBinary: '/tmp/.mount_x/usr/bin/summareader-sync',
                updatable: true,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      expect(configPill('This program'), findsOneWidget);
      // The pill and nothing else: the page it names is not open yet.
      expect(find.text('Check for updates'), findsNothing);
    });

    testWidgets('the way out is where the way in was', (tester) async {
      // Close used to sit to the left of the title while the Configuration
      // button that opened it sat to the right, so leaving was not where
      // arriving had been. Position, not presence: tapping by label passes
      // either way, which is why nothing caught this.
      await pumpConsole(tester);

      final openedAt = tester.getCenter(find.text('Configuration'));
      final titleBefore = tester.getCenter(
        find.text('SummaReader Sync Server'),
      );
      expect(
        openedAt.dx,
        greaterThan(titleBefore.dx),
        reason: 'the button that opens it is after the title',
      );

      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      final closesAt = tester.getCenter(find.text('Close'));
      final title = tester.getCenter(find.text('Configuration').first);
      expect(
        closesAt.dx,
        greaterThan(title.dx),
        reason: 'and so is the one that closes it',
      );
    });

    testWidgets('a found release is offered, not installed', (tester) async {
      // Replacing the program somebody is running is the one control on this
      // page that changes this program, and it used to happen because they
      // pressed "check".
      Release? asked;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/data',
                addr: '127.0.0.1:8099',
                serverBinary: '/bin/summareader-sync',
                updatable: true,
                updateOffer: (
                  version: '9.9.9',
                  image: Uri.parse('https://example.invalid/x.AppImage'),
                  sums: null,
                  signature: null,
                ),
                updateSaid: 'Downloading… 42%',
              ),
              onDownloadUpdate: (release) => asked = release,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      await tester.tap(configPill('This program'));
      await tester.pumpAndSettle();

      expect(find.text('9.9.9 is available'), findsOneWidget);
      expect(find.text('Downloading… 42%'), findsOneWidget);
      // Nothing to restart into until something is in place.
      expect(find.text('Restart now'), findsNothing);

      await tester.ensureVisible(find.text('Download'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Download'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(asked?.version, '9.9.9');
    });

    testWidgets('a Mac is offered Start at login, and no container', (
      tester,
    ) async {
      // The server's own `service` command writes a launchd agent on a Mac and
      // the Run key on Windows, so the switch is there too. The container
      // choice is a systemd unit, so it is not.
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/data',
                addr: '127.0.0.1:8099',
                serverBinary: '/Applications/SummaReader Sync.app/x',
                linux: false,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      await tester.tap(configPill('When it starts'));
      await tester.pumpAndSettle();
      expect(find.text('Keep it running'), findsOneWidget);
      expect(find.textContaining('docker'), findsNothing);
      expect(find.text('Start when this opens'), findsOneWidget);
    });

    testWidgets('an AppImage is not offered a service it cannot write', (
      tester,
    ) async {
      // The unit's ExecStart would name the server inside this image's mount:
      // a path that is gone the moment the window closes, and a different one
      // every launch. So the switch is absent, and the section that replaces
      // it says where a service does come from.
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/data',
                addr: '127.0.0.1:8099',
                serverBinary: '/tmp/.mount_x/usr/bin/summareader-sync',
                updatable: true,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      // Not on the page it would belong to, which is the only page it could
      // be hiding on.
      await tester.tap(configPill('When it starts'));
      await tester.pumpAndSettle();
      expect(find.text('Start at login'), findsNothing);
      expect(find.text('Keep it running'), findsNothing);
      expect(find.text('Start when this opens'), findsOneWidget);

      await tester.tap(configPill('This program'));
      await tester.pumpAndSettle();
      expect(find.text('Without this window'), findsOneWidget);
      expect(find.text('Check for updates'), findsOneWidget);
    });

    testWidgets('the data directory can be typed into now', (tester) async {
      // It was a line of text reading "set with --dir at launch", in a window
      // whose whole purpose is to be the way that is done without a launch.
      String? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(state: state, onDir: (next) => chosen = next),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      final field = find.widgetWithText(ArField, '/data');
      expect(field, findsOneWidget, reason: 'the current directory is in it');

      await tester.enterText(field, '/mnt/big/sync');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(chosen, '/mnt/big/sync');
    });
  });
}

/// Where the file is, and where the database is — which the same directory
/// only by default.
void _whereThingsAre() {
  group('resolving the two directories', () {
    late Directory home;

    setUp(() => home = Directory.systemTemp.createTempSync('console-dirs'));
    tearDown(() => home.deleteSync(recursive: true));

    Map<String, String> env() => {
      'HOME': home.path,
      // Emptied rather than absent: this process has one, and a test that
      // inherited it would assert the developer's machine.
      'XDG_DATA_HOME': '',
      'XDG_CONFIG_HOME': '',
    };

    test('the default is the data directory, not the config one', () {
      // It was XDG_CONFIG_HOME on both sides until the server moved. A window
      // that opens the wrong database reports an empty server that is running
      // perfectly, which is the worst shape this bug has.
      expect(
        defaultDataDir(env()),
        '${home.path}/.local/share/summareader-sync',
      );
    });

    test('an absolute XDG_DATA_HOME is followed and a relative one is not', () {
      expect(
        defaultDataDir({...env(), 'XDG_DATA_HOME': '/mnt/big/share'}),
        '/mnt/big/share/summareader-sync',
      );
      expect(
        defaultDataDir({...env(), 'XDG_DATA_HOME': 'relative/share'}),
        '${home.path}/.local/share/summareader-sync',
        reason:
            'the specification says absolute, and a relative one resolved '
            'against the working directory is two databases waiting to happen',
      );
    });

    test('with nothing configured, both are the default', () {
      final where = resolveDirs(const [], env());
      expect(where.config, '${home.path}/.local/share/summareader-sync');
      expect(where.data, where.config);
    });

    test('--dir moves the file and the database together', () {
      final where = resolveDirs(const ['--dir=/srv/sync'], env());
      expect(where.config, '/srv/sync');
      expect(where.data, '/srv/sync');
    });

    test('a dir key moves the database and leaves the file behind', () {
      // The rule that makes the key usable at all. Follow it to find the file
      // and a `dir` pointing anywhere makes the file that holds it unfindable
      // on the next start.
      final fallback = defaultDataDir(env());
      Directory(fallback).createSync(recursive: true);
      File(
        '$fallback/$configName',
      ).writeAsStringSync('{"dir": "/srv/elsewhere"}');

      final where = resolveDirs(const [], env());
      expect(
        where.config,
        fallback,
        reason: 'the file stays where it was found',
      );
      expect(where.data, '/srv/elsewhere');
    });
  });
}

/// The first-run question, and the one that guards a database already there.
void _theFirstRun() {
  group('being asked where the library goes', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('console-first'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('the App Store build says why it finds no library', () {
      // Sandboxed, so its library is in its container and a library a
      // downloaded server kept elsewhere is out of reach. Said only there,
      // and only while there is nothing in the directory.
      const sandboxed = {'APP_SANDBOX_CONTAINER_ID': 'sk.example'};
      expect(sandboxNote(dir.path, const {}), isNull);
      expect(sandboxNote(dir.path, sandboxed), contains(dir.path));
      File('${dir.path}/data.db').writeAsStringSync('');
      expect(sandboxNote(dir.path, sandboxed), isNull);
    });

    test('nothing said means nothing chosen', () {
      final env = {
        'HOME': dir.path,
        'XDG_DATA_HOME': '',
        'XDG_CONFIG_HOME': '',
      };
      expect(resolveDirs(const [], env).chosen, isFalse);
    });

    test('a flag, a variable or a key all count as an answer', () {
      final env = {
        'HOME': dir.path,
        'XDG_DATA_HOME': '',
        'XDG_CONFIG_HOME': '',
      };
      expect(resolveDirs(const ['--dir=/srv/sync'], env).chosen, isTrue);
      expect(
        resolveDirs(const [], {...env, 'SUMMAREADER_DIR': '/srv/sync'}).chosen,
        isTrue,
      );

      final fallback = defaultDataDir(env);
      Directory(fallback).createSync(recursive: true);
      File('$fallback/$configName').writeAsStringSync('{"dir": "/srv/x"}');
      expect(
        resolveDirs(const [], env).chosen,
        isTrue,
        reason:
            'accepting the default writes the key, which is what stops '
            'the question coming back on every launch',
      );
    });

    test('emptying takes the database and leaves the settings', () {
      // The config file lives in here too on a default install, and it holds
      // the server's name, its address and any token an operator set. Losing
      // those to a question about the library would answer something nobody
      // asked.
      for (final name in ['data.db', 'data.db-wal', 'auxiliary.db']) {
        File('${dir.path}/$name').writeAsStringSync('x');
      }
      File('${dir.path}/$configName').writeAsStringSync('{"name": "Acme"}');

      expect(holdsALibrary(dir.path), isTrue);
      expect(emptyLibrary(dir.path), completion(isTrue));
    });

    test('and afterwards there is no library and there are settings', () async {
      File('${dir.path}/data.db').writeAsStringSync('x');
      File('${dir.path}/$configName').writeAsStringSync('{"name": "Acme"}');

      await emptyLibrary(dir.path);

      expect(holdsALibrary(dir.path), isFalse);
      expect(readConfig(dir.path)['name'], 'Acme');
    });

    test('an empty directory is not a library', () {
      expect(holdsALibrary(dir.path), isFalse);
      expect(emptyLibrary(dir.path), completion(isFalse));
    });
  });
}

/// Repointing the server at another directory, which is not the preference it
/// looks like: the account and every paired device live in the one being left
/// behind, and nothing moves with it.
void _changingTheDirectory() {
  group('changing the data directory', () {
    late Directory home;
    late Directory elsewhere;

    /// The window, pointed at a temporary library, with the directory it would
    /// be moved to already on disk.
    ///
    /// Pumped whole rather than as a view handed a state: the question is
    /// whether the *screen* asks before it writes anything, and a view cannot
    /// answer that.
    Future<void> pumpScreen(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ConsoleScreen(
            dir: home.path,
            configDir: home.path,
            addr: '127.0.0.1:8099',
            environment: {'HOME': home.path, 'XDG_DATA_HOME': ''},
          ),
        ),
      );
      await tester.pump();
    }

    setUp(() {
      home = Directory.systemTemp.createTempSync('console-relocate');
      elsewhere = Directory.systemTemp.createTempSync('console-relocate-to');
    });
    tearDown(() {
      home.deleteSync(recursive: true);
      elsewhere.deleteSync(recursive: true);
    });

    testWidgets('it asks first, and names both directories', (tester) async {
      await pumpScreen(tester);

      tester.widget<ConsoleView>(find.byType(ConsoleView)).onDir!(
        elsewhere.path,
      );
      await tester.pumpAndSettle();

      expect(find.text('Change the data directory?'), findsOneWidget);
      // Behind the detail section, which is where the two paths live.
      await tester.tap(find.text('What this does'));
      await tester.pumpAndSettle();
      expect(find.text(home.path), findsOneWidget, reason: 'the one in use');
      expect(find.text(elsewhere.path), findsOneWidget, reason: 'the new one');
    });

    testWidgets('leaving it writes nothing', (tester) async {
      await pumpScreen(tester);

      tester.widget<ConsoleView>(find.byType(ConsoleView)).onDir!(
        elsewhere.path,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Leave it'));
      await tester.pumpAndSettle();

      expect(
        File(configPath(home.path)).existsSync(),
        isFalse,
        reason: 'a refused change is not half-made',
      );
      expect(
        tester.widget<ConsoleView>(find.byType(ConsoleView)).state.dir,
        home.path,
        reason: 'and the server is still pointed where it was',
      );
    });

    testWidgets('changing it goes through', (tester) async {
      await pumpScreen(tester);

      tester.widget<ConsoleView>(find.byType(ConsoleView)).onDir!(
        elsewhere.path,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change it'));
      await tester.pumpAndSettle();
      expect(readConfig(home.path)['dir'], elsewhere.path);

      // Outside the fake clock: what redraws the window is the poll that runs
      // after the move, and it asks the real process table and the real
      // network whether anything is up. None of that finishes on a pump.
      for (var i = 0; i < 100; i++) {
        if (tester.widget<ConsoleView>(find.byType(ConsoleView)).state.dir ==
            elsewhere.path) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        tester.widget<ConsoleView>(find.byType(ConsoleView)).state.dir,
        elsewhere.path,
        reason: 'the window is drawing the directory it now serves',
      );
    });

    testWidgets('the directory it already has asks nothing', (tester) async {
      // A field that commits when focus leaves hands this the same path it was
      // given, and a dialog for that would be its own bug.
      await pumpScreen(tester);

      tester.widget<ConsoleView>(find.byType(ConsoleView)).onDir!(home.path);
      await tester.pumpAndSettle();

      expect(find.text('Change the data directory?'), findsNothing);
    });
  });
}

/// Nothing typed into a box is lost by leaving it.
///
/// Every field here was Enter-only, which is a rule a window teaches nobody:
/// the value is simply gone, with no sign that anything was refused.
void _leavingAField() {
  const state = ConsoleState(
    dir: '/data',
    addr: '127.0.0.1:8099',
    serverBinary: '/bin/summareader-sync',
  );

  Future<void> openConfiguration(
    WidgetTester tester, {
    ValueChanged<String>? onDir,
    ValueChanged<String>? onPort,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleView(state: state, onDir: onDir, onPort: onPort),
        ),
      ),
    );
    await tester.tap(find.text('Configuration'));
    await tester.pumpAndSettle();
  }

  /// What a click somewhere else does, without a somewhere else to click.
  Future<void> leave(WidgetTester tester) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
  }

  group('leaving a field', () {
    testWidgets('hands over what was typed', (tester) async {
      String? chosen;
      await openConfiguration(tester, onDir: (next) => chosen = next);

      await tester.enterText(
        find.widgetWithText(ArField, '/data'),
        '/mnt/big/sync',
      );
      await leave(tester);

      expect(chosen, '/mnt/big/sync');
    });

    testWidgets('and so does closing the page', (tester) async {
      // The awkward one: the field is gone by the time anything notices, and
      // no focus event arrives to say so.
      String? chosen;
      await openConfiguration(tester, onDir: (next) => chosen = next);

      await tester.enterText(
        find.widgetWithText(ArField, '/data'),
        '/mnt/big/sync',
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(chosen, '/mnt/big/sync');
    });

    testWidgets('but not what nobody changed', (tester) async {
      String? chosen;
      await openConfiguration(tester, onDir: (next) => chosen = next);

      await tester.enterText(find.widgetWithText(ArField, '/data'), '/data');
      await leave(tester);

      expect(chosen, isNull);
    });

    testWidgets('and an emptied port is not 8099', (tester) async {
      // The reason the guard is in the field and not in the handler: the
      // handler reads an empty box as the default port, which is the right
      // answer to somebody who pressed Enter on one and a silent rebind for
      // somebody who cleared the box and clicked away.
      String? chosen;
      await openConfiguration(tester, onPort: (next) => chosen = next);

      for (final nonsense in ['', 'soon', '70000']) {
        await tester.enterText(find.widgetWithText(ArField, '8099'), nonsense);
        await leave(tester);
        expect(chosen, isNull, reason: nonsense);
        // And the box says what is stored, because a box saying something
        // else is a window saying something untrue.
        expect(find.text('8099'), findsWidgets, reason: nonsense);
      }
    });
  });
}

/// On the web Enter arrives as a button's activation rather than the generic
/// one, so a focused target has to answer both or the page ignores Enter.
void _enterPresses() {
  testWidgets('Enter presses a focused target as the web page sends it', (
    tester,
  ) async {
    var pressed = 0;
    // Modal, so the app's own Enter, which on this platform is the generic
    // activation, cannot answer in its place.
    final manager = ShortcutManager(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ButtonActivateIntent(),
      },
      modal: true,
    );
    addTearDown(manager.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Shortcuts.manager(
          manager: manager,
          child: FocusableActivate(
            onActivate: () => pressed++,
            child: const Text('Delete'),
          ),
        ),
      ),
    );
    Focus.of(tester.element(find.text('Delete'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(pressed, 1);
  });
}

void _librariesAreListed() {
  group('every library is listed (card 1201)', () {
    const seen = '2026-12-01T10:00:00Z';
    Future<void> show(
      WidgetTester tester,
      ConsoleState state, {
      Widget Function(ServerLibrary, ValueChanged<String>)? libraryFooter,
    }) async {
      tester.view.physicalSize = const Size(1200, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: state,
              onCancelUnused: () {},
              libraryFooter: libraryFooter,
            ),
          ),
        ),
      );
    }

    final two = ConsoleState(
      dir: '/tmp',
      addr: '127.0.0.1:8099',
      libraryRows: const [
        ServerLibrary(
          id: 'w0rk1234abcdefg',
          label: 'Work',
          entries: 3,
          bytes: 2097152,
        ),
        ServerLibrary(id: 'h0me5678abcdefg'),
      ],
      paired: const [
        PairedDevice(
          id: 'a',
          account: 'h0me5678abcdefg',
          label: 'Phone',
          lastSeen: seen,
        ),
        PairedDevice(
          id: 'b',
          account: 'w0rk1234abcdefg',
          label: 'Laptop',
          lastSeen: seen,
        ),
        PairedDevice(
          id: 'c',
          account: 'w0rk1234abcdefg',
          label: 'Tablet',
          lastSeen: seen,
        ),
        PairedDevice(id: 'd', account: 'h0me5678abcdefg'),
      ],
    );

    test('the short ID is the first eight characters, in two fours', () {
      expect(shortId('w0rk1234abcdefg'), 'w0rk·1234');
      expect(shortId('abc'), 'abc');
    });

    testWidgets('one library is listed too', (tester) async {
      await show(
        tester,
        ConsoleState(
          dir: '/tmp',
          addr: '127.0.0.1:8099',
          libraryRows: const [
            ServerLibrary(id: 'w0rk1234abcdefg', label: 'Work', entries: 2),
          ],
          paired: const [
            PairedDevice(
              id: 'b',
              account: 'w0rk1234abcdefg',
              label: 'Laptop',
              lastSeen: seen,
            ),
          ],
        ),
      );
      expect(find.text('Libraries'), findsOneWidget);
      expect(find.text('Work'), findsOneWidget);
      expect(find.text('w0rk·1234'), findsOneWidget);
      expect(find.text('1 device · 2 entries · 0.0 MB'), findsOneWidget);
      // Devices are seen through their library, not on the list.
      expect(find.text('Laptop'), findsNothing);
    });

    testWidgets('two libraries, one unnamed, each with its counts', (
      tester,
    ) async {
      await show(tester, two);
      expect(find.text('Work'), findsOneWidget);
      expect(find.text('Unnamed'), findsOneWidget);
      expect(find.text('w0rk·1234'), findsOneWidget);
      expect(find.text('h0me·5678'), findsOneWidget);
      expect(find.text('2 devices · 3 entries · 2.0 MB'), findsOneWidget);
      expect(find.text('1 device · 0 entries · 0.0 MB'), findsOneWidget);
      double y(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(y('Work'), lessThan(y('Unnamed')));
      for (final device in ['Phone', 'Laptop', 'Tablet']) {
        expect(find.text(device), findsNothing);
      }
    });

    testWidgets('a name is drawn as text', (tester) async {
      await show(
        tester,
        ConsoleState(
          dir: '/tmp',
          addr: '127.0.0.1:8099',
          libraryRows: const [ServerLibrary(id: 'l1', label: '<b>Home</b>')],
        ),
      );
      expect(find.text('<b>Home</b>'), findsOneWidget);
    });

    testWidgets('opening a library shows its devices; Back returns', (
      tester,
    ) async {
      await show(
        tester,
        two,
        libraryFooter: (library, _) => Text('footer of ${library.id}'),
      );
      await tester.tap(find.text('Unnamed'));
      await tester.pump();

      // The same header, then the library itself.
      expect(find.text('SummaReader Sync Server'), findsOneWidget);
      expect(find.text('Unnamed'), findsOneWidget);
      expect(find.text('h0me·5678'), findsOneWidget);
      expect(find.text('Phone'), findsOneWidget);
      expect(find.text('Laptop'), findsNothing);
      expect(find.text('1 code shown but not used yet'), findsOneWidget);
      expect(find.text('footer of h0me5678abcdefg'), findsOneWidget);
      expect(find.text('Status'), findsNothing);

      await tester.tap(find.text('Back'));
      await tester.pump();
      expect(find.text('Status'), findsOneWidget);
      expect(find.text('Phone'), findsNothing);
      expect(find.text('Work'), findsOneWidget);
    });

    testWidgets('a library that went while open returns to the list', (
      tester,
    ) async {
      await show(tester, two);
      await tester.tap(find.text('Work'));
      await tester.pump();
      expect(find.text('Laptop'), findsOneWidget);
      await show(
        tester,
        ConsoleState(
          dir: '/tmp',
          addr: '127.0.0.1:8099',
          libraryRows: const [ServerLibrary(id: 'h0me5678abcdefg')],
        ),
      );
      expect(find.text('Status'), findsOneWidget);
      expect(find.text('Unnamed'), findsOneWidget);
    });

    testWidgets('unspent server codes have a line of their own (card 1199)', (
      tester,
    ) async {
      var cancelled = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: const ConsoleState(
                dir: '/tmp',
                addr: '127.0.0.1:8099',
                invites: 2,
              ),
              onCancelUnused: () => cancelled++,
            ),
          ),
        ),
      );
      expect(find.text('2 server codes not used yet'), findsOneWidget);
      await tester.ensureVisible(find.text('Cancel unused codes'));
      await tester.tap(find.text('Cancel unused codes'));
      expect(cancelled, 1);
    });

    testWidgets('the code button is Connect a library, said under it', (
      tester,
    ) async {
      await show(
        tester,
        const ConsoleState(
          dir: '/tmp',
          addr: '127.0.0.1:8099',
          running: true,
          serverBinary: '/bin/summareader-sync',
        ),
      );
      expect(find.text('Connect a library'), findsOneWidget);
      expect(
        find.text(
          'Shows a code a device spends to bring one of its libraries to '
          'this server.',
        ),
        findsOneWidget,
      );
    });
  });
}
