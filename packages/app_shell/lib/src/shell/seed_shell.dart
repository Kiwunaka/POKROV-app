part of pokrov_app_shell;

bool _useDesktopLayout(HostPlatform host) => !pokrovPrivateClient &&
    const {HostPlatform.windows, HostPlatform.macos, HostPlatform.linux}.contains(host);

class PokrovSeedApp extends StatefulWidget {
  const PokrovSeedApp({
    super.key,
    required this.appContext,
    this.bootstrapper,
    this.observability,
    this.supportTicketService,
    this.supportModeController,
    this.handoffLauncher,
    this.clientUpdateInstaller,
    this.clientUpdateProgressReader,
    this.firstLaunchStore,
    this.themeModeStore = const PokrovFileThemeModeStore(),
    this.seasonalThemeStore = const PokrovFileSeasonalThemeStore(),
    this.seasonClock = DateTime.now,
    this.connectHintStore = const PokrovFileConnectHintStore(),
    this.runtimeActionTimeout = const Duration(seconds: 18),
    this.protectionProbe,
    this.clientExperienceStore = const PokrovFileClientExperienceStore(),
    this.shellController,
    this.currentWifiProbe,
    this.wifiPermissionRequester,
    this.vpnSettingsLauncher,
    this.nodeLatencyProbe,
    this.windowsTunnelAuthorizer,
    this.windowsShellPreferencesReader,
    this.windowsShellPreferencesUpdater,
    this.initialAcquisitionUri,
    this.acquisitionUriStream,
  });

  final SeedAppContext appContext;
  final ManagedProfileBootstrapper? bootstrapper;
  final PokrovClientObservability? observability;
  final SupportTicketService? supportTicketService;
  final PokrovSupportModeController? supportModeController;
  final ExternalHandoffLauncher? handoffLauncher;
  final PokrovClientUpdateInstaller? clientUpdateInstaller;
  final PokrovClientUpdateProgressReader? clientUpdateProgressReader;
  final PokrovFirstLaunchStore? firstLaunchStore;
  final PokrovFileThemeModeStore themeModeStore;
  final PokrovFileSeasonalThemeStore seasonalThemeStore;

  /// Device clock for the holiday decoration; tests pass a fixed date.
  final DateTime Function() seasonClock;
  final PokrovFileConnectHintStore connectHintStore;
  final Duration runtimeActionTimeout;
  final PokrovProtectionProbe? protectionProbe;
  final PokrovClientExperienceStore clientExperienceStore;
  final PokrovShellController? shellController;
  final PokrovWifiProbe? currentWifiProbe;
  final PokrovWifiPermissionRequester? wifiPermissionRequester;
  final PokrovVpnSettingsLauncher? vpnSettingsLauncher;
  final PokrovNodeLatencyProbe? nodeLatencyProbe;
  final PokrovWindowsTunnelAuthorizer? windowsTunnelAuthorizer;
  final PokrovWindowsShellPreferencesReader? windowsShellPreferencesReader;
  final PokrovWindowsShellPreferencesUpdater? windowsShellPreferencesUpdater;
  final Uri? initialAcquisitionUri;
  final Stream<Uri>? acquisitionUriStream;

  @override
  State<PokrovSeedApp> createState() => _PokrovSeedAppState();
}

/// `--dart-define=POKROV_SEASON=<id>` previews a holiday on any date;
/// `newYearNight` also enables the fireworks.
const _seasonDefine = String.fromEnvironment('POKROV_SEASON');

class _PokrovSeedAppState extends State<PokrovSeedApp> with WidgetsBindingObserver {
  ThemeMode _themeMode = ThemeMode.system;
  bool _seasonalTheme = true;
  (ui.PokrovSeason?, bool) _season = (null, false);
  Timer? _seasonTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _season = _currentSeason();
    unawaited(_restoreThemeMode());
    unawaited(_restoreSeasonalTheme());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _seasonTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final season = _currentSeason();
    if (season != _season) setState(() => _season = season);
  }

  /// Holiday for the device's local time, rechecked at the next full hour.
  (ui.PokrovSeason?, bool) _currentSeason() {
    final now = widget.seasonClock();
    _seasonTimer?.cancel();
    _seasonTimer = Timer(DateTime(now.year, now.month, now.day, now.hour + 1).difference(now), () {
      final season = _currentSeason();
      if (mounted && season != _season) setState(() => _season = season);
    });
    if (_seasonDefine.isNotEmpty) {
      final night = _seasonDefine == 'newYearNight';
      return (night ? ui.PokrovSeason.newYear : ui.PokrovSeason.values.asNameMap()[_seasonDefine], night);
    }
    final season = pokrovSeasonForDate(now);
    return (season, season == ui.PokrovSeason.newYear && pokrovNewYearNight(now));
  }

  Future<void> _restoreSeasonalTheme() async {
    final restored = await widget.seasonalThemeStore.read();
    if (!mounted || restored == _seasonalTheme) return;
    setState(() => _seasonalTheme = restored);
  }

  void _setSeasonalTheme(bool enabled) {
    if (_seasonalTheme == enabled) return;
    PokrovHaptics.tap();
    unawaited(widget.seasonalThemeStore.write(enabled));
    setState(() => _seasonalTheme = enabled);
  }

  Future<void> _restoreThemeMode() async {
    final restored = await widget.themeModeStore.read();
    if (!mounted || restored == _themeMode) {
      return;
    }
    setState(() {
      _themeMode = restored;
    });
  }

  void _setThemeMode(ThemeMode mode) {
    if (_themeMode == mode) {
      return;
    }
    PokrovHaptics.tap();
    unawaited(widget.themeModeStore.write(mode));
    setState(() {
      _themeMode = mode;
    });
  }

  @override
  Widget build(BuildContext context) {
    final season = _seasonalTheme ? _season.$1 : null;
    final fireworks = _seasonalTheme && _season.$2;
    return MaterialApp(
      title: 'POKROV',
      debugShowCheckedModeBanner: false,
      builder: (context, child) => PokrovAppMotionGate(
        child: ColoredBox(color: Theme.of(context).scaffoldBackgroundColor,
          child: Center(child: ConstrainedBox(constraints: BoxConstraints(
            maxWidth: widget.appContext.television != null || _useDesktopLayout(widget.appContext.hostPlatform)
                ? double.infinity : 480),
            child: child ?? const SizedBox.shrink()))),
      ),
      scrollBehavior: const PokrovScrollBehavior(),
      themeMode: _themeMode,
      theme: _buildPokrovTheme(
        tokens: PokrovPalette.light,
        brightness: Brightness.light,
        season: season,
        fireworks: fireworks,
      ),
      darkTheme: _buildPokrovTheme(
        tokens: PokrovPalette.dark,
        brightness: Brightness.dark,
        season: season,
        fireworks: fireworks,
      ),
      home: PokrovSeedShell(
        appContext: widget.appContext,
        bootstrapper: widget.bootstrapper,
        observability: widget.observability,
        supportTicketService: widget.supportTicketService,
        supportModeController: widget.supportModeController,
        handoffLauncher: widget.handoffLauncher,
        clientUpdateInstaller: widget.clientUpdateInstaller,
        clientUpdateProgressReader: widget.clientUpdateProgressReader,
        firstLaunchStore: widget.firstLaunchStore,
        connectHintStore: widget.connectHintStore,
        runtimeActionTimeout: widget.runtimeActionTimeout,
        protectionProbe: widget.protectionProbe,
        clientExperienceStore: widget.clientExperienceStore,
        shellController: widget.shellController,
        currentWifiProbe: widget.currentWifiProbe,
        wifiPermissionRequester: widget.wifiPermissionRequester,
        vpnSettingsLauncher: widget.vpnSettingsLauncher,
        nodeLatencyProbe: widget.nodeLatencyProbe,
        windowsTunnelAuthorizer: widget.windowsTunnelAuthorizer,
        windowsShellPreferencesReader: widget.windowsShellPreferencesReader,
        windowsShellPreferencesUpdater: widget.windowsShellPreferencesUpdater,
        initialAcquisitionUri: widget.initialAcquisitionUri,
        acquisitionUriStream: widget.acquisitionUriStream,
        themeMode: _themeMode,
        onThemeModeChanged: _setThemeMode,
        seasonalTheme: _seasonalTheme,
        onSeasonalThemeChanged: _setSeasonalTheme,
      ),
    );
  }
}

ThemeData _buildPokrovTheme({
  required PokrovPaletteTokens tokens,
  required Brightness brightness,
  ui.PokrovSeason? season,
  bool fireworks = false,
}) {
  final base = ui.pokrovUiTheme(brightness: brightness, season: season, fireworks: fireworks);
  return base.copyWith(
    extensions: [...base.extensions.values, tokens],
    pageTransitionsTheme: pokrovAdaptivePageTransitionsTheme(),
  );
}

class PokrovSeedShell extends StatefulWidget {
  const PokrovSeedShell({
    super.key,
    required this.appContext,
    this.bootstrapper,
    this.observability,
    this.supportTicketService,
    this.supportModeController,
    this.handoffLauncher,
    this.clientUpdateInstaller,
    this.clientUpdateProgressReader,
    this.firstLaunchStore,
    this.connectHintStore = const PokrovFileConnectHintStore(),
    this.runtimeActionTimeout = const Duration(seconds: 18),
    this.protectionProbe,
    this.clientExperienceStore = const PokrovFileClientExperienceStore(),
    required this.themeMode,
    required this.onThemeModeChanged,
    this.seasonalTheme = true,
    this.onSeasonalThemeChanged,
    this.shellController,
    this.currentWifiProbe,
    this.wifiPermissionRequester,
    this.vpnSettingsLauncher,
    this.nodeLatencyProbe,
    this.windowsTunnelAuthorizer,
    this.windowsShellPreferencesReader,
    this.windowsShellPreferencesUpdater,
    this.initialAcquisitionUri,
    this.acquisitionUriStream,
    this.homeTilesStore = const PokrovFileHomeTilesStore(),
  });

  final SeedAppContext appContext;
  final ManagedProfileBootstrapper? bootstrapper;
  final PokrovClientObservability? observability;
  final SupportTicketService? supportTicketService;
  final PokrovSupportModeController? supportModeController;
  final ExternalHandoffLauncher? handoffLauncher;
  final PokrovClientUpdateInstaller? clientUpdateInstaller;
  final PokrovClientUpdateProgressReader? clientUpdateProgressReader;
  final PokrovFirstLaunchStore? firstLaunchStore;
  final PokrovFileHomeTilesStore homeTilesStore;
  final PokrovFileConnectHintStore connectHintStore;
  final Duration runtimeActionTimeout;
  final PokrovProtectionProbe? protectionProbe;
  final PokrovClientExperienceStore clientExperienceStore;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final bool seasonalTheme;
  final ValueChanged<bool>? onSeasonalThemeChanged;
  final PokrovShellController? shellController;
  final PokrovWifiProbe? currentWifiProbe;
  final PokrovWifiPermissionRequester? wifiPermissionRequester;
  final PokrovVpnSettingsLauncher? vpnSettingsLauncher;
  final PokrovNodeLatencyProbe? nodeLatencyProbe;
  final PokrovWindowsTunnelAuthorizer? windowsTunnelAuthorizer;
  final PokrovWindowsShellPreferencesReader? windowsShellPreferencesReader;
  final PokrovWindowsShellPreferencesUpdater? windowsShellPreferencesUpdater;
  final Uri? initialAcquisitionUri;
  final Stream<Uri>? acquisitionUriStream;

  @override
  State<PokrovSeedShell> createState() => _PokrovSeedShellState();
}

class _ProtectionRepairBusy implements Exception {
  const _ProtectionRepairBusy();
}

class _ProtectionRepairFailed implements Exception {
  const _ProtectionRepairFailed(this.data);

  final _ProtectionCenterData data;
}

class _PokrovSeedShellState extends State<PokrovSeedShell>
    with WidgetsBindingObserver {
  late final ConnectionManager _connectionManager;
  late final _ConnectionSpeedController _connectionSpeed = _ConnectionSpeedController(_speedTestRoute);
  bool _mtsBridgeRunning = false;
  bool _mtsBridgeBusy = false;
  String? _mtsBridgeLink;
  bool _verifiedConnection = false;
  bool _windowsQrLogin = false;
  bool _vpnExplainedOnWelcome = false;
  bool _firstTrialConnection = false;
  bool _trialReminderDismissed = false;
  Timer? _trialActivationCheck;
  bool _subscriptionReadFailed = false;
  void _onConnectionChanged() {
    if (!mounted) return;
    // A resume or country-list read temporarily hides the controls. Compare
    // the measured route with the returned snapshot, not with that busy state.
    if (!_runtimeBusy || _connectionManager._runtimeIntent != ConnectionTransitionIntent.none) {
      _connectionSpeed.syncRoute();
    }
    final wasVerified = _verifiedConnection;
    _verifiedConnection = _connectionPresentation.isVerified;
    if (!wasVerified && _verifiedConnection && !_accountSessionChanging &&
        _firstSessionCoordinator.isReady && !_accountSessionCoordinator.loginRecoveryRequired) {
      // Startup reads may have run before the service restored internet access.
      if (_locationsCatalogError != null) unawaited(_refreshLocationsCatalog());
      _retrySupportDelivery();
      if (_subscriptionInfo?.awaitingFirstConnection == true) _firstTrialConnection = true;
      if (_firstTrialConnection && !_trialReminderDismissed) {
        _checkTrialActivation();
      } else if (_subscriptionReadFailed) {
        unawaited(_refreshAccountSummary(afterRecovery: true));
      }
    }
    if (_pushRegistration != null && _pushRegistration?.nodeCode != _pushNodeCode) {
      unawaited(_syncPushRegistration());
    }
    setState(() {});
    widget.shellController?.refresh();
  }
  RuntimeSnapshot? get _runtimeSnapshot => _connectionManager.snapshot;
  bool get _runtimeBusy => _connectionManager.busy;
  ConnectionExperienceState get _connectionExperience => _connectionManager.experience;
  ConnectionPresentation get _connectionPresentation => _connectionManager.presentation;
  bool get _managedProfileDirty => _connectionManager._managedProfileDirty;
  int get _managedProfileRevision => _connectionManager._managedProfileRevision;
  ValueNotifier<RuntimeSnapshot?> get _protectionRuntimeSnapshot => _connectionManager._protectionRuntimeSnapshot;
  RouteMode get _selectedRouteMode => _connectionManager._selectedRouteMode;
  PokrovClientExperienceState get _clientExperience => _connectionManager._clientExperience;
  set _clientExperience(PokrovClientExperienceState value) => _connectionManager.updateExperience(value);
  bool get _clientExperienceLoaded => _connectionManager._clientExperienceLoaded;
  int get _clientExperienceRevision => _connectionManager._clientExperienceRevision;
  bool get _connectHintDismissed => _connectionManager._connectHintDismissed;
  set _connectHintDismissed(bool value) => _connectionManager.setConnectHintDismissed(value);
  String? get _runtimeHeadline => _connectionManager._runtimeHeadline;
  set _runtimeHeadline(String? value) => _connectionManager.setNotice(value);
  WarpRuntimePolicy get _managedWarpPolicy => _connectionManager._managedWarpPolicy;
  bool get _warpRuntimeConsent => _connectionManager._warpRuntimeConsent;
  bool get _warpPolicyBusy => _connectionManager._warpPolicyBusy;
  bool get _activeConnectUsedWarp => _connectionManager._activeConnectUsedWarp;
  SmartConnectProfile? get _smartConnectProfile => _connectionManager._smartConnectProfile;
  String get _preferredNodeCode => _connectionManager._preferredNodeCode;
  String get _preferredVariantId => _connectionManager._preferredVariantId;
  String get _activeNodeCode => _connectionManager._activeNodeCode;
  String get _activeVariantId => _connectionManager._activeVariantId;

  void _queueClientExperienceWrite() => _connectionManager._queueClientExperienceWrite();
  bool get _selectedAppsRouteNeedsSelection => _connectionManager._selectedAppsRouteNeedsSelection;
  ({int owner, String id, String label})? _namedApp;
  Future<void> _reportClientLifecycle(String phase, {bool connected = false, String errorCode = '', bool? retryable}) => _connectionManager._reportClientLifecycle(phase, connected: connected, errorCode: errorCode, retryable: retryable);
  Future<void> _reportClientRuntimeError(String code, {String failureKind = '', String? failureOperation, int? failureHttpStatus,
      PortalFailureReason? failureReason, String? failureRequestId}) =>
      _connectionManager._reportClientRuntimeError(code, failureKind: failureKind,
          failureOperation: failureOperation, failureHttpStatus: failureHttpStatus,
          failureReason: failureReason, failureRequestId: failureRequestId);
  Future<void> _resumeRuntimeAndTrustedWifiChecks() =>
      _connectionManager.resume().catchError(_runtimeObservationFailed);
  Future<PokrovWifiNetworkStatus> _readCurrentWifi() => _connectionManager._readCurrentWifi();
  Future<void> _repairRuntime({ValueChanged<_ProtectionRepairStep>? onStep, ValueChanged<Future<void> Function()?>? onCancelAvailable}) => _connectionManager.repair(onStep: onStep, onCancelAvailable: onCancelAvailable);
  Future<void> _reportFirstSessionEvent(String eventName, {required String stage, required String result, String errorCode = '', bool? retryable}) => _connectionManager._reportFirstSessionEvent(eventName, stage: stage, result: result, errorCode: errorCode, retryable: retryable);
  Future<void> _refreshRuntimeSnapshot() =>
      _connectionManager.refresh().catchError(_runtimeObservationFailed);

  void _runtimeObservationFailed(Object error) {
    if (!mounted) return;
    _runtimeHeadline = 'Не удалось проверить состояние POKROV. Повтори проверку.';
    showPokrovSnack(context, _runtimeHeadline!, tone: PokrovSnackTone.danger);
  }
  bool get _routingCatalogEnabled => _connectionManager._routingCatalogEnabled;
  bool get _selectiveServicesAvailable => _connectionManager._selectiveServicesAvailable;
  Future<_CatalogServiceSelectionData> _loadCatalogServiceSelection({required bool Function() isCurrent, required Future<void> cancelled}) => _connectionManager._loadCatalogServiceSelection(isCurrent: isCurrent, cancelled: cancelled);
  Future<_RoutingCatalogPreview?> _loadRoutingCatalogPreview() => _connectionManager._loadRoutingCatalogPreview();
  Future<VerifiedSmartAccessProviderPolicy> _loadSmartDnsProviders() => _connectionManager._loadSmartDnsProviders();
  Future<Set<String>> _loadVerifiedCatalogDirectApps(bool fresh) => _connectionManager._loadVerifiedCatalogDirectApps(fresh);
  Future<void> _setWarpRuntimeConsent(bool value) async { PokrovHaptics.tap(); _connectionManager.stageWarp(value); }
  bool _canPrimaryConnect(RuntimeSnapshot? snapshot) => _connectionManager._canPrimaryConnect(snapshot);


  void _selectRouteMode(RouteMode mode) { PokrovHaptics.tap(); _connectionManager.selectRouteMode(mode); }
  void _setRoutingPreferences(PokrovRoutingPreferences value) { PokrovHaptics.tap(); _connectionManager.stageRouting(value); }
  Future<void> _setPreferredLocation(String node, String variant) { PokrovHaptics.tap(); return _connectionManager.chooseServer(node, variant); }
  void _applyRuAppPreset(RouteMode mode, List<String> apps, bool verified) { PokrovHaptics.tap(); _connectionManager.stageApps(apps, preset: mode, verified: verified); }
  Future<void> _setAutomaticLocation() { PokrovHaptics.tap(); return _connectionManager.chooseAuto(); }
  void _recordAndroidSelectedAppCount() => _connectionManager._recordAndroidSelectedAppCount();

  Future<void> _toggleRuntime({bool reconnectAfterDisconnect = false}) async {
    if (_runtimeBusy) return _connectionManager.toggle(reconnectAfterDisconnect: reconnectAfterDisconnect);
    if (_connectionManager.retainsProtection &&
        !_connectionManager._canResumeWindowsGuard && !reconnectAfterDisconnect) {
      return _connectionManager.disconnect();
    }
    final startingGeneration = _connectionManager.attemptId;
    final willConnect = _runtimeSnapshot?.phase != RuntimePhase.running || reconnectAfterDisconnect;
    if (willConnect && !_clientExperienceLoaded) {
      await _clientExperienceRestore;
      if (!mounted || startingGeneration != _connectionManager.attemptId) return;
    }
    if (willConnect && _selectedRouteMode == RouteMode.selectiveServices &&
        (!_selectiveServicesAvailable || _clientExperience.routingPreferences.selectedCatalogServiceIds.isEmpty)) {
      await _connectionManager.setInterfaceMode(PokrovInterfaceMode.advanced);
      if (!mounted) return;
      setState(() {
        if (_selectedIndex < SeedTab.locations.index) _pageReturnIndex = _selectedIndex;
        _ruleTarget = null;
        _selectedIndex = SeedTab.rules.index;
        _runtimeHeadline = _selectiveServicesAvailable
            ? 'Выбери хотя бы один поддерживаемый сервис в Настройках → «Что идёт через POKROV».'
            : 'Режим выбранных сервисов недоступен. Выбери другой режим в Настройках → «Что идёт через POKROV».';
      });
      return;
    }

    final confirmedRouteMode = _clientExperience.firstRouteScopeMode;
    if (_runtimeSnapshot?.phase != RuntimePhase.running &&
        (!_clientExperience.firstRouteScopeConfirmed ||
            confirmedRouteMode == null ||
            !(confirmedRouteMode == RouteMode.selectiveServices && _selectiveServicesAvailable) &&
              !widget.appContext.runtimeProfile.supportedRouteModes.contains(confirmedRouteMode))) {
      // The route is changed in Settings; the first connection confirms the
      // saved one instead of asking.
      _selectRouteMode(_selectedRouteMode);
    }

    if (_runtimeSnapshot?.phase != RuntimePhase.running &&
        _selectedAppsRouteNeedsSelection) {
      _openRulesForSelectedApps();
      return;
    }

    if (!mounted || startingGeneration != _connectionManager.attemptId) return;
    return _connectionManager.toggle(reconnectAfterDisconnect: reconnectAfterDisconnect);
  }

  Future<void> _refreshMtsBridgeStatus() async {
    if (widget.appContext.hostPlatform != HostPlatform.android || _mtsBridgeBusy) return;
    try {
      final status = await _pokrovRuntimeSystemChannel
          .invokeMethod<String>('runtimeEngine.mtsBridgeStatus');
      if (!mounted || _mtsBridgeBusy) return;
      final running = status == 'running' || status == 'starting';
      setState(() {
        _mtsBridgeRunning = running;
        if (!running) _mtsBridgeLink = null;
      });
    } on Object {
      // A host without this feature has no bridge to display.
    }
  }

  Future<void> _openWhitelistConnections() async {
    PokrovHaptics.tap();
    final loading = _clientExperienceRestore.then((_) async {
      if (mounted) await _connectionManager.prepareWhitelistConnections();
    });
    final selected = await ui.showPokrovSheet<String>(
      context,
      (_) => _WhitelistConnectionsSheet(
        manager: _connectionManager,
        loading: loading,
        locations: _locationsCatalog,
      ),
    );
    if (!mounted || selected == null) return;
    _connectionManager.stageWhitelist(selected);
  }

  Future<void> _openMtsBridge() async {
    if (_mtsBridgeBusy) return;
    String? currentStatus;
    try {
      currentStatus = await _pokrovRuntimeSystemChannel
          .invokeMethod<String>('runtimeEngine.mtsBridgeStatus');
    } on Object {
      if (mounted) showPokrovSnack(context, 'Не удалось открыть подключение.', tone: PokrovSnackTone.danger);
      return;
    }
    if (!mounted) return;
    if (currentStatus == 'starting') return;
    if (currentStatus == 'running') {
      await _showMtsBridgeDialog();
      return;
    }
    final selected = _clientExperience.preferredCandidateRef;
    final candidate = _connectionManager.transportCatalog?.candidates
        .where((item) => item.candidateRef == selected).firstOrNull;
    if (candidate?.transport != 'mts') return;
    setState(() => _mtsBridgeBusy = true);
    try {
      final engine = _connectionManager._runtimeEngine;
      final beforeStop = await engine.snapshot();
      _connectionManager._update(() => _connectionManager._runtimeSnapshot = beforeStop);
      await _connectionManager.disconnect();
      var snapshot = await engine.snapshot();
      snapshot = await _connectionManager._settleRuntimeDisconnectTransition(snapshot);
      if (!_connectionManager._runtimeStopConfirmed(snapshot)) {
        throw const BootstrapFailure('Не удалось отключить POKROV. Попробуй ещё раз.');
      }
      snapshot = await engine.initialize();
      _connectionManager._update(() => _connectionManager._runtimeSnapshot = snapshot);
      if (snapshot.phase != RuntimePhase.initialized ||
          !snapshot.availableTransportFeatures.contains(RuntimeTransportFeature.mtsVless)) {
        throw const BootstrapFailure('Не удалось подготовить подключение. Попробуй ещё раз.');
      }
      final revision = _managedProfileRevision;
      final inputs = _connectionManager._managedProfileCacheInputs;
      final payload = await _bootstrapper.resolveManagedProfile(
        hostPlatform: HostPlatform.android,
        routeMode: inputs.routeMode,
        selectedApps: inputs.selectedApps,
        preferredCandidateRef: selected,
        selectedCandidateRef: selected,
        runtimeFeatures: snapshot.availableTransportFeatures,
        coreRelease: snapshot.coreVersion,
        selectCandidate: false,
        cacheResult: false,
        timeout: widget.runtimeActionTimeout,
      );
      if (!mounted || revision != _managedProfileRevision ||
          _clientExperience.preferredCandidateRef != selected) return;
      final material = selectedMtsBridgeMaterial(payload, selected);
      final started = await _pokrovRuntimeSystemChannel.invokeMethod<bool>(
          'runtimeEngine.startMtsBridge', {'boardUrl': material.board, 'publicKey': material.key});
      if (started != true) {
        throw const BootstrapFailure('Не удалось запустить подключение. Попробуй ещё раз.');
      }
      String? status;
      for (var attempt = 0; attempt < 60; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        status = await _pokrovRuntimeSystemChannel
            .invokeMethod<String>('runtimeEngine.mtsBridgeStatus');
        if (status != 'starting') break;
      }
      if (status != 'running') {
        await _pokrovRuntimeSystemChannel.invokeMethod<bool>('runtimeEngine.stopMtsBridge');
        throw const BootstrapFailure('Не удалось запустить подключение. Попробуй ещё раз.');
      }
      if (!mounted) return;
      setState(() {
        _mtsBridgeRunning = true;
        _mtsBridgeLink = material.link;
      });
      await _showMtsBridgeDialog();
    } on BootstrapFailure catch (error) {
      if (mounted) showPokrovSnack(context, error.message, tone: PokrovSnackTone.danger);
    } on Object {
      if (mounted) {
        showPokrovSnack(context, 'Не удалось подготовить подключение. Попробуй ещё раз.',
            tone: PokrovSnackTone.danger);
      }
    } finally {
      if (mounted) setState(() => _mtsBridgeBusy = false);
    }
  }

  Future<void> _showMtsBridgeDialog() async {
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Hiddify и Happ'),
        content: Text(_mtsBridgeLink == null
            ? 'Подключение запущено. Чтобы получить ссылку снова, останови его и запусти ещё раз.'
            : 'Сначала исключи POKROV из VPN в настройках Hiddify или Happ. Затем скопируй ссылку и импортируй её в выбранное приложение.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, 'stop'), child: const Text('Остановить')),
          if (_mtsBridgeLink != null)
            FilledButton(onPressed: () => Navigator.pop(context, 'copy'), child: const Text('Скопировать ссылку')),
        ],
      ),
    );
    if (action == 'copy' && _mtsBridgeLink != null) {
      await Clipboard.setData(ClipboardData(text: _mtsBridgeLink!));
      if (mounted) showPokrovSnack(context, 'Ссылка скопирована.');
    } else if (action == 'stop') {
      final stopped = await _pokrovRuntimeSystemChannel
          .invokeMethod<bool>('runtimeEngine.stopMtsBridge');
      if (!mounted) return;
      setState(() {
        _mtsBridgeRunning = false;
        _mtsBridgeLink = null;
      });
      if (stopped != true) {
        showPokrovSnack(context, 'Не удалось остановить подключение.',
            tone: PokrovSnackTone.danger);
      }
    }
  }

  int _selectedIndex = 0;

  /// Tab that a full-screen page (country, route) returns to.
  int _pageReturnIndex = 0;
  FocusNode? _pageOrigin;
  final _allCountriesButton = FocusNode(debugLabel: 'Все страны');
  bool get _desktop => _useDesktopLayout(widget.appContext.hostPlatform);
  TelevisionPlatform? get _television => widget.appContext.television;
  _RuleTarget? _ruleTarget;
  List<String>? _homeTiles;
  late final ManagedProfileBootstrapper _bootstrapper;
  late final DeviceLinkClient? _deviceLinks;
  bool _checkoutOpen = false;
  final _checkoutPage = GlobalKey<_CheckoutScreenState>();
  bool _pendingCheckout = false;
  int? _checkoutRestoredFor;
  String? _websiteRenewalCode;
  void _setCheckoutPending(bool pending) {
    if (mounted && _pendingCheckout != pending) setState(() => _pendingCheckout = pending);
  }
  late final AccountSessionCoordinator _accountSessionCoordinator;
  late final Future<void> _clientExperienceRestore;
  late final Future<void> _initialRuntimeRead;
  late final AppFirstBonusActionService? _bonusActionService;
  late final AppFirstReleaseActionService? _releaseActionService;
  late final AppFirstAcquisitionService? _acquisitionService;
  PokrovAcquisitionHandoff? _pendingAcquisition;
  late final AppFirstQuestEventService? _questEventService;
  late final AppFirstPromoEventService? _promoEventService;
  late final AppFirstClientDataService? _clientDataService;
  late final AppFirstReleaseHealthService? _releaseHealthService;
  late final SupportTicketService _supportTicketService;
  SupportOutbox? get _supportOutbox {
    if (_bootstrapper is! AppFirstRuntimeBootstrapper) return null;
    final service = _supportTicketService;
    return service is AppFirstSupportTicketService ? service.outbox : null;
  }

  void _retrySupportDelivery() {
    if (_notificationsForeground && !_accountSessionChanging && _firstSessionCoordinator.isReady) {
      unawaited(_supportOutbox?.flush(widget.appContext.hostPlatform));
    }
  }
  late final PokrovSupportModeController _supportModeController;
  late final bool _ownsSupportModeController;
  late final FirstSessionCoordinator _firstSessionCoordinator;
  late Future<void> _firstSessionLoadFuture;
  String? _firstSessionReadError;
  late final PokrovClientExperienceStore _clientExperienceStore;
  bool _locationsUsingCache = false;
  bool _notificationsUsingCache = false;
  final TextEditingController _firstLaunchRestoreCodeController =
      TextEditingController();
  // Hidden until the store confirms the hint was never dismissed, so the
  // one-time pulse never flashes for returning users while the read is
  // in flight.
  String _telegramBonusStatus = 'Получить код';
  bool _telegramBonusBusy = false;
  bool _telegramLinkVerificationPending = false;
  bool _telegramBonusCanClaim = false;
  String? _telegramBonusError;
  final _rewards = ValueNotifier(const _RewardsState());
  AppFirstBonusSummary? get _bonusSummary => _rewards.value.summary;
  bool _bonusSummaryRequested = false;
  bool _routingLessonReported = false;
  // Null means no local decision in this shell lifetime. Once a person opts
  // out, stale profile/status payloads must never re-enable WARP for them.
  ClientLocationsCatalog? get _locationsCatalog => _connectionManager.locationsCatalog;
  set _locationsCatalog(ClientLocationsCatalog? value) => _connectionManager.updateLocationsCatalog(value);
  bool get _nodePreferenceBusy => _connectionManager.nodePreferenceBusy;
  int? _locationsRequestRevision;
  bool get _locationsCatalogBusy => _locationsRequestRevision == _accountUiRevision;
  String? _locationsCatalogError;
  PokrovSystemSurfacePreferences _systemSurfacePreferences =
      const PokrovSystemSurfacePreferences();
  PokrovWindowsShellPreferences _windowsShellPreferences =
      const PokrovWindowsShellPreferences();
  ClientNotificationInbox? _notificationsInbox;
  int _accountUiRevision = 0;
  bool _accountSessionChanging = false;
  bool _manualAccountRefreshBusy = false;
  bool _notificationsBusy = false;
  Future<void>? _notificationsRequest;
  bool _notificationsInboxOpen = false;
  int _notificationsUnread = 0;
  Timer? _notificationsRefreshTimer;
  bool _notificationsSessionReady = false;
  bool _notificationsForeground = true;
  static const _pushChannel = MethodChannel('space.pokrov/client_notices');
  Future<void>? _pushSyncing;
  late final ClientCare? _clientCare;
  bool _canEnablePush = false;
  ({String token, String provider, String nodeCode})? _pushRegistration;
  final _hiddenNoticeBanners = <String>{};
  final _shownBanners = <String>{};
  final _desktopNotices = <String, ClientNotificationItem>{};
  bool get _desktopSystemNotices =>
      const {HostPlatform.windows, HostPlatform.linux}.contains(widget.appContext.hostPlatform) && !pokrovPrivateClient;

  bool get _canPollNotices => _notificationsForeground ||
      (_desktopSystemNotices && WidgetsBinding.instance.lifecycleState != AppLifecycleState.detached);

  bool get _hasPushBridge =>
      widget.appContext.hostPlatform == HostPlatform.android && !pokrovPrivateClient;

  String get _pushNodeCode => _activeNodeCode.isNotEmpty
      ? _activeNodeCode
      : _preferredNodeCode.isNotEmpty
          ? _preferredNodeCode
          : _clientExperience.recentNodeCodes.firstOrNull ?? '';
  final ClientUpdateCoordinator _clientUpdateCoordinator =
      ClientUpdateCoordinator();
  ClientAppUpdateInfo? _appShareUpdate;
  bool _appShareBusy = false;
  bool _clientLifecycleOpenReported = false;
  StreamSubscription<Uri>? _acquisitionUriSubscription;
  bool _pairingLinkOpen = false;

  _FirstLaunchStep get _firstLaunchStep =>
      _firstSessionCoordinator._stepForView;
  bool get _firstLaunchBusy => _firstSessionCoordinator.busy;
  bool get _firstLaunchExitAnimated => _firstSessionCoordinator.exitAnimated;

  AppFirstAccountActionService? get _accountActionService =>
      _accountSessionCoordinator.accountActions;
  FreeProfileAccess? get _freeProfileAccess =>
      _accountSessionCoordinator.freeProfileAccess;
  ClientSubscriptionInfo? get _subscriptionInfo =>
      _accountSessionCoordinator.subscriptionInfo;
  String _devicesUsage = '';
  set _subscriptionInfo(ClientSubscriptionInfo? value) {
    _devicesUsage = value?.deviceUsage ?? '';
    _accountSessionCoordinator.updateSubscriptionInfo(value);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    _notificationsForeground =
        lifecycleState == null || lifecycleState == AppLifecycleState.resumed;
    if (_hasPushBridge || _desktopSystemNotices) {
      _pushChannel.setMethodCallHandler((call) async {
        if (_desktopSystemNotices && mounted && call.arguments is String) {
          final id = call.arguments as String;
          final item = _desktopNotices[id];
          if (item != null && call.method == 'opened') {
            _recordNotice(id, 'opened', widget.appContext.hostPlatform.name);
            _openNoticeItem(item);
          }
          return;
        }
        if (call.method != 'changed' || !mounted) return;
        unawaited(_consumePushTarget());
        unawaited(_syncPushRegistration());
        unawaited(_refreshNotifications());
      });
    }
    final runtimeEngine = createRuntimeEngine(hostPlatform: widget.appContext.hostPlatform);
    widget.shellController?._attach(
      toggle: _toggleRuntime,
      retry: () => _connectionManager.retryWindowsRecovery(),
      tunnelRunning: () => _runtimeSnapshot?.phase == RuntimePhase.running,
      recoveryStatus: () => !_connectionManager.needsWindowsRecovery ? null
          : _runtimeSnapshot?.lastFailureKind == 'transition_guard_failed'
              ? 'Не удалось подтвердить блокировку интернета'
              : 'Интернет временно приостановлен для всех приложений',
      disconnect: () => _connectionManager.disconnect(),
      disconnectForExit: () => _connectionManager.disconnectForExit(),
      chooseExit: _chooseWindowsExit,
      isConnected: () => _connectionPresentation.isVerified,
      retainsProtection: () => _connectionManager.retainsProtection,
      isBusy: () => _runtimeBusy,
      canToggle: () =>
          _connectionManager.retainsProtection ||
          _clientExperienceLoaded &&
          _firstLaunchStep == _FirstLaunchStep.ready &&
          (_runtimeSnapshot?.phase == RuntimePhase.running ||
              _canPrimaryConnect(_runtimeSnapshot)),
    );
    final transportEnabled = const bool.fromEnvironment('POKROV_TRANSPORT_ENABLED');
    final transportStore = transportEnabled && runtimeEngine is RuntimeBootClock &&
        const {HostPlatform.android, HostPlatform.windows, HostPlatform.linux}
            .contains(widget.appContext.hostPlatform)
        ? TransportManifestStore(
            verifier: TransportManifestVerifier.pinned(clientRelease: pokrovClientVersion,
              coreRelease: const String.fromEnvironment('POKROV_TRANSPORT_CORE_RELEASE',
                defaultValue: '1.0.0')),
            enabled: true, clock: runtimeEngine as RuntimeBootClock,
            onCommitted: (admission) async {
              await _connectionManager.applyTransportAdmission(admission);

            })
        : null;
    final bootstrapper = widget.bootstrapper ??
        AppFirstRuntimeBootstrapper(
          apiBaseUrl: widget.appContext.apiBaseUrl,
          television: _television,
          deviceNameResolver: resolvePokrovDeviceName,
          transportManifestStore: transportStore,
        );
    _bootstrapper = bootstrapper;
    _clientCare = bootstrapper is AppFirstRuntimeBootstrapper && !pokrovPrivateClient
        ? ClientCare(bootstrapper, widget.appContext.hostPlatform) : null;
    _deviceLinks = bootstrapper is AppFirstRuntimeBootstrapper
        ? DeviceLinkClient(bootstrapper, widget.appContext.hostPlatform)
        : bootstrapper is DeviceLinkClient ? bootstrapper as DeviceLinkClient : null;
    unawaited(_resumeConnectionDiagnostics());
    _accountSessionCoordinator = AccountSessionCoordinator(
      accountActions: bootstrapper is AppFirstAccountActionService
          ? bootstrapper as AppFirstAccountActionService
          : null,
    );
    _bonusActionService = bootstrapper is AppFirstBonusActionService
        ? bootstrapper as AppFirstBonusActionService
        : null;
    _releaseActionService = bootstrapper is AppFirstReleaseActionService
        ? bootstrapper as AppFirstReleaseActionService
        : null;
    _acquisitionService = bootstrapper is AppFirstAcquisitionService
        ? bootstrapper as AppFirstAcquisitionService
        : null;
    _questEventService = bootstrapper is AppFirstQuestEventService
        ? bootstrapper as AppFirstQuestEventService
        : null;
    _promoEventService = bootstrapper is AppFirstPromoEventService
        ? bootstrapper as AppFirstPromoEventService
        : null;
    _clientDataService = bootstrapper is AppFirstClientDataService
        ? bootstrapper as AppFirstClientDataService
        : null;
    _releaseHealthService = bootstrapper is AppFirstReleaseHealthService
        ? bootstrapper as AppFirstReleaseHealthService
        : null;
    _supportTicketService = widget.supportTicketService ??
        AppFirstSupportTicketService(
          bootstrapper: bootstrapper is AppFirstRuntimeBootstrapper
              ? bootstrapper
              : null,
          apiBaseUrl: widget.appContext.apiBaseUrl,
        );
    _ownsSupportModeController = widget.supportModeController == null;
    _supportModeController = widget.supportModeController ??
        PokrovSupportModeController(
          signingPublicKeysById: pokrovSupportSigningKeyId.isNotEmpty &&
                  pokrovSupportSigningPublicKeyB64.isNotEmpty
              ? <String, String>{
                  pokrovSupportSigningKeyId: pokrovSupportSigningPublicKeyB64,
                }
              : const <String, String>{},
          platform: widget.appContext.hostPlatform.name,
          appVersion: pokrovClientVersion,
          buildNumber: pokrovClientBuildNumber,
        );
    _supportModeController.addListener(_onSupportModeChanged);
    unawaited(_supportModeController.initialize());
    _firstSessionCoordinator = FirstSessionCoordinator(
      store: widget.firstLaunchStore ?? const PokrovFileFirstLaunchStore(),
    );
    _clientExperienceStore = widget.clientExperienceStore;
    const selectorCapturePath = String.fromEnvironment('POKROV_SELECTOR_QA_CAPTURE_PATH');
    _connectionManager = ConnectionManager(
      appContext: widget.appContext,
      runtimeEngine: runtimeEngine,
      bootstrapper: _bootstrapper,
      accountSessionCoordinator: _accountSessionCoordinator,
      firstSessionCoordinator: _firstSessionCoordinator,
      clientExperienceStore: _clientExperienceStore,
      connectHintStore: widget.connectHintStore,
      observability: widget.observability,
      candidateRankerShadow: CandidateRankerShadow.loadBundled(
          capturePath: selectorCapturePath.isEmpty ? null : selectorCapturePath),
      actionTimeout: widget.runtimeActionTimeout,
      currentWifiProbe: widget.currentWifiProbe,
      windowsTunnelAuthorizer: widget.windowsTunnelAuthorizer,
      authorizeAndroidConnect: _authorizeAndroidVpnConnect,
      refreshSubscription: _refreshSubscriptionInfo,
      onNotice: (message, tone) {
        if (!mounted) return;
        final visibleFailure = _television == null && _selectedIndex == SeedTab.protection.index &&
            ModalRoute.of(context)?.isCurrent != false && !_connectionManager._settingsFailed &&
            _connectionManager._activePhase == ConnectionPhase.actionRequired &&
            message == _connectionManager._connectionFailureMessage;
        if (!visibleFailure) showPokrovSnack(context, message, tone: tone);
      },
    );
    _connectionManager.addListener(_onConnectionChanged);
    final acquisitionUriStream = widget.acquisitionUriStream;
    if (acquisitionUriStream != null) {
      _acquisitionUriSubscription = acquisitionUriStream.listen(
        (uri) => unawaited(_consumeAcquisitionUri(uri)),
        onError: (_) {},
      );
    }
    _firstSessionLoadFuture = _loadFirstLaunchState();
    unawaited(_loadConnectHintState());
    unawaited(_restoreHomeTiles());
    _clientExperienceRestore = _restoreClientExperience();
    unawaited(_clientExperienceRestore);
    _initialRuntimeRead = _refreshRuntimeSnapshot();
    unawaited(_refreshMtsBridgeStatus());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final initialAcquisitionUri = widget.initialAcquisitionUri;
      if (initialAcquisitionUri != null) {
        unawaited(_consumeAcquisitionUri(initialAcquisitionUri));
      }
      unawaited(_checkForClientUpdate());
      unawaited(_refreshAccountSummaryAfterFirstSessionLoad());
      unawaited(_loadSystemSurfacePreferences());
      unawaited(_loadWindowsShellPreferences());
    });
  }

  void _onSupportModeChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _disableSupportModeFromBanner() async {
    try {
      await _supportModeController.disable();
    } on Object {
      if (mounted) {
        showPokrovSnack(context,
          'Не удалось сохранить отключение режима поддержки. Повтори.',
          tone: PokrovSnackTone.danger);
      }
    }
  }

  Future<void> _consumeAcquisitionUri(Uri uri) async {
    final renewal = pokrovRenewalCode(uri);
    if (renewal != null) {
      _websiteRenewalCode = renewal;
      if (_subscriptionInfo != null) await _openNativeCheckout();
      return;
    }
    final link = pokrovDeviceLinkId(uri);
    if (link != null) {
      await _openPhoneReview(link);
      return;
    }
    final pairing = PokrovDevicePairingHandoff.tryParse(uri);
    if (pairing != null) {
      await _openDevicePairingUri(pairing);
      return;
    }
    final service = _acquisitionService;
    final handoff = PokrovAcquisitionHandoff.tryParse(
      uri,
      hostPlatform: widget.appContext.hostPlatform,
    );
    if (service == null || handoff == null) {
      if (mounted && _firstSessionCoordinator.rejectInvalidAcquisition()) {
        setState(() {});
      }
      return;
    }
    _pendingAcquisition = handoff;
    await _consumePendingAcquisition();
  }

  Future<void> _consumePendingAcquisition() async {
    final handoff = _pendingAcquisition;
    final service = _acquisitionService;
    if (handoff == null || service == null || !_firstSessionCoordinator.isReady ||
        _accountSessionChanging || _subscriptionInfo == null) {
      return;
    }
    _pendingAcquisition = null;
    if (!_firstSessionCoordinator.beginAcquisition(handoff.handle)) {
      return;
    }
    if (mounted) {
      setState(() {});
    }
    final acquisitionRevision = _accountUiRevision;
    var succeeded = false;
    try {
      await service.consumeAcquisitionHandoff(
        hostPlatform: widget.appContext.hostPlatform,
        handle: handoff.handle,
        purpose: handoff.purpose,
      );
      succeeded = true;
      if (mounted && !_accountSessionChanging && acquisitionRevision == _accountUiRevision) {
        final checkout = _checkoutPage.currentState;
        if (checkout != null && checkout.step == _CheckoutStep.plans && !checkout.busy) {
          unawaited(checkout._refreshPlans());
        } else {
          unawaited(_refreshSubscriptionInfo());
        }
      }
    } catch (_) {
      // Attribution is best-effort and must never block onboarding, access,
      // or normal app use. The server validates expiry, purpose and replay.
    } finally {
      _firstSessionCoordinator.finishAcquisition(succeeded: succeeded);
      if (mounted) {
        setState(() {});
      }
      unawaited(
        _reportEstablishedFirstSession(
          eventName: succeeded
              ? 'acquisition_handoff_received'
              : 'acquisition_handoff_failed',
          stage: 'acquisition_handoff',
          result: succeeded ? 'received' : 'failure',
          errorCode: succeeded ? '' : 'acquisition_handoff_failed',
          retryable: !succeeded,
          includeHome: false,
        ),
      );
    }
  }

  Future<void> _refreshAccountSummaryAfterFirstSessionLoad() async {
    await _firstSessionLoadFuture;
    if (!mounted || !_firstSessionCoordinator.isReady) {
      return;
    }
    _supportOutbox?.setActive(widget.appContext.hostPlatform, _notificationsForeground);
    if (_desktop || _television != null) unawaited(_refreshLocationsCatalog());
    await _refreshAccountSummary();
    await _reportClientOpenOnce();
    await _reportEstablishedFirstSession(includeHome: true);
  }

  Future<void> _openDevicePairingUri(PokrovDevicePairingHandoff pairing) async {
    if (_pairingLinkOpen) return;
    _pairingLinkOpen = true;
    try {
      await _firstSessionLoadFuture;
      if (!mounted) return;
      if (_firstSessionCoordinator.busy) {
        showPokrovSnack(context, 'Дождись завершения входа и открой ссылку ещё раз.');
        return;
      }
      await _showRedeemSheet(
        context,
        hintCode: pairing.code,
        onRedeem: (code) {
          _firstLaunchRestoreCodeController.text = code;
          unawaited(_redeemFirstLaunchRestoreCode());
        },
      );
    } finally {
      _pairingLinkOpen = false;
    }
  }

  Future<void> _refreshAccountSummary({bool showFailure = false, bool afterRecovery = false}) async {
    await _clientExperienceRestore;
    if (!mounted) return;
    final accountRevision = _accountUiRevision;
    final subscriptionSettled = showFailure ? Completer<void>() : null;
    final startedOffline = !_verifiedConnection;
    var subscriptionRequested = false;
    Future<void> refreshSummary() => _accountSessionCoordinator.refreshSummary(
        refreshSubscription: () async {
          subscriptionRequested = true;
          final refreshed =
              await _refreshSubscriptionInfo(showFailure: showFailure);
          if (showFailure &&
              refreshed &&
              mounted &&
              accountRevision == _accountUiRevision) {
            showPokrovSnack(context, 'Данные доступа обновлены',
                tone: PokrovSnackTone.success);
          }
          subscriptionSettled?.complete();
          return refreshed;
        },
        refreshBonus: _loadBonusSummary,
        refreshInbox: _refreshNotifications,
        isActive: () => mounted,
      );
    Future<void> finishSummary() async {
      await refreshSummary();
      // A retry can join the original read while bonus and inbox are still loading.
      final retryAfterConnection = _subscriptionReadFailed && _verifiedConnection &&
          (startedOffline || (afterRecovery && !subscriptionRequested));
      if (((showFailure && !subscriptionRequested) || retryAfterConnection) &&
          mounted &&
          accountRevision == _accountUiRevision &&
          !_accountSessionChanging &&
          !_accountSessionCoordinator.loginRecoveryRequired) {
        await refreshSummary();
      }
      await _connectionManager._refreshSmartAccessLeases();
    }

    final summary = finishSummary();
    // Bonus, inbox and lease refresh still finish in their existing order.
    return subscriptionSettled == null
        ? summary
        : Future.any<void>([subscriptionSettled.future, summary]);
  }

  Future<void> _manualRefreshAccountSummary() async {
    if (_manualAccountRefreshBusy) return;
    // A rapid retry must not leave the previous result over the new one.
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() => _manualAccountRefreshBusy = true);
    try {
      await _refreshAccountSummary(showFailure: true);
    } finally {
      if (mounted) setState(() => _manualAccountRefreshBusy = false);
    }
  }

  Future<void> _restoreClientExperience() async {
    final restoreRevision = _clientExperienceRevision;
    try {
      final restored = await _clientExperienceStore.read();
      if (!mounted || restoreRevision != _clientExperienceRevision) {
        return;
      }
      final savedOwner = restored.notificationCacheOwner;
      final currentOwner = savedOwner.isEmpty
          ? null
          : await _currentNotificationsOwner();
      if (!mounted || restoreRevision != _clientExperienceRevision) return;
      final notificationCacheMatches = savedOwner.isNotEmpty &&
          currentOwner != null && savedOwner == currentOwner;
      final changedOwner = savedOwner.isNotEmpty && currentOwner != null && savedOwner != currentOwner;
      final preferredCode = restored.preferredNodeCode.trim().toLowerCase();
      final preferredVariantId = preferredCode.isEmpty
          ? 'direct'
          : normalizeClientLocationVariantId(restored.preferredVariantId) ??
              'direct';
      final now = DateTime.now().toUtc();
      final maximumTrustedExpiry = now.add(const Duration(hours: 1));
      final restoredQuarantine = <String, DateTime>{};
      for (final entry in restored.automaticNodeQuarantineUntil.entries) {
        final expiresAt = DateTime.tryParse(entry.value)?.toUtc();
        if (expiresAt == null ||
            !expiresAt.isAfter(now) ||
            expiresAt.isAfter(maximumTrustedExpiry)) {
          continue;
        }
        restoredQuarantine[entry.key.trim().toLowerCase()] = expiresAt;
      }
      final restoredSelectedAppIds = restored.selectedAppIds
          .map(
            (identifier) => normalizePokrovSelectedAppIdentifier(
              identifier,
              hostPlatform: widget.appContext.hostPlatform,
            ),
          )
          .whereType<String>()
          .toSet()
          .take(128)
          .toList(growable: false);
      final effectiveState = restored.copyWith(
        favoriteCountryCodes: changedOwner ? const [] : restored.favoriteCountryCodes,
        favoriteNodeCodes: changedOwner ? const [] : restored.favoriteNodeCodes,
        interfaceMode: pokrovPrivateClient ? PokrovInterfaceMode.simple : restored.interfaceMode,
        cachedNotifications: notificationCacheMatches ? restored.cachedNotifications : null,
        notificationsCachedAt: notificationCacheMatches ? restored.notificationsCachedAt : '',
        notificationCacheOwner: notificationCacheMatches ? savedOwner : '',
        preferredNodeCode: preferredCode,
        preferredVariantId: preferredVariantId,
        automaticNodeQuarantineUntil: <String, String>{
          for (final entry in restoredQuarantine.entries)
            entry.key: entry.value.toIso8601String(),
        },
        selectedAppIds: restoredSelectedAppIds,
      );
      setState(() {
        _connectionManager.restoreConnectionPreferences(effectiveState, restoredQuarantine);
        if (_locationsCatalog == null &&
            effectiveState.cachedLocations != null) {
          _locationsCatalog = effectiveState.cachedLocations;
          _locationsUsingCache = true;
        }
        if (_notificationsInbox == null &&
            effectiveState.cachedNotifications != null) {
          _notificationsInbox = effectiveState.cachedNotifications;
          _notificationsUnread =
              effectiveState.cachedNotifications!.unreadCount;
          _notificationsUsingCache = true;
        }
      });
      _recordAndroidSelectedAppCount();
      unawaited(_refreshNotifications());
    } catch (_) {
      // Local convenience state may be missing or unreadable after an update.
      // Keep the safe defaults and let the user choose again in the UI.
    } finally {
      if (mounted) {
        setState(() {
          _connectionManager.markExperienceLoaded();
        });
        widget.shellController?.refresh();
      }
    }
  }

  String? _addPostConnectShortcut(String label, String href) {
    if (_clientExperience.postConnectShortcuts.length >= 6) {
      return 'Можно сохранить не больше 6 ярлыков.';
    }
    final shortcut = PokrovPostConnectShortcut.tryCreate(
      label: label,
      href: href,
    );
    if (shortcut == null) {
      return 'Укажи короткое название и полный адрес https://…';
    }
    if (_clientExperience.postConnectShortcuts.any(
      (item) => item.href == shortcut.href,
    )) {
      return 'Такой адрес уже сохранён.';
    }
    setState(() {
      _clientExperience = _clientExperience.copyWith(
        postConnectShortcuts: <PokrovPostConnectShortcut>[
          ..._clientExperience.postConnectShortcuts,
          shortcut,
        ],
      );
    });
    _queueClientExperienceWrite();
    return null;
  }

  void _removePostConnectShortcut(String id) {
    setState(() {
      _clientExperience = _clientExperience.copyWith(
        postConnectShortcuts: _clientExperience.postConnectShortcuts
            .where((item) => item.id != id)
            .toList(growable: false),
      );
    });
    _queueClientExperienceWrite();
  }

  Future<bool> _openPostConnectShortcut(PokrovPostConnectShortcut shortcut) {
    final stillOwned = _clientExperience.postConnectShortcuts.any(
      (item) => item.id == shortcut.id && item.href == shortcut.href,
    );
    if (!stillOwned) {
      return Future<bool>.value(false);
    }
    return _launchExternalHandoff(shortcut.href);
  }

  Future<void> _favoriteWrites = Future.value();
  int _favoriteVersion = 0;
  bool _readingFavorites = false;
  bool _favoritesInitialized = false;

  void _saveFavorites(List<String> countries, List<String> nodes) {
    if (listEquals(_clientExperience.favoriteCountryCodes, countries) &&
        listEquals(_clientExperience.favoriteNodeCodes, nodes)) return;
    setState(() {
      _clientExperience = _clientExperience.copyWith(
        favoriteCountryCodes: countries, favoriteNodeCodes: nodes,
      );
    });
    _queueClientExperienceWrite();
  }

  Future<void> _readFavorites() async {
    final links = _deviceLinks;
    if (links == null || _readingFavorites || _accountSessionChanging ||
        !_notificationsForeground || !_notificationsSessionReady || pokrovPrivateClient) return;
    final owner = _accountUiRevision;
    final version = _favoriteVersion;
    _readingFavorites = true;
    try {
      await _favoriteWrites;
      if (!mounted || owner != _accountUiRevision || version != _favoriteVersion) return;
      final hasLocal = _clientExperience.favoriteNodeCodes.isNotEmpty || _clientExperience.favoriteCountryCodes.isNotEmpty;
      final savedOwner = _clientExperience.notificationCacheOwner;
      final currentOwner = !_favoritesInitialized && hasLocal ? await _currentNotificationsOwner() : null;
      if (!mounted || owner != _accountUiRevision || version != _favoriteVersion) return;
      final seed = currentOwner != null && (savedOwner.isEmpty || savedOwner == currentOwner);
      final result = await links.favorites(
        initialCountryCodes: seed ? _clientExperience.favoriteCountryCodes : null,
        initialNodeCodes: seed ? _clientExperience.favoriteNodeCodes : null,
      );
      if (!mounted || owner != _accountUiRevision || version != _favoriteVersion) return;
      _favoritesInitialized = result.initialized;
      if (result.initialized) _saveFavorites(result.countryCodes, result.nodeCodes);
    } on Object {
      // Keep the last confirmed list when the app cannot reach the account.
    } finally {
      _readingFavorites = false;
    }
  }

  void _toggleFavoriteLocation(String code, {bool country = false}) {
    if (_accountSessionChanging) return;
    PokrovHaptics.tap();
    final countries = [..._clientExperience.favoriteCountryCodes];
    final nodes = [..._clientExperience.favoriteNodeCodes];
    final list = country ? countries : nodes;
    final selected = !list.remove(code);
    if (selected) {
      if (list.length >= 50) {
        showPokrovSnack(context, 'Сначала убери одну локацию из избранного.');
        return;
      }
      list.insert(0, code);
    }
    _saveFavorites(countries, nodes);
    final links = _deviceLinks;
    if (links == null || pokrovPrivateClient) return;
    final owner = _accountUiRevision;
    final version = ++_favoriteVersion;
    _favoriteWrites = _favoriteWrites.then((_) async {
      if (!mounted || owner != _accountUiRevision) return;
      try {
        final result = await links.favorites(countryCode: country ? code : null,
            nodeCode: country ? null : code, selected: selected);
        if (!mounted || owner != _accountUiRevision || version != _favoriteVersion) return;
        _favoritesInitialized = result.initialized;
        _saveFavorites(result.countryCodes, result.nodeCodes);
      } on Object {
        if (!mounted || owner != _accountUiRevision) return;
        showPokrovSnack(context, 'Не удалось обновить избранное на других устройствах. Проверь интернет.');
        unawaited(_readFavorites());
      }
    });
  }

  void _openLocalDpiControl() {
    PokrovHaptics.tap();
    ui.showPokrovSheet<void>(context, (sheetContext) => ListenableBuilder(
      listenable: _connectionManager,
      builder: (context, _) {
        final selection = _connectionManager._editing;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _LocalDpiCard(preferences: selection.routing, hostPlatform: widget.appContext.hostPlatform,
              routeMode: selection.mode,
              windowsLocalDpiReady: _runtimeSnapshot?.windowsLocalDpiAdmissionVersion == 1,
              onChanged: _setRoutingPreferences),
            if (_settingsPanel(sheet: sheetContext) case final panel?) panel,
          ]),
        );
      },
    ));
  }
  void _openRulesForSelectedApps() {
    unawaited(_connectionManager.setInterfaceMode(PokrovInterfaceMode.advanced));
    setState(() {
      if (_selectedIndex < SeedTab.locations.index) _pageReturnIndex = _selectedIndex;
      _ruleTarget = null;
      _selectedIndex = SeedTab.rules.index;
      _runtimeHeadline =
          'Выбери хотя бы одно приложение в Настройках → «Что идёт через POKROV».';
    });
    showPokrovSnack(
      context,
      'Выбери хотя бы одно приложение в Настройках → «Что идёт через POKROV».',
      tone: PokrovSnackTone.danger,
    );
  }

  Future<void> _restoreHomeTiles() async {
    final saved = await widget.homeTilesStore.read();
    if (!mounted || saved == null) return;
    setState(() => _homeTiles = saved.where(_homeTileIds.contains).toList(growable: false));
  }

  void _setHomeTiles(List<String> tiles) {
    unawaited(widget.homeTilesStore.write(tiles));
    setState(() => _homeTiles = tiles);
  }

  void _closePage() {
    final origin = _pageOrigin;
    _selectTab(SeedTab.values[_pageReturnIndex]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && origin?.context != null && origin!.canRequestFocus) origin.requestFocus();
    });
  }

  void _openRulesPage({_RuleTarget? target}) {
    _ruleTarget = target;
    _selectTab(SeedTab.rules);
  }

  void _selectTab(SeedTab tab) {
    if (pokrovPrivateClient && !pokrovPrivateTools &&
        tab != SeedTab.protection && tab != SeedTab.locations) return;
    setState(() {
      if (tab != SeedTab.protection && _trialReminderDismissed) _firstTrialConnection = false;
      if (tab.index >= SeedTab.locations.index && _selectedIndex < SeedTab.locations.index) {
        _pageReturnIndex = _selectedIndex;
        if (_desktop) _pageOrigin = FocusManager.instance.primaryFocus;
      }
      _selectedIndex = tab.index;
    });
    if (tab == SeedTab.locations) {
      unawaited(_readFavorites());
      unawaited(_refreshMtsBridgeStatus());
      unawaited(_prepareLocationsTransportCatalog());
      unawaited(_refreshLocationsCatalog());
    }
    if (tab == SeedTab.access && widget.bootstrapper != null) {
      unawaited(_refreshAccountSummary());
    }
  }

  Future<void> _prepareLocationsTransportCatalog() async {
    await _clientExperienceRestore;
    if (mounted) await _connectionManager.prepareLocationsTransportCatalog();
  }

  Future<void> _refreshLocationsCatalog({bool measureDevice = false, bool forceTransportCatalog = false}) async {
    final service = _clientDataService;
    if (!mounted || service == null || _locationsCatalogBusy || _accountSessionChanging) {
      return;
    }
    final accountRevision = _accountUiRevision;
    final startedOffline = !_verifiedConnection;
    bool current() => mounted && accountRevision == _accountUiRevision;
    setState(() {
      _locationsRequestRevision = accountRevision;
      _locationsCatalogError = null;
    });
    try {
      final transportsRefreshed = !forceTransportCatalog ||
          await _connectionManager.refreshTransportCatalog(force: true);
      final serverCatalog = await service.fetchLocationsCatalog(
        hostPlatform: widget.appContext.hostPlatform,
      ).timeout(widget.runtimeActionTimeout);
      if (!current()) return;
      // City probe targets are direct Node addresses. A selected or running
      // bridge must keep those targets unopened, including an explicit refresh.
      final bridgeSelected =
          (_connectionManager.transportCatalog?.candidates.any((candidate) =>
                  candidate.candidateRef == _clientExperience.preferredCandidateRef && candidate.bridgeId != null) ?? false) ||
          (_runtimeSnapshot?.phase == RuntimePhase.running && _connectionManager.materialCandidate?.bridgeId != null) ||
          (normalizeClientLocationVariantId(_preferredVariantId) ?? 'direct') !=
              'direct' ||
          (_runtimeSnapshot?.phase == RuntimePhase.running &&
              (normalizeClientLocationVariantId(_activeVariantId) ?? 'direct') !=
                  'direct') ||
          serverCatalog.transportProfile == 'ru_bridge_relay';
      final measurements = measureDevice && !bridgeSelected
          ? await (widget.nodeLatencyProbe ?? measurePokrovNodeLatencies)(
              widget.appContext.hostPlatform,
              pokrovLocationLatencyTargets(serverCatalog),
            ).timeout(widget.runtimeActionTimeout)
          : const <String, int>{};
      final catalog = applyPokrovDeviceLatencies(
        serverCatalog,
        measurements,
      );
      if (!current()) return;
      setState(() {
        _locationsCatalog = catalog;
        _locationsCatalogError = transportsRefreshed ? null
            : 'Страны обновлены, но список соединений не обновился. Попробуй ещё раз.';
        _locationsUsingCache = false;
        _clientExperience = _clientExperience.copyWith(
          cachedLocations: catalog,
          locationsCachedAt: DateTime.now().toUtc().toIso8601String(),
        );
      });
      _queueClientExperienceWrite();
    } on Object catch (error) {
      if (!current()) return;
      setState(() {
        _locationsCatalogError = error is BootstrapFailure ? error.message
            : _locationsCatalog == null ? 'Не удалось загрузить страны. Проверь соединение и обнови список.'
            : 'Не удалось обновить список стран. Показываем сохранённые данные.';
        _locationsUsingCache = _locationsCatalog != null;
      });
    } finally {
      if (current()) {
        setState(() => _locationsRequestRevision = null);
        if (startedOffline && _verifiedConnection && _locationsCatalogError != null &&
            !_accountSessionCoordinator.loginRecoveryRequired) {
          unawaited(_refreshLocationsCatalog());
        }
      }
    }
  }

  // The account clock starts when the server sees traffic. A verified tunnel
  // can precede that observation, so never invent an expiry on the device.
  void _checkTrialActivation([int attempt = 0]) {
    _trialActivationCheck?.cancel();
    const waits = [1, 3, 8, 15, 30];
    final revision = _accountUiRevision;
    _trialActivationCheck = Timer(Duration(seconds: waits[attempt]), () async {
      if (!mounted || revision != _accountUiRevision || !_verifiedConnection || !_notificationsForeground) return;
      final read = await _refreshSubscriptionInfo();
      if (!mounted || revision != _accountUiRevision || !_verifiedConnection || _trialReminderDismissed) return;
      if ((!read || _subscriptionInfo?.awaitingFirstConnection == true) && attempt + 1 < waits.length) {
        _checkTrialActivation(attempt + 1);
      }
    });
  }

  Widget? _trialReminder() {
    final info = _subscriptionInfo;
    if (!_firstTrialConnection || _trialReminderDismissed || !_verifiedConnection ||
        _accountSessionCoordinator.loginRecoveryRequired || _subscriptionReadFailed ||
        info == null || info.awaitingFirstConnection ||
        !const {'trialPremium', 'bonusPremium'}.contains(info.lane)) return null;
    final end = DateTime.tryParse(info.expiresAt);
    if (end == null || !end.isAfter(DateTime.now().add(const Duration(days: 1)))) return null;
    return _TrialReminderCard(expiry: _formatClientDate(info.expiresAt), onEnable: _requestTrialReminder,
        onLater: () => setState(() => _trialReminderDismissed = true));
  }

  Future<bool> _refreshSubscriptionInfo({bool showFailure = false}) async {
    final accountRevision = _accountUiRevision;
    final service = _clientDataService;
    if (service == null || _accountSessionChanging) {
      return false;
    }
    final observability = widget.observability;
    observability?.recordAuthRequestStarted();
    observability?.recordEntitlementRefreshStarted();
    try {
      final info = await service.fetchClientSubscription(
        hostPlatform: widget.appContext.hostPlatform,
      );
      observability?.recordAuthRequestFinished();
      observability?.recordEntitlementRefreshFinished();
      if (!mounted || accountRevision != _accountUiRevision) {
        return false;
      }
      setState(() {
        _subscriptionInfo = info;
        if (info.awaitingFirstConnection) _firstTrialConnection = true;
        _subscriptionReadFailed = false;
        _notificationsSessionReady = true;
        if (info.telegramLinked) {
          _telegramLinkVerificationPending = false;
          _telegramBonusStatus = info.telegramUsername.trim().isEmpty
              ? 'Telegram привязан'
              : '@${info.telegramUsername.trim()}';
          _telegramBonusError = null;
        }
      });
      unawaited(_consumePendingAcquisition());
      unawaited(_consumePushTarget());
      unawaited(_readFavorites());
      unawaited(_syncPushRegistration());
      _supportOutbox?.setActive(widget.appContext.hostPlatform, _notificationsForeground);
      _scheduleNotificationsRefresh();
      if (info.lane == 'expiredOrBlocked') {
        await _connectionManager.denyAccess();
      }
      return true;
    } on Object catch (error) {
      if (!mounted || accountRevision != _accountUiRevision) return false;
      setState(() => _subscriptionReadFailed = true);
      final authCode = switch (error) {
        BootstrapFailure failure
            when failure.operationalErrorCode == 'API-004' =>
          'AUTH-002',
        BootstrapFailure failure
            when failure.operationalErrorCode == 'API-005' =>
          'AUTH-005',
        BootstrapFailure failure => failure.operationalErrorCode,
        _ => 'API-002',
      };
      final failure = error is BootstrapFailure ? error : null;
      _stopNotificationsOnSessionFailure(error);
      observability?.recordAuthRequestFinished(errorCode: authCode, failure: failure);
      observability?.recordEntitlementRefreshFinished(
        errorCode: authCode,
        failure: failure,
      );
      _reportAccountActionFailure('subscription_refresh_failed', failure);
      if (mounted && showFailure) {
        showPokrovSnack(
          context,
          failure?.message ?? 'Не удалось обновить подписку. Проверь соединение и повтори.',
          tone: PokrovSnackTone.danger,
        );
      }
      return false;
    } finally {
      if (mounted && accountRevision == _accountUiRevision &&
          !_accountSessionCoordinator.loginRecoveryRequired &&
          (_checkoutRestoredFor != accountRevision || _websiteRenewalCode != null)) {
        _checkoutRestoredFor = accountRevision;
        unawaited(_openNativeCheckout(restore: true));
      }
    }
  }

  void _scheduleNotificationsRefresh() {
    _notificationsRefreshTimer?.cancel();
    _notificationsRefreshTimer = null;
    if (!mounted || !_canPollNotices || !_notificationsSessionReady ||
        !_firstSessionCoordinator.isReady || _clientDataService == null) {
      return;
    }
    _notificationsRefreshTimer = Timer(const Duration(seconds: 60), () {
      _notificationsRefreshTimer = null;
      if (_verifiedConnection && _subscriptionInfo?.awaitingFirstConnection == true) {
        unawaited(_refreshSubscriptionInfo());
      }
      unawaited(_readFavorites());
      unawaited(_syncPushRegistration());
      unawaited(_refreshNotifications());
    });
  }

  Future<void> _syncPushRegistration() =>
      _pushSyncing ??= _registerPushWhenEnabled().whenComplete(() => _pushSyncing = null);

  Future<void> _registerPushWhenEnabled() async {
    final service = _clientDataService;
    if (!_hasPushBridge || !_notificationsSessionReady || !_notificationsForeground ||
        service == null) return;
    final accountRevision = _accountUiRevision;
    try {
      final settings = await _pushChannel.invokeMapMethod<String, Object?>('status');
      if (!mounted || accountRevision != _accountUiRevision) return;
      final available = settings?['available'] == true;
      final enabled = settings?['enabled'] == true;
      final canEnable = available && !enabled;
      if (_canEnablePush != canEnable) setState(() => _canEnablePush = canEnable);
      if (!available || !enabled) {
        _pushRegistration = null;
        return;
      }
      final registration = await _pushChannel
          .invokeMapMethod<String, String>('registration')
          .timeout(const Duration(seconds: 10));
      if (!mounted || accountRevision != _accountUiRevision || !_notificationsForeground) return;
      final token = registration?['token'];
      final provider = registration?['provider'];
      if (token == null || provider == null) return;
      final value = (token: token, provider: provider, nodeCode: _pushNodeCode);
      if (value == _pushRegistration) return;
      final result = await service.registerClientPushToken(
        hostPlatform: widget.appContext.hostPlatform,
        token: token,
        provider: provider,
        nodeCode: value.nodeCode,
      );
      if (result.ok && accountRevision == _accountUiRevision) _pushRegistration = value;
    } on Object {
      // Registration is retried on resume and with the next inbox refresh.
    }
  }

  void _recordNotice(String id, String action, String surface) {
    final service = _clientDataService;
    if (service == null || id.isEmpty || pokrovPrivateClient) return;
    unawaited(Future.sync(() => service.recordNoticeReaction(
      widget.appContext.hostPlatform, id, action, surface,
    )).catchError((Object _) {}));
  }

  Future<void> _notifyDesktop(ClientNotificationInbox inbox, Set<String> previous) async {
    final revision = _accountUiRevision;
    final now = DateTime.now().toUtc();
    _desktopNotices.removeWhere((id, _) => !inbox.items.any((item) => item.id == id));
    for (final item in inbox.items) {
      if (!mounted || revision != _accountUiRevision) return;
      if (item.read || !item.push || previous.contains(item.id) || _desktopNotices.containsKey(item.id)) continue;
      final at = DateTime.tryParse(item.createdAt);
      if (at == null || now.difference(at) > const Duration(days: 1) || at.isAfter(now)) continue;
      _desktopNotices[item.id] = item;
      try {
        await _pushChannel.invokeMethod<void>('show', {
          'id': item.id, 'title': item.title, 'body': item.body, 'urgent': item.urgent,
        });
        // Windows 11 can keep the notification in the center without a balloon-show callback.
        if (mounted && revision == _accountUiRevision) _recordNotice(item.id, 'received', widget.appContext.hostPlatform.name);
      } on MissingPluginException {
        return;
      } on PlatformException {
        _desktopNotices.remove(item.id);
      }
    }
  }

  Future<void> _consumePushTarget() async {
    if (!_hasPushBridge || !_notificationsSessionReady || !_notificationsForeground) return;
    final accountRevision = _accountUiRevision;
    try {
      final target = await _pushChannel.invokeMapMethod<String, String>('takeTarget');
      if (!mounted || accountRevision != _accountUiRevision) return;
      if (target != null) {
        _recordNotice(target['id'] ?? '', 'opened', 'android');
        final id = target['id'] ?? '';
        if (id.startsWith('support.reply.')) {
          await _refreshNotifications();
          if (!mounted || accountRevision != _accountUiRevision) return;
          final item = _notificationsInbox?.items.where((i) => i.id == id).firstOrNull;
          if (item != null) {
            _openNoticeItem(item);
          } else {
            _openTicketHistory();
          }
        } else {
          _openNoticeTarget(target['target'] ?? 'inbox', noticeId: id);
        }
      }
      final received = await _pushChannel.invokeListMethod<String>('received');
      if (!mounted || accountRevision != _accountUiRevision) return;
      for (final id in received ?? const <String>[]) {
        _recordNotice(id, 'received', 'android');
      }
    } on MissingPluginException {
      return;
    }
  }

  void _openNoticeItem(ClientNotificationItem item) {
    if (item.kind == 'support' && item.ctaHref != null) {
      _showSeedHandoff('support-reply', item.ctaHref.toString());
    } else {
      _openNoticeTarget(item.action.isEmpty ? 'inbox' : item.action, noticeId: item.id);
    }
  }

  void _openNoticeTarget(String target, {String noticeId = ''}) {
    switch (target) {
      case 'checkout':
        unawaited(_resumeNoticeCheckout());
      case 'renew':
        unawaited(_openRenewalNotice(noticeId));
      case 'return':
      case 'survey':
        unawaited(_openReturnOffer());
      case 'support':
        _openTicketHistory();
      case 'bonus':
        _selectTab(SeedTab.access);
        _openRewards();
      case 'requests':
        unawaited(_openCabinetWithHandoff('/subscription/'));
      case 'programs':
        unawaited(_openCabinetWithHandoff('/programs/#competitor_switch'));
      case 'reminders':
        unawaited(_openReminderPreferences());
      case 'servers':
        _selectTab(SeedTab.locations);
      case 'update':
        unawaited(_checkForClientUpdate(forcePrompt: true));
      case 'inbox':
        unawaited(_openNotificationsInbox());
    }
  }

  Widget? _homeNoticeBanner() {
    if (pokrovPrivateClient || _notificationsUsingCache) return null;
    final item = _notificationsInbox?.items
        .where((item) => item.banner && !item.read && !_hiddenNoticeBanners.contains(item.id))
        .firstOrNull;
    if (item == null) return null;
    if (!_shownBanners.contains(item.id)) {
      final revision = _accountUiRevision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && revision == _accountUiRevision && _notificationsForeground &&
            _selectedIndex == SeedTab.protection.index && !_hiddenNoticeBanners.contains(item.id) &&
            _shownBanners.add(item.id)) {
          _recordNotice(item.id, 'shown', 'banner');
        }
      });
    }
    return _HomeNoticeBanner(
      item: item,
      onOpen: () {
        _recordNotice(item.id, 'opened', 'banner');
        _openNoticeItem(item);
      },
      onDismiss: () {
        setState(() => _hiddenNoticeBanners.add(item.id));
        unawaited(_clientDataService?.markClientNotificationsRead(
          hostPlatform: widget.appContext.hostPlatform, ids: [item.id],
        ).catchError((Object _) => false));
      },
    );
  }

  void _stopNotificationsOnSessionFailure(Object error) {
    if (_accountSessionCoordinator.recordSessionFailure(error)) {
      // A rejected login does not revoke the paid profile already accepted by
      // the node. Only a confirmed entitlement denial stops that tunnel.
      if (mounted) setState(() {});
    }
    if (error is BootstrapFailure &&
        (error.statusCode == 401 || error.statusCode == 403)) {
      _notificationsSessionReady = false;
      _notificationsRefreshTimer?.cancel();
      _notificationsRefreshTimer = null;
    }
  }

  Future<String?> _currentNotificationsOwner() async {
    final bootstrapper = widget.bootstrapper;
    if (bootstrapper is! AppFirstRuntimeBootstrapper) return null;
    try {
      return await bootstrapper.notificationCacheOwner(
        hostPlatform: widget.appContext.hostPlatform,
      ).timeout(const Duration(seconds: 2));
    } on Object {
      return null;
    }
  }

  Future<void> _refreshNotifications() {
    if (pokrovPrivateClient) return Future<void>.value();
    final current = _notificationsRequest;
    if (current != null) return current;
    late final Future<void> request;
    request = _loadNotifications().whenComplete(() {
      if (identical(_notificationsRequest, request)) {
        _notificationsRequest = null;
      }
    });
    return _notificationsRequest = request;
  }

  Future<void> _loadNotifications() async {
    final accountRevision = _accountUiRevision;
    final service = _clientDataService;
    if (service == null ||
        _accountSessionChanging ||
        _notificationsBusy ||
        !_canPollNotices ||
        !_firstSessionCoordinator.isReady) {
      return;
    }
    if (mounted) {
      setState(() {
        _notificationsBusy = true;
      });
    }
    _notificationsRefreshTimer?.cancel();
    _notificationsRefreshTimer = null;
    try {
      final ownerBefore = await _currentNotificationsOwner();
      if (!mounted || accountRevision != _accountUiRevision) return;
      final inbox = await service.fetchClientNotifications(
        hostPlatform: widget.appContext.hostPlatform,
      );
      final ownerAfter = await _currentNotificationsOwner();
      if (mounted && accountRevision == _accountUiRevision) _retrySupportDelivery();
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      if (ownerBefore != null && ownerBefore != ownerAfter) {
        throw const BootstrapFailure('Сессия изменилась. Повтори вход.',
            code: 'session_changed');
      }
      if (_desktopSystemNotices && _canPollNotices) {
        final previous = _notificationsInbox?.items.where((item) => item.push).map((item) => item.id).toSet();
        unawaited(_notifyDesktop(inbox, previous ?? const <String>{}));
      }
      setState(() {
        _notificationsInbox = inbox;
        _notificationsSessionReady = true;
        _notificationsUnread = inbox.unreadCount;
        _notificationsUsingCache = false;
        _clientExperience = _clientExperience.copyWith(
          cachedNotifications: ownerAfter == null ? null : inbox,
          notificationsCachedAt: DateTime.now().toUtc().toIso8601String(),
          notificationCacheOwner: ownerAfter ?? '',
        );
      });
      _queueClientExperienceWrite();
    } on Object catch (error) {
      if (accountRevision != _accountUiRevision) return;
      _stopNotificationsOnSessionFailure(error);
      // Notifications are best-effort; keep the last known inbox.
      if (mounted) {
        setState(() {
          _notificationsUsingCache = true;
        });
      }
    } finally {
      if (mounted && accountRevision == _accountUiRevision) {
        setState(() {
          _notificationsBusy = false;
        });
        _scheduleNotificationsRefresh();
      }
    }
  }

  void _markNotificationsRead() {
    final inbox = _notificationsInbox;
    final unreadIds = inbox?.items
            .where((item) => !item.read)
            .map((item) => item.id)
            .where((id) => id.trim().isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    if (_notificationsUnread > 0) {
      setState(() {
        _notificationsUnread = 0;
        if (inbox != null) {
          final updated = ClientNotificationInbox(
            items: inbox.items
                .map(
                  (item) => ClientNotificationItem(
                    id: item.id,
                    kind: item.kind,
                    title: item.title,
                    body: item.body,
                    createdAt: item.createdAt,
                    ctaLabel: item.ctaLabel,
                    ctaHref: item.ctaHref,
                    read: true,
                    banner: item.banner,
                    push: item.push,
                    urgent: item.urgent,
                    action: item.action,
                  ),
                )
                .toList(growable: false),
            nextCursor: inbox.nextCursor,
            unreadCount: 0,
          );
          _notificationsInbox = updated;
          _clientExperience = _clientExperience.copyWith(
            cachedNotifications: updated,
          );
        }
      });
      _queueClientExperienceWrite();
    }
    final service = _clientDataService;
    if (service == null || unreadIds.isEmpty) {
      return;
    }
    unawaited(
      service
          .markClientNotificationsRead(
            hostPlatform: widget.appContext.hostPlatform,
            ids: unreadIds,
          )
          .catchError((Object _) => false),
    );
  }

  Future<void> _openNotificationsInbox() async {
    if (_notificationsInboxOpen) return;
    _notificationsInboxOpen = true;
    final accountRevision = _accountUiRevision;
    try {
      await _refreshNotifications();
      if (!mounted || !_notificationsForeground ||
          accountRevision != _accountUiRevision) return;
      _markNotificationsRead();
      await _showNotificationsSheet(
        context,
        notifications:
            _notificationsInbox?.items ?? const <ClientNotificationItem>[],
        usingCache: _notificationsUsingCache,
        cachedAt: _clientExperience.notificationsCachedAt,
        onRefresh: _refreshNotifications,
        onDismiss: _dismissNotifications,
        onOpenHandoff: _showSeedHandoff,
        onOpenAction: _openNoticeTarget,
        onEnablePush: _canEnablePush ? () => unawaited(_pushChannel.invokeMethod<void>('enable')) : null,
      );
    } finally {
      if (accountRevision == _accountUiRevision) {
        _notificationsInboxOpen = false;
      }
    }
  }

  Future<bool> _dismissNotifications(List<String> ids) async {
    final accountRevision = _accountUiRevision;
    final normalizedIds = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (normalizedIds.isEmpty) {
      return true;
    }
    final service = _clientDataService;
    if (service == null) {
      return false;
    }
    try {
      final ok = await service.dismissClientNotifications(
        hostPlatform: widget.appContext.hostPlatform,
        ids: normalizedIds,
      );
      if (!ok || !mounted || accountRevision != _accountUiRevision) {
        return false;
      }
      final inbox = _notificationsInbox;
      final remaining = inbox?.items
              .where((item) => !normalizedIds.contains(item.id))
              .toList(growable: false) ??
          const <ClientNotificationItem>[];
      final updated = ClientNotificationInbox(
        items: remaining,
        nextCursor: inbox?.nextCursor ?? '',
        unreadCount: remaining.where((item) => !item.read).length,
      );
      setState(() {
        _notificationsInbox = updated;
        _notificationsUnread = updated.unreadCount;
        _notificationsUsingCache = false;
        _clientExperience = _clientExperience.copyWith(
          cachedNotifications: updated,
          notificationsCachedAt: DateTime.now().toUtc().toIso8601String(),
        );
      });
      _queueClientExperienceWrite();
      return true;
    } on Object {
      return false;
    }
  }

  Future<ClientDeviceList> _fetchClientDevices() async {
    final service = _clientDataService;
    if (service == null) {
      return const ClientDeviceList(items: <ClientDeviceInfo>[]);
    }
    final subscription = _subscriptionInfo;
    final list = await service.fetchClientDevices(
      hostPlatform: widget.appContext.hostPlatform,
    );
    if (mounted && !_accountSessionChanging && identical(subscription, _subscriptionInfo)
        && _devicesUsage != list.usage) {
      setState(() => _devicesUsage = list.usage);
    }
    return list;
  }

  Future<ClientDeviceConfirmation?> _revokeClientDevice(ClientDeviceInfo device, {
    String? confirmationId,
    String? code,
  }) async {
    final service = _clientDataService;
    if (service == null) {
      throw const BootstrapFailure('Список устройств недоступен.');
    }
    return service.revokeClientDevice(
      hostPlatform: widget.appContext.hostPlatform,
      device: device,
      confirmationId: confirmationId,
      code: code,
    );
  }

  Future<ClientDevicePairingCode> _issueDevicePairingCode() async {
    final service = _clientDataService;
    if (service == null) {
      throw const BootstrapFailure(
        'Коды устройств недоступны в этой сборке.',
      );
    }
    return service.issueDevicePairingCode(
      hostPlatform: widget.appContext.hostPlatform,
    );
  }

  Future<bool> _cancelDevicePairingCode(String pairingId) async {
    final service = _clientDataService;
    if (service == null) {
      return false;
    }
    return service.cancelDevicePairingCode(
      hostPlatform: widget.appContext.hostPlatform,
      pairingId: pairingId,
    );
  }

  @override
  void dispose() {
    _rewards.dispose();
    _supportOutbox?.setActive(widget.appContext.hostPlatform, false);
    _allCountriesButton.dispose();
    _trialActivationCheck?.cancel();
    if (_hasPushBridge || _desktopSystemNotices) _pushChannel.setMethodCallHandler(null);
    _notificationsRefreshTimer?.cancel();
    _notificationsRefreshTimer = null;
    _connectionManager.removeListener(_onConnectionChanged);
    _connectionSpeed.dispose();
    _connectionManager.dispose();
    unawaited(_acquisitionUriSubscription?.cancel());
    _acquisitionUriSubscription = null;
    WidgetsBinding.instance.removeObserver(this);
    _supportModeController.removeListener(_onSupportModeChanged);
    if (_ownsSupportModeController) {
      _supportModeController.dispose();
    }
    widget.shellController?._detach();
    _firstLaunchRestoreCodeController.dispose();
    final observability = widget.observability;
    if (observability != null) {
      unawaited(observability.markCleanExit());
      unawaited(observability.flush());
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _notificationsForeground = state == AppLifecycleState.resumed;
    _supportOutbox?.setActive(widget.appContext.hostPlatform, _notificationsForeground && _firstSessionCoordinator.isReady);
    _scheduleNotificationsRefresh();
    if (state == AppLifecycleState.detached) {
      final observability = widget.observability;
      if (observability != null) {
        unawaited(observability.markCleanExit());
        unawaited(observability.flush());
      }
      return;
    }
    if (state == AppLifecycleState.resumed) {
      unawaited(_consumePushTarget());
      unawaited(_syncPushRegistration());
      unawaited(_resumeConnectionDiagnostics());
      unawaited(_refreshMtsBridgeStatus());
      unawaited(_resumeRuntimeAndTrustedWifiChecks());
      unawaited(_checkForClientUpdate());
      if (_telegramLinkVerificationPending) {
        unawaited(_verifyTelegramLinkAfterHandoff());
        unawaited(_refreshNotifications());
      } else if (_firstSessionCoordinator.isReady) {
        // A browser/cabinet visit may change access on the server. Refresh the
        // existing account on return without changing the selected tab or
        // treating the browser return itself as payment confirmation.
        unawaited(_refreshAccountSummary());
      }
    }
  }

  Future<bool> _requestCurrentWifiPermission() {
    final requester = widget.wifiPermissionRequester;
    if (requester != null) {
      return requester();
    }
    return requestPokrovWifiPermission(widget.appContext.hostPlatform);
  }

  Future<bool> _openSystemVpnSettings() {
    final launcher = widget.vpnSettingsLauncher;
    if (launcher != null) {
      return launcher();
    }
    return openPokrovVpnSettings(widget.appContext.hostPlatform);
  }

  Future<void> _loadSystemSurfacePreferences() async {
    final preferences = await readPokrovSystemSurfacePreferences(
      widget.appContext.hostPlatform,
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _systemSurfacePreferences = preferences;
    });
  }

  Future<bool> _updateSystemSurfacePreferences(
    PokrovSystemSurfacePreferences preferences,
  ) async {
    final saved = await updatePokrovSystemSurfacePreferences(
      widget.appContext.hostPlatform,
      preferences,
    );
    if (saved == null || !mounted) {
      return false;
    }
    setState(() {
      _systemSurfacePreferences = saved;
    });
    return true;
  }

  Future<void> _loadWindowsShellPreferences() async {
    if (widget.appContext.hostPlatform != HostPlatform.windows) {
      return;
    }
    final reader = widget.windowsShellPreferencesReader;
    final preferences = reader != null
        ? await reader()
        : await readPokrovWindowsShellPreferences(
            widget.appContext.hostPlatform,
          );
    if (!mounted) {
      return;
    }
    setState(() {
      _windowsShellPreferences = preferences;
    });
  }

  Future<bool> _updateWindowsShellPreferences(
    PokrovWindowsShellPreferences preferences,
  ) async {
    final updater = widget.windowsShellPreferencesUpdater;
    final saved = updater != null
        ? await updater(preferences)
        : await updatePokrovWindowsShellPreferences(
            widget.appContext.hostPlatform,
            preferences,
          );
    if (saved == null || !mounted) {
      return false;
    }
    setState(() {
      _windowsShellPreferences = saved;
    });
    return true;
  }

  Future<bool> _launchExternalHandoff(Uri uri) {
    final launcher = widget.handoffLauncher ??
        (Uri target) => launchUrl(target, mode: LaunchMode.externalApplication);
    return launcher(uri);
  }

  Future<bool> _launchWebHandoff(Uri uri, {String title = 'POKROV'}) async {
    final injected = widget.handoffLauncher;
    if (injected != null) {
      return injected(uri);
    }
    final isWeb = uri.scheme.toLowerCase() == 'https' ||
        uri.scheme.toLowerCase() == 'http';
    if (isWeb &&
        widget.appContext.hostPlatform == HostPlatform.android &&
        await openPokrovInAppWebSurface(
          widget.appContext.hostPlatform,
          uri,
          title: title,
        )) {
      return true;
    }
    final mode = isWeb &&
            (widget.appContext.hostPlatform == HostPlatform.android ||
                widget.appContext.hostPlatform == HostPlatform.ios)
        ? LaunchMode.inAppBrowserView
        : LaunchMode.externalApplication;
    return launchUrl(uri, mode: mode);
  }

  Future<void> _openDevicePairingBot() async {
    final configured = widget.appContext.mainBotUsername
        .trim()
        .replaceFirst(RegExp(r'^@+'), '');
    final username = RegExp(r'^[A-Za-z0-9_]{5,64}$').hasMatch(configured)
        ? configured
        : 'pokrov_vpnbot';
    final nativeUri = Uri(
      scheme: 'tg',
      host: 'resolve',
      queryParameters: <String, String>{
        'domain': username,
        'start': 'pair_device',
      },
    );
    if (await _launchExternalHandoff(nativeUri)) {
      return;
    }
    final webUri = Uri.https(
      't.me',
      '/$username',
      const <String, String>{'start': 'pair_device'},
    );
    final opened = await _launchExternalHandoff(webUri);
    if (!mounted || opened) {
      return;
    }
    showPokrovSnack(
      context,
      'Не удалось открыть бота. Найди @$username в Telegram.',
      tone: PokrovSnackTone.danger,
    );
  }

  Future<void> _checkForClientUpdate({bool forcePrompt = false}) async {
    if (pokrovPrivateClient) return;
    final releaseActions = _releaseActionService;
    if (releaseActions == null) {
      return;
    }
    await _clientUpdateCoordinator.checkAndPresent(
      loadMetadata: () async {
        final metadata = await releaseActions.fetchClientApps(
          hostPlatform: widget.appContext.hostPlatform,
          currentVersion: pokrovClientVersion,
          channel: 'stable',
        );
        if (mounted) {
          _appShareUpdate = metadata.updateFor(widget.appContext.hostPlatform);
        }
        return metadata;
      },
      hostPlatform: widget.appContext.hostPlatform,
      isActive: () => mounted,
      forcePrompt: forcePrompt,
      onNoUpdate: forcePrompt
          ? () => showPokrovSnack(context, 'Доступных обновлений нет.')
          : null,
      onUpdateAvailable: () {
        unawaited(_reportClientLifecycle('update_available'));
      },
      presentUpdate: (update) {
        if (!mounted) {
          return Future<void>.value();
        }
        if (_television != null) {
          return _tvConfirm(context, title: 'Есть обновление POKROV',
            message: 'Можно установить новую версию сейчас или вернуться к этому в разделе «Помощь».',
            action: 'Обновить', dismiss: 'Позже').then((confirmed) {
            if (confirmed && mounted) unawaited(_openClientUpdateDownload(update));
          });
        }
        return showPokrovClientUpdatePrompt(
          context: context,
          update: update,
          sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
          onUpdate: () => unawaited(_openClientUpdateDownload(update)),
        );
      },
      onFailure: (_, __) {
        widget.observability?.recordUpdateCheckFailed();
        if (forcePrompt && mounted) {
          showPokrovSnack(context,
            'Не удалось проверить обновление. Проверь сеть и повтори.',
            tone: PokrovSnackTone.danger);
        }
        unawaited(
          _reportClientLifecycle(
            'failed',
            errorCode: 'update_check_failed',
            retryable: true,
          ),
        );
        // Update checks are advisory; never block the app on startup.
      },
    );
  }

  Future<void> _shareApp() async {
    if (_appShareBusy) return;
    setState(() => _appShareBusy = true);
    var status = 'failed';
    try {
      status = switch (widget.appContext.hostPlatform) {
        HostPlatform.android => await shareInstalledPokrovApp(),
        HostPlatform.windows =>
          await saveVerifiedPokrovWindowsInstaller(_appShareUpdate),
        _ => 'unsupported',
      };
    } on Object {
      status = 'failed';
    } finally {
      if (mounted) setState(() => _appShareBusy = false);
    }
    if (!mounted || status == 'cancelled') return;
    final message = switch (status) {
      'chooser_opened' => 'Выбери, как отправить установщик.',
      'saved' => 'Установщик сохранён. Передай этот файл другу.',
      'unavailable' =>
        'Не удалось проверить установщик. Проверь интернет и открой POKROV снова.',
      'invalid' => 'Файл не совпадает с официальным установщиком POKROV.',
      'unsupported' => 'Передача файла приложения в этой сборке недоступна.',
      _ => 'Не удалось подготовить файл приложения.',
    };
    showPokrovSnack(
      context,
      message,
      tone: status == 'saved'
          ? PokrovSnackTone.success
          : status == 'failed' || status == 'invalid'
              ? PokrovSnackTone.danger
              : PokrovSnackTone.info,
    );
  }

  Future<void> _openClientUpdateDownload(ClientAppUpdateInfo update) async {
    final uri = update.trustedHandoffUri;
    if (uri == null) {
      widget.observability?.recordUpdateCheckFailed();
      if (mounted) {
        showPokrovSnack(
          context,
          'Ссылка обновления отклонена. Попробуй позже.',
          tone: PokrovSnackTone.danger,
        );
      }
      return;
    }
    final updateChannel = widget.appContext.hostPlatform == HostPlatform.windows
        ? PokrovOperationalUpdateChannel.windows
        : PokrovOperationalUpdateChannel.direct;
    widget.observability?.recordUpdateInstallStarted(
      channel: updateChannel,
    );
    if (widget.appContext.hostPlatform == HostPlatform.android) {
      unawaited(_reportClientLifecycle('update_download_started'));
      final installer = widget.clientUpdateInstaller ??
          (ClientAppUpdateInfo value) => installPokrovClientUpdate(
                widget.appContext.hostPlatform,
                value,
              );
      final progressReader = widget.clientUpdateProgressReader ??
          (widget.clientUpdateInstaller == null
              ? () => readPokrovClientUpdateProgress(
                    widget.appContext.hostPlatform,
                  )
              : null);
      final progress = ValueNotifier<PokrovClientUpdateProgress>(
        PokrovClientUpdateProgress(
          phase: PokrovClientUpdateProgressPhase.preparing,
          downloadedBytes: 0,
          totalBytes: update.size,
        ),
      );
      var progressReadInFlight = false;
      var progressDisposed = false;
      Future<void> refreshProgress() async {
        if (progressReader == null ||
            progressReadInFlight ||
            progressDisposed) {
          return;
        }
        progressReadInFlight = true;
        try {
          final next = await progressReader();
          if (!progressDisposed) {
            progress.value = next;
          }
        } on Object {
          // Download completion still owns the final success or failure.
        } finally {
          progressReadInFlight = false;
        }
      }

      BuildContext? progressContext;
      final progressClosed = showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          progressContext = dialogContext;
          return PokrovClientUpdateProgressDialog(
            progress: progress,
          );
        },
      );
      await Future<void>.delayed(Duration.zero);
      unawaited(refreshProgress());
      final progressTimer = progressReader == null
          ? null
          : Timer.periodic(
              const Duration(milliseconds: 250),
              (_) => unawaited(refreshProgress()),
            );
      PokrovClientUpdateInstallStatus status;
      try {
        status = await installer(update);
      } on Object {
        status = PokrovClientUpdateInstallStatus.failed;
      }
      progressTimer?.cancel();
      await refreshProgress();
      if (!mounted) {
        progressDisposed = true;
        progress.dispose();
        return;
      }
      final dialogContext = progressContext;
      if (dialogContext != null && dialogContext.mounted) {
        Navigator.of(dialogContext).pop();
      } else {
        Navigator.of(context, rootNavigator: true).pop();
      }
      await progressClosed;
      progressDisposed = true;
      progress.dispose();
      switch (status) {
        case PokrovClientUpdateInstallStatus.installerOpened:
          widget.observability?.recordUpdateInstallFinished(
            channel: updateChannel,
          );
          unawaited(_reportClientLifecycle('update_installer_opened'));
          showPokrovSnack(
            context,
            'Обновление проверено. Подтверди установку в системном окне.',
            tone: PokrovSnackTone.success,
          );
        case PokrovClientUpdateInstallStatus.storeOpened:
          widget.observability?.recordUpdateInstallFinished(
            channel: PokrovOperationalUpdateChannel.store,
          );
          unawaited(_reportClientLifecycle('update_store_opened'));
          showPokrovSnack(
            context,
            'Открыли страницу POKROV в магазине. Обновление установит магазин.',
            tone: PokrovSnackTone.success,
          );
        case PokrovClientUpdateInstallStatus.permissionRequired:
          widget.observability?.recordUpdateInstallFinished(
            channel: updateChannel,
            failure: ClientUpdateFailure.androidPermission,
          );
          unawaited(
            _reportClientLifecycle(
              'failed',
              errorCode: 'update_permission_required',
              retryable: true,
            ),
          );
          showPokrovSnack(
            context,
            'Разреши установку, затем повтори обновление: Настройки → О приложении. APK уже проверен.',
          );
        case PokrovClientUpdateInstallStatus.unsupported:
        case PokrovClientUpdateInstallStatus.failed:
          widget.observability?.recordUpdateInstallFinished(
            channel: updateChannel,
            failure: ClientUpdateFailure.installer,
          );
          unawaited(
            _reportClientLifecycle(
              'failed',
              errorCode: 'update_download_failed',
              retryable: true,
            ),
          );
          showPokrovSnack(
            context,
            'Не удалось скачать или проверить обновление. Повтори: Настройки → О приложении.',
            tone: PokrovSnackTone.danger,
          );
      }
      return;
    }
    final opened = await _launchExternalHandoff(uri);
    widget.observability?.recordUpdateInstallFinished(
      channel: updateChannel,
      failure: opened ? null : ClientUpdateFailure.installer,
    );
    if (!mounted || opened) {
      return;
    }
    showPokrovSnack(
      context,
      'Не удалось открыть загрузку. Повтори: Настройки → О приложении.',
      tone: PokrovSnackTone.danger,
    );
  }

  Future<void> _openSafeHandoff(String label, String value) async {
    final uri = _safeHandoffUri(
      label: label,
      value: value,
      cabinetUrl: widget.appContext.cabinetUrl,
    );
    if (uri == null) {
      showPokrovSnack(context, 'Сначала введи код активации.');
      return;
    }

    final opened = uri.scheme == 'http' || uri.scheme == 'https'
        ? await _launchWebHandoff(uri)
        : await _launchExternalHandoff(uri);
    if (!mounted) {
      return;
    }
    if (!opened) {
      final fallback = _safeHandoffFallbackUri(label: label, value: value);
      if (fallback != null && fallback != uri) {
        final fallbackOpened = await _launchExternalHandoff(fallback);
        if (!mounted) {
          return;
        }
        if (fallbackOpened) {
          return;
        }
      }
      showPokrovSnack(
        context,
        'Не удалось открыть страницу. Попробуй ещё раз.',
        tone: PokrovSnackTone.danger,
      );
    }
  }

  void _clearAccountExperience() {
    _pendingCheckout = false;
    _websiteRenewalCode = null;
    _favoritesInitialized = false;
    _favoriteVersion++;
    _windowsQrLogin = false;
    _firstTrialConnection = false;
    _trialReminderDismissed = false;
    _trialActivationCheck?.cancel();
    _vpnExplainedOnWelcome = false;
    _connectionManager._clearSettings();
    _accountUiRevision += 1;
    _subscriptionReadFailed = false;
    _locationsCatalogError = null;
    _locationsCatalog = null;
    _locationsUsingCache = false;
    _notificationsRefreshTimer?.cancel();
    _notificationsRefreshTimer = null;
    _notificationsRequest = null;
    _notificationsBusy = false;
    _notificationsInboxOpen = false;
    _notificationsSessionReady = false;
    _notificationsInbox = null;
    _pushRegistration = null;
    _hiddenNoticeBanners.clear();
    _shownBanners.clear();
    _desktopNotices.clear();
    _notificationsUnread = 0;
    _notificationsUsingCache = false;
    _clientExperience = _clientExperience.copyWith(
      favoriteCountryCodes: const [],
      favoriteNodeCodes: const [],
      cachedLocations: null,
      locationsCachedAt: '',
      cachedNotifications: null,
      notificationsCachedAt: '',
      notificationCacheOwner: '',
    );
    _rewards.value = const _RewardsState();
    _bonusSummaryRequested = false;
    _telegramBonusStatus = 'Получить код';
    _telegramBonusBusy = false;
    _telegramLinkVerificationPending = false;
    _telegramBonusCanClaim = false;
    _telegramBonusError = null;
  }

  void _reportAccountActionFailure(String code, BootstrapFailure? failure) {
    final operation = switch (failure?.operation) {
      'POST /api/redeem' => 'redeem',
      'POST /api/client/device-pairing/claim' => 'device_pairing_claim',
      'POST /api/client/session/start-trial' => 'session_start_trial',
      'POST /api/client/session/refresh' => 'auth_refresh',
      'GET /api/client/subscription' => 'subscription_refresh',
      'POST /api/auth/email/otp/start' => 'email_otp_start',
      'POST /api/auth/email/otp/finish' => 'email_otp_finish',
      _ => null,
    };
    final attributes = OperationalAttributePolicy.prepareFailureAttributes(
      apiFailureKind: failure?.apiFailureKind,
      httpStatus: failure?.apiFailureKind != null || operation != null
          ? failure?.httpStatusForDiagnostics : null,
    );
    unawaited(_reportClientRuntimeError(code,
      failureKind: attributes['api_failure_kind'] as String? ?? 'unknown',
      failureOperation: operation,
      failureHttpStatus: attributes['http_status'] as int?,
      failureReason: failure?.reason, failureRequestId: failure?.requestId));
  }

  SnackBarAction? _loginDiagnosticAction(Object failure, {required bool pairing}) {
    final stage = pairing ? SupportLoginStage.telegramLogin
        : failure is BootstrapFailure && failure.operation == 'POST /api/client/session/start-trial'
            ? SupportLoginStage.sessionStart : null;
    if (stage == null) return null;
    final code = _loginSupportCode(widget.appContext.hostPlatform, stage, failure);
    return code == null ? null : SnackBarAction(
      label: 'Код для поддержки',
      onPressed: () => unawaited(Clipboard.setData(ClipboardData(text: code))),
    );
  }

  Future<bool> _redeemCodeInApp(String value) async {
    if (_accountSessionChanging) return false;
    final code = value.trim();
    if (code.isEmpty) {
      showPokrovSnack(context, 'Введи код для входа или код активации.');
      return false;
    }
    if (RegExp(r'^TV-?[A-Z2-9]{4}-?[A-Z2-9]{4}$', caseSensitive: false).hasMatch(code)) {
      showPokrovSnack(context, 'Код телевизора введи на телефоне. В кабинете открой «Устройства» → «Добавить ТВ».');
      return false;
    }
    if (RegExp(r'^[0-9]{4}$').hasMatch(code) && !_firstSessionCoordinator.isReady) {
      showPokrovSnack(context, 'Эти 4 цифры нужны для сверки. Для входа по коду введи 8 символов из бота или кабинета.');
      return false;
    }
    if (_looksLikeSubscriptionOrProxyLink(code)) {
      showPokrovSnack(
        context,
        'Ссылка подключения не привязывает аккаунт. Введи одноразовый код или ключ активации.',
      );
      return false;
    }
    final isPairingCode = _looksLikeDevicePairingCode(code);
    if (!isPairingCode && !_firstSessionCoordinator.isReady) {
      final activate = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Активировать ключ или промокод?'),
          content: const Text(
            'Для входа в существующий аккаунт нужен код устройства из 8 букв и цифр. '
            'Если ты вводишь ключ или промокод, POKROV создаст аккаунт и начнётся пробный период.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Исправить код'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Создать аккаунт и активировать'),
            ),
          ],
        ),
      );
      if (!mounted || activate != true) return false;
    }

    final accountActions = _accountActionService;
    if (accountActions == null) {
      await _openSafeHandoff('redeem', code);
      return false;
    }

    try {
      PokrovHaptics.tap();
      if (isPairingCode) {
        late final DevicePairingClaimResult paired;
        _accountSessionChanging = true;
        _accountUiRevision += 1;
        try {
          paired = await _withDeviceChoice(
            code: code,
            login: () => accountActions.claimDevicePairingCode(
              hostPlatform: widget.appContext.hostPlatform, code: code),
          );
          if (!paired.existingDevice) await _connectionManager.invalidateAccountSession();
        } finally {
          _accountSessionChanging = false;
          _accountUiRevision += 1;
        }
        if (!mounted) {
          return paired.ok;
        }
        setState(() {
          if (!paired.existingDevice) {
            _clearAccountExperience();
            _subscriptionInfo = null;
          }
          _runtimeHeadline = paired.existingDevice
              ? 'Вход подтверждён. Устройство уже связано с этим аккаунтом.'
              : 'Устройство привязано к твоему аккаунту.';
        });
        if (!paired.existingDevice) {
          _queueClientExperienceWrite();
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
        unawaited(_loadBonusSummary(force: true));
        final profileUpdated = await _refreshSubscriptionInfo(
          showFailure: true,
        );
        unawaited(_refreshNotifications());
        unawaited(_refreshLocationsCatalog());
        if (!mounted) {
          return paired.ok;
        }
        showPokrovSnack(
          context,
          paired.existingDevice
              ? 'Вход подтверждён. Устройство уже связано с этим аккаунтом.'
              : profileUpdated
              ? 'Устройство и профиль привязаны. Код больше не действует.'
              : 'Устройство привязано. Обнови профиль, когда сеть восстановится.',
          tone: profileUpdated ? PokrovSnackTone.success : PokrovSnackTone.info,
        );
        return paired.ok;
      }
      final result = await accountActions.redeemCode(
        hostPlatform: widget.appContext.hostPlatform,
        code: code,
      );
      if (!mounted) {
        return true;
      }
      final updatesAccess =
          result.kind == 'access_key' || result.kind == 'gift';
      setState(() {
        _connectionManager.markProfileDirty();
        _runtimeHeadline = updatesAccess
            ? 'Код активирован. Доступ обновлен.'
            : 'Код обработан.';
      });
      final confirmationText = _runtimeHeadline ?? '';
      unawaited(_loadBonusSummary(force: true));
      showPokrovSnack(context, confirmationText, tone: PokrovSnackTone.success);
      return true;
    } on BootstrapFailure catch (error) {
      _reportAccountActionFailure(isPairingCode ? 'pairing_claim_failed' : 'redeem_failed', error);
      if (!mounted) {
        return false;
      }
      showPokrovSnack(
        context,
        error.message,
        tone: PokrovSnackTone.danger,
        action: _loginDiagnosticAction(error, pairing: isPairingCode),
      );
      return false;
    } on Object catch (error) {
      _reportAccountActionFailure(isPairingCode ? 'pairing_claim_failed' : 'redeem_failed', null);
      if (!mounted) {
        return false;
      }
      showPokrovSnack(
        context,
        'Не удалось активировать код. Проверь код и попробуй ещё раз.',
        tone: PokrovSnackTone.danger,
        action: _loginDiagnosticAction(error, pairing: isPairingCode),
      );
      return false;
    }
  }

  Future<void> _openEmailSessionRecovery() async {
    final actions = _accountActionService;
    if (actions == null || _firstSessionCoordinator.busy || _accountSessionChanging) return;
    final recovered = await _showEmailSessionRecoverySheet(context,
      hostPlatform: widget.appContext.hostPlatform,
      onRequestCode: (email) async {
        try {
          await actions.requestEmailLoginCode(hostPlatform: widget.appContext.hostPlatform, email: email);
        } on Object catch (error) {
          _reportAccountActionFailure('email_login_failed', error is BootstrapFailure ? error : null);
          rethrow;
        }
      },
      onRecover: (email, code) async {
        _accountSessionChanging = true;
        _accountUiRevision += 1;
        try {
          final previousOwner = await _currentNotificationsOwner();
          await _withDeviceChoice(
            code: code, email: email,
            login: () => actions.recoverEmailSession(
              hostPlatform: widget.appContext.hostPlatform, email: email, code: code),
          );
          final currentOwner = await _currentNotificationsOwner();
          if (previousOwner == null || previousOwner != currentOwner) {
            await _connectionManager.invalidateAccountSession();
          } else {
            _connectionManager.markProfileDirty();
          }
        } on Object catch (error) {
          _reportAccountActionFailure('email_login_failed', error is BootstrapFailure ? error : null);
          rethrow;
        } finally {
          _accountSessionChanging = false;
          _accountUiRevision += 1;
        }
      },
    );
    if (recovered != true || !mounted) return;
    await _finishSessionRecovery();
  }

  Future<void> _finishSessionRecovery() async {
    setState(() {
      _clearAccountExperience();
      _firstSessionCoordinator.finishRestore(succeeded: true);
      _subscriptionInfo = null;
    });
    _queueClientExperienceWrite();
    Navigator.of(context).popUntil((route) => route.isFirst);
    unawaited(_firstSessionCoordinator.persistCompletion());
    final updated = await _refreshSubscriptionInfo();
    unawaited(_loadBonusSummary(force: true));
    unawaited(_refreshNotifications());
    unawaited(_refreshLocationsCatalog());
    if (!mounted) return;
    showPokrovSnack(context, updated
        ? 'Вход восстановлен. Статус подписки обновлён.'
        : 'Вход восстановлен, но статус подписки не загрузился. Проверь соединение и обнови профиль.',
      tone: updated ? PokrovSnackTone.success : PokrovSnackTone.danger);
  }

  bool _looksLikeSubscriptionOrProxyLink(String value) {
    final text = value.trim().toLowerCase();
    if (text.isEmpty) {
      return false;
    }
    final parsed = Uri.tryParse(text);
    if (parsed != null && parsed.hasScheme) {
      final scheme = parsed.scheme.toLowerCase();
      if (scheme == 'http' || scheme == 'https') {
        final host = parsed.host.toLowerCase();
        final path = parsed.path.toLowerCase();
        return host == 'connect.pokrov.space' ||
            host.endsWith('.pokrov.space') && path.contains('s8kx2mp7qr4wt') ||
            path.contains('subscription') ||
            path.contains('/sub/') ||
            path.contains('/config/');
      }
      return const <String>{
        'vless',
        'vmess',
        'trojan',
        'ss',
        'socks',
        'wireguard',
        'hysteria2',
        'tuic',
      }.contains(scheme);
    }
    return text.contains('subscription_url=') ||
        text.contains('vless://') ||
        text.contains('vmess://') ||
        text.contains('trojan://');
  }

  Future<void> _openCabinetWithHandoff(String value) async {
    final target = _safeHandoffUri(
      label: 'cabinet', value: value, cabinetUrl: widget.appContext.cabinetUrl,
    );
    if (target == null) {
      showPokrovSnack(context, 'Не удалось определить страницу кабинета.',
          tone: PokrovSnackTone.danger);
      return;
    }
    // Resume refreshes the subscription first, then reads any new rewards.
    _bonusSummaryRequested = false;
    final accountActions = _accountActionService;
    if (accountActions == null) {
      await _openSafeHandoff('cabinet', value);
      return;
    }

    try {
      final handoff = await accountActions.createCabinetHandoff(
        hostPlatform: widget.appContext.hostPlatform,
        targetPath: target.hasFragment ? '${target.path}#${target.fragment}' : target.path,
      );
      final opened = await _launchWebHandoff(
        handoff.handoffUrl,
        title: 'Кабинет POKROV',
      );
      if (!mounted || opened) {
        return;
      }
      await _openSafeHandoff('cabinet', value);
    } on Object {
      if (!mounted) {
        return;
      }
      if (await _launchExternalHandoff(target)) {
        return;
      }
      if (!mounted) {
        return;
      }
      showPokrovSnack(
        context,
        'Не удалось открыть кабинет. Проверь соединение и попробуй ещё раз.',
        tone: PokrovSnackTone.danger,
      );
    }
  }

  Future<void> _createTelegramLinkInApp() async {
    final accountRevision = _accountUiRevision;
    final bonusActions = _bonusActionService;
    if (bonusActions == null) {
      await _openSafeHandoff(
        'community',
        widget.appContext.supportSnapshot.publicChannel,
      );
      return;
    }
    if (_telegramLinkVerificationPending) {
      await _verifyTelegramLinkAfterHandoff();
      return;
    }

    setState(() {
      _telegramBonusBusy = true;
      _telegramBonusError = null;
    });
    try {
      PokrovHaptics.tap();
      final result = await bonusActions.createTelegramLink(
        hostPlatform: widget.appContext.hostPlatform,
      );
      if (!mounted || accountRevision != _accountUiRevision) return;
      final opened =
          result.linked ? true : await _launchExternalHandoff(result.botUrl);
      if (!mounted || accountRevision != _accountUiRevision) return;
      unawaited(
        bonusActions.reportTelegramLinkEvent(
          hostPlatform: widget.appContext.hostPlatform,
          eventName: opened ? 'handoff_opened' : 'handoff_open_failed',
        ),
      );
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusStatus = result.linked
            ? 'Telegram привязан'
            : 'Вернись и нажми «Проверить»';
        _telegramLinkVerificationPending = !result.linked && opened;
        if (!opened) {
          _telegramBonusError = 'Не удалось открыть Telegram автоматически.';
        }
      });
      if (result.linked) {
        await _refreshSubscriptionInfo(showFailure: true);
      }
    } on Object {
      if (!mounted || accountRevision != _accountUiRevision) return;
      unawaited(_reportClientRuntimeError('telegram_link_failed'));
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusError =
            'Не удалось получить код для Telegram. Проверь соединение и попробуй ещё раз.';
      });
    }
  }

  Future<void> _verifyTelegramLinkAfterHandoff() async {
    final accountRevision = _accountUiRevision;
    if (_telegramBonusBusy || !_telegramLinkVerificationPending) {
      return;
    }
    final bonusActions = _bonusActionService;
    if (bonusActions == null) {
      return;
    }
    setState(() {
      _telegramBonusBusy = true;
      _telegramBonusError = null;
      _telegramBonusStatus = 'Проверяем Telegram…';
    });
    try {
      unawaited(
        bonusActions.reportTelegramLinkEvent(
          hostPlatform: widget.appContext.hostPlatform,
          eventName: 'verify_requested',
        ),
      );
      final updated = await _refreshSubscriptionInfo();
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      final linked = updated && (_subscriptionInfo?.telegramLinked ?? false);
      setState(() {
        _telegramBonusBusy = false;
        _telegramLinkVerificationPending = !linked;
        if (!linked) {
          _telegramBonusStatus = 'Проверить';
          _telegramBonusError = updated
              ? 'Telegram ещё не привязан. В боте нажми «Старт», затем проверь снова.'
              : 'Не удалось проверить привязку. Проверь соединение.';
        }
      });
    } on Object {
      if (!mounted || accountRevision != _accountUiRevision) return;
      unawaited(_reportClientRuntimeError('telegram_verify_failed'));
      if (mounted) {
        setState(() {
          _telegramBonusBusy = false;
          _telegramBonusStatus = 'Проверить';
          _telegramBonusError = 'Не удалось проверить привязку Telegram.';
        });
      }
    }
  }

  Future<void> _checkTelegramBonusInApp() async {
    final accountRevision = _accountUiRevision;
    final bonusActions = _bonusActionService;
    if (bonusActions == null) {
      await _openSafeHandoff(
        'community',
        widget.appContext.supportSnapshot.publicChannel,
      );
      return;
    }

    setState(() {
      _telegramBonusBusy = true;
      _telegramBonusError = null;
    });
    try {
      PokrovHaptics.tap();
      final status = await bonusActions.checkChannelBonus(
        hostPlatform: widget.appContext.hostPlatform,
      );
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusCanClaim = status.claimRequired;
        _telegramBonusStatus = _telegramBonusStatusForStatus(status);
      });
      if (status.alreadyClaimed) {
        unawaited(_loadBonusSummary(force: true));
        unawaited(_refreshSubscriptionInfo());
      }
    } on Object {
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusError =
            'Не удалось проверить бонус. Попробуй ещё раз через минуту.';
      });
    }
  }

  Future<void> _claimTelegramBonusInApp() async {
    final accountRevision = _accountUiRevision;
    final bonusActions = _bonusActionService;
    if (bonusActions == null || !_telegramBonusCanClaim) {
      await _checkTelegramBonusInApp();
      return;
    }

    setState(() {
      _telegramBonusBusy = true;
      _telegramBonusError = null;
    });
    try {
      PokrovHaptics.tap();
      final result = await bonusActions.claimChannelBonus(
        hostPlatform: widget.appContext.hostPlatform,
      );
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusCanClaim = false;
        _telegramBonusStatus = result.alreadyClaimed
            ? 'Бонус уже активирован: +${ruDays(result.premiumDays)}'
            : 'Бонус активирован: +${ruDays(result.premiumDays)}';
        _connectionManager.markProfileDirty();
        _runtimeHeadline = 'Telegram-бонус активирован.';
      });
      unawaited(_refreshSubscriptionInfo());
      unawaited(_loadBonusSummary(force: true));
      showPokrovSnack(
        context,
        'Доступ продлен на ${ruDays(result.premiumDays)}.',
        tone: PokrovSnackTone.success,
      );
    } catch (error) {
      if (!mounted || accountRevision != _accountUiRevision) {
        return;
      }
      setState(() {
        _telegramBonusBusy = false;
        _telegramBonusError = error is BootstrapFailure &&
                error.statusCode == HttpStatus.forbidden &&
                error.message.trim().isNotEmpty
            ? error.message.trim()
            : 'Не удалось активировать бонус. Попробуй ещё раз.';
      });
    }
  }

  Future<void> _loadBonusSummary({bool force = false}) async {
    if (pokrovPrivateClient || _accountSessionChanging || _rewards.value.busy ||
        (!force && _bonusSummaryRequested)) return;
    final service = _bonusActionService;
    if (service == null) return;
    final owner = _accountUiRevision;
    _bonusSummaryRequested = true;
    setState(() => _rewards.value = _RewardsState(summary: _bonusSummary, busy: true));
    try {
      final summary = await service.fetchBonusSummary(hostPlatform: widget.appContext.hostPlatform);
      if (!mounted || owner != _accountUiRevision) return;
      setState(() => _rewards.value = _RewardsState(summary: summary));
    } on Object {
      if (!mounted || owner != _accountUiRevision) return;
      setState(() => _rewards.value = _RewardsState(summary: _bonusSummary,
          error: 'Не удалось обновить бонусы. Проверь интернет и нажми «Обновить бонусы».'));
    }
  }

  Future<void> _spinBonusWheelInApp() async {
    final service = _bonusActionService;
    if (service == null || _accountSessionChanging || !_rewards.value.canSpin) return;
    final owner = _accountUiRevision;
    final previous = _monthlyRenewalPrice;
    PokrovHaptics.tap();
    setState(() => _rewards.value = _RewardsState(summary: _bonusSummary, busy: true));
    try {
      final result = await service.spinBonusWheel(hostPlatform: widget.appContext.hostPlatform);
      if (!mounted || owner != _accountUiRevision) return;
      setState(() {
        _rewards.value = _RewardsState(
          summary: result.summary ?? _bonusSummary,
          reward: result,
          error: result.summary == null
              ? 'Приз начислен. Обнови бонусы, чтобы увидеть его в истории.' : null,
        );
        _connectionManager.markProfileDirty();
      });
      PokrovHaptics.success();
      unawaited(_refreshWheelRenewal(result, previous));
    } on Object catch (error) {
      if (!mounted || owner != _accountUiRevision) return;
      final message = switch (error) {
        BootstrapFailure(statusCode: HttpStatus.conflict) => 'Эта попытка уже использована.',
        BootstrapFailure(code: 'active_paid_required') => 'Рулетка доступна с оплаченной подпиской.',
        _ => 'Не удалось проверить результат. Обнови бонусы и посмотри историю.',
      };
      setState(() => _rewards.value = _RewardsState(summary: _bonusSummary, error: message));
      if (error is BootstrapFailure &&
          (error.statusCode == HttpStatus.conflict || error.statusCode == HttpStatus.forbidden)) {
        await _loadBonusSummary(force: true);
      }
    }
  }

  int? get _monthlyRenewalPrice =>
      _subscriptionInfo?.plans.where((plan) => plan.id == '1_month').firstOrNull?.amount;

  Future<void> _refreshWheelRenewal(AppFirstBonusRewardResult result, int? previous) async {
    final refreshed = await _refreshSubscriptionInfo();
    if (!mounted || !refreshed || result.rewardKind != 'discount' || _rewards.value.reward != result) return;
    final price = _monthlyRenewalPrice;
    if (price == null || price <= 0) return;
    _rewards.value = _RewardsState(
      summary: _bonusSummary, reward: result, error: _rewards.value.error,
      renewal: previous != null && previous > price
          ? 'Месяц теперь стоит $price ₽ вместо $previous ₽.'
          : 'Итоговая цена месяца с лучшей скидкой — $price ₽.',
    );
  }

  String _telegramBonusStatusForStatus(ChannelBonusStatus status) {
    if (status.alreadyClaimed) {
      return 'Бонус активирован: +${ruDays(status.bonusDays)}';
    }
    if (status.claimRequired) {
      return 'Бонус готов: +${ruDays(status.bonusDays)}';
    }
    if (status.linkRequired) {
      return 'Сначала привяжи Telegram';
    }
    if (status.reason == 'active_paid_required') {
      return _PlatformProductCopy.telegramRewardAvailableBeforePayment;
    }
    if (!status.subscriber) {
      return 'Подпишись и проверь';
    }
    return 'Проверено';
  }

  void _showSeedHandoff(String label, String value) {
    switch (label) {
      case 'renew':
        unawaited(_openNativeCheckout(orderRef: value.isEmpty ? null : value));
        return;
      case 'help-guide':
        _openHelpGuides(topic: value);
        return;
      case 'notice':
        _openNoticeTarget(value);
        return;
      case 'support-reply':
        final ticketId = int.tryParse(Uri.tryParse(value)?.queryParameters['id'] ?? '');
        if (ticketId != null && ticketId > 0) {
          unawaited(_showSupportHub(initialTicketId: ticketId));
        }
        return;
      case 'redeem':
        if (value.trim().toUpperCase().startsWith('PKR-')) {
          unawaited(_openRecoveryCode(signIn: true, initialCode: value));
        } else {
          unawaited(_redeemCodeInApp(value));
        }
        return;
      case 'recovery-code':
        unawaited(_openRecoveryCode());
        return;
      case 'backup-login':
        unawaited(_openRecoveryCode(signIn: true));
        return;
      case 'activate-vpn':
        _selectTab(SeedTab.protection);
        if (!_runtimeBusy && !_connectionManager.retainsProtection && _runtimeSnapshot?.phase != RuntimePhase.running) {
          unawaited(_toggleRuntimeFromHome());
        }
        return;
      case 'email-recovery':
        unawaited(_openEmailSessionRecovery());
        return;
      case 'telegram-login-code':
        unawaited(_openDevicePairingBot());
        return;
      case 'check-update':
        unawaited(_checkForClientUpdate(forcePrompt: true));
        return;
      case 'cabinet':
        unawaited(_openCabinetWithHandoff(value));
        return;
      default:
        unawaited(_openSafeHandoff(label, value));
        return;
    }
  }

  Future<void> _loadFirstLaunchState() async {
    if (pokrovPrivateClient) {
      _firstSessionCoordinator.complete(animated: false);
      return;
    }
    final bootstrapper = _bootstrapper;
    try {
      final completed = await _firstSessionCoordinator.loadPersistedCompletion(
        hasPreviousAccount: bootstrapper is AppFirstRuntimeBootstrapper
            ? () => bootstrapper.hasPreviousAccount(widget.appContext.hostPlatform)
            : null,
      );
      if (mounted && completed) widget.shellController?.refresh();
    } on BootstrapFailure catch (error) {
      _firstSessionReadError = error.message;
    } on FileSystemException {
      _firstSessionReadError = 'Не удалось прочитать данные входа на устройстве.';
    } on PlatformException {
      _firstSessionReadError = 'Не удалось открыть хранилище приложения.';
    }
  }

  void _retryFirstSessionRead() {
    setState(() {
      _firstSessionReadError = null;
      _firstSessionLoadFuture = _loadFirstLaunchState();
    });
    unawaited(_refreshAccountSummaryAfterFirstSessionLoad());
  }

  Future<void> _startTrialAndConnect() async {
    if (!_firstSessionCoordinator.isChoice) return;
    _vpnExplainedOnWelcome = widget.appContext.hostPlatform == HostPlatform.android;
    _firstTrialConnection = true;
    _completeFirstLaunchAsNewUser();
    final owner = _accountUiRevision;
    await _clientExperienceRestore;
    await _initialRuntimeRead;
    if (!mounted || owner != _accountUiRevision || !_firstSessionCoordinator.isReady || _runtimeBusy ||
        _runtimeSnapshot?.phase == RuntimePhase.running) return;
    await _toggleRuntime();
  }

  void _completeFirstLaunchAsNewUser() {
    PokrovHaptics.tap();
    if (!_firstSessionCoordinator.selectTrial()) {
      return;
    }
    unawaited(_firstSessionCoordinator.persistCompletion());
    setState(() {});
    widget.shellController?.refresh();
    unawaited(
      _reportEstablishedFirstSession(
        eventName: 'trial_start_selected',
        stage: 'trial',
        result: 'selected',
        includeHome: true,
        refreshAccount: true,
      ),
    );
  }

  Future<void> _loadConnectHintState() async {
    final completed = await widget.connectHintStore.isCompleted();
    if (!mounted || completed) {
      return;
    }
    setState(() {
      _connectHintDismissed = false;
    });
  }

  /// The hint is one-shot: only a confirmed running runtime hides it and
  /// persists the done marker. A failed first tap must leave recovery context.
  Future<void> _toggleRuntimeFromHome() async {
    if (_firstLaunchStep != _FirstLaunchStep.ready) {
      _completeFirstLaunchAsNewUser();
    }
    await _toggleRuntime();
  }

  bool get _dnsOnly => _connectionManager._smartAccessRouteProfile?.policy.vpnAvailable == false &&
      _runtimeSnapshot?.effectiveProfileDigest == _connectionManager._smartAccessRouteProfile?.digest;

  void _openProtectionCenter({bool technical = false, bool startRepair = false}) {
    final offer = _connectionManager.routeAlternative;
    PokrovHaptics.tap();
    showModalBottomSheet<void>(
      context: context,
      constraints: !technical && _desktop ? const BoxConstraints(maxWidth: 880) : null,
      isScrollControlled: true,
      showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      builder: (context) => _ProtectionCenterSheet(
        technical: technical,
        startRepair: startRepair,
        onDetails: () {
          Navigator.of(context).pop();
          _openDiagnostics();
        },
        runtimeSnapshot: _protectionRuntimeSnapshot,
        retainsProtection: () => _connectionManager.retainsProtection,
        onConnect: () {
          Navigator.of(context).pop();
          _selectTab(SeedTab.protection);
          if (!_runtimeBusy && _runtimeSnapshot?.phase != RuntimePhase.running &&
              (!_connectionManager.retainsProtection || _connectionManager._canResumeWindowsGuard)) {
            unawaited(_toggleRuntimeFromHome());
          }
        },
        connectionPath: () => _currentConnectionPath,
        connectionSpeed: _connectionSpeed,
        dnsOnly: () => _dnsOnly,
        confirmedLocationLabel: () =>
            _runtimeSnapshot?.isCleanlyHealthy == true && _activeNodeCode.isNotEmpty
                ? _locationLabelForNodeCode(
                    _activeNodeCode,
                    variantId: _activeVariantId,
                  )
                : '',
        onDisconnect: _connectionManager.disconnect,
        countryActionLabel: offer?.label,
        onChooseCountry: () {
          Navigator.of(context).pop();
          if (offer == null) {
            _selectTab(SeedTab.locations);
          } else {
            unawaited(offer.connect());
          }
        },
        initialData: _ProtectionCenterData(
          snapshot: _runtimeSnapshot,
          liveStats: const RuntimeLiveStats.unavailable(),
          httpsProbe: const PokrovHttpsProbeResult.unknown(),
          history: _clientExperience.protectionEvents,
          shortcuts: _clientExperience.postConnectShortcuts,
          checkedAt: null,
        ),
        onRefresh: _collectProtectionCenterData,
        onRepair: _repairAndCollectProtectionCenterData,
        onAddShortcut: _addPostConnectShortcut,
        onRemoveShortcut: _removePostConnectShortcut,
        onOpenShortcut: _openPostConnectShortcut,
        onOpenSupport: () {
          Navigator.of(context).pop();
          unawaited(_showSupportHub(diagnostics: startRepair, initialQuestion: startRepair
              ? 'VPN не заработал после автоматической проверки и попытки переподключения. Что ещё проверить?'
              : null));
        },
      ),
    );
  }

  PokrovDiagnosticsReport _buildDiagnosticsReport({
    RuntimeSnapshot? snapshot,
    List<DiagnosticCrashRecord>? nativeCrashes,
    List<DiagnosticEventRecord>? nativeCandidateEvents,
    DateTime? checkedAtUtc,
    ClientReleaseHealthBaseline releaseHealthBaseline =
        const ClientReleaseHealthBaseline.unavailable(),
  }) {
    final diagnostics = _extendedProtectionDiagnostics();
    final transferService = _supportBundleTransferService;
    return PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: widget.appContext.hostPlatform,
      routeMode: _selectedRouteMode,
      snapshot: snapshot ?? _runtimeSnapshot,
      confirmedConnection: _connectionManager.confirmedConnectionForDiagnostics(snapshot ?? _runtimeSnapshot),
      attemptedTransport: _connectionManager.attemptedTransportForDiagnostics,
      candidateRankerState: _connectionManager.candidateRankerDiagnosticState,
      statusLabel: _connectionPresentation.title,
      warpState: _diagnosticWarpState(diagnostics),
      now: DateTime.now().toUtc(),
      appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber,
      releaseChannel: appFlavor ?? pokrovClientReleaseChannel,
      candidateLabel: pokrovClientCandidateLabel,
      encryptedDeliveryAvailable:
          transferService?.supportBundleEncryptionConfigured ?? false,
      timelineBreadcrumbs:
          widget.observability?.connectionTimelineBreadcrumbs ?? const [],
      runtimeStatsDelivery: _connectionManager.status.runtimeStatsDelivery,
      crashes: [
        ...?widget.observability?.crashDiagnostics,
        ...?nativeCrashes,
      ],
      appCrashDiagnosticsAvailable: widget.observability != null,
      previousAppCrash: widget.observability?.previousCrashDiagnostic,
      currentAppCrash: widget.observability?.currentCrashDiagnostic,
      authRequest: widget.observability?.authRequestDiagnostic,
      connectionFailure: _connectionManager.connectionFailureDiagnostic,
      candidateProbeEvents: nativeCandidateEvents ?? const [],
      candidateDiagnosticsReady: nativeCandidateEvents != null ||
          !pokrovAndroidCandidateCollectionAllowed(
            hostPlatform: widget.appContext.hostPlatform,
            policy: _supportModeController.activePolicy,
            now: DateTime.now().toUtc(),
          ),
      crashDiagnosticsReady: nativeCrashes != null ||
          !pokrovWindowsCrashCollectionAllowed(
            hostPlatform: widget.appContext.hostPlatform,
            policy: _supportModeController.activePolicy,
            now: DateTime.now().toUtc(),
          ),
      checkedAtUtc: checkedAtUtc,
      releaseHealthBaseline: releaseHealthBaseline,
      supportModePolicy: _supportModeController.activePolicy,
      systemSummary: _supportModeController.activePolicy == null
          ? null
          : _diagnosticSystemSummary(),
    );
  }

  DiagnosticSystemSummary _diagnosticSystemSummary() {
    // Keep only the numeric OS version, never the platform's free-form build
    // string (Android may include a device/build fingerprint).
    final osVersion = RegExp(r'\b(?:Windows|Android)\s+(\d+(?:\.\d+){0,2})\b')
            .firstMatch(Platform.operatingSystemVersion)
            ?.group(1) ??
        'unknown';
    final architecture = switch (Abi.current()) {
      Abi.androidArm => 'arm',
      Abi.androidArm64 || Abi.windowsArm64 => 'arm64',
      Abi.androidIA32 || Abi.windowsIA32 => 'x86',
      Abi.androidX64 || Abi.windowsX64 => 'x64',
      _ => throw UnsupportedError('Unsupported diagnostic host ABI'),
    };
    return DiagnosticSystemSummary(
      osFamily: Platform.operatingSystem,
      osVersion: osVersion,
      architecture: architecture,
      locale: Localizations.localeOf(context).toLanguageTag(),
    );
  }

  SupportBundleTransferService? get _supportBundleTransferService {
    final service = _supportTicketService;
    return service is SupportBundleTransferService
        ? service as SupportBundleTransferService
        : null;
  }

  String _diagnosticWarpState(Map<String, Object?> diagnostics) {
    if (diagnostics['enhanced_protection_consent'] == true) {
      return diagnostics['enhanced_protection_state'] == 'fallback'
          ? 'fallback'
          : 'enabled';
    }
    return diagnostics['enhanced_protection_available'] == true
        ? 'disabled'
        : 'unavailable';
  }

  Future<PokrovDiagnosticsReport> _refreshDiagnosticsReport() async {
    final data = await _collectProtectionCenterData();
    final policy = _supportModeController.activePolicy;
    List<DiagnosticCrashRecord>? nativeCrashes;
    List<DiagnosticEventRecord>? nativeCandidateEvents;
    try {
      nativeCrashes = await collectPokrovWindowsCrashDiagnostics(
        hostPlatform: widget.appContext.hostPlatform,
        policy: policy,
        now: DateTime.now().toUtc(),
      );
      nativeCandidateEvents = await collectPokrovAndroidCandidateDiagnostics(
        hostPlatform: widget.appContext.hostPlatform,
        policy: policy,
        now: DateTime.now().toUtc(),
      );
    } on Object {
      // Preserve a usable safe summary; incomplete native collection cannot be
      // delivered as a complete extended report.
    }
    if (!identical(policy, _supportModeController.activePolicy)) {
      nativeCrashes = null;
      nativeCandidateEvents = null;
    }
    return _buildDiagnosticsReport(
      snapshot: data.snapshot,
      nativeCrashes: nativeCrashes,
      nativeCandidateEvents: nativeCandidateEvents,
      checkedAtUtc: data.checkedAt?.toUtc(),
    );
  }

  Future<ClientReleaseHealthBaseline> _fetchReleaseHealthBaseline() async {
    final service = _releaseHealthService;
    if (service == null) {
      return const ClientReleaseHealthBaseline.unavailable();
    }
    return service.fetchReleaseHealthBaseline(
      hostPlatform: widget.appContext.hostPlatform,
      build: pokrovCurrentBuildIdentity(widget.appContext.hostPlatform),
    );
  }

  void _openDiagnostics() {
    PokrovHaptics.tap();
    final transferService = _supportBundleTransferService;
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (routeContext) {
            void closeThen(VoidCallback action) {
              Navigator.of(routeContext).pop();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  action();
                }
              });
            }

            return ListenableBuilder(
              listenable: _supportModeController,
              builder: (context, child) => PokrovDiagnosticsScreen(
                initialReport: _buildDiagnosticsReport(),
                startupNotice: _StartupReportNotice(_detailedConnectionDiagnostics),
                onStartFirstProviderQa: _connectionManager.firstProviderQaAdmissionId == null ? null : () async {
                  final id = _connectionManager.firstProviderQaAdmissionId;
                  if (id == null) throw const RoutingCatalogFailure('smart_access_qa_unavailable');
                  await _connectionManager.startFirstProviderQa(id);
                },
                onReadFirstProviderQaContext: _connectionManager.readFirstProviderQaContext,
                onReadFirstProviderQaAvailability: const {HostPlatform.android, HostPlatform.windows}.contains(widget.appContext.hostPlatform)
                    ? () => _connectionManager.firstProviderQaAvailability : null,
                onRefresh: _refreshDiagnosticsReport,
                onReleaseHealthRefresh: _releaseHealthService == null
                    ? null
                    : _fetchReleaseHealthBaseline,
                onOpenProtection: () => closeThen(() => _openProtectionCenter(technical: true)),
                onOpenSupport: () => closeThen(() {
                  unawaited(_showSupportHub());
                }),
                onCreateCaseWithBundle: transferService == null ||
                        !transferService.supportBundleEncryptionConfigured
                    ? null
                    : (prepared) => _deliverSupportBundleWithObservability(
                          transferService,
                          prepared,
                          ticketId: null,
                        ),
                onLoadPendingBundles: transferService == null ||
                        !transferService.supportBundleEncryptionConfigured
                    ? null
                    : transferService.listPendingSupportBundles,
                onRetryPendingBundle: transferService == null ||
                        !transferService.supportBundleEncryptionConfigured
                    ? null
                    : (diagnosticId) => transferService.retrySupportBundle(
                          hostPlatform: widget.appContext.hostPlatform,
                          diagnosticId: diagnosticId,
                        ),
                onExportBundle: transferService == null ||
                        !transferService.supportBundleEncryptionConfigured
                    ? null
                    : (prepared) => _exportSupportBundle(
                          transferService,
                          prepared,
                        ),
                initialSupportMode: _supportModeController.view,
                onActivateSupportMode: transferService == null ||
                        !transferService.supportBundleEncryptionConfigured
                    ? null
                    : () => _activateTemporarySupportMode(transferService),
                onDisableSupportMode: _supportModeController.disable,
              ),
            );
          },
        ),
      ),
    );
  }

  Future<PokrovSupportModeView> _activateTemporarySupportMode(
    SupportBundleTransferService service,
  ) async {
    final codeController = TextEditingController();
    final activationCode = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Код режима поддержки'),
        content: TextField(
          key: const ValueKey('support-mode-code-field'),
          controller: codeController,
          autofocus: true,
          autocorrect: false,
          textCapitalization: TextCapitalization.characters,
          maxLength: 14,
          decoration: const InputDecoration(
            hintText: 'PSM1-XXXX-XXXX',
            helperText: 'Одноразовый код из обращения в поддержку',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Отмена'),
          ),
          FilledButton(
            key: const ValueKey('support-mode-code-continue'),
            onPressed: () {
              final value = codeController.text.trim();
              if (value.isNotEmpty) {
                Navigator.of(dialogContext).pop(value);
              }
            },
            child: const Text('Проверить'),
          ),
        ],
      ),
    );
    codeController.dispose();
    if (activationCode == null) {
      return _supportModeController.view;
    }
    final activation = await service.redeemSupportMode(
      hostPlatform: widget.appContext.hostPlatform,
      activationCode: activationCode,
      appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber,
    );
    if (!mounted) {
      return _supportModeController.view;
    }
    final policy = activation.policy;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Разрешить временную диагностику?',
                style: Theme.of(sheetContext).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              Text(
                'До ${policy.expiresAt.toLocal().toString().substring(11, 16)} · не больше ${policy.maximumBundles} пакетов · общий лимит ${policy.maximumTotalBytes} байт.',
              ),
              const SizedBox(height: 8),
              Text(
                'Категории: ${policy.allowedCategories.map((value) => value.name).join(', ')}.',
              ),
              const SizedBox(height: 8),
              const Text(
                'Режим не запускает команды, не меняет VPN, маршруты или DNS, не читает пользовательские файлы и не скрывает индикатор. Каждый пакет всё равно проходит предпросмотр, очистку и шифрование.',
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(sheetContext).pop(false),
                    child: const Text('Не включать'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('support-mode-confirm'),
                    onPressed: () => Navigator.of(sheetContext).pop(true),
                    child: const Text('Включить'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (confirmed != true) {
      return _supportModeController.view;
    }
    await _supportModeController.activate(
      activation,
      userConfirmed: true,
    );
    return _supportModeController.view;
  }

  Future<SupportBundleDeliveryResult> _deliverSupportBundleWithObservability(
    SupportBundleTransferService service,
    PreparedSupportBundle prepared, {
    int? ticketId,
  }) async {
    final observability = widget.observability;
    if (prepared.preview.profile == SupportDiagnosticProfile.extended) {
      await _supportModeController.registerBundle(prepared);
    }
    observability?.recordSupportBundleStarted();
    try {
      final result = await service.deliverSupportBundle(
        hostPlatform: widget.appContext.hostPlatform,
        prepared: prepared,
        caseSummary:
            'Диагностика POKROV $pokrovClientVersion; ${widget.appContext.hostPlatform.name}; режим ${_selectedRouteMode.name}.',
        ticketId: ticketId,
      );
      observability?.recordSupportBundleFinished(prepared: prepared);
      return result;
    } on Object catch (error) {
      observability?.recordSupportBundleFinished(
        prepared: prepared,
        errorCode: _supportBundleOperationalErrorCode(error),
      );
      rethrow;
    }
  }

  Future<SupportBundleExportResult> _exportSupportBundle(
    SupportBundleTransferService service,
    PreparedSupportBundle prepared,
  ) async {
    if (prepared.preview.profile == SupportDiagnosticProfile.extended) {
      await _supportModeController.registerBundle(prepared);
    }
    return service.exportSupportBundle(
      hostPlatform: widget.appContext.hostPlatform,
      prepared: prepared,
    );
  }

  Future<_ProtectionCenterData> _collectProtectionCenterData({
    RuntimeSnapshot? snapshotOverride,
  }) async {
    RuntimeSnapshot? snapshot = snapshotOverride ?? _runtimeSnapshot;
    var snapshotReadFailed = false;
    if (snapshotOverride == null) {
      try {
        snapshot = await _connectionManager.readSnapshot();
      } on Object {
        snapshotReadFailed = true;
      }
    }

    RuntimeLiveStats liveStats = const RuntimeLiveStats.unavailable();
    if (snapshot?.phase == RuntimePhase.running) {
      widget.observability?.recordPerformanceSampleStarted();
      try {
        liveStats = await _connectionManager.readLiveStats();
        widget.observability?.recordPerformanceSampleFinished(
          stats: liveStats,
        );
      } on Object {
        widget.observability?.recordPerformanceSampleFinished();
        // Live counters are optional host evidence, never a tunnel failure.
      }
    }

    PokrovHttpsProbeResult httpsProbe;
    try {
      final baseUri = Uri.parse(widget.appContext.apiBaseUrl);
      httpsProbe = await (widget.protectionProbe ?? _probePokrovHttps)(baseUri);
    } on Object {
      httpsProbe = const PokrovHttpsProbeResult.degraded(
        detail: 'HTTPS-проверка не ответила.',
      );
    }

    return _ProtectionCenterData(
      snapshot: snapshot,
      snapshotReadFailed: snapshotReadFailed,
      liveStats: liveStats,
      httpsProbe: httpsProbe,
      history: _clientExperience.protectionEvents,
      shortcuts: _clientExperience.postConnectShortcuts,
      checkedAt: DateTime.now(),
    );
  }

  Future<_ProtectionCenterData> _repairAndCollectProtectionCenterData(
    ValueChanged<_ProtectionRepairStep> onStep,
    ValueChanged<Future<void> Function()?> onCancelAvailable,
  ) async {
    try {
      await _repairRuntime(onStep: onStep, onCancelAvailable: onCancelAvailable);
      return _collectProtectionCenterData();
    } on _ProtectionRepairBusy {
      rethrow;
    } on ConnectionOperationSuperseded {
      rethrow;
    } on Object {
      final data = await _collectProtectionCenterData(
        snapshotOverride: _runtimeSnapshot,
      );
      throw _ProtectionRepairFailed(data);
    }
  }

  Future<bool> _receiveDeviceLink(DeviceLinkTicket ticket) async {
    if (!mounted || _accountSessionChanging || !_firstSessionCoordinator.beginRestore()) return false;
    _accountSessionChanging = true;
    _accountUiRevision++;
    DevicePairingClaimResult? result;
    try {
      result = await _deviceLinks!.receive(ticket);
      if (result == null) return false;
      if (_accountSessionCoordinator.loginRecoveryRequired) _subscriptionInfo = null;
      if (!result.existingDevice) {
        await _connectionManager.invalidateAccountSession();
        if (mounted) {
          _clearAccountExperience();
          _subscriptionInfo = null;
          _queueClientExperienceWrite();
        }
      }
    } finally {
      _accountSessionChanging = false;
      _accountUiRevision++;
      if (mounted) {
        setState(() {
          _firstSessionCoordinator.finishRestore(succeeded: result?.ok == true);
          if (result?.ok == true) _runtimeHeadline = 'Вход подтверждён. Теперь можно подключить VPN.';
        });
      }
    }
    if (!mounted) return true;
    unawaited(_firstSessionCoordinator.persistCompletion());
    widget.shellController?.refresh();
    unawaited(_consumePendingAcquisition());
    unawaited(_reportEstablishedFirstSession(
      eventName: 'existing_access_selected', stage: 'restore', result: 'selected',
      includeHome: true, refreshAccount: true,
    ));
    if (ticket.settings != null) {
      await _refreshLocationsCatalog();
      if (!mounted) return true;
    } else {
      unawaited(_refreshLocationsCatalog());
    }
    if (_television == null && ticket.settings == null) {
      showPokrovSnack(context, 'Вход подтверждён. Нажми «Подключить», чтобы включить VPN.', tone: PokrovSnackTone.success);
    }
    return true;
  }

  Future<void> _openPhoneReview(String id) async {
    if (_pairingLinkOpen) return;
    _pairingLinkOpen = true;
    try {
      await _firstSessionLoadFuture;
      if (!mounted) return;
      final links = _deviceLinks;
      if (links == null || !_firstSessionCoordinator.isReady) {
        await _launchExternalHandoff(deviceLinkBrowserUrl(id));
        return;
      }
      final revision = _accountUiRevision;
      await showModalBottomSheet<void>(
        context: context, isScrollControlled: true, useSafeArea: true, showDragHandle: true,
        sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
        builder: (context) => _PhoneLinkReview(
          id: id, links: links, onBrowser: _launchExternalHandoff,
          exportSettings: _phoneSettings,
          onLoginProgress: (received) {
            if (!mounted || revision != _accountUiRevision || _accountSessionChanging) return;
            // Approval alone doesn't reserve a slot. The receiving device
            // may also be signing back into an existing slot.
            if (_devicesUsage.isNotEmpty) setState(() => _devicesUsage = '');
            if (received) unawaited(_refreshSubscriptionInfo());
          },
          onDevices: () => _showDevicesSheet(
            context, onSupport: () => unawaited(_showSupportHub(human: true)),
            onInviteFamily: _subscriptionInfo?.familyCanInvite == true ? () => _openCabinetWithHandoff('/devices/') : null,
            onFetchDevices: _fetchClientDevices, onRevokeDevice: _revokeClientDevice,
            onIssuePairingCode: _issueDevicePairingCode, onCancelPairingCode: _cancelDevicePairingCode,
          ),
        ),
      );
    } on Object {
      if (mounted) showPokrovSnack(context, 'Не удалось открыть запрос. Отсканируй QR-код ещё раз.', tone: PokrovSnackTone.danger);
    } finally {
      _pairingLinkOpen = false;
    }
  }

  void _openFirstLaunchRestore() {
    PokrovHaptics.tap();
    setState(() {
      _firstSessionCoordinator.selectExistingAccess();
    });
  }

  void _backToFirstLaunchChoice() {
    PokrovHaptics.tap();
    setState(() {
      _firstSessionCoordinator.backToChoice();
    });
  }

  Future<void> _redeemFirstLaunchRestoreCode() async {
    final code = _firstLaunchRestoreCodeController.text.trim();
    if (code.toUpperCase().startsWith('PKR-')) {
      _firstLaunchRestoreCodeController.clear();
      await _openRecoveryCode(signIn: true, initialCode: code);
      return;
    }
    if (!_firstSessionCoordinator.beginRestore()) {
      return;
    }
    setState(() {});
    final ok = await _redeemCodeInApp(_firstLaunchRestoreCodeController.text);
    if (!mounted) {
      return;
    }
    setState(() {
      _firstSessionCoordinator.finishRestore(succeeded: ok);
      if (ok) {
        unawaited(_firstSessionCoordinator.persistCompletion());
      }
    });
    if (ok) {
      unawaited(_consumePendingAcquisition());
      unawaited(
        _reportEstablishedFirstSession(
          eventName: 'existing_access_selected',
          stage: 'restore',
          result: 'selected',
          includeHome: true,
          refreshAccount: true,
        ),
      );
    }
  }

  Future<void> _reportEstablishedFirstSession({
    String? eventName,
    String stage = 'app_open',
    String result = 'seen',
    String errorCode = '',
    bool? retryable,
    required bool includeHome,
    bool refreshAccount = false,
  }) async {
    await _reportClientOpenOnce();
    if (_firstSessionCoordinator.markAuthenticatedAppOpenSeen()) {
      await _reportFirstSessionEvent(
        'app_first_open',
        stage: 'app_open',
        result: 'shown',
      );
    }
    if (eventName != null) {
      await _reportFirstSessionEvent(
        eventName,
        stage: stage,
        result: result,
        errorCode: errorCode,
        retryable: retryable,
      );
    }
    if (includeHome && _firstSessionCoordinator.markFirstHomeSeen()) {
      await _reportFirstSessionEvent(
        'first_home_seen',
        stage: 'home',
        result: 'seen',
      );
    }
    if (refreshAccount) {
      await _refreshAccountSummary();
    }
  }

  Future<void> _reportClientOpenOnce() async {
    unawaited(_resumeConnectionDiagnostics());
    if (_clientLifecycleOpenReported) {
      return;
    }
    _clientLifecycleOpenReported = true;
    await _reportClientLifecycle('app_opened');
  }

  AppFirstConnectionDiagnostics? get _detailedConnectionDiagnostics {
    final bootstrapper = _bootstrapper;
    return bootstrapper is AppFirstRuntimeBootstrapper &&
            AppFirstConnectionDiagnostics.supports(widget.appContext.hostPlatform)
        ? bootstrapper.connectionDiagnostics : null;
  }

  Future<void> _resumeConnectionDiagnostics() async {
    await _detailedConnectionDiagnostics?.start(
        widget.appContext.hostPlatform, widget.observability?.previousExitReport);
  }

  Future<void> _openConnectionDiagnosticsSettings() async {
    final diagnostics = _detailedConnectionDiagnostics;
    if (diagnostics == null) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: _ConnectionDiagnosticsChoice(
            service: diagnostics,
            platform: widget.appContext.hostPlatform,
            onChanged: (enabled) {
              _connectionManager._candidateProbeReports.clear();
              if (enabled) unawaited(_resumeConnectionDiagnostics());
            },
          ),
        ),
      ),
    );
  }

  Future<void> _showSupportHub({int? initialTicketId, String? initialQuestion, String? incidentId, bool human = false, bool feedback = false, bool diagnostics = false}) {
    PokrovHaptics.tap();
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (routeContext) {
          AppFirstPromoSlot? supportPromo;
          for (final slot
              in _bonusSummary?.promoSlots.visibleForPlacement('support') ??
                  const <AppFirstPromoSlot>[]) {
            if (_isRenderableHomePromoSlot(slot)) {
              supportPromo = slot;
              break;
            }
          }
          return _SupportChatScreen(
            appContext: widget.appContext,
            diagnosticsReport: _buildDiagnosticsReport(),
            selectedRouteMode: _selectedRouteMode,
            statusLabel: _connectionPresentation.title,
            runtimeSnapshot: _runtimeSnapshot,
            extraDiagnostics: _extendedProtectionDiagnostics(),
            supportTicketService: _supportTicketService,
            initialTicketId: initialTicketId,
            incidentId: incidentId,
            initialQuestion: initialQuestion,
            startWithHuman: human,
            openFeedback: feedback,
            observability: widget.observability,
            showDiagnostics: diagnostics,
            onHistory: _openTicketHistory,
            onNewQuestion: () => unawaited(_showSupportHub()),
            onOpenHandoff: _showSeedHandoff,
            promoSlot: supportPromo,
            onPromoEvent: _reportPromoEvent,
          );
        },
      ),
    );
  }

  Map<String, Object?> _extendedProtectionDiagnostics() {
    return PokrovWarpSupportDiagnostics.fromLifecycle(
      PokrovWarpLifecycle.resolve(
        policy: _managedWarpPolicy,
        consented: _warpRuntimeConsent,
        busy: _warpPolicyBusy,
        runtimeActive: _warpRuntimeIsActive,
        lastError: _runtimeSnapshot?.lastFailureKind ?? '',
      ),
    ).toJson();
  }

  bool get _warpRuntimeIsActive =>
      _activeConnectUsedWarp &&
      _runtimeSnapshot?.phase == RuntimePhase.running &&
      _runtimeSnapshot?.coreEgressValidated == true;

  Uri? _safeHandoffUri({
    required String label,
    required String value,
    required String cabinetUrl,
  }) {
    final trimmed = value.trim();
    switch (label) {
      case 'cabinet':
        final link = Uri.tryParse(trimmed);
        if (link == null) return null;
        final target = Uri.parse(cabinetUrl).resolveUri(link);
        if (target.scheme != 'https' || target.authority != 'app.pokrov.space' ||
            target.hasQuery || (target.hasFragment &&
                (target.path != '/programs/' ||
                    !const {'competitor_switch', 'research'}.contains(target.fragment)))) {
          return null;
        }
        return target;
      case 'checkout':
      case 'download':
        return Uri.tryParse(trimmed);
      case 'redeem':
        if (trimmed.isEmpty) {
          return null;
        }
        return Uri.parse(cabinetUrl).replace(
          path: '/redeem',
          queryParameters: <String, String>{'code': trimmed},
        );
      case 'community':
      case 'support':
      case 'feedback':
        final handle = trimmed.replaceFirst('@', '');
        if (handle.isEmpty) {
          return null;
        }
        return Uri(
          scheme: 'tg',
          host: 'resolve',
          queryParameters: <String, String>{'domain': handle},
        );
      default:
        return Uri.tryParse(trimmed);
    }
  }

  Uri? _safeHandoffFallbackUri({required String label, required String value}) {
    final trimmed = value.trim();
    switch (label) {
      case 'community':
      case 'support':
      case 'feedback':
        final handle = trimmed.replaceFirst('@', '');
        if (handle.isEmpty) {
          return null;
        }
        return Uri.https('t.me', '/$handle');
      default:
        return null;
    }
  }

  Future<void> _editCatalogServices() async {
    if (!_selectiveServicesAvailable || _runtimeBusy) return;
    await showModalBottomSheet<void>(context: context, isScrollControlled: true,
      showDragHandle: true, builder: (_) => _CatalogServiceSelectionSheet(
        runtimeChanges: _protectionRuntimeSnapshot,
        initialSelection: _connectionManager._editing.routing.selectedCatalogServiceIds,
        load: _loadCatalogServiceSelection,
        onSave: (data, selection) {
          if (!mounted || _runtimeBusy || !_selectiveServicesAvailable ||
              data.profileRevision != _managedProfileRevision ||
              data.accessState != _connectionManager._catalogSelectionAccessState) return false;
          PokrovHaptics.tap();
          final draft = _connectionManager._editing;
          _connectionManager._stage(draft.edit(mode: RouteMode.selectiveServices,
            routing: draft.routing.copyWith(selectedCatalogServiceIds: selection)));
          return true;
        },
      ));
  }

  Future<void> _openWarpControl() async {
    if (_warpPolicyBusy) {
      return;
    }

    final policy = await _connectionManager.loadWarpPolicy();
    if (policy == null) return;

    if (!mounted) {
      return;
    }

    if (!policy.canOfferRuntime) {
      _showInfoSheet(
        context,
        title: 'WARP',
        lines: const [
          'Дополнительный режим пока недоступен для этого устройства.',
          'POKROV оставит обычное подключение и не будет мешать работе VPN.',
        ],
      );
      return;
    }

    _showWarpConsentSheet(
      context,
      lifecycle: PokrovWarpLifecycle.resolve(
        policy: _managedWarpPolicy,
        consented: _connectionManager._editing.warp,
        busy: _warpPolicyBusy,
        runtimeActive: _warpRuntimeIsActive,
      ),
      enabled: _connectionManager._editing.warp,
      onChanged: _setWarpRuntimeConsent,
      transport: _connectionManager._editing.routing.connectionHelper,
      availableTransports: _connectionManager.availableConnectionHelpers,
      onTransportChanged: (value) async => _setRoutingPreferences(
          _connectionManager._editing.routing.copyWith(connectionHelper: value)),
    );
  }

  Future<PokrovWindowsExitChoice?> _chooseWindowsExit(bool retry) async {
    if (!mounted) return null;
    final snapshot = _runtimeSnapshot;
    if (!retry && snapshot != null && snapshot.phase != RuntimePhase.running &&
        !snapshot.connectionPending && !_connectionManager.retainsProtection && !_runtimeBusy) {
      return PokrovWindowsExitChoice.keepVpn;
    }
    return showDialog<PokrovWindowsExitChoice>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(retry ? 'Не удалось проверить, отключён ли VPN' : 'Закрыть POKROV?'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(retry
                  ? 'VPN может оставаться включённым. Повтори проверку перед выходом.'
                  : 'Можно закрыть окно и значок в трее. Служба продолжит работу в фоне.'),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: () => Navigator.pop(dialog,
                    retry ? PokrovWindowsExitChoice.disconnect : PokrovWindowsExitChoice.keepVpn),
                child: Text(retry ? 'Повторить проверку' : 'Закрыть приложение, оставив VPN'),
              ),
              if (!retry) ...[
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: () => Navigator.pop(dialog, PokrovWindowsExitChoice.disconnect),
                  child: const Text('Отключить VPN и выйти'),
                ),
              ],
              const SizedBox(height: 8),
              TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Отмена')),
            ],
          ),
        ),
      ),
    );
  }

  Future<bool> _authorizeAndroidVpnConnect() async {
    if (widget.appContext.hostPlatform != HostPlatform.android ||
        (_connectHintDismissed && !_vpnExplainedOnWelcome &&
            !_firstSessionCoordinator.vpnPermissionDenied)) {
      return true;
    }
    final recovery = _firstSessionCoordinator.vpnPermissionDenied;
    if (!_firstSessionCoordinator.beginVpnPermissionExplanation()) {
      return false;
    }
    setState(() {});
    unawaited(
      _reportFirstSessionEvent(
        'vpn_permission_explainer_shown',
        stage: 'vpn_permission',
        result: 'shown',
      ),
    );
    final explained = _vpnExplainedOnWelcome;
    _vpnExplainedOnWelcome = false;
    final approved = _television == null
        ? explained || await _showVpnPermissionExplainer(context, recovery: recovery)
        : await _tvConfirm(context,
            title: recovery ? 'Нужно разрешение на VPN' : 'Разреши подключение',
            message: 'В запросе на подключение выбери «ОК», чтобы включить VPN. Разрешать уведомления необязательно.',
            action: 'Запросить разрешение', dismiss: 'Не сейчас');
    if (!mounted) {
      return false;
    }
    if (!approved) {
      setState(() {
        _firstSessionCoordinator.dismissVpnPermissionExplanation();
      });
      unawaited(
        _reportFirstSessionEvent(
          'vpn_permission_result',
          stage: 'vpn_permission',
          result: 'dismissed',
          retryable: true,
        ),
      );
      return false;
    }
    setState(() {
      _firstSessionCoordinator.beginVpnPermissionRequest();
    });
    return true;
  }

  Future<void> _reportRoutingLessonCompleted() async {
    final service = _questEventService;
    if (service == null || _routingLessonReported) {
      return;
    }
    _routingLessonReported = true;
    try {
      await service.completeRoutingLesson(
        hostPlatform: widget.appContext.hostPlatform,
      );
    } catch (_) {
      _routingLessonReported = false;
      // Learning progress is best-effort and never blocks local route checks.
    }
  }

  void _reportPromoEvent(AppFirstPromoSlot slot, String eventName) {
    final service = _promoEventService;
    if (service == null) {
      return;
    }
    unawaited(
      service
          .reportPromoEvent(
            hostPlatform: widget.appContext.hostPlatform,
            eventName: eventName,
            slot: slot,
          )
          .catchError((_) {}),
    );
  }

  Map<ShortcutActivator, Intent> _desktopNavigationShortcuts() {
    return const <ShortcutActivator, Intent>{
      SingleActivator(LogicalKeyboardKey.digit1, control: true):
          _SelectSeedTabIntent(SeedTab.protection),
      SingleActivator(LogicalKeyboardKey.digit2, control: true):
          _SelectSeedTabIntent(SeedTab.access),
      SingleActivator(LogicalKeyboardKey.digit3, control: true):
          _SelectSeedTabIntent(SeedTab.help),
      SingleActivator(LogicalKeyboardKey.digit4, control: true):
          _SelectSeedTabIntent(SeedTab.settings),
      SingleActivator(LogicalKeyboardKey.numpad1, control: true):
          _SelectSeedTabIntent(SeedTab.protection),
      SingleActivator(LogicalKeyboardKey.numpad2, control: true):
          _SelectSeedTabIntent(SeedTab.access),
      SingleActivator(LogicalKeyboardKey.numpad3, control: true):
          _SelectSeedTabIntent(SeedTab.help),
      SingleActivator(LogicalKeyboardKey.numpad4, control: true):
          _SelectSeedTabIntent(SeedTab.settings),
    };
  }

  String get _homeLocationLabel {
    final preferredCode = (_preferredNodeCode.trim().isNotEmpty
            ? _preferredNodeCode
            : _clientExperience.preferredNodeCode)
        .trim()
        .toLowerCase();
    final activeCode = _activeNodeCode.trim().toLowerCase();
    final preferredVariant =
        normalizeClientLocationVariantId(_preferredVariantId) ?? 'direct';
    final activeVariant =
        normalizeClientLocationVariantId(_activeVariantId) ?? 'direct';
    if (_runtimeSnapshot?.phase == RuntimePhase.running) {
      if (_connectionExperience.phase == ConnectionExperiencePhase.disconnecting && activeCode.isNotEmpty) {
        return _locationLabelForNodeCode(activeCode, variantId: activeVariant);
      }
      if (!_connectionPresentation.isVerified) {
        return 'Проверяем страну';
      }
      final exitMode = _connectionManager.previousSettingsActive
          ? _connectionManager._activeHelperPath?.mode : _connectionManager.materialCandidate?.warpMode;
      if (exitMode == 'warp_direct') {
        return 'WARP · бесплатный · страна выхода неизвестна';
      }
      if (exitMode == 'warp_over_proxy') {
        return 'WARP · страна выхода неизвестна';
      }
      if (activeCode.isEmpty) {
        return 'Уточняем страну';
      }
      final activeLabel = _locationLabelForNodeCode(
        activeCode,
        variantId: activeVariant,
      );
      return activeLabel;
    }
    final preferredCountry = _clientExperience.preferredCountryCode;
    // While starting from Off, pair the selected flag with its target.
    // The last verified city belongs to the previous, already closed tunnel.
    final selecting = const {
      ConnectionExperiencePhase.idle,
      ConnectionExperiencePhase.permissionRequired,
      ConnectionExperiencePhase.preparing,
      ConnectionExperiencePhase.connecting,
    }.contains(_connectionExperience.phase);
    if (selecting && preferredCountry.isNotEmpty) {
      return _locationCountryDisplayName(preferredCountry, preferredCountry);
    }
    // A confirmed running tunnel is the only event that promotes a pending
    // manual choice. If that reconnect fails, keep the last verified city
    // rather than implying that the newly staged location was ever active.
    if (!selecting && activeCode.isNotEmpty &&
        (activeCode != preferredCode || activeVariant != preferredVariant)) {
      return _locationLabelForNodeCode(
        activeCode,
        variantId: activeVariant,
      );
    }
    if (preferredCode.isEmpty) {
      return 'Автоматически';
    }
    return _locationLabelForNodeCode(
      preferredCode,
      variantId: preferredVariant,
    );
  }

  String _locationLabelForNodeCode(
    String code, {
    String variantId = 'direct',
  }) {
    final status = _locationsCatalog?.statusForNode(code);
    for (final country
        in _locationsCatalog?.countries ?? const <ClientLocationCountry>[]) {
      for (final city in country.cities) {
        if (city.code.trim().toLowerCase() != code) {
          continue;
        }
        final cityName = _locationCityDisplayName(city, country);
        final countryName = _locationCountryDisplayName(country.code, country.country);
        final cityLabel = status != null && status.number > 0
            ? ['$countryName ${status.number}', if (cityName != countryName) cityName].join(' · ')
            : cityName;
        if (variantId == 'direct') {
          return cityLabel;
        }
        final variantMatches = city.variants
            .where((variant) => variant.id == variantId)
            .toList(growable: false);
        return variantMatches.length == 1
            ? '$cityLabel · ${_safeLocationLabel(variantMatches.single.label, fallback: 'Через мост')}'
            : cityLabel;
      }
    }

    if (status != null && status.number > 0) {
      final name = _locationCountryDisplayName(status.countryCode, status.country);
      if (name.isNotEmpty) return '$name ${status.number}';
    }
    for (final node
        in _smartConnectProfile?.shortlist ?? const <SmartConnectNode>[]) {
      if (node.code.trim().toLowerCase() == code) {
        final countryCode = _locationCountryCodeFromNode(
          node.code,
          node.country,
        );
        final countryLabel = _locationCountryDisplayName(
          countryCode,
          node.country,
        );
        return countryLabel.isNotEmpty ? countryLabel : 'Выбранный сервер';
      }
    }
    return 'Выбранный сервер';
  }

  @override
  Widget build(BuildContext context) {
    if (pokrovPrivateClient) return _buildSession(context);
    // Wait for local account evidence before offering a trial.
    return FutureBuilder<void>(
      future: _firstSessionLoadFuture,
      builder: (context, loaded) {
        if (loaded.connectionState != ConnectionState.done) {
          return ColoredBox(
            color: ui.pokrovColor(context, ui.PokrovColors.canvas),
            child: const Center(child: ui.PokrovMark(size: 96)),
          );
        }
        if (_firstSessionReadError case final message?) {
          return Scaffold(
            body: SafeArea(child: Center(child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const ui.PokrovMark(size: 64),
                const SizedBox(height: 24),
                Text(message, textAlign: TextAlign.center),
                const SizedBox(height: 16),
                FilledButton(onPressed: _retryFirstSessionRead, child: const Text('Повторить')),
                TextButton(onPressed: _openGuestRecovery, child: const Text('Написать в поддержку')),
              ]),
            ))),
          );
        }
        return _buildSession(context);
      },
    );
  }

  Widget _buildSession(BuildContext context) {
    final hasProvisionedAccess = !_managedProfileDirty ||
        (_runtimeSnapshot?.phase == RuntimePhase.running) ||
        ((_runtimeSnapshot?.stagedConfigPath ?? '').isNotEmpty);
    final connectionPresentation = _connectionPresentation;
    final observability = widget.observability;
    if (observability != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        observability.markUiReady();
        observability.observeConnection(_connectionExperience);
      });
    }
    final transportCatalog = _connectionManager.transportCatalog;
    final preferredCandidate = transportCatalog?.candidates.where((candidate) =>
        candidate.candidateRef == _clientExperience.preferredCandidateRef).firstOrNull;
    final chosenCountry = preferredCandidate?.nodeCountryCode(transportCatalog!.candidates)
        ?? _clientExperience.preferredCountryCode;
    final protectionState = ProtectionViewState(
      connection: connectionPresentation,
      routeMode: _selectedRouteMode,
      routeChangesPending: _runtimeSnapshot?.phase == RuntimePhase.running && _managedProfileDirty,
      locationLabel: !connectionPresentation.isVerified && chosenCountry.isNotEmpty
          ? _locationCountryDisplayName(chosenCountry, chosenCountry)
          : _homeLocationLabel,
      connectHintVisible: !_connectHintDismissed,
      slowConnectionVisible: _connectionManager._connectionCoordinator.slowStageVisible,
      vpnPermissionRecoveryVisible:
          _firstSessionCoordinator.vpnPermissionDenied,
      runtimeNotice: _connectionManager._connectionDelay,
    );
    final protectionIntents = ProtectionIntents(
      toggleConnection: _toggleRuntimeFromHome,
      disconnectConnection: _connectionManager.disconnect,
      openConnectionDetails: _openProtectionCenter,
      openLocations: () => _selectTab(SeedTab.locations),
      openRules: _openRulesPage,
    );
    String? countryFor(String node) => _locationsCatalog?.countryForNode(node);
    final selectedCountry = connectionPresentation.isVerified
        ? countryFor(_activeNodeCode) ?? (_connectionManager.previousSettingsActive
            ? _connectionManager._workingSettings!.profile.preferredCountryCode
            : _connectionManager.materialCandidate?.countryCode ?? '')
        : chosenCountry.isNotEmpty ? chosenCountry : countryFor(_clientExperience.preferredNodeCode) ?? '';
    if (_television case final platform?) {
      return _TvViewport(
        child: !_firstSessionCoordinator.isReady || _accountSessionCoordinator.loginRecoveryRequired
            ? _DeviceLinkScreen(
                key: const ValueKey('tv-login'),
                links: _deviceLinks!,
                platform: platform.id,
                onReceive: _receiveDeviceLink,
                notice: _accountSessionCoordinator.loginRecoveryRequired
                    ? const Text('Войди ещё раз, чтобы восстановить доступ на телевизоре.',
                        style: TextStyle(color: Colors.white, fontSize: 22))
                    : null,
              )
            : _TvShell(shell: this, country: selectedCountry, platform: platform),
      );
    }
    final whitelist = whitelistProfile(_clientExperience.preferredCandidateRef);
    final supportsWhitelist = const {HostPlatform.android, HostPlatform.windows}
        .contains(widget.appContext.hostPlatform);
    final draft = _connectionManager._editing;
    late final List<WidgetBuilder> sectionBuilders;
    sectionBuilders = <WidgetBuilder>[
      (context) => _QuickConnectSection(
            desktop: _desktop,
            pendingChanges: _settingsPanel() ?? _connectionManager.udpNotice,
            settingsFailed: _connectionManager._settingsFailed,
            dnsOnly: _dnsOnly,
            statistics: pokrovPrivateClient || _dnsOnly ? null : _TrafficPanel(
              session: _connectionManager.trafficSession,
              connected: connectionPresentation.isVerified,
              stopping: connectionPresentation.experience.phase == ConnectionExperiencePhase.disconnecting,
              read: _connectionManager.readLiveStats,
              speedTest: RepaintBoundary(child: _ConnectionSpeedCard(controller: _connectionSpeed, dashboard: true)),
              desktop: _desktop,
            ),
            locations: _desktop ? sectionBuilders[SeedTab.locations.index](context) : null,
            locationsOpen: _selectedIndex == SeedTab.locations.index && _pageReturnIndex == 0,
            countryCode: selectedCountry,
            routeLabel: _connectionManager._routeCaption,
            tiles: _homeTileViews(context, selectedCountry),
            onEditTiles: () => _openHomeTilesSheet(context),
            autoWhitelistEnabled: supportsWhitelist ? draft.profile.autoWhitelistEnabled : null,
            onAutoWhitelistChanged: _clientExperienceLoaded && !_runtimeBusy
                ? _connectionManager.stageAutoWhitelist : null,
            usingWhitelistTransport: _connectionManager.usingWhitelistTransport,
            actionRequired: _connectionManager._activePhase == ConnectionPhase.actionRequired,
            connectionFailureMessage: _connectionManager._connectionFailureMessage,
            routeAlternative: _connectionManager.routeAlternative,
            retainsProtection: _connectionManager.retainsProtection,
            onHelp: _showSupportHub,
            onRepair: () => _openProtectionCenter(startRepair: true),
            firstTrial: _firstTrialConnection,
            trialReminder: _clientCare != null &&
                    connectionPresentation.isVerified &&
                    !_accountSessionChanging &&
                    !_accountSessionCoordinator.loginRecoveryRequired &&
                    _selectedIndex == SeedTab.protection.index
                ? DiscoveryQuestion(key: ValueKey(_accountUiRevision), care: _clientCare!,
                    trialReminder: _trialReminder())
                : _trialReminder(),
            appContext: widget.appContext,
            freeProfileAccess: _accountSessionCoordinator.freeProfileAccessForDisplay,
            loginRecoveryRequired: _accountSessionCoordinator.loginRecoveryRequired,
            protectionState: protectionState,
            protectionIntents: protectionIntents,
             connectionPath: _currentConnectionPath,
            bonusSummary: _bonusSummary,
            subscriptionInfo: _subscriptionInfo,
            telegramBonusBusy: _telegramBonusBusy,
            onTelegramBonus: _telegramBonusBusy
                ? null
                : () {
                    if (_telegramBonusCanClaim) {
                      unawaited(_claimTelegramBonusInApp());
                    } else {
                      unawaited(_createTelegramLinkInApp());
                    }
                  },
            notificationsUnread: _notificationsUnread,
            onOpenNotifications: _openNotificationsInbox,
            noticeBanner: _homeNoticeBanner(),
            onOpenProfile: _accountSessionCoordinator.loginRecoveryRequired
                ? () => unawaited(_openEmailSessionRecovery())
                : () => _selectTab(SeedTab.access),
            onOpenPromoHandoff: _showSeedHandoff,
            onPromoEvent: _reportPromoEvent,
          ),
      (context) => _ProfileSection(
            pendingCheckout: _pendingCheckout,
            part: _ProfilePart.access,
            returnOffer: _clientCare == null || _selectedIndex != SeedTab.access.index || !_notificationsSessionReady
                ? null : _ReturnGiftCard(
                    key: ValueKey((_accountUiRevision, _subscriptionInfo?.expiresAt, _pendingCheckout)),
                    care: _clientCare!,
                    onOpen: _openReturnOffer,
                    intro: _subscriptionInfo?.plans.where((plan) => plan.id == 'start_99').firstOrNull,
                    bonusDays: _availableTelegramBonusDays(_bonusSummary),
                    onRewards: _openRewards,
                    onCheckout: (preferredPlan) => _openNativeCheckout(preferredPlan: preferredPlan),
                    onHistory: _openTicketHistory,
                  ),
            subscriptionReadFailed: _subscriptionReadFailed,
            appContext: widget.appContext,
            freeProfileAccess: _accountSessionCoordinator.freeProfileAccessForDisplay,
            loginRecoveryDetail: _accountSessionCoordinator.loginRecoveryDetail,
            selectedRouteMode: _selectedRouteMode,
            hasProvisionedAccess: hasProvisionedAccess,
            onOpenHandoff: _showSeedHandoff,
            onPromoEvent: _reportPromoEvent,
            onOpenSupportHub: _showSupportHub,
            onOpenDiagnostics: _openDiagnostics,
            onShareApp: _shareApp,
            appShareBusy: _appShareBusy,
            onCreateTelegramLink: _createTelegramLinkInApp,
            onCheckTelegramBonus: _checkTelegramBonusInApp,
            onClaimTelegramBonus: _claimTelegramBonusInApp,
            telegramBonusStatus: _telegramBonusStatus,
            telegramBonusBusy: _telegramBonusBusy,
            telegramBonusCanClaim: _telegramBonusCanClaim,
            telegramBonusError: _telegramBonusError,
            bonusSummary: _bonusSummary,
            bonusSummaryBusy: _rewards.value.busy,
            onOpenRewards: _openRewards,
            accountRefreshBusy: _manualAccountRefreshBusy,
            onRefreshAccountSummary: _manualRefreshAccountSummary,
            onRefreshBonusSummary: () => _loadBonusSummary(force: true),
            warpPolicy: _managedWarpPolicy,
            warpRuntimeConsent: _warpRuntimeConsent,
            warpBusy: _warpPolicyBusy,
            connectionPresentation: connectionPresentation,
            runtimeHeadline: _runtimeHeadline,
            onOpenWarp: _openWarpControl,
            onOpenBypass: const {HostPlatform.android, HostPlatform.windows}.contains(widget.appContext.hostPlatform)
                ? _openLocalDpiControl : null,
            themeMode: widget.themeMode,
            onThemeModeChanged: widget.onThemeModeChanged,
            seasonalTheme: widget.seasonalTheme,
            onSeasonalThemeChanged: widget.onSeasonalThemeChanged,
            onOpenRules: _openRulesPage,
            onOpenLocations: () => _selectTab(SeedTab.locations),
            onOpenHomeTiles: () => _openHomeTilesSheet(context),
            onWarpConsentChanged: _warpPolicyBusy ? null : (value) => unawaited(_setWarpRuntimeConsent(value)),
            bypassEnabled: _clientExperience.routingPreferences.localDpiEnabled,
            subscriptionInfo: _subscriptionInfo,
            systemSurfacePreferences: _systemSurfacePreferences,
            onSystemSurfacePreferencesChanged: _updateSystemSurfacePreferences,
            windowsShellPreferences: _windowsShellPreferences,
            onWindowsShellPreferencesChanged: _updateWindowsShellPreferences,
            onOpenNotificationSettings: () => openPokrovNotificationSettings(
              widget.appContext.hostPlatform,
            ),
            notifications:
                _notificationsInbox?.items ?? const <ClientNotificationItem>[],
            notificationsUnread: _notificationsUnread,
            notificationsBusy: _notificationsBusy,
            notificationsUsingCache: _notificationsUsingCache,
            notificationsCachedAt: _clientExperience.notificationsCachedAt,
            onOpenNotifications: _markNotificationsRead,
            onRefreshNotifications: _refreshNotifications,
            onDismissNotifications: _dismissNotifications,
            onFetchDevices: _fetchClientDevices,
            onRevokeDevice: _revokeClientDevice,
            onIssuePairingCode: _issueDevicePairingCode,
            onTransfer: _transferAction,
            onCancelPairingCode: _cancelDevicePairingCode,
          ),
      (context) => _HelpSection(
            phase: _homeUiPhase(connectionPresentation),
            onCheck: _openProtectionCenter,
            onAssistant: () => unawaited(_showSupportHub()),
            onTopic: (topic) => unawaited(_showSupportHub(initialQuestion: topic)),
            onHuman: () => unawaited(_showSupportHub(human: true)),
            onReport: _openDiagnostics,
            onHistory: () => _openProtectionCenter(technical: true),
            onTickets: _openTicketHistory,
            onGuides: _openHelpGuides,
            status: _clientCare == null || _selectedIndex != SeedTab.help.index ? null : _IncidentStatus(
              key: ValueKey((_accountUiRevision, _pushNodeCode)), care: _clientCare!, nodeCode: _pushNodeCode,
              onOpen: _showIncident,
            ),
            onFeedback: () => unawaited(_showSupportHub(human: true, feedback: true)),
          ),
      (context) => _ProfileSection(
            part: _ProfilePart.settings,
            onReminders: _clientCare == null ? null : () => unawaited(_openReminderPreferences()),
            pendingChanges: _settingsPanel(),
            onOpenWhitelist: supportsWhitelist ? () => unawaited(_openWhitelistConnections()) : null,
            whitelistSelection: whitelist.isEmpty ? null : _whitelistMethod(whitelist).name,
            onOpenConnectionDiagnostics: _detailedConnectionDiagnostics == null
                ? null : () => unawaited(_openConnectionDiagnosticsSettings()),
            appContext: widget.appContext,
            freeProfileAccess: _accountSessionCoordinator.freeProfileAccessForDisplay,
            loginRecoveryDetail: _accountSessionCoordinator.loginRecoveryDetail,
            selectedRouteMode: _selectedRouteMode,
            hasProvisionedAccess: hasProvisionedAccess,
            onOpenHandoff: _showSeedHandoff,
            onPromoEvent: _reportPromoEvent,
            onOpenSupportHub: _showSupportHub,
            onOpenDiagnostics: _openDiagnostics,
            onShareApp: _shareApp,
            appShareBusy: _appShareBusy,
            onCreateTelegramLink: _createTelegramLinkInApp,
            onCheckTelegramBonus: _checkTelegramBonusInApp,
            onClaimTelegramBonus: _claimTelegramBonusInApp,
            telegramBonusStatus: _telegramBonusStatus,
            telegramBonusBusy: _telegramBonusBusy,
            telegramBonusCanClaim: _telegramBonusCanClaim,
            telegramBonusError: _telegramBonusError,
            bonusSummary: _bonusSummary,
            bonusSummaryBusy: _rewards.value.busy,
            onOpenRewards: _openRewards,
            accountRefreshBusy: _manualAccountRefreshBusy,
            onRefreshAccountSummary: _manualRefreshAccountSummary,
            onRefreshBonusSummary: () => _loadBonusSummary(force: true),
            warpPolicy: _managedWarpPolicy,
            warpRuntimeConsent: draft.warp,
            warpBusy: _warpPolicyBusy,
            connectionPresentation: connectionPresentation,
            runtimeHeadline: _runtimeHeadline,
            onOpenWarp: _openWarpControl,
            onOpenBypass: const {HostPlatform.android, HostPlatform.windows}.contains(widget.appContext.hostPlatform)
                ? _openLocalDpiControl : null,
            themeMode: widget.themeMode,
            onThemeModeChanged: widget.onThemeModeChanged,
            seasonalTheme: widget.seasonalTheme,
            onSeasonalThemeChanged: widget.onSeasonalThemeChanged,
            onOpenRules: _openRulesPage,
            onOpenLocations: () => _selectTab(SeedTab.locations),
            onOpenHomeTiles: () => _openHomeTilesSheet(context),
            onWarpConsentChanged: _warpPolicyBusy ? null : (value) => unawaited(_setWarpRuntimeConsent(value)),
            bypassEnabled: _clientExperience.routingPreferences.localDpiEnabled,
            subscriptionInfo: _subscriptionInfo,
            systemSurfacePreferences: _systemSurfacePreferences,
            onSystemSurfacePreferencesChanged: _updateSystemSurfacePreferences,
            windowsShellPreferences: _windowsShellPreferences,
            onWindowsShellPreferencesChanged: _updateWindowsShellPreferences,
            onOpenNotificationSettings: () => openPokrovNotificationSettings(
              widget.appContext.hostPlatform,
            ),
            notifications:
                _notificationsInbox?.items ?? const <ClientNotificationItem>[],
            notificationsUnread: _notificationsUnread,
            notificationsBusy: _notificationsBusy,
            notificationsUsingCache: _notificationsUsingCache,
            notificationsCachedAt: _clientExperience.notificationsCachedAt,
            onOpenNotifications: _markNotificationsRead,
            onRefreshNotifications: _refreshNotifications,
            onDismissNotifications: _dismissNotifications,
            onFetchDevices: _fetchClientDevices,
            onRevokeDevice: _revokeClientDevice,
            onIssuePairingCode: _issueDevicePairingCode,
            onTransfer: _transferAction,
            onCancelPairingCode: _cancelDevicePairingCode,
          ),
      (context) => _LocationsSection(
            allCountriesButton: _allCountriesButton,
            onShowAll: _desktop && _selectedIndex == SeedTab.protection.index
                ? protectionIntents.openLocations : null,
            activeNode: connectionPresentation.isVerified ? _activeNodeCode : '',
            pending: _connectionManager.hasPendingSettings,
            onReviewFailure: _connectionManager._settingsFailed && !_connectionManager.hasPendingSettings
                ? () => _selectTab(SeedTab.protection) : null,
            appContext: widget.appContext,
            interfaceMode: draft.profile.interfaceMode,
            onBack: _closePage,
            preferredCountryCode: draft.profile.preferredCountryCode,
            preferredCandidateRef: draft.profile.preferredCandidateRef,
            transportCatalog: _connectionManager.locationTransportCatalog,
            onPreferredCountrySelected: _connectionManager.chooseCountry,
            onPreferredCandidateSelected: _connectionManager.chooseProtocol,
            selectedRouteMode: _selectedRouteMode,
            hasProvisionedAccess: hasProvisionedAccess,
            smartConnectProfile: _smartConnectProfile,
            hasOrdinaryTransportCatalog:
                _connectionManager.transportCatalog != null,
            locationsCatalog: _locationsCatalog,
            locationsCatalogBusy: _locationsCatalogBusy,
            readingStatus: connectionPresentation.experience.phase == ConnectionExperiencePhase.preparing,
            locationsCatalogError: _locationsCatalogError,
            locationsUsingCache: _locationsUsingCache,
            locationsCachedAt: _clientExperience.locationsCachedAt,
            onRefreshLocationsCatalog: () {
              unawaited(_refreshLocationsCatalog(measureDevice: true, forceTransportCatalog: true));
            },
            preferredNodeCode: draft.profile.preferredNodeCode,
            preferredVariantId: draft.profile.preferredVariantId,
            nodePreferenceBusy: _nodePreferenceBusy || _connectionManager._applyingSettings || _runtimeBusy,
            onAutomaticLocationSelected: _setAutomaticLocation,
            onPreferredNodeSelected: _setPreferredLocation,
            favoriteNodeCodes: _clientExperience.favoriteNodeCodes,
            favoriteCountryCodes: _clientExperience.favoriteCountryCodes,
            onFavoriteCountryToggle: (code) => _toggleFavoriteLocation(code, country: true),
            onIncident: _showIncident,
            recentNodeCodes: _clientExperience.recentNodeCodes,
            onFavoriteNodeToggle: _toggleFavoriteLocation,
            onMtsBridge: widget.appContext.hostPlatform == HostPlatform.android && !_mtsBridgeBusy
                ? () => unawaited(_openMtsBridge()) : null,
            mtsBridgeRunning: _mtsBridgeRunning,
          ),
      (context) => _RulesSection(
            appContext: widget.appContext,
            onBack: _closePage,
            target: _ruleTarget,
            selectedRouteMode: _selectedRouteMode,
            draftMode: draft.mode,
            pendingChanges: _settingsPanel(rules: true),
            selectedAppIds: draft.apps,
            singleAppLabel: _labelForSingleApp(draft),
            onPickAndroidApps: _pickAndroidApps,
            routingPreferences: draft.routing,
            onRouteModeSelected: _connectionManager.stageRoute,
            onSelectedAppsAdded: _connectionManager.stageApps,
            onSelectedAppRemoved: _connectionManager.unstageApp,
            onRuAppPresetApplied: _applyRuAppPreset,
            loadVerifiedCatalogApps: _routingCatalogEnabled && widget.appContext.hostPlatform == HostPlatform.android
                ? _loadVerifiedCatalogDirectApps : null,
            loadCatalogPreview: _routingCatalogEnabled ? _loadRoutingCatalogPreview : null,
            loadSmartDnsProviders: _bootstrapper is AppFirstSmartAccessService &&
                (_bootstrapper as AppFirstSmartAccessService).smartAccessEnabled
                ? _loadSmartDnsProviders : null,
            smartDnsEligible: _connectionManager._smartAccessEligible,
            catalogPreviewIdentity: (
              _selectedRouteMode, _managedProfileRevision, _freeProfileAccess?.accessState,
              _runtimeSnapshot?.routingCatalogWindowVersion, identityHashCode(_bootstrapper),
              _connectionManager._subscriptionInfo?.smartAccessEligible,
            ),
            onEditCatalogServices: _selectiveServicesAvailable ? _editCatalogServices : null,
            catalogServicesBusy: _runtimeBusy,
            smartDnsActive: _selectedRouteMode == RouteMode.selectiveServices &&
                !_managedProfileDirty && _runtimeSnapshot?.phase == RuntimePhase.running &&
                (_connectionManager._connectionCoordinator.activeSmartAccessLeases?.leases.isNotEmpty ?? false),
            onRoutingPreferencesChanged: _setRoutingPreferences,
            connectionActive: _runtimeSnapshot?.phase == RuntimePhase.running,
            windowsLocalDpiReady: _runtimeSnapshot?.windowsLocalDpiAdmissionVersion == 1,
            onReadCurrentWifi: _readCurrentWifi,
            onRequestWifiPermission: _requestCurrentWifiPermission,
            onOpenVpnSettings: _openSystemVpnSettings,
            onRoutingLessonCompleted: () {
              unawaited(_reportRoutingLessonCompleted());
            },
          ),
    ];

    final isDesktopShell = switch (widget.appContext.hostPlatform) {
      HostPlatform.windows || HostPlatform.linux || HostPlatform.macos => true,
      HostPlatform.android || HostPlatform.ios => false,
    };

    final disableAnimations = MediaQuery.maybeOf(context)?.disableAnimations ??
        WidgetsBinding.instance.platformDispatcher.accessibilityFeatures
            .disableAnimations;
    final tabIndex = _selectedIndex < SeedTab.locations.index ? _selectedIndex : _pageReturnIndex;
    void select(int index) => _selectTab(SeedTab.values[index]);
    final shell = _desktop ? _DesktopShell(
      selectedIndex: _selectedIndex, tabIndex: tabIndex, sectionBuilders: sectionBuilders,
      onSelected: select, onClosePage: _closePage, onNotifications: _openNotificationsInbox,
      unread: _notificationsUnread,
      access: _accountSessionCoordinator.loginRecoveryRequired ? 'Восстановить вход'
          : _accessShortValue(widget.appContext, _bonusSummary,
              _accountSessionCoordinator.freeProfileAccessForDisplay, _subscriptionInfo),
    ) : _MobileShell(
      selectedIndex: _selectedIndex, tabIndex: tabIndex, sectionBuilders: sectionBuilders,
      onSelected: select, onClosePage: _closePage,
    );
    final supportModeView = _supportModeController.view;
    final shellWithSupportMode = supportModeView.active
        ? Column(
            children: [
              PokrovPersistentSupportModeBanner(
                view: supportModeView,
                onOpenDiagnostics: _openDiagnostics,
                onDisable: () => unawaited(_disableSupportModeFromBanner()),
              ),
              Expanded(child: shell),
            ],
          )
        : shell;

    // Edge-to-edge system chrome: transparent bars with icon brightness
    // following the active theme. Android reads this annotation; desktop
    // hosts ignore it.
    final isDarkTheme = Theme.of(context).brightness == Brightness.dark;
    final overlayStyle =
        (isDarkTheme ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
            .copyWith(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarContrastEnforced: false,
    );

    return _MotionScope(
      key: const ValueKey('motion-policy'),
      disableAnimations: disableAnimations,
      child: Shortcuts(
        key: const ValueKey('desktop-shell-shortcuts'),
        shortcuts: isDesktopShell && _firstLaunchStep == _FirstLaunchStep.ready
            ? _desktopNavigationShortcuts()
            : const <ShortcutActivator, Intent>{},
        child: Actions(
          actions: <Type, Action<Intent>>{
            _SelectSeedTabIntent: CallbackAction<_SelectSeedTabIntent>(
              onInvoke: (intent) {
                _selectTab(intent.tab);
                return null;
              },
            ),
          },
          // A hidden search field relinquishes focus to its nearest scope.
          // Keep that scope inside the shell so Escape still reaches the page.
          child: FocusScope(
            key: const ValueKey('desktop-shell-focus-root'),
            autofocus: true,
            onKeyEvent: isDesktopShell && _selectedIndex >= SeedTab.locations.index ? (_, event) {
              if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
                _closePage();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            } : null,
            child: AnnotatedRegion<SystemUiOverlayStyle>(
              value: overlayStyle,
              child: Scaffold(
                extendBody: !isDesktopShell,
                body: _SeedBackdrop(
                  child: SafeArea(
                    child: Stack(
                      children: [
                        // Keep the dashboard out of hit testing and the
                        // accessibility tree until the user can actually use it.
                        if (_firstSessionCoordinator.isReady)
                          Positioned.fill(key: const ValueKey('active-shell'), child: shellWithSupportMode),
                        Positioned.fill(
                          child: AnimatedSwitcher(
                            duration:
                                _firstLaunchExitAnimated && !disableAnimations
                                    ? _MotionTokens.standard
                                    : Duration.zero,
                            switchInCurve: _MotionTokens.emphasized,
                            switchOutCurve: _MotionTokens.emphasized,
                            transitionBuilder: (child, animation) =>
                                FadeTransition(
                              opacity: animation,
                              child: ScaleTransition(
                                scale: Tween<double>(
                                  begin: 1.02,
                                  end: 1,
                                ).animate(animation),
                                child: child,
                              ),
                            ),
                            child: _firstSessionCoordinator.isRestore && _windowsQrLogin
                                ? _DeviceLinkScreen(
                                    key: const ValueKey('first-launch-qr-screen'),
                                    links: _deviceLinks!,
                                    platform: widget.appContext.hostPlatform.name,
                                    purpose: 'login',
                                    onBack: () => setState(() => _windowsQrLogin = false),
                                    onReceive: _receiveDeviceLink,
                                    notice: _firstSessionCoordinator.acquisitionState == FirstSessionAcquisitionState.idle
                                        ? null : _FirstLaunchAcquisitionNotice(state: _firstSessionCoordinator.acquisitionState),
                                  )
                                : _firstLaunchStep != _FirstLaunchStep.ready
                                ? _FirstLaunchGate(
                                    appContext: widget.appContext,
                                    diagnostics: _detailedConnectionDiagnostics,
                                    step: _firstLaunchStep,
                                    acquisitionState: _firstSessionCoordinator
                                        .acquisitionState,
                                    restoreCodeController:
                                        _firstLaunchRestoreCodeController,
                                    busy: _firstLaunchBusy,
                                    onNewUser: _startTrialAndConnect,
                                    onReturningUser: _openFirstLaunchRestore,
                                    onQrLogin: _deviceLinks != null && widget.appContext.hostPlatform == HostPlatform.windows
                                        ? () => setState(() => _windowsQrLogin = true) : null,
                                    onTransfer: _transferAction == null ? null : _openPhoneImport,
                                    onBackupLogin: _deviceLinks == null ? null : () => _openRecoveryCode(signIn: true),
                                    onGuestHelp: _openGuestRecovery,
                                    onBack: _backToFirstLaunchChoice,
                                    onRedeemCode: _redeemFirstLaunchRestoreCode,
                                    onOpenTelegram: _openDevicePairingBot,
                                    onEmailRecovery: _accountActionService == null
                                        ? null : _openEmailSessionRecovery,
                                    onOpenCabinet: () =>
                                        _openCabinetWithHandoff(
                                      widget.appContext.cabinetUrl,
                                    ),
                                  )
                                : const SizedBox.shrink(
                                    key: ValueKey('first-launch-gate-exited'),
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Advanced mode asks about device scope before the first live connection.
/// The selected [RouteMode] continues through the existing managed-profile
/// resolution path, which persists the device policy server-side.
