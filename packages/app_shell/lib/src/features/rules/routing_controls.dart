part of pokrov_app_shell;

class _LocalDpiCard extends StatelessWidget {
  const _LocalDpiCard({required this.preferences, required this.onChanged, required this.hostPlatform,
    required this.routeMode, required this.windowsLocalDpiReady});
  final PokrovRoutingPreferences preferences;
  final ValueChanged<PokrovRoutingPreferences> onChanged;
  final HostPlatform hostPlatform;
  final RouteMode routeMode;
  final bool windowsLocalDpiReady;

  @override
  Widget build(BuildContext context) {
    final supportedMode = const {RouteMode.fullTunnel, RouteMode.allExceptRu, RouteMode.selectiveServices}.contains(routeMode);
    final runtimeReady = hostPlatform != HostPlatform.windows || windowsLocalDpiReady;
    return _SectionCard(
      key: const ValueKey('rules-local-dpi-card'),
      tone: preferences.localDpiEnabled ? _SectionTone.accent : _SectionTone.neutral,
      title: 'Обход блокировок',
      lines: [
        if (hostPlatform == HostPlatform.android) 'Доступно с Android 10.',
        if (!runtimeReady)
          'Обход пока недоступен. Открой «Проверить соединение» в разделе «Помощь».'
        else if (!supportedMode)
          'Доступно в режимах «Всё через POKROV», «Россия напрямую» и «Только выбранные сервисы».'
        else
          'При прямом подключении сервис видит твой обычный IP-адрес.',
      ],
      child: !supportedMode || (!runtimeReady && !preferences.localDpiEnabled) ? null : _RoutingToggleRow(
        key: const ValueKey('rules-local-dpi'),
        title: 'Сначала пробовать напрямую',
        subtitle: routeMode == RouteMode.fullTunnel
            ? 'Если YouTube или Discord не откроются напрямую, POKROV подключит их через VPN.'
            : routeMode == RouteMode.allExceptRu
            ? 'Если поддерживаемый сервис не откроется, POKROV подключит его через VPN.'
            : 'Только для выбранных сервисов с поддержкой обхода. При сбое они пойдут через VPN.',
        value: preferences.localDpiEnabled,
        onChanged: (value) => onChanged(preferences.copyWith(localDpiEnabled: value)),
      ),
    );
  }
}

class _WindowsConnectionCard extends StatelessWidget {
  const _WindowsConnectionCard({
    required this.preferences,
    required this.onChanged,
  });

  final PokrovRoutingPreferences preferences;
  final ValueChanged<PokrovRoutingPreferences> onChanged;

  @override
  Widget build(BuildContext context) {
    return _SectionCard(
      key: const ValueKey('rules-windows-connection'),
      title: 'Подключение Windows',
      lines: const [
        'В Windows подключением управляет служба POKROV. Для запуска приложения права администратора не нужны.',
        'Правило действует на все программы с тем же именем файла. Папка и издатель могут отличаться.',
        'При выборе приложений общий DNS Windows идёт через VPN. Встроенный DNS приложения следует его маршруту.',
        'Пока VPN восстанавливается, интернет может ненадолго пропасть во всех приложениях.',
      ],
      child: Column(
        children: [
          _SettingsRow(
            key: const ValueKey('rules-windows-connection-mode'),
            icon: Icons.vpn_lock_outlined,
            title: 'Режим подключения',
            value: preferences.windowsConnectionMode.title,
            valueIsAction: false,
          ),
          const _SettingsRowDivider(),
          _SettingsRow(
            key: const ValueKey('rules-windows-tun-stack'),
            icon: Icons.memory_rounded,
            title: 'Сетевой стек VPN',
            value: preferences.tunStack.title,
            valueIsAction: true,
            onTap: () => _showWindowsTunStackSheet(
              context,
              preferences: preferences,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

class _PurposeRoutingCard extends StatelessWidget {
  const _PurposeRoutingCard({
    required this.preferences,
    required this.fallbackMode,
    required this.onChanged,
  });

  final PokrovRoutingPreferences preferences;
  final RouteMode fallbackMode;
  final ValueChanged<PokrovRoutingPreferences> onChanged;

  @override
  Widget build(BuildContext context) {
    return _SectionCard(
      key: const ValueKey('rules-purpose-routes'),
      title: 'Готовые маршруты',
      lines: const [
        'Выбери задачи. POKROV добавит правила для связанных с ними сайтов.',
      ],
      child: Column(
        children: [
          for (var index = 0;
              index < PokrovPurposeRoute.values.length;
              index += 1) ...[
            if (index > 0) const _SettingsRowDivider(),
            _RoutingToggleRow(
              key: ValueKey(
                'rules-purpose-${PokrovPurposeRoute.values[index].name}',
              ),
              title: PokrovPurposeRoute.values[index].title,
              subtitle: fallbackMode == RouteMode.fullTunnel &&
                      PokrovPurposeRoute.values[index] == PokrovPurposeRoute.ruDirect
                  ? 'Не применяется в режиме «Всё через POKROV».'
                  : PokrovPurposeRoute.values[index].summary,
              value: preferences.purposeRoutes.contains(
                PokrovPurposeRoute.values[index],
              ),
              onChanged: (enabled) {
                final next = Set<PokrovPurposeRoute>.of(
                  preferences.purposeRoutes,
                );
                if (enabled) {
                  next.add(PokrovPurposeRoute.values[index]);
                } else {
                  next.remove(PokrovPurposeRoute.values[index]);
                }
                onChanged(
                  preferences.copyWith(
                    purposeRoutes: next,
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _CustomRoutingCard extends StatelessWidget {
  const _CustomRoutingCard({
    required this.preferences,
    required this.fallbackMode,
    required this.hostPlatform,
    required this.onChanged,
    required this.onRoutingLessonCompleted,
  });

  final PokrovRoutingPreferences preferences;
  final RouteMode fallbackMode;
  final HostPlatform hostPlatform;
  final ValueChanged<PokrovRoutingPreferences> onChanged;
  final VoidCallback onRoutingLessonCompleted;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return _SectionCard(
      key: const ValueKey('rules-custom-routes'),
      title: 'Свои правила',
      lines: [
        fallbackMode == RouteMode.fullTunnel
            ? 'В режиме «Всё через POKROV» правила «напрямую» не применяются.'
            : 'Домен, IP или подсеть можно отправить через VPN либо оставить напрямую. Первым срабатывает твоё точное правило.',
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (preferences.overrides.isEmpty)
            Container(
              key: const ValueKey('rules-custom-empty'),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.surfaceMuted,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Text(
                'Пока нет своих правил.',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: p.muted,
                    ),
              ),
            )
          else
            for (var index = 0;
                index < preferences.overrides.length;
                index += 1) ...[
              if (index > 0) const _SettingsRowDivider(),
              _RouteOverrideRow(
                rule: preferences.overrides[index],
                directPaused: fallbackMode == RouteMode.fullTunnel,
                onRemove: () {
                  onChanged(
                    preferences.copyWith(
                      overrides: preferences.overrides
                          .where(
                            (item) =>
                                item.id != preferences.overrides[index].id,
                          )
                          .toList(growable: false),
                    ),
                  );
                },
              ),
            ],
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const ValueKey('rules-custom-add'),
            onPressed: preferences.overrides.length >= 40
                ? null
                : () => _showAddRouteRuleSheet(
                      context,
                      onAdded: (rule) {
                        final withoutDuplicate = preferences.overrides
                            .where((item) => item.id != rule.id)
                            .toList(growable: true);
                        onChanged(
                          preferences.copyWith(
                            overrides: <PokrovRouteOverride>[
                              rule,
                              ...withoutDuplicate,
                            ],
                          ),
                        );
                      },
                    ),
            icon: const Icon(Icons.add_rounded),
            label: const Text('Добавить правило'),
          ),
          const SizedBox(height: 18),
          _RouteDecisionProbe(
            preferences: preferences,
            fallbackMode: fallbackMode,
            hostPlatform: hostPlatform,
            onLessonCompleted: onRoutingLessonCompleted,
          ),
        ],
      ),
    );
  }
}

class _DnsAndLanCard extends StatelessWidget {
  const _DnsAndLanCard({
    required this.target,
    required this.hostPlatform,
    required this.fallbackMode,
    this.loadSmartDnsProviders,
    this.smartDnsEligible = false,
    required this.preferences,
    required this.onChanged,
  });

  final HostPlatform hostPlatform;
  final RouteMode fallbackMode;
  final Future<VerifiedSmartAccessProviderPolicy> Function()? loadSmartDnsProviders;
  final bool smartDnsEligible;
  final PokrovRoutingPreferences preferences;
  final ValueChanged<PokrovRoutingPreferences> onChanged;
  final _RuleTarget? target;

  @override
  Widget build(BuildContext context) {
    final customDnsError = preferences.customDnsError;
    final ownedWindowsDns =
        hostPlatform == HostPlatform.windows && windowsOwnedDnsConfigured;
    final windowsAppScope = hostPlatform == HostPlatform.windows &&
        const {RouteMode.selectedApps, RouteMode.excludedApps}.contains(fallbackMode);
    if (target == _RuleTarget.lan) {
      return _SectionCard(title: 'Устройства в сети', lines: const [], child: _lanControls(context));
    }
    return _SectionCard(
      key: const ValueKey('rules-dns-lan'),
      title: ownedWindowsDns ? 'DNS' : 'Блокировка и DNS',
      lines: [
        if (windowsAppScope && !ownedWindowsDns)
          'Системный DNS всех приложений идёт через VPN, включая приложения с прямым маршрутом. Собственный DoH приложения следует маршруту его данных.',
        if (ownedWindowsDns)
          'DNS-запросы идут через VPN. При обходе белых списков используется DNS подключения.'
        else customDnsError != null
            ? 'Сохранённый адрес DNS не подходит. Сейчас работает DNS от POKROV. Укажи другой адрес.'
            : windowsAppScope
                ? preferences.effectiveDnsTransport == PokrovDnsTransport.direct
                    ? 'В режиме выбора приложений DNS напрямую недоступен. Для подключения выключи эту настройку.'
                    : 'В режиме выбора приложений DNS напрямую недоступен.'
            : preferences.effectiveDnsTransport == PokrovDnsTransport.direct &&
                    fallbackMode == RouteMode.fullTunnel
                ? 'DNS напрямую сохранён, но в режиме «Всё через POKROV» DNS идёт через VPN.'
            : preferences.effectiveDnsTransport == PokrovDnsTransport.direct
                ? 'DoH идёт напрямую. Внешний IP не меняется, доступ к сервисам не гарантируется.'
                : 'Защитный DNS блокирует известные рекламные и трекинговые домены внутри VPN.',
      ],
      child: Column(
        children: [
          _SettingsRow(
            key: const ValueKey('rules-dns-picker'),
            icon: Icons.dns_outlined,
            title: 'DNS',
            value: ownedWindowsDns && preferences.dnsPreset.address == null
                ? 'POKROV'
                : customDnsError == null ? preferences.dnsPreset.title : 'Нужен другой адрес',
            valueIsAction: true,
            onTap: () => _showDnsPresetSheet(
              context,
              managed: ownedWindowsDns,
              preferences: preferences,
              onChanged: onChanged,
            ),
          ),
          if (!ownedWindowsDns) ...[
            const _SettingsRowDivider(),
            _SettingsRow(
              key: const ValueKey('rules-smart-dns-provider-picker'),
              icon: Icons.dns_outlined,
              title: 'SmartDNS-провайдер',
              value: !smartDnsEligible ? 'Доступно с Premium' : preferences.smartDnsProviderId.isEmpty
                  ? 'Автоматически' : 'Выбран вручную',
              valueIsAction: smartDnsEligible,
              onTap: smartDnsEligible ? () => _showSmartDnsProviderSheet(context,
                preferences: preferences, hostPlatform: hostPlatform,
                load: loadSmartDnsProviders, onChanged: onChanged) : null,
            ),
          ],
          if (!ownedWindowsDns && preferences.dnsPreset != PokrovDnsPreset.automatic && customDnsError == null) ...[
            const _SettingsRowDivider(),
            _RoutingToggleRow(
              key: const ValueKey('rules-dns-direct-toggle'),
              title: 'DNS напрямую · лаборатория',
              enabled: !windowsAppScope || preferences.dnsTransport == PokrovDnsTransport.direct,
              subtitle: windowsAppScope
                  ? 'Недоступно в режиме выбора приложений. Сохранённую настройку можно выключить.'
                  : preferences.dnsTransport == PokrovDnsTransport.direct &&
                      fallbackMode == RouteMode.fullTunnel
                  ? 'Настройка сохранена. В режиме «Всё через POKROV» DoH идёт через VPN.'
                  : preferences.dnsTransport == PokrovDnsTransport.direct
                  ? 'Только зашифрованный DoH идёт без VPN. IP-адрес не меняется.'
                  : fallbackMode == RouteMode.selectiveServices
                  ? 'Часть запросов DNS идёт напрямую по правилам маршрута.'
                  : 'DoH идёт через VPN.',
              value: preferences.dnsTransport == PokrovDnsTransport.direct,
              onChanged: (value) => onChanged(
                preferences.copyWith(
                  dnsTransport: value
                      ? PokrovDnsTransport.direct
                      : PokrovDnsTransport.vpn,
                ),
              ),
            ),
          ],
          if (target == null) ...[
            const _SettingsRowDivider(),
            _lanControls(context),
          ],
        ],
      ),
    );
  }

  Future<void> _editLan(BuildContext context) async {
    final subnets = await _showLanSubnetsSheet(context, preferences.lanSubnets);
    if (subnets == null || !context.mounted) return;
    onChanged(preferences.copyWith(
      lanSubnets: subnets,
      allowLan: subnets.isNotEmpty && (preferences.allowLan || preferences.lanSubnets.isEmpty),
    ));
  }

  Widget _lanControls(BuildContext context) => Column(
        children: [
          _RoutingToggleRow(
            key: const ValueKey('rules-lan-toggle'),
            title: 'Локальная сеть',
            subtitle: preferences.lanSubnets.isEmpty
                ? 'Нажми, чтобы разрешить доступ к устройству или подсети.'
                : 'Только заданные подсети идут напрямую. Правило действует в любой сети с этими адресами.',
            value: preferences.allowLan,
            onChanged: (value) {
              if (value && preferences.lanSubnets.isEmpty) {
                _editLan(context);
              } else {
                onChanged(preferences.copyWith(allowLan: value));
              }
            },
          ),
          _SettingsRow(
            key: const ValueKey('rules-lan-subnets'),
            icon: Icons.lan_outlined,
            title: 'Подсети LAN',
            value: preferences.lanSubnets.isEmpty ? 'Добавить' : '${preferences.lanSubnets.length}',
            valueIsAction: true,
            onTap: () => _editLan(context),
          ),
          if (preferences.lanSubnets.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(preferences.lanSubnets.join(', '),
                style: Theme.of(context).textTheme.bodySmall),
            ),
        ],
      );
}

class _TrustedWifiCard extends StatefulWidget {
  const _TrustedWifiCard({
    required this.hostPlatform,
    required this.preferences,
    required this.onChanged,
    required this.onReadCurrentWifi,
    required this.onRequestWifiPermission,
  });

  final HostPlatform hostPlatform;
  final PokrovRoutingPreferences preferences;
  final ValueChanged<PokrovRoutingPreferences> onChanged;
  final PokrovWifiProbe onReadCurrentWifi;
  final PokrovWifiPermissionRequester onRequestWifiPermission;

  @override
  State<_TrustedWifiCard> createState() => _TrustedWifiCardState();
}

class _TrustedWifiCardState extends State<_TrustedWifiCard> {
  bool _busy = false;
  PokrovWifiNetworkStatus? _lastStatus;

  Future<void> _detectCurrentWifi() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    final status = await widget.onReadCurrentWifi();
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _lastStatus = status;
    });
    final name = status.name;
    if (name == null || name.isEmpty) {
      return;
    }
    _addName(name);
  }

  Future<void> _requestPermission() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    final requested = await widget.onRequestWifiPermission();
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _lastStatus = PokrovWifiNetworkStatus(
        connected: true,
        name: null,
        permissionRequired: true,
        reason: requested ? 'permission_requested' : 'permission_failed',
      );
    });
  }

  void _addName(String rawName) {
    final name = rawName;
    if (name.isEmpty || name.length > 64) {
      return;
    }
    final names = <String>[
      name,
      ...widget.preferences.trustedWifiNames.where(
        (item) => item != name,
      ),
    ].take(20).toList(growable: false);
    widget.onChanged(widget.preferences.copyWith(trustedWifiNames: names));
  }

  Future<void> _addManually() async {
    var input = '';
    final result = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          8,
          20,
          20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Доверенная Wi-Fi сеть',
              style: Theme.of(sheetContext).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              'Введи точное имя сети. Пароль не нужен и не сохраняется.',
              style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                    color: PokrovPalette.of(sheetContext).muted,
                  ),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('rules-trusted-wifi-manual-input'),
              autofocus: true,
              maxLength: 64,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(labelText: 'Имя Wi-Fi'),
              onChanged: (value) {
                input = value;
              },
              onSubmitted: (value) =>
                  Navigator.of(sheetContext).pop(value),
            ),
            const SizedBox(height: 10),
            FilledButton(
              key: const ValueKey('rules-trusted-wifi-manual-save'),
              onPressed: () => Navigator.of(sheetContext).pop(input),
              child: const Text('Добавить'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || result == null) {
      return;
    }
    _addName(result);
  }

  String? _statusCopy() {
    final status = _lastStatus;
    if (status == null) {
      return null;
    }
    if (status.name?.isNotEmpty == true) {
      return 'Сеть «${status.name}» добавлена.';
    }
    if (status.reason == 'permission_requested') {
      return 'После системного разрешения нажми «Определить текущую» ещё раз.';
    }
    if (status.permissionRequired) {
      return 'Android скрывает имя сети без разрешения на точное местоположение.';
    }
    if (status.reason == 'ssid_unavailable') {
      return 'Android пока не сообщил имя сети. Проверь, что геолокация включена, и нажми «Определить текущую» ещё раз.';
    }
    if (!status.connected) {
      return 'Устройство сейчас не подключено к Wi-Fi.';
    }
    return 'Имя текущей сети определить не удалось. Добавь его вручную.';
  }

  @override
  Widget build(BuildContext context) {
    final preferences = widget.preferences;
    final p = PokrovPalette.of(context);
    final statusCopy = _statusCopy();
    return _SectionCard(
      key: const ValueKey('rules-trusted-wifi'),
      title: 'Доверенный Wi-Fi',
      lines: const [
        'Включи паузу, чтобы POKROV не подключался в выбранных сетях. Если VPN уже включён, он приостановится, когда ты вернёшься в приложение.',
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _RoutingToggleRow(
            key: const ValueKey('rules-trusted-wifi-toggle'),
            title: 'Пауза в доверенных сетях',
            subtitle: preferences.trustedWifiNames.isEmpty
                ? 'Сначала добавь хотя бы одну сеть.'
                : 'Точное совпадение по имени Wi-Fi.',
            value: preferences.pauseOnTrustedWifi,
            enabled: preferences.trustedWifiNames.isNotEmpty,
            onChanged: (value) => widget.onChanged(preferences.copyWith(pauseOnTrustedWifi: value)),
          ),
          if (widget.hostPlatform == HostPlatform.android) ...[
            const _SettingsRowDivider(),
            _RoutingToggleRow(
              key: const ValueKey('rules-untrusted-wifi-auto-connect'),
              title: 'Подключаться в незнакомом Wi-Fi',
              subtitle: 'Пока приложение открыто и разрешения уже выданы. Имя сети должно быть известно.',
              value: preferences.autoConnectOnUntrustedWifi,
              onChanged: (value) => widget.onChanged(
                preferences.copyWith(autoConnectOnUntrustedWifi: value),
              ),
            ),
          ],
          if (preferences.trustedWifiNames.isNotEmpty) ...[
            const _SettingsRowDivider(),
            for (final name in preferences.trustedWifiNames)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    Icon(Icons.wifi_rounded, size: 20, color: p.accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        name,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    IconButton(
                      key: ValueKey('rules-trusted-wifi-remove-$name'),
                      tooltip: 'Удалить сеть',
                      onPressed: () {
                        final next = preferences.trustedWifiNames
                            .where((item) => item != name)
                            .toList(growable: false);
                        widget.onChanged(
                          preferences.copyWith(
                            trustedWifiNames: next,
                            pauseOnTrustedWifi: next.isNotEmpty &&
                                preferences.pauseOnTrustedWifi,
                          ),
                        );
                      },
                      icon: const Icon(Icons.remove_circle_outline_rounded),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('rules-trusted-wifi-detect'),
                onPressed: _busy ? null : _detectCurrentWifi,
                icon: _busy
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.my_location_rounded),
                label: const Text('Определить текущую'),
              ),
              TextButton(
                key: const ValueKey('rules-trusted-wifi-manual'),
                onPressed: _busy ? null : _addManually,
                child: const Text('Добавить вручную'),
              ),
            ],
          ),
          if (statusCopy != null) ...[
            const SizedBox(height: 8),
            Text(
              statusCopy,
              key: const ValueKey('rules-trusted-wifi-status'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: p.muted,
                  ),
            ),
          ],
          if (_lastStatus?.permissionRequired == true &&
              widget.hostPlatform == HostPlatform.android) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const ValueKey('rules-trusted-wifi-permission'),
                onPressed: _busy ? null : _requestPermission,
                child: const Text('Разрешить видеть имя Wi-Fi'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AlwaysOnGuideCard extends StatelessWidget {
  const _AlwaysOnGuideCard({
    required this.hostPlatform,
    required this.onOpenVpnSettings,
  });

  final HostPlatform hostPlatform;
  final PokrovVpnSettingsLauncher onOpenVpnSettings;

  @override
  Widget build(BuildContext context) {
    final isAndroid = hostPlatform == HostPlatform.android;
    return _SectionCard(
      key: const ValueKey('rules-always-on-guide'),
      title:
          isAndroid ? 'Постоянный VPN' : 'Защита при запуске',
      lines: [
        isAndroid
            ? 'В настройках Android можно включить постоянное подключение и запретить доступ в интернет без VPN.'
            : 'При входе в Windows приложение может открываться само. Подключить VPN нужно вручную.',
      ],
      child: Column(
        children: [
          _SettingsRow(
            key: const ValueKey('rules-always-on-help'),
            icon: Icons.lock_outline_rounded,
            title: isAndroid ? 'Как включить безопасно' : 'Как это работает',
            value: 'Инструкция',
            valueIsAction: true,
            onTap: () => _showInfoSheet(
              context,
              title: isAndroid
                  ? 'Постоянный VPN в Android'
                  : 'Подключение при запуске Windows',
              lines: isAndroid
                  ? const [
                      'Открой настройки Android → Сеть и интернет → VPN → POKROV.',
                      'Включи постоянный VPN. Проверь, открываются ли сайты.',
                      'Только после проверки включай «Блокировать соединения без VPN». Если VPN отключится, интернет пропадёт.',
                      'В режиме «Только выбранные через VPN» остальные приложения тоже останутся без сети.',
                    ]
                  : const [
                      'Открой «Настройки» → «Работа приложения» и включи «Запускать вместе с Windows».',
                      'После входа в Windows нажми «Подключить». Состояние VPN видно на главной и у значка POKROV рядом с часами.',
                    ],
            ),
          ),
          if (isAndroid) ...[
            const _SettingsRowDivider(),
            _SettingsRow(
              key: const ValueKey('rules-open-vpn-settings'),
              icon: Icons.open_in_new_rounded,
              title: 'Системные настройки VPN',
              value: 'Открыть',
              valueIsAction: true,
              onTap: () async {
                final opened = await onOpenVpnSettings();
                if (!context.mounted || opened) {
                  return;
                }
                showPokrovSnack(
                  context,
                  'Android не открыл настройки VPN на этом устройстве.',
                  tone: PokrovSnackTone.danger,
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _RoutingToggleRow extends StatelessWidget {
  const _RoutingToggleRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Semantics(
      container: true,
      enabled: enabled,
      label: title,
      hint: subtitle,
      toggled: value,
      onTap: enabled ? () => onChanged(!value) : null,
      child: ExcludeSemantics(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: enabled ? () => onChanged(!value) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              color: p.ink,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: p.muted,
                              height: 1.28,
                            ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                ExcludeFocus(child: Switch.adaptive(
                  value: value,
                  onChanged: enabled ? onChanged : null,
                )),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RouteOverrideRow extends StatelessWidget {
  const _RouteOverrideRow({required this.rule, required this.directPaused, required this.onRemove});

  final PokrovRouteOverride rule;
  final bool directPaused;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final direct = rule.action == PokrovRouteAction.direct;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(
            direct ? Icons.call_split_rounded : Icons.shield_outlined,
            color: direct ? p.muted : p.accent,
            size: 20,
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  rule.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w600,
                      ),
                ),
                Text(
                  '${_routeMatchTypeLabel(rule.matchType)} · ${direct ? (directPaused ? 'Напрямую · не применяется' : 'Напрямую') : 'Через VPN'}',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: p.muted,
                      ),
                ),
              ],
            ),
          ),
          IconButton(
            key: ValueKey('rules-custom-remove-${rule.id}'),
            tooltip: 'Удалить правило',
            onPressed: onRemove,
            icon: const Icon(Icons.remove_circle_outline_rounded),
          ),
        ],
      ),
    );
  }
}

class _RouteDecisionProbe extends StatefulWidget {
  const _RouteDecisionProbe({
    required this.preferences,
    required this.fallbackMode,
    required this.hostPlatform,
    required this.onLessonCompleted,
  });

  final PokrovRoutingPreferences preferences;
  final RouteMode fallbackMode;
  final HostPlatform hostPlatform;
  final VoidCallback onLessonCompleted;

  @override
  State<_RouteDecisionProbe> createState() => _RouteDecisionProbeState();
}

class _RouteDecisionProbeState extends State<_RouteDecisionProbe> {
  final TextEditingController _controller = TextEditingController();
  PokrovRouteDecision? _decision;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _explain() {
    final value = _controller.text.trim();
    if (PokrovRouteOverride.tryCreate(
          value: value,
          action: PokrovRouteAction.vpn,
        ) ==
        null) {
      setState(() {
        _decision = null;
        _error = 'Введи домен, IP или подсеть CIDR.';
      });
      return;
    }
    setState(() {
      _decision = explainPokrovRouteDecision(
        destination: value,
        preferences: widget.preferences,
        fallbackMode: widget.fallbackMode,
        hostPlatform: widget.hostPlatform,
      );
      _error = null;
    });
    widget.onLessonCompleted();
  }

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Container(
      key: const ValueKey('rules-route-explainer'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surfaceMuted,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Куда пойдёт адрес?',
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  color: p.ink,
                  fontWeight: FontWeight.w700,
                ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('rules-route-explainer-input'),
            controller: _controller,
            autocorrect: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _explain(),
            decoration: InputDecoration(
              hintText: 'example.com или 10.0.0.0/8',
              errorText: _error,
              suffixIcon: IconButton(
                tooltip: 'Проверить маршрут',
                onPressed: _explain,
                icon: const Icon(Icons.arrow_forward_rounded),
              ),
            ),
          ),
          if (_decision != null) ...[
            const SizedBox(height: 10),
            Text(
              _decision!.action == PokrovRouteAction.vpn
                  ? 'Через POKROV VPN'
                  : _decision!.action == PokrovRouteAction.direct ? 'Напрямую' : 'Заблокировано',
              key: const ValueKey('rules-route-explainer-result'),
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: _decision!.action == PokrovRouteAction.vpn
                        ? p.accent
                        : p.ink,
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 3),
            Text(
              _decision!.reason,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: p.muted,
                  ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<List<String>?> _showLanSubnetsSheet(BuildContext context, List<String> initial) {
  var value = initial.join('\n');
  String? error;
  return showModalBottomSheet<List<String>>(
    context: context, isScrollControlled: true, showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) => StatefulBuilder(builder: (context, setSheetState) {
      return SafeArea(top: false, child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(22, 4, 22, 22 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Подсети локальной сети', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text('Введи адрес устройства (192.168.1.20) или подсеть (192.168.1.0/24). До 16 адресов, каждый с новой строки.'),
            const SizedBox(height: 12),
            TextFormField(
              key: const ValueKey('rules-lan-subnets-input'), initialValue: value,
              autocorrect: false, enableSuggestions: false, minLines: 3, maxLines: 6,
              maxLength: 1100, keyboardType: TextInputType.multiline,
              onChanged: (next) => value = next,
              decoration: InputDecoration(labelText: 'Адрес или подсеть', errorText: error),
            ),
            const SizedBox(height: 8),
            const Text('Доступны частные адреса IPv4 и IPv6 ULA. Правило действует во всех сетях с такими адресами. Чтобы отключить доступ, очисти список.'),
            const SizedBox(height: 16),
            FilledButton(
              key: const ValueKey('rules-lan-subnets-save'),
              onPressed: () {
                final lines = value.split(RegExp(r'[\n,;]+')).map((line) => line.trim())
                    .where((line) => line.isNotEmpty).toList();
                final subnets = lines.map((line) => normalizePokrovLanSubnet(
                  line.contains('/') ? line : '$line/${line.contains(':') ? 128 : 32}',
                )).toList();
                if (lines.length > 16 || subnets.any((subnet) => subnet == null)) {
                  setSheetState(() => error = 'Укажи до 16 частных подсетей CIDR. Публичные адреса и диапазон всего интернета недопустимы.');
                  return;
                }
                final normalized = subnets.cast<String>().toSet().toList()..sort();
                Navigator.of(sheetContext).pop(List<String>.unmodifiable(normalized));
              },
              child: Text(initial.isEmpty ? 'Добавить и включить' : 'Сохранить подсети'),
            ),
          ],
        ),
      ));
    }),
  );
}

Future<void> _showAddRouteRuleSheet(
  BuildContext context, {
  required ValueChanged<PokrovRouteOverride> onAdded,
}) async {
  var value = '';
  var action = PokrovRouteAction.vpn;
  String? error;
  final result = await showModalBottomSheet<PokrovRouteOverride>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) {
        final p = PokrovPalette.of(context);
        return SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              22,
              4,
              22,
              22 + MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Новое правило',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Например: youtube.com, 1.1.1.1 или 10.0.0.0/8.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: p.muted,
                      ),
                ),
                const SizedBox(height: 16),
                TextFormField(
                  key: const ValueKey('rules-custom-value-input'),
                  autofocus: true,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  onChanged: (next) => value = next,
                  decoration: InputDecoration(
                    labelText: 'Домен, IP или подсеть',
                    errorText: error,
                  ),
                ),
                const SizedBox(height: 14),
                SegmentedButton<PokrovRouteAction>(
                  key: const ValueKey('rules-custom-action'),
                  segments: const [
                    ButtonSegment(
                      value: PokrovRouteAction.vpn,
                      label: Text('Через VPN'),
                      icon: Icon(Icons.shield_outlined),
                    ),
                    ButtonSegment(
                      value: PokrovRouteAction.direct,
                      label: Text('Напрямую'),
                      icon: Icon(Icons.call_split_rounded),
                    ),
                  ],
                  selected: <PokrovRouteAction>{action},
                  onSelectionChanged: (selection) => setSheetState(() {
                    action = selection.first;
                  }),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  key: const ValueKey('rules-custom-save'),
                  onPressed: () {
                    final rule = PokrovRouteOverride.tryCreate(
                      value: value,
                      action: action,
                    );
                    if (rule == null) {
                      setSheetState(() {
                        error = 'Проверь формат адреса.';
                      });
                      return;
                    }
                    Navigator.of(sheetContext).pop(rule);
                  },
                  child: const Text('Сохранить правило'),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
  if (result != null) {
    onAdded(result);
  }
}

Future<void> _showSmartDnsProviderSheet(BuildContext context, {
  required PokrovRoutingPreferences preferences,
  required HostPlatform hostPlatform,
  required Future<VerifiedSmartAccessProviderPolicy> Function()? load,
  required ValueChanged<PokrovRoutingPreferences> onChanged,
}) async {
  final result = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (_) => _SmartDnsProviderSheet(preferences: preferences,
      hostPlatform: hostPlatform, load: load),
  );
  if (result != null && context.mounted) onChanged(preferences.copyWith(smartDnsProviderId: result));
}

class _SmartDnsProviderSheet extends StatefulWidget {
  const _SmartDnsProviderSheet({required this.preferences, required this.hostPlatform, required this.load});
  final PokrovRoutingPreferences preferences;
  final HostPlatform hostPlatform;
  final Future<VerifiedSmartAccessProviderPolicy> Function()? load;

  @override
  State<_SmartDnsProviderSheet> createState() => _SmartDnsProviderSheetState();
}

class _SmartDnsProviderSheetState extends State<_SmartDnsProviderSheet> {
  static const _loadFailure = 'Не удалось загрузить SmartDNS-провайдеров. Попробуй ещё раз.';
  VerifiedSmartAccessProviderPolicy? _policy;
  bool _loading = true;
  String? _failureMessage;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    _expiry?.cancel();
    setState(() { _loading = true; _failureMessage = null; _policy = null; });
    try {
      final policy = await widget.load?.call();
      if (!mounted) return;
      _policy = policy;
      if (policy != null) _scheduleBoundary(policy);
    } on BootstrapFailure catch (error) {
      if (mounted) {
        _failureMessage = error.statusCode == HttpStatus.forbidden &&
            error.operation == 'GET /api/client/smart-access/providers?resolver_bootstrap_ip=1'
            ? error.message : _loadFailure;
      }
    } on Object {
      if (mounted) _failureMessage = _loadFailure;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _scheduleBoundary(VerifiedSmartAccessProviderPolicy policy) {
    _expiry?.cancel();
    final now = DateTime.now().toUtc();
    final dates = <DateTime>[policy.issuedAt, policy.expiresAt];
    for (final collection in ['permissions', 'capabilities']) {
      for (final row in (policy.payload[collection]! as List).cast<Map<String, Object?>>()) {
        dates.add(DateTime.parse(row[collection == 'permissions' ? 'issued_at' : 'observed_at']! as String));
        dates.add(DateTime.parse(row['expires_at']! as String));
      }
    }
    final pending = dates.where((date) => date.isAfter(now)).toList()..sort();
    if (pending.isEmpty) return;
    _expiry = Timer(pending.first.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleBoundary(policy);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final preferences = widget.preferences;
    final providers = _policy == null ? <Map<String, Object?>>[] :
        availableSmartAccessProviders(policy: _policy!,
          platform: widget.hostPlatform.name, now: DateTime.now());
    final selectionAvailable = providers.any((row) => row['provider_id'] == preferences.smartDnsProviderId);
    return SafeArea(top: false, child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 4, 22, 22),
      child: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('SmartDNS для сервисов', style: Theme.of(context).textTheme.titleLarge?.copyWith(
          color: p.ink, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        const Text('Выбор действует при следующем подключении для сервисов с разрешённым SmartDNS. Обычный DNS и AdGuard настраиваются отдельно. Без действующего разрешения сервис идёт через VPN.'),
        const SizedBox(height: 8),
        const Text('Выбирая внешнего провайдера, ты разрешаешь передавать ему свой IP и домены этих сервисов. Их HTTPS-трафик проходит через его ретранслятор без расшифровки.'),
        const SizedBox(height: 12),
        ListTile(key: const ValueKey('rules-smart-dns-provider-automatic'),
          contentPadding: EdgeInsets.zero, title: const Text('Автоматически'),
          subtitle: const Text('POKROV по умолчанию; сохраняет текущий выбор и разрешённый резерв.'),
          trailing: preferences.smartDnsProviderId.isEmpty ? Icon(Icons.check_rounded, color: p.accent) : null,
          onTap: () => Navigator.of(context).pop('')),
        if (_loading)
          const Padding(padding: EdgeInsets.all(12), child: Center(child: CircularProgressIndicator())),
        if (_failureMessage case final message?) Text(message),
        if (!_loading && _failureMessage == null && providers.isEmpty)
          const Text('Сейчас нет доступных подписанных провайдеров. Можно оставить автоматический выбор.'),
        if (preferences.smartDnsProviderId.isNotEmpty && !selectionAvailable &&
            !_loading)
          const Text('Сохранённый провайдер сейчас недоступен. До получения действующего разрешения используется VPN.'),
        for (final provider in providers)
          ListTile(key: ValueKey('rules-smart-dns-provider-${provider['provider_id']}'),
            contentPadding: EdgeInsets.zero,
            title: Text(provider['kind'] == 'owned' ? 'POKROV' : Uri.parse(provider['resolver_url']! as String).host),
            subtitle: Text(provider['kind'] == 'owned' ? 'Собственный провайдер' : 'Внешний провайдер'),
            trailing: preferences.smartDnsProviderId == provider['provider_id']
                ? Icon(Icons.check_rounded, color: p.accent) : null,
            onTap: () {
              final current = availableSmartAccessProviders(policy: _policy!,
                platform: widget.hostPlatform.name, now: DateTime.now());
              if (current.any((row) => row['provider_id'] == provider['provider_id'])) {
                Navigator.of(context).pop(provider['provider_id']! as String);
              } else { setState(() {}); }
            }),
        TextButton.icon(key: const ValueKey('rules-smart-dns-provider-refresh'),
          onPressed: _loading || widget.load == null ? null : _refresh,
          icon: const Icon(Icons.refresh_rounded), label: const Text('Обновить провайдеров')),
      ]),
    ));
  }
}

Future<void> _showDnsPresetSheet(
  BuildContext context, {
  required bool managed,
  required PokrovRoutingPreferences preferences,
  required ValueChanged<PokrovRoutingPreferences> onChanged,
}) async {
  final selected = managed && preferences.dnsPreset.address == null
      ? PokrovDnsPreset.automatic : preferences.dnsPreset;
  var customDnsUrl = preferences.customDnsUrl;
  String? error = preferences.customDnsError;
  final result = await showModalBottomSheet<PokrovRoutingPreferences>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) => StatefulBuilder(
      builder: (context, setSheetState) {
        final p = PokrovPalette.of(context);
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              22,
              4,
              22,
              22 + MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Защищённый DNS',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 8),
                Text(
                  managed
                      ? 'По умолчанию используется POKROV. Если выбрать другой сервис, он получит DNS-запросы через HTTPS внутри VPN.'
                      : '«Автоматически» сохраняет DNS профиля POKROV. Внешние варианты используют DNS-over-HTTPS; путь DoH можно изменить после выбора.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: p.muted,
                      ),
                ),
                const SizedBox(height: 12),
                for (final preset in PokrovDnsPreset.values.where((p) => !managed || p != PokrovDnsPreset.custom)) ...[
                  if (preset == PokrovDnsPreset.wlrus || preset == PokrovDnsPreset.quad9)
                    Padding(
                      padding: const EdgeInsets.only(top: 16, bottom: 4),
                      child: Text(
                        preset == PokrovDnsPreset.wlrus ? 'Для Gemini и других ИИ-сервисов' : 'Другие DNS',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(color: p.muted),
                      ),
                    ),
                  ListTile(
                    key: ValueKey('rules-dns-${preset.name}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(managed && preset == PokrovDnsPreset.automatic ? 'POKROV' : preset.title),
                    subtitle: preset == PokrovDnsPreset.automatic ? const Text('По умолчанию') : null,
                    trailing: selected == preset
                        ? Icon(Icons.check_rounded, color: p.accent)
                        : null,
                    onTap: () {
                      if (preset == PokrovDnsPreset.custom) {
                        setSheetState(() {
                          error = null;
                        });
                        return;
                      }
                      Navigator.of(sheetContext).pop(
                        preferences.copyWith(
                          dnsPreset: preset,
                          dnsTransport: managed ? PokrovDnsTransport.vpn : preferences.dnsTransport,
                          customDnsUrl: '',
                        ),
                      );
                    },
                  ),
                ],
                if (!managed) ...[
                  TextFormField(
                    key: const ValueKey('rules-dns-custom-input'),
                    initialValue: preferences.customDnsUrl,
                    autocorrect: false,
                    keyboardType: TextInputType.url,
                    onChanged: (value) => customDnsUrl = value,
                    decoration: InputDecoration(
                      labelText: 'Свой HTTPS DoH-адрес',
                      hintText: 'https://dns.example/dns-query',
                      errorText: error,
                      errorMaxLines: 3,
                    ),
                  ),
                  const SizedBox(height: 14),
                  FilledButton(
                    key: const ValueKey('rules-dns-custom-save'),
                    onPressed: () {
                      final value = customDnsUrl.trim();
                      final validationError = pokrovDnsUrlValidationError(value);
                      if (validationError != null) {
                        setSheetState(() {
                          error = validationError;
                        });
                        return;
                      }
                      Navigator.of(sheetContext).pop(
                        preferences.copyWith(
                          dnsPreset: PokrovDnsPreset.custom,
                          customDnsUrl: value,
                        ),
                      );
                    },
                    child: const Text('Использовать свой DNS'),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    ),
  );
  if (result != null) {
    onChanged(result);
  }
}

Future<void> _showWindowsTunStackSheet(
  BuildContext context, {
  required PokrovRoutingPreferences preferences,
  required ValueChanged<PokrovRoutingPreferences> onChanged,
}) async {
  final result = await showModalBottomSheet<PokrovTunStack>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) {
      final p = PokrovPalette.of(sheetContext);
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Сетевой стек VPN',
                style: Theme.of(sheetContext).textTheme.titleLarge?.copyWith(
                      color: p.ink,
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const SizedBox(height: 8),
              Text(
                'System — стабильный вариант по умолчанию. Mixed и gVisor нужны только для совместимости с отдельными сетями.',
                style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                      color: p.muted,
                    ),
              ),
              const SizedBox(height: 12),
              for (final stack in PokrovTunStack.values)
                ListTile(
                  key: ValueKey('rules-windows-stack-${stack.name}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(stack.title),
                  trailing: preferences.tunStack == stack
                      ? Icon(Icons.check_rounded, color: p.accent)
                      : null,
                  onTap: () => Navigator.of(sheetContext).pop(stack),
                ),
            ],
          ),
        ),
      );
    },
  );
  if (result != null) {
    onChanged(preferences.copyWith(tunStack: result));
  }
}

String _routeMatchTypeLabel(PokrovRouteMatchType type) => switch (type) {
      PokrovRouteMatchType.domain => 'Домен',
      PokrovRouteMatchType.ip => 'IP',
      PokrovRouteMatchType.subnet => 'Подсеть',
    };
