import 'package:flutter_test/flutter_test.dart';
import 'package:summareader_sync_console/screens/session.dart';

void main() {
  final t = DateTime.fromMillisecondsSinceEpoch(1764500000000);

  test('a session round-trips', () {
    final s = Session('secret', const Duration(minutes: 60), t);
    final back = Session.decode(s.encode())!;
    expect(back.password, 'secret');
    expect(back.idle, const Duration(minutes: 60));
    expect(back.last, t);
  });

  test('expired at the limit, not before', () {
    final s = Session('secret', const Duration(minutes: 60), t);
    expect(s.expired(t.add(const Duration(minutes: 59, seconds: 59))), isFalse);
    expect(s.expired(t.add(const Duration(minutes: 60))), isTrue);
  });

  test('rubbish is no session', () {
    expect(Session.decode('{'), isNull);
    expect(Session.decode('{"password":""}'), isNull);
    expect(Session.decode(null), isNull);
    expect(Session.decode('{"password":"p","idleMs":1,"last":9e18}'), isNull);
    expect(Session.decode('{"password":"p","idleMs":1e999,"last":1}'), isNull);
  });
}
