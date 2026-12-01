import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/src/config.dart';
import 'package:summareader_sync_console/src/console_screen.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/service.dart';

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
    // The data directory is the config's own, so there is nothing to say.
    expect(written.containsKey('dir'), isFalse);
  });

  test('the tokens are no longer handed over in the environment', () {
    const tokens = Tokens(metrics: 'm', operator: 'o');
    expect(() => (tokens as dynamic).environment, throwsNoSuchMethodError);
  });

  test('a unit runs the config file and carries no token', () {
    final unit = renderUnit(
      ServiceConfig(
        exe: '/bin/s',
        addr: '127.0.0.1:8099',
        dir: '/data',
        configDir: '/conf',
        tokens: const Tokens(metrics: 'm', operator: 'o'),
      ),
    );
    expect(unit, contains('ExecStart=/bin/s serve --config=/conf/$configName'));
    expect(unit, isNot(contains('TOKEN')));
    expect(unit, contains('ReadWritePaths=/data /conf'));
  });

  test('start runs the config file, with no token in the environment', () async {
    if (Platform.isWindows) return;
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
      tokens: const Tokens(metrics: 'm', operator: 'o'),
      addr: '127.0.0.1:8123',
      managedBy: () => false,
    );
    await server.start();
    for (var i = 0; i < 100 && !out.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(
      out.readAsStringSync().trim(),
      'serve --config=${configPath(dir.path)} --supervisor-pid=$pid',
    );
    expect(readConfig(dir.path)['operator_token'], 'o');
    expect(readConfig(dir.path)['metrics_token'], 'm');
  });

  group('changing the web page password', () {
    test('writes a new one and restarts a server this window owns', () async {
      saveConfig(dir.path, {'http': 'a:1', 'operator_token': 'old'});
      var restarts = 0;

      final next = await changePassword(
        dir.path,
        const Tokens(metrics: 'm', operator: 'old'),
        running: true,
        restart: () async => restarts++,
      );

      expect(next.operator, isNot('old'));
      expect(next.metrics, 'm');
      expect(readConfig(dir.path)['operator_token'], next.operator);
      expect(readConfig(dir.path)['http'], 'a:1');
      expect(restarts, 1);
    });

    test('leaves a stopped server stopped', () async {
      var restarts = 0;
      await changePassword(
        dir.path,
        const Tokens(metrics: 'm', operator: 'old'),
        running: false,
        restart: () async => restarts++,
      );
      expect(restarts, 0);
    });

    test('leaves a system service alone', () async {
      var restarts = 0;
      await changePassword(
        dir.path,
        const Tokens(metrics: 'm', operator: 'old'),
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
