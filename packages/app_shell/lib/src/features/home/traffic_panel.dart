part of pokrov_app_shell;

/// Only the small stats view repaints for a sample. The session itself belongs
/// to the connection manager, so navigating away cannot reset its counters.
class _TrafficPanel extends StatefulWidget {
  const _TrafficPanel({required this.session, required this.connected, required this.stopping, required this.read,
    required this.speedTest, required this.desktop});

  final TunnelSession session;
  final bool connected;
  final bool stopping;
  final Future<RuntimeLiveStats> Function() read;
  final Widget speedTest;
  final bool desktop;

  @override
  State<_TrafficPanel> createState() => _TrafficPanelState();
}

class _TrafficPanelState extends State<_TrafficPanel> with WidgetsBindingObserver {
  Timer? _timer;
  Timer? _retry;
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
    // On desktop an unfocused window can still be visible beside another app.
    // Its animations pause, but the live counters must keep updating.
    _visible = widget.desktop ? Visibility.of(context) : TickerMode.of(context);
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
    _retry?.cancel();
    _retry = null;
    // A tab switch only hides the graph. The next reading can still be
    // continuous. TunnelSession handles long gaps and counter changes.
    if (!widget.connected) widget.session.pause(DateTime.now());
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

  Future<void> _sample({bool retry = false}) async {
    if (_reading) return;
    _retry?.cancel();
    _retry = null;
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
    // The Windows service may be maintaining the route at the sampling
    // instant. Retry within this second, never interpolate a missed sample.
    if (widget.desktop && !retry && !stats.available) {
      _retry = Timer(const Duration(milliseconds: 180), () => unawaited(_sample(retry: true)));
      return;
    }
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
      connected: widget.connected, stopping: widget.stopping, missing: _missing,
      speedTest: widget.speedTest,
    );
  }
}
