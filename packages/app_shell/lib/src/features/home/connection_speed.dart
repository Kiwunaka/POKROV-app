part of pokrov_app_shell;

typedef _SpeedTestRoute = ({
  MobileArtifactRuntimeEngine engine,
  String profile,
  int attempt
});

extension on _PokrovSeedShellState {
  _SpeedTestRoute? _speedTestRoute() {
    final engine = _connectionManager._runtimeEngine;
    final snapshot = _runtimeSnapshot;
    final profile = snapshot?.effectiveProfileDigest;
    if (engine is! MobileArtifactRuntimeEngine ||
        !const {HostPlatform.android, HostPlatform.windows}
            .contains(engine.hostPlatform) ||
        !const {RouteMode.fullTunnel, RouteMode.allExceptRu}
            .contains(_selectedRouteMode) ||
        _managedProfileDirty ||
        _runtimeBusy ||
        !_connectionPresentation.isVerified ||
        snapshot?.coreEgressValidated != true ||
        profile == null ||
        profile.isEmpty) {
      return null;
    }
    return (
      engine: engine,
      profile: profile,
      attempt: _connectionManager.attemptId
    );
  }
}

class _ConnectionSpeedController extends ChangeNotifier {
  _ConnectionSpeedController(this.readRoute);

  final _SpeedTestRoute? Function() readRoute;
  _SpeedTestRoute? _lastRoute;
  ({
    RuntimeConnectionSpeed result,
    DateTime time,
    _SpeedTestRoute route
  })? lastTest;
  bool running = false;
  bool _disposed = false;
  String? message;

  void syncRoute() {
    final route = readRoute();
    if (route == _lastRoute) return;
    _lastRoute = route;
    message = null;
    notifyListeners();
  }

  Future<void> start() async {
    final route = readRoute();
    if (route == null || running) return;
    running = true;
    message = null;
    notifyListeners();
    try {
      final result = await route.engine.measureConnectionSpeed(route.profile);
      if (_disposed) return;
      if (readRoute() != route) {
        message = 'Подключение изменилось. Запусти замер ещё раз.';
      } else if (result == null) {
        message = 'Замер не завершился. Попробуй ещё раз.';
      } else {
        lastTest = (result: result, time: DateTime.now(), route: route);
      }
    } finally {
      running = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _ConnectionSpeedCard extends StatelessWidget {
  const _ConnectionSpeedCard({required this.controller});

  final _ConnectionSpeedController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final route = controller.readRoute();
          final last = controller.lastTest;
          if (route == null && last == null && !controller.running)
            return const SizedBox.shrink();
          final palette = PokrovPalette.of(context);
          final text = Theme.of(context).textTheme;
          final recent = last?.route == route;
          return Container(
            key: const ValueKey('connection-speed-card'),
            width: double.infinity,
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: palette.surface,
              border: Border.all(color: palette.line),
              borderRadius: PokrovRadii.card,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Скорость VPN', style: text.titleSmall),
                if (last != null) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 14,
                    runSpacing: 4,
                    children: [
                      for (final measure in [
                        'Задержка ${last.result.latencyMs.round()} мс',
                        'Скачивание ${_speedMbps(last.result.downloadMbps)}',
                        'Отдача ${_speedMbps(last.result.uploadMbps)}',
                      ])
                        Text(measure,
                            style: text.bodySmall?.copyWith(
                                color: recent ? null : palette.muted)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                      '${_speedTestTime(last.time)}${recent ? '' : ' · предыдущий маршрут'}',
                      style: text.bodySmall?.copyWith(color: palette.muted)),
                ],
                if (route != null || controller.running) ...[
                  const SizedBox(height: 8),
                  Text('Короткий замер до сервера POKROV. Около 4 МБ за тест.',
                      style: text.bodySmall?.copyWith(color: palette.muted)),
                  const SizedBox(height: 4),
                  TextButton.icon(
                    key: const ValueKey('connection-speed-start'),
                    onPressed: route == null || controller.running
                        ? null
                        : controller.start,
                    icon: controller.running
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.speed_rounded, size: 20),
                    label: Text(
                        controller.running ? 'Измеряем…' : 'Измерить скорость'),
                  ),
                ],
                if (controller.message case final message?)
                  Semantics(
                      liveRegion: true,
                      child: Text(message, style: text.bodySmall)),
              ],
            ),
          );
        },
      );
}

String _speedMbps(double value) =>
    '${value.toStringAsFixed(value < 1 ? 2 : 1).replaceFirst('.', ',')} Мбит/с';

String _speedTestTime(DateTime time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
