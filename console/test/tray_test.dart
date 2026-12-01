import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:summareader_sync_console/src/console_screen.dart';
import 'package:summareader_sync_console/src/second_launch.dart';
import 'package:summareader_sync_console/src/server.dart';
import 'package:summareader_sync_console/src/service.dart';
import 'package:summareader_sync_console/src/tray.dart';

/// The tray icon, and the window that closes into it.
///
/// The two plugins themselves are tried by hand: they need a desktop, and on
/// Linux a panel that shows status icons. What is tested is what the console
/// decides — when there is a tray, what closing and Quit do, and that a window
/// hidden in the tray comes back when the console is started again.
void main() {
  group('whether there is a tray', () {
    ProcessResult said(String out) => ProcessResult(0, 0, out, '');

    test('a watcher on the session bus is a tray', () async {
      expect(
        await trayAvailable(run: (_, _) async => said('(true,)\n')),
        isTrue,
      );
    });

    test('no watcher is no tray', () async {
      expect(
        await trayAvailable(run: (_, _) async => said('(false,)\n')),
        isFalse,
      );
    });

    test('no gdbus is no tray', () async {
      expect(
        await trayAvailable(
          run: (_, _) async => throw const ProcessException('gdbus', []),
        ),
        isFalse,
      );
    });
  }, skip: !Platform.isLinux);

  group('handing the close button to the tray', () {
    Future<(bool, bool)> attempt({
      required bool available,
      required bool shown,
    }) async {
      var hooked = false;
      final up = await closeIntoTray(
        available: () async => available,
        showTray: () async => shown,
        hookClose: () => hooked = true,
      );
      return (up, hooked);
    }

    test('an icon that is up takes it', () async {
      expect(await attempt(available: true, shown: true), (true, true));
    });

    test('an icon the plugin could not make does not', () async {
      expect(await attempt(available: true, shown: false), (false, false));
    });

    test('no tray does not', () async {
      expect(await attempt(available: false, shown: true), (false, false));
    });
  });

  group('stopping on the way out', () {
    test('a server this window started is stopped', () async {
      final server = _Server(managed: false);
      await server.stopIfOwned();
      expect(server.stopped, isTrue);
    });

    test('a server a service owns is left running', () async {
      final server = _Server(managed: true);
      await server.stopIfOwned();
      expect(server.stopped, isFalse);
    });
  });

  group('the window', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('tray'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> open(WidgetTester tester, _Window window) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConsoleScreen(
              dir: dir.path,
              configDir: dir.path,
              addr: '127.0.0.1:8099',
              environment: {'HOME': dir.path, 'XDG_DATA_HOME': ''},
              window: window,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> startingPage(WidgetTester tester) async {
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('When it starts'));
      await tester.pumpAndSettle();
    }

    const warning =
        'Closing this window stops the server. To keep it running, turn on '
        'Start at login.';

    testWidgets('with a tray, closing hides the window and quits nothing', (
      tester,
    ) async {
      final window = _Window(tray: true);
      await open(tester, window);

      window.onClose!();
      expect(window.calls, ['hide']);

      await startingPage(tester);
      expect(find.text(warning), findsNothing);
    });

    testWidgets('without a tray, the page says closing stops the server', (
      tester,
    ) async {
      final window = _Window(tray: false);
      await open(tester, window);

      await startingPage(tester);
      expect(find.text(warning), findsOneWidget);
    });

    testWidgets('Open brings the window back, Quit ends the console', (
      tester,
    ) async {
      final window = _Window(tray: true);
      await open(tester, window);

      window.onOpen!();
      expect(window.calls, ['bringBack']);

      await tester.runAsync(() => window.onQuit!());
      expect(window.calls, ['bringBack', 'quit']);
    });

    // Review Focus 4: closed into the tray, then launched again.
    testWidgets('a second launch shows a window hidden in the tray', (
      tester,
    ) async {
      final window = _Window(tray: true);
      await open(tester, window);
      window.onClose!();

      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        launchChannel.name,
        launchChannel.codec.encodeMethodCall(
          MethodCall('launched', {
            'path': ownLaunchPath({'HOME': dir.path}),
            'version': ownLaunchVersion,
            'args': <String>[],
          }),
        ),
        (_) {},
      );
      await tester.pump();

      expect(window.calls, ['hide', 'bringBack']);
    });
  });
}

/// The window's controls, recorded rather than performed.
class _Window implements WindowControls {
  _Window({required this.tray});

  final bool tray;
  final calls = <String>[];
  VoidCallback? onOpen;
  VoidCallback? onClose;
  Future<void> Function()? onQuit;

  @override
  Future<bool> keepInTray({
    required VoidCallback onOpen,
    required Future<void> Function() onQuit,
    required VoidCallback onClose,
  }) async {
    if (!tray) return false;
    this.onOpen = onOpen;
    this.onQuit = onQuit;
    this.onClose = onClose;
    return true;
  }

  @override
  void hide() => calls.add('hide');

  @override
  void bringBack() => calls.add('bringBack');

  @override
  void quit() => calls.add('quit');
}

/// A server whose stop is only noted.
class _Server extends SyncServer {
  _Server({required bool managed})
    : super(
        exe: null,
        dir: '/nowhere',
        tokens: const Tokens(operator: 'o', metrics: 'm'),
        addr: '127.0.0.1:8099',
        managedBy: () => managed,
      );

  bool stopped = false;

  @override
  Future<void> stop() async => stopped = true;
}
