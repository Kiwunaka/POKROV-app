part of pokrov_app_shell;

// TV launchers expose 720p and 1080p surfaces with different pixel densities.
// Keep one 16:9 safe area so D-pad targets have the same size from the sofa.
class _TvViewport extends StatelessWidget {
  const _TvViewport({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: const Color(0xff032e26),
        child: SafeArea(
          child: FittedBox(
            child: SizedBox(
              width: 1280,
              height: 720,
              child: MediaQuery.withClampedTextScaling(maxScaleFactor: 1.25, child: child),
            ),
          ),
        ),
      );
}

const _tvWhite = Color(0xfffafffd);
const _tvMint = Color(0xffb7ffdf);
const _tvInk = Color(0xff003d2e);
const _tvSurface = Color(0xd0053d31);
const _tvSecondary = Color(0xffd0eae1);

TextStyle _tvText(double size, {Color color = _tvWhite, FontWeight weight = FontWeight.w500}) => TextStyle(
    fontFamily: ui.pokrovFontFamily,
    fontSize: size,
    fontWeight: weight,
    color: color,
    height: 1.15,
    letterSpacing: size >= 32 ? -1.3 : -.2);

Duration _tvDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 90);

enum _TvPage { home, countries, servers, settings, access, help, devices, renew }

class _TvAction {
  const _TvAction(
    this.id,
    this.title,
    this.icon,
    this.run, {
    this.detail = '',
    this.country,
    this.chosen = false,
    this.expand,
  });

  final String id;
  final String title;
  final String detail;
  final String? country;
  final IconData icon;
  final bool chosen;
  final VoidCallback? run;
  final VoidCallback? expand;
}

bool _tvActivate(LogicalKeyboardKey key) => const [
      LogicalKeyboardKey.select,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
      LogicalKeyboardKey.gameButtonA,
      LogicalKeyboardKey.space,
    ].contains(key);

class _TvShell extends StatefulWidget {
  const _TvShell({required this.shell, required this.platform, required this.country});
  final _PokrovSeedShellState shell;
  final TelevisionPlatform platform;
  final String country;

  @override
  State<_TvShell> createState() => _TvShellState();
}

class _TvShellState extends State<_TvShell> {
  _PokrovSeedShellState get shell => widget.shell;
  ConnectionManager get manager => shell._connectionManager;
  ConnectionPresentation get status => shell._connectionPresentation;
  ClientSubscriptionInfo? get access => shell._subscriptionInfo;
  bool get expired => access?.lane == 'expiredOrBlocked';
  bool get running => shell._runtimeSnapshot?.phase == RuntimePhase.running;
  bool get busy => shell._runtimeBusy || shell._nodePreferenceBusy || manager._applyingSettings;
  bool get hasChanges => manager.hasPendingSettings || manager._settingsFailed;

  _TvPage page = _TvPage.home;
  String? focusId;
  String expanded = '';
  final trail = <(_TvPage, String?)>[];
  final highlighted = GlobalKey();
  String check = '';
  bool checking = false;
  bool showIssue = false;
  bool refreshing = false;
  String accessNote = '';
  Timer? renewal;
  String? previousExpiry;
  int attempts = 0;

  @override
  void dispose() {
    renewal?.cancel();
    super.dispose();
  }

  void _showFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final item = highlighted.currentContext;
      if (item != null && page != _TvPage.home) {
        Scrollable.ensureVisible(item, alignment: .5, duration: _tvDuration(context));
      }
    });
  }

  void _open(_TvPage next) {
    setState(() {
      trail.add((page, focusId));
      page = next;
      if (next == _TvPage.help && !checking) check = '';
      focusId = null;
    });
    if (page == _TvPage.countries) unawaited(_refreshCountries());
    if (page == _TvPage.access) unawaited(_refreshAccess());
    _showFocus();
  }

  Future<void> _refreshCountries({bool force = false}) async {
    await shell._refreshLocationsCatalog(forceTransportCatalog: force);
    if (mounted && page == _TvPage.countries) _showFocus();
  }

  void _back() {
    if (trail.isEmpty) return;
    final previous = trail.removeLast();
    setState(() {
      page = previous.$1;
      focusId = previous.$2;
    });
    _showFocus();
  }

  void _home() {
    setState(() {
      trail.clear();
      page = _TvPage.home;
      focusId = null;
    });
  }

  String get expiry {
    if (access?.lifetime == true) return 'Бессрочно';
    if (expired) return 'Срок истёк';
    final value = _formatClientDate(access?.expiresAt ?? '');
    if (value.isNotEmpty) return 'До $value';
    return refreshing ? 'Проверяем срок…' : 'Проверить срок';
  }

  Future<void> _refreshAccess() async {
    if (refreshing) return;
    setState(() => refreshing = true);
    final success = await shell._refreshSubscriptionInfo();
    if (!mounted) return;
    final before = DateTime.tryParse(previousExpiry ?? '');
    final after = DateTime.tryParse(access?.expiresAt ?? '');
    final extended = success &&
        previousExpiry != null &&
        !expired &&
        (access?.lifetime == true || (after != null && before != null && after.isAfter(before)));
    setState(() {
      refreshing = false;
      if (extended) {
        renewal?.cancel();
        previousExpiry = null;
        accessNote = 'Срок доступа обновлён. Можно пользоваться POKROV.';
      } else if (!success) {
        accessNote = 'Не удалось проверить срок. Проверь интернет и повтори.';
      } else if (previousExpiry != null) {
        accessNote = 'Заверши оплату на телефоне. Новый срок появится здесь после зачисления.';
      } else {
        accessNote = '';
      }
    });
  }

  void _finishedOnPhone() {
    final renew = page == _TvPage.renew;
    _back();
    if (renew) {
      renewal?.cancel();
      previousExpiry = access?.expiresAt ?? '';
      attempts = 0;
      renewal = Timer.periodic(const Duration(seconds: 8), (timer) {
        if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
        if (++attempts >= 38) timer.cancel();
        unawaited(_refreshAccess());
      });
    }
    unawaited(_refreshAccess());
  }

  Future<void> _checkConnection() async {
    if (checking) return;
    final generation = manager.attemptId;
    setState(() {
      checking = true;
      check = 'Проверяем связь с POKROV…';
    });
    final result = await shell._collectProtectionCenterData();
    if (!mounted) return;
    setState(() {
      checking = false;
      if (generation != manager.attemptId) {
        check = 'Подключение изменилось. Повтори проверку.';
      } else if (result.httpsProbe.state != PokrovHttpsProbeState.healthy) {
        check = 'Не удалось связаться с POKROV. Проверь интернет или выбери другую страну.';
      } else if (result.statusUnavailable) {
        check = 'POKROV отвечает. Не удалось проверить VPN на телевизоре.';
      } else {
        check = status.isVerified && result.snapshot?.isCleanlyHealthy == true
            ? 'VPN подключён. POKROV отвечает.'
            : 'POKROV отвечает. ${_headline()}.';
      }
    });
  }

  String _headline() {
    if (shell._dnsOnly) return 'Работает только DNS';
    if (status.isVerified) return 'VPN подключён';
    if (expired && !running) return 'Срок доступа истёк';
    if (shell._firstSessionCoordinator.vpnPermissionDenied && !running) return 'Нужно разрешение';
    if (status.experience.phase == ConnectionExperiencePhase.idle) return 'VPN выключен';
    return status.title;
  }

  String _caption() {
    if (manager._restoringSettings) return 'Возвращаем рабочие настройки…';
    if (manager._connectionDelay case final message?) return message;
    if (manager._applyingSettings) return 'Применяем настройки…';
    if (manager.hasPendingSettings) return 'Изменения не применены.';
    if (manager._settingsFailed) return '${manager._settingsFailureTitle}. ${manager._settingsFailureHint}';
    if (expired && !running) return 'Продли доступ на телефоне, чтобы снова подключить VPN.';
    if (shell._firstSessionCoordinator.vpnPermissionDenied && !running) {
      return 'Нажми «Разрешить VPN» и подтверди запрос на телевизоре.';
    }
    if (status.experience.phase == ConnectionExperiencePhase.idle) {
      return 'Нажми «Подключить», чтобы включить VPN на телевизоре.';
    }
    if (status.isVerified) {
      return _routeModeRowSummary(shell._selectedRouteMode,
          hostPlatform: HostPlatform.android, smartDnsActive: shell._dnsOnly);
    }
    return manager._connectionFailureMessage ?? status.subtitle;
  }

  Future<void> _apply({bool restore = false}) async {
    if (busy) return;
    if (restore) {
      final previous = manager._workingSettings;
      if (previous != null) await shell._confirmWorkingSettings(previous);
    } else {
      await manager.applyPendingSettings();
    }
    if (mounted && !hasChanges && (page == _TvPage.settings || page == _TvPage.home)) _home();
  }

  _TvAction get _applyAction {
    final restore = manager.canRestoreWorkingSettings;
    if (!restore && !running && !manager.hasPendingSettings) {
      return _TvAction('retry', 'Подключить снова', Icons.refresh_rounded,
          status.primaryActionEnabled && !busy ? shell._toggleRuntimeFromHome : null);
    }
    return _TvAction(
        'apply',
        restore
            ? 'Вернуть рабочие настройки'
            : manager._applyingSettings
                ? 'Применяем настройки…'
                : running
                    ? 'Применить и переподключить'
                    : 'Применить настройки',
        restore ? Icons.restore_rounded : Icons.check_circle_outline_rounded,
        busy ? null : () => unawaited(_apply(restore: restore)));
  }

  List<_TvAction> _homeActions() {
    final renew = expired && !running;
    final blocked = shell._selectedAppsRouteNeedsSelection && !running;
    final retry = shell._firstSessionCoordinator.vpnPermissionDenied && !running;
    return [
      _TvAction(
          'power',
          renew
              ? 'Продлить'
              : blocked
                  ? 'Настроить'
                  : retry
                      ? 'Разрешить VPN'
                      : status.primaryActionLabel,
          renew ? Icons.key_outlined : Icons.power_settings_new_rounded,
          renew
              ? () => _open(_TvPage.access)
              : blocked
                  ? () => _open(_TvPage.settings)
                  : status.primaryActionEnabled && !manager._applyingSettings
                      ? shell._toggleRuntimeFromHome
                      : null),
      _TvAction('country', 'Страна', Icons.public_rounded, () => _open(_TvPage.countries),
          detail: shell._selectionLocation(manager._editing).split(' · ').first),
      _TvAction('settings', 'Настройки', Icons.settings_outlined, () => _open(_TvPage.settings),
          detail: hasChanges ? 'Есть изменения' : manager._routeCaption),
      _TvAction('access', 'Доступ', Icons.key_rounded, () => _open(_TvPage.access), detail: expiry),
      _TvAction('help', 'Помощь', Icons.support_outlined, () => _open(_TvPage.help),
          detail: 'Проверка связи'),
      if (hasChanges) _applyAction,
    ];
  }

  List<ui.CountryOption> _countries() => _countryOptions(
        context,
        locationsCatalog: shell._locationsCatalog,
        smartConnectProfile: shell._smartConnectProfile,
        locationsUsingCache: shell._locationsUsingCache,
        preferredNodeCode: manager._editing.profile.preferredNodeCode,
        activeNode: status.isVerified ? shell._activeNodeCode : '',
        onPreferredNodeSelected: (node, variant) => _select(() => manager.chooseServer(node, variant)),
      );

  void _select(Future<void> Function() select) {
    if (busy) return;
    _home();
    unawaited(select());
  }

  List<_TvAction> _countryActions(List<ui.CountryOption> countries) {
    final draft = manager._editing.profile;
    final automatic = draft.preferredCountryCode.isEmpty &&
        draft.preferredNodeCode.isEmpty &&
        draft.preferredCandidateRef.isEmpty;
    return [
      _TvAction('auto', 'Авто', Icons.bolt_rounded, busy ? null : () => _select(manager.chooseAuto),
          detail: 'POKROV выберет страну', chosen: automatic),
      for (final country in countries)
        _TvAction('country-${country.code}', country.name, Icons.public_rounded,
            !country.available || busy ? null : () => _select(() => manager.chooseCountry(country.code)),
            detail: country.selectionNote ?? (country.servers.isNotEmpty ? 'Вправо — серверы' : ''),
            chosen: !automatic &&
                (draft.preferredCountryCode == country.code || country.servers.any((s) => s.selected)),
            country: country.code,
            expand: country.servers.isEmpty
                ? null
                : () {
                    expanded = country.code;
                    _open(_TvPage.servers);
                  }),
      _TvAction(
          'refresh',
          shell._locationsCatalogBusy ? 'Обновляем список…' : 'Обновить список',
          Icons.refresh_rounded,
          shell._locationsCatalogBusy || busy
              ? null
              : () => _refreshCountries(force: true)),
    ];
  }

  List<_TvAction> _serverActions(ui.CountryOption? country) => [
        if (country != null)
          _TvAction('best', 'Выбрать автоматически', Icons.bolt_rounded,
              !country.available || busy ? null : () => _select(() => manager.chooseCountry(country.code)),
              detail: country.available ? '' : 'Сейчас выбрать нельзя',
              chosen: manager._editing.profile.preferredCountryCode == country.code),
        for (final server in country?.servers ?? const <ui.LocationServerOption>[])
          _TvAction('server-${server.code}', server.name, Icons.dns_outlined, busy ? null : server.onTap,
              chosen: server.selected, detail: server.description),
        if (country == null) _TvAction('back', 'Вернуться к странам', Icons.arrow_back_rounded, _back),
      ];

  List<_TvAction> _settingsActions() {
    final draft = manager._editing;
    return [
      for (final mode in const [RouteMode.allExceptRu, RouteMode.fullTunnel])
        if (shell.widget.appContext.runtimeProfile.supportedRouteModes.contains(mode))
          _TvAction('route-${mode.name}', _routeModeShortLabel(mode), Icons.route_outlined,
              busy ? null : () => manager.stageRoute(mode),
              chosen: draft.mode == mode,
              detail: shell._selectedRouteMode == mode
                  ? (manager._settingsFailed ? 'Сохранено, проверка не пройдена' : 'Текущий режим')
                  : ''),
      _TvAction('auto-whitelist', 'Обход белых списков', Icons.tune_rounded,
          busy ? null : () => manager.stageAutoWhitelist(!draft.profile.autoWhitelistEnabled),
          chosen: draft.profile.autoWhitelistEnabled,
          detail: draft.profile.autoWhitelistEnabled ? 'Автоматически при необходимости' : 'Выключен'),
      if (hasChanges) _applyAction,
      if (manager.hasPendingSettings)
        _TvAction(
            'discard',
            'Отменить изменения',
            Icons.close_rounded,
            busy
                ? null
                : () {
                    manager.discardSettings();
                    _home();
                  }),
    ];
  }

  List<_TvAction> _accessActions() => [
        if (access?.lifetime == false)
          _TvAction('renew', 'Продлить на телефоне', Icons.phone_android_outlined, () => _open(_TvPage.renew),
              detail: 'Выбор срока и оплата'),
        _TvAction('devices', 'Мои устройства', Icons.devices_rounded, () => _open(_TvPage.devices),
            detail: 'Управление с телефона'),
        if (access == null || accessNote.isNotEmpty)
          _TvAction('refresh-access', refreshing ? 'Проверяем срок…' : 'Проверить срок',
              Icons.refresh_rounded, refreshing ? null : _refreshAccess),
      ];

  List<_TvAction> _helpActions() {
    final speed = shell._connectionSpeed;
    return [
      _TvAction('check', checking ? 'Проверяем связь…' : 'Проверить соединение', Icons.network_check_rounded,
          checking || speed.running ? null : _checkConnection),
      _TvAction('speed', speed.running ? 'Измеряем скорость…' : 'Проверить скорость', Icons.speed_rounded,
          speed.readRoute() == null || speed.running || checking ? null : () {
            setState(() => check = '');
            unawaited(speed.start());
          },
          detail: speed.readRoute() == null ? 'Сначала подключи VPN' : 'Тест использует около 4 МБ'),
      _TvAction('updates', 'Проверить обновления', Icons.update_rounded,
          () => shell._checkForClientUpdate(forcePrompt: true),
          detail: 'POKROV $pokrovClientVersion'),
      if (manager._settingsFailed && manager._handoffIssue != null)
        _TvAction('handoff', showIssue ? 'Скрыть код' : 'Код для поддержки', Icons.info_outline_rounded,
            () => setState(() => showIssue = !showIssue), detail: showIssue ? manager._handoffIssue! : ''),
    ];
  }

  String _pageText(_TvAction focus, ui.CountryOption? country) {
    final result = shell._connectionSpeed.lastTest?.result;
    final changes = manager.hasPendingSettings
        ? shell._compareSettings(manager._savedSettings, manager._editing)
        : const <String>[];
    return switch (page) {
      _TvPage.countries when !busy && focus.country != null && focus.run == null =>
        focus.expand != null
            ? 'Нажми вправо, чтобы посмотреть серверы, или выбери другую страну.'
            : 'Выбери другую страну или обнови список.',
      _TvPage.countries => shell._locationsCatalogError ??
          shell._locationsCatalog?.variantNotice(manager._editing.profile.preferredNodeCode,
              manager._editing.profile.preferredVariantId) ??
          (manager.hasPendingSettings
              ? 'Страна изменится вместе с настройками. Примени изменения на главной.'
              : running
                  ? 'При смене страны VPN переподключится.'
                  : 'Выбери страну или оставь автоматический выбор.'),
      _TvPage.servers when country == null => 'Список изменился. Вернись к выбору страны.',
      _TvPage.servers when country != null && !country.available && !country.servers.any((s) => s.onTap != null) =>
        country.connected
            ? 'VPN работает. Чтобы сменить сервер, нажми «Назад» и выбери другую страну.'
            : 'Сейчас здесь нет доступных серверов. Нажми «Назад» и выбери другую страну.',
      _TvPage.servers when !busy && focus.run == null =>
        'Выбери доступный сервер или нажми «Назад», чтобы вернуться к странам.',
      _TvPage.servers => 'Нажми ОК, чтобы выбрать сервер. Кнопка «Назад» вернёт к странам.',
      _TvPage.settings => changes.isNotEmpty
          ? 'После применения\n${changes.map((line) => line.split(" → ").last).join("\n")}'
          : manager._settingsFailed
              ? 'Не удалось применить настройки. Выбери рабочий вариант.'
              : 'Выбери, что будет работать через VPN. Изменения вступят в силу после применения.',
      _TvPage.access =>
        accessNote.isNotEmpty ? accessNote : 'Выбери действие. На экране появится QR-код для телефона.',
      _TvPage.help when check.isNotEmpty => check,
      _TvPage.help when shell._connectionSpeed.running => 'Измеряем скорость через VPN…',
      _TvPage.help => shell._connectionSpeed.message ??
          (result != null
              ? 'Скачивание ${_speedMbps(result.downloadMbps)}\nОтдача ${_speedMbps(result.uploadMbps)} · ${result.latencyMs.round()} мс'
              : 'Если видео не загружается, проверь соединение или выбери другую страну.'),
      _ => '',
    };
  }

  KeyEventResult _key(KeyEvent event, List<_TvAction> items, int current) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final action = items[current];
    if (_tvActivate(key)) {
      if (event is KeyDownEvent) action.run?.call();
      return KeyEventResult.handled;
    }
    // Android also issues a route pop for the remote's Back button.
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.gameButtonB) {
      if (trail.isEmpty) return KeyEventResult.ignored;
      if (event is KeyDownEvent) _back();
      return KeyEventResult.handled;
    }
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;
    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    if (!left && !right && !up && !down) return KeyEventResult.ignored;
    var target = current;
    if (page == _TvPage.home) {
      if (current == 0) {
        if (down) target = 1;
        if (left && items.length > 5) target = 5;
      } else if (current == 5) {
        if (right || up) target = 0;
        if (down) target = 2;
      } else {
        if (up) target = items.length > 5 && current <= 2 ? 5 : 0;
        if (left && current > 1) target--;
        if (right && current < 4) target++;
      }
    } else {
      if (up && current > 0) target--;
      if (down && current + 1 < items.length) target++;
      if (right && event is KeyDownEvent) action.expand?.call();
      if (left && event is KeyDownEvent) _back();
    }
    if (target != current) {
      setState(() => focusId = items[target].id);
      _showFocus();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    if (page == _TvPage.renew || page == _TvPage.devices) {
      return _DeviceLinkScreen(
        key: ValueKey(page.name),
        links: shell._deviceLinks!,
        purpose: page.name,
        platform: widget.platform.id,
        onReceive: shell._receiveDeviceLink,
        onBack: _back,
        onDone: _finishedOnPhone,
      );
    }
    return ListenableBuilder(
        listenable: shell._connectionSpeed,
        builder: (context, _) {
          final countries = page == _TvPage.countries || page == _TvPage.servers
              ? _countries()
              : const <ui.CountryOption>[];
          final country = countries.where((item) => item.code == expanded).firstOrNull;
          final items = switch (page) {
            _TvPage.home => _homeActions(),
            _TvPage.countries => _countryActions(countries),
            _TvPage.servers => _serverActions(country),
            _TvPage.settings => _settingsActions(),
            _TvPage.access => _accessActions(),
            _ => _helpActions(),
          };
          // A refresh may reorder the countries or servers while a key is held.
          final current = items.indexWhere((item) => item.id == focusId).clamp(0, items.length - 1);
          return PopScope(
            canPop: page == _TvPage.home,
            onPopInvokedWithResult: (popped, _) {
              if (!popped) _back();
            },
            child: Focus(
              autofocus: true,
              onKeyEvent: (_, event) => _key(event, items, current),
              child: Scaffold(
                body: Stack(fit: StackFit.expand, children: [
                  const RepaintBoundary(child: CustomPaint(painter: _LinkBackground())),
                  const DecoratedBox(
                      decoration: BoxDecoration(
                    gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x00012d23), Color(0x08012d23), Color(0xef022f24)],
                        stops: [0, .51, 1]),
                  )),
                  Padding(
                      padding: const EdgeInsets.fromLTRB(70, 42, 70, 30),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _TvHeader(label: page == _TvPage.home ? widget.platform.label : _headline()),
                          Expanded(
                              child: page == _TvPage.home
                                  ? _main(items, current)
                                  : _panel(items, current, country)),
                          Row(children: [
                            const Icon(Icons.open_with_rounded, size: 21, color: _tvSecondary),
                            const SizedBox(width: 8),
                            Text('Стрелки', style: _tvText(18, color: _tvSecondary)),
                            const SizedBox(width: 26),
                            if (items[current].run != null) ...[
                              Text('ОК', style: _tvText(18, weight: FontWeight.w700)),
                              const SizedBox(width: 10),
                              Text('Выбрать', style: _tvText(18, color: _tvSecondary)),
                              const SizedBox(width: 26),
                            ],
                            if (items[current].expand != null) ...[
                              const Icon(Icons.arrow_forward_rounded, size: 22, color: _tvWhite),
                              const SizedBox(width: 8),
                              Text('Серверы', style: _tvText(18, color: _tvSecondary)),
                              const SizedBox(width: 26),
                            ],
                            const Icon(Icons.keyboard_return_rounded, size: 22, color: _tvSecondary),
                            const SizedBox(width: 8),
                            Text('Назад', style: _tvText(18, color: _tvSecondary)),
                          ]),
                        ],
                      )),
                ]),
              ),
            ),
          );
        });
  }

  Widget _main(List<_TvAction> actions, int current) => Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(children: [
          Expanded(
              child: Row(children: [
            Expanded(
                flex: 6,
                child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        if (widget.country.isNotEmpty)
                          ui.FlagTile(code: widget.country, size: 37)
                        else
                          const Icon(Icons.public_rounded, color: _tvMint, size: 32),
                        const SizedBox(width: 12),
                        Expanded(
                            child: Text(shell._homeLocationLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: _tvText(27, weight: FontWeight.w600))),
                      ]),
                      const SizedBox(height: 18),
                      Flexible(
                          child: Semantics(
                              header: true,
                              liveRegion: true,
                              child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: SizedBox(
                                      width: 615,
                                      child: Text(_headline(),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: _tvText(_headline().length > 20 ? 46 : 62,
                                              weight: FontWeight.w700)))))),
                      const SizedBox(height: 16),
                      Text(_caption(),
                          style: _tvText(24, color: _tvSecondary).copyWith(height: 1.36),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis),
                      if (actions.length > 5) ...[
                        const SizedBox(height: 20),
                        SizedBox(width: 530, child: _button(actions.last, current == 5)),
                      ],
                    ])),
            Expanded(flex: 5, child: Center(child: _power(actions.first, current == 0))),
          ])),
          const SizedBox(height: 6),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (var i = 1; i <= 4; i++) ...[
              if (i > 1) const SizedBox(width: 22),
              Expanded(child: _button(actions[i], current == i, tile: true)),
            ],
          ]),
        ]),
      );

  Widget _panel(List<_TvAction> items, int current, ui.CountryOption? country) {
    final (heading, icon) = switch (page) {
      _TvPage.countries => ('Страна', Icons.public_rounded),
      _TvPage.servers => (country?.name ?? 'Серверы', Icons.dns_outlined),
      _TvPage.settings => ('Маршрут', Icons.settings_outlined),
      _TvPage.access => (
          expiry.startsWith('До ')
              ? 'Доступ ${expiry.toLowerCase()}'
              : access?.lifetime == true
                  ? 'Бессрочный доступ'
                  : expired
                      ? 'Срок доступа истёк'
                      : 'Доступ',
          Icons.key_rounded
        ),
      _ => ('Помощь', Icons.support_outlined),
    };
    return Row(children: [
      Expanded(
          child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
            if (page != _TvPage.help)
              DecoratedBox(
                  decoration: BoxDecoration(
                      color: const Color(0x20ffffff),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: const Color(0x60ffffff))),
                  child: Padding(
                      padding: const EdgeInsets.all(18), child: Icon(icon, color: _tvWhite, size: 34))),
            const SizedBox(height: 20),
            Text(heading, style: _tvText(51, weight: FontWeight.w700)),
            const SizedBox(height: 20),
            Semantics(
                liveRegion: true,
                child: Text(_pageText(items[current], country),
                    style: _tvText(24, color: _tvSecondary).copyWith(height: 1.36))),
            if (page == _TvPage.help) ...[
              const SizedBox(height: 28),
              Row(children: [
                DecoratedBox(
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
                  child: CustomPaint(
                    size: const Size.square(192),
                    painter: _QrPainter('https://t.me/${PlatformProductFacts.supportBot.substring(1)}'),
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                    child: Text('Напиши в поддержку с телефона\n${PlatformProductFacts.supportBot}',
                        style: _tvText(22).copyWith(height: 1.35))),
              ]),
            ],
          ])),
      const SizedBox(width: 48),
      SizedBox(
          width: 569,
          child: SingleChildScrollView(
            key: ValueKey(page.name),
            primary: false,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i != 0) const SizedBox(height: 18),
                _button(items[i], current == i),
              ],
            ]),
          )),
    ]);
  }

  Widget _target(_TvAction action, bool selected, Widget child) => Semantics(
        key: ValueKey('tv-${action.id}'),
        label: [action.title, action.detail, if (action.chosen) 'Выбрано']
            .where((label) => label.isNotEmpty)
            .join('. '),
        focusable: true,
        focused: selected,
        button: true,
        enabled: action.run != null,
        onTap: action.run,
        excludeSemantics: true,
        child: GestureDetector(
          key: selected ? highlighted : null,
          behavior: HitTestBehavior.opaque,
          onTap: action.run,
          child: child,
        ),
      );

  List<BoxShadow> _ring(bool focused) => focused
      ? const [
          BoxShadow(color: _tvWhite, spreadRadius: 9),
          BoxShadow(color: _tvInk, spreadRadius: 5),
        ]
      : const [];

  Widget _button(_TvAction action, bool focused, {bool tile = false}) {
    final color = focused ? _tvInk : _tvWhite;
    final secondary = focused ? _tvInk : _tvSecondary;
    final icon = action.country == null
        ? Icon(action.icon, size: tile ? 32 : 29, color: focused ? _tvInk : _tvMint)
        : ui.FlagTile(code: action.country, size: 36);
    final labels =
        Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(action.title,
          maxLines: tile ? 1 : 2,
          overflow: TextOverflow.ellipsis,
          style: _tvText(24, color: color, weight: FontWeight.w700)),
      if (action.detail.isNotEmpty) ...[
        const SizedBox(height: 5),
        Text(action.detail,
            style: _tvText(18, color: secondary), maxLines: tile ? 1 : 2, overflow: TextOverflow.ellipsis),
      ],
    ]);
    return _target(
        action,
        focused,
        AnimatedContainer(
          duration: _tvDuration(context),
          constraints: BoxConstraints(minHeight: tile ? 158 : 84),
          padding: EdgeInsets.symmetric(horizontal: tile ? 21 : 22, vertical: tile ? 19 : 13),
          decoration: BoxDecoration(
              color: focused ? _tvWhite : _tvSurface,
              borderRadius: BorderRadius.circular(21),
              border: Border.all(color: focused ? _tvWhite : const Color(0x55ffffff)),
              boxShadow: _ring(focused)),
          child: tile
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  icon,
                  const SizedBox(height: 19),
                  labels,
                ])
              : Row(children: [
                  icon,
                  const SizedBox(width: 16),
                  Expanded(child: labels),
                  if (action.chosen)
                    Icon(Icons.check_rounded, color: color, size: 26)
                  else if (action.run != null || action.expand != null)
                    Icon(Icons.chevron_right_rounded, color: color, size: 26),
                ]),
        ));
  }

  Widget _power(_TvAction action, bool focused) => _target(
      action,
      focused,
      Stack(
        alignment: Alignment.center,
        children: [
          for (int i = 1; i <= 4; i++)
            Container(
                width: 234.0 + i * 48,
                height: 234.0 + i * 48,
                decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white.withValues(alpha: .5 - i * .1)))),
          AnimatedContainer(
            duration: _tvDuration(context),
            width: 232,
            height: 232,
            padding: const EdgeInsets.symmetric(horizontal: 24),
            decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: focused ? _tvWhite : _tvSurface,
                boxShadow: _ring(focused),
                border: Border.all(color: _tvWhite, width: 2)),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (status.discMotionBusy)
                SizedBox.square(
                    dimension: 49,
                    child: CircularProgressIndicator(strokeWidth: 5, color: focused ? _tvInk : _tvWhite))
              else
                Icon(action.icon, size: 70, color: focused ? _tvInk : _tvWhite),
              const SizedBox(height: 12),
              FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(action.title,
                      style: _tvText(24, weight: FontWeight.w700, color: focused ? _tvInk : _tvWhite))),
            ]),
          ),
        ],
      ));
}

class _TvHeader extends StatefulWidget {
  const _TvHeader({required this.label});
  final String label;
  @override
  State<_TvHeader> createState() => _TvHeaderState();
}

class _TvHeaderState extends State<_TvHeader> {
  late final Timer timer;
  DateTime time = DateTime.now();
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (time.minute != DateTime.now().minute) setState(() => time = DateTime.now());
    });
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(children: [
        const ui.PokrovMark(color: _tvWhite, size: 42),
        const SizedBox(width: 12),
        const Text('POKROV',
            style: TextStyle(
                fontFamily: ui.pokrovDisplayFontFamily,
                fontSize: 26,
                fontWeight: FontWeight.w700,
                color: _tvWhite)),
        const Spacer(),
        Text(widget.label, style: _tvText(20)),
        Container(
            width: 1,
            height: 26,
            color: const Color(0x55ffffff),
            margin: const EdgeInsets.symmetric(horizontal: 24)),
        Text('${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}',
            style: _tvText(24, weight: FontWeight.w700)),
      ]);
}

Future<bool> _tvConfirm(BuildContext context,
    {required String title, required String message, required String action, required String dismiss}) async {
  var approved = true;
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => StatefulBuilder(builder: (context, update) {
          void select(bool value) => Navigator.of(dialog).pop(value);
          return Focus(
              autofocus: true,
              onKeyEvent: (_, event) {
                if (event is! KeyDownEvent) return KeyEventResult.ignored;
                final key = event.logicalKey;
                if (_tvActivate(key)) {
                  select(approved);
                  return KeyEventResult.handled;
                }
                if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.arrowLeft) {
                  update(() => approved = key == LogicalKeyboardKey.arrowLeft);
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: Dialog(
                backgroundColor: _tvInk,
                child: Padding(
                  padding: const EdgeInsets.all(30),
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(title, style: _tvText(28, weight: FontWeight.w700)),
                        const SizedBox(height: 16),
                        Text(message, style: _tvText(19, color: _tvSecondary).copyWith(height: 1.4)),
                        const SizedBox(height: 24),
                        Row(children: [
                          for (final yes in [true, false])
                            Expanded(
                                child: Semantics(
                                    button: true,
                                    focusable: true,
                                    focused: yes == approved,
                                    child: GestureDetector(
                                        onTap: () => select(yes),
                                        child: Container(
                                            padding: const EdgeInsets.all(14),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                                borderRadius: BorderRadius.circular(14),
                                                color: yes == approved ? _tvWhite : null),
                                            child: Text(yes ? action : dismiss,
                                                style: _tvText(19,
                                                    weight: FontWeight.w700,
                                                    color: yes == approved ? _tvInk : _tvWhite)))))),
                        ]),
                      ]),
                ),
              ));
        }),
      ) ??
      false;
}
