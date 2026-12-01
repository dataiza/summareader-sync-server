import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:summareader_sync_console/screens/addresses.dart';
import 'package:summareader_sync_console/screens/api.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/screens/format.dart';
import 'package:summareader_sync_console/screens/settings_section.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/system_service.dart';

/// The window installs a system service with administrator rights, then
/// manages it the way it would a server elsewhere. Nothing here elevates for
/// real: the command line is a pure function, and the runner is a stand-in
/// that does what the server's install would.
void main() {
  group('the elevated command line', () {
    const exe = "/Users/O'Brien/My Apps/summareader-sync";
    const args = ['service', 'install', '--system', '--copy-from=/a b/"c"'];

    test('Linux asks pkexec', () {
      expect(elevatedArgv('linux', exe, args), ['pkexec', exe, ...args]);
    });

    test('macOS asks osascript, the command shell-quoted inside', () {
      final argv = elevatedArgv('macos', exe, args, uid: 501);
      expect(argv.take(2), ['osascript', '-e']);
      expect(
        argv[2],
        r'''do shell script "SUDO_UID=501 '/Users/O'\\''Brien/My Apps/summareader-sync' 'service' 'install' '--system' '--copy-from=/a b/\"c\"'" with administrator privileges''',
      );
    });

    test('Windows asks Start-Process to run it as administrator', () {
      final argv = elevatedArgv(
        'windows',
        r"C:\Program Files\O'Neil\summareader-sync.exe",
        ['service', 'install', '--system', r'--copy-from=C:\My Data\', 'a"b'],
      );
      expect(argv.take(3), ['powershell', '-NoProfile', '-Command']);
      expect(
        argv[3],
        r"$p = Start-Process -FilePath 'C:\Program Files\O''Neil\summareader-sync.exe' "
        r'''-ArgumentList 'service install --system "--copy-from=C:\My Data\\" "a\"b"' '''
        r'-Verb RunAs -Wait -PassThru; if (-not $p) { exit 1 }; '
        r'exit $p.ExitCode',
      );
    });

    test('Windows escapes the typographic single quotes too', () {
      // PowerShell ends a single-quoted string at any of them.
      final argv = elevatedArgv('windows', 'C:\\Users\\O\u2019Brien\\s.exe', [
        'a\u2018b\u201Ac\u201Bd',
      ]);
      expect(
        argv[3],
        contains("-FilePath 'C:\\Users\\O\u2019\u2019Brien\\s.exe'"),
      );
      expect(
        argv[3],
        contains("-ArgumentList 'a\u2018\u2018b\u201A\u201Ac\u201B\u201Bd'"),
      );
    });
  });

  final gone = jsonEncode({'installed': false, 'running': false});

  group('installing', () {
    late Directory home;
    late String configDir;
    late String exe;
    late List<List<String>> ran;

    setUp(() {
      home = Directory.systemTemp.createTempSync('system-service');
      configDir = '${home.path}/config';
      Directory(configDir).createSync();
      exe = '${home.path}/.mount_SummaR1/usr/bin/summareader-sync';
      File(exe)
        ..createSync(recursive: true)
        ..writeAsStringSync('the server');
      ran = [];
    });
    tearDown(() => home.deleteSync(recursive: true));

    // What `service install --system --password-out` does, as far as the
    // window can see.
    Future<ProcessResult> installs(String exe, List<String> args) async {
      ran.add([exe, ...args]);
      final out = args
          .firstWhere((arg) => arg.startsWith('--password-out='))
          .substring('--password-out='.length);
      File(out).writeAsStringSync(
        jsonEncode({
          'address': 'https://127.0.0.1:8099',
          'password': 'open-sesame',
          'fingerprint': 'ab' * 32,
        }),
      );
      return ProcessResult(0, 0, '', '');
    }

    test('on Linux pkexec runs a copy in the cache, not the image', () async {
      await installSystemService(
        exe: exe,
        configDir: configDir,
        http: '0.0.0.0:8099',
        copyFrom: '/home/you/library',
        os: 'linux',
        environment: {'XDG_CACHE_HOME': '${home.path}/cache'},
        run: installs,
      );

      final copy = '${home.path}/cache/summareader-sync/summareader-sync';
      expect(ran.single.take(2), ['pkexec', copy]);
      expect(ran.single.join(' '), isNot(contains('.mount_')));
      expect(File(copy).readAsStringSync(), 'the server');
      expect(ran.single.skip(2), [
        'service',
        'install',
        '--system',
        '--http=0.0.0.0:8099',
        '--copy-from=/home/you/library',
        '--password-out=$configDir/system-password.json',
      ]);
    });

    test('what the install wrote is kept in the link, and deleted', () async {
      final link = await installSystemService(
        exe: exe,
        configDir: configDir,
        http: '0.0.0.0:8099',
        os: 'linux',
        environment: {'XDG_CACHE_HOME': '${home.path}/cache'},
        run: installs,
      );

      expect(link.password, 'open-sesame');
      expect(File('$configDir/system-password.json').existsSync(), isFalse);
      final kept = readSystemLink(configDir)!;
      expect(kept.address, 'https://127.0.0.1:8099');
      expect(kept.password, 'open-sesame');
      expect(kept.fingerprint, 'ab' * 32);
      expect(
        File('$configDir/$systemLinkName').statSync().mode & 0x1ff,
        0x180, // 0600
      );
    });

    test('a refused install says what was said, and keeps nothing', () async {
      await expectLater(
        installSystemService(
          exe: exe,
          configDir: configDir,
          http: '0.0.0.0:8099',
          os: 'linux',
          environment: {'XDG_CACHE_HOME': '${home.path}/cache'},
          run: (_, _) async => ProcessResult(0, 126, '', 'Not authorized.\n'),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('Not authorized.'),
          ),
        ),
      );
      expect(readSystemLink(configDir), isNull);
    });

    test('an install that left no file did not finish', () async {
      // Windows: Start-Process ends well whatever the elevated command did.
      await expectLater(
        installSystemService(
          exe: exe,
          configDir: configDir,
          http: '0.0.0.0:8099',
          os: 'windows',
          run: (_, _) async => ProcessResult(0, 0, '', ''),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('did not finish'),
          ),
        ),
      );
    });

    test('uninstalling is elevated too, and forgets the link', () async {
      saveSystemLink(
        configDir,
        const SystemLink(
          address: 'https://h:1',
          password: 'p',
          fingerprint: '',
        ),
      );
      await uninstallSystemService(
        exe: exe,
        configDir: configDir,
        os: 'linux',
        environment: {'XDG_CACHE_HOME': '${home.path}/cache'},
        run: (exe, args) async {
          ran.add([exe, ...args]);
          return ProcessResult(0, 0, args.contains('status') ? gone : '', '');
        },
      );
      expect(ran.first.first, 'pkexec');
      expect(ran.first.skip(2), ['service', 'uninstall', '--system']);
      // Confirmed, not elevated: status needs no administrator.
      expect(ran.last, [exe, 'service', 'status', '--system', '--json']);
      expect(readSystemLink(configDir), isNull);
    });

    test('an uninstall the service outlived keeps the link', () async {
      const link = SystemLink(
        address: 'https://h:1',
        password: 'p',
        fingerprint: '',
      );
      saveSystemLink(configDir, link);
      await expectLater(
        uninstallSystemService(
          exe: exe,
          configDir: configDir,
          os: 'windows',
          run: (exe, args) async => ProcessResult(
            0,
            0,
            args.contains('status') ? jsonEncode({'installed': true}) : '',
            '',
          ),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('still installed'),
          ),
        ),
      );
      expect(readSystemLink(configDir)?.password, 'p');
    });
  });

  group('the pairing code for a system service', () {
    final lan = [LanAddr('192.168.1.5'), LanAddr('10.0.0.2')];

    test('bound to every address, it offers this machine\'s', () {
      final code = systemCodeHosts('0.0.0.0:8099', lan);
      expect(code.addr, '0.0.0.0:8099');
      expect(pairingHosts(code.addr, code.lan).map((h) => h.ip), [
        '192.168.1.5',
        '10.0.0.2',
      ]);
      expect(
        reachableUrl(code.addr, code.lan, secure: true),
        'https://192.168.1.5:8099',
      );
    });

    test('bound to loopback, it keeps loopback', () {
      final code = systemCodeHosts('127.0.0.1:9000', lan);
      expect(pairingHosts(code.addr, code.lan).map((h) => h.ip), ['127.0.0.1']);
      expect(
        reachableUrl(code.addr, code.lan, secure: true),
        'https://127.0.0.1:9000',
      );
    });
  });

  group('one owner of the address', () {
    test('Start is refused while the system service answers there', () async {
      final refusal = await startRefusal(
        addr: '127.0.0.1:8099',
        healthy: () async => false,
        systemAnswers: () async => true,
      );
      expect(refusal, contains('system service'));
      expect(refusal, contains('Nothing has been started'));
    });

    test('and allowed when it does not', () async {
      expect(
        await startRefusal(
          addr: '127.0.0.1:8099',
          healthy: () async => false,
          systemAnswers: () async => false,
        ),
        isNull,
      );
    });

    test('a service on another port is not asked at all', () async {
      // Nothing listens on 1; asking would be a connection refused, not a
      // false, and the port alone already answers.
      const link = SystemLink(
        address: 'https://127.0.0.1:1',
        password: 'p',
        fingerprint: '',
      );
      expect(await systemAnswers(link, '127.0.0.1:8099'), isFalse);
      expect(await systemAnswers(null, '127.0.0.1:8099'), isFalse);
    });
  });

  group('the dialogs', () {
    Future<void> pump(WidgetTester tester, Widget Function(BuildContext) open) {
      tester.view.physicalSize = const Size(900, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      return tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Builder(builder: open)),
        ),
      );
    }

    testWidgets('the install dialog: the address, the copy, the warning', (
      tester,
    ) async {
      ({String http, bool copy})? answer;
      await pump(
        tester,
        (context) => TextButton(
          onPressed: () async =>
              answer = await askToInstallSystemService(context),
          child: const Text('open'),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('0.0.0.0:8099'), findsOneWidget);
      expect(find.text('Copy this library to it'), findsOneWidget);
      expect(
        find.text(
          'Needs administrator rights. The server will then run from boot, '
          'before anyone logs in.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(answer, (http: '0.0.0.0:8099', copy: true));
    });

    testWidgets('the password is shown once, with Copy', (tester) async {
      await pump(
        tester,
        (context) => TextButton(
          onPressed: () => showSystemPassword(
            context,
            SystemLink(
              address: 'https://127.0.0.1:8099',
              password: 'open-sesame',
              fingerprint: 'ab' * 32,
            ),
          ),
          child: const Text('open'),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('open-sesame'), findsOneWidget);
      expect(find.text('Copy'), findsOneWidget);
      expect(
        find.textContaining(displayFingerprint('ab' * 32)),
        findsOneWidget,
      );
    });

    testWidgets('a missing link is asked for, its certificate shown first', (
      tester,
    ) async {
      SystemLink? link;
      final asked = <String>[];
      await pump(
        tester,
        (context) => TextButton(
          onPressed: () async => link = await askForSystemLink(
            context,
            learn: (address) async {
              asked.add(address);
              return 'cd' * 32;
            },
          ),
          child: const Text('open'),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Masked, like the window's own password row, until Show.
      final field = find.byType(TextField).last;
      expect(tester.widget<TextField>(field).obscureText, isTrue);
      await tester.tap(find.text('Show'));
      await tester.pump();
      expect(tester.widget<TextField>(field).obscureText, isFalse);
      await tester.enterText(field, 'open-sesame');
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(asked, ['https://127.0.0.1:8099']);
      // Shown before it is trusted, in the pairs a person compares.
      expect(
        find.textContaining(displayFingerprint('cd' * 32)),
        findsOneWidget,
      );
      expect(link, isNull);

      await tester.tap(find.text('Trust and save'));
      await tester.pumpAndSettle();
      expect(link?.address, 'https://127.0.0.1:8099');
      expect(link?.password, 'open-sesame');
      expect(link?.fingerprint, 'cd' * 32);
    });
  });

  group('the window with a system service', () {
    const state = ConsoleState(
      dir: '/data',
      addr: '127.0.0.1:8099',
      serverBinary: '/bin/summareader-sync',
      running: true,
      system: true,
    );

    Future<void> pump(WidgetTester tester) {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final api = ServerApi(
        MockClient(
          (_) async => http.Response(
            jsonEncode({
              'path': '/var/lib/summareader-sync/summareader-sync.json',
              'settings': [
                {
                  'key': 'http',
                  'value': '0.0.0.0:8099',
                  'source': 'file',
                  'editable': true,
                },
              ],
            }),
            200,
          ),
        ),
        Uri.parse('https://127.0.0.1:8099'),
        'open-sesame',
      );
      return tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: state,
              systemSettings: SettingsSection(api: api, onUnauthorized: () {}),
            ),
          ),
        ),
      );
    }

    testWidgets('shows its status and no Start or Stop', (tester) async {
      await pump(tester);
      expect(find.text('Running on http://127.0.0.1:8099'), findsOneWidget);
      expect(find.text('system service'), findsOneWidget);
      expect(find.text('Start'), findsNothing);
      expect(find.text('Stop'), findsNothing);
    });

    testWidgets('its settings are the server\'s own', (tester) async {
      await pump(tester);
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();

      expect(find.byType(SettingsSection), findsOneWidget);
      expect(find.text('Address and port'), findsOneWidget);
      // The window's own address section changes a file the service does not
      // read.
      expect(find.text('Bind address'), findsNothing);

      await tester.tap(find.text('When it starts'));
      await tester.pumpAndSettle();
      expect(find.text('Run from boot (advanced)'), findsOneWidget);
      expect(find.text('Uninstall'), findsOneWidget);
      expect(find.text('Start at login'), findsNothing);
      expect(find.text('Start with this window'), findsNothing);
    });

    testWidgets('without one, Run from boot offers the install', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ConsoleView(
              state: ConsoleState(
                dir: '/data',
                addr: '127.0.0.1:8099',
                serverBinary: '/bin/summareader-sync',
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('When it starts'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Install…'), 200);
      expect(find.text('Install…'), findsOneWidget);
      expect(find.text('Start at login'), findsWidgets);
    });
  });
}
