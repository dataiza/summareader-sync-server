import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:summareader_sync_console/screens/api.dart';
import 'package:summareader_sync_console/screens/console_view.dart';
import 'package:summareader_sync_console/screens/pairing.dart';
import 'package:summareader_sync_console/screens/pairing_dialogs.dart';
import 'package:summareader_sync_console/screens/version.dart';
import 'package:summareader_ui/summareader_ui.dart';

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
  _qrIsDarkOnLight();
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

  testWidgets('the footer is drawn after the libraries', (tester) async {
    await _show(tester, _web(), footer: const Text('X'));
    expect(find.text('X'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('X')).dy,
      greaterThan(tester.getTopLeft(find.text('Libraries')).dy),
    );
  });

  // The owner saw no title on the page. On a phone, or a browser window
  // narrower than about 660 pixels, the title was cut to "SummaR…": the
  // text is found, so a test looking for it passed, but most of it was not
  // drawn. Whole, at every width.
  for (final width in [320.0, 380.0, 600.0, 1280.0]) {
    testWidgets('the whole title and the version are drawn at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _show(tester, _web(), onLogout: () {});
      final title = find.text('SummaReader Sync Server');
      expect(title, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
        isFalse,
      );
      expect(find.text(consoleVersion), findsOneWidget);
      expect(tester.getTopLeft(title).dy, lessThan(80));
      // On a phone the control goes under the title, which then has the
      // whole width: below 600 of column, inside the page's 26 a side.
      final logout = tester.getTopLeft(find.text('Log out')).dy;
      final under = logout > tester.getBottomLeft(title).dy;
      expect(under, width - 52 < 600);
    });
  }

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
            onPressed: () => showInvite(
              context,
              code: 'ABCDEFGH',
              expires: DateTime(2026, 12, 1, 10, 15),
              payload: invitePayload(
                'https://sync.example',
                'ABCDEFGH',
                fingerprint: 'ab' * 32,
              ),
              fingerprint: 'ab' * 32,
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
    // The tap says it worked, then the button goes back to what it was.
    expect(find.text('Copied'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Copied'), findsNothing);
    expect(find.text('Copy code'), findsOneWidget);
    expect(
      copied.single,
      invitePayload('https://sync.example', 'ABCDEFGH', fingerprint: 'ab' * 32),
    );
    // copySecret clears the clipboard a minute later.
    await tester.pump(const Duration(seconds: 61));
    expect(find.text('Which address the code names:'), findsNothing);
    expect(find.text('ABCD-EFGH'), findsOneWidget);
  });

  group('the code can be enlarged', () {
    Future<void> openCode(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showInvite(
                context,
                code: 'ABCDEFGH',
                expires: DateTime(2026, 12, 1, 10, 15),
                payload: invitePayload('https://sync.example', 'ABCDEFGH'),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> enlarge(WidgetTester tester) async {
      await tester.tap(find.byType(PairingQr));
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('clicking the code enlarges it', (tester) async {
      await openCode(tester);
      expect(find.byType(PairingQr), findsOneWidget);
      await enlarge(tester);
      expect(find.byType(PairingQr), findsNWidgets(2));
      final big = tester.getSize(find.byType(PairingQr).last);
      // 0.4 of the 800 shorter side, less the frame's padding: large enough
      // for a camera across a desk, and not the whole screen.
      expect(big.width, inInclusiveRange(300, 320));
      expect(big.height, inInclusiveRange(300, 320));
      expect(find.text('Click anywhere to close'), findsOneWidget);
    });

    testWidgets('the enlarged code closes on a click and on Escape', (
      tester,
    ) async {
      await openCode(tester);
      await enlarge(tester);
      await tester.tap(find.text('Click anywhere to close'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PairingQr), findsOneWidget);
      await enlarge(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PairingQr), findsOneWidget);
      expect(find.text('Copy code'), findsOneWidget);
    });

    testWidgets('a second close during the exit leaves the dialog open', (
      tester,
    ) async {
      await openCode(tester);
      await enlarge(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Copy code'), findsOneWidget);
    });

    testWidgets('Enter on the focused small code enlarges it', (tester) async {
      await openCode(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PairingQr), findsNWidgets(2));
    });

    testWidgets('the enlarged code carries the same payload', (tester) async {
      await openCode(tester);
      await enlarge(tester);
      final codes = tester.widgetList<PairingQr>(find.byType(PairingQr));
      expect(codes.last.data, codes.first.data);
    });
  });
}

/// A camera reads dark squares on a light ground. The dark theme reverses the
/// neutral ramp, and a code drawn from it came out light on dark, which phones
/// did not recognise.
void _qrIsDarkOnLight() {
  for (final brightness in Brightness.values) {
    testWidgets('the pairing code is black on white in $brightness', (
      tester,
    ) async {
      Ar.use(brightness);
      addTearDown(() => Ar.use(Brightness.light));
      await tester.pumpWidget(
        const MaterialApp(home: PairingQr(data: 'x', size: 180)),
      );
      final qr = tester.widget<QrImageView>(find.byType(QrImageView));
      expect(qr.backgroundColor, const Color(0xFFFFFFFF));
      expect(qr.eyeStyle.color, const Color(0xFF000000));
      expect(qr.dataModuleStyle.color, const Color(0xFF000000));
    });
  }
}
