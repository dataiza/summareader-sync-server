import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:summareader_sync_console/screens/api.dart';

ServerApi apiOver(
  MockClientHandler handler, {
  void Function()? onUnauthorized,
}) => ServerApi(
  MockClient(handler),
  Uri.parse('https://host:1'),
  't',
  onUnauthorized: onUnauthorized,
);

void main() {
  test('a refusal comes back in the server\'s own words', () async {
    final api = apiOver(
      (_) async => http.Response(
        jsonEncode({'error': 'name taken'}),
        409,
        headers: {'content-type': 'application/json'},
      ),
    );
    expect(await api.rename('d', 'x'), 'name taken');
  });

  test('a refusal without words names the status', () async {
    final api = apiOver((_) async => http.Response('oops', 500));
    expect(await api.rename('d', 'x'), 'the server refused that (500)');
  });

  test('an unreachable server is status 0', () async {
    final api = apiOver((_) async => throw http.ClientException('down'));
    expect(await api.send('GET', '/overview'), (0, null));
    expect(await api.revoke('d'), 'could not reach the server');
  });

  test('the token goes in the header', () async {
    late http.Request seen;
    final api = apiOver((request) async {
      seen = request;
      return http.Response('{}', 200);
    });
    expect(await api.rename('d', 'x'), isNull);
    expect(seen.headers['Authorization'], 'Bearer t');
    expect(seen.headers['Content-Type'], startsWith('application/json'));
    expect(jsonDecode(seen.body), {'device': 'd', 'label': 'x'});
    expect(seen.url.path, '/operator/rename');
  });

  test('a 401 calls onUnauthorized once', () async {
    var calls = 0;
    final api = apiOver(
      (_) async => http.Response('{}', 401),
      onUnauthorized: () => calls++,
    );
    expect((await api.send('GET', '/overview')).$1, 401);
    expect(calls, 1);
  });

  test('a server that stops talking is given up on', () {
    fakeAsync((async) {
      final api = apiOver((_) => Completer<http.Response>().future);
      var done = false;
      Map<String, dynamic>? result = const {'x': 1};
      api.getJson('/overview').then((value) {
        done = true;
        result = value;
      });
      async.elapse(const Duration(seconds: 3));
      expect(done, isFalse);
      async.elapse(const Duration(seconds: 1));
      expect(done, isTrue);
      expect(result, isNull);
    });
  });
}
