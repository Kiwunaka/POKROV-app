part of pokrov_app_shell;

/// Only the small stats view repaints for a sample. The session itself belongs
/// to the connection manager, so navigating away cannot reset its counters.
class _TrafficPanel extends StatefulWidget {
  const _TrafficPanel({required this.session, required this.connected, required this.read,
    required this.speed, required this.desktop});

  final TunnelSession session;
  final bool connected;
  final Future<RuntimeLiveStats> Function() read;
  final _ConnectionSpeedController speed;
  final bool desktop;

  @override
  State<_TrafficPanel> createState() => _TrafficPanelState();
}

class _TrafficPanelState extends State<_TrafficPanel> with WidgetsBindingObserver {
  Timer? _timer;
  bool _active = true;
  bool _visible = true;
  bool _reading = false;
  bool _missing = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _active = state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.of(context);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    _sync();
  }

  @override
  void didUpdateWidget(_TrafficPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.session != oldWidget.session || widget.connected != oldWidget.connected) {
      _stop();
      _sync();
    }
  }

  void _stop() {
    _revision++;
    _timer?.cancel();
    _timer = null;
    widget.session.pause(DateTime.now());
  }

  void _sync() {
    if (!widget.connected || !_visible || !_active) {
      if (_timer != null) _stop();
      return;
    }
    if (_timer != null) return;
    _missing = false;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_sample()));
    unawaited(_sample());
  }

  Future<void> _sample() async {
    if (_reading) return;
    _reading = true;
    final request = _revision;
    var stats = const RuntimeLiveStats.unavailable();
    try {
      stats = await widget.read();
    } on Object {
      // A missed reading is a gap, never evidence that traffic was idle.
    } finally {
      _reading = false;
    }
    if (!mounted || request != _revision || !widget.connected || widget.session.started == null) return;
    setState(() {
      _missing = !stats.available || stats.downlinkTotalBytes == null || stats.uplinkTotalBytes == null ||
          stats.counterState == RuntimeTrafficCounterState.overflow;
      widget.session.record(stats, DateTime.now());
    });
  }

  @override
  void dispose() {
    _stop();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    if (!widget.desktop && session.started == null) return const SizedBox.shrink();
    return ui.SessionStatistics(
      compact: !widget.desktop,
      started: session.started, bytes: session.bytes, rates: List.of(session.rates),
      connected: widget.connected, missing: _missing,
      speedTest: _ConnectionSpeedCard(controller: widget.speed, dashboard: true),
    );
  }
}
