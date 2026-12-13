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
    // At cold start the next profile still needs preparing. A verified tunnel
    // can already be running with the same profile the service has staged.
    final restored = _clientExperienceLoaded && _managedProfileRevision == 0 &&
        _connectionManager.attemptId == 0 && snapshot?.profileIdentityOrigin != null &&
        profile == snapshot?.stagedProfileDigest;
    if (engine is! MobileArtifactRuntimeEngine ||
        !const {HostPlatform.android, HostPlatform.windows}
            .contains(engine.hostPlatform) ||
        !const {RouteMode.fullTunnel, RouteMode.allExceptRu}
            .contains(_selectedRouteMode) ||
        (_managedProfileDirty && !restored) ||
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
    if (lastTest != null && lastTest!.route != route) {
      lastTest = null;
      message = 'Подключение изменилось. Запусти новый тест.';
    } else if (route == null) {
      message = null;
    }
    notifyListeners();
  }

  Future<void> start() async {
    final route = readRoute();
    if (route == null || running) return;
    _lastRoute = route;
    running = true;
    message = null;
    notifyListeners();
    try {
      final result = await route.engine.measureConnectionSpeed(route.profile);
      if (_disposed) return;
      if (_lastRoute != route) {
        message = 'Подключение изменилось. Запусти замер ещё раз.';
      } else if (result == null) {
        message = 'Не удалось измерить скорость. Проверь соединение и повтори тест.';
      } else {
        lastTest = (result: result, time: DateTime.now(), route: route);
      }
    } on Object {
      if (!_disposed) message = 'Не удалось измерить скорость. Проверь соединение и запусти тест снова.';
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
  const _ConnectionSpeedCard({required this.controller, this.dashboard = false});

  final _ConnectionSpeedController controller;
  final bool dashboard;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final route = controller.readRoute();
          final last = controller.lastTest;
          if (dashboard) {
            final result = last?.route == route ? last?.result : null;
            final secondary = ui.pokrovTextStyle(context, ui.PokrovText.caption);
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8, runSpacing: 8, children: [
                  Text('Тест скорости', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)
                      .copyWith(fontSize: 17), textScaler: ui.pokrovTitleScaler(context)),
                  if (route != null || controller.running)
                    FilledButton.tonalIcon(
                      key: const ValueKey('home-speed-test'),
                      onPressed: route != null && !controller.running ? controller.start : null,
                      icon: controller.running
                          ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.speed_rounded, size: 20),
                      label: Text(controller.running ? 'Измеряем…'
                          : result == null && controller.message == null ? 'Измерить скорость' : 'Измерить снова'),
                    ),
                ]),
              const SizedBox(height: 6),
              if (route == null && !controller.running)
                Text('Тест доступен при подключении в режимах «Всё через POKROV» и «Россия напрямую».', style: secondary)
              else Text('До сервера POKROV · около 4 МБ за тест', style: secondary),
              if (result != null && last != null) ...[
                const SizedBox(height: 10),
                Wrap(alignment: WrapAlignment.spaceBetween, spacing: 14, runSpacing: 6, children: [
                  for (final (label, value) in [
                    ('Скачивание', _speedMbps(result.downloadMbps)),
                    ('Отдача', _speedMbps(result.uploadMbps)),
                    ('Задержка', '${result.latencyMs.round()} мс'),
                  ]) Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(label, style: secondary),
                    Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  ]),
                ]),
                Text(_speedTestTime(last.time), style: secondary),
              ],
              if (controller.message case final message?)
                Semantics(liveRegion: true, child: Text(message, style: secondary)),
            ]);
          }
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
