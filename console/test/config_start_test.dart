import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/src/config.dart';
import 'package:summareader_sync_console/src/console_screen.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/service.dart';
import 'package:summareader_sync_console/src/service_cli.dart';

/// The window starts its server from the config file and nothing else, so the
/// tokens live in that file and the web page password can be shown, copied and
/// changed from the window.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('config-start'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('the argv names the config file and nothing else', () {
    final argv = serveArgv('/b/s', '/c/summareader-sync.json');
    expect(argv, ['/b/s', 'serve', '--config=/c/summareader-sync.json']);
    expect(supervisedArgv('/b/s', '/c/summareader-sync.json', 7), [
      ...argv,
      '--supervisor-pid=7',
    ]);
    expect(argv.join(' '), isNot(contains('--http')));
    expect(argv.join(' '), isNot(contains('--dir')));
  });

  test('ensureConfig writes all four keys, readable by its owner', () {
    final data = '${dir.path}/elsewhere';
    final written = ensureConfig(
      dir.path,
      addr: '127.0.0.1:8099',
      dataDir: data,
      tokens: const Tokens(metrics: 'm', operator: 'o'),
    );

    expect(written, {
      'http': '127.0.0.1:8099',
      'dir': data,
      'operator_token': 'o',
      'metrics_token': 'm',
    });
    expect(readConfig(dir.path), written);
    final mode = File(configPath(dir.path)).statSync().mode & 0x1ff;
    expect(mode, 0x180, reason: 'want 0600');
  });

  test('ensureConfig keeps what the file already says', () {
    saveConfig(dir.path, {'http': '0.0.0.0:9000', 'operator_token': 'kept'});

    final written = ensureConfig(
      dir.path,
      addr: '127.0.0.1:8099',
      dataDir: dir.path,
      tokens: const Tokens(metrics: 'm', operator: 'o'),
    );

    expect(written['http'], '0.0.0.0:9000');
    expect(written['operator_token'], 'kept');
    expect(written['metrics_token'], 'm');
    // Said even when it is the config's own directory: the server reads a
    // file with no `dir` as the default library, not the file's directory.
    expect(written['dir'], dir.path);
  });

  // A window started with --dir=X keeps its file and its library in X. The
  // server it starts is handed only --config, so without the key it opened
  // the default library instead.
  test('a window started with --dir names that directory in the file', () {
    final x = '${dir.path}/x';
    final dirs = resolveDirs(['--dir=$x'], {'HOME': '${dir.path}/home'});
    ensureConfig(
      dirs.config,
      addr: '127.0.0.1:8099',
      dataDir: dirs.data,
      tokens: const Tokens(metrics: 'm', operator: 'o'),
    );
    expect(readConfig(x)['dir'], x);
  });

  test('the tokens are no longer handed over in the environment', () {
    const tokens = Tokens(metrics: 'm', operator: 'o');
    expect(() => (tokens as dynamic).environment, throwsNoSuchMethodError);
  });

  test('Start at login fills the file, then has the command install', () async {
    final ran = <List<String>>[];
    await installService(
      ServiceConfig(
        exe: '/home/u/.local/bin/summareader-sync',
        addr: '127.0.0.1:8099',
        dir: '/data',
        configDir: dir.path,
        tokens: const Tokens(metrics: 'm', operator: 'o'),
      ),
      ServiceCli(
        '/mnt/summareader-sync',
        run: (exe, args) async {
          ran.add([exe, ...args]);
          return ProcessResult(0, 0, '', '');
        },
      ),
    );

    // The service runs the file, so the file holds what it needs first.
    expect(readConfig(dir.path)['operator_token'], 'o');
    expect(readConfig(dir.path)['dir'], '/data');
    // And the binary it runs is the one chosen for the unit, not the one the
    // command is run from.
    expect(ran.single, [
      '/mnt/summareader-sync',
      'service',
      'install',
      '--user',
      '--config=${configPath(dir.path)}',
      '--exe=/home/u/.local/bin/summareader-sync',
    ]);
  });

  /// Starts a stand-in server that writes down its argv, and whether it was
  /// handed a token in its environment, and returns what it wrote.
  Future<String> startSeen({bool httpFlag = false}) async {
    final out = File('${dir.path}/seen');
    final exe = File('${dir.path}/fake-server')
      ..writeAsStringSync(
        '#!/bin/sh\n'
        'echo "\$@" > "${out.path}"\n'
        // Whether there is one, never its value.
        'env | grep -q "^SUMMAREADER_[A-Z]*_TOKEN=" && echo token >> "${out.path}"\n',
      );
    await Process.run('chmod', ['755', exe.path]);

    final server = SyncServer(
      exe: exe.path,
      dir: dir.path,
      configDir: dir.path,
      httpFlag: httpFlag,
      tokens: const Tokens(metrics: 'm', operator: 'o'),
      addr: '127.0.0.1:8123',
      managedBy: () => false,
    );
    await server.start();
    for (var i = 0; i < 100 && !out.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return out.readAsStringSync().trim();
  }

  test(
    'start runs the config file, with no token in the environment',
    () async {
      if (Platform.isWindows) return;
      expect(
        await startSeen(),
        'serve --config=${configPath(dir.path)} --supervisor-pid=$pid',
      );
      expect(readConfig(dir.path)['operator_token'], 'o');
      expect(readConfig(dir.path)['metrics_token'], 'm');
    },
  );

  test('a window started with --http hands its server the same flag', () async {
    if (Platform.isWindows) return;
    saveConfig(dir.path, {'http': '0.0.0.0:9999'});
    expect(
      await startSeen(httpFlag: true),
      'serve --config=${configPath(dir.path)} --supervisor-pid=$pid '
      '--http=127.0.0.1:8123',
    );
    // A flag, not a setting: the file keeps its own.
    expect(readConfig(dir.path)['http'], '0.0.0.0:9999');
  });

  // The page saves `http` to the file and says it takes effect at the next
  // start; that start has to listen where the file now says.
  test('start takes the address the file says', () async {
    saveConfig(dir.path, {'http': '0.0.0.0:9000'});
    SyncServer server({required bool httpFlag}) => SyncServer(
      exe: null,
      dir: dir.path,
      httpFlag: httpFlag,
      tokens: const Tokens(metrics: 'm', operator: 'o'),
      addr: '127.0.0.1:8099',
      managedBy: () => false,
    );

    final fromFile = server(httpFlag: false);
    await expectLater(fromFile.start(), throwsException);
    expect(fromFile.addr, '0.0.0.0:9000');

    // A flag somebody typed still wins over the file.
    final flagged = server(httpFlag: true);
    await expectLater(flagged.start(), throwsException);
    expect(flagged.addr, '127.0.0.1:8099');
  });

  group('changing the web page password', () {
    SyncServer serverWith(String operator) => SyncServer(
      exe: null,
      dir: dir.path,
      tokens: Tokens(metrics: 'm', operator: operator),
      addr: '127.0.0.1:8099',
      managedBy: () => false,
    );

    test('writes a new one and restarts a server this window owns', () async {
      saveConfig(dir.path, {'http': 'a:1', 'operator_token': 'old'});
      final server = serverWith('old');
      var restarts = 0;

      await changePassword(
        server,
        running: true,
        restart: () async => restarts++,
      );

      expect(server.tokens.operator, isNot('old'));
      expect(server.tokens.metrics, 'm');
      expect(readConfig(dir.path)['operator_token'], server.tokens.operator);
      expect(readConfig(dir.path)['http'], 'a:1');
      expect(restarts, 1);
    });

    // The window's restart rewrites the unit from the server's tokens first,
    // and a container's unit carries them: written before the server held the
    // new one, it went on with the old password.
    test('a container unit rewritten on the way carries the new one', () async {
      final server = serverWith('old');
      var unit = '';

      await changePassword(
        server,
        running: true,
        restart: () async => unit = renderUnit(
          ServiceConfig(
            exe: '/bin/s',
            addr: server.addr,
            dir: dir.path,
            tokens: server.tokens,
            compose: '/x/docker-compose.yml',
          ),
        ),
      );

      expect(unitEnv(unit, operatorEnv), server.tokens.operator);
      expect(unitEnv(unit, operatorEnv), isNot('old'));
    });

    test('leaves a stopped server stopped', () async {
      var restarts = 0;
      await changePassword(
        serverWith('old'),
        running: false,
        restart: () async => restarts++,
      );
      expect(restarts, 0);
    });

    test('leaves a system service alone', () async {
      var restarts = 0;
      await changePassword(
        serverWith('old'),
        running: true,
        systemService: true,
        restart: () async => restarts++,
      );
      expect(restarts, 0);
    });
  });

  testWidgets('the password row is masked until shown', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleView(
            state: const ConsoleState(
              dir: '/data',
              addr: '127.0.0.1:8099',
              password: 'abc',
            ),
            onCopyPassword: () {},
            onChangePassword: () {},
          ),
        ),
      ),
    );
    await tester.tap(find.text('Configuration'));
    await tester.pumpAndSettle();

    expect(find.text('Web page password'), findsOneWidget);
    expect(find.text('abc'), findsNothing);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Change'), findsOneWidget);

    await tester.ensureVisible(find.text('Show'));
    await tester.tap(find.text('Show'));
    await tester.pump();
    expect(find.text('abc'), findsOneWidget);
  });

  testWidgets('without the callbacks there is no password row', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ConsoleView(
            state: ConsoleState(
              dir: '/data',
              addr: '127.0.0.1:8099',
              password: 'abc',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Configuration'));
    await tester.pumpAndSettle();
    expect(find.text('Web page password'), findsNothing);
  });

  testWidgets('Copy in the window puts the file\'s password on the clipboard', (
    tester,
  ) async {
    saveConfig(dir.path, {'operator_token': 'abc'});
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

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConsoleScreen(
            dir: dir.path,
            configDir: dir.path,
            addr: '127.0.0.1:8099',
            environment: {'HOME': dir.path, 'XDG_DATA_HOME': ''},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Configuration'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Copy'));
    await tester.tap(find.text('Copy'));
    await tester.pump();

    expect(copied, ['abc']);
    // copySecret takes it off the clipboard a minute later.
    await tester.pump(const Duration(seconds: 61));
  });
}
