import 'package:pokrov_runtime_engine/runtime_engine.dart';

typedef TunnelRate = ({DateTime time, int? down, int? up});

/// A user session can span several independent native counter origins.
/// History is local to this process and stores no destinations or account data.
class TunnelSession {
  DateTime? started;
  int? bytes;
  final List<TunnelRate> rates = [];
  int? _origin;
  int _lastUp = 0;
  int _lastDown = 0;
  DateTime? _lastReading;

  void stop() {
    bytes = null;
    started = null;
    _origin = null;
    _lastUp = _lastDown = 0;
    _lastReading = null;
    rates.clear();
  }

  void pause(DateTime now) {
    if (_lastReading != null) _append((time: now, down: null, up: null));
    _lastReading = null;
  }

  void _append(TunnelRate rate) {
    rates.removeWhere((point) => rate.time.difference(point.time).inSeconds >= 60);
    rates.add(rate);
  }

  void record(RuntimeLiveStats reading, DateTime now) {
    final up = reading.uplinkTotalBytes;
    final down = reading.downlinkTotalBytes;
    if (!reading.available || up == null || down == null || up < 0 || down < 0) {
      pause(now);
      return;
    }
    final origin = reading.counterOrigin ?? reading.since?.millisecondsSinceEpoch;
    final first = bytes == null;
    final reset = first || _origin != origin || up < _lastUp || down < _lastDown ||
        reading.counterState == RuntimeTrafficCounterState.reset;
    if (first && reading.since != null && !reading.since!.isAfter(now) &&
        (started == null || reading.since!.isBefore(started!))) {
      started = reading.since;
    }
    started ??= now;
    final tx = reset ? up : up - _lastUp;
    final rx = reset ? down : down - _lastDown;
    bytes = (bytes ?? 0) + tx + rx;
    final ms = _lastReading == null ? 0 : now.difference(_lastReading!).inMilliseconds;
    final continuous = !reset && ms > 0 && ms < 2500 &&
        reading.counterState != RuntimeTrafficCounterState.overflow;
    _append((
      time: now,
      up: continuous ? reading.uplinkBps ?? (tx * 1000 / ms).round() : null,
      down: continuous ? reading.downlinkBps ?? (rx * 1000 / ms).round() : null,
    ));
    _origin = origin;
    _lastReading = now;
    _lastDown = down;
    _lastUp = up;
  }
}
