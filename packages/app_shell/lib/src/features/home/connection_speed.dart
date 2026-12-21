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
  bool checkingServices = false;
  int revision = 0;
  bool _disposed = false;
  String? message;

  void syncRoute() {
    final route = readRoute();
    if (route == _lastRoute) return;
    _lastRoute = route;
    revision++;
    if (lastTest != null && lastTest!.route != route) {
      lastTest = null;
      message = 'Подключение изменилось. Запусти новый тест.';
    } else if (route == null) {
      message = null;
    }
    notifyListeners();
  }

  Future<Map<String, int>?> checkServices(_SpeedTestRoute route) async {
    if (running || checkingServices || readRoute() != route) return null;
    checkingServices = true;
    final startRevision = revision;
    notifyListeners();
    try {
      final result = await route.engine.checkServices(route.profile);
      return !_disposed && revision == startRevision && readRoute() == route ? result : null;
    } finally {
      checkingServices = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> start() async {
    final route = readRoute();
    if (route == null || running || checkingServices) return;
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
                      onPressed: route != null && !controller.running && !controller.checkingServices ? controller.start : null,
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
              if (route != null) _ServiceCheckButton(controller, route),
              if (controller.message case final message?)
                Semantics(liveRegion: true, child: Text(message, style: secondary)),
            ]);
          }
          if (route == null && last == null && !controller.running)
            return const SizedBox.shrink();
          final palette = PokrovPalette.of(context);
          final caption = ui.pokrovTextStyle(context, ui.PokrovText.body)
              .copyWith(fontSize: 14, fontWeight: FontWeight.w500);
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
                Text('Тест скорости', style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle)),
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
                        Text(measure, style: recent ? ui.pokrovTextStyle(context, ui.PokrovText.rowTitle) : caption),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                      '${_speedTestTime(last.time)}${recent ? '' : ' · предыдущий маршрут'}',
                      style: caption),
                ],
                if (route != null || controller.running) ...[
                  const SizedBox(height: 8),
                  Text('До сервера POKROV · около 4 МБ за тест', style: caption),
                  const SizedBox(height: 4),
                  TextButton.icon(
                    key: const ValueKey('connection-speed-start'),
                    onPressed: route == null || controller.running || controller.checkingServices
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
                if (route != null) _ServiceCheckButton(controller, route),
                if (controller.message case final message?)
                  Semantics(
                      liveRegion: true,
                      child: Text(message, style: caption)),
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

class _ServiceCheckButton extends StatelessWidget {
  const _ServiceCheckButton(this.controller, this.route);

  final _ConnectionSpeedController controller;
  final _SpeedTestRoute route;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      key: const ValueKey('check-services'),
      icon: const Icon(Icons.public_rounded, size: 19),
      label: Text(controller.checkingServices ? 'Проверяем сайты…' : 'Проверить сервисы'),
      onPressed: controller.running || controller.checkingServices ? null : () {
        final revision = controller.revision;
        final check = controller.checkServices(route);
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Доступ через VPN'),
            content: SizedBox(
              width: 360,
              child: SingleChildScrollView(
                child: ListenableBuilder(
                  listenable: controller,
                  builder: (context, _) {
                    if (controller.revision != revision || controller.readRoute() != route) {
                      return const Text('Подключение изменилось. Повтори проверку.');
                    }
                    return FutureBuilder<Map<String, int>?>(
                      future: check,
                      builder: (context, snapshot) {
                        if (snapshot.connectionState != ConnectionState.done) {
                          return const Column(mainAxisSize: MainAxisSize.min, children: [
                            LinearProgressIndicator(),
                            SizedBox(height: 16),
                            Text('Проверяем ответы сайтов…'),
                          ]);
                        }
                        final statuses = snapshot.data;
                        if (statuses == null) return const Text('Проверка не завершена. Проверь подключение и повтори попытку.');
                        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          for (final name in const ['YouTube', 'Telegram', 'Instagram', 'ChatGPT', 'Gemini', 'Discord', 'TikTok'])
                            _ServiceStatus(name, statuses[name.toLowerCase()]),
                          const SizedBox(height: 12),
                          Text('Проверяем главные страницы. Для входа и просмотра контента могут действовать другие ограничения.',
                            style: Theme.of(context).textTheme.bodySmall),
                        ]);
                      },
                    );
                  },
                ),
              ),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Закрыть'))],
          ),
        );
      },
    ),
  );
}

class _ServiceStatus extends StatelessWidget {
  const _ServiceStatus(this.name, this.status);

  final String name;
  final int? status;

  @override
  Widget build(BuildContext context) {
    final (label, icon) = switch (status ?? -1) {
      >= 200 && < 300 => ('Открывается', Icons.check_circle_outline),
      >= 300 && < 400 => ('Перенаправление', Icons.redo_rounded),
      401 => ('Нужен вход', Icons.lock_outline),
      403 || 451 => ('Доступ закрыт', Icons.block),
      429 => ('Лимит запросов', Icons.schedule),
      0 => ('Нет ответа', Icons.cloud_off_outlined),
      -1 => ('Нет данных', Icons.help_outline),
      _ => ('Ошибка HTTP $status', Icons.error_outline),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(children: [
        Icon(icon, size: 18, color: status != null && status! >= 200 && status! < 300
            ? Theme.of(context).colorScheme.primary : Theme.of(context).colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(flex: 4, child: Text(name)),
        Expanded(flex: 6, child: Text(label, textAlign: TextAlign.end)),
      ]),
    );
  }
}
