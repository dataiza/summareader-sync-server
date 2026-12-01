import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:summareader_sync_console/screens/api.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/screens/pairing.dart';
import 'package:summareader_sync_console/screens/pairing_dialogs.dart';

ConsoleState _web({List<PairedDevice> paired = const []}) => ConsoleState(
  dir: '',
  addr: 'sync.example:8099',
  running: true,
  desktop: false,
  fingerprint: 'ab' * 32,
  paired: paired,
);

Future<void> _show(
  WidgetTester tester,
  ConsoleState state, {
  VoidCallback? onLogout,
  Widget? footer,
}) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: ConsoleView(state: state, onLogout: onLogout, footer: footer),
    ),
  ),
);

void main() {
  testWidgets('the web page draws no desktop control', (tester) async {
    await _show(tester, _web(), onLogout: () {});
    for (final text in [
      'Start',
      'Stop',
      'Open PocketBase dashboard',
      'Configuration',
    ]) {
      expect(find.text(text), findsNothing);
    }
    expect(find.textContaining('No summareader-sync'), findsNothing);
    expect(find.text('Log out'), findsOneWidget);
    expect(find.text('Running on https://sync.example:8099'), findsOneWidget);
  });

  test('the web page says https without a fingerprint', () {
    // An authority signed the certificate, so there is nothing to compare,
    // but the page is still only ever served over TLS.
    final state = ConsoleState(
      dir: '',
      addr: 'sync.example',
      running: true,
      desktop: false,
    );
    expect(state.statusLine, 'Running on https://sync.example');
  });

  testWidgets('Log out calls back', (tester) async {
    var count = 0;
    await _show(tester, _web(), onLogout: () => count++);
    await tester.tap(find.text('Log out'));
    expect(count, 1);
  });

  testWidgets('the footer is drawn after the devices', (tester) async {
    await _show(tester, _web(), footer: const Text('X'));
    expect(find.text('X'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('X')).dy,
      greaterThan(tester.getTopLeft(find.text('Devices')).dy),
    );
  });

  testWidgets('the page fits a phone', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _show(
      tester,
      _web(
        paired: [
          for (var i = 0; i < 3; i++)
            PairedDevice(id: 'd$i', label: 'long label ' * 6),
        ],
      ),
      onLogout: () {},
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the server\'s code is drawn as the server sent it', (
    tester,
  ) async {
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
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showServerCode(
              context,
              server: 'https://sync.example',
              token: 't',
              fingerprint: 'ab' * 32,
              first: false,
            ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump(const Duration(milliseconds: 300));
    // QrImageView keeps its data private, so the code is read where the same
    // variable is copied: the button beside it.
    expect(find.byType(QrImageView), findsOneWidget);
    await tester.tap(find.text('Copy code'));
    await tester.pump();
    expect(
      copied.single,
      pairingPayload('https://sync.example', 't', fingerprint: 'ab' * 32),
    );
    // copySecret clears the clipboard a minute later.
    await tester.pump(const Duration(seconds: 61));
    expect(find.text('Which address the code names:'), findsNothing);
    expect(find.textContaining('does not carry the key'), findsOneWidget);
    expect(find.textContaining('Account'), findsNothing);
  });
}
