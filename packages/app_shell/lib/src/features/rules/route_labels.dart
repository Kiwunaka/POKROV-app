part of pokrov_app_shell;

String _routeModeShortLabel(RouteMode mode, {bool smartDnsActive = false}) {
  return switch (mode) {
    RouteMode.allExceptRu => 'Россия напрямую',
    RouteMode.fullTunnel => 'Всё через POKROV',
    RouteMode.selectiveServices => smartDnsActive ? 'Только DNS' : 'Выбранные сервисы',
    RouteMode.selectedApps => 'Только выбранные через VPN',
    RouteMode.excludedApps => 'Выбранные без VPN',
  };
}

String _routeModeRowSummary(RouteMode mode, {
  required HostPlatform hostPlatform,
  bool smartDnsActive = false,
}) {
  final windows = hostPlatform == HostPlatform.windows;
  return switch (mode) {
    RouteMode.allExceptRu => windows
      ? 'Российские сервисы и загрузки Steam идут напрямую. Остальное по умолчанию идёт через POKROV VPN.'
      : 'Российские сервисы работают напрямую, остальное через POKROV VPN.',
    RouteMode.fullTunnel => windows
      ? 'По умолчанию трафик идёт через POKROV VPN. Steam скачивает игры напрямую.'
      : 'Сайты и приложения по умолчанию работают через VPN. Часть системных соединений идёт напрямую.',
    RouteMode.selectiveServices => smartDnsActive
      ? 'Умный DNS для поддерживаемых сервисов, VPN при сбое. Остальное — напрямую.'
      : 'Защищённый маршрут только для выбранных сервисов. Остальное — напрямую.',
    RouteMode.selectedApps =>
      'Выбранные приложения идут через VPN. Остальные работают напрямую.',
    RouteMode.excludedApps =>
      'Выбранные приложения работают напрямую. Остальные идут через VPN.',
  };
}
