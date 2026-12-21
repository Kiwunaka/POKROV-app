part of pokrov_app_shell;

/// Only connection preferences. No account data, profile payloads, history or
/// credentials are captured, including in the last working selection.
class _VpnSettings {
  const _VpnSettings(this.profile, this.warp);
  final PokrovClientExperienceState profile;
  final bool warp;

  RouteMode get mode => profile.firstRouteScopeMode!;
  PokrovRoutingPreferences get routing => profile.routingPreferences;
  List<String> get apps => profile.selectedAppIds;
  bool get requiresApps => mode == RouteMode.selectedApps || mode == RouteMode.excludedApps;

  _VpnSettings edit(
          {RouteMode? mode,
          PokrovRoutingPreferences? routing,
          bool? warp,
          List<String>? apps,
          bool? verified,
          bool? autoWhitelist}) =>
      _VpnSettings(
          profile.copyWith(
            firstRouteScopeMode: mode,
            routingPreferences: routing,
            selectedAppIds: apps == null ? null : List.unmodifiable(apps),
            catalogVerifiedRuPreset: verified,
            autoWhitelistEnabled: autoWhitelist,
          ),
          warp ?? this.warp);

  _VpnSettings location(
          {String country = '', String node = '', String variant = 'direct', String candidate = ''}) =>
      _VpnSettings(
          profile.copyWith(
            preferredCountryCode: country,
            preferredNodeCode: node,
            preferredVariantId: variant,
            preferredCandidateRef: candidate,
            interfaceMode: candidate.isNotEmpty || node.isNotEmpty ? PokrovInterfaceMode.advanced : null,
          ),
          warp);

  bool sameLocation(_VpnSettings other) =>
      profile.preferredCountryCode == other.profile.preferredCountryCode &&
      profile.preferredNodeCode == other.profile.preferredNodeCode &&
      profile.preferredVariantId == other.profile.preferredVariantId &&
      profile.preferredCandidateRef == other.profile.preferredCandidateRef;

  bool sameAs(_VpnSettings other) =>
      sameLocation(other) &&
      mode == other.mode &&
      warp == other.warp &&
      profile.autoWhitelistEnabled == other.profile.autoWhitelistEnabled &&
      profile.catalogVerifiedRuPreset == other.profile.catalogVerifiedRuPreset &&
      listEquals(apps, other.apps) &&
      _sameRoutingPreferences(routing, other.routing);

  PokrovClientExperienceState mergeInto(PokrovClientExperienceState current) => current.copyWith(
        firstRouteScopeConfirmed: true,
        firstRouteScopeMode: mode,
        selectedAppIds: apps,
        catalogVerifiedRuPreset: profile.catalogVerifiedRuPreset,
        routingPreferences: routing,
        autoWhitelistEnabled: profile.autoWhitelistEnabled,
        preferredCountryCode: profile.preferredCountryCode,
        preferredNodeCode: profile.preferredNodeCode,
        preferredVariantId: profile.preferredVariantId,
        preferredCandidateRef: profile.preferredCandidateRef,
        interfaceMode: profile.interfaceMode,
      );
}

extension ConnectionChanges on ConnectionManager {
  _VpnSettings get _savedSettings => _VpnSettings(
      const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeMode: _selectedRouteMode,
        selectedAppIds: List.unmodifiable(_selectedAppIds),
        catalogVerifiedRuPreset: _clientExperience.catalogVerifiedRuPreset,
        routingPreferences: _clientExperience.routingPreferences,
        preferredNodeCode: _preferredNodeCode,
        preferredVariantId: _preferredVariantId,
        preferredCountryCode: _clientExperience.preferredCountryCode,
        preferredCandidateRef: _clientExperience.preferredCandidateRef,
        autoWhitelistEnabled: _clientExperience.autoWhitelistEnabled,
        interfaceMode: _clientExperience.interfaceMode,
      ),
      _warpRuntimeConsent);

  _VpnSettings get _editing => _pendingSettings ?? _savedSettings;
  bool get hasPendingSettings => _pendingSettings != null;

  bool get canRestoreWorkingSettings {
    final previous = _workingSettings;
    if (!_settingsFailed ||
        _pendingSettings != null ||
        previous == null ||
        previous.sameAs(_savedSettings) ||
        _invalidSelection(previous) != null) return false;
    final prefs = previous.profile;
    final catalog = _locationsCatalog;
    if (prefs.preferredNodeCode.isNotEmpty) {
      return catalog?.cityForNode(prefs.preferredNodeCode) != null;
    }
    if (prefs.preferredCountryCode.isNotEmpty && (catalog == null || catalog.countries.isEmpty)) {
      return _transportCatalog?.candidates.any((choice) => choice.countryCode == prefs.preferredCountryCode) ??
          false;
    }
    return true;
  }

  Future<bool> restoreWorkingSettings() async {
    if (!canRestoreWorkingSettings) return false;
    return _applySelection(_workingSettings!, restore: true);
  }

  void _clearSettings() {
    _settingsOwner++;
    _restoringSettings = false;
    _pendingSettings = null;
    _workingSettings = null;
    _verifiedPreviousDigest = null;
    _settingsFailed = false;
    _applyingSettings = false;
  }

  String? get _verifiedSettingsIdentity {
    final snapshot = _runtimeSnapshot;
    if (snapshot == null || _runtimeBusy || _accessDenialPending ||
        _cachedProfileFallbackGate.authorizationDenied || !_isConnectionProven(snapshot) ||
        snapshot.connectionPending || snapshot.lastFailureKind != null) return null;
    final origin = switch (_appContext.hostPlatform) {
      HostPlatform.windows => _windowsServiceProfileIdentityOrigin,
      HostPlatform.android => 'android_private_stage_request_sha256',
      _ => null,
    };
    if (origin == null || snapshot.profileIdentityOrigin != origin) return null;
    return snapshot.effectiveProfileDigest;
  }

  bool get previousSettingsActive => _settingsFailed && _workingSettings != null &&
      _verifiedPreviousDigest != null && _verifiedPreviousDigest == _verifiedSettingsIdentity;

  RouteMode? get _displayedRoute {
    if (previousSettingsActive) return _workingSettings!.mode;
    if (_settingsFailed && _runtimeSnapshot?.phase == RuntimePhase.running) return null;
    return _selectedRouteMode;
  }

  String get _routeCaption => _displayedRoute == null
      ? 'Маршрут не подтверждён' : _routeModeShortLabel(_displayedRoute!);

  String get _settingsFailureTitle {
    if (previousSettingsActive) return 'Пока действуют прежние настройки';
    if (presentation.isVerified) return 'VPN подключён. Не все изменения применены';
    if (_runtimeSnapshot?.phase == RuntimePhase.running) return 'Не удалось подтвердить подключение';
    return 'Настройки сохранены. VPN не подключён';
  }

  String get _settingsFailureHint {
    if (!presentation.isVerified && _runtimeSnapshot?.lastFailureKind == 'core_egress_dns_failed') {
      return 'VPN не смог найти адрес проверочного сайта. Подключись снова или выбери другую страну.';
    }
    return switch (_handoffIssue) {
      'API-011' => 'Сервер ещё готовит подключение. Попробуй чуть позже.',
      'catalog_unavailable' => 'Не удалось обновить список серверов. Проверь интернет и повтори попытку.',
      'request_timeout' => 'Сервер не ответил вовремя. Попробуй ещё раз.',
      'runtime_busy' => 'POKROV ещё проверял соединение. Повтори попытку.',
      'network_context_unavailable' => 'Не удалось определить сеть. Проверь интернет и повтори попытку.',
      'profile_identity_mismatch' => 'Не удалось подтвердить новые настройки. Попробуй ещё раз.',
      'smart_access_lease_read_unconfirmed' || 'smart_access_restriction_ack_unconfirmed' ||
          'smart_access_restriction_read_unconfirmed' => 'Не удалось проверить правила доступа. Повтори попытку.',
      'protected_handoff_unavailable' => 'Не удалось безопасно переключить соединение. Попробуй ещё раз.',
      _ => 'Попробуй ещё раз или выбери другой сервер.',
    };
  }

  String? _rememberWorking() {
    if (!_managedProfileDirty && presentation.isVerified && !_runtimeBusy && !_settingsFailed) {
      _workingSettings = _savedSettings;
      return _verifiedSettingsIdentity;
    }
    return previousSettingsActive ? _verifiedPreviousDigest : null;
  }

  // Only a new host observation can establish that the exact original
  // profile survived. Never treat it as acceptance of the proposed settings.
  Future<void> _checkPreviousProfile(String? digest, int command) async {
    if (digest == null || !_settingsFailed || _runtimeSnapshot?.phase != RuntimePhase.running) return;
    final owner = _settingsOwner;
    try {
      await readSnapshot();
    } on Object {
      return;
    }
    if (!_disposed && owner == _settingsOwner && command == _settingsCommand &&
        _settingsFailed && digest == _verifiedSettingsIdentity) {
      _update(() => _verifiedPreviousDigest = digest);
    }
  }

  void _stage(_VpnSettings next) {
    if (_disposed || _warpPolicyBusy || _nodePreferenceBusy) return;
    _rememberWorking();
    _update(() => _pendingSettings = next.sameAs(_savedSettings) ? null : next);
  }

  void stageRoute(RouteMode mode) => _stage(_editing.edit(mode: mode));
  void stageRouting(PokrovRoutingPreferences value) => _stage(_editing.edit(routing: value));
  void stageWarp(bool value) => _stage(_editing.edit(warp: value));
  void stageWhitelist(String value) {
    final before = _editing;
    final location = value.isNotEmpty || whitelistProfile(before.profile.preferredCandidateRef).isNotEmpty
        ? before.location(candidate: value)
        : before;
    _stage(location.edit(autoWhitelist: true));
  }

  void stageAutoWhitelist(bool value) {
    final current = _editing;
    final clearing = !value && whitelistProfile(current.profile.preferredCandidateRef).isNotEmpty;
    _stage((clearing ? current.location() : current).edit(autoWhitelist: value));
  }

  bool stageApps(Iterable<String> values, {RouteMode? preset, bool verified = false, bool replace = false}) {
    final before = _editing;
    final additions = values
        .map((value) => normalizePokrovSelectedAppIdentifier(value, hostPlatform: _appContext.hostPlatform))
        .whereType<String>()
        .toSet();
    if (_warpPolicyBusy || _nodePreferenceBusy || additions.isEmpty && !replace) return false;
    final next = {if (preset == null && !replace) ...before.apps, ...additions};
    if (next.length > 128) {
      _notify('Можно выбрать не больше 128 приложений.', tone: PokrovSnackTone.danger);
      return false;
    }
    final mode = preset ?? (before.requiresApps ? before.mode : RouteMode.selectedApps);
    if (!_appContext.runtimeProfile.supportedRouteModes.contains(mode)) return false;
    _stage(before.edit(mode: mode, apps: next.toList(), verified: verified));
    return true;
  }

  void unstageApp(String id) =>
      _stage(_editing.edit(apps: _editing.apps.where((x) => x != id).toList(), verified: false));

  void discardSettings() {
    if (!_applyingSettings) _update(() => _pendingSettings = null);
  }

  // A standalone location keeps its existing admission and immediate-switch
  // behavior. Once a draft exists the same controls only edit that draft.
  Future<void> _chooseLocation(_VpnSettings next, Future<void> Function() select) async {
    if (_applyingSettings || _nodePreferenceBusy || _runtimeBusy) return;
    if (hasPendingSettings) {
      _stage(next);
      return;
    }
    final original = _rememberWorking();
    final owner = _settingsOwner;
    final command = ++_settingsCommand;
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    final before = _savedSettings;
    await select();
    if (_disposed || owner != _settingsOwner || command != _settingsCommand || before.sameAs(_savedSettings))
      return;
    _update(() {
      _verifiedPreviousDigest = null;
      _settingsFailed = wasConnected && (_managedProfileDirty || !presentation.isVerified);
    });
    await _checkPreviousProfile(original, command);
  }

  Future<void> chooseCountry(String code) =>
      _chooseLocation(_editing.location(country: code), () => setPreferredCountry(code));
  Future<void> chooseAuto() => _chooseLocation(_editing.location(), setAutomaticLocation);
  Future<void> chooseServer(String code, String variant) =>
      _chooseLocation(_editing.location(node: code, variant: variant), () => setPreferredLocation(code, variant));
  Future<void> chooseProtocol(String ref) =>
      _chooseLocation(_editing.location(candidate: ref), () => setPreferredCandidate(ref, fromPicker: true));

  String? _invalidSelection(_VpnSettings choice) {
    if (choice.requiresApps && choice.apps.isEmpty) return 'Выбери хотя бы одно приложение или другой маршрут.';
    if (choice.mode == RouteMode.selectiveServices &&
        (!_selectiveServicesAvailable || choice.routing.selectedCatalogServiceIds.isEmpty)) {
      return 'Выбери доступные сервисы или другой маршрут.';
    }
    if (choice.mode != RouteMode.selectiveServices &&
        !_appContext.runtimeProfile.supportedRouteModes.contains(choice.mode)) {
      return 'Этот маршрут недоступен на устройстве.';
    }
    if (choice.warp && !availableConnectionHelpers.contains(choice.routing.connectionHelper)) {
      return 'Выбери доступный способ подключения.';
    }
    if (choice.warp && choice.profile.preferredVariantId != 'direct')
      return 'Выключи WARP или выбери обычный сервер.';
    final country = choice.profile.preferredCountryCode;
    final node = choice.profile.preferredNodeCode;
    final candidate = choice.profile.preferredCandidateRef;
    final catalog = _locationsCatalog;
    if (country.isNotEmpty &&
        catalog != null &&
        catalog.countries.isNotEmpty &&
        !catalog.countries.any((c) =>
            c.code.toUpperCase() == country &&
            c.cities.any((city) => city.variants.isEmpty || city.variants.any((v) => v.available)))) {
      return 'Эта страна сейчас недоступна. Выбери другую.';
    }
    if (node.isNotEmpty && catalog != null) {
      final status = catalog.statusForNode(node);
      final now = DateTime.now();
      if (status != null &&
          (!status.selectable ||
              status.status == 'unavailable' ||
              (status.maintenanceStartsAt?.isAfter(now) == false &&
                  status.maintenanceUntil?.isAfter(now) == true))) {
        return 'Этот сервер недоступен. Выбери другой.';
      }
      if (catalog.variantNotice(node, choice.profile.preferredVariantId) case final notice?) return notice;
    }
    if (candidate.isNotEmpty &&
        candidate != _clientExperience.preferredCandidateRef &&
        !(_transportCatalog?.candidates.any((c) => c.candidateRef == candidate) ?? false) &&
        !(_requestedCountryCatalog?.candidates.any((c) => c.candidateRef == candidate) ?? false) &&
        !whitelistCandidates.any((c) => isAutomaticWhitelistPreference(candidate)
            ? c.profileRef == whitelistProfile(candidate)
            : c.candidateRef == candidate)) {
      return 'Выбранное подключение больше недоступно. Выбери страну заново.';
    }
    return null;
  }

  Future<bool> applyPendingSettings() async {
    final next = _pendingSettings ?? (_settingsFailed ? _savedSettings : null);
    if (next == null) return false;
    return _applySelection(next);
  }

  Future<bool> _applySelection(_VpnSettings next, {bool restore = false}) async {
    if (_disposed || _applyingSettings || _runtimeBusy || _warpPolicyBusy || _nodePreferenceBusy) return false;
    final problem = _invalidSelection(next);
    if (problem != null) {
      _notify(problem, tone: PokrovSnackTone.danger);
      return false;
    }
    final owner = _settingsOwner;
    final command = ++_settingsCommand;
    bool current() => !_disposed && _settingsOwner == owner && command == _settingsCommand;
    final original = _rememberWorking();
    final previous = _savedSettings;
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    final retrySaved = _settingsFailed && !hasPendingSettings;
    _update(() {
      _applyingSettings = true;
      _restoringSettings = restore;
    });
    try {
      if (!next.sameLocation(previous) && next.profile.preferredNodeCode.isNotEmpty) {
        await setPreferredLocation(next.profile.preferredNodeCode, next.profile.preferredVariantId,
            reconnect: false, withWarp: next.warp);
        if (!current() || !next.sameLocation(_savedSettings)) return false;
      }
      final updateHelper = previous.warp != next.warp ||
          next.warp && previous.routing.connectionHelper != next.routing.connectionHelper;
      if (updateHelper) {
        await setWarpRuntimeConsent(next.warp, reconnect: false, transport: next.routing.connectionHelper);
        if (!current() || _warpRuntimeConsent != next.warp) return false;
      }
      if (!current()) return false;
      _cancelAutomaticFailover();
      _update(() {
        _selectedRouteMode = next.mode;
        _selectedAppIds
          ..clear()
          ..addAll(next.apps);
        _clientExperience = next.mergeInto(_clientExperience);
        _preferredNodeCode = next.profile.preferredNodeCode;
        _preferredVariantId = next.profile.preferredVariantId;
        if (!previous.sameLocation(next)) {
          _clearRouteAlternative();
          _stagedNodeCode = '';
          _stagedVariantId = 'direct';
          if (!wasConnected && next.profile.preferredCountryCode != previous.profile.preferredCountryCode) {
            _transportCatalog = null;
          }
        }
        _managedWarpPolicy = _managedWarpPolicy.withTransport(next.routing.connectionHelper);
        markUserProfileChange();
        _pendingSettings = null;
        _settingsFailed = false;
        _verifiedPreviousDigest = null;
        _startAndroidNetworkPolicyObservation();
      });
      if (!listEquals(previous.apps, next.apps)) _recordAndroidSelectedAppCount();
      _invalidateQuickSettingsProfile();
      _queueClientExperienceWrite();
      if (!wasConnected && !restore && !retrySaved) {
        _update(() => _runtimeHeadline = 'Настройки сохранены. Они вступят в силу при подключении.');
        if (!previous.sameLocation(next)) unawaited(refreshTransportCatalog(force: true));
        return true;
      }
      if (wasConnected) {
        final applied = await applyRoutingPreferences(next.routing);
        if (current() &&
            applied &&
            next.routing.pauseOnTrustedWifi &&
            _runtimeSnapshot?.phase != RuntimePhase.running) {
          return true;
        }
      } else {
        await connect();
      }
      if (!current()) return false;
      final verified = presentation.isVerified && !_managedProfileDirty;
      _update(() {
        _settingsFailed = !verified;
        if (verified) _workingSettings = _savedSettings;
      });
      if (!verified) await _checkPreviousProfile(original, command);
      return verified;
    } finally {
      if (!_disposed && owner == _settingsOwner)
        _update(() {
          _applyingSettings = false;
          _restoringSettings = false;
        });
    }
  }
}

extension _SettingsPresentation on _PokrovSeedShellState {
  Widget _changeLine(String change) {
    final parts = change.split(' → ');
    if (parts.length == 1) return Text(change);
    return Text.rich(
        TextSpan(children: [
          TextSpan(text: parts.first),
          const WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6),
                  child: Icon(Icons.arrow_forward_rounded, size: 17))),
          TextSpan(text: parts.last, style: const TextStyle(fontWeight: FontWeight.w700)),
        ]),
        semanticsLabel: 'Было ${parts.first}. Станет ${parts.last}.');
  }

  String _selectionLocation(_VpnSettings selection) {
    final prefs = selection.profile;
    final country = prefs.preferredCountryCode;
    if (country.isNotEmpty) return _locationCountryDisplayName(country, country);
    if (prefs.preferredNodeCode.isNotEmpty) {
      return _locationLabelForNodeCode(prefs.preferredNodeCode, variantId: prefs.preferredVariantId);
    }
    if (prefs.preferredCandidateRef.isNotEmpty) {
      final candidate = _connectionManager._reportedCandidate(prefs.preferredCandidateRef);
      if (candidate == null) return 'Ручной выбор';
      if (candidate.usesWhitelistTransport) {
        return '${_locationCountryDisplayName(candidate.countryCode, candidate.countryCode)} · обход белых списков';
      }
      final code = candidate.countryCode;
      return '${_locationCountryDisplayName(code, code)} · ${_locationCandidateProtocol(candidate)}';
    }
    return 'Авто';
  }

  List<String> _compareSettings(_VpnSettings before, _VpnSettings after) {
    String flag(bool enabled) => enabled ? 'вкл.' : 'выкл.';
    String helper(WarpRuntimeTransport mode) => switch (mode) {
          WarpRuntimeTransport.wireguard => 'WARP · WireGuard',
          WarpRuntimeTransport.masqueH2 => 'WARP · MASQUE',
          WarpRuntimeTransport.psiphon => 'Psiphon',
        };
    String scope(RouteMode value) =>
        value == RouteMode.fullTunnel ? 'Всё через POKROV' : _routeModeShortLabel(value);
    String dns(PokrovRoutingPreferences routing) =>
        '${routing.dnsPreset.title} · ${routing.dnsTransport == PokrovDnsTransport.vpn ? "через VPN" : "напрямую"}';
    String sets(String title, Iterable<String> old, Iterable<String> next) => setEquals(old.toSet(), next.toSet())
        ? '$title · новый порядок'
        : old.length == next.length
            ? '$title · заменено ${old.toSet().difference(next.toSet()).length}'
            : '$title · ${old.length} → ${next.length}';
    final a = before.routing;
    final b = after.routing;
    return [
      if (!before.sameLocation(after)) '${_selectionLocation(before)} → ${_selectionLocation(after)}',
      if (before.mode != after.mode) '${scope(before.mode)} → ${scope(after.mode)}',
      if (!listEquals(before.apps, after.apps)) sets('Приложения', before.apps, after.apps),
      if (before.profile.catalogVerifiedRuPreset != after.profile.catalogVerifiedRuPreset)
        'Готовый набор · ${flag(before.profile.catalogVerifiedRuPreset)} → ${flag(after.profile.catalogVerifiedRuPreset)}',
      if (!setEquals(a.selectedCatalogServiceIds, b.selectedCatalogServiceIds))
        sets('Сервисы', a.selectedCatalogServiceIds, b.selectedCatalogServiceIds),
      if (before.profile.autoWhitelistEnabled != after.profile.autoWhitelistEnabled)
        'Автоматический обход · ${flag(before.profile.autoWhitelistEnabled)} → ${flag(after.profile.autoWhitelistEnabled)}',
      if (before.warp != after.warp || a.connectionHelper != b.connectionHelper)
        '${helper(a.connectionHelper)} ${flag(before.warp)} → ${helper(b.connectionHelper)} ${flag(after.warp)}',
      if (a.killSwitch != b.killSwitch) 'Kill Switch · ${flag(a.killSwitch)} → ${flag(b.killSwitch)}',
      if (a.localDpiEnabled != b.localDpiEnabled)
        'Обход блокировок · ${flag(a.localDpiEnabled)} → ${flag(b.localDpiEnabled)}',
      if (a.dnsPreset != b.dnsPreset || a.dnsTransport != b.dnsTransport)
        'DNS · ${dns(a)} → ${dns(b)}'
      else if (a.customDnsUrl != b.customDnsUrl || a.smartDnsProviderId != b.smartDnsProviderId)
        'DNS · другой сервер',
      if (a.allowLan != b.allowLan) 'Локальная сеть · ${flag(a.allowLan)} → ${flag(b.allowLan)}',
      if (!listEquals(a.lanSubnets, b.lanSubnets)) sets('Подсети', a.lanSubnets, b.lanSubnets),
      if (!setEquals(a.purposeRoutes, b.purposeRoutes))
        sets('Готовые маршруты', a.purposeRoutes.map((e) => e.title), b.purposeRoutes.map((e) => e.title)),
      if (!listEquals(a.overrides.map((e) => e.id).toList(), b.overrides.map((e) => e.id).toList()))
        sets('Свои правила', a.overrides.map((e) => e.id), b.overrides.map((e) => e.id)),
      if (!listEquals(a.trustedWifiNames, b.trustedWifiNames))
        sets('Доверенные сети', a.trustedWifiNames, b.trustedWifiNames),
      if (a.pauseOnTrustedWifi != b.pauseOnTrustedWifi)
        'Пауза в доверенной сети · ${flag(a.pauseOnTrustedWifi)} → ${flag(b.pauseOnTrustedWifi)}',
      if (a.autoConnectOnUntrustedWifi != b.autoConnectOnUntrustedWifi)
        'Автоподключение к Wi-Fi · ${flag(a.autoConnectOnUntrustedWifi)} → ${flag(b.autoConnectOnUntrustedWifi)}',
      if (a.tunStack != b.tunStack) '${a.tunStack.title} → ${b.tunStack.title}',
    ];
  }

  Future<void> _confirmWorkingSettings(_VpnSettings previous) async {
    final manager = _connectionManager;
    final owner = manager._settingsOwner;
    final before = manager._savedSettings;
    final confirmed = _television != null
        ? await _tvConfirm(context,
            title: 'Вернуть прежние настройки?',
            message: 'Страна — ${_selectionLocation(previous)}. ${_routeModeRowSummary(previous.mode, hostPlatform: HostPlatform.android)} POKROV переподключится.',
            action: 'Вернуть и подключить', dismiss: 'Отмена')
        : await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Вернуть прежние настройки?'),
        content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final change in _compareSettings(before, previous))
            Padding(padding: const EdgeInsets.only(bottom: 8), child: _changeLine(change)),
          Text(_routeModeRowSummary(previous.mode, hostPlatform: widget.appContext.hostPlatform)),
          const SizedBox(height: 8),
          const Text('POKROV попробует подключиться с этими настройками.'),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Вернуть и подключить')),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        owner != manager._settingsOwner ||
        !manager._settingsFailed ||
        !before.sameAs(manager._savedSettings) ||
        manager.hasPendingSettings) return;
    if (manager._workingSettings?.sameAs(previous) == true) await manager.restoreWorkingSettings();
  }

  Widget? _settingsPanel({bool rules = false, BuildContext? sheet}) {
    final manager = _connectionManager;
    final failed = manager._settingsFailed;
    final working = manager._workingSettings;
    final draft = manager._pendingSettings;
    final applying = manager._applyingSettings;
    if (draft == null && !failed && !applying) return null;
    final running = _runtimeSnapshot?.phase == RuntimePhase.running;
    // The main power button releases retained protection. A retry must keep it in place.
    final retrySaved = failed && (rules || sheet != null || manager.presentation.primaryActionIsDisconnect);
    final busy = applying || _runtimeBusy || _nodePreferenceBusy || _warpPolicyBusy;
    final saved = manager._savedSettings;
    final from = (failed || applying) && working != null && draft == null ? working : saved;
    final to = draft ?? saved;
    final changes = _compareSettings(from, to);
    final needsApps = draft != null && draft.requiresApps && draft.apps.isEmpty &&
        widget.appContext.hostPlatform == HostPlatform.android;
    final app = _labelForSingleApp(to);
    final explainRoute = from.mode != to.mode || to.requiresApps && !listEquals(from.apps, to.apps);
    final effect = switch (to.mode) {
      RouteMode.selectedApps when app != null => '«$app» будет работать через VPN. Остальные приложения — напрямую.',
      RouteMode.excludedApps when app != null => '«$app» будет работать без VPN. Остальные приложения — через VPN.',
      _ => _routeModeRowSummary(to.mode, hostPlatform: widget.appContext.hostPlatform),
    };
    final restore = manager.canRestoreWorkingSettings;
    final heading = manager._restoringSettings
        ? 'Восстанавливаем соединение…'
        : applying
            ? 'Применяем настройки…'
            : failed && draft == null ? manager._settingsFailureTitle : 'Изменения не применены';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: ui.PokrovCard(
        key: const ValueKey('rules-change-summary'),
        borderColor: failed ? ui.PokrovColors.warnDot : ui.PokrovColors.accent,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Semantics(liveRegion: true, child: Text(heading, style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle))),
          for (final change in changes)
            Padding(padding: const EdgeInsets.only(top: 5), child: _changeLine(change)),
          if (needsApps || explainRoute && !rules && draft != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(needsApps ? 'Выбери хотя бы одно приложение или смени маршрут.' : effect,
                  style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
            ),
          if (failed && draft == null && !applying) ...[
            const SizedBox(height: 6),
            Text(manager._settingsFailureHint, style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
            if (manager.retainsProtection && manager.presentation.primaryActionIsDisconnect &&
                !manager.presentation.isVerified)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text('Пока VPN не подключён, POKROV ограничивает доступ в интернет. '
                    'Кнопка «Отключить» снимет это ограничение.',
                    style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
              ),
          ] else if (manager.presentation.isVerified && !applying && !needsApps) ...[
            const SizedBox(height: 6),
            Text('Связь может ненадолго прерваться.', style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
          ],
          const SizedBox(height: 10),
          if (needsApps && !applying)
            FilledButton(onPressed: busy ? null : _pickAndroidApps, child: const Text('Выбрать приложения'))
          else if (draft != null || running || retrySaved || applying)
            FilledButton(
              key: ValueKey(sheet != null
                  ? 'profile-local-dpi-apply'
                  : rules
                      ? 'rules-apply-changes'
                      : 'home-apply-changes'),
              onPressed: busy
                  ? null
                  : () async {
                      final ok = await manager.applyPendingSettings();
                      if (ok) PokrovHaptics.success();
                      if (ok && sheet != null && sheet.mounted && !manager.hasPendingSettings)
                        Navigator.of(sheet).pop();
                    },
              child: applying
                  ? SizedBox(width: 120, child: LinearProgressIndicator(semanticsLabel: heading))
                  : Text(failed && draft == null && !manager.presentation.isVerified
                      ? 'Подключить' : running ? 'Применить и переподключить' : 'Сохранить настройки',
                      textAlign: TextAlign.center),
            ),
          if (!applying && draft != null)
            TextButton(onPressed: manager.discardSettings, child: const Text('Отменить изменения'))
          else if (!applying && failed) ...[
            if (restore)
              TextButton(
                  onPressed: busy ? null : () => _confirmWorkingSettings(working!),
                  child: const Text('Вернуть прежние настройки'))
            else if (!rules)
              TextButton(
                  onPressed: busy
                      ? null
                      : () {
                          if (sheet != null) Navigator.of(sheet).pop();
                          _openRulesPage();
                        },
                  child: const Text('Открыть настройки')),
            if (!manager.presentation.isVerified)
              TextButton(
                  onPressed: busy ? null : _openProtectionCenter, child: const Text('Проверить соединение')),
            if (manager._handoffIssue case final issue?)
              ExpansionTile(
                key: const PageStorageKey('connection-change-support-code'),
                title: Text('Код для поддержки', style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 10),
                children: [Text(issue, textAlign: TextAlign.center)],
              ),
          ],
        ]),
      ),
    );
  }
}
