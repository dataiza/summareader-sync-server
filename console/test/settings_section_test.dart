import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:summareader_sync_console/screens/api.dart';
import 'package:summareader_sync_console/screens/settings_section.dart';

Map<String, Object?> _row(
  String key,
  Object? value, {
  String source = 'default',
  bool editable = false,
  bool? set,
}) => {
  'key': key,
  'value': value,
  'source': source,
  'editable': editable,
  'set': ?set,
};

List<Map<String, Object?>> _settings() => [
  _row('http', '127.0.0.1:8099', editable: true),
  _row('public_url', 'https://a.example', editable: true),
  _row('pair_idle_minutes', 15, editable: true),
  _row('name', 'Home', source: 'flag'),
  _row('dir', '/data', source: 'env'),
  _row('operator_token', null, source: 'env', set: true),
  _row('metrics_token', null, set: false),
  _row('tls_cert', '', source: 'file'),
];

Future<(List<(String, Object?)>, int)> _pump(
  WidgetTester tester, {
  int getStatus = 200,
  int putStatus = 200,
  Object putBody = const {'saved': [], 'restart': true},
  VoidCallback? onUnauthorized,
  List<Map<String, Object?>>? settings,
  Set<String> omit = const {},
}) async {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final puts = <(String, Object?)>[];
  var gets = 0;
  final client = MockClient((request) async {
    expect(request.headers['Authorization'], 'Bearer t');
    if (request.method == 'PUT') {
      puts.add((request.url.path, jsonDecode(request.body)));
      return http.Response(jsonEncode(putBody), putStatus);
    }
    gets++;
    return http.Response(
      jsonEncode({'path': '/c.json', 'settings': settings ?? _settings()}),
      getStatus,
    );
  });
  final api = ServerApi(client, Uri.parse('http://h'), 't');
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: SettingsSection(
            api: api,
            onUnauthorized: onUnauthorized ?? () {},
            omit: omit,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (puts, gets);
}

void main() {
  testWidgets('omitted keys are not drawn', (tester) async {
    await _pump(tester, omit: {'http'});
    expect(find.text('Address and port'), findsNothing);
    expect(find.text('Public address'), findsOneWidget);
    expect(find.text('Log out after (minutes)'), findsOneWidget);
    // Two fields left, not three.
    expect(find.byType(TextField), findsNWidgets(2));
  });

  testWidgets('read-only rows name their owner and tokens show no value', (
    tester,
  ) async {
    await _pump(tester);
    expect(find.text('Set on the command line.'), findsOneWidget);
    expect(
      find.text('Set by the environment — on Kubernetes, the Helm chart.'),
      findsWidgets,
    );
    expect(
      find.text(
        'Change this on the machine itself: in the window, the config file '
        'or the command line.',
      ),
      findsOneWidget,
    );
    // The environment-sourced token names its owner too, and shows no value.
    expect(
      find.text('Set by the environment — on Kubernetes, the Helm chart.'),
      findsNWidgets(2),
    );
    expect(find.text('Set'), findsOneWidget);
    expect(find.text('Not set'), findsOneWidget);
    expect(find.text('Web page password'), findsOneWidget);
  });

  testWidgets('saving sends only the changed keys', (tester) async {
    final (puts, _) = await _pump(tester);
    await tester.enterText(find.byType(TextField).at(2), '30');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(puts.single.$1, '/operator/config');
    expect(puts.single.$2, {'pair_idle_minutes': 30});
    expect(
      find.textContaining('Saved. Takes effect when the server restarts'),
      findsOneWidget,
    );
  });

  // The reload after a save reads what the server runs with, which is still
  // the old value: written back into the field, it looked as if the save had
  // not taken.
  testWidgets(
    'a saved value stays in its field, and the running one is named',
    (tester) async {
      await _pump(tester);
      await tester.enterText(find.byType(TextField).first, '0.0.0.0:9000');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('0.0.0.0:9000'), findsOneWidget);
      expect(find.textContaining('127.0.0.1:8099'), findsOneWidget);
    },
  );

  testWidgets('a public address is cleared by emptying its field', (
    tester,
  ) async {
    final (puts, _) = await _pump(tester);
    await tester.enterText(find.byType(TextField).at(1), '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(puts.single.$2, {'public_url': ''});
  });

  testWidgets('a setting with no value shows an empty field', (tester) async {
    final (puts, _) = await _pump(
      tester,
      settings: [
        _row('http', '127.0.0.1:8099', editable: true),
        _row('public_url', null, editable: true),
      ],
    );
    expect(find.text('null'), findsNothing);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(puts, isEmpty);
  });

  testWidgets('a refusal shows the server\'s sentence', (tester) async {
    await _pump(
      tester,
      putStatus: 409,
      putBody: {'error': 'http is set by the env', 'key': 'http'},
    );
    await tester.enterText(find.byType(TextField).first, '0.0.0.0:1');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('http is set by the env'), findsOneWidget);
    expect(find.textContaining('Saved.'), findsNothing);
  });

  testWidgets('a 400 shows beside the field it is about', (tester) async {
    await _pump(
      tester,
      putStatus: 400,
      putBody: {'error': 'must be 1 to 1440', 'key': 'pair_idle_minutes'},
    );
    await tester.enterText(find.byType(TextField).at(2), '0');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final message = find.text('must be 1 to 1440');
    expect(message, findsOneWidget);
    // Between its own field and the next row's label, not under Save.
    expect(
      tester.getTopLeft(message).dy,
      greaterThan(tester.getTopLeft(find.byType(TextField).at(2)).dy),
    );
    expect(
      tester.getTopLeft(message).dy,
      lessThan(tester.getTopLeft(find.text('Name')).dy),
    );
  });

  testWidgets('a 401 on reading signs out', (tester) async {
    var out = 0;
    await _pump(tester, getStatus: 401, onUnauthorized: () => out++);
    expect(out, 1);
    expect(find.text('The settings could not be read.'), findsOneWidget);
  });

  testWidgets('a 401 on saving signs out', (tester) async {
    var out = 0;
    await _pump(tester, putStatus: 401, onUnauthorized: () => out++);
    await tester.enterText(find.byType(TextField).first, '0.0.0.0:1');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(out, 1);
  });
}
