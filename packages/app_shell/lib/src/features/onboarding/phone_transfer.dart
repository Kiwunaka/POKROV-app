part of pokrov_app_shell;

extension _PhoneTransfer on _PokrovSeedShellState {
  VoidCallback? get _transferAction => widget.appContext.hostPlatform == HostPlatform.android &&
          _television == null &&
          !pokrovPrivateClient &&
          _deviceLinks != null
      ? _openPhoneExport
      : null;

  Future<DevicePairingClaimResult> _withDeviceChoice({
    required Future<DevicePairingClaimResult> Function() login,
    required String code,
    String? email,
  }) async {
    try {
      return await login();
    } on BootstrapFailure catch (failure) {
      final links = _deviceLinks;
      if (!mounted || links == null || failure.code != 'device_limit_reached') rethrow;
      // Both regular login routes roll back consumption of the proof on a full account.
      return _verifiedDeviceLogin(code: code, email: email);
    }
  }

  Future<DevicePairingClaimResult> _verifiedDeviceLogin({required String code, String? email}) async {
    final links = _deviceLinks;
    if (links == null) throw const BootstrapFailure('Вход по коду недоступен. Открой кабинет POKROV.');
    final pending = await links.replacementLogin(email: email, code: code);
    try {
      if (mounted && pending.review.status == 'ready') {
        return await links.completeLogin(pending, null);
      }
      final selected = mounted ? await _chooseReplacement(context, pending.review) : null;
      if (!mounted || selected == null) {
        throw const BootstrapFailure('Замена отменена. Доступ на старом устройстве сохранён.',
            code: 'device_replacement_cancelled');
      }
      return await links.completeLogin(pending, selected);
    } on Object {
      await links.cancel(pending.ticket);
      rethrow;
    }
  }

  Map<String, Object?> _phoneSettings() {
    final current = _clientExperience;
    return {
      'theme': widget.themeMode.name,
      'interface': current.interfaceMode.name,
      'tiles': _shownHomeTileIds,
      'nodes': current.favoriteNodeCodes,
      'countries': current.favoriteCountryCodes,
      'country': current.preferredCountryCode,
      'autoWhitelist': current.autoWhitelistEnabled,
      'bypass': current.routingPreferences.localDpiEnabled,
      'mode': _selectedRouteMode.name,
      'apps': current.selectedAppIds,
      if (_selectedRouteMode == RouteMode.selectiveServices)
        'services': current.routingPreferences.selectedCatalogServiceIds.toList(),
    };
  }

  Future<void> _openPhoneExport() async {
    final request = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => _TransferCodeSheet(links: _deviceLinks!),
    );
    if (!mounted || request == null) return;
    if (request == 'receive') {
      await _openPhoneImport();
    } else {
      await _openPhoneReview(request);
    }
  }

  Future<void> _openPhoneImport() async {
    if (_accountSessionChanging) return;
    final ticket = await Navigator.of(context).push<DeviceLinkTicket>(
      MaterialPageRoute(
          builder: (screen) => _DeviceLinkScreen(
                links: _deviceLinks!,
                purpose: 'transfer',
                platform: 'android',
                onBack: () => Navigator.pop(screen),
                onReceive: (ticket) async {
                  final received = await _receiveDeviceLink(ticket);
                  if (received && screen.mounted) Navigator.pop(screen, ticket);
                  return received;
                },
              )),
    );
    if (!mounted || ticket == null) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    final revision = _accountUiRevision;
    if (ticket.remindersTransferred) {
      await _confirmTransferredReminders();
      if (!mounted || revision != _accountUiRevision) return;
    }
    if (ticket.settingsUnavailable) {
      showPokrovSnack(
          context, 'Доступ перенесён. Настройки прочитать не удалось. На этом телефоне они не изменились.');
    }
    final settings = ticket.settings;
    if (settings == null) return;
    final installed = await _loadAndroidInstalledAppCandidates();
    if (!mounted || revision != _accountUiRevision) return;
    final previous = _clientExperience;
    final countries = _locationsCatalog?.countries ?? const <ClientLocationCountry>[];
    final countryCodes = {for (final c in countries) c.code.toUpperCase()};
    final nodeCodes = {
      for (final c in countries)
        for (final city in c.cities) city.code
    };
    final incoming = _TransferSettings(
      settings,
      installed: installed,
      countries: countryCodes,
      nodes: nodeCodes,
      supported: widget.appContext.runtimeProfile.supportedRouteModes,
    );
    final selected = await showModalBottomSheet<Set<String>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => _TransferSettingsSheet(
        incoming: incoming,
        current: previous,
        mode: _selectedRouteMode,
        tiles: _shownHomeTileIds,
        theme: widget.themeMode,
      ),
    );
    if (!mounted || revision != _accountUiRevision || selected == null || selected.isEmpty) return;
    if (selected.contains('theme')) widget.onThemeModeChanged(incoming.theme!);
    if (selected.contains('tiles')) _setHomeTiles(incoming.tiles);
    final apps = selected.contains('apps');
    final country = selected.contains('country');
    final next = _clientExperience.copyWith(
      interfaceMode: selected.contains('interface') ? incoming.interface : null,
      preferredCountryCode: country ? incoming.country : null,
      preferredCandidateRef: country ? '' : null,
      preferredNodeCode: country ? '' : null,
      preferredVariantId: country ? 'direct' : null,
      autoWhitelistEnabled: selected.contains('autoWhitelist') ? incoming.autoWhitelist : null,
      routingPreferences: _clientExperience.routingPreferences.copyWith(
        localDpiEnabled: selected.contains('bypass') ? incoming.bypass : null,
        selectedCatalogServiceIds: apps && incoming.mode == RouteMode.selectiveServices ? incoming.services : null,
      ),
      firstRouteScopeMode: apps ? incoming.mode : null,
      firstRouteScopeConfirmed: apps ? true : null,
      selectedAppIds: apps ? incoming.apps : null,
      catalogVerifiedRuPreset: apps ? false : null,
    );
    _connectionManager.restoreConnectionPreferences(
        next, Map.of(_connectionManager._automaticNodeQuarantineUntil));
    _connectionManager.markProfileDirty();
    _queueClientExperienceWrite();
    if (selected.contains('favorites')) {
      for (final code in incoming.countries) {
        if (!_clientExperience.favoriteCountryCodes.contains(code)) _toggleFavoriteLocation(code, country: true);
      }
      for (final code in incoming.nodes) {
        if (!_clientExperience.favoriteNodeCodes.contains(code)) _toggleFavoriteLocation(code);
      }
    }
    widget.shellController?.refresh();
    showPokrovSnack(context, 'Выбранные настройки сохранены. Правила вступят в силу при следующем подключении.');
  }
}

Future<DeviceReplacement?> _chooseReplacement(BuildContext context, DeviceLinkReview review) {
  return showModalBottomSheet<DeviceReplacement>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text('Какое устройство заменить?', style: Theme.of(sheet).textTheme.titleLarge),
        const SizedBox(height: 8),
        Text('Все места заняты. Для входа на «${review.name}» выбери старое устройство. Замена бесплатна.'),
        const SizedBox(height: 10),
        for (final device in review.replacements)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(device.platform == 'windows' ? Icons.laptop_rounded : Icons.devices_rounded),
            title: Text(device.name),
            subtitle: Text([
              if (device.current) 'Это устройство',
              if (device.lastSeen != null)
                'Активность ${MaterialLocalizations.of(sheet).formatShortDate(device.lastSeen!)}',
            ].join(' · ')),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () async {
              final confirm = await showDialog<bool>(
                context: sheet,
                builder: (dialog) => AlertDialog(
                  title: Text('Заменить «${device.name}»?'),
                  content: Text(
                      '«${device.name}» потеряет доступ после входа на «${review.name}». Срок и число мест не изменятся.'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Отмена')),
                    FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Заменить')),
                  ],
                ),
              );
              if (confirm == true && sheet.mounted) Navigator.pop(sheet, device);
            },
          ),
        if (review.replacements.isEmpty)
          const Text('Свободных личных мест нет. Проверь семейные места в разделе «Устройства».'),
        TextButton(onPressed: () => Navigator.pop(sheet), child: const Text('Отмена')),
      ]),
    ),
  );
}

class _TransferCodeSheet extends StatefulWidget {
  const _TransferCodeSheet({required this.links});
  final DeviceLinkClient links;
  @override
  State<_TransferCodeSheet> createState() => _TransferCodeState();
}

class _TransferCodeState extends State<_TransferCodeSheet> {
  String _code = '';
  String? _error;
  bool _busy = false;

  Future<void> _scan() async {
    const channel = MethodChannel('space.pokrov/acquisition-links');
    try {
      if (await channel.invokeMethod<bool>('openTransferCamera') == true) {
        if (mounted) Navigator.pop(context);
        return;
      }
    } on Object {
      // The manual code uses the same approval path on devices without a scanner.
    }
    if (mounted) setState(() => _error = 'Не удалось открыть камеру. Введи код вручную.');
  }

  Future<void> _check() async {
    if (_busy || _code.length != 8) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final id = await widget.links.phoneRequest(_code);
      if (mounted) Navigator.pop(context, id);
    } on Object catch (error) {
      if (mounted)
        setState(() {
          _busy = false;
          _error = error is BootstrapFailure && error.code == 'phone_code_invalid'
              ? 'Код не подошёл или истёк. Проверь его на новом телефоне.'
              : 'Не удалось проверить код. Проверь соединение и повтори ввод.';
        });
    }
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Перенести доступ', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          const Text(
              'На новом Android нажми «У меня уже есть доступ», затем «Перенести доступ». Наведи камеру на QR-код и открой ссылку в POKROV.'),
          const SizedBox(height: 16),
          FilledButton.icon(
              onPressed: _busy ? null : _scan,
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: const Text('Открыть камеру')),
          const SizedBox(height: 16),
          TextField(
            enabled: !_busy,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(labelText: 'Код с нового телефона', hintText: 'ABCD-EFGH'),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp('[A-Za-z0-9-]')),
              LengthLimitingTextInputFormatter(9)
            ],
            onChanged: (v) => setState(() => _code = v.toUpperCase().replaceAll('-', '')),
            onSubmitted: (_) => _check(),
          ),
          if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          const SizedBox(height: 12),
          OutlinedButton(
              onPressed: _busy || _code.length != 8 ? null : _check,
              child: Text(_busy ? 'Проверяем…' : 'Проверить код')),
          TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context, 'receive'),
              child: const Text('Это новый телефон. Показать QR-код')),
        ]),
      );
}

class _TransferSettings {
  _TransferSettings(
    Map<String, dynamic> data, {
    required List<_SelectedAppCandidate> installed,
    required Set<String> countries,
    required Set<String> nodes,
    required Iterable<RouteMode> supported,
  }) {
    List<String> values(String key, int limit) =>
        data[key] is List ? (data[key] as List).whereType<String>().toSet().take(limit).toList() : [];
    theme = ThemeMode.values.where((v) => v.name == data['theme']).firstOrNull;
    interface = PokrovInterfaceMode.values.where((v) => v.name == data['interface']).firstOrNull;
    tiles = values('tiles', _homeTileIds.length).where(_homeTileIds.contains).toList();
    this.countries = values('countries', 50).map((v) => v.toUpperCase()).where(countries.contains).toList();
    this.nodes = values('nodes', 50).where(nodes.contains).toList();
    final preferred = data['country'] is String ? (data['country'] as String).toUpperCase() : null;
    country = preferred == '' || countries.contains(preferred) ? preferred : null;
    autoWhitelist = data['autoWhitelist'] is bool ? data['autoWhitelist'] as bool : null;
    bypass = data['bypass'] is bool ? data['bypass'] as bool : null;
    mode = supported.where((m) => m.name == data['mode']).firstOrNull;
    services = values('services', 128).where((v) => RegExp(r'^[a-zA-Z0-9._-]{1,64}$').hasMatch(v)).toSet();
    labels = {for (final app in installed) app.identifier: app.label};
    final incoming = values('apps', 128)
        .map((v) => normalizePokrovSelectedAppIdentifier(v, hostPlatform: HostPlatform.android))
        .whereType<String>()
        .toSet();
    apps = incoming.where(labels.containsKey).toList();
    skipped = incoming.where((id) => !labels.containsKey(id)).toList();
  }

  late final ThemeMode? theme;
  late final PokrovInterfaceMode? interface;
  late final List<String> tiles, countries, nodes, skipped;
  late final String? country;
  late final bool? autoWhitelist, bypass;
  late final RouteMode? mode;
  late final Set<String> services;
  late final Map<String, String> labels;
  late List<String> apps;
  bool get requiresApps => mode == RouteMode.selectedApps || mode == RouteMode.excludedApps;
  bool get canApplyRules =>
      mode != null &&
      (!requiresApps || apps.isNotEmpty) &&
      (mode != RouteMode.selectiveServices || services.isNotEmpty);
}

class _TransferSettingsSheet extends StatefulWidget {
  const _TransferSettingsSheet({
    required this.incoming,
    required this.current,
    required this.mode,
    required this.tiles,
    required this.theme,
  });
  final _TransferSettings incoming;
  final PokrovClientExperienceState current;
  final RouteMode mode;
  final List<String> tiles;
  final ThemeMode theme;
  @override
  State<_TransferSettingsSheet> createState() => _TransferSettingsState();
}

class _TransferSettingsState extends State<_TransferSettingsSheet> {
  late final _selected = <String>{
    if (widget.incoming.theme != null) 'theme',
    if (widget.incoming.interface != null) 'interface',
    if (widget.incoming.tiles.isNotEmpty) 'tiles',
    if (widget.incoming.nodes.isNotEmpty || widget.incoming.countries.isNotEmpty) 'favorites',
    if (widget.incoming.country != null) 'country',
    if (widget.incoming.autoWhitelist != null) 'autoWhitelist',
    if (widget.incoming.bypass != null) 'bypass',
  };
  String _theme(ThemeMode mode) => switch (mode) {
        ThemeMode.dark => 'Тёмная',
        ThemeMode.light => 'Светлая',
        ThemeMode.system => 'Как на телефоне',
      };
  String _country(String code) => code.isEmpty ? 'Автоматически' : _locationCountryDisplayName(code, code);
  String _layout(List<String> value) => value.map((v) => _homeTileOptions[v]!.$1).join(', ');
  String _toggle(bool enabled) => enabled ? 'Включён' : 'Выключен';
  String _interface(PokrovInterfaceMode mode) => mode == PokrovInterfaceMode.advanced ? 'Расширенный' : 'Простой';

  Widget _choice(String key, String title, String old, String next, {bool enabled = true}) => CheckboxListTile(
        controlAffinity: ListTileControlAffinity.leading,
        contentPadding: EdgeInsets.zero,
        title: Text(title),
        subtitle: Text(old == next ? 'Без изменений · $old' : 'Сейчас · $old\nПосле переноса · $next'),
        value: enabled && _selected.contains(key),
        onChanged: !enabled
            ? null
            : (v) => setState(() {
                  if (v == true) {
                    _selected.add(key);
                  } else {
                    _selected.remove(key);
                  }
                }),
      );

  Future<void> _pickApps() async {
    final incoming = widget.incoming;
    final result = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _SelectedAppsPickerSheet(
        hostPlatform: HostPlatform.android,
        routeMode: incoming.mode!,
        candidatesFuture: _loadAndroidInstalledAppCandidates(),
        selectedAppIds: incoming.apps,
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      incoming.apps = result;
      if (incoming.canApplyRules) {
        _selected.add('apps');
      } else {
        _selected.remove('apps');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final before = widget.current;
    final next = widget.incoming;
    final received = next.nodes.length + next.countries.length;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text('Доступ перенесён', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        const Text('Выбери настройки для этого телефона. Сними галочку, чтобы оставить текущее значение.'),
        if (next.theme != null) _choice('theme', 'Тема', _theme(widget.theme), _theme(next.theme!)),
        if (next.interface != null)
          _choice('interface', 'Интерфейс', _interface(before.interfaceMode), _interface(next.interface!)),
        if (next.tiles.isNotEmpty)
          _choice('tiles', 'Быстрые действия', _layout(widget.tiles), _layout(next.tiles)),
        if (received > 0)
          _choice(
              'favorites',
              'Избранное',
              '${before.favoriteCountryCodes.length + before.favoriteNodeCodes.length}',
              'доступно для добавления $received'),
        if (next.country != null)
          _choice(
              'country', 'Предпочитаемая страна', _country(before.preferredCountryCode), _country(next.country!)),
        if (next.autoWhitelist != null)
          _choice('autoWhitelist', 'Автоматический обход', _toggle(before.autoWhitelistEnabled),
              _toggle(next.autoWhitelist!)),
        if (next.bypass != null)
          _choice('bypass', 'Обход блокировок', _toggle(before.routingPreferences.localDpiEnabled),
              _toggle(next.bypass!)),
        if (next.mode != null) ...[
          const Divider(),
          _choice(
              'apps', 'Что идёт через VPN', _routeModeShortLabel(widget.mode), _routeModeShortLabel(next.mode!),
              enabled: next.canApplyRules),
          if (next.requiresApps || next.apps.isNotEmpty || next.skipped.isNotEmpty) ...[
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('Найдено приложений · ${next.apps.length} из ${next.apps.length + next.skipped.length}'),
              children: [
                for (final id in next.apps) ListTile(dense: true, title: Text(next.labels[id] ?? id)),
                for (final id in next.skipped)
                  ListTile(dense: true, title: Text(id), subtitle: const Text('Не установлено · пропустим')),
              ],
            ),
            if (!next.canApplyRules) const Text('Совпадений нет. Текущие правила сохранятся.'),
            if (next.requiresApps)
              TextButton(onPressed: _pickApps, child: const Text('Выбрать приложения заново')),
          ],
        ],
        const SizedBox(height: 8),
        const Text('История подключений, диагностика и полученные уведомления останутся на старом телефоне.'),
        const SizedBox(height: 16),
        FilledButton(onPressed: () => Navigator.pop(context, _selected), child: const Text('Применить выбранное')),
        OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Пропустить настройки')),
      ]),
    );
  }
}
