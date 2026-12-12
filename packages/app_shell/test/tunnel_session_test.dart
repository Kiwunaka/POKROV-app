import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/src/features/home/tunnel_session.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

void main() {
  test('a country change and network repair preserve usage until a manual stop', () {
    final session = TunnelSession();
    final start = DateTime.utc(2026, 12, 12);
    void sample(int second, int origin, int mb) => session.record(
      RuntimeLiveStats(available: true, counterOrigin: origin,
        uplinkTotalBytes: 0, downlinkTotalBytes: mb * 1024 * 1024,
        counterState: RuntimeTrafficCounterState.available),
      start.add(Duration(seconds: second)),
    );
    sample(0, 1, 800);
    sample(1, 1, 800);
    expect(session.rates.last.down, 0);
    sample(2, 2, 120);
    expect(session.rates.last.down, isNull);
    session.record(const RuntimeLiveStats.unavailable(), start.add(const Duration(seconds: 3)));
    sample(4, 3, 30);
    expect(session.bytes, 950 * 1024 * 1024);
    expect(session.started, start);
    session.stop();
    sample(5, 4, 10);
    expect(session.bytes, 10 * 1024 * 1024);
    expect(session.started, start.add(const Duration(seconds: 5)));
    expect(session.rates, hasLength(1));
    sample(6, 5, 20);
    expect(session.bytes, 30 * 1024 * 1024);
    expect(session.rates.last.down, isNull);
    sample(7, 5, 21);
    expect(session.rates.last.down, 1024 * 1024);
    session.record(const RuntimeLiveStats(available: true, counterOrigin: 5,
      uplinkTotalBytes: 0, downlinkTotalBytes: 22 * 1024 * 1024,
      counterState: RuntimeTrafficCounterState.overflow), start.add(const Duration(seconds: 8)));
    expect(session.bytes, 32 * 1024 * 1024, reason: 'an unavailable rate does not invalidate byte totals');
    expect(session.rates.last.down, isNull);
    session.pause(start.add(const Duration(seconds: 8)));
    sample(80, 5, 25);
    expect(session.bytes, 35 * 1024 * 1024);
    expect(session.rates.last.down, isNull);
    expect(session.rates, hasLength(1));
  });
}
