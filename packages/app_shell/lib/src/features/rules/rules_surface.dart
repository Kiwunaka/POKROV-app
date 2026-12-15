part of pokrov_app_shell;

extension _AndroidRoutePicker on _PokrovSeedShellState {
  // Keep the label from the picker in memory for the preview. Neither the
  // installed app list nor display names are part of saved VPN settings.
  Future<void> _pickAndroidApps() async {
    final manager = _connectionManager;
    final owner = manager._settingsOwner;
    final before = manager._editing;
    var candidates = _loadSelectedAppCandidates(HostPlatform.android);
    final result = await showModalBottomSheet<List<String>>(
      context: context, isScrollControlled: true, showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      builder: (_) => _SelectedAppsPickerSheet(
        hostPlatform: HostPlatform.android, routeMode: before.mode,
        candidatesFuture: candidates, selectedAppIds: before.apps,
        onCandidatesRefreshed: (next) => candidates = next,
      ),
    );
    if (!mounted || result == null || owner != manager._settingsOwner) return;
    if (result.length == 1) {
      final label = _selectedAppDisplayLabels(await candidates)[result.single];
      if (!mounted || owner != manager._settingsOwner) return;
      if (label != null) _namedApp = (owner: owner, id: result.single, label: label);
    }
    manager.stageApps(result, replace: true);
  }

  String? _labelForSingleApp(_VpnSettings target) {
    if (target.apps.length != 1) return null;
    final id = target.apps.single;
    final chosen = _namedApp;
    if (chosen != null && chosen.owner == _connectionManager._settingsOwner && chosen.id == id) return chosen.label;
    final name = _friendlySelectedAppName(id);
    return name == id ? null : name;
  }
}

enum _RuleTarget { dns, lan, routes, wifi, startup, stack }

class _RulesSection extends StatefulWidget {
  const _RulesSection({
    required this.appContext,
    required this.onBack,
    this.target,
    required this.selectedRouteMode,
    required this.draftMode,
    required this.pendingChanges,
    required this.selectedAppIds,
    required this.singleAppLabel,
    required this.onPickAndroidApps,
    required this.routingPreferences,
    required this.onRouteModeSelected,
    required this.onSelectedAppsAdded,
    required this.onSelectedAppRemoved,
    required this.onRuAppPresetApplied,
    this.loadVerifiedCatalogApps,
    this.loadCatalogPreview,
    this.loadSmartDnsProviders,
    this.smartDnsEligible = false,
    this.catalogPreviewIdentity,
    this.onEditCatalogServices,
    this.catalogServicesBusy = false,
    this.smartDnsActive = false,
    required this.onRoutingPreferencesChanged,
    required this.connectionActive,
    this.windowsLocalDpiReady = false,
    required this.onReadCurrentWifi,
    required this.onRequestWifiPermission,
    required this.onOpenVpnSettings,
    required this.onRoutingLessonCompleted,
  });

  final VoidCallback onBack;

  final _RuleTarget? target;
  final SeedAppContext appContext;
  final RouteMode selectedRouteMode;
  final RouteMode draftMode;
  final Widget? pendingChanges;
  final List<String> selectedAppIds;
  final String? singleAppLabel;
  final VoidCallback onPickAndroidApps;
  final PokrovRoutingPreferences routingPreferences;
  final ValueChanged<RouteMode> onRouteModeSelected;
  final bool Function(List<String>) onSelectedAppsAdded;
  final ValueChanged<String> onSelectedAppRemoved;
  final void Function(RouteMode mode, List<String> appIds, bool verifiedCatalog) onRuAppPresetApplied;
  final Future<Set<String>> Function(bool fresh)? loadVerifiedCatalogApps;
  final Future<_RoutingCatalogPreview?> Function()? loadCatalogPreview;
  final Future<VerifiedSmartAccessProviderPolicy> Function()? loadSmartDnsProviders;
  final bool smartDnsEligible;
  final Object? catalogPreviewIdentity;
  final VoidCallback? onEditCatalogServices;
  final bool catalogServicesBusy;
  final bool smartDnsActive;
  final ValueChanged<PokrovRoutingPreferences> onRoutingPreferencesChanged;
  final bool connectionActive;
  final bool windowsLocalDpiReady;
  final PokrovWifiProbe onReadCurrentWifi;
  final PokrovWifiPermissionRequester onRequestWifiPermission;
  final PokrovVpnSettingsLauncher onOpenVpnSettings;
  final VoidCallback onRoutingLessonCompleted;

  @override
  State<_RulesSection> createState() => _RulesSectionState();
}

class _RulesSectionState extends State<_RulesSection> {
  RouteMode get _draftMode => widget.draftMode;

  void _apps() {
    if (widget.appContext.hostPlatform == HostPlatform.android) {
      widget.onPickAndroidApps();
      return;
    }
    var selected = List<String>.of(widget.selectedAppIds);
    ui.showPokrovSheet<void>(context, (context) => StatefulBuilder(
      builder: (context, setSheetState) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: _SelectedAppsEditor(
          hostPlatform: widget.appContext.hostPlatform, routeMode: _draftMode,
          selectedAppIds: selected,
          onAdd: (ids) {
            if (widget.onSelectedAppsAdded(ids)) {
              setSheetState(() => selected = {...selected, ...ids}.toList());
            }
          },
          onRemove: (id) {
            widget.onSelectedAppRemoved(id);
            setSheetState(() => selected = selected.where((value) => value != id).toList());
          },
        ),
      ),
    ));
  }

  void _presets() => ui.showPokrovSheet<void>(context, (context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      if (widget.loadCatalogPreview != null) _RoutingCatalogPreviewCard(
        key: ValueKey(widget.catalogPreviewIdentity), load: widget.loadCatalogPreview!, routeMode: widget.selectedRouteMode),
      if (widget.appContext.hostPlatform == HostPlatform.android &&
          widget.appContext.runtimeProfile.supportedRouteModes.contains(RouteMode.selectedApps) &&
          widget.appContext.runtimeProfile.supportedRouteModes.contains(RouteMode.excludedApps))
        _RuAppsPresetCard(selectedRouteMode: widget.selectedRouteMode, selectedAppIds: widget.selectedAppIds,
          onApply: widget.onRuAppPresetApplied, loadVerifiedCatalogApps: widget.loadVerifiedCatalogApps),
    ]),
  ));

  @override
  Widget build(BuildContext context) {
    final choices = [
      ...widget.appContext.runtimeProfile.supportedRouteModes,
      if (widget.onEditCatalogServices != null ||
          _draftMode == RouteMode.selectiveServices || widget.selectedRouteMode == RouteMode.selectiveServices)
        RouteMode.selectiveServices,
    ];
    return ui.RulesScreen(
      key: PageStorageKey(widget.target?.name ?? 'route'),
      focusedSetting: widget.target != null,
      data: ui.RulesViewData(
        modes: [for (final mode in choices) ui.RouteModeOption(
          id: mode.name, title: switch(mode) {
            RouteMode.allExceptRu => 'Россия напрямую',
            RouteMode.fullTunnel => 'Всё через POKROV',
            RouteMode.selectedApps => 'Только выбранные через VPN',
            RouteMode.excludedApps => 'Выбранные без VPN',
            RouteMode.selectiveServices => 'Только выбранные сервисы',
          },
          description: _routeModeRowSummary(mode, hostPlatform: widget.appContext.hostPlatform,
            smartDnsActive: widget.smartDnsActive),
          recommended: mode == RouteMode.allExceptRu,
        )],
        selectedId: _draftMode.name,
        appliedId: widget.selectedRouteMode.name,
        appsSummary: widget.selectedAppIds.isEmpty ? 'не выбраны' :
            widget.singleAppLabel ?? widget.selectedAppIds.length.toString(),
        presetsSummary: 'Российские сервисы',
      ),
      onSelect: (id) => widget.onRouteModeSelected(choices.firstWhere((mode) => mode.name == id)),
      pendingChanges: widget.pendingChanges,
      onApps: choices.contains(RouteMode.selectedApps) || choices.contains(RouteMode.excludedApps) ? _apps : null,
      onPresets: widget.loadCatalogPreview != null || widget.loadVerifiedCatalogApps != null ? _presets : null,
      onServices: widget.catalogServicesBusy ? null : widget.onEditCatalogServices,
      onBack: widget.onBack,
      expertContent: _RulesAdvancedSection(
        target: widget.target,
        hostPlatform: widget.appContext.hostPlatform, loadSmartDnsProviders: widget.loadSmartDnsProviders,
        smartDnsEligible: widget.smartDnsEligible,
        preferences: widget.routingPreferences, fallbackMode: _draftMode,
        onChanged: widget.onRoutingPreferencesChanged,
        connectionActive: widget.connectionActive, windowsLocalDpiReady: widget.windowsLocalDpiReady,
        onReadCurrentWifi: widget.onReadCurrentWifi, onRequestWifiPermission: widget.onRequestWifiPermission,
        onOpenVpnSettings: widget.onOpenVpnSettings, onRoutingLessonCompleted: widget.onRoutingLessonCompleted,
      ),
    );
  }
}

class _RulesAdvancedSection extends StatefulWidget {
  const _RulesAdvancedSection({
    this.target,
    required this.hostPlatform,
    this.loadSmartDnsProviders,
    this.smartDnsEligible = false,
    required this.preferences,
    required this.fallbackMode,
    required this.onChanged,
    required this.connectionActive,
    this.windowsLocalDpiReady = false,
    required this.onReadCurrentWifi,
    required this.onRequestWifiPermission,
    required this.onOpenVpnSettings,
    required this.onRoutingLessonCompleted,
  });

  final _RuleTarget? target;
  final HostPlatform hostPlatform;
  final Future<VerifiedSmartAccessProviderPolicy> Function()? loadSmartDnsProviders;
  final bool smartDnsEligible;
  final PokrovRoutingPreferences preferences;
  final RouteMode fallbackMode;
  final ValueChanged<PokrovRoutingPreferences> onChanged;
  final bool connectionActive;
  final bool windowsLocalDpiReady;
  final PokrovWifiProbe onReadCurrentWifi;
  final PokrovWifiPermissionRequester onRequestWifiPermission;
  final PokrovVpnSettingsLauncher onOpenVpnSettings;
  final VoidCallback onRoutingLessonCompleted;

  @override
  State<_RulesAdvancedSection> createState() => _RulesAdvancedSectionState();
}

class _RulesAdvancedSectionState extends State<_RulesAdvancedSection> {
  bool _expanded = false;
  PokrovRoutingPreferences get _draftPreferences => widget.preferences;

  void _stage(PokrovRoutingPreferences next) => widget.onChanged(next.copyWith(
    selectedCatalogServiceIds: widget.preferences.selectedCatalogServiceIds,
  ));

  @override
  Widget build(BuildContext context) {
    final target = widget.target;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if ((target == null || target == _RuleTarget.startup) &&
            (widget.hostPlatform == HostPlatform.android || widget.hostPlatform == HostPlatform.windows))
          _SectionCard(
            title: 'Защита при обрыве',
            lines: [
              if (_draftPreferences.killSwitch)
                'Если не получится ограничить только выбранные приложения, интернет временно отключится для всех. Звонки могут прерваться.',
              if (widget.hostPlatform == HostPlatform.android)
                'Системная блокировка Android действует независимо от этой настройки.',
            ],
            child: _RoutingToggleRow(
              key: const ValueKey('rules-kill-switch'),
              title: 'Kill Switch',
              subtitle: _draftPreferences.killSwitch
                  ? 'При обрыве VPN приостановим доступ в интернет до восстановления связи или отключения VPN.'
                  : 'При обрыве VPN приложения смогут выйти в интернет напрямую.',
              value: _draftPreferences.killSwitch,
              onChanged: (value) => _stage(_draftPreferences.copyWith(killSwitch: value)),
            ),
          ),
        if (target == null) ...[
          if (widget.hostPlatform == HostPlatform.android || widget.hostPlatform == HostPlatform.windows)
            _LocalDpiCard(preferences: _draftPreferences, onChanged: _stage,
              hostPlatform: widget.hostPlatform, routeMode: widget.fallbackMode,
              windowsLocalDpiReady: widget.windowsLocalDpiReady),
          ui.PokrovCard(child: ui.PokrovRow(
            key: const ValueKey('rules-advanced-toggle'),
            title: 'Для опытных', value: _expanded ? 'Скрыть' : 'DNS, сеть',
            onTap: () => setState(() => _expanded = !_expanded), divider: false,
          )),
        ],
        AnimatedSwitcher(
          duration: _MotionScope.of(context).duration(_MotionTokens.short),
          transitionBuilder: _fadeSlideTransition,
          child: !_expanded && target == null
              ? const SizedBox.shrink(key: ValueKey('rules-advanced-closed'))
              : Column(
                  key: const ValueKey('rules-advanced-open'),
                  children: [
                    if (widget.hostPlatform == HostPlatform.windows && (target == null || target == _RuleTarget.stack))
                      _WindowsConnectionCard(
                        preferences: _draftPreferences,
                        onChanged: _stage,
                      ),
                    if (target == null || target == _RuleTarget.dns || target == _RuleTarget.lan)
                      _DnsAndLanCard(
                        target: target,
                        hostPlatform: widget.hostPlatform,
                        fallbackMode: widget.fallbackMode,
                        loadSmartDnsProviders: widget.loadSmartDnsProviders,
                        smartDnsEligible: widget.smartDnsEligible,
                        preferences: _draftPreferences,
                        onChanged: _stage,
                        onLanSubnetsChanged: (subnets) => _stage(_draftPreferences.copyWith(
                          lanSubnets: subnets,
                          allowLan: _draftPreferences.allowLan && subnets.isNotEmpty,
                        )),
                      ),
                    if (target == null || target == _RuleTarget.routes) ...[
                      _PurposeRoutingCard(
                        preferences: _draftPreferences,
                        fallbackMode: widget.fallbackMode,
                        onChanged: _stage,
                      ),
                      _CustomRoutingCard(
                        preferences: _draftPreferences,
                        fallbackMode: widget.fallbackMode,
                        hostPlatform: widget.hostPlatform,
                        onChanged: _stage,
                        onRoutingLessonCompleted: widget.onRoutingLessonCompleted,
                      ),
                    ],
                    if (target == null || target == _RuleTarget.wifi) _TrustedWifiCard(
                      hostPlatform: widget.hostPlatform,
                      preferences: _draftPreferences,
                      onChanged: _stage,
                      onReadCurrentWifi: widget.onReadCurrentWifi,
                      onRequestWifiPermission: widget.onRequestWifiPermission,
                    ),
                    if (target == null || target == _RuleTarget.startup) _AlwaysOnGuideCard(
                      hostPlatform: widget.hostPlatform,
                      onOpenVpnSettings: widget.onOpenVpnSettings,
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
bool _sameRoutingPreferences(
  PokrovRoutingPreferences left,
  PokrovRoutingPreferences right,
) =>
    setEquals(left.purposeRoutes, right.purposeRoutes) &&
    listEquals(
      left.overrides.map((item) => item.id).toList(growable: false),
      right.overrides.map((item) => item.id).toList(growable: false),
    ) &&
    left.dnsPreset == right.dnsPreset &&
    left.dnsTransport == right.dnsTransport &&
    left.customDnsUrl == right.customDnsUrl &&
    left.smartDnsProviderId == right.smartDnsProviderId &&
    left.connectionHelper == right.connectionHelper &&
    left.killSwitch == right.killSwitch &&
    left.localDpiEnabled == right.localDpiEnabled &&
    left.allowLan == right.allowLan &&
    listEquals(left.lanSubnets, right.lanSubnets) &&
    setEquals(left.selectedCatalogServiceIds, right.selectedCatalogServiceIds) &&
    listEquals(left.trustedWifiNames, right.trustedWifiNames) &&
    left.pauseOnTrustedWifi == right.pauseOnTrustedWifi &&
    left.autoConnectOnUntrustedWifi == right.autoConnectOnUntrustedWifi &&
    left.windowsConnectionMode == right.windowsConnectionMode &&
    left.tunStack == right.tunStack;


class _RuAppsPresetCard extends StatefulWidget {
  const _RuAppsPresetCard({
    required this.selectedRouteMode,
    required this.selectedAppIds,
    required this.onApply,
    this.loadVerifiedCatalogApps,
  });

  final RouteMode selectedRouteMode;
  final List<String> selectedAppIds;
  final void Function(RouteMode mode, List<String> appIds, bool verifiedCatalog) onApply;
  final Future<Set<String>> Function(bool fresh)? loadVerifiedCatalogApps;

  @override
  State<_RuAppsPresetCard> createState() => _RuAppsPresetCardState();
}

class _RuAppPresetCandidates {
  const _RuAppPresetCandidates(this.apps, this.verifiedCatalog);
  final List<_SelectedAppCandidate> apps;
  final bool verifiedCatalog;
}

class _RuAppsPresetCardState extends State<_RuAppsPresetCard> with WidgetsBindingObserver {
  late Future<_RuAppPresetCandidates> _installedFuture;

  Future<_RuAppPresetCandidates> _loadCandidates({bool fresh = false}) async {
    final installed = await _loadAndroidInstalledAppCandidates();
    final verified = await widget.loadVerifiedCatalogApps?.call(fresh);
    final ids = verified ?? pokrovInstalledRuAppIds(
      installed.map((candidate) => candidate.identifier)).toSet();
    return _RuAppPresetCandidates(installed.where((candidate) => ids.contains(candidate.identifier)).toList(),
      verified != null);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _installedFuture = _loadCandidates();
  }

  @override
  void didUpdateWidget(covariant _RuAppsPresetCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.loadVerifiedCatalogApps == null) != (widget.loadVerifiedCatalogApps == null)) {
      _installedFuture = _loadCandidates();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  void _refresh() {
    setState(() {
      _installedFuture = _loadCandidates(fresh: true);
    });
  }

  Future<void> _previewAndApply(
    RouteMode mode,
    List<_SelectedAppCandidate> candidates,
    bool verifiedCatalog,
  ) async {
    final appIds = candidates.map((candidate) => candidate.identifier).toList()..sort();
    if (appIds.isEmpty) {
      showPokrovSnack(
        context,
        'RU-приложения не найдены. Обнови список или настрой вручную.',
        tone: PokrovSnackTone.danger,
      );
      return;
    }
    final direct = mode == RouteMode.excludedApps;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final p = PokrovPalette.of(sheetContext);
        return SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              0,
              20,
              20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  direct
                      ? 'RU-приложения напрямую'
                      : 'Только RU-приложения через VPN',
                  style: Theme.of(sheetContext).textTheme.titleLarge?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w800,
                      ),
                ),
                const SizedBox(height: 6),
                Text(
                  direct
                      ? '${appIds.length} найдено · остальные приложения останутся через VPN.'
                      : '${appIds.length} найдено · остальные приложения пойдут напрямую.',
                  style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                        color: p.muted,
                      ),
                ),
                const SizedBox(height: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: ListView.separated(
                    key: const ValueKey('rules-ru-preset-preview-list'),
                    shrinkWrap: true,
                    itemCount: appIds.length,
                    separatorBuilder: (_, __) => Divider(color: p.line),
                    itemBuilder: (context, index) {
                      final id = appIds[index];
                      final candidate = candidates.firstWhere((value) => value.identifier == id);
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: _SelectedAppIcon(candidate: candidate, size: 34),
                        title: Text(candidate.label),
                        subtitle: Text(
                          candidate.subtitle,
                        ),
                        trailing: Icon(
                          direct
                              ? Icons.public_off_outlined
                              : Icons.shield_outlined,
                          color: p.accent,
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.of(sheetContext).pop(false),
                        child: const Text('Отмена'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('rules-ru-preset-confirm'),
                        onPressed: () => Navigator.of(sheetContext).pop(true),
                        child: const Text('Выбрать набор'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
    if (confirmed == true && mounted) {
      try {
        final refreshed = await _loadCandidates(fresh: true);
        if (!mounted) return;
        if (refreshed.verifiedCatalog != verifiedCatalog ||
            !setEquals(refreshed.apps.map((app) => app.identifier).toSet(), appIds.toSet())) {
          showPokrovSnack(context, 'Список приложений изменился. Обнови и подтверди его снова.',
            tone: PokrovSnackTone.danger);
          _refresh();
          return;
        }
      } on Object {
        if (mounted) showPokrovSnack(context, 'Не удалось проверить приложения. Попробуй ещё раз.',
          tone: PokrovSnackTone.danger);
        return;
      }
      widget.onApply(mode, appIds, verifiedCatalog);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _SectionCard(
      key: const ValueKey('rules-ru-app-presets'),
      title: 'RU-приложения',
      lines: const [
        'POKROV найдёт известные приложения на устройстве. Список остаётся локально.'
      ],
      child: FutureBuilder<_RuAppPresetCandidates>(
        future: _installedFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const _MotionSkeletonList(rows: 2);
          }
          if (snapshot.hasError) {
            return _SettingsRow(icon: Icons.refresh_rounded,
              title: 'Не удалось проверить приложения', value: 'Проверить снова', onTap: _refresh);
          }
          final candidates = snapshot.data?.apps ?? const <_SelectedAppCandidate>[];
          if (candidates.isEmpty) {
            return _SettingsRow(
              key: const ValueKey('rules-ru-app-presets-empty'),
              icon: Icons.refresh_rounded,
              title: snapshot.data?.verifiedCatalog == true
                  ? 'Нет подтверждённых приложений' : 'Не нашли RU-приложения',
              value: 'Обновить',
              onTap: _refresh,
            );
          }
          final directSelected =
              widget.selectedRouteMode == RouteMode.excludedApps &&
                  widget.selectedAppIds.toSet().containsAll(
                        candidates.map((candidate) => candidate.identifier),
                      );
          final vpnSelected =
              widget.selectedRouteMode == RouteMode.selectedApps &&
                  widget.selectedAppIds.toSet().containsAll(
                        candidates.map((candidate) => candidate.identifier),
                      );
          return Column(
            children: [
              if (snapshot.data?.verifiedCatalog == true)
                const Padding(padding: EdgeInsets.only(bottom: 8),
                  child: Text('Приложения проверены. Маршрут изменится, когда ты применишь настройки.')),
              _SettingsRow(
                key: const ValueKey('rules-ru-apps-direct-preset'),
                icon: Icons.public_off_outlined,
                title: 'RU напрямую',
                value: directSelected ? 'Включено' : '${candidates.length}',
                onTap: () => unawaited(
                  _previewAndApply(RouteMode.excludedApps, candidates,
                    snapshot.data?.verifiedCatalog == true),
                ),
              ),
              _SettingsRow(
                key: const ValueKey('rules-ru-apps-vpn-preset'),
                icon: Icons.shield_outlined,
                title: 'Только RU через VPN',
                value: vpnSelected ? 'Включено' : '${candidates.length}',
                onTap: () => unawaited(
                  _previewAndApply(RouteMode.selectedApps, candidates,
                    snapshot.data?.verifiedCatalog == true),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SelectedAppsEditor extends StatefulWidget {
  const _SelectedAppsEditor({
    required this.hostPlatform,
    required this.routeMode,
    required this.selectedAppIds,
    required this.onAdd,
    required this.onRemove,
  });

  final HostPlatform hostPlatform;
  final RouteMode routeMode;
  final List<String> selectedAppIds;
  final ValueChanged<List<String>> onAdd;
  final ValueChanged<String> onRemove;

  @override
  State<_SelectedAppsEditor> createState() => _SelectedAppsEditorState();
}

class _SelectedAppsEditorState extends State<_SelectedAppsEditor> {
  late final TextEditingController _controller;
  Future<List<_SelectedAppCandidate>>? _candidateFuture;
  bool _manualEntryVisible = false;
  String? _manualError;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    if (widget.hostPlatform == HostPlatform.android &&
        widget.selectedAppIds.isNotEmpty) {
      _candidateFuture = _loadSelectedAppCandidates(widget.hostPlatform);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final normalized = normalizePokrovSelectedAppIdentifier(
      _controller.text,
      hostPlatform: widget.hostPlatform,
    );
    if (normalized == null) {
      // Inline validation instead of a silent no-op.
      setState(() {
        _manualError = _controller.text.trim().isEmpty
            ? 'Введи название приложения.'
            : 'Не получилось добавить: используй латинские буквы, цифры, точки или дефисы.';
      });
      return;
    }
    widget.onAdd([normalized]);
    _controller.clear();
    setState(() {
      _manualError = null;
    });
  }

  Future<void> _openPicker() async {
    final candidateFuture = widget.hostPlatform == HostPlatform.android
        ? _candidateFuture ?? _loadSelectedAppCandidates(widget.hostPlatform)
        : _loadSelectedAppCandidates(widget.hostPlatform);
    setState(() {
      _candidateFuture = candidateFuture;
    });
    final appIds = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) => _SelectedAppsPickerSheet(
        hostPlatform: widget.hostPlatform,
        routeMode: widget.routeMode,
        candidatesFuture: candidateFuture,
        selectedAppIds: widget.selectedAppIds,
        onCandidatesRefreshed: (future) {
          setState(() {
            _candidateFuture = future;
          });
        },
      ),
    );
    if (!mounted || appIds == null) return;
    Feedback.forTap(context);
    widget.onAdd(appIds);
  }

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            key: const ValueKey('rules-selected-app-pick'),
            onPressed: _openPicker,
            icon: const Icon(Icons.add_rounded),
            label: Text(
              widget.hostPlatform == HostPlatform.windows
                  ? 'Выбрать приложение'
                  : 'Добавить приложение',
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextButton.icon(
          key: const ValueKey('rules-selected-app-manual-toggle'),
          onPressed: () {
            setState(() {
              _manualEntryVisible = !_manualEntryVisible;
            });
          },
          icon: Icon(
            _manualEntryVisible
                ? Icons.expand_less_rounded
                : Icons.edit_outlined,
          ),
          label: Text(
            _manualEntryVisible ? 'Скрыть' : 'Не нашли приложение?',
          ),
        ),
        AnimatedSwitcher(
          duration: _MotionScope.of(context).duration(_MotionTokens.short),
          transitionBuilder: _fadeSlideTransition,
          child: _manualEntryVisible
              ? Padding(
                  key: const ValueKey('rules-selected-app-manual-fields'),
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('rules-selected-app-input'),
                          controller: _controller,
                          // Revealing the manual field means the user is
                          // about to type: focus it right away.
                          autofocus: true,
                          decoration: InputDecoration(
                            labelText: 'Название для поддержки',
                            hintText:
                                'Если поддержка попросила добавить вручную',
                            helperText:
                                'Обычный способ - выбрать приложение из списка.',
                            errorText: _manualError,
                            errorMaxLines: 3,
                          ),
                          onChanged: (_) {
                            if (_manualError != null) {
                              setState(() {
                                _manualError = null;
                              });
                            }
                          },
                          onSubmitted: (_) => _submit(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        key: const ValueKey('rules-selected-app-add'),
                        tooltip: 'Добавить приложение',
                        onPressed: _submit,
                        icon: const Icon(Icons.add_rounded),
                      ),
                    ],
                  ),
                )
              : const SizedBox.shrink(
                  key: ValueKey('rules-selected-app-manual-hint'),
                ),
        ),
        const SizedBox(height: 10),
        if (widget.selectedAppIds.isEmpty)
          Container(
            key: const ValueKey('rules-selected-app-empty-state'),
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.surfaceMuted.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: p.line),
            ),
            child: Text(
              'Добавь приложения из списка. Ручной ввод нужен только для восстановления или поддержки.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: p.muted,
                    height: 1.35,
                  ),
            ),
          )
        else ...[
          Text(
            'Выбрано (${widget.selectedAppIds.length})',
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: p.muted,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 8),
          FutureBuilder<List<_SelectedAppCandidate>>(
            future: _candidateFuture,
            builder: (context, snapshot) {
              final candidatesById = <String, _SelectedAppCandidate>{
                for (final candidate
                    in snapshot.data ?? const <_SelectedAppCandidate>[])
                  candidate.identifier: candidate,
              };
              return Container(
                key: const ValueKey('rules-selected-app-list'),
                decoration: BoxDecoration(
                  color: p.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: p.line),
                ),
                // Row inserts and removals settle smoothly instead of jumping.
                child: AnimatedSize(
                  duration:
                      _MotionScope.of(context).duration(_MotionTokens.short),
                  curve: _MotionTokens.ease,
                  alignment: Alignment.topCenter,
                  child: Column(
                    children: widget.selectedAppIds
                        .map(
                          (appId) => _SelectedAppIdRow(
                            key: ValueKey('rules-selected-app-$appId'),
                            appId: appId,
                            candidate: candidatesById[appId],
                            onRemove: () {
                              PokrovHaptics.tap();
                              widget.onRemove(appId);
                            },
                          ),
                        )
                        .toList(growable: false),
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

class _SelectedAppIdRow extends StatelessWidget {
  const _SelectedAppIdRow({
    super.key,
    required this.appId,
    required this.candidate,
    required this.onRemove,
  });

  final String appId;
  final _SelectedAppCandidate? candidate;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        children: [
          _SelectedAppIcon(candidate: candidate, size: 34),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              candidate?.label ?? _friendlySelectedAppName(appId),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: p.ink,
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
          IconButton(
            tooltip: 'Убрать',
            onPressed: onRemove,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }
}

enum _SelectedAppCandidateSource {
  installed,
  installedExecutable,
  runningProcess,
  suggested,
}

class _SelectedAppCandidate {
  const _SelectedAppCandidate({
    required this.label,
    required this.identifier,
    required this.subtitle,
    required this.source,
    required this.icon,
    this.loadIcon,
    this.ruCatalogEntry,
  });

  final String label;
  final String identifier;
  final String subtitle;
  final _SelectedAppCandidateSource source;
  final IconData icon;
  final Future<Uint8List?> Function()? loadIcon;
  final PokrovRuAppCatalogEntry? ruCatalogEntry;

  String get searchText =>
      '$label $identifier $subtitle ${ruCatalogEntry?.label ?? ''}'.toLowerCase();
}

class _SelectedAppIcon extends StatelessWidget {
  const _SelectedAppIcon({required this.candidate, required this.size});

  final _SelectedAppCandidate? candidate;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final fallback = Icon(
      candidate?.icon ?? Icons.apps_rounded,
      color: p.accent,
      size: size / 2,
    );
    final loadIcon = candidate?.loadIcon;
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p.accent.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
      ),
      child: loadIcon == null
          ? fallback
          : FutureBuilder<Uint8List?>(
              future: loadIcon(),
              builder: (context, snapshot) {
                final bytes = snapshot.data;
                if (bytes == null) return fallback;
                return Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => fallback,
                );
              },
            ),
    );
  }
}

class _SelectedAppsPickerSheet extends StatefulWidget {
  const _SelectedAppsPickerSheet({
    required this.hostPlatform,
    required this.routeMode,
    required this.candidatesFuture,
    required this.selectedAppIds,
    this.onCandidatesRefreshed,
  });

  final HostPlatform hostPlatform;
  final RouteMode routeMode;
  final Future<List<_SelectedAppCandidate>> candidatesFuture;
  final List<String> selectedAppIds;
  final ValueChanged<Future<List<_SelectedAppCandidate>>>? onCandidatesRefreshed;

  @override
  State<_SelectedAppsPickerSheet> createState() =>
      _SelectedAppsPickerSheetState();
}

class _SelectedAppsPickerSheetState extends State<_SelectedAppsPickerSheet> {
  final TextEditingController _searchController = TextEditingController();
  late Future<List<_SelectedAppCandidate>> _candidatesFuture;
  final _pendingAppIds = <String>{};
  String _query = '';
  bool _ruOnly = false;

  @override
  void initState() {
    super.initState();
    _candidatesFuture = widget.candidatesFuture;
    if (widget.hostPlatform == HostPlatform.android) _pendingAppIds.addAll(widget.selectedAppIds);
  }

  void _refreshCandidates() {
    final future = _loadSelectedAppCandidates(widget.hostPlatform);
    setState(() {
      _candidatesFuture = future;
    });
    widget.onCandidatesRefreshed?.call(future);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final motion = _MotionScope.of(context);
    final p = PokrovPalette.of(context);
    final title = 'Выбор приложений';
    final multiSelect = widget.hostPlatform == HostPlatform.android;
    final mediaQuery = MediaQuery.of(context);
    final bottomInset = mediaQuery.viewInsets.bottom;
    final availableHeight = math.max(0.0, mediaQuery.size.height - bottomInset);
    final sheetHeight = math.max(0.0, math.min(mediaQuery.size.height * 0.88, availableHeight - 40));
    final searchField = TextField(
      key: const ValueKey('rules-selected-app-search'),
      controller: _searchController,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        prefixIcon: const Icon(Icons.search_rounded),
        labelText: 'Поиск по названию',
        filled: true,
        fillColor: p.surfaceMuted.withValues(alpha: 0.70),
        suffixIcon: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _searchController,
          builder: (context, value, _) => value.text.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  key: const ValueKey(
                    'rules-selected-app-search-clear',
                  ),
                  tooltip: 'Очистить',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => setState(() {
                    _searchController.clear();
                    _query = '';
                  }),
                ),
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: p.line),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: p.line),
        ),
      ),
      onChanged: (value) => setState(() {
        _query = value.trim().toLowerCase();
      }),
    );
    return AnimatedPadding(
      key: const ValueKey('rules-selected-app-picker-inset'),
      duration: motion.duration(_MotionTokens.short),
      curve: _MotionTokens.ease,
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SizedBox(
        key: const ValueKey('rules-selected-app-picker-sheet'),
        height: sheetHeight,
        child: SafeArea(
          top: false,
          bottom: bottomInset == 0,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxHeight < 400 || mediaQuery.textScaler.scale(16) > 24;
              return Padding(
                padding: compact
                    ? const EdgeInsets.fromLTRB(12, 0, 12, 8)
                    : const EdgeInsets.fromLTRB(20, 2, 20, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!compact)
                      Row(
                        children: [
                          Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              color: p.accent.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(15),
                            ),
                            child: Icon(
                              widget.hostPlatform == HostPlatform.windows
                                  ? Icons.desktop_windows_outlined
                                  : Icons.apps_rounded,
                              color: p.accent,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleLarge
                                      ?.copyWith(
                                        color: p.ink,
                                        fontWeight: FontWeight.w700,
                                      ),
                                ),
                                Text(
                                  widget.routeMode == RouteMode.excludedApps
                                      ? 'Выбранные без VPN. Остальные идут через VPN.'
                                      : 'Выбранные идут через VPN. Остальные работают напрямую.',
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodySmall
                                      ?.copyWith(
                                        color: p.muted,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            key: const ValueKey(
                              'rules-selected-app-refresh',
                            ),
                            tooltip: 'Обновить список',
                            onPressed: _refreshCandidates,
                            icon: const Icon(Icons.refresh_rounded),
                          ),
                          IconButton(
                            tooltip: 'Закрыть',
                            onPressed: () => Navigator.of(context).pop(),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    SizedBox(height: compact ? 0 : 16),
                    if (compact)
                      Row(
                        children: [
                          Expanded(child: searchField),
                          const SizedBox(width: 8),
                          IconButton(
                            key: const ValueKey(
                              'rules-selected-app-refresh-compact',
                            ),
                            tooltip: 'Обновить список',
                            onPressed: _refreshCandidates,
                            icon: const Icon(Icons.refresh_rounded),
                          ),
                          IconButton(
                            tooltip: 'Закрыть',
                            onPressed: () => Navigator.of(context).pop(),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      )
                    else
                      searchField,
                    SizedBox(height: compact ? 8 : 14),
                    if (!compact &&
                        widget.hostPlatform == HostPlatform.android) ...[
                      FilterChip(
                        key: const ValueKey('rules-selected-app-filter-ru'),
                        selected: _ruOnly,
                        avatar: const Icon(Icons.flag_outlined, size: 17),
                        label: const Text('Российские'),
                        onSelected: (selected) => setState(() {
                          _ruOnly = selected;
                        }),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Expanded(
                      child: FutureBuilder<List<_SelectedAppCandidate>>(
                        future: _candidatesFuture,
                        builder: (context, snapshot) {
                          final fallbackCandidates =
                              _suggestedSelectedAppCandidates(
                            widget.hostPlatform,
                          );
                          final loading =
                              snapshot.connectionState != ConnectionState.done;
                          if (loading &&
                              (widget.hostPlatform == HostPlatform.windows ||
                                  fallbackCandidates.isEmpty)) {
                            return const _MotionSkeletonList(
                              rows: 5,
                            );
                          }
                          final loaded = !loading && snapshot.data != null
                              ? snapshot.data!
                              : fallbackCandidates;
                          final byId = {for (final item in loaded) item.identifier: item};
                          final rawCandidates = !multiSelect ? loaded : [
                            for (final id in widget.selectedAppIds)
                              byId[id] ?? _SelectedAppCandidate(
                                label: _friendlySelectedAppName(id), identifier: id,
                                subtitle: 'Добавлено вручную', icon: Icons.apps_rounded,
                                source: _SelectedAppCandidateSource.suggested),
                            for (final item in loaded) if (!widget.selectedAppIds.contains(item.identifier)) item,
                          ];
                          final displayLabels =
                              _selectedAppDisplayLabels(rawCandidates);
                          final candidates = rawCandidates
                              .where(
                                (candidate) =>
                                    (!_ruOnly ||
                                        candidate.ruCatalogEntry != null) &&
                                    (_query.isEmpty ||
                                        candidate.searchText.contains(_query)),
                              )
                              .toList(growable: false);
                          if (candidates.isEmpty) {
                            final manualId = multiSelect ? normalizePokrovSelectedAppIdentifier(
                              _query, hostPlatform: widget.hostPlatform) : null;
                            if (manualId != null && !byId.containsKey(manualId)) {
                              return Center(child: TextButton.icon(
                                onPressed: () => setState(() {
                                  if (!_pendingAppIds.add(manualId)) _pendingAppIds.remove(manualId);
                                }),
                                icon: Icon(_pendingAppIds.contains(manualId) ? Icons.check_rounded : Icons.add),
                                label: Text(_pendingAppIds.contains(manualId)
                                    ? 'Убрать $manualId' : 'Добавить вручную · $manualId'),
                              ));
                            }
                            return Center(
                              child: Text(
                                multiSelect ? 'Проверь название или введи код приложения для ручного добавления.'
                                    : 'Ничего не найдено. Проверь название или добавь приложение вручную.',
                                textAlign: TextAlign.center,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodyMedium
                                    ?.copyWith(
                                      color: p.muted,
                                    ),
                              ),
                            );
                          }
                          return ListView.separated(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            itemCount: candidates.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 8),
                            itemBuilder: (context, index) {
                              final candidate = candidates[index];
                              final saved = !multiSelect && widget.selectedAppIds
                                  .contains(candidate.identifier);
                              final pending =
                                  _pendingAppIds.contains(candidate.identifier);
                              return AnimatedOpacity(
                                duration: motion.duration(_MotionTokens.short),
                                opacity: saved ? 0.62 : 1,
                                child: _SelectedAppCandidateRow(
                                  key: ValueKey(
                                    'rules-selected-app-option-${candidate.identifier}',
                                  ),
                                  candidate: candidate,
                                  displayLabel:
                                      displayLabels[candidate.identifier] ??
                                          candidate.label,
                                  compact: compact,
                                  selected: saved || pending,
                                  onTap: saved
                                      ? null
                                      : () {
                                          final id = candidate.identifier;
                                          if (!multiSelect) {
                                            Navigator.of(context).pop([id]);
                                            return;
                                          }
                                          setState(() {
                                            if (pending) {
                                              _pendingAppIds.remove(id);
                                            } else {
                                              _pendingAppIds.add(id);
                                            }
                                          });
                                        },
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                    if (multiSelect) ...[
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const ValueKey('rules-selected-app-confirm'),
                          onPressed: setEquals(_pendingAppIds, widget.selectedAppIds.toSet())
                              ? null
                              : () => Navigator.of(context)
                                  .pop(_pendingAppIds.toList()),
                          child: Text(_pendingAppIds.isEmpty
                              ? widget.selectedAppIds.isEmpty ? 'Выбери приложения' : 'Убрать все приложения'
                              : 'Выбрать (${_pendingAppIds.length})', textAlign: TextAlign.center),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SelectedAppCandidateRow extends StatelessWidget {
  const _SelectedAppCandidateRow({
    super.key,
    required this.candidate,
    required this.displayLabel,
    required this.compact,
    required this.selected,
    required this.onTap,
  });

  final _SelectedAppCandidate candidate;
  final String displayLabel;
  final bool compact;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final content = Container(
      padding: compact
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 4)
          : const EdgeInsets.fromLTRB(12, 11, 12, 11),
      decoration: BoxDecoration(
        color: selected ? p.accent.withValues(alpha: 0.08) : p.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: selected ? p.accent.withValues(alpha: 0.18) : p.line,
        ),
      ),
      child: Row(
        children: [
          _SelectedAppIcon(candidate: candidate, size: compact ? 36 : 42),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displayLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                if (!compact) ...[
                  const SizedBox(height: 3),
                  Text(
                    _visibleSelectedAppSubtitle(candidate),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: p.muted,
                          height: 1.2,
                        ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          Icon(
            selected
                ? Icons.check_circle_rounded
                : Icons.add_circle_outline_rounded,
            color: selected ? p.success : p.accent,
          ),
        ],
      ),
    );
    final row = onTap == null
        ? content
        : PokrovSettingsRowPressSurface(onTap: onTap!, child: content);
    return Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      selected: selected,
      label: displayLabel,
      value: selected ? 'Уже выбрано' : 'Не выбрано',
      onTap: onTap,
      hint: onTap == null
          ? null
          : selected
              ? 'Снять выбор'
              : 'Выбрать приложение',
      child: ExcludeSemantics(child: row),
    );
  }
}

String _visibleSelectedAppSubtitle(_SelectedAppCandidate candidate) {
  final subtitle = candidate.subtitle.trim();
  final ruEntry = candidate.ruCatalogEntry;
  if (ruEntry != null) {
    return 'Российское · ${pokrovRuAppCategoryLabel(ruEntry.category)}';
  }
  if (candidate.source == _SelectedAppCandidateSource.suggested &&
      subtitle.isNotEmpty &&
      !_looksLikeSelectedAppIdentifier(subtitle)) {
    return subtitle;
  }
  return switch (candidate.source) {
    _SelectedAppCandidateSource.installed => 'Установлено на устройстве',
    _SelectedAppCandidateSource.installedExecutable =>
      'Можно выбрать для POKROV',
    _SelectedAppCandidateSource.runningProcess => 'Открыто сейчас',
    _SelectedAppCandidateSource.suggested => 'Рекомендуем',
  };
}

String _friendlySelectedAppName(String identifier) {
  final value = identifier.trim();
  final lower = value.toLowerCase();
  const known = <String, String>{
    'org.telegram.messenger': 'Telegram',
    'telegram.exe': 'Telegram',
    'com.android.chrome': 'Chrome',
    'chrome.exe': 'Chrome',
    'com.yandex.browser': 'Яндекс Браузер',
    'com.google.android.youtube': 'YouTube',
    'youtube.exe': 'YouTube',
    'com.discord': 'Discord',
    'discord.exe': 'Discord',
    'steam.exe': 'Steam',
    'msedge.exe': 'Edge',
  };
  final knownName = known[lower] ?? pokrovRuAppCatalogEntry(lower)?.label;
  if (knownName != null) {
    return knownName;
  }
  if (!lower.endsWith('.exe')) return value;
  final base = value.substring(0, value.length - 4);
  final words = base
      .replaceAll(RegExp(r'[_:-]+'), ' ')
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .map((word) => word[0].toUpperCase() + word.substring(1))
      .join(' ');
  return words.isEmpty ? 'Приложение' : words;
}

bool _looksLikeSelectedAppIdentifier(String value) {
  final lower = value.trim().toLowerCase();
  return lower.endsWith('.exe') ||
      RegExp(r'^[a-z0-9_]+(?:\.[a-z0-9_]+){2,}$').hasMatch(lower);
}

const _selectedAppsRuntimeChannel =
    MethodChannel('space.pokrov/runtime_engine');

Future<List<_SelectedAppCandidate>> _loadSelectedAppCandidates(
  HostPlatform hostPlatform,
) async {
  final nativeCandidates = switch (hostPlatform) {
    HostPlatform.android => await _loadAndroidInstalledAppCandidates(),
    HostPlatform.windows => <_SelectedAppCandidate>[
        ...await _loadWindowsProcessCandidates(),
        ...await _loadWindowsExecutableCandidates(),
      ],
    HostPlatform.ios || HostPlatform.linux || HostPlatform.macos =>
      const <_SelectedAppCandidate>[],
  };
  return _mergeSelectedAppCandidates(
    <_SelectedAppCandidate>[
      ...nativeCandidates,
      ..._suggestedSelectedAppCandidates(hostPlatform),
    ],
  );
}

Future<List<_SelectedAppCandidate>> _loadAndroidInstalledAppCandidates() async {
  try {
    final response = await _selectedAppsRuntimeChannel
        .invokeListMethod<Object?>('runtimeEngine.listInstalledApps');
    return _candidatesFromHostMaps(
      response,
      hostPlatform: HostPlatform.android,
      source: _SelectedAppCandidateSource.installed,
      icon: Icons.android_rounded,
    );
  } on MissingPluginException {
    return const <_SelectedAppCandidate>[];
  } on PlatformException {
    return const <_SelectedAppCandidate>[];
  }
}

Future<Uint8List?> _loadAndroidInstalledAppIcon(String identifier) async {
  try {
    return await _selectedAppsRuntimeChannel.invokeMethod<Uint8List>(
      'runtimeEngine.installedAppIcon',
      {'identifier': identifier},
    );
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

Future<List<_SelectedAppCandidate>> _loadWindowsProcessCandidates() async {
  if (!Platform.isWindows) {
    return const <_SelectedAppCandidate>[];
  }
  try {
    final result = await Process.run(
      'powershell',
      <String>[
        '-NoProfile',
        '-Command',
        r'[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; Get-Process | Select-Object -ExpandProperty ProcessName | Sort-Object -Unique | ConvertTo-Json -Compress',
      ],
    ).timeout(const Duration(seconds: 3));
    if (result.exitCode != 0) {
      return const <_SelectedAppCandidate>[];
    }
    final decoded = jsonDecode(result.stdout.toString());
    final names = switch (decoded) {
      final List<Object?> list => list.whereType<String>(),
      final String single => <String>[single],
      _ => const <String>[],
    };
    return names
        .map((name) => name.trim())
        .where((name) => name.isNotEmpty)
        .map((name) {
          final identifier = name.toLowerCase().endsWith('.exe')
              ? name.toLowerCase()
              : '${name.toLowerCase()}.exe';
          return _SelectedAppCandidate(
            label: _friendlySelectedAppName(identifier),
            identifier: identifier,
            subtitle: identifier,
            source: _SelectedAppCandidateSource.runningProcess,
            icon: Icons.memory_rounded,
          );
        })
        .where((candidate) =>
            normalizePokrovSelectedAppIdentifier(
              candidate.identifier,
              hostPlatform: HostPlatform.windows,
            ) !=
            null)
        .take(120)
        .toList(growable: false);
  } on Object {
    return const <_SelectedAppCandidate>[];
  }
}

Future<List<_SelectedAppCandidate>> _loadWindowsExecutableCandidates() async {
  if (!Platform.isWindows) {
    return const <_SelectedAppCandidate>[];
  }
  try {
    final result = await Process.run(
      'powershell',
      <String>[
        '-NoProfile',
        '-Command',
        r'''
[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;
$roots = @(
  $env:ProgramFiles,
  ${env:ProgramFiles(x86)},
  (Join-Path $env:LOCALAPPDATA 'Programs')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) };
if (-not $roots) { @() | ConvertTo-Json -Compress; exit 0 }
Get-ChildItem -LiteralPath $roots -Filter *.exe -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
  Sort-Object Name -Unique |
  Select-Object -First 160 `
    @{Name='label';Expression={ if ($_.VersionInfo.FileDescription) { $_.VersionInfo.FileDescription } else { $_.BaseName } }},
    @{Name='identifier';Expression={ $_.Name.ToLowerInvariant() }},
    @{Name='subtitle';Expression={ $_.FullName }} |
  ConvertTo-Json -Compress
''',
      ],
    ).timeout(const Duration(seconds: 3));
    if (result.exitCode != 0) {
      return const <_SelectedAppCandidate>[];
    }
    final decoded = jsonDecode(result.stdout.toString());
    return _candidatesFromHostMaps(
      switch (decoded) {
        final List<Object?> list => list,
        final Map<String, Object?> single => <Object?>[single],
        _ => const <Object?>[],
      },
      hostPlatform: HostPlatform.windows,
      source: _SelectedAppCandidateSource.installedExecutable,
      icon: Icons.folder_open_rounded,
    ).take(160).toList(growable: false);
  } on Object {
    return const <_SelectedAppCandidate>[];
  }
}

List<_SelectedAppCandidate> _candidatesFromHostMaps(
  List<Object?>? response, {
  required HostPlatform hostPlatform,
  required _SelectedAppCandidateSource source,
  required IconData icon,
}) {
  if (response == null) {
    return const <_SelectedAppCandidate>[];
  }
  final candidates = <_SelectedAppCandidate>[];
  for (final item in response) {
    if (item is! Map) {
      continue;
    }
    final rawIdentifier = item['identifier']?.toString() ?? '';
    final identifier = normalizePokrovSelectedAppIdentifier(
      rawIdentifier,
      hostPlatform: hostPlatform,
    );
    if (identifier == null) {
      continue;
    }
    final label = item['label']?.toString().trim();
    final subtitle = item['subtitle']?.toString().trim();
    final ruCatalogEntry = hostPlatform == HostPlatform.android
        ? pokrovRuAppCatalogEntry(identifier)
        : null;
    final safeLabel = label == null ||
            label.isEmpty ||
            _looksLikeSelectedAppIdentifier(label) ||
            (hostPlatform == HostPlatform.android &&
                label.toLowerCase() == 'android')
        ? _friendlySelectedAppName(identifier)
        : label;
    Future<Uint8List?>? iconFuture;
    candidates.add(
      _SelectedAppCandidate(
        label: safeLabel,
        identifier: identifier,
        subtitle: subtitle == null || subtitle.isEmpty ? identifier : subtitle,
        source: source,
        icon: icon,
        loadIcon: source == _SelectedAppCandidateSource.installed
            ? () => iconFuture ??= _loadAndroidInstalledAppIcon(rawIdentifier)
            : null,
        ruCatalogEntry: ruCatalogEntry,
      ),
    );
  }
  return candidates;
}

List<_SelectedAppCandidate> _suggestedSelectedAppCandidates(
  HostPlatform hostPlatform,
) {
  switch (hostPlatform) {
    case HostPlatform.android:
      return const <_SelectedAppCandidate>[
        _SelectedAppCandidate(
          label: 'Telegram',
          identifier: 'org.telegram.messenger',
          subtitle: 'Мессенджер',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.send_rounded,
        ),
        _SelectedAppCandidate(
          label: 'YouTube',
          identifier: 'com.google.android.youtube',
          subtitle: 'Видео',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.play_circle_fill_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Chrome',
          identifier: 'com.android.chrome',
          subtitle: 'Браузер',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.public_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Discord',
          identifier: 'com.discord',
          subtitle: 'Голос и чат',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.forum_rounded,
        ),
      ];
    case HostPlatform.windows:
      return const <_SelectedAppCandidate>[
        _SelectedAppCandidate(
          label: 'Telegram',
          identifier: 'telegram.exe',
          subtitle: 'Приложение и сайты',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.send_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Chrome',
          identifier: 'chrome.exe',
          subtitle: 'Браузер',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.public_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Edge',
          identifier: 'msedge.exe',
          subtitle: 'Браузер',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.public_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Discord',
          identifier: 'discord.exe',
          subtitle: 'Приложение, голос и сайты',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.forum_rounded,
        ),
        _SelectedAppCandidate(
          label: 'YouTube',
          identifier: 'youtube.exe',
          subtitle: 'Видео в браузере',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.play_circle_fill_rounded,
        ),
        _SelectedAppCandidate(
          label: 'Steam',
          identifier: 'steam.exe',
          subtitle: 'Игры',
          source: _SelectedAppCandidateSource.suggested,
          icon: Icons.sports_esports_rounded,
        ),
      ];
    case HostPlatform.ios:
    case HostPlatform.linux:
    case HostPlatform.macos:
      return const <_SelectedAppCandidate>[];
  }
}

List<_SelectedAppCandidate> _mergeSelectedAppCandidates(
  List<_SelectedAppCandidate> candidates,
) {
  final seen = <String>{};
  final merged = <_SelectedAppCandidate>[];
  for (final candidate in candidates) {
    final key = candidate.identifier.toLowerCase();
    if (!seen.add(key)) {
      continue;
    }
    merged.add(candidate);
  }
  merged.sort((left, right) {
    final ruRank = (right.ruCatalogEntry != null ? 1 : 0)
        .compareTo(left.ruCatalogEntry != null ? 1 : 0);
    if (ruRank != 0) {
      return ruRank;
    }
    final installedRank = left.source.index.compareTo(right.source.index);
    if (installedRank != 0) {
      return installedRank;
    }
    return left.label.toLowerCase().compareTo(right.label.toLowerCase());
  });
  return merged;
}

Map<String, String> _selectedAppDisplayLabels(
  List<_SelectedAppCandidate> candidates,
) {
  final groups = <String, List<_SelectedAppCandidate>>{};
  for (final candidate in candidates) {
    groups
        .putIfAbsent(candidate.label.trim().toLowerCase(), () => [])
        .add(candidate);
  }

  final labels = <String, String>{};
  for (final group in groups.values) {
    if (group.length == 1) {
      labels[group.single.identifier] = group.single.label;
      continue;
    }
    final ordered = [...group]..sort(
        (left, right) => left.identifier
            .toLowerCase()
            .compareTo(right.identifier.toLowerCase()),
      );
    for (var index = 0; index < ordered.length; index += 1) {
      final candidate = ordered[index];
      labels[candidate.identifier] = '${candidate.label} · ${index + 1}';
    }
  }
  return labels;
}
