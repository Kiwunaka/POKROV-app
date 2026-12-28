part of pokrov_app_shell;

/// Owns the native runtime and every connection attempt. UI sends commands and
/// listens to this owner; host calls and recovery never depend on a widget State.
enum ConnectionPhase {
  preparing,
  probing,
  activating,
  connected,
  recovering,
  actionRequired,
  disconnecting,
  disconnected
}

const _windowsServiceProfileIdentityOrigin = 'windows_service_stage_request_sha256';

bool _isWindowsAutoRoute(ManagedProfileCacheInputs inputs) =>
    inputs.hostPlatform == HostPlatform.windows && inputs.preferredNodeCode.isEmpty &&
    inputs.preferredCountryCode.isEmpty && inputs.preferredCandidateRef.isEmpty;

enum _NativeRecoveryBlockReason {
  phaseMismatch, actionInFlight, accessDenied, boundTransport, proofUnavailable,
  pendingOwnerMissing, commandChanged, profileInputsChanged, candidateMismatch,
  proofNotFresh, profileDirty, activeCandidateMismatch, failedSnapshotInvalid,
  failedGuardRetained, failedBoundTransport, digestMismatch, sourceMissing, sourceMismatch,
}

/// Independent native observations; missing route counts remain unknown.
class ConnectionStatus {
  const ConnectionStatus(
      {required this.attemptId,
      required this.phase,
      required this.transport,
      required this.routes,
      required this.dns,
      required this.egress,
      this.runtimeStatsDelivery});
  final int attemptId;
  final ConnectionPhase phase;
  final RuntimePhase? transport;
  final ({int? ipv4, int? ipv6, bool profileDirty}) routes;
  final ({RuntimeDiagnosticState state, bool? ready}) dns;
  final ({bool? validated, bool? required, bool? transportProofPending}) egress;
  final RuntimeStatsDeliveryReceipt? runtimeStatsDelivery;
}

class ConnectionManager extends ChangeNotifier {
  ConnectionManager({
    required SeedAppContext appContext,
    required PokrovRuntimeEngine runtimeEngine,
    required ManagedProfileBootstrapper bootstrapper,
    required AccountSessionCoordinator accountSessionCoordinator,
    required FirstSessionCoordinator firstSessionCoordinator,
    required PokrovClientExperienceStore clientExperienceStore,
    required PokrovFileConnectHintStore connectHintStore,
    PokrovClientObservability? observability,
    Future<CandidateRankerShadow>? candidateRankerShadow,
    Duration actionTimeout = const Duration(seconds: 18),
    PokrovWifiProbe? currentWifiProbe,
    PokrovForegroundConnectPolicy? foregroundConnectPolicy,
    PokrovWindowsTunnelAuthorizer? windowsTunnelAuthorizer,
    required Future<bool> Function() authorizeAndroidConnect,
    required Future<bool> Function() refreshSubscription,
    required void Function(String, PokrovSnackTone) onNotice,
  })  : _appContext = appContext,
        _runtimeEngine = runtimeEngine,
        _bootstrapper = bootstrapper,
        _accountSessionCoordinator = accountSessionCoordinator,
        _firstSessionCoordinator = firstSessionCoordinator,
        _clientExperienceStore = clientExperienceStore,
        _connectHintStore = connectHintStore,
        _observability = observability,
        _actionTimeout = actionTimeout,
        _currentWifiProbe = currentWifiProbe,
        _foregroundConnectPolicy = foregroundConnectPolicy ?? setPokrovForegroundConnectPolicy,
        _windowsTunnelAuthorizer = windowsTunnelAuthorizer,
        _authorizeAndroidVpnConnect = authorizeAndroidConnect,
        _refreshSubscriptionInfo = refreshSubscription,
        _onNotice = onNotice {
    if (candidateRankerShadow != null) {
      _candidateRankerReady = candidateRankerShadow.then((observer) {
        if (_disposed) return;
        _candidateSelector.rankerShadow = observer;
      }).catchError((Object _) {
        _candidateRankerLoadFailed = true;
      });
    }
    _selectedRouteMode = appContext.runtimeProfile.defaultRouteMode;
    _connectionCoordinator = ConnectionCoordinator(
      primaryConnectEnabled: _canPrimaryConnect,
      actionTimeout: actionTimeout,
      captureTransportRoutingIntent: _captureTransportRoutingIntent,
      persistTransportRestrictions: _persistTransportRestrictions,
      enrollTransportRuntimeControl: _enrollTransportRuntimeControl,
      prepareTransportPayload: _prepareTransportPayload,
    );
    _managedProfileLifecycle = ManagedProfileLifecycle(
      invalidateProfile: _runtimeEngine.invalidateManagedProfile,
      invalidateOnHost: () => appContext.hostPlatform == HostPlatform.android,
      timeout: () => actionTimeout,
      onInvalidated: (snapshot) => _update(() => _runtimeSnapshot = snapshot),
    );
    if (appContext.hostPlatform == HostPlatform.windows ||
        appContext.hostPlatform == HostPlatform.linux) {
      _diagnosticsCoordinator
          .startRuntimePolling(_refreshDesktopRuntimeSnapshot);
    }
  }

  final SeedAppContext _appContext;
  final PokrovRuntimeEngine _runtimeEngine;
  final trafficSession = TunnelSession();
  _VpnSettings? _pendingSettings;
  _VpnSettings? _workingSettings;
  String? _verifiedPreviousDigest;
  bool _applyingSettings = false;
  bool _settingsFailed = false;
  int _settingsCommand = 0;
  bool _restoringSettings = false;
  int _settingsOwner = 0;
  ClientLocationsCatalog? _locationsCatalog;
  (int, String)? _limitedCandidate;
  _UdpUpgradeSearch? _udpSearch;
  _ExitContinuity? _exitContinuity;
  _RouteAlternative? _temporaryRoute;
  bool _pendingRebootNotice = false;
  String? _announcedServiceCountry;
  _RouteAlternative? _routeOffer;

  ({String label, Future<void> Function() connect})? get routeAlternative {
    final offer = _routeOffer;
    if (offer == null || !_canOfferRoute || _runtimeBusy || _activePhase != ConnectionPhase.actionRequired) return null;
    return (label: offer.label, connect: () => _acceptAlternative(offer));
  }
  bool _nodePreferenceBusy = false;
  AppFirstNodePreferenceService? get _nodePreferenceService =>
      _bootstrapper is AppFirstNodePreferenceService
          ? _bootstrapper as AppFirstNodePreferenceService
          : null;
  ClientLocationsCatalog? get locationsCatalog => _locationsCatalog;
  bool get nodePreferenceBusy => _nodePreferenceBusy;
  void updateLocationsCatalog(ClientLocationsCatalog? catalog) {
    _locationsCatalog = catalog;
  }

  void markProfileDirty() {
    _managedProfileDirty = true;
  }

  Future<void> invalidateAccountSession() async {
    _clearRouteAlternative();
    _clearSettings();
    trafficSession.stop();
    _connectionDiagnostic = null;
    _managedProfileDirty = true;
    _confirmedCandidate = null;
    _transportCatalog = null;
    _requestedCountryCatalog = null;
    _cachedWhitelistCandidates = const [];
    _candidateRef = null;
    _stagedCacheInputs = null;
    _stagedProfileCacheEntryId = '';
    _invalidateQuickSettingsProfile();
    try {
      await _replaceCommand(() async {
        await _disconnectProtectedHandoff();
        // An old native stage may have completed while cancellation settled.
        // Clear its reusable profile again before admitting the new account.
        _invalidateQuickSettingsProfile();
        if (!await _waitForQuickSettingsInvalidation(_managedProfileRevision)) {
          throw const BootstrapFailure(
            'Не удалось удалить настройки прежнего аккаунта. Повтори отключение POKROV.',
            code: 'account_profile_invalidation_unconfirmed');
        }
      });
      if (_clientExperienceLoaded && _canUseAutomaticWhitelist(_managedProfileCacheInputs)) {
        unawaited(_refreshManagedProfileCache());
      }
    } on Object {
      _activePhase = ConnectionPhase.actionRequired;
      _runtimeHeadline = _connectionFailureMessage =
          'Остановка прежнего аккаунта не подтверждена. Повтори отключение POKROV.';
      _publish();
    }
  }

  void selectCatalogServices(Set<String> selection) {
    _update(() {
      _selectedRouteMode = RouteMode.selectiveServices;
      _clientExperience = _clientExperience.copyWith(
          firstRouteScopeConfirmed: true,
          firstRouteScopeMode: RouteMode.selectiveServices,
          routingPreferences: _clientExperience.routingPreferences
              .copyWith(selectedCatalogServiceIds: selection));
      markUserProfileChange();
      _runtimeHeadline =
          'Режим и сервисы сохранены. Применим при следующем подключении.';
    });
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
  }

  Future<WarpRuntimePolicy?> loadWarpPolicy() async {
    if (_warpPolicyBusy) return null;
    if (_managedWarpPolicy.canOfferRuntime) return _managedWarpPolicy;
    _update(() => _warpPolicyBusy = true);
    try {
      await _resolveManagedProfile();
      return _disposed ? null : _managedWarpPolicy;
    } on BootstrapFailure catch (error) {
      if (!_disposed) {
        _update(() => _runtimeHeadline = error.message);
        _notify(error.message, tone: PokrovSnackTone.danger);
      }
      return null;
    } finally {
      if (!_disposed) _update(() => _warpPolicyBusy = false);
    }
  }

  void markUserProfileChange() {
    _smartAccessRouteProfile = null;
    _cachedWhitelistCandidates = const [];
    _managedProfileDirty = true;
    _cachedProfileFallbackGate.markUserChange();
  }

  Future<void> denyAccess() {
    _clearRouteAlternative();
    _cachedProfileFallbackGate.markAuthorizationDenied();
    _managedProfileDirty = true;
    _accessDenialPending = true;
    return _enforceKnownAccessDenial();
  }

  void updateExperience(PokrovClientExperienceState value) {
    _clientExperience = value;
    _startAndroidNetworkPolicyObservation();
  }

  void markExperienceLoaded() {
    _clientExperienceLoaded = true;
    _startAndroidNetworkPolicyObservation();
    if (_cacheRefreshTimer == null && _bootstrapper is CachedManagedProfileBootstrapper) {
      unawaited(_refreshManagedProfileCache());
      _cacheRefreshTimer = Timer.periodic(const Duration(hours: 6), (_) => unawaited(_refreshManagedProfileCache()));
    }
    if (_networkContextTimer == null &&
        const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) &&
        _bootstrapper is AppFirstRuntimeBootstrapper) {
      _networkContextTimer = Timer.periodic(const Duration(hours: 1), (_) =>
          unawaited((_bootstrapper as AppFirstRuntimeBootstrapper).refreshNetworkContext(hostPlatform: _appContext.hostPlatform)));
    }
  }

  Future<bool> refreshTransportCatalog({bool force = false}) {
    if (!force) return _transportCatalog == null ? _refreshManagedProfileCache() : Future<bool>.value(true);
    return _explicitCatalogRefresh ??= () async {
      try {
        await _cacheRefreshCompletion?.future;
        final revision = _managedProfileRevision;
        var refreshed = await _refreshManagedProfileCache();
        // A country change discards the old result. Finish the explicit action
        // with one refresh for the latest choice, coalescing repeated taps.
        if (revision != _managedProfileRevision) refreshed = await _refreshManagedProfileCache();
        return refreshed;
      } finally {
        _explicitCatalogRefresh = null;
      }
    }();
  }

  Future<bool> prepareLocationsTransportCatalog() async {
    if ((_appContext.hostPlatform == HostPlatform.android ||
        _appContext.hostPlatform == HostPlatform.windows) && !_runtimeBusy) {
      try {
        // Opening the list only observes the running connection. The operation
        // generation fences commands, and a newer observation wins over this one.
        final previous = _runtimeSnapshot;
        final current = await _withRuntimeActionTimeout('snapshot', _runtimeEngine.snapshot);
        if (_disposed || _runtimeBusy) return false;
        if (identical(previous, _runtimeSnapshot)) {
          if (!retainsProtection && !current.protectionRetained && !current.connectionPending &&
              current.canInitialize && (current.phase == RuntimePhase.artifactReady ||
                  current.phase == RuntimePhase.configStaged && current.coreVersion == null)) {
            await _runRuntimeAction(() => _withRuntimeActionTimeout('initialize', _runtimeEngine.initialize));
          } else {
            _update(() => _runtimeSnapshot = current);
          }
        }
      } on Object {
        return false;
      }
    }
    return refreshTransportCatalog(force: true);
  }

  Future<void> prepareWhitelistConnections() async {
    final service = _bootstrapper;
    if (service is AppFirstRuntimeBootstrapper) {
      final inputs = _managedProfileCacheInputs;
      final revision = _managedProfileRevision;
      final features = _runtimeSnapshot?.availableTransportFeatures;
      final cached = await service.loadCachedWhitelistCandidates(inputs,
          runtimeFeatures: features == null || features.isEmpty ? null : features,
          coreRelease: _runtimeSnapshot?.coreVersion);
      if (_disposed || revision != _managedProfileRevision) return;
      _update(() => _cachedWhitelistCandidates = cached);
    }
    await prepareLocationsTransportCatalog();
  }

  Future<bool> _refreshManagedProfileCache({bool alternativesOnly = false, String? startingRef}) async {
    final generation = _connectionCoordinator.operationGeneration;
    if (alternativesOnly && _cacheRefreshInFlight) await _cacheRefreshCompletion?.future;
    if (!_connectionCoordinator.ownsOperation(generation)) return false;
    if (_disposed || (_runtimeBusy && startingRef == null) || _cacheRefreshInFlight) return false;
    final service = _bootstrapper;
    if (service is AppFirstRuntimeBootstrapper && service.invitationNetworkDeferred) return false;
    if (service is! CachedManagedProfileBootstrapper) return false;
    final features = _runtimeSnapshot?.availableTransportFeatures ?? const <RuntimeTransportFeature>{};
    // Before Core initialization, a legacy-only request would replace the
    // existing full catalog. Connect refreshes with the loaded capabilities.
    if (features.isEmpty) return false;
    _cacheRefreshInFlight = true;
    final completion = Completer<void>();
    _cacheRefreshCompletion = completion;
    final inputs = _managedProfileCacheInputs;
    final profileRevision = _managedProfileRevision;
    final coreRelease = _runtimeSnapshot?.coreVersion;
    final otherCountry = _selectingAnotherCountry(inputs.preferredCountryCode);
    final selectedCandidateRef = otherCountry || usingWhitelistTransport && inputs.whitelist.isEmpty
        ? '' : startingRef ?? _activeCandidateRef ?? '';
    void publishCatalog(TransportCandidateCatalog catalog) {
      if (otherCountry) {
        _requestedCountryCatalog = catalog;
      } else {
        _transportCatalog = catalog;
      }
    }
    final finished = Completer<void>();
    final cancelled = Future.any<void>([
      _connectionCoordinator.whenOperationChanges(generation), finished.future,
    ]);
    var active = true;
    bool current() => active && !_disposed && _connectionCoordinator.ownsOperation(generation) &&
        profileRevision == _managedProfileRevision;
    try {
      return await () async {
        final migration = _connectionPreferenceMigration;
        if (migration != null) await migration;
        if (!current()) return false;
        final cached = await (service as CachedManagedProfileBootstrapper).loadCachedManagedProfile(inputs,
            selectedCandidateRef: selectedCandidateRef, runtimeFeatures: features, coreRelease: coreRelease);
        if (!current()) return false;
        if (cached?.transportCatalog != null) {
          _update(() => publishCatalog(cached!.transportCatalog!));
        }
        await (service as CachedManagedProfileBootstrapper).refreshCachedManagedProfile(
          inputs,
          runtimeFeatures: features,
          coreRelease: coreRelease,
          cancelled: cancelled,
          selectedCandidateRef: selectedCandidateRef,
          alternativesOnly: alternativesOnly,
        );
        if (!current()) return false;
        final refreshed = await (service as CachedManagedProfileBootstrapper).loadCachedManagedProfile(inputs,
            selectedCandidateRef: selectedCandidateRef, runtimeFeatures: features, coreRelease: coreRelease);
        final catalog = refreshed?.transportCatalog;
        if (!current() || catalog == null) return false;
        if (_outageGeneration == generation && refreshed?.outageProbeOnly == false) {
          _outageGeneration = null;
          _outageRetry?.cancel();
        }
        _update(() => publishCatalog(catalog));
        if (!_runtimeBusy) unawaited(_publishRecoveryProfiles(generation));
        if (service is AppFirstRuntimeBootstrapper) {
          await service.prefetchWhitelistProfiles(inputs, catalog, runtimeFeatures: features,
              coreRelease: coreRelease, cancelled: cancelled);
        }
        return current();
      }().timeout(_actionTimeout);
    } on BootstrapFailure catch (error) {
      if (current() && const {'active_access_required', 'device_revoked', 'account_unavailable',
          'device_credential_changed', 'managed_profile_access_denied'}.contains(error.code)) {
        await denyAccess();
        if (startingRef != null && current() && canCancel) await _cancelPrimaryConnect();
      } else if (startingRef != null && current() && _isTransientProfileFailure(error)) {
        await _classifyOfflineFailure(generation);
        if (current()) _publish();
      }
      return false;
    } on Object {
      // A metadata refresh never interrupts a working connection.
      return false;
    } finally {
      active = false;
      finished.complete();
      _cacheRefreshInFlight = false;
      completion.complete();
      if (identical(_cacheRefreshCompletion, completion)) _cacheRefreshCompletion = null;
    }
  }

  void setConnectHintDismissed(bool value) {
    _connectHintDismissed = value;
  }

  void setNotice(String? value) {
    _runtimeHeadline = value;
  }

  void restoreConnectionPreferences(
      PokrovClientExperienceState value, Map<String, DateTime> quarantine) {
    _clientExperience = value;
    _startAndroidNetworkPolicyObservation();
    _selectedAppIds
      ..clear()
      ..addAll(value.selectedAppIds);
    _preferredNodeCode = value.preferredNodeCode;
    _preferredVariantId = value.preferredVariantId;
    if (_preferredNodeCode.isNotEmpty || value.preferredCountryCode.isNotEmpty || value.preferredCandidateRef.isNotEmpty)
      _cachedProfileFallbackGate.markUserChange();
    _automaticNodeQuarantineUntil
      ..clear()
      ..addAll(quarantine);
    final mode = value.firstRouteScopeMode;
    if (value.firstRouteScopeConfirmed &&
        mode != null &&
        (mode == RouteMode.selectiveServices ||
            _appContext.runtimeProfile.supportedRouteModes.contains(mode))) {
      _selectedRouteMode = mode;
    }
    if ((value.preferredNodeCode.isNotEmpty && (value.interfaceMode != PokrovInterfaceMode.advanced ||
            value.preferredCandidateRef.isNotEmpty || value.preferredCountryCode.isNotEmpty)) ||
        (value.interfaceMode == PokrovInterfaceMode.simple && value.preferredCandidateRef.isNotEmpty)) {
      final previous = _managedProfileCacheInputs;
      final node = value.preferredCandidateRef.isNotEmpty
          ? value.preferredCandidateRef.split(':').first : value.preferredNodeCode;
      var country = value.preferredCountryCode;
      if (country.isEmpty && node != 'warp') {
        for (final location in value.cachedLocations?.countries ?? const <ClientLocationCountry>[]) {
          if (location.cities.any((city) => city.code == node)) {
            country = location.code;
            break;
          }
        }
        // Legacy node names use country prefixes; DE2 is the second German node.
        if (country.isEmpty) country = _locationCountryCodeFromNode(
            node.replaceFirst(RegExp(r'\d+$'), ''), '');
      }
      _preferredNodeCode = '';
      _preferredVariantId = 'direct';
      _clientExperience = value.copyWith(preferredCountryCode: country,
          preferredNodeCode: '', preferredVariantId: 'direct', preferredCandidateRef: '');
      final current = _managedProfileCacheInputs;
      _connectionPreferenceMigration = () async {
        final cache = _bootstrapper;
        if (cache is AppFirstRuntimeBootstrapper) {
          await cache.migrateCachedManagedProfileInputs(previous, current);
        }
        if (!_disposed) _queueClientExperienceWrite();
      }();
    }
  }

  final ManagedProfileBootstrapper _bootstrapper;
  final AccountSessionCoordinator _accountSessionCoordinator;
  final FirstSessionCoordinator _firstSessionCoordinator;
  final PokrovClientExperienceStore _clientExperienceStore;
  final PokrovFileConnectHintStore _connectHintStore;
  final PokrovClientObservability? _observability;
  final Duration _actionTimeout;
  Duration get _candidateWorkTimeout => _actionTimeout < const Duration(seconds: 6)
      ? _actionTimeout : const Duration(seconds: 6);
  final PokrovWifiProbe? _currentWifiProbe;
  final PokrovForegroundConnectPolicy _foregroundConnectPolicy;
  RuntimeCandidateNetwork? _candidatePhysicalNetwork;
  RuntimeCandidateNetwork? _activePhysicalNetwork;
  RuntimeCandidateNetwork? _lastAndroidNetwork;
  String? _blockedAutomaticNetworkKey;
  bool _automaticStopNeedsNetworkKey = false;
  String? _lastAutomaticWifiContext;
  bool _physicalNetworkObservationInFlight = false;
  bool _foregroundAutoConnect = false;
  final PokrovWindowsTunnelAuthorizer? _windowsTunnelAuthorizer;
  final Future<bool> Function() _authorizeAndroidVpnConnect;
  final Future<bool> Function() _refreshSubscriptionInfo;
  final void Function(String, PokrovSnackTone) _onNotice;
  late final ConnectionCoordinator _connectionCoordinator;
  late final ManagedProfileLifecycle _managedProfileLifecycle;
  final _diagnosticsCoordinator = DiagnosticsCoordinator();
  final _cachedProfileFallbackGate = CachedProfileFallbackGate();
  bool _disposed = false;
  int _commandNumber = 0;
  Future<void>? _commandTail;
  Future<void>? _cancellation;
  final Set<Future<Object?>> _runtimeActionsInFlight = {};
  ConnectionPhase? _activePhase;
  static const _initialProfilePreparationTimeout = Duration(seconds: 40);
  static const _dnsCandidateSelectionTimeout = Duration(seconds: 30);
  static const _nativeConnectSettlementTimeout = Duration(seconds: 81);
  Duration _dnsCandidateTimeoutFor(ManagedProfileCacheInputs inputs) =>
      inputs.hostPlatform == HostPlatform.android && inputs.preferredCandidateRef.isNotEmpty
          ? const Duration(seconds: 60)
          : _dnsCandidateSelectionTimeout;

  Duration _ordinaryCandidateProbeTimeout(
      ManagedProfileCacheInputs inputs, {required bool initialAndroidPreparation}) {
    if (inputs.hostPlatform == HostPlatform.android && initialAndroidPreparation) {
      return const Duration(seconds: 12);
    }
    // A country-scoped Windows probe needs time for both the 64 KiB proof
    // and the reserve responder if the primary stalls.
    if (inputs.hostPlatform == HostPlatform.windows && inputs.preferredCountryCode.isNotEmpty) {
      return const Duration(seconds: 8);
    }
    return const Duration(seconds: 4);
  }
  ({int command, Stopwatch clock, Duration timeout, Completer<void> expired,
    void Function() expire, void Function() close, void Function(bool) waitForAccess})? _connectDeadline;

  static const _automaticNodeQuarantineTtl = Duration(minutes: 15);
  static const _maxAutomaticNodeQuarantineEntries = 8;
  static const _maxAutomaticFailoverAttempts = 2;
  Timer? _transportPolicyTimer;
  Completer<void>? _transportPolicyCancelled;
  bool _transportPolicyRefreshInFlight = false;
  String? _lastHealthyTransportPath;
  final _protectionRuntimeSnapshot = ValueNotifier<RuntimeSnapshot?>(null);
  final _preparedSmartAccessGrants = Expando<List<VerifiedSmartAccessLease>>();
  final _preparedCatalogPolicies = Expando<CatalogDomainPolicy>();
  ({CatalogDomainPolicy policy, String digest})? _smartAccessRouteProfile;
  String? _pendingFirstProviderQaAdmissionId;
  String? _startedFirstProviderQaAdmissionId;
  ({VerifiedFirstProviderQaPermit permit, int generation, int profileRevision,
    String transportCandidateRef, String? profileDigest, String? requestId})? _activeFirstProviderQa;
  RuntimeSmartAccessReadiness? _firstProviderQaReadiness;
  bool _firstProviderQaProofClosed = false;
  bool? _firstProviderQaNativeGuardClosed;
  bool _firstProviderQaControlConfirmed = false;
  Map<String, Object?>? _firstProviderQaControlDiagnostic;
  bool _smartAccessRefreshInFlight = false;
  int? _smartAccessRenewalEnrollmentGeneration;
  String? _smartAccessRenewalEnrollmentProfile;
  final _smartAccessRenewalEnrollments =
      <String, ({String leaseId, DateTime expiresAt})>{};
  late final _smartAccessRuntimeStore =
      SmartAccessRuntimeStore(platform: _appContext.hostPlatform.name);

  AppFirstWarpActionService? get _warpActionService =>
      _bootstrapper is AppFirstWarpActionService
          ? _bootstrapper as AppFirstWarpActionService
          : null;
  AppFirstExperienceService? get _experienceService =>
      _bootstrapper is AppFirstExperienceService
          ? _bootstrapper as AppFirstExperienceService
          : null;
  AppFirstFirstSessionEventService? get _firstSessionEventService =>
      _bootstrapper is AppFirstFirstSessionEventService
          ? _bootstrapper as AppFirstFirstSessionEventService
          : null;
  FreeProfileAccess? get _freeProfileAccess =>
      _accountSessionCoordinator.freeProfileAccess;
  set _freeProfileAccess(FreeProfileAccess? value) =>
      _accountSessionCoordinator.updateFreeProfileAccess(value);
  ClientSubscriptionInfo? get _subscriptionInfo =>
      _accountSessionCoordinator.subscriptionInfo;
  set _subscriptionInfo(ClientSubscriptionInfo? value) =>
      _accountSessionCoordinator.updateSubscriptionInfo(value);
  _FirstLaunchStep get _firstLaunchStep =>
      _firstSessionCoordinator._stepForView;
  bool get _managedProfileDirty => _managedProfileLifecycle.dirty;
  set _managedProfileDirty(bool value) =>
      _managedProfileLifecycle.dirty = value;
  int get _managedProfileRevision => _managedProfileLifecycle.revision;
  RuntimeSnapshot? get _runtimeSnapshot => _connectionCoordinator.snapshot;
  set _runtimeSnapshot(RuntimeSnapshot? value) {
    final hadCapabilities = _runtimeSnapshot?.transportCapabilities?.features.isNotEmpty == true;
    final qa = _activeFirstProviderQa;
    final engine = _runtimeEngine;
    if (qa?.requestId != null && engine is RuntimeConnectCancellation &&
        (engine as RuntimeConnectCancellation).activeConnectRequestId != qa!.requestId) {
      // An observation preserves connection/cache generation, but a different
      // native Connect cannot inherit this exact signed QA request owner.
      _activeFirstProviderQa = null;
    }
    if (value != null && _runtimeStopConfirmed(value)) {
      _announcedServiceCountry = null;
      _protectedHandoffActive = false;
      _udpSearch?.close();
      _udpSearch = null;
      _exitContinuity?.close();
      _exitContinuity = null;
      _activeCandidateRef = null;
      _pendingNativeRecovery = null;
    } else if (value?.lastFailureKind == 'protected_handoff_failed' ||
        (value?.lastFailureKind == 'connect_cancelled' && value?.phase == RuntimePhase.running)) {
      _protectedHandoffActive = true;
      _activePhase = ConnectionPhase.actionRequired;
    }
    final recoveredOwner = value != null && _reconcileHealthyNativeRecovery(value);
    final displayNodeCode = value?.activeDisplayNodeCode;
    if (_appContext.hostPlatform == HostPlatform.android &&
        value?.isCleanlyHealthy == true && displayNodeCode != null) {
      _activeNodeCode = displayNodeCode;
    }
    _connectionCoordinator.updateSnapshot(value);
    final country = value?.temporaryCountry;
    if (country != null && country != _announcedServiceCountry && value!.isCleanlyHealthy) {
      scheduleMicrotask(() {
        if (_disposed || _announcedServiceCountry == country || _runtimeSnapshot?.temporaryCountry != country ||
            _runtimeSnapshot?.isCleanlyHealthy != true) return;
        _announcedServiceCountry = country;
        _notify('Из-за перезагрузки сервера до отключения VPN вы подключены через ${_throughCountry(country, country)}.');
      });
    }
    if (value?.phase == RuntimePhase.running) {
      trafficSession.started ??= DateTime.now();
    } else if (value != null && _runtimeStopConfirmed(value)) {
      if (value.lastStopReason == 'user_requested' && !_runtimeBusy) {
        if (_temporaryRoute != null) _clearRouteAlternative();
        trafficSession.stop();
      } else {
        trafficSession.pause(DateTime.now());
      }
    }
    _protectionRuntimeSnapshot.value = value;
    if (recoveredOwner) _finalizeProvenConnection(value);
    if (_clientExperienceLoaded && _transportCatalog == null && !hadCapabilities &&
        value?.transportCapabilities?.features.isNotEmpty == true) {
      // Run after the native observation finishes its action ownership.
      unawaited(Future<void>.delayed(Duration.zero, _refreshManagedProfileCache));
    }
  }

  bool _reconcileHealthyNativeRecovery(RuntimeSnapshot current, {bool beforeReplacement = false}) {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) ||
        _disposed || !_protectedHandoffActive) return false;
    bool blocked(_NativeRecoveryBlockReason reason) => _recordNativeRecoveryBlock(current, reason);
    final phase = beforeReplacement ? ConnectionPhase.recovering : ConnectionPhase.actionRequired;
    final intent = beforeReplacement ? ConnectionTransitionIntent.recover : ConnectionTransitionIntent.none;
    if (_activePhase != phase) return blocked(_NativeRecoveryBlockReason.phaseMismatch);
    if (_runtimeIntent != intent || _runtimeActionsInFlight.isNotEmpty)
      return blocked(_NativeRecoveryBlockReason.actionInFlight);
    if (_accessDenialPending || _cachedProfileFallbackGate.authorizationDenied)
      return blocked(_NativeRecoveryBlockReason.accessDenied);
    if (current.transportLeaseActive == true) return blocked(_NativeRecoveryBlockReason.boundTransport);
    if (!_isConnectionProven(current) || current.lastFailureKind != null || current.proofObservedAt == null)
      return blocked(_NativeRecoveryBlockReason.proofUnavailable);
    final pending = _pendingNativeRecovery;
    if (pending == null || beforeReplacement && pending.replaced)
      return blocked(_NativeRecoveryBlockReason.pendingOwnerMissing);
    if (pending.command != _commandNumber) return blocked(_NativeRecoveryBlockReason.commandChanged);
    if (pending.profileRevision != _managedProfileRevision) return blocked(_NativeRecoveryBlockReason.profileInputsChanged);
    if (pending.replaced && pending.candidateRef != _candidateRef)
      return blocked(_NativeRecoveryBlockReason.candidateMismatch);
    if (!current.proofObservedAt!.isAfter(pending.failedAt)) return blocked(_NativeRecoveryBlockReason.proofNotFresh);
    if (!pending.replaced && _managedProfileDirty) return blocked(_NativeRecoveryBlockReason.profileDirty);
    if (!pending.replaced && _activeCandidateRef != pending.candidateRef)
      return blocked(_NativeRecoveryBlockReason.activeCandidateMismatch);
    // Preparation keeps the old owner; a failed native replacement instead
    // binds recovery to the acknowledged target and unchanged profile inputs.
    final failed = pending.snapshot;
    if (!_canBindNativeRecoverySnapshot(failed, replaced: pending.replaced) ||
        !failed.isCleanlyHealthy && failed.proofObservedAt != null)
      return blocked(_NativeRecoveryBlockReason.failedSnapshotInvalid);
    // Windows arms its guard on a failed periodic check. A fresh proof from
    // the same running tunnel is valid once Windows has released the guard.
    if (!pending.replaced && failed.protectionRetained && _appContext.hostPlatform == HostPlatform.android) {
      return blocked(_NativeRecoveryBlockReason.failedGuardRetained);
    }
    if (failed.transportProofPending == true || failed.transportLeaseActive == true)
      return blocked(_NativeRecoveryBlockReason.failedBoundTransport);
    final confirmed = _confirmedCandidate;
    if (!pending.replaced &&
        confirmed != null && confirmed.candidate.candidateRef == pending.candidateRef &&
        current.stagedProfileDigest == null && current.stagedConfigPath == null) {
      // The reusable profile can be cleared while the active tunnel keeps running.
      final windows = _appContext.hostPlatform == HostPlatform.windows;
      final expectedOrigin = windows ? _windowsServiceProfileIdentityOrigin : 'android_private_stage_request_sha256';
      if (current.profileIdentityOrigin != expectedOrigin || current.effectiveProfileDigest != confirmed.digest ||
          windows && (failed.profileIdentityOrigin != expectedOrigin || failed.effectiveProfileDigest != confirmed.digest)) {
        return blocked(_NativeRecoveryBlockReason.digestMismatch);
      }
    } else {
      final digest = _appContext.hostPlatform == HostPlatform.android
          ? failed.stagedProfileDigest : failed.effectiveProfileDigest;
      final source = failed.stagedProfileSource;
      final currentSource = current.effectiveProfileSource;
      if (digest == null || digest != failed.stagedProfileDigest ||
          digest != current.stagedProfileDigest || digest != current.effectiveProfileDigest) {
        return blocked(_NativeRecoveryBlockReason.digestMismatch);
      }
      if (source == null || source.revision.isEmpty || currentSource == null) {
        return blocked(_NativeRecoveryBlockReason.sourceMissing);
      }
      if (source.revision != currentSource.revision || source.origin != currentSource.origin ||
          source.protocol != currentSource.protocol) {
        return blocked(_NativeRecoveryBlockReason.sourceMismatch);
      }
    }
    // Selection can advance before preparation fails without changing Core's
    // active owner. Attribute its fresh proof to that owner, not the proposal.
    _candidateRef = pending.candidateRef;
    _protectedHandoffActive = false;
    _activePhase = null;
    _runtimeHeadline = null;
    if (pending.replaced) _managedProfileDirty = false;
    _pendingNativeRecovery = null;
    return true;
  }

  bool _canBindNativeRecoverySnapshot(RuntimeSnapshot snapshot, {bool replaced = false}) =>
      snapshot.phase == RuntimePhase.running &&
      (snapshot.hasCoreEgressProbeFailure || _appContext.hostPlatform == HostPlatform.android &&
          (const {'protected_handoff_failed', 'connect_cancelled'}.contains(snapshot.lastFailureKind) ||
              !replaced && snapshot.isCleanlyHealthy));

  bool _recordNativeRecoveryBlock(RuntimeSnapshot current, _NativeRecoveryBlockReason reason) {
    if (current.isCleanlyHealthy) {
      if (_nativeRecoveryDiagnosticCommand != _commandNumber) {
        _nativeRecoveryDiagnosticCommand = _commandNumber;
        _nativeRecoveryDiagnosticReasons.clear();
      }
      if (_nativeRecoveryDiagnosticReasons.add(reason)) {
        _recordProtectionEvent(kind: 'native_recovery_blocked',
          title: 'Подтверждение восстановления ожидается', detail: 'Причина: ${reason.name}.',
          tone: PokrovProtectionEventTone.neutral);
      }
    }
    return false;
  }

  bool get _runtimeBusy => _connectionCoordinator.actionInFlight;
  set _runtimeBusy(bool value) =>
      _connectionCoordinator.updateActionInFlight(value);
  ConnectionTransitionIntent get _runtimeIntent =>
      _connectionCoordinator.intent;
  set _runtimeIntent(ConnectionTransitionIntent value) =>
      _connectionCoordinator.updateIntent(value);
  set _connectionAttemptStartedAt(DateTime? value) =>
      _connectionCoordinator.updateAttemptStartedAt(value);
  int get _connectionAttemptNumber => _connectionCoordinator.attemptNumber;
  ConnectionDiagnosticAttempt? _connectionDiagnostic;

  void _finishConnectionDiagnostic(String outcome, {String? errorCode, int? egressDurationMs}) {
    final diagnostic = _connectionDiagnostic;
    if (diagnostic == null || diagnostic.finished) return;
    final candidate = _reportedCandidate(_candidateRef ?? _activeCandidateRef);
    unawaited(diagnostic.finish(outcome, errorCode: errorCode,
        egressDurationMs: egressDurationMs, network: _candidateNetworkClass,
        transport: _candidateTransport(candidate), node: candidate?.nodeCode ?? _stagedNodeCode));
  }

  void _recordDiagnosticEgressFailure(RuntimeSnapshot snapshot) {
    final diagnostic = _connectionDiagnostic;
    if (diagnostic == null || diagnostic.finished) return;
    diagnostic.enter(ConnectionDiagnosticStage.egress);
    diagnostic.complete('failed', errorCode: OperationalFailureMapper.connection(snapshot.lastFailureKind),
        durationMs: snapshot.egressProbeObservation?.elapsedMs);
  }

  RuntimeSnapshot? get snapshot => _runtimeSnapshot;
  ConnectionExperienceState get experience => _connectionExperience;
  ConnectionPresentation get presentation => _connectionPresentation;
  int get attemptId => _commandNumber;
  bool get busy => _runtimeBusy;
  bool get retainsProtection =>
      _protectedHandoffActive || _runtimeSnapshot?.protectionRetained == true;
  bool get _canResumeWindowsGuard {
    final snapshot = _runtimeSnapshot;
    return _appContext.hostPlatform == HostPlatform.windows &&
        !_protectedHandoffActive &&
        snapshot != null && snapshot.protectionRetained &&
        snapshot.supportsLiveConnect && !snapshot.connectionPending &&
        snapshot.phase != RuntimePhase.running && snapshot.phase != RuntimePhase.artifactMissing &&
        (snapshot.lastFailureKind == 'transition_guard_active' ||
            (snapshot.lastFailureKind == 'transition_guard_failed' &&
                snapshot.phase == RuntimePhase.configStaged && snapshot.stagedProfileDigest != null));
  }

  TransportCandidateCatalog? get transportCatalog => _transportCatalog;
  // A failed handoff keeps the active tunnel's catalog for recovery. The picker
  // still needs the choices returned for the requested country.
  TransportCandidateCatalog? _requestedCountryCatalog;
  bool _selectingAnotherCountry(String country) {
    final active = _reportedCandidate(_activeCandidateRef);
    return country.isNotEmpty && active != null &&
        active.nodeCountryCode(_transportCatalog!.candidates) != country;
  }

  TransportCandidateCatalog? get locationTransportCatalog {
    final prefs = _editing.profile;
    final country = prefs.preferredCountryCode;
    final requested = _requestedCountryCatalog;
    if (prefs.preferredCandidateRef.isNotEmpty &&
        _reportedCandidate(prefs.preferredCandidateRef) == null &&
        requested?.candidates.any((c) => c.candidateRef == prefs.preferredCandidateRef) == true) {
      return requested;
    }
    if (requested != null && _selectingAnotherCountry(country) &&
        requested.candidates.any((c) => c.nodeCountryCode(requested.candidates) == country)) {
      return requested;
    }
    return _transportCatalog;
  }
  Iterable<domain.TransportCandidate> get whitelistCandidates =>
      _cachedProfileFallbackGate.authorizationDenied ? const <domain.TransportCandidate>[] : {
        for (final candidate in _cachedWhitelistCandidates) candidate.candidateRef: candidate,
        for (final candidate in _transportCatalog?.candidates ?? const <domain.TransportCandidate>[])
          if (candidate.usesWhitelistTransport) candidate.candidateRef: candidate,
      }.values;

  bool get usingWhitelistTransport =>
      whitelistProfile(_activeCandidateRef ?? '').isNotEmpty ||
      _reportedCandidate(_activeCandidateRef)?.usesWhitelistTransport == true;
  domain.TransportCandidate? get materialCandidate {
    final catalog = _transportCatalog;
    if (catalog == null) return null;
    final ref = _activeCandidateRef ?? _candidateRef ?? catalog.selectedCandidateRef;
    return catalog.candidates
        .where((candidate) => candidate.candidateRef == ref).firstOrNull;
  }
  bool _confirmedCandidateHasCurrentBinding(RuntimeSnapshot? snapshot) {
    final confirmed = _confirmedCandidate;
    final current = _runtimeSnapshot;
    if (_disposed || _runtimeBusy || _managedProfileDirty || retainsProtection ||
        confirmed == null || current == null || snapshot == null ||
        _activeCandidateRef != confirmed.candidate.candidateRef || _candidateRef != _activeCandidateRef ||
        !_isConnectionProven(current) || !_isConnectionProven(snapshot) ||
        current.effectiveProfileSource == null || snapshot.effectiveProfileSource == null ||
        current.effectiveProfileDigest != confirmed.digest || current.stagedProfileDigest != confirmed.digest ||
        snapshot.effectiveProfileDigest != confirmed.digest || snapshot.stagedProfileDigest != confirmed.digest ||
        _activeConnectUsedWarp || confirmed.candidate.warpMode != null) return false;
    return true;
  }

  ({String transport, bool? throughBridge})? confirmedConnectionForDiagnostics(RuntimeSnapshot? snapshot) {
    if (!_confirmedCandidateHasCurrentBinding(snapshot) ||
        _confirmedCandidate!.generation != _connectionCoordinator.operationGeneration) return null;
    final confirmed = _confirmedCandidate!;
    final transport = _candidateTransport(confirmed.candidate);
    // Core can change ingress without changing the staged profile digest.
    if (_stagedCandidateVariant?.autoBridge == true &&
        _stagedCandidateVariant?.candidateRef == confirmed.candidate.candidateRef) {
      return (transport: transport, throughBridge: null);
    }
    final throughBridge = confirmed.candidate.bridgeId != null ? true
        : confirmed.candidate.deliveryEndpointId != null ||
            const {'awg', 'hysteria2'}.contains(confirmed.candidate.protocol) ? false : null;
    return transport.isEmpty ? null : (transport: transport, throughBridge: throughBridge);
  }
  String get attemptedTransportForDiagnostics => _candidateTransport(_reportedCandidate(_candidateRef));
  ({int generation, String digest, domain.TransportCandidate candidate})? _confirmedCandidate;
  TransportCandidateCatalog? _transportCatalog;
  List<domain.TransportCandidate> _cachedWhitelistCandidates = const [];
  final _candidateSelector = SmartConnectCandidateSelector();
  Future<void>? _candidateRankerReady;
  bool _candidateRankerLoadFailed = false;
  Future<void> get candidateRankerReady => _candidateRankerReady ?? Future<void>.value();
  CandidateRankerShadow? get candidateRankerShadow => _candidateSelector.rankerShadow;
  CandidateRankerDiagnosticState get candidateRankerDiagnosticState {
    final shadow = candidateRankerShadow;
    if (shadow == null) {
      if (_candidateRankerReady == null) return CandidateRankerDiagnosticState.unavailable;
      return _candidateRankerLoadFailed
          ? CandidateRankerDiagnosticState.loadFailed
          : CandidateRankerDiagnosticState.loading;
    }
    if (shadow.lastFailure != null) return CandidateRankerDiagnosticState.inferenceFailed;
    return shadow.lastComparison == null
        ? CandidateRankerDiagnosticState.ready
        : CandidateRankerDiagnosticState.compared;
  }
  String? _candidateNetworkKey;
  String? _candidateOfflineNetworkKey;
  String? _candidateNetworkClass;
  String? _candidateCarrierMccMnc;
  String? _candidateCarrierName;
  String? _candidateAccessNetworkAsn;
  String? _candidateRef;
  String? _activeCandidateRef;
  final List<Map<String, Object?>> _candidateProbeReports = [];
  RuntimeStatsDeliveryReceipt? _runtimeStatsDelivery;
  PokrovConnectionFailureDiagnostic? _connectionFailureDiagnostic;
  PokrovConnectionFailureDiagnostic? get connectionFailureDiagnostic => _connectionFailureDiagnostic;
  bool _candidateProbeReportInFlight = false;
  bool _candidateRecoveryPending = false;
  bool _protectedHandoffActive = false;
  ({int command, int profileRevision, String candidateRef, DateTime failedAt,
    bool replaced, RuntimeSnapshot snapshot})? _pendingNativeRecovery;
  int? _nativeRecoveryDiagnosticCommand;
  final _nativeRecoveryDiagnosticReasons = <_NativeRecoveryBlockReason>{};
  ManagedProfileOfflineState? _offlineState;
  ManagedProfileOfflineState? get offlineState => _offlineState;
  Timer? _cacheRefreshTimer;
  Timer? _outageRetry;
  int? _outageGeneration;
  Timer? _networkContextTimer;
  bool _cacheRefreshInFlight = false;
  int? _resumeRefreshGeneration;
  Completer<void>? _cacheRefreshCompletion;
  Future<bool>? _explicitCatalogRefresh;
  String? get headline => _runtimeHeadline;
  bool get canCancel => _connectionCoordinator.canCancelPrimaryConnect;
  ConnectionStatus get status {
    final runtime = snapshot;
    final phase = _activePhase ??
        switch (experience.phase) {
          ConnectionExperiencePhase.idle => ConnectionPhase.disconnected,
          ConnectionExperiencePhase.disconnecting =>
            ConnectionPhase.disconnecting,
          ConnectionExperiencePhase.permissionRequired ||
          ConnectionExperiencePhase.blocked ||
          ConnectionExperiencePhase.failed =>
            ConnectionPhase.actionRequired,
          ConnectionExperiencePhase.preparing => ConnectionPhase.preparing,
          ConnectionExperiencePhase.connecting ||
          ConnectionExperiencePhase.connectedUnverified =>
            ConnectionPhase.activating,
          ConnectionExperiencePhase.connectedVerified =>
            ConnectionPhase.connected,
          ConnectionExperiencePhase.reconnecting => ConnectionPhase.recovering,
        };
    return ConnectionStatus(
        attemptId: attemptId,
        runtimeStatsDelivery: _runtimeStatsDelivery,
        phase: phase,
        transport: runtime?.phase,
        routes: (
          ipv4: runtime?.ipv4RouteCount,
          ipv6: runtime?.ipv6RouteCount,
          profileDirty: _managedProfileDirty
        ),
        dns: (
          state: runtime?.dnsState ?? RuntimeDiagnosticState.unknown,
          ready: runtime?.dnsReady
        ),
        egress: (
          validated: runtime?.coreEgressValidated,
          required: runtime?.coreEgressValidationRequired,
          transportProofPending: runtime?.transportProofPending
        ));
  }

  Future<void> toggle({bool reconnectAfterDisconnect = false}) {
    if (_runtimeBusy && _connectionCoordinator.canCancelPrimaryConnect)
      return cancel();
    if (!_runtimeBusy && retainsProtection && !_canResumeWindowsGuard && !reconnectAfterDisconnect)
      return disconnect();
    if (_runtimeSnapshot?.phase == RuntimePhase.running && !reconnectAfterDisconnect) {
      _clearRouteAlternative();
      _suppressAutomaticAndroidNetwork();
    } else {
      _clearAutomaticAndroidStop();
    }
    return _replaceCommand(() {
      _smartAccessRouteProfile = null;
      return _toggleRuntime(reconnectAfterDisconnect: reconnectAfterDisconnect);
    }, connectBudget: _runtimeSnapshot?.phase != RuntimePhase.running || reconnectAfterDisconnect);
  }

  Future<void> connect() {
    if (_pendingFirstProviderQaAdmissionId == null) {
      _activeFirstProviderQa = null;
      _firstProviderQaControlDiagnostic = null;
    }
    _clearAutomaticAndroidStop();
    return _replaceCommand(() {
      _smartAccessRouteProfile = null;
      return retainsProtection && !_canResumeWindowsGuard
          ? _recoverCandidateConnection(_runtimeSnapshot, _activeCandidateRef ?? _candidateRef ?? '')
          : _toggleRuntime(reconnectAfterDisconnect: _runtimeSnapshot?.phase == RuntimePhase.running);
    }, connectBudget: true);
  }

  bool get needsWindowsRecovery {
    final current = _runtimeSnapshot;
    return _appContext.hostPlatform == HostPlatform.windows && current != null &&
        current.protectionRetained && !current.connectionPending;
  }

  // A tray item can outlive a service recovery, an explicit stop or another
  // profile. A stale retry must not disconnect or start a new session.
  Future<void> retryWindowsRecovery() async {
    if (_disposed || _runtimeBusy || !needsWindowsRecovery) return;
    final command = _commandNumber;
    final owner = _runtimeSnapshot!;
    RuntimeSnapshot observed;
    try {
      observed = await _withRuntimeActionTimeout('trayRetrySnapshot', _runtimeEngine.snapshot,
          ownerGeneration: _connectionCoordinator.operationGeneration);
    } on Object {
      return;
    }
    if (_disposed || command != _commandNumber || _runtimeBusy || !identical(owner, _runtimeSnapshot)) return;
    _update(() => _runtimeSnapshot = observed);
    if (!needsWindowsRecovery || observed.phase != owner.phase ||
        observed.effectiveProfileDigest != owner.effectiveProfileDigest ||
        observed.stagedProfileDigest != owner.stagedProfileDigest || observed.lastStopReason == 'user_requested') return;
    if (observed.phase == RuntimePhase.running && _runtimeEngine is! RuntimeProtectedHandoff) return;
    await connect();
  }

  Future<void> disconnect() => _disconnect();

  Future<bool> disconnectForExit() async {
    final stopping = _disconnect(forceStop: true);
    final command = _commandNumber;
    try {
      await stopping;
      if (_disposed || command != _commandNumber || _runtimeBusy) return false;
      final observed = await _withRuntimeActionTimeout('exitSnapshot', _runtimeEngine.snapshot);
      if (_disposed || command != _commandNumber || _runtimeBusy) return false;
      _update(() => _runtimeSnapshot = observed);
      // A Windows status read also reports loss of the physical uplink.
      // An offline machine can still have a confirmed stopped service.
      if (_runtimeStopConfirmed(observed) && !retainsProtection &&
          (observed.lastFailureKind == null || observed.lastFailureKind == 'network_unavailable')) {
        return true;
      }
    } on Object {
      if (_disposed || command != _commandNumber) return false;
    }
    const message = 'Служба не подтвердила отключение VPN. Повтори «Отключить VPN и выйти» в меню значка POKROV.';
    _update(() => _runtimeHeadline = _connectionFailureMessage = message);
    _notify(message, tone: PokrovSnackTone.danger);
    return false;
  }

  Future<void> _disconnect({bool forceStop = false}) {
    _clearRouteAlternative();
    _settingsFailed = false;
    _verifiedPreviousDigest = null;
    _settingsCommand++;
    _suppressAutomaticAndroidNetwork();
    return _replaceCommand(() async {
        _activeFirstProviderQa = null;
        _smartAccessRouteProfile = null;
        final engine = _runtimeEngine;
        final requestId = engine is RuntimeConnectSettlement
            ? (engine as RuntimeConnectSettlement).boundConnectRequestId : null;
        if (requestId != null &&
            _runtimeSnapshot?.phase != RuntimePhase.running && _runtimeSnapshot?.connectionPending != true) {
          // A negative Connect can retain its owner while the UI still has the
          // staged snapshot. Only the exact settlement receipt releases it.
          await _disconnectProtectedHandoff(requestId: requestId);
        } else {
          // Stop is an explicit command. A pending native attempt can settle
          // between observations; toggling that newer stopped state would start it.
          if (forceStop || retainsProtection || _activePhase == ConnectionPhase.actionRequired ||
              _runtimeSnapshot?.phase == RuntimePhase.running ||
              _runtimeSnapshot?.connectionPending == true) {
            await _disconnectProtectedHandoff();
          } else {
            return;
          }
        }
        if (_runtimeSnapshot != null && _runtimeStopConfirmed(_runtimeSnapshot!)) {
          trafficSession.stop();
        }
        unawaited(_reportClientLifecycle('runtime_observed'));
      });
  }

  ({String? admissionId, bool pendingPresent, PokrovFirstProviderQaAvailabilityReason reason}) _firstProviderQaEligibility() {
    final id = _subscriptionInfo?.firstProviderQaAdmissionId;
    final preferences = _clientExperience.routingPreferences;
    final reason = _usesOwnedWindowsDns ? PokrovFirstProviderQaAvailabilityReason.managedWindowsDns
        : !const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) ? PokrovFirstProviderQaAvailabilityReason.unsupportedPlatform
        : _bootstrapper is! AppFirstRuntimeBootstrapper ? PokrovFirstProviderQaAvailabilityReason.unsupportedBootstrapper
        : !(_bootstrapper as AppFirstRuntimeBootstrapper).firstProviderQaConfigured ? PokrovFirstProviderQaAvailabilityReason.unconfigured
        : _disposed ? PokrovFirstProviderQaAvailabilityReason.disposed
        : _runtimeBusy ? PokrovFirstProviderQaAvailabilityReason.runtimeBusy
        : retainsProtection ? PokrovFirstProviderQaAvailabilityReason.protectionRetained
        : _runtimeSnapshot?.phase == RuntimePhase.running ? PokrovFirstProviderQaAvailabilityReason.vpnRunning
        : _runtimeSnapshot?.connectionPending == true ? PokrovFirstProviderQaAvailabilityReason.connectionPending
        : _selectedRouteMode == RouteMode.selectedApps || _selectedRouteMode == RouteMode.excludedApps ? PokrovFirstProviderQaAvailabilityReason.appScope
        : preferences.overrides.isNotEmpty || preferences.purposeRoutes.isNotEmpty ? PokrovFirstProviderQaAvailabilityReason.explicitRouting
        : _warpRuntimeConsent ? PokrovFirstProviderQaAvailabilityReason.warpEnabled
        : id != null && id == _startedFirstProviderQaAdmissionId ? PokrovFirstProviderQaAvailabilityReason.attemptConsumed
        : id == null ? PokrovFirstProviderQaAvailabilityReason.pendingAbsent
        : PokrovFirstProviderQaAvailabilityReason.ready;
    return (admissionId: reason == PokrovFirstProviderQaAvailabilityReason.ready ? id : null,
        pendingPresent: id != null, reason: reason);
  }

  String? get firstProviderQaAdmissionId => _firstProviderQaEligibility().admissionId;

  ({bool pendingPresent, PokrovFirstProviderQaAvailabilityReason reason}) get firstProviderQaAvailability {
    final current = _firstProviderQaEligibility();
    return (pendingPresent: current.pendingPresent, reason: current.reason);
  }

  Future<void> startFirstProviderQa(String admissionId) async {
    if (admissionId != firstProviderQaAdmissionId) {
      throw const RoutingCatalogFailure('smart_access_qa_unavailable');
    }
    _startedFirstProviderQaAdmissionId = admissionId;
    _pendingFirstProviderQaAdmissionId = admissionId;
    _activeFirstProviderQa = null;
    _firstProviderQaReadiness = null;
    _firstProviderQaProofClosed = false;
    _firstProviderQaNativeGuardClosed = null;
    _firstProviderQaControlConfirmed = false;
    _firstProviderQaControlDiagnostic = const {'control_delivery': 'not_started'};
    try {
      await connect();
      final qa = _activeFirstProviderQa;
      final engine = _runtimeEngine;
      if (qa != null && _runtimeSnapshot?.isCleanlyHealthy == true && engine is RuntimeConnectCancellation) {
        final requestId = (engine as RuntimeConnectCancellation).activeConnectRequestId;
        if (requestId != null) {
          _activeFirstProviderQa = (permit: qa.permit, generation: qa.generation, profileRevision: qa.profileRevision,
            transportCandidateRef: qa.transportCandidateRef, profileDigest: qa.profileDigest, requestId: requestId);
          await _refreshSmartAccessLeases();
        } else {
          if (_firstProviderQaControlDiagnostic != null && _startedFirstProviderQaAdmissionId == admissionId) {
            _firstProviderQaControlDiagnostic = const {'control_delivery': 'skipped', 'control_reason': 'owner_unavailable'};
          }
        }
      } else {
        if (_firstProviderQaControlDiagnostic?['control_delivery'] == 'not_started' &&
            _startedFirstProviderQaAdmissionId == admissionId) {
          _firstProviderQaControlDiagnostic = const {
            'control_delivery': 'skipped',
            'control_reason': 'connection_unavailable',
          };
        }
      }
    } on Object catch (error, stack) {
      final detail = _unexpectedConnectionDiagnostic('qa_start', error, stack);
      if (!_disposed && _startedFirstProviderQaAdmissionId == admissionId) {
        final diagnostic = _firstProviderQaControlDiagnostic;
        final controlFailure = diagnostic?['control_delivery'] == 'failed' ? diagnostic : null;
        final controlReason = controlFailure?['control_reason'];
        final clientState = controlFailure?['control_client_state'];
        final probeStatus = controlFailure?['qa_probe_status'];
        final probeStages = controlFailure?['qa_probe_stages'];
        _firstProviderQaControlDiagnostic = Map.unmodifiable({
          'control_delivery': 'failed',
          'control_reason': controlReason ?? 'start_exception',
          if (clientState != null) 'control_client_state': clientState,
          if (probeStatus != null) 'qa_probe_status': probeStatus,
          if (probeStages != null) 'qa_probe_stages': probeStages,
          'start_error': detail,
        });
        final eventDetail = [
          if (controlReason != null) 'control_reason=$controlReason',
          if (probeStatus != null) 'qa_probe_status=$probeStatus',
          if (probeStages != null) 'qa_probe_stages=$probeStages',
          if (clientState != null) 'control_client_state=$clientState',
          detail,
        ].join(' · ');
        _recordProtectionEvent(kind: 'qa_start_failed', title: 'Проверка SmartDNS прервана',
          detail: eventDetail.length <= 180 ? eventDetail : eventDetail.substring(0, 180),
          tone: PokrovProtectionEventTone.error);
      }
      rethrow;
    } finally {
      _pendingFirstProviderQaAdmissionId = null;
      if (_runtimeSnapshot?.phase != RuntimePhase.running) _activeFirstProviderQa = null;
    }
  }

  /// Safe correlation markers, never credentials or feature acceptance.
  Future<Map<String, Object?>?> readFirstProviderQaContext() => _readFirstProviderQaContext();
  Future<void> reconnect() {
    _clearAutomaticAndroidStop();
    return _replaceCommand(() {
      _smartAccessRouteProfile = null;
      return retainsProtection && !_canResumeWindowsGuard
          ? _recoverCandidateConnection(_runtimeSnapshot, _activeCandidateRef ?? _candidateRef ?? '')
          : _toggleRuntime(reconnectAfterDisconnect: true);
    }, connectBudget: true);
  }
  Future<void> cancel() {
    _suppressAutomaticAndroidNetwork();
    return _replaceCommand(() async {
      if (!retainsProtection && _runtimeSnapshot?.phase != RuntimePhase.running) _clearRouteAlternative();
    });
  }
  Future<void> repair(
          {ValueChanged<_ProtectionRepairStep>? onStep,
          ValueChanged<Future<void> Function()?>? onCancelAvailable}) =>
      _replaceCommand(() =>
          _repairRuntime(onStep: onStep, onCancelAvailable: onCancelAvailable));

  Future<void> _disconnectProtectedHandoff({String? requestId}) async {
    _smartAccessRouteProfile = null;
    var stillRunning = false;
    _connectionCoordinator.beginAction(ConnectionTransitionIntent.disconnect);
    final generation = _connectionCoordinator.operationGeneration;
    _update(() => _activePhase = ConnectionPhase.disconnecting);
    try {
      var stopped = await _withRuntimeActionTimeout('disconnect', () async {
        final engine = _runtimeEngine;
        if (requestId == null) return engine.disconnect();
        final settlement = engine as RuntimeConnectSettlement;
        if (!await _connectionCoordinator.stopTransportConnect() ||
            !await settlement.cancelAndConfirmConnectStopped(requestId)) {
          throw StateError('connect_cancel_unconfirmed');
        }
        final settled = await engine.snapshot();
        final nextRequestId = engine is RuntimeConnectCancellation
            ? (engine as RuntimeConnectCancellation).activeConnectRequestId : settlement.boundConnectRequestId;
        if (_appContext.hostPlatform == HostPlatform.windows && settled.protectionRetained &&
            settled.phase != RuntimePhase.running && !settled.connectionPending && nextRequestId == null &&
            !_disposed && _connectionCoordinator.ownsOperation(generation)) {
          return engine.disconnect();
        }
        return settled;
      }, ownerGeneration: generation);
      stopped = await _settleRuntimeDisconnectTransition(stopped, ownerGeneration: generation);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      _runtimeSnapshot = stopped;
      if (!_runtimeStopConfirmed(stopped)) {
        stillRunning = stopped.isCleanlyHealthy;
        throw StateError('protected_stop_unconfirmed');
      }
      _protectedHandoffActive = false;
      _activeCandidateRef = null;
      _activePhase = null;
      _runtimeHeadline = _connectionFailureMessage = null;
    } on Object {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      // The control still shows the verified live tunnel if Stop was refused.
      // Explain the refusal there too, without turning a working VPN into a
      // failed connection or resetting its counters.
      final message = stillRunning
          ? 'VPN остался включён. Нажми «Отключить» ещё раз.'
          : 'Отключение не подтверждено. Проверь состояние VPN.';
      _activePhase = stillRunning ? null : ConnectionPhase.actionRequired;
      _runtimeHeadline = _connectionFailureMessage = message;
      _notify(message, tone: PokrovSnackTone.danger);
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _connectionCoordinator.finishAction();
        _publish();
      }
    }
  }

  Future<void> _withAggregateConnectBudget(Future<void> Function() action,
      {({Stopwatch clock, Duration timeout})? inherited}) async {
    final command = _commandNumber;
    final clock = inherited?.clock ?? (Stopwatch()..start());
    // One largest candidate group, not a fresh allowance for each candidate or
    // fallback. The existing pending-connect window is also a lower bound.
    final helperTimeout = _clientExperience.routingPreferences.connectionHelper == WarpRuntimeTransport.psiphon
        ? const Duration(seconds: 60) : _dnsCandidateSelectionTimeout;
    final phases = _initialProfilePreparationTimeout + helperTimeout + _actionTimeout * 2;
    final timeout = inherited?.timeout ??
        (phases > _nativeConnectSettlementTimeout ? phases : _nativeConnectSettlementTimeout);
    final expired = Completer<void>();
    final cleanup = Completer<void>();
    late Timer timer;
    void close() {
      timer.cancel();
      if (!expired.isCompleted) expired.complete();
      if (!cleanup.isCompleted) cleanup.complete();
    }
    void expire() {
      if (expired.isCompleted) return;
      expired.complete();
      if (_disposed || command != _commandNumber) {
        cleanup.complete();
        return;
      }
      final errorCode = OperationalFailureMapper.connection('connect_deadline', timedOut: true);
      _observability?.recordConnectionFailure(stage: _connectionExperience.stage,
          errorCode: errorCode, failureKind: 'connect_deadline', failureOperation: 'core_connect');
      unawaited(_reportClientRuntimeError(errorCode,
          failureKind: 'connect_deadline', failureOperation: 'core_connect'));
      // Use the same cancellation barrier as a user command. A new command
      // cannot skip this cleanup, and an unconfirmed native owner stays tracked.
      final cancellation = _cancellation ??= _supersedeCurrentAction()
          .whenComplete(() => _cancellation = null);
      unawaited(() async {
        try { await cancellation; } on Object {
          // The cancellation owner has already retained its failure state.
        }
        if (!_disposed && command == _commandNumber) {
          final healthy = _runtimeSnapshot?.isCleanlyHealthy == true && !retainsProtection;
          _activePhase = healthy ? null : ConnectionPhase.actionRequired;
          _runtimeHeadline = healthy
              ? 'Прежнее подключение работает. Повтори смену подключения.'
              : 'Подключение заняло слишком долго. Попробуй ещё раз или отключи POKROV.';
          _connectionFailureMessage = healthy ? null : _runtimeHeadline;
          _notify(_runtimeHeadline!, tone: PokrovSnackTone.danger);
          _publish();
        }
        if (!cleanup.isCompleted) cleanup.complete();
      }());
    }
    // Only an explicit preparation response pauses the connect budget.
    // The profile request still owns a separate timeout and cancellation.
    void waitForAccess(bool waiting) {
      if (expired.isCompleted || clock.isRunning != waiting) return;
      if (waiting) {
        timer.cancel();
        clock.stop();
      } else {
        clock.start();
        timer = Timer(timeout - clock.elapsed, expire);
      }
      if (!_disposed && command == _commandNumber) _publish();
    }
    clock.start();
    timer = Timer(timeout - clock.elapsed, expire);
    final deadline = (command: command, clock: clock, timeout: timeout,
        expired: expired, expire: expire, close: close, waitForAccess: waitForAccess);
    _connectDeadline = deadline;
    try {
      if (clock.elapsed >= timeout) expire();
      if (!expired.isCompleted) await Future.any<void>([action(), expired.future]);
      if (expired.isCompleted) await cleanup.future;
    } finally {
      timer.cancel();
      if (identical(_connectDeadline?.expired, expired)) _connectDeadline = null;
    }
  }

  Duration _withinConnectBudget(Duration timeout) {
    final deadline = _connectDeadline;
    // Cleanup has its existing independent stop/confirmation budgets.
    if (deadline == null || deadline.command != _commandNumber || deadline.expired.isCompleted) return timeout;
    final remaining = deadline.timeout - deadline.clock.elapsed;
    if (remaining <= Duration.zero) {
      deadline.expire();
      throw const ConnectionOperationSuperseded();
    }
    return remaining < timeout ? remaining : timeout;
  }

  ({Stopwatch clock, Duration timeout})? get _currentConnectBudget {
    final deadline = _connectDeadline;
    return deadline == null ? null : (clock: deadline.clock, timeout: deadline.timeout);
  }

  Future<void> _replaceCommand(Future<void> Function() action,
      {bool automatic = false, bool connectBudget = false,
        ({Stopwatch clock, Duration timeout})? inheritedConnectBudget}) {
    final inherited = inheritedConnectBudget ?? (automatic ? _currentConnectBudget : null);
    final number = ++_commandNumber;
    if (!automatic) {
      _cancelAutomaticFailover();
      if (_connectionFailureDiagnostic?.source == PokrovConnectionFailureSource.runtimeRecovery) {
        _connectionFailureDiagnostic = null;
      }
    }
    final previous = _commandTail;
    // Cleanup belongs to the old native invocation. Later commands may replace
    // the queued command, but cannot cancel or skip its confirmed stop.
    final cancellation = _cancellation ??
        (_runtimeBusy || _runtimeActionsInFlight.isNotEmpty
            ? (_cancellation = _supersedeCurrentAction()
                .whenComplete(() => _cancellation = null))
            : null);
    _publish();
    final next = () async {
      try {
        if (cancellation != null) await cancellation;
        if (previous != null) await previous.timeout(_actionTimeout);
      } on TimeoutException {
        if (!_disposed && number == _commandNumber) {
          _activePhase = ConnectionPhase.actionRequired;
          _runtimeHeadline = _connectionFailureMessage =
              'Остановка подключения ещё не подтверждена. Повтори отключение POKROV.';
          _publish();
        }
        return;
      }
      if (_disposed || number != _commandNumber) return;
      if (connectBudget) {
        await _withAggregateConnectBudget(action, inherited: inherited);
      } else {
        await action();
      }
    }();
    // A failed repair is returned to its caller; later commands remain usable.
    late final Future<void> tail;
    tail = next.catchError((Object _) {}).whenComplete(() {
      if (identical(_commandTail, tail)) _commandTail = null;
    });
    _commandTail = tail;
    return next;
  }

  Future<void> _supersedeCurrentAction() async {
    if (_connectionCoordinator.canCancelPrimaryConnect &&
        _primaryConnectCompletion != null) {
      return _cancelPrimaryConnect();
    }
    final establishingConnection = _warpFallbackInFlight ||
        _runtimeActionsInFlight.isNotEmpty ||
        const {
          ConnectionTransitionIntent.connect,
          ConnectionTransitionIntent.reconnect,
          ConnectionTransitionIntent.recover
        }.contains(_runtimeIntent);
    _cancelPostConnectHostHealthPolling();
    _stopTransportPolicyRefresh();
    _connectionCoordinator.beginAction(ConnectionTransitionIntent.disconnect);
    final generation = _connectionCoordinator.operationGeneration;
    _publish();
    try {
      await _joinRuntimeActions();
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      var current = await _withRuntimeActionTimeout(
          'supersededSnapshot', _runtimeEngine.snapshot,
          ownerGeneration: generation);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      _runtimeSnapshot = current;
      if (establishingConnection && !_protectedHandoffActive &&
          (current.phase == RuntimePhase.running ||
              current.connectionPending)) {
        current = await _withRuntimeActionTimeout(
            'disconnect', _runtimeEngine.disconnect,
            ownerGeneration: generation);
        current = await _settleRuntimeDisconnectTransition(current,
            ownerGeneration: generation);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation))
          return;
        _runtimeSnapshot = current;
        if (!_runtimeStopConfirmed(current)) {
          throw const BootstrapFailure(
              'Остановка подключения ещё не подтверждена. Проверь состояние POKROV.',
              code: 'connect_cancel_unconfirmed',
              operation: 'cancel_connect');
        }
      }
      _activePhase = null;
    } on Object catch (error) {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _activePhase = ConnectionPhase.actionRequired;
        _runtimeHeadline = _connectionFailureMessage = error is BootstrapFailure
            ? _bootstrapFailureMessage(error)
            : _runtimeUnexpectedErrorMessage(error);
      }
      rethrow;
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _warpFallbackInFlight = false;
        _connectionCoordinator.finishAction();
        _publish();
      }
    }
  }

  Future<void> _joinRuntimeActions() async {
    while (_runtimeActionsInFlight.isNotEmpty) {
      await Future.wait(_runtimeActionsInFlight
          .toList()
          .map((action) => action.then<void>((_) {}, onError: (Object _) {})))
          .timeout(_actionTimeout);
    }
  }

  void _setPhase(ConnectionPhase phase, int generation) {
    if (_disposed ||
        !_connectionCoordinator.ownsOperation(generation) ||
        !_runtimeBusy) return;
    _activePhase = phase;
    _publish();
  }

  Future<void> refresh() => _refreshRuntimeSnapshot();
  Future<void> resume() => _resumeRuntimeAndTrustedWifiChecks();
  Future<RuntimeSnapshot> readSnapshot() async {
    final generation = _connectionCoordinator.operationGeneration;
    final previous = _runtimeSnapshot;
    final previousCandidateRef = _activeCandidateRef;
    final current = await _withRuntimeActionTimeout(
        'protectionSnapshot', _runtimeEngine.snapshot,
        ownerGeneration: generation);
    if (_disposed || !_connectionCoordinator.ownsOperation(generation))
      throw const ConnectionOperationSuperseded();
    _update(() => _runtimeSnapshot = current);
    _recoverUnexpectedNativeStop(previous, current, previousCandidateRef);
    return current;
  }

  Future<RuntimeLiveStats> readLiveStats() => _withRuntimeActionTimeout(
      'protectionLiveStats', _runtimeEngine.liveStats);

  Future<void> _recordTrafficBeforeReplacement(int generation) async {
    // Home stops polling while hidden. Read the outgoing counters once,
    // before native replacement discards the old counter origin.
    final sessionStart = trafficSession.started;
    if (sessionStart == null || _runtimeSnapshot?.phase != RuntimePhase.running) return;
    try {
      final totals = await _connectionCoordinator.runWithTimeout(
        'trafficBeforeReplacement', _runtimeEngine.liveStats,
        ownerGeneration: generation, timeout: const Duration(milliseconds: 100),
      );
      if (trafficSession.started != sessionStart) return;
      trafficSession.record(totals, DateTime.now());
    } on ConnectionOperationSuperseded {
      rethrow;
    } on Object {
      // Missing statistics must not prevent a route change.
    }
    trafficSession.pause(DateTime.now());
  }

  Future<RuntimeSnapshot?> applyTransportAdmission(
      TransportAdmission admission) async {
    final native =
        await _connectionCoordinator.applyTransportAdmission(admission);
    if (native != null && !_disposed) _update(() => _runtimeSnapshot = native);
    return native;
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  void _update(VoidCallback change) {
    if (_disposed) return;
    change();
    notifyListeners();
  }

  void _notify(String message, {PokrovSnackTone tone = PokrovSnackTone.info}) {
    if (!_disposed) _onNotice(message, tone);
  }

  @override
  void dispose() {
    _disposed = true;
    _udpSearch?.close();
    _exitContinuity?.close();
    _connectDeadline?.close();
    _cacheRefreshTimer?.cancel();
    _outageRetry?.cancel();
    _networkContextTimer?.cancel();
    _stopTransportPolicyRefresh();
    _managedProfileLifecycle.dispose();
    _diagnosticsCoordinator.dispose();
    _connectionCoordinator.dispose();
    _protectionRuntimeSnapshot.dispose();
    super.dispose();
  }

  late RouteMode _selectedRouteMode;
  Completer<void>? _primaryConnectCompletion;
  PokrovClientExperienceState _clientExperience =
      const PokrovClientExperienceState.empty();
  bool _clientExperienceLoaded = false;
  Future<void> _clientExperienceWriteQueue = Future<void>.value();
  int _clientExperienceRevision = 0;
  ManagedProfileCacheInputs? _stagedCacheInputs;
  String _stagedProfileCacheEntryId = '';
  bool _connectHintDismissed = true;
  String? _runtimeHeadline;
  String? _connectionFailureMessage;
  String? _handoffIssue;
  final List<String> _selectedAppIds = <String>[];
  WarpRuntimePolicy _managedWarpPolicy = WarpRuntimePolicy.clientLocalDefault;
  bool _warpRuntimeConsent = false;
  bool? _explicitWarpRuntimeConsent;
  bool _warpRuntimeRetryPending = false;
  bool _warpPolicyBusy = false;
  ({String mode, WarpRuntimeTransport transport})? _stagedHelperPath;
  ({String mode, WarpRuntimeTransport transport})? _activeHelperPath;
  bool get _stagedProfileUsesWarp => _stagedHelperPath != null;
  bool get _activeConnectUsedWarp => _activeHelperPath != null;

  void _rememberStagedHelper(WarpRuntimePolicy policy) {
    _stagedHelperPath = policy.canEnableRuntime
        ? (mode: policy.mode, transport: policy.transport)
        : null;
  }
  OfflineInvitationManagedProfile? _invitationAuthority;
  int? _invitationAuthorityGeneration;
  bool _accessDenialPending = false;
  bool _warpFallbackInFlight = false;
  SmartConnectProfile? _smartConnectProfile;
  String _preferredNodeCode = '';
  Future<void>? _connectionPreferenceMigration;
  String _preferredVariantId = 'direct';
  String _resolvedProfileNodeCode = '';
  String _resolvedProfileVariantId = 'direct';
  String _stagedNodeCode = '';
  String _stagedVariantId = 'direct';
  ({int generation, String candidateRef, String variant, bool autoBridge})? _stagedCandidateVariant;
  int _runtimeStatsSnapshotAttempt = 0;
  String _stagedTcpFallbackFromRevision = '';
  String _tcpFallbackFromRevision = '';
  String _activeNodeCode = '';
  String _activeVariantId = 'direct';
  final Map<String, DateTime> _automaticNodeQuarantineUntil =
      <String, DateTime>{};
  int _automaticFailoverAttempts = 0;
  int _automaticFailoverGeneration = 0;
  bool _automaticFailoverInFlight = false;

  void _queueClientExperienceWrite() {
    final snapshot = _clientExperience;
    // A local interaction can complete before the startup read does. Treat
    // that delayed snapshot as stale instead of replacing the user's choice.
    _clientExperienceRevision += 1;
    _clientExperienceWriteQueue = _clientExperienceWriteQueue
        .then((_) => _clientExperienceStore.write(snapshot))
        .catchError((Object _) {
      // Local convenience state must never block or crash the VPN shell.
    });
  }

  void _recordProtectionEvent({
    required String kind,
    required String title,
    required String detail,
    required PokrovProtectionEventTone tone,
  }) {
    if (_disposed) {
      return;
    }
    final now = DateTime.now().toUtc();
    final event = PokrovProtectionEvent(
      id: '${now.microsecondsSinceEpoch}-$kind',
      kind: kind,
      title: title,
      detail: detail,
      occurredAt: now.toIso8601String(),
      tone: tone,
    );
    _update(() {
      _clientExperience = _clientExperience.copyWith(
        protectionEvents: <PokrovProtectionEvent>[
          event,
          ..._clientExperience.protectionEvents,
        ].take(20).toList(growable: false),
      );
    });
    _queueClientExperienceWrite();
  }

  String? _connectionPlatformFailureCode(Object error) {
    if (error is RuntimeBoundConnectFailure) return error.failureKind;
    final code = switch (error) {
      PlatformException() => error.code,
      RoutingCatalogFailure() => error.code,
      _ => null,
    };
    return connectionClosedGuardCodes.contains(code) ? code : null;
  }

  String? _bootstrapFailureOperation(String? operation) {
    if (operation == 'GET /api/client/profile/managed' ||
        operation?.startsWith('GET /api/client/profile/managed?') == true) return 'managed_profile';
    return switch (operation) {
      'managed_profile' => 'managed_profile',
      'POST /api/client/smart-access/first-provider-qa/claim' => 'qa_claim',
      'GET /api/client/routing-catalog' || 'routing_catalog' => 'routing_catalog',
      'POST /api/client/session/refresh' => 'auth_refresh',
      _ => null,
    };
  }

  String _unexpectedConnectionDiagnostic(String operation, Object error, StackTrace stack) {
    if (error is RuntimeBoundConnectFailure) return error.toString();
    final type = error.runtimeType.toString();
    final safeType = RegExp(r'^[_A-Za-z][_A-Za-z0-9]{0,63}$').hasMatch(type) ? type : 'Object';
    final platformCode = _connectionPlatformFailureCode(error) ??
        (error is RoutingCatalogFailure && const {
          'smart_access_native_recovery_required',
          'smart_access_stage_revoked',
          'smart_access_native_unscoped_recovery_required',
        }.contains(error.code) ? error.code : null);
    final frames = RegExp(
      r'package:(?:pokrov_app_shell|pokrov_runtime_engine|pokrov_core_domain)/[A-Za-z0-9_/.-]*?([A-Za-z0-9_]{1,64}\.dart):([0-9]{1,7})(?::[0-9]+)?',
    ).allMatches(stack.toString()).map((frame) => '${frame[1]}:${frame[2]}').toSet().take(2);
    final detail = '$operation: $safeType${platformCode == null ? '' : ' ($platformCode)'}${frames.isEmpty ? '' : '; ${frames.join(', ')}'}';
    return detail.length <= 180 ? detail : detail.substring(0, 180);
  }

  Future<bool> _reconnectAfterManagedProfileChange({
    required String progressMessage,
    required String successMessage,
    String requestedCandidateRef = '',
  }) async {
    if (_disposed || _runtimeSnapshot?.phase != RuntimePhase.running) {
      return false;
    }
    if (_runtimeBusy) {
      _update(() {
        _runtimeHeadline =
            'Настройки сохранены. Применим после текущего действия.';
      });
      return false;
    }
    _update(() {
      _runtimeHeadline = progressMessage;
    });
    final pending = reconnect();
    final command = _commandNumber;
    await pending;
    if (_disposed || command != _commandNumber) {
      return false;
    }
    final applied = presentation.isVerified && !_managedProfileDirty;
    if (applied) {
      final message = requestedCandidateRef.isNotEmpty &&
              _clientExperience.preferredCandidateRef.isEmpty
          ? _whitelistRollbackMessage
          : successMessage;
      _update(() {
        _runtimeHeadline = message;
      });
      _notify(
        message,
        tone: PokrovSnackTone.success,
      );
    } else if (!_applyingSettings && _workingSettings?.sameLocation(_savedSettings) != false) {
      _notify(
        presentation.isVerified
            ? 'VPN подключён. Не все изменения применены.'
            : 'Настройки сохранены. Не удалось подтвердить новое подключение.',
        tone: PokrovSnackTone.danger,
      );
    }
    return applied;
  }

  bool get _selectedAppsRouteNeedsSelection =>
      (_selectedRouteMode == RouteMode.selectedApps ||
          _selectedRouteMode == RouteMode.excludedApps) &&
      _selectedAppIds.isEmpty;

  int? _connectionAttemptDurationMs() =>
      _connectionCoordinator.attemptDurationMs;

  domain.TransportCandidate? _reportedCandidate(String? ref) {
    if (ref == null) return null;
    for (final candidate in _transportCatalog?.candidates ?? const <domain.TransportCandidate>[]) {
      if (candidate.candidateRef == ref) return candidate;
    }
    return null;
  }

  String _candidateTransport(domain.TransportCandidate? candidate) {
    if (candidate == null) return '';
    if (candidate.protocol == 'warp' && candidate.warpMode == 'warp_direct') return 'warp';
    if (candidate.protocol == 'naive' && candidate.transport == 'h2' && candidate.protection == 'tls') return 'naive';
    if (candidate.protocol == 'vless') {
      if (candidate.transport == 'tcp' && candidate.protection == 'reality') return 'vless_reality';
      if (candidate.transport == 'grpc' && candidate.protection == 'tls') return 'vless_grpc_tls';
      if (candidate.transport == 'xhttp' && candidate.protection == 'reality') return 'xhttp_reality';
      if (candidate.transport == 'xhttp' && candidate.protection == 'tls') return 'xhttp_tls';
      if (candidate.transport == 'mts' && candidate.protection == 'noise') return 'vless_mts_noise';
      if (candidate.transport == 'avito' && candidate.protection == 'openflux') return 'vless_avito_openflux';
      if (candidate.transport == 'vk' && candidate.protection == 'reality') return 'vless_vk_reality';
      if (candidate.transport == 'dnstt' && candidate.protection == 'noise') return 'vless_dnstt_noise';
      if (candidate.transport == 'slipstream' && candidate.protection == 'tls') return 'vless_slipstream_tls';
    }
    if (candidate.protocol == 'hysteria2' && candidate.transport == 'bitrix') return 'bitrix_hy2';
    if (domain.pairedRoomProviders.contains(candidate.transport)) {
      return candidate.profileRef;
    }
    if (candidate.protocol == 'hysteria2' && candidate.transport == 'udp') return 'hysteria2';
    if (candidate.protocol == 'awg' && candidate.protection == 'awg31') return 'awg31';
    return '';
  }

  String _materialBridgeVariant(ManagedProfilePayload payload) {
    try {
      final config = _runtimeConfigMap(jsonDecode(payload.configPayload));
      final probe = _runtimeConfigMap(
          _runtimeConfigMap(config['_meta'])['runtime_variant_probe']);
      final mappings = probe['mappings'];
      // The managed formatter scopes an explicitly selected bridge to one mapping.
      if (mappings is! List || mappings.length != 1) return '';
      final id = _runtimeConfigMap(mappings.single)['id'];
      return id is String && id != 'direct' &&
          normalizeClientLocationVariantId(id) == id ? id : '';
    } on FormatException {
      return '';
    }
  }

  void _rememberStagedCandidateVariant(
      ManagedProfilePayload payload, int generation) {
    final candidate = payload.materialCandidate;
    _outageRetry?.cancel();
    _outageGeneration = payload.outageProbeOnly ? generation : null;
    _stagedCandidateVariant = candidate == null ? null : (
      generation: generation,
      candidateRef: candidate.candidateRef,
      variant: _materialBridgeVariant(payload),
      autoBridge: payload.configPayload.contains('"${ManagedProfileCacheInputs.autoBridgeTag}"'),
    );
  }

  List<Map<String, Object?>> _pendingCandidateProbeReports() =>
      _candidateProbeReportInFlight
          ? const []
          : List<Map<String, Object?>>.from(_candidateProbeReports);

  void _ackCandidateProbeReports(List<Map<String, Object?>> reports) {
    if (reports.isNotEmpty) {
      _candidateProbeReports.removeWhere(
          (probe) => reports.any((sent) => identical(probe, sent)));
    }
  }

  void _recordRuntimeStatsDeliveryFailure(Object error) {
    _observability?.recordRuntimeStatsDeliveryFailure(
      errorCode: error is BootstrapFailure ? error.operationalErrorCode : 'API-008',
    );
  }

  void _acceptRuntimeStatsDelivery(RuntimeStatsDeliveryReceipt receipt,
      {required int attempt, required String phase}) {
    if (_disposed || attempt <= 0 || attempt != _connectionAttemptNumber ||
        receipt.attemptNumber != attempt || receipt.runtimePhase != phase.trim().toLowerCase()) return;
    final previous = _runtimeStatsDelivery;
    if (previous != null) {
      final terminal = const {'running', 'failed'}.contains(receipt.runtimePhase);
      final previousTerminal = const {'running', 'failed'}.contains(previous.runtimePhase);
      if (previousTerminal && previous.acknowledged != true && !terminal) return;
      // A later observation ACK does not settle an earlier terminal packet.
      // Its unacknowledged callback can arrive after that observation.
      if (receipt.reportSequence <= previous.reportSequence &&
          !(terminal && receipt.acknowledged != true && !previousTerminal)) return;
    }
    _update(() => _runtimeStatsDelivery = receipt);
  }

  Future<void> _reportClientLifecycle(
    String phase, {
    bool connected = false,
    String errorCode = '',
    String failureKind = '',
    String? failureOperation,
    int? failureHttpStatus,
    PortalFailureReason? failureReason,
    String? failureRequestId,
    RuntimeEgressProbeObservation? egressProbeObservation,
    bool? retryable,
  }) async {
    final service = _experienceService;
    if (service == null) {
      return;
    }
    if (errorCode == 'subscription_refresh_failed') {
      try {
        await service.reportRuntimeStats(
          hostPlatform: _appContext.hostPlatform,
          runtimePhase: phase,
          connected: null,
          errorCode: errorCode,
          failureKind: failureKind,
          failureOperation: failureOperation,
          failureHttpStatus: failureHttpStatus,
          failureReason: failureReason,
          failureRequestId: failureRequestId,
          routeMode: _selectedRouteMode.name,
          networkClass: _candidateNetworkClass ?? '',
        );
      } on Object {
        // Diagnostics must never replace the original user-facing failure.
      }
      return;
    }
    final currentSnapshot = _runtimeStatsSnapshotAttempt == _connectionAttemptNumber;
    final attemptReport = const {'connect_requested', 'failed'}.contains(phase) ||
        (phase == 'runtime_observed' && _connectionCoordinator.actionInFlight);
    final snapshot = attemptReport && !currentSnapshot ? null : _runtimeSnapshot;
    final proven = connected ||
        (phase == 'runtime_observed' && snapshot?.isCleanlyHealthy == true);
    final reports = phase == 'failed' || proven
        ? _pendingCandidateProbeReports() : const <Map<String, Object?>>[];
    if (reports.isNotEmpty) _candidateProbeReportInFlight = true;
    try {
      final candidate = phase == 'failed' || proven
          ? _reportedCandidate(proven ? (_activeCandidateRef ?? _candidateRef) : _candidateRef)
          : null;
      final stagedVariant = _stagedCandidateVariant;
      final reportAttempt = _connectionAttemptNumber;
      final accepted = await service.reportRuntimeStats(
        hostPlatform: _appContext.hostPlatform,
        runtimePhase: phase,
        connected: proven,
        connectivitySnapshot: snapshot,
        errorCode: errorCode,
        failureKind: failureKind,
        failureOperation: failureOperation,
        failureHttpStatus: failureHttpStatus,
        failureReason: failureReason,
        failureRequestId: failureRequestId,
        egressProbeObservation: egressProbeObservation,
        selectedNodeCode: const {'warp_over_proxy', 'warp_direct'}.contains(materialCandidate?.warpMode)
            ? ''
            : candidate?.nodeCode ?? (snapshot == null ? '' : _activeNodeCode.isNotEmpty
                ? _activeNodeCode
                : _resolvedProfileNodeCode),
        routeMode: _selectedRouteMode.name,
        durationMs: _connectionAttemptDurationMs(),
        attemptNumber:
            _connectionAttemptNumber > 0 && (attemptReport || currentSnapshot)
                ? _connectionAttemptNumber : null,
        retryable: retryable,
        networkClass: _candidateNetworkClass ?? '',
        carrierMccMnc: _candidateCarrierMccMnc ?? '',
        carrierName: _candidateCarrierName ?? '',
        accessNetworkAsn: _candidateAccessNetworkAsn ?? '',
        candidateTransport: _candidateTransport(candidate),
        candidateRef: candidate?.candidateRef ?? '',
        candidateVariant: candidate == null ? '' : proven ? _activeVariantId :
            phase == 'failed' &&
                stagedVariant?.generation == _connectionCoordinator.operationGeneration &&
                stagedVariant?.candidateRef == candidate.candidateRef
                    ? stagedVariant!.variant : '',
        candidateProbes: reports,
        onDeliveryReceipt: (receipt) => _acceptRuntimeStatsDelivery(receipt,
            attempt: reportAttempt, phase: phase),
      );
      if (accepted) _ackCandidateProbeReports(reports);
    } on Object catch (error) {
      if (reports.isNotEmpty) _recordRuntimeStatsDeliveryFailure(error);
      // Diagnostics must never replace the original user-facing failure.
    } finally {
      if (reports.isNotEmpty) _candidateProbeReportInFlight = false;
    }
  }

  Future<void> _reportClientRuntimeError(String errorCode, {String failureKind = '', String? failureOperation, int? failureHttpStatus,
      PortalFailureReason? failureReason,
      String? failureRequestId,
      RuntimeEgressProbeObservation? egressProbeObservation}) =>
      _reportClientLifecycle(
        'failed',
        errorCode: errorCode,
        failureKind: failureKind,
        failureOperation: failureOperation,
        failureHttpStatus: failureHttpStatus,
        failureReason: failureReason,
        failureRequestId: failureRequestId,
        egressProbeObservation: egressProbeObservation,
        retryable: errorCode != 'redeem_failed',
      );

  Future<void> _resumeRuntimeAndTrustedWifiChecks() async {
    if (const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) && _bootstrapper is AppFirstRuntimeBootstrapper) {
      unawaited((_bootstrapper as AppFirstRuntimeBootstrapper).refreshNetworkContext(hostPlatform: _appContext.hostPlatform));
    }
    if (!_diagnosticsCoordinator.beginResumeRefresh()) {
      return;
    }
    try {
      // Android permission sheets can resume Flutter while the original connect
      // call is still settling. Wait for that call to finish, then read the
      // native state again instead of leaving the pre-permission snapshot on
      // screen. The wait is bounded so a stuck host action never blocks a
      // normal foreground resume.
      for (var attempt = 0;
          !_disposed && _runtimeBusy && attempt < 80;
          attempt += 1) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (_disposed || _runtimeBusy) {
        return;
      }

      final confirmedBeforeResume = confirmedConnectionForDiagnostics(_runtimeSnapshot) != null
          ? _confirmedCandidate : null;
      final previous = _runtimeSnapshot;
      final previousCandidateRef = _activeCandidateRef;
      var snapshot =
          await _runRuntimeAction(_snapshotWithTransportReconciliation);
      final generation = _connectionCoordinator.operationGeneration;
      if (_disposed) {
        return;
      }
      if (snapshot.phase == RuntimePhase.configStaged &&
          snapshot.supportsLiveConnect &&
          !_isTerminalConnectSnapshot(snapshot)) {
        snapshot = await _settleRuntimeTransition(
          snapshot,
          ownerGeneration: generation,
        );
        if (_disposed) {
          return;
        }
        _update(() {
          _runtimeSnapshot = snapshot;
          _runtimeHeadline = null;
        });
        _publish();
      }
      _finishAndroidVpnPermission(snapshot);
      await _pauseRunningTunnelOnTrustedWifi();
      await _observePhysicalNetwork(_runtimeSnapshot ?? snapshot);
      await _refreshSmartAccessLeases();
      _recoverUnexpectedNativeStop(previous, _runtimeSnapshot ?? snapshot, previousCandidateRef);
      if (confirmedBeforeResume != null && _confirmedCandidate == confirmedBeforeResume &&
          _connectionCoordinator.ownsOperation(generation) &&
          _confirmedCandidateHasCurrentBinding(_runtimeSnapshot)) {
        // Carry the unchanged native proof without repeating success side effects.
        _confirmedCandidate = (generation: generation, digest: confirmedBeforeResume.digest,
            candidate: confirmedBeforeResume.candidate);
        _publish();
      }
    } on ConnectionOperationSuperseded {
      return;
    } finally {
      _diagnosticsCoordinator.finishResumeRefresh();
    }
  }

  Future<PokrovWifiNetworkStatus> _readCurrentWifi() {
    final probe = _currentWifiProbe;
    if (probe != null) {
      return probe();
    }
    return probePokrovCurrentWifi(_appContext.hostPlatform);
  }

  void _startAndroidNetworkPolicyObservation() {
    if (_appContext.hostPlatform == HostPlatform.android &&
        _clientExperience.routingPreferences.autoConnectOnUntrustedWifi) {
      _diagnosticsCoordinator.startRuntimePolling(_refreshDesktopRuntimeSnapshot);
    }
  }

  void _suppressAutomaticAndroidNetwork() {
    if (_appContext.hostPlatform != HostPlatform.android) return;
    _blockedAutomaticNetworkKey = _lastAndroidNetwork?.selectionKey ?? _activePhysicalNetwork?.selectionKey;
    _automaticStopNeedsNetworkKey = _blockedAutomaticNetworkKey == null;
  }

  void _clearAutomaticAndroidStop() {
    _blockedAutomaticNetworkKey = null;
    _automaticStopNeedsNetworkKey = false;
    _lastAutomaticWifiContext = null;
  }

  Future<bool> _observePhysicalNetwork(RuntimeSnapshot observed) async {
    final engine = _runtimeEngine;
    final preferences = _clientExperience.routingPreferences;
    final active = _activePhysicalNetwork;
    final android = _appContext.hostPlatform == HostPlatform.android;
    final observeWifiPolicy = android && preferences.autoConnectOnUntrustedWifi;
    final observeHandoff = active != null && (android ||
        _appContext.hostPlatform == HostPlatform.windows && _bootstrapper is AppFirstRuntimeBootstrapper);
    if ((!observeHandoff && !observeWifiPolicy) || engine is! RuntimeCandidateProbing ||
        _disposed || _runtimeBusy || _commandTail != null || _physicalNetworkObservationInFlight ||
        _accessDenialPending) return false;
    _physicalNetworkObservationInFlight = true;
    final generation = _connectionCoordinator.operationGeneration;
    final command = _commandNumber;
    bool current() => !_disposed && !_runtimeBusy && command == _commandNumber &&
        _connectionCoordinator.ownsOperation(generation);
    try {
      final network = await _withRuntimeActionTimeout('candidateNetwork',
          (engine as RuntimeCandidateProbing).readCandidateNetwork, ownerGeneration: generation);
      if (!current()) return false;
      final context = network.contextRef;
      final key = network.selectionKey;
      if (context == null || context.isEmpty || key == null || key.isEmpty) return false;
      if (android) _lastAndroidNetwork = network;
      if (_automaticStopNeedsNetworkKey) {
        _blockedAutomaticNetworkKey = key;
        _automaticStopNeedsNetworkKey = false;
      }
      // Windows rotates the probe context on route and address notifications,
      // including those produced by starting the tunnel itself.
      final changed = active != null && _activeCandidateRef != null &&
          (android ? active.contextRef != context : active.selectionKey != key);
      if (!changed && !observeWifiPolicy) return false;
      if (network.networkAvailable == false || network.captivePortal == true ||
          (!changed && (network.networkAvailable != true || network.captivePortal != false))) return changed;
      final wifi = android ? await _readCurrentWifi() : null;
      if (!current()) return false;
      final matchingWifi = wifi != null && wifi.networkContextRef == context &&
          wifi.networkSelectionKey == key ? wifi : null;
      final latest = android ? await _withRuntimeActionTimeout('androidNetworkSnapshot',
          _runtimeEngine.snapshot, ownerGeneration: generation) : observed;
      if (!current()) return false;
      _update(() => _runtimeSnapshot = latest);
      if (latest.lastStopReason == 'user_requested' && latest.phase != RuntimePhase.running &&
          !latest.protectionRetained && matchingWifi?.manualStopSuppressed == true) {
        _blockedAutomaticNetworkKey = key;
        return changed;
      }
      if (preferences.pauseOnTrustedWifi && matchingWifi?.matches(preferences.trustedWifiNames) == true) {
        await _pauseRunningTunnelOnTrustedWifi();
        return true;
      }
      if (changed && (latest.phase == RuntimePhase.running || latest.protectionRetained) &&
          key != _blockedAutomaticNetworkKey) {
        // One attempt per native context, including failed handoff. Network
        // movement does not disprove or quarantine the old candidate.
        _activePhysicalNetwork = network;
        _candidatePhysicalNetwork = network;
        final reference = _activeCandidateRef!;
        await _replaceCommand(() => _recoverCandidateConnection(latest, reference,
            confirmedFailure: false, preferCachedProfile: true), automatic: true, connectBudget: true);
        return true;
      }
      if (!observeWifiPolicy || matchingWifi == null || !matchingWifi.foreground || !_clientExperienceLoaded ||
          key == _blockedAutomaticNetworkKey || _lastAutomaticWifiContext == context ||
          latest.phase == RuntimePhase.running || latest.connectionPending || retainsProtection ||
          !_canPrimaryConnect(latest) || _subscriptionInfo?.lane == 'expiredOrBlocked' ||
          !matchingWifi.autoConnectEligible || matchingWifi.manualStopSuppressed || matchingWifi.manualStopEpoch == null ||
          !matchingWifi.connected || matchingWifi.permissionRequired || (matchingWifi.name?.trim().isEmpty ?? true) ||
          matchingWifi.matches(preferences.trustedWifiNames)) return false;
      _lastAutomaticWifiContext = context;
      final epoch = matchingWifi.manualStopEpoch!;
      await _replaceCommand(() async {
        final accepted = await _foregroundConnectPolicy(context, epoch, true);
        if (!accepted) return;
        try {
          if (_disposed || _commandNumber != command + 1 ||
              !_connectionCoordinator.ownsOperation(generation) || key == _blockedAutomaticNetworkKey) return;
          _foregroundAutoConnect = true;
          // Existing profile/auth preparation, bound admission and proof flow.
          await _toggleRuntime();
        } finally {
          _foregroundAutoConnect = false;
          await _foregroundConnectPolicy(context, epoch, false);
        }
      }, automatic: true, connectBudget: true);
      return true;
    } on ConnectionOperationSuperseded {
      return false;
    } on Object {
      // An unavailable native observation never authorizes an automatic start.
      return false;
    } finally {
      _physicalNetworkObservationInFlight = false;
    }
  }

  Future<bool> _authorizeWindowsTunnelConnect() async {
    if (_appContext.hostPlatform != HostPlatform.windows) {
      return true;
    }
    final authorizer = _windowsTunnelAuthorizer;
    final result = authorizer != null
        ? await authorizer()
        : await requestPokrovWindowsTunnelAuthorization(
            _appContext.hostPlatform,
          );
    if (_disposed) {
      return false;
    }
    if (result == PokrovWindowsTunnelAuthorization.allowed) {
      return true;
    }
    final message = result == PokrovWindowsTunnelAuthorization.unavailable
        ? 'Служба POKROV недоступна. Переустанови приложение или запусти восстановление.'
        : 'Служба POKROV не прошла проверку подлинности или совместимости.';
    _update(() {
      _runtimeHeadline = message;
    });
    _notify(message);
    return false;
  }

  Future<PokrovWifiNetworkStatus?> _activeTrustedWifi() async {
    final preferences = _clientExperience.routingPreferences;
    if (!preferences.pauseOnTrustedWifi ||
        preferences.trustedWifiNames.isEmpty) {
      return null;
    }
    final status = await _readCurrentWifi();
    final current = _clientExperience.routingPreferences;
    return current.pauseOnTrustedWifi && status.matches(current.trustedWifiNames)
        ? status : null;
  }

  Future<bool> _blockConnectOnTrustedWifi(
      {required int ownerGeneration}) async {
    final trusted = await _activeTrustedWifi();
    if (_disposed || !_connectionCoordinator.ownsOperation(ownerGeneration)) {
      throw const ConnectionOperationSuperseded();
    }
    if (trusted == null || _disposed) {
      return false;
    }
    final name = trusted.name?.trim();
    final message = name == null || name.isEmpty
        ? 'Подключение остановлено в доверенной Wi-Fi сети.'
        : 'Подключение остановлено в доверенной сети «$name».';
    _update(() {
      _runtimeHeadline =
          '$message Отключи паузу в правилах для ручного подключения.';
    });
    _notify(message, tone: PokrovSnackTone.info);
    return true;
  }

  Future<bool> _pauseRunningTunnelOnTrustedWifi() async {
    if (_disposed ||
        _runtimeBusy ||
        _runtimeSnapshot?.phase != RuntimePhase.running) {
      return true;
    }
    final trusted = await _activeTrustedWifi();
    if (_disposed ||
        trusted == null ||
        _runtimeBusy ||
        _runtimeSnapshot?.phase != RuntimePhase.running) {
      return true;
    }

    _update(() {
      _runtimeBusy = true;
      _runtimeIntent = ConnectionTransitionIntent.disconnect;
    });
    final generation = _connectionCoordinator.operationGeneration;
    Future<T> runOwnedRuntimeAction<T>(
      String operation,
      Future<T> Function() action,
    ) =>
        _withRuntimeActionTimeout(operation, action,
            ownerGeneration: generation);
    _publish();
    try {
      await _recordTrafficBeforeReplacement(generation);
      var current = await runOwnedRuntimeAction(
        'trustedWifiDisconnect',
        _runtimeEngine.disconnect,
      );
      current = await _settleRuntimeDisconnectTransition(
        current,
        ownerGeneration: generation,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return false;
      }
      _update(() => _runtimeSnapshot = current);
      if (!_runtimeStopConfirmed(current)) {
        throw const BootstrapFailure(
            'Отключение в доверенной Wi-Fi сети не подтверждено. Попробуй ещё раз.',
            code: 'connect_cancel_unconfirmed', operation: 'cancel_connect');
      }
      final name = trusted.name?.trim();
      _update(() {
        _activePhase = null;
        _connectionFailureMessage = null;
        _runtimeHeadline = name == null || name.isEmpty
            ? 'POKROV поставлен на паузу в доверенной Wi-Fi сети.'
            : 'POKROV поставлен на паузу в сети «$name».';
      });
      _recordProtectionEvent(
        kind: 'trusted_wifi_pause',
        title: 'Пауза в доверенной сети',
        detail: name == null || name.isEmpty
            ? 'Подключение остановлено по правилу для доверенной сети Wi-Fi.'
            : 'Подключение остановлено по правилу для сети «$name».',
        tone: PokrovProtectionEventTone.neutral,
      );
      return true;
    } on ConnectionOperationSuperseded {
      return false;
    } on Object catch (error) {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          _activePhase = ConnectionPhase.actionRequired;
          _runtimeHeadline = _connectionFailureMessage = error is BootstrapFailure
              ? _bootstrapFailureMessage(error) : _runtimeUnexpectedErrorMessage(error);
        });
      }
      return false;
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          _runtimeBusy = false;
          _runtimeIntent = ConnectionTransitionIntent.none;
        });
      }
      _publish();
    }
  }

  void _dismissConnectHint() {
    if (_connectHintDismissed) {
      return;
    }
    _update(() {
      _connectHintDismissed = true;
    });
    unawaited(_connectHintStore.markCompleted());
  }

  Future<void> _repairRuntime({
    ValueChanged<_ProtectionRepairStep>? onStep,
    ValueChanged<Future<void> Function()?>? onCancelAvailable,
  }) async {
    if (_runtimeBusy) {
      if (!_disposed) {
        _update(() {
          _runtimeHeadline =
              'POKROV уже выполняет действие. Дождись завершения.';
        });
      }
      throw const _ProtectionRepairBusy();
    }
    _cancelPostConnectHostHealthPolling();
    _stopTransportPolicyRefresh();

    _update(() {
      _connectionCoordinator.beginAction(ConnectionTransitionIntent.recover,
          allowConnectCancellation: const {
                HostPlatform.android,
                HostPlatform.windows,
                HostPlatform.linux
              }.contains(_appContext.hostPlatform) &&
              _runtimeEngine is RuntimeConnectCancellation,
          onSlowStage: _handleSlowConnectionStage);
      _runtimeHeadline = 'Проверяем и восстанавливаем подключение…';
    });
    final generation = _connectionCoordinator.operationGeneration;
    final completion = Completer<void>();
    _primaryConnectCompletion = completion;
    Future<T> runOwnedRuntimeAction<T>(
      String operation,
      Future<T> Function() action,
    ) =>
        _withRuntimeActionTimeout(operation, action,
            ownerGeneration: generation);

    try {
      if (_connectionCoordinator.canCancelPrimaryConnect) {
        onCancelAvailable?.call(() async {
          if (_connectionCoordinator.ownsOperation(generation) &&
              _connectionCoordinator.canCancelPrimaryConnect) {
            await cancel();
          }
        });
      }
      final knownSnapshot = _runtimeSnapshot;
      RuntimeSnapshot current = knownSnapshot ??
          await runOwnedRuntimeAction(
            'repairSnapshot',
            _runtimeEngine.snapshot,
          );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      _runtimeSnapshot = current;
      if ((current.phase == RuntimePhase.running || _protectedHandoffActive) &&
          _runtimeEngine is RuntimeProtectedHandoff &&
          !(_bootstrapper is AppFirstTransportManifestService &&
              (_bootstrapper as AppFirstTransportManifestService).transportManifestEnabled)) {
        onStep?.call(_ProtectionRepairStep.refreshProfile);
        await _recoverCandidateConnection(current, _activeCandidateRef ?? _candidateRef ?? '',
            ownerGeneration: generation);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          throw const ConnectionOperationSuperseded();
        }
        onStep?.call(_ProtectionRepairStep.verifyProtection);
        if (_runtimeSnapshot?.isCleanlyHealthy != true || _activePhase == ConnectionPhase.actionRequired) {
          throw BootstrapFailure(_runtimeHeadline ?? 'Не удалось восстановить подключение.');
        }
        _recordProtectionEvent(kind: 'repair_success', title: 'Подключение восстановлено',
            detail: 'Соединение и выход через VPN проверены.', tone: PokrovProtectionEventTone.success);
        return;
      }
      onStep?.call(_ProtectionRepairStep.stopOldConnection);
      if (current.phase == RuntimePhase.running || current.connectionPending) {
        await _recordTrafficBeforeReplacement(generation);
        current = await runOwnedRuntimeAction(
          'repairDisconnect',
          _runtimeEngine.disconnect,
        );
        current = await _settleRuntimeDisconnectTransition(
          current,
          ownerGeneration: generation,
        );
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          throw const ConnectionOperationSuperseded();
        }
        // A later profile/stage failure must not leave Home or the sheet
        // displaying the pre-repair running snapshot as active protection.
        _update(() {
          _runtimeSnapshot = current;
          _runtimeHeadline = current.message;
        });
        if (!_runtimeStopConfirmed(current)) {
          throw const BootstrapFailure(
              'Остановка прежнего подключения не подтверждена. Восстановление прервано.');
        }
        _protectedHandoffActive = false;
      }
      if (!_canPrimaryConnect(current)) {
        throw StateError('на этом устройстве не завершена подготовка подключения');
      }
      if (current.canInitialize &&
          current.phase == RuntimePhase.artifactReady) {
        current = await runOwnedRuntimeAction(
          'repairInitialize',
          _runtimeEngine.initialize,
        );
      }

      // Reuse the normal connect barrier: a pending host invalidation must
      // finish before repair can stage a replacement profile.
      final invalidated = await _waitForQuickSettingsInvalidation(
        _managedProfileRevision,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (!invalidated) {
        throw const BootstrapFailure(
          'Не удалось обновить настройки для быстрого подключения. Попробуй ещё раз.',
        );
      }

      final profileRevision = _managedProfileRevision;

      // A repair always resolves the current account/node/routing contract.
      // Staging is idempotent on the host and the loop runs exactly once.
      onStep?.call(_ProtectionRepairStep.refreshProfile);
      _managedProfileDirty = true;
      final managedProfile =
          await _resolveManagedProfile(ownerGeneration: generation);
      current = await runOwnedRuntimeAction(
        'repairStageManagedProfile',
        () => _stageManagedProfileWithLeaseBinding(managedProfile),
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (profileRevision != _managedProfileRevision) {
        _update(() {
          _runtimeSnapshot = current;
          _managedProfileDirty = true;
        });
        throw const BootstrapFailure(
          'Настройки изменились. Подключись еще раз, чтобы обновить профиль.',
        );
      }
      _managedProfileDirty = false;
      _rememberStagedHelper(managedProfile.warpPolicy);
      _stagedTcpFallbackFromRevision = managedProfile.tcpFallbackFromRevision;
      _stagedNodeCode = _resolvedProfileNodeCode;
      _stagedVariantId = _resolvedProfileVariantId;
      _rememberStagedCandidateVariant(managedProfile, generation);
      _stagedCacheInputs = _managedProfileCacheInputs;
      _stagedProfileCacheEntryId = managedProfile.cacheEntryId;
      _cachedProfileFallbackGate.markFreshProfileStaged();
      onStep?.call(_ProtectionRepairStep.verifyProtection);
      current = await runOwnedRuntimeAction(
        'repairConnect',
        _runtimeEngine.connect,
      );
      current = await _settleRuntimeTransition(
        current,
        ownerGeneration: generation,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (current.phase == RuntimePhase.running) {
        if (_isConnectionProven(current)) {
          _finalizeProvenConnection(current);
        }
        _schedulePostConnectHostHealthRefresh(current);
      }
      _update(() {
        _runtimeSnapshot = current;
        _runtimeHeadline = current.phase == RuntimePhase.running
            ? current.isCoreEgressValidationPending
                ? 'Проверяем выход через VPN…'
                : current.isCleanlyHealthy
                    ? 'Подключение восстановлено.'
                    : 'Подключение восстановлено с предупреждением.'
            : current.message;
      });
      if (current.phase != RuntimePhase.running) {
        throw StateError(
          current.message.trim().isEmpty
              ? 'подключение не подтверждено'
              : current.message,
        );
      }
      _recordProtectionEvent(
        kind: current.isCoreEgressValidationPending
            ? 'repair_egress_checking'
            : current.hasCoreEgressValidationFailure
                ? 'repair_egress_failed'
                : 'repair_success',
        title: current.isCoreEgressValidationPending
            ? 'Проверяем выход через VPN'
            : current.hasCoreEgressValidationFailure
                ? 'Выход через VPN не подтверждён'
                : 'Подключение восстановлено',
        detail: current.isCoreEgressValidationPending
            ? 'Проверяем интернет через выбранный сервер.'
            : current.hasCoreEgressValidationFailure
                ? 'Не удалось проверить интернет через выбранный сервер.'
                : current.isCleanlyHealthy
                    ? 'Настройки обновлены. Проверка соединения прошла.'
                    : 'Настройки обновлены. Соединение запущено, но одна из проверок требует внимания.',
        tone: current.isCleanlyHealthy
            ? PokrovProtectionEventTone.success
            : PokrovProtectionEventTone.warning,
      );
    } on ConnectionOperationSuperseded {
      rethrow;
    } on BootstrapFailure catch (error) {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      _update(() { _runtimeHeadline = error.message; });
      unawaited(_reportClientRuntimeError('connect_failed', failureReason: error.reason,
          failureRequestId: error.requestId));
      _notify(error.message, tone: PokrovSnackTone.danger);
      _recordProtectionEvent(
        kind: 'repair_failed',
        title: 'Восстановление не завершено',
        detail: 'Ограниченный цикл остановлен. Можно повторить вручную.',
        tone: PokrovProtectionEventTone.error,
      );
      rethrow;
    } on Object catch (error) {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      final message = _runtimeUnexpectedErrorMessage(error);
      _update(() {
        _runtimeHeadline = message;
      });
      unawaited(_reportClientRuntimeError('connect_unexpected'));
      _notify(message, tone: PokrovSnackTone.danger);
      _recordProtectionEvent(
        kind: 'repair_failed',
        title: 'Восстановление не завершено',
        detail: 'Ограниченный цикл остановлен. Можно повторить вручную.',
        tone: PokrovProtectionEventTone.error,
      );
      rethrow;
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          if (_activePhase != ConnectionPhase.actionRequired) _activePhase = null;
          _connectionCoordinator.finishAction();
        });
      }
      if (!completion.isCompleted) completion.complete();
      if (identical(_primaryConnectCompletion, completion)) {
        _primaryConnectCompletion = null;
      }
      onCancelAvailable?.call(null);
      await _enforceKnownAccessDenial();
    }
  }

  Future<void> _reportFirstSessionEvent(
    String eventName, {
    required String stage,
    required String result,
    String errorCode = '',
    bool? retryable,
  }) async {
    final service = _firstSessionEventService;
    if (service == null) {
      return;
    }
    try {
      await service.reportFirstSessionEvent(
        hostPlatform: _appContext.hostPlatform,
        eventName: eventName,
        stage: stage,
        result: result,
        errorCode: errorCode,
        retryable: retryable,
      );
    } on Object {
      // First-session telemetry is best-effort and never gates access.
    }
  }

  Future<void> _enforceKnownAccessDenial() async {
    if (_disposed || !_accessDenialPending || _runtimeBusy) return;
    _accessDenialPending = false;
    if (_runtimeSnapshot?.phase != RuntimePhase.running &&
        _runtimeSnapshot?.connectionPending != true && !retainsProtection) {
      _invalidateQuickSettingsProfile();
      return;
    }
    _cancelPostConnectHostHealthPolling();
    _update(() {
      _runtimeBusy = true;
      _runtimeIntent = ConnectionTransitionIntent.disconnect;
    });
    final generation = _connectionCoordinator.operationGeneration;
    Future<T> runOwnedRuntimeAction<T>(
      String operation,
      Future<T> Function() action,
    ) =>
        _withRuntimeActionTimeout(operation, action,
            ownerGeneration: generation);
    try {
      var current = await runOwnedRuntimeAction(
        'accessDeniedDisconnect',
        _runtimeEngine.disconnect,
      );
      current = await _settleRuntimeDisconnectTransition(
        current,
        ownerGeneration: generation,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      _update(() {
        _runtimeSnapshot = current;
        _runtimeHeadline =
            'Доступ не активен. Продли доступ, чтобы подключиться.';
      });
      _invalidateQuickSettingsProfile();
    } on ConnectionOperationSuperseded {
      return;
    } on Object catch (error) {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() => _runtimeHeadline = _runtimeUnexpectedErrorMessage(error));
      }
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          _runtimeBusy = false;
          _runtimeIntent = ConnectionTransitionIntent.none;
        });
      }
      _publish();
    }
  }

  Future<RuntimeSnapshot> _runRuntimeAction(
    Future<RuntimeSnapshot> Function() action,
  ) async {
    if (_runtimeBusy) throw const ConnectionOperationSuperseded();
    // A read observes the existing connection and background cache owner.
    // Commands and account/profile changes still replace their generations.
    _update(() {
      _connectionCoordinator.updateActionInFlight(true, preserveOperation: true);
    });
    final generation = _connectionCoordinator.operationGeneration;

    late RuntimeSnapshot snapshot;
    try {
      snapshot = await action();
      if (!_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (_disposed) {
        return snapshot;
      }

      _update(() {
        _runtimeSnapshot = snapshot;
        _runtimeHeadline = null;
      });
      _publish();
      if (_firstLaunchStep == _FirstLaunchStep.ready) {
        unawaited(_reportClientLifecycle("runtime_observed"));
      }
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          _runtimeBusy = false;
        });
      }
      await _enforceKnownAccessDenial();
      _publish();
    }
    if (!_connectionCoordinator.ownsOperation(generation)) {
      throw const ConnectionOperationSuperseded();
    }
    return _runtimeSnapshot ?? snapshot;
  }

  Future<RuntimeSnapshot> _snapshotWithTransportReconciliation() async {
    final generation = _connectionCoordinator.operationGeneration;
    final snapshot = await _withRuntimeActionTimeout('snapshot', _runtimeEngine.snapshot,
        ownerGeneration: generation);
    if (_disposed || !_connectionCoordinator.ownsOperation(generation))
      throw const ConnectionOperationSuperseded();
    if (!_requiresTransportReconciliation(snapshot)) return snapshot;
    // A new UI owner cannot inherit an unfinished proof or an accepted lease's
    // exact identity. The native service may keep the lease while UI is absent;
    // on reattachment, stop before selecting again under fresh policy.
    if (!_disposed)
      _update(() {
        _runtimeSnapshot = snapshot;
        _runtimeHeadline = null;
      });
    final stopped = await _withRuntimeActionTimeout(
        'unownedTransportStop', _runtimeEngine.disconnect,
        ownerGeneration: generation);
    return _settleRuntimeDisconnectTransition(stopped,
        ownerGeneration: generation);
  }

  bool _requiresTransportReconciliation(RuntimeSnapshot snapshot) =>
      snapshot.phase == RuntimePhase.running &&
      !_connectionCoordinator.actionInFlight &&
      (snapshot.transportProofPending == true ||
          (snapshot.transportLeaseActive == true &&
              !_connectionCoordinator.hasActiveTransportLease));

  Future<void> _refreshRuntimeSnapshot() async {
    final previous = _runtimeSnapshot;
    final previousCandidateRef = _activeCandidateRef;
    RuntimeSnapshot snapshot;
    try {
      snapshot = await _runRuntimeAction(() async {
        final current = await _snapshotWithTransportReconciliation();
        if (const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) && current.canInitialize &&
            (current.phase == RuntimePhase.artifactReady ||
                current.phase == RuntimePhase.configStaged && current.coreVersion == null)) {
          return _withRuntimeActionTimeout('initialize', _runtimeEngine.initialize);
        }
        return current;
      });
    } on ConnectionOperationSuperseded {
      return;
    } on Object {
      if (_runtimeSnapshot != null &&
          _requiresTransportReconciliation(_runtimeSnapshot!)) return;
      rethrow;
    }
    if (_clientExperienceLoaded && previous?.availableTransportFeatures.isNotEmpty != true &&
        snapshot.availableTransportFeatures.isNotEmpty && _canUseAutomaticWhitelist(_managedProfileCacheInputs)) {
      unawaited(_refreshManagedProfileCache());
    }
    if (await _observePhysicalNetwork(snapshot)) return;
    if (snapshot.phase == RuntimePhase.running) {
      if (_isConnectionProven(snapshot) && !_protectedHandoffActive) {
        _finalizeProvenConnection(snapshot);
      } else if (snapshot.transportProofPending != true &&
          _appContext.hostPlatform == HostPlatform.android &&
          snapshot.coreEgressValidated == null) {
        _schedulePostConnectHostHealthRefresh(snapshot);
      }
    }
    await _refreshSmartAccessLeases();
    _recoverUnexpectedNativeStop(previous, _runtimeSnapshot ?? snapshot, previousCandidateRef);
  }

  Future<void> _refreshDesktopRuntimeSnapshot() async {
    if (_disposed || _runtimeBusy) return;
    final generation = _connectionCoordinator.operationGeneration;
    final observed = _runtimeSnapshot;
    final previousCandidateRef = _activeCandidateRef;
    RuntimeSnapshot? refreshed;
    try {
      refreshed = await _withRuntimeActionTimeout(
        'desktopServiceStatus',
        _runtimeEngine.snapshot,
      );
    } on Object {
      // An unavailable observer cannot retain the previous protection proof.
      // The next local poll can recover without reconnecting or fetching API.
    }
    if (_disposed ||
        _runtimeBusy ||
        !_connectionCoordinator.ownsOperation(generation) ||
        !identical(observed, _runtimeSnapshot)) {
      return;
    }
    if (refreshed != null && _requiresTransportReconciliation(refreshed)) {
      _update(() {
        _runtimeSnapshot = refreshed;
        _runtimeHeadline = null;
      });
      try {
        await _refreshRuntimeSnapshot();
      } on Object {
        // The unowned native snapshot remains unverified after a failed stop.
      }
      return;
    }
    final unchanged = identical(observed, refreshed) ||
        (observed != null &&
            refreshed != null &&
            observed.hasSameStateAs(refreshed));
    if (refreshed != null && _runtimeStatsSnapshotAttempt == _connectionAttemptNumber) {
      _connectionDiagnostic?.recordRuntime(refreshed);
    }
    if (!unchanged) {
      _update(() {
        _runtimeSnapshot = refreshed;
        if (observed?.phase != refreshed?.phase ||
            observed?.isCleanlyHealthy != refreshed?.isCleanlyHealthy) {
          _runtimeHeadline = null;
        }
      });
    } else if (refreshed != null && _activePhase == ConnectionPhase.actionRequired &&
        _reconcileHealthyNativeRecovery(refreshed)) {
      // A healthy observation can arrive while recovery is still in flight.
      // Recheck the unchanged state once the action is finished, using the
      // same owner and fresh-proof requirements as any changed observation.
      final recovered = refreshed;
      _update(() {
        _runtimeSnapshot = recovered;
        _finalizeProvenConnection(recovered);
      });
    }
    if (refreshed != null && await _observePhysicalNetwork(refreshed)) return;
    // A UI/resume read may already have adopted this failure. Recovery belongs
    // to the active candidate, not to which observer first saw the snapshot.
    if (refreshed != null && (_isLocalSmartAccessFailure(refreshed) ||
        _transportCatalog != null && previousCandidateRef != null &&
        refreshed.hasCoreEgressProbeFailure)) {
      _scheduleCandidateRecovery(refreshed, previousCandidateRef: previousCandidateRef);
    } else if (_isCurrentSmartAccessVpnFallback(refreshed) &&
        refreshed!.hasCoreEgressProbeFailure) {
      _handleFailedManagedProfile(refreshed);
    }
    if (refreshed != null) _recoverUnexpectedNativeStop(observed, refreshed, previousCandidateRef);
    if (!unchanged) unawaited(_reportClientLifecycle("runtime_observed"));
  }

  static const _nativeMutationOperations = {
    'initialize',
    'repairInitialize',
    'stageManagedProfile',
    'repairStageManagedProfile',
    'stageWarpFallbackProfile',
    'migrateCachedAndroidProfile',
    'connect',
    'repairConnect',
    'connectWithoutWarp',
    'disconnect',
    'repairDisconnect',
    'trustedWifiDisconnect',
    'accessDeniedDisconnect',
    'unownedTransportStop',
    'applyWarpFallback',
    'replaceManagedProfile',
  };

  Future<T> _withRuntimeActionTimeout<T>(
    String operation,
    Future<T> Function() action, {
    int? ownerGeneration,
  }) async {
    // Linux and Windows IPC own their native deadlines and cancellation/cleanup.
    // The shorter UI deadline must not discard an authorized mutation's outcome.
    final engine = _runtimeEngine;
    final generation =
        ownerGeneration ?? _connectionCoordinator.operationGeneration;
    if (_invitationAuthorityGeneration == generation && const {
      'stageManagedProfile', 'repairStageManagedProfile', 'connect', 'repairConnect',
      'replaceManagedProfile',
    }.contains(operation)) _invitationAuthority?.requireLive();
    final attempt = _connectionAttemptNumber;
    final RuntimeConnectCancellation? cancellation =
        engine is RuntimeConnectCancellation
            ? engine as RuntimeConnectCancellation
            : null;
    String? startedRequest;
    try {
      final result = await _connectionCoordinator.runWithTimeout(
        operation,
        () {
          final previous = cancellation?.activeConnectRequestId;
          final pending = action();
          if (_nativeMutationOperations.contains(operation)) {
            final tracked = pending.then<Object?>((value) => value);
            _runtimeActionsInFlight.add(tracked);
            unawaited(tracked
                .then<void>((_) => _runtimeActionsInFlight.remove(tracked),
                    onError: (Object _) {
              _runtimeActionsInFlight.remove(tracked);
            }));
          }
          final current = cancellation?.activeConnectRequestId;
          if (current != previous) {
            startedRequest = current;
            if (current != null &&
                !_disposed &&
                _connectionCoordinator.ownsOperation(generation) &&
                _connectionCoordinator.canCancelPrimaryConnect) {
              _update(() => _connectionCoordinator
                  .bindCancellableConnect(current, generation: generation));
            }
          }
          return _nativeMutationOperations.contains(operation) ? pending : Future.any<T>([
            pending,
            _connectionCoordinator.whenOperationChanges(generation).then<T>(
                (_) => throw const ConnectionOperationSuperseded()),
          ]);
        },
        ownerGeneration: generation,
        timeout: _withinConnectBudget(_appContext.hostPlatform == HostPlatform.android &&
                const {'initialize', 'repairInitialize'}.contains(operation)
            ? const Duration(seconds: 90)
            : _actionTimeout),
        hostOwnsTimeout: _nativeMutationOperations.contains(operation) &&
            (_appContext.hostPlatform == HostPlatform.linux ||
                _appContext.hostPlatform == HostPlatform.windows),
      );
      if (_nativeMutationOperations.contains(operation) &&
          !const {'initialize', 'repairInitialize'}.contains(operation) &&
          result is RuntimeSnapshot) {
        _runtimeStatsSnapshotAttempt = attempt;
      }
      return result;
    } on Object catch (error) {
      if (error is TimeoutException || error is ConnectionOperationSuperseded) {
        await _cancelOwnedConnect(cancellation, startedRequest);
      }
      rethrow;
    }
  }

  Future<void> _cancelOwnedConnect(
      RuntimeConnectCancellation? engine, String? requestId) async {
    if (engine == null || requestId == null) return;
    try {
      await engine
          .cancelConnectRequest(requestId)
          .timeout(const Duration(seconds: 3));
    } on Object {
      throw const BootstrapFailure(
        'Отмена подключения не подтверждена. Проверь состояние POKROV и отключи его при необходимости.',
        code: 'connect_cancel_unconfirmed',
        operation: 'cancel_connect',
      );
    }
  }

  bool get _routingCatalogEnabled {
    final service = _bootstrapper;
    return service is AppFirstRoutingCatalogService &&
        (service as AppFirstRoutingCatalogService).routingCatalogEnabled;
  }

  bool get _selectiveServicesAvailable =>
      _routingCatalogEnabled &&
      (_appContext.hostPlatform == HostPlatform.android ||
          _appContext.hostPlatform == HostPlatform.windows);

  bool get _usesOwnedWindowsDns =>
      _appContext.hostPlatform == HostPlatform.windows && windowsOwnedDnsConfigured;

  bool get _localSmartAccessSelected =>
      !_usesOwnedWindowsDns &&
      _selectedRouteMode == RouteMode.selectiveServices &&
      _selectiveServicesAvailable &&
      _bootstrapper is AppFirstRuntimeBootstrapper &&
      (_bootstrapper as AppFirstRuntimeBootstrapper).smartAccessEnabled;

  bool get _smartAccessEligible =>
      !_usesOwnedWindowsDns && _subscriptionInfo?.smartAccessEligible == true;

  String? get _catalogSelectionAccessState {
    final access = _freeProfileAccess;
    if (access != null && access.hasKnownAccessState && access.isConsistent) {
      return access.accessState;
    }
    final subscription = _subscriptionInfo;
    return subscription != null && subscription.lane != 'expiredOrBlocked' &&
        const {'trial_premium', 'bonus_premium', 'paid_unlimited',
          'free_monthly', 'free_soft_mode'}.contains(subscription.accessState)
        ? subscription.accessState : null;
  }

  Future<VerifiedSmartAccessProviderPolicy> _loadSmartDnsProviders() async {
    if (!_smartAccessEligible) {
      throw const RoutingCatalogFailure('smart_access_access_denied');
    }
    final service = _bootstrapper;
    final revision = _managedProfileRevision;
    final generation = _connectionCoordinator.operationGeneration;
    bool current() => !_disposed && revision == _managedProfileRevision &&
        _connectionCoordinator.ownsOperation(generation);
    if (service is! AppFirstSmartAccessService ||
        !(service as AppFirstSmartAccessService).smartAccessEnabled ||
        !const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    return (service as AppFirstSmartAccessService).fetchSmartAccessProviders(
      hostPlatform: _appContext.hostPlatform, operationIsCurrent: current,
      remainingBudget: _actionTimeout,
      cancelled: _connectionCoordinator.whenOperationChanges(generation),
    ).timeout(_actionTimeout);
  }

  Future<_CatalogServiceSelectionData> _loadCatalogServiceSelection(
      {required bool Function() isCurrent,
      required Future<void> cancelled}) async {
    var stage = 'access';
    try {
      final service = _bootstrapper;
      final revision = _managedProfileRevision;
      final generation = _connectionCoordinator.operationGeneration;
      if (_catalogSelectionAccessState == null && _selectiveServicesAvailable &&
          service is AppFirstClientDataService) {
        final subscription = await (service as AppFirstClientDataService)
            .fetchClientSubscription(hostPlatform: _appContext.hostPlatform,
                requestTimeout: _actionTimeout, cancelled: cancelled);
        if (_disposed || !isCurrent() || revision != _managedProfileRevision ||
            !_connectionCoordinator.ownsOperation(generation)) {
          throw const RoutingCatalogFailure('catalog_preview_superseded');
        }
        _subscriptionInfo = subscription;
      }
      final accessState = _catalogSelectionAccessState;
      bool metadataCurrent() =>
          !_disposed &&
          isCurrent() &&
          _selectiveServicesAvailable &&
          revision == _managedProfileRevision &&
          _catalogSelectionAccessState == accessState &&
          _connectionCoordinator.ownsOperation(generation);
      if (!_selectiveServicesAvailable ||
          service is! AppFirstRoutingCatalogService ||
          accessState == null || accessState.isEmpty) {
        throw const RoutingCatalogFailure('catalog_selective_unavailable');
      }
      stage = 'catalog';
      final result = await (service as AppFirstRoutingCatalogService)
          .fetchRoutingCatalog(hostPlatform: _appContext.hostPlatform)
          .timeout(_actionTimeout);
      if (result == null)
        throw const RoutingCatalogFailure('catalog_selective_unavailable');
      final catalog = RoutingCatalogPolicy.fromVerified(result.catalog);
      stage = 'native_snapshot';
      final native = await _runtimeEngine.snapshot().timeout(_actionTimeout);
      if (_disposed ||
          !_selectiveServicesAvailable ||
          revision != _managedProfileRevision ||
          _catalogSelectionAccessState != accessState) {
        throw const RoutingCatalogFailure('catalog_preview_superseded');
      }
      RuntimeSmartAccessLeaseState? runtime;
      DateTime? runtimeObservedAt;
      final engine = _runtimeEngine;
      final digest = native.effectiveProfileDigest;
      bool runtimeCurrent() {
        final binding = _connectionCoordinator.activeSmartAccessLeases;
        final now = DateTime.now().toUtc();
        return !_disposed &&
            isCurrent() &&
            !_runtimeBusy &&
            _connectionCoordinator.ownsOperation(generation) &&
            _runtimeSnapshot?.phase == RuntimePhase.running &&
            _runtimeSnapshot?.effectiveProfileDigest == digest &&
            binding != null &&
            binding.profileDigest == digest &&
            binding.catalogExpiresAt != null &&
            now.isBefore(binding.catalogExpiresAt!) &&
            !_connectionCoordinator.receivedCatalogRevocation(binding);
      }

      if (engine is RuntimeSmartAccessBackgroundControl &&
          native.phase == RuntimePhase.running &&
          native.smartAccessRuntimeControlVersion == 1 &&
          digest != null &&
          runtimeCurrent()) {
        try {
          final state = await (engine as RuntimeSmartAccessBackgroundControl)
              .readSmartAccessLeases(digest)
              .timeout(_actionTimeout);
          if (runtimeCurrent()) {
            runtime = state;
            runtimeObservedAt = DateTime.now().toUtc();
          }
        } on Object {
          // Native state is optional presentation data, never inferred from the
          // prepared catalog or retained inventory when readback is unavailable.
        }
      }
      final smartAccessEnabled = _smartAccessEligible && service is AppFirstSmartAccessService &&
          (service as AppFirstSmartAccessService).smartAccessEnabled;
      VerifiedSmartAccessProviderPolicy? providers;
      DateTime? providersObservedAt;
      if (smartAccessEnabled &&
          service is AppFirstSmartAccessService &&
          metadataCurrent() &&
          catalog.services
              .any((item) => item.providerCapabilityRefs.isNotEmpty)) {
        try {
          providers = await (service as AppFirstSmartAccessService)
              .fetchSmartAccessProviders(
                  hostPlatform: _appContext.hostPlatform,
                  operationIsCurrent: metadataCurrent,
                  remainingBudget: _actionTimeout,
                  cancelled: Future.any<void>([
                    cancelled,
                    _connectionCoordinator.whenOperationChanges(generation)
                  ]))
              .timeout(_actionTimeout);
          providersObservedAt = DateTime.now().toUtc();
        } on Object {
          // Optional signed metadata must not block a valid catalog selection.
          // Missing evidence remains unknown and never grants route authority.
        }
      }
      if (_disposed ||
          revision != _managedProfileRevision ||
          _catalogSelectionAccessState != accessState) {
        throw const RoutingCatalogFailure('catalog_preview_superseded');
      }
      return _CatalogServiceSelectionData(
          catalog: catalog,
          platform: _appContext.hostPlatform.name,
          accessState: accessState,
          profileRevision: revision,
          nativeWindowVersion: native.routingCatalogWindowVersion,
          runtime: runtime,
          runtimeObservedAt: runtimeObservedAt,
          runtimeIsCurrent: runtimeCurrent,
          runtimeInvalidated:
              _connectionCoordinator.whenOperationChanges(generation),
          smartAccessEnabled: smartAccessEnabled,
          providerPolicy: providers,
          providerPolicyObservedAt: providersObservedAt,
          metadataIsCurrent: metadataCurrent);
    } on Object catch (error) {
      throw _CatalogServiceSelectionFailure.from(stage, error);
    }
  }

  Future<_RoutingCatalogPreview?> _loadRoutingCatalogPreview() async {
    final service = _bootstrapper;
    if (service is! AppFirstRoutingCatalogService ||
        !(service as AppFirstRoutingCatalogService).routingCatalogEnabled)
      return null;
    final revision = _managedProfileRevision;
    final mode = _selectedRouteMode;
    final access = _freeProfileAccess;
    if (access == null || !access.hasKnownAccessState || !access.isConsistent) {
      throw const RoutingCatalogFailure('catalog_profile_access_invalid');
    }
    final result = await (service as AppFirstRoutingCatalogService)
        .fetchRoutingCatalog(hostPlatform: _appContext.hostPlatform)
        .timeout(_actionTimeout);
    if (result == null) return null;
    final native = await _runtimeEngine.snapshot().timeout(_actionTimeout);
    if (_disposed ||
        revision != _managedProfileRevision ||
        mode != _selectedRouteMode ||
        _freeProfileAccess?.accessState != access.accessState) {
      throw const RoutingCatalogFailure('catalog_preview_superseded');
    }
    final catalog = RoutingCatalogPolicy.fromVerified(result.catalog);
    final policy = compileCatalogDomainPolicy(
      policy: catalog,
      mode: switch (mode) {
        RouteMode.selectiveServices => CatalogRoutingMode.selective,
        RouteMode.fullTunnel => CatalogRoutingMode.full,
        RouteMode.allExceptRu => CatalogRoutingMode.smartSafe,
        RouteMode.selectedApps => CatalogRoutingMode.includeApps,
        RouteMode.excludedApps => CatalogRoutingMode.excludeApps,
      },
      platform: _appContext.hostPlatform.name,
      accessState: access.accessState,
      selectedServiceIds: mode == RouteMode.selectiveServices
          ? _clientExperience.routingPreferences.selectedCatalogServiceIds
          : const {},
      // This is a prospective catalog layer, conditional on a working VPN.
      // It is never an attestation of the currently running native policy.
      vpnAvailable: true,
      now: DateTime.now().toUtc(),
    );
    return _RoutingCatalogPreview(
      catalog: catalog,
      policy: policy,
      usingCache: result.usingCache,
      checkedAt: DateTime.now().toUtc(),
      limitations: [
        if (_appContext.hostPlatform != HostPlatform.android &&
            _appContext.hostPlatform != HostPlatform.windows)
          'Применение каталога на этой платформе пока не поддерживается.',
        if (native.routingCatalogWindowVersion != 1)
          'Модуль подключения пока не подтвердил поддержку каталога; применение недоступно.',
        if (_appContext.hostPlatform == HostPlatform.windows &&
            (mode == RouteMode.selectedApps || mode == RouteMode.excludedApps))
          'В Windows общий системный DNS идёт через VPN. При восстановлении сеть всего устройства может быть временно недоступна.',
        if (_appContext.hostPlatform == HostPlatform.windows &&
            (mode == RouteMode.selectedApps || mode == RouteMode.excludedApps) &&
            !_usesOwnedWindowsDns &&
            _clientExperience.routingPreferences.effectiveDnsTransport ==
                PokrovDnsTransport.direct)
          'Для выбора приложений в Windows включи DNS через VPN.',
        if ((mode == RouteMode.selectedApps ||
                mode == RouteMode.excludedApps) &&
            _selectedAppIds.isEmpty)
          'Перед подключением выбери хотя бы одно приложение.',
      ],
    );
  }

  Future<CatalogAndroidDiscoveryResult> _inspectVerifiedCatalogDirectApps(
      bool fresh) async {
    final service = _bootstrapper;
    if (service is! AppFirstRoutingCatalogService ||
        !(service as AppFirstRoutingCatalogService).routingCatalogEnabled) {
      throw const RoutingCatalogFailure('catalog_discovery_unavailable');
    }
    final result = await (service as AppFirstRoutingCatalogService)
        .fetchRoutingCatalog(hostPlatform: HostPlatform.android)
        .timeout(_actionTimeout);
    if (result == null || !_routingCatalogEnabled) {
      throw const RoutingCatalogFailure('catalog_discovery_unavailable');
    }
    final access = _freeProfileAccess;
    if (_disposed ||
        access == null ||
        !access.hasKnownAccessState ||
        !access.isConsistent) {
      throw const RoutingCatalogFailure('catalog_profile_access_invalid');
    }
    final observations =
        await const CatalogAndroidDiscovery().inspectDirectCandidates(
      RoutingCatalogPolicy.fromVerified(result.catalog),
      accessState: access.accessState,
      fresh: fresh,
    );
    if (_disposed ||
        !_routingCatalogEnabled ||
        _freeProfileAccess?.accessState != access.accessState) {
      throw const RoutingCatalogFailure('catalog_profile_access_changed');
    }
    return observations;
  }

  Future<Set<String>> _loadVerifiedCatalogDirectApps(bool fresh) async {
    final observations = await _inspectVerifiedCatalogDirectApps(fresh);
    return observations.matches.entries
        .where((entry) => entry.value == CatalogAndroidMatch.matched)
        .map((entry) => entry.key)
        .toSet();
  }

  // A single paired call has no alternative to rank. Opening it twice
  // delays startup and can disconnect the node during handoff. The actual
  // VPN must still complete the HTTPS and payload checks.
  ManagedProfilePayload? _pairedCallConnection(
    String profile,
    List<domain.TransportCandidate> candidates,
    Map<String, ManagedProfilePayload> material,
    Set<String> excluded,
  ) {
    final supported = switch (_appContext.hostPlatform) {
      HostPlatform.android => const {'vk_teams_hy2', 'mtslink_vless', 'ktalk_vless'}.contains(profile),
      HostPlatform.windows => profile == 'vk_teams_hy2',
      _ => false,
    };
    if (!supported ||
        candidates.length != 1 || retainsProtection || _runtimeSnapshot?.phase == RuntimePhase.running) {
      return null;
    }
    final ref = candidates.single.candidateRef;
    final exact = material[ref];
    if (excluded.contains(ref) || exact == null || !exact.coreEgressProbeRequired ||
        exact.materialCandidate?.candidateRef != ref || exact.materialCandidate?.profileRef != profile) {
      return null;
    }
    return exact;
  }

  Future<ManagedProfilePayload> _resolveManagedProfile({
    Duration? deadline,
    ManagedProfileCacheInputs? cacheInputs,
    ManagedProfilePayload? previousProfile,
    bool initialProfilePreparation = false,
    bool awaitActivation = false,
    bool coldConnect = false,
    bool suppressWarpRuntime = false,
    int? ownerGeneration,
    String recoveryCandidateRef = '',
    Set<String> excludedCandidateRefs = const {},
    bool smartAccessVpnFallback = false,
    void Function(String)? onMaterialOrigin,
    bool retryCatalogConflict = true,
  }) async {
    final generation = ownerGeneration ?? _connectionCoordinator.operationGeneration;
    final profileRevision = _managedProfileRevision;
    OfflineInvitationManagedProfile? invitation;
    void requireCurrent() {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
          profileRevision != _managedProfileRevision) {
        throw const ConnectionOperationSuperseded();
      }
      invitation?.requireLive();
    }
    requireCurrent();
    if (recoveryCandidateRef.isEmpty) {
      _candidateRef = null;
      _candidateNetworkClass = null;
      _candidateCarrierMccMnc = null;
      _candidateCarrierName = null;
      _candidateAccessNetworkAsn = null;
    }
    _setPhase(recoveryCandidateRef.isEmpty ? ConnectionPhase.preparing : ConnectionPhase.recovering, generation);
    _observability?.enterProfilePhase();
    final cancelled = _connectionCoordinator.actionInFlight
        ? _connectionCoordinator.whenOperationEnds(generation)
        : _connectionCoordinator.whenOperationChanges(generation);
    var inputs = cacheInputs ?? _managedProfileCacheInputs;
    smartAccessVpnFallback = smartAccessVpnFallback ||
        _isCurrentSmartAccessVpnFallback(_runtimeSnapshot);
    if (_pendingFirstProviderQaAdmissionId == null && _localSmartAccessSelected && !smartAccessVpnFallback) {
      _smartAccessRouteProfile = null;
      _transportCatalog = null;
      _candidateNetworkKey = null;
      _activeCandidateRef = null;
      final service = _bootstrapper as AppFirstRuntimeBootstrapper;
      final subscription = await service.fetchClientSubscription(
          hostPlatform: _appContext.hostPlatform,
          requestTimeout: _withinConnectBudget(_actionTimeout), cancelled: cancelled);
      requireCurrent();
      if (subscription.lane == 'expiredOrBlocked') {
        throw const BootstrapFailure('Доступ не активен. Продли доступ, чтобы подключиться.',
            code: 'managed_profile_access_denied', statusCode: 403);
      }
      _subscriptionInfo = subscription;
      if (!subscription.smartAccessEligible) {
        smartAccessVpnFallback = true;
      } else {
        try {
          final engine = _runtimeEngine;
          final probing = _appContext.hostPlatform == HostPlatform.windows &&
              engine is RuntimeCandidateProbing ? engine as RuntimeCandidateProbing : null;
          final network = probing == null ? null : await Future.any<RuntimeCandidateNetwork>([
            probing.readCandidateNetwork(),
            cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
          ]);
          requireCurrent();
          final profile = await _prepareManagedProfile(
              service.buildLocalSmartAccessBase(hostPlatform: _appContext.hostPlatform),
              ownerGeneration: generation,
              localSmartAccessState: subscription.accessState,
              physicalIpv6Available: network?.ipv6Available);
          if (network?.ipv6Available == false) {
            final currentNetwork = await Future.any<RuntimeCandidateNetwork>([
              probing!.readCandidateNetwork(),
              cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
            ]);
            requireCurrent();
            if (currentNetwork.contextRef != network!.contextRef ||
                currentNetwork.ipv6Available != false) {
              throw const BootstrapFailure('Сеть изменилась. Подключись ещё раз.', code: 'candidate_network_changed');
            }
          }
          return profile;
        } on BootstrapFailure catch (error) {
          if (error.code != 'catalog_gateway_lease_missing') rethrow;
          requireCurrent();
          smartAccessVpnFallback = true;
        }
      }
    }
    final signedTransport = _bootstrapper is AppFirstTransportManifestService &&
        (_bootstrapper as AppFirstTransportManifestService).transportManifestEnabled;
    final features = signedTransport ? const <RuntimeTransportFeature>{}
        : _runtimeSnapshot?.availableTransportFeatures ?? const <RuntimeTransportFeature>{};
    final engine = _runtimeEngine;
    final discoverCandidates = !signedTransport && engine is RuntimeCandidateProbing && features.isNotEmpty;
    final useCandidateProbes = discoverCandidates && _connectionCoordinator.actionInFlight;
    domain.TransportCandidate? replacementFor;
    domain.TransportCandidate? rebootSource;
    const unavailableDuringReboot = BootstrapFailure(
        'Сервер перезагружается. Попробуй позже или выбери другой способ подключения.',
        code: 'candidate_reboot_unavailable', operationalCode: 'CONN-008');
    Future<ManagedProfilePayload> resolve({String candidateRef = '', bool select = true,
        domain.TransportCandidate? rebootTarget,
        bool cache = true, Future<void>? stop, Duration? preparationTimeout}) => _bootstrapper.resolveManagedProfile(
      timeout: _connectDeadline?.command == _commandNumber
          ? _withinConnectBudget(preparationTimeout ?? deadline ?? _actionTimeout)
          : preparationTimeout ?? deadline,
      cancelled: stop ?? cancelled,
      hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode,
      tcpFallbackFromRevision: _tcpFallbackFromRevision,
      runtimeFeatures: features,
      coreRelease: _runtimeSnapshot?.coreVersion,
      selectedApps: inputs.selectedApps,
      preferredNodeCode: replacementFor == null && rebootSource == null ? inputs.preferredNodeCode : '',
      preferredVariantId: inputs.preferredNodeCode.trim().isEmpty ? 'direct' : inputs.preferredVariantId,
      preferredCountryCode: rebootSource != null ? rebootTarget?.countryCode ?? ''
          : replacementFor?.countryCode ?? inputs.preferredCountryCode,
      preferredCandidateRef: rebootSource != null ? rebootTarget?.candidateRef ?? '' : inputs.preferredCandidateRef,
      excludedNodeCodes: inputs.preferredNodeCode.trim().isEmpty ? _activeAutomaticNodeExclusions() : const <String>{},
      onAccessWaiting: awaitActivation && preparationTimeout == null
          ? _connectDeadline?.waitForAccess : null,
      onFirstConnect: initialProfilePreparation && useCandidateProbes && candidateRef.isEmpty
          ? (timing) { requireCurrent(); _connectionDiagnostic?.recordFirstConnect(timing); }
          : null,
      autoProbe: useCandidateProbes && candidateRef.isEmpty && inputs.preferredNodeCode.isEmpty &&
          inputs.preferredCountryCode.isEmpty && inputs.preferredCandidateRef.isEmpty,
      selectCandidate: select, selectedCandidateRef: candidateRef, cacheResult: cache,
      waitForVpnNode: initialProfilePreparation && candidateRef.isEmpty &&
          _explicitWarpRuntimeConsent != true,
    );
    if (_bootstrapper is AppFirstRuntimeBootstrapper) {
      invitation = await (_bootstrapper as AppFirstRuntimeBootstrapper).openOfflineInvitationProfile(inputs,
          runtimeFeatures: features, coreRelease: _runtimeSnapshot?.coreVersion,
          operationIsCurrent: () => !_disposed && _connectionCoordinator.ownsOperation(generation) &&
              profileRevision == _managedProfileRevision);
    }
    _invitationAuthority = invitation;
    _invitationAuthorityGeneration = invitation == null ? null : generation;
    final pinnedCandidate = pinnedCandidatePreference(inputs.preferredCandidateRef);
    final manualWhitelistProfile = whitelistProfile(inputs.preferredCandidateRef);
    var refusedRelay = '';
    ManagedProfilePayload payload;
    try {
      payload = invitation?.payload ?? await resolve(candidateRef: pinnedCandidate,
          select: !discoverCandidates, cache: !useCandidateProbes);
    } on BootstrapFailure catch (error) {
      // A retired selection can return 409 before a new catalog is delivered.
      // Use the previous choice only as a constraint on freshly admitted routes.
      if (!useCandidateProbes || !error.isUnavailableManagedCandidate || error.sessionRejected ||
          invitation != null || _tcpFallbackFromRevision.isNotEmpty) rethrow;
      requireCurrent();
      final previous = previousProfile?.transportCatalog ?? _transportCatalog;
      final original = previous == null ? null : inputs.manualRoute(previous,
          proven: previousProfile?.resumeProven == true ? previousProfile?.materialCandidate : null);
      if (error.code == 'country_exit_reboot') {
        if (_temporaryRoute != null || !_canOfferRoute || manualWhitelistProfile.isNotEmpty) rethrow;
        if (pinnedCandidate.isNotEmpty || inputs.preferredNodeCode.isNotEmpty) {
          // A pin alone cannot describe the protocol or whether an ingress bridge is required.
          if (original == null || original.countryCode == 'ZZ' ||
              inputs.preferredCountryCode.isNotEmpty && inputs.preferredCountryCode != original.countryCode) {
            throw unavailableDuringReboot;
          }
          rebootSource = original;
        } else {
          final next = await _countryAlternative(inputs.preferredCountryCode);
          requireCurrent();
          if (next == null) throw unavailableDuringReboot;
          _temporaryRoute = next;
          inputs = _managedProfileCacheInputs;
          _pendingRebootNotice = true;
        }
      } else {
        replacementFor = original;
        // A catalog upgrade or rollback can change relay identifiers. Never
        // probe the refused material again, even if a stale list includes it.
        if (relayProfiles.contains(manualWhitelistProfile) && pinnedCandidate.isNotEmpty) {
          refusedRelay = pinnedCandidate;
        } else if (replacementFor == null) {
          rethrow;
        }
      }
      payload = await resolve(select: false, cache: false);
      if (refusedRelay.isNotEmpty && payload.transportCatalog?.candidates.any((row) =>
          row.profileRef == manualWhitelistProfile && row.candidateRef != refusedRelay &&
          (relayHost(row.candidateRef).isNotEmpty ||
              row.candidateRef == whitelistExit(refusedRelay))) != true) rethrow;
    }
    requireCurrent();
    final catalog = payload.transportCatalog;
    if (rebootSource != null && catalog == null) throw unavailableDuringReboot;
    if ((replacementFor != null || inputs.temporary || manualWhitelistProfile.isNotEmpty) && catalog == null) {
      throw const BootstrapFailure('Нет подходящего сервера в выбранной стране.',
          code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');
    }
    if (!useCandidateProbes && catalog != null &&
        !usesSelectedWhitelistProfile(payload.materialCandidate ?? catalog.selected, inputs.preferredCandidateRef)) {
      throw const BootstrapFailure('Рабочее подключение не найдено. Проверь сеть и попробуй ещё раз.',
          code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');
    }
    if (rebootSource == null && !inputs.temporary && _selectingAnotherCountry(inputs.preferredCountryCode)) {
      _update(() => _requestedCountryCatalog = catalog);
    }
    // An unproven first attempt can expose fresh public choices after failure.
    // Keep the current catalog while a proven or restored tunnel is retained.
    if (rebootSource == null && _activeCandidateRef == null &&
        _runtimeSnapshot?.phase != RuntimePhase.running && !retainsProtection) {
      _update(() => _transportCatalog = catalog);
    }
    if (useCandidateProbes && catalog != null) {
      final probing = engine as RuntimeCandidateProbing;
      final baseWarpPolicy = payload.warpPolicy.withClientLocalDefaults();
      final shouldCheckWarpCandidates = !suppressWarpRuntime &&
          _explicitWarpRuntimeConsent == true &&
          catalog.candidates.any((candidate) => candidate.warpMode != null);
      final warpStatus = shouldCheckWarpCandidates
          ? await _fetchWarpStatusOrNull(ownerGeneration: generation,
              cancelled: cancelled)
          : null;
      requireCurrent();
      final candidateWarpPolicy = (warpStatus?.applyTo(baseWarpPolicy) ?? baseWarpPolicy)
          .withTransport(_clientExperience.routingPreferences.connectionHelper);
      final useWarpCandidates =
          !suppressWarpRuntime &&
          _explicitWarpRuntimeConsent == true &&
          candidateWarpPolicy.canOfferRuntime &&
          (_warpRuntimeRetryPending || _warpRuntimeAttemptAllowed(candidateWarpPolicy));
      final network = await Future.any<RuntimeCandidateNetwork>([
        probing.readCandidateNetwork(),
        cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
      ]);
      requireCurrent();
      final nativeKey = network.selectionKey;
      final context = network.contextRef;
      if (nativeKey == null || nativeKey.isEmpty || context == null || context.isEmpty) {
        throw _missingCandidateNetwork(network);
      }
      final asn = !retainsProtection && _runtimeSnapshot?.phase != RuntimePhase.running &&
              network.networkClass != 'cellular'
          ? payload.accessNetworkAsn : '';
      final key = asn.isNotEmpty ? 'asn:$asn' : nativeKey;
      final offlineKey = _offlineCandidateNetworkKey(nativeKey, context, network.networkClass);
      _candidateNetworkClass = network.networkClass;
      _candidateCarrierMccMnc = network.mccMnc;
      _candidateCarrierName = network.carrierName;
      _candidateAccessNetworkAsn = asn.isEmpty ? null : asn;
      final cache = _bootstrapper;
      if (cache is CachedManagedProfileBootstrapper && invitation == null) {
        final remembered = await (cache as CachedManagedProfileBootstrapper)
            .successfulCandidateRef(inputs, key);
        requireCurrent();
        if (remembered != null) _candidateSelector.restoreSuccess(key, remembered);
      }
      var country = replacementFor?.countryCode ?? inputs.preferredCountryCode;
      if (rebootSource == null && replacementFor == null && inputs.preferredNodeCode.isNotEmpty) {
        for (final candidate in catalog.candidates) {
          if (candidate.nodeCode == inputs.preferredNodeCode) { country = candidate.nodeCountryCode(catalog.candidates); break; }
        }
      }
      if (rebootSource == null && inputs.preferredNodeCode.isNotEmpty && country.isEmpty) {
        throw const BootstrapFailure('В выбранной стране сейчас нет доступного подключения.', code: 'candidate_country_unavailable');
      }
      _setPhase(recoveryCandidateRef.isEmpty ? ConnectionPhase.probing : ConnectionPhase.recovering, generation);
      final initial = payload;
      final bundled = initial.candidateMaterials;
      // Material from the unrestricted discovery read has the wrong cache binding
      // for a manual reboot. Request each compatible target with its own selection.
      final materialized = <String, ManagedProfilePayload>{
        if (rebootSource == null) ...{
          if (bundled.isEmpty) catalog.selectedCandidateRef: initial,
          ...bundled,
        },
      };
      final manualRoute = rebootSource ?? replacementFor ?? inputs.manualRoute(catalog);
      final eligibleCandidates = rebootSource != null
          ? _eligibleResumeCandidates(inputs, rebootSource, catalog, network, reboot: true).toList()
          : catalog.candidates.where((candidate) =>
              candidate.candidateRef != refusedRelay &&
              (candidate.warpMode == 'warp_direct' || country.isEmpty || candidate.nodeCountryCode(catalog.candidates) == country) &&
              inputs.matchesRoute(candidate, manualRoute)).toList();
      final warpCandidates = eligibleCandidates.where((candidate) =>
          candidate.warpMode != null && candidate.warpMode != 'warp_direct' &&
          (candidateWarpPolicy.transport != WarpRuntimeTransport.psiphon ||
              candidate.warpMode == 'proxy_over_warp' && candidate.network == 'tcp')).toList();
      final ordinaryCandidates = eligibleCandidates.where((candidate) => candidate.warpMode == null).toList();
      final directWarpCandidates = eligibleCandidates.where((candidate) =>
          candidate.warpMode == 'warp_direct').toList();
      final groups = manualWhitelistProfile.isNotEmpty
          ? [eligibleCandidates]
          : [
              if (useWarpCandidates && warpCandidates.isNotEmpty) warpCandidates,
              ordinaryCandidates,
              if (useWarpCandidates && candidateWarpPolicy.transport != WarpRuntimeTransport.psiphon) directWarpCandidates,
            ];
      var selectedCandidate = false;
      BootstrapFailure? apiFailure;
      for (final group in groups) {
        if (group.isEmpty) continue;
        final room = _pairedCallConnection(manualWhitelistProfile, group, materialized, excludedCandidateRefs);
        if (room != null) {
          payload = room;
          selectedCandidate = true;
          break;
        }
        final alternateHelper = identical(group, warpCandidates) &&
            candidateWarpPolicy.transport != WarpRuntimeTransport.wireguard;
        final twoWaveWarp = coldConnect && _appContext.hostPlatform == HostPlatform.android &&
            identical(group, warpCandidates) && group.length > 3;
        // DNS handshakes plus the unchanged 64 KiB proof need their own budget.
        final selectionTimeout = alternateHelper
            ? Duration(seconds: candidateWarpPolicy.transport == WarpRuntimeTransport.psiphon ? 60 : 30)
            : manualWhitelistProfile.isNotEmpty
            ? _dnsCandidateTimeoutFor(inputs)
            : identical(group, directWarpCandidates)
            ? const Duration(seconds: 4)
            : identical(group, warpCandidates)
            ? Duration(seconds: twoWaveWarp ? 8 : 5)
            : useWarpCandidates && warpCandidates.isNotEmpty
                ? const Duration(seconds: 7)
                : const Duration(seconds: 12);
        try {
          payload = await _candidateSelector.select(
            onSelected: (ref, udp) => _limitedCandidate = udp == false ? (generation, ref) : null,
            catalog: TransportCandidateCatalog(
                revision: catalog.revision, selectedCandidateRef: catalog.selectedCandidateRef,
                candidates: group),
            network: key, platform: _appContext.hostPlatform,
            ipv6Available: network.ipv6Available,
            networkClass: network.networkClass,
            contextGeneration: context,
            // Country was checked against the full catalog before grouping.
            cancelled: cancelled,
            recoveryCandidateRef: recoveryCandidateRef,
            manualCandidateRef: manualRoute?.candidateRef ?? '',
            excludedCandidateRefs: excludedCandidateRefs,
            diversifyFailedHandoffs: _isWindowsAutoRoute(inputs) && identical(group, ordinaryCandidates),
            probeTimeout: alternateHelper || manualWhitelistProfile.isNotEmpty
                ? selectionTimeout
                : identical(group, ordinaryCandidates)
                ? _ordinaryCandidateProbeTimeout(inputs,
                    initialAndroidPreparation: initialProfilePreparation)
                : const Duration(seconds: 4),
            selectionTimeout: _withinConnectBudget(selectionTimeout),
            probeSettlementTimeout: _candidateWorkTimeout,
            excludeProbeCleanupFromBudget: twoWaveWarp,
            spreadNodes: coldConnect && _isWindowsAutoRoute(inputs) &&
                inputs.routeMode == RouteMode.allExceptRu && identical(group, ordinaryCandidates),
            // Psiphon owns a process-wide datastore. Keep helper startup and
            // shutdown in one slot, including the preferred candidate.
            serialProbes: alternateHelper || manualWhitelistProfile.isNotEmpty,
            mixTcpUdpProbes: inputs.hostPlatform != HostPlatform.windows &&
                inputs.hostPlatform != HostPlatform.android &&
                identical(group, ordinaryCandidates),
            onProbeResult: (candidate, result) {
              if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
                  profileRevision != _managedProfileRevision) return;
              final exact = materialized[candidate.candidateRef];
              _recordCandidateProbe(candidate, result, candidateVariant:
                  exact?.materialCandidate?.candidateRef == candidate.candidateRef
                      ? _materialBridgeVariant(exact!) : '');
            },
            prepare: (candidate, stop) async {
              requireCurrent();
              var stopped = false;
              unawaited(stop.then((_) => stopped = true));
              final exact = materialized[candidate.candidateRef] ??
                  await resolve(candidateRef: candidate.candidateRef, select: false, cache: false, stop: stop,
                      rebootTarget: rebootSource == null ? null : candidate, preparationTimeout: _candidateWorkTimeout);
              requireCurrent();
              final actual = exact.materialCandidate;
              if (rebootSource != null && (actual == null || actual.candidateRef != candidate.candidateRef ||
                  actual.countryCode != candidate.countryCode || actual.nodeCode != candidate.nodeCode ||
                  !inputs.matchesRoute(actual, rebootSource, allowCountryChange: true))) {
                throw const BootstrapFailure('Настройки сервера изменились. Подключись ещё раз.',
                    code: 'candidate_selection_exhausted');
              }
              if (!stopped) materialized[candidate.candidateRef] = exact;
            },
            probe: (candidate, stop, timeout) async {
              requireCurrent();
              final exact = materialized[candidate.candidateRef]!;
              final probePayload = exact.copyWith(warpPolicy: candidate.warpMode == null
                  ? exact.warpPolicy.withUserConsent(false)
                  : candidate.warpMode == 'warp_direct'
                    ? exact.warpPolicy.withUserConsent(true)
                  : candidateWarpPolicy.copyWith(mode: candidate.warpMode,
                      userConsented: true));
              final checked = await _probeManagedCandidate(probing, probePayload, context: context, cancelled: stop,
                  timeout: timeout, generation: generation, requireCurrent: requireCurrent);
              return checked.success
                  ? SmartConnectCandidateProbeResult.success(exact, udpAvailable: checked.udpAvailable, duration: checked.duration,
                      probeStage: checked.probeStage)
                  : SmartConnectCandidateProbeResult.failure(checked.failureKind, duration: checked.duration,
                      probeStage: checked.probeStage, http64kFailure: checked.http64kFailure,
                      http64kObservation: checked.http64kObservation, probeError: checked.probeError);
            },
          );
          selectedCandidate = true;
          break;
        } on SmartConnectSelectionExhausted {
          // A failed WARP chain may use the ordinary candidate catalog.
        } on BootstrapFailure catch (error) {
          if (error.statusCode == 401 || error.statusCode == 403 ||
              error.code == 'managed_profile_superseded' ||
              (!error.isUnavailableManagedCandidate && (error.apiFailureKind == null ||
                  profileAssemblyFailures.contains(error.apiFailureKind)))) rethrow;
          requireCurrent();
          apiFailure ??= error;
        }
      }
      if (!selectedCandidate) {
        if (rebootSource != null && apiFailure == null) throw unavailableDuringReboot;
        if (retryCatalogConflict && apiFailure?.isUnavailableManagedCandidate == true &&
            (inputs.hostPlatform == HostPlatform.android || inputs.hostPlatform == HostPlatform.windows) &&
            inputs.preferredCandidateRef.isEmpty &&
            inputs.preferredNodeCode.isEmpty && invitation == null) {
          return _resolveManagedProfile(
              ownerGeneration: generation, deadline: deadline, coldConnect: coldConnect,
              cacheInputs: inputs,
              initialProfilePreparation: initialProfilePreparation, awaitActivation: awaitActivation, suppressWarpRuntime: suppressWarpRuntime,
              recoveryCandidateRef: recoveryCandidateRef, excludedCandidateRefs: excludedCandidateRefs,
              smartAccessVpnFallback: smartAccessVpnFallback, onMaterialOrigin: onMaterialOrigin,
              retryCatalogConflict: false);
        }
        if (apiFailure == null && manualRoute != null && inputs.preferredCandidateRef.isNotEmpty) {
          throw _ManualRouteExhausted(manualRoute, catalog);
        }
        throw apiFailure ?? const BootstrapFailure('Рабочее подключение не найдено. Проверь сеть и попробуй ещё раз.',
            code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');
      }
      requireCurrent();
      final currentNetwork = await Future.any<RuntimeCandidateNetwork>([
        probing.readCandidateNetwork(),
        cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
      ]);
      requireCurrent();
      if (currentNetwork.contextRef != context || currentNetwork.selectionKey != nativeKey) {
        throw const BootstrapFailure('Сеть изменилась. Подключись ещё раз.', code: 'candidate_network_changed');
      }
      if (rebootSource != null) {
        final target = payload.materialCandidate!;
        inputs = inputs.forReboot(target);
        _temporaryRoute = _RouteAlternative(target.countryCode, target.candidateRef,
            _throughCountry(target.countryCode, target.countryCode), '');
        _pendingRebootNotice = true;
        materialized.removeWhere((ref, _) => ref != target.candidateRef);
      }
      if (cache is CachedManagedProfileBootstrapper && invitation == null) {
        try {
          await (cache as CachedManagedProfileBootstrapper).cacheResolvedManagedProfile(inputs, payload, cancelled: cancelled);
          final selected = payload.materialCandidate!;
          final alternatives = inputs.reserves(selected,
              eligibleCandidates.where((candidate) => materialized.containsKey(candidate.candidateRef)), catalog);
          for (final candidate in alternatives) {
            final alternate = materialized[candidate.candidateRef]!;
            await (cache as CachedManagedProfileBootstrapper).cacheResolvedManagedProfile(
                inputs, alternate, cancelled: cancelled, candidateOnly: true);
          }
        } on BootstrapFailure {
          rethrow;
        } on Object {
          // Secure-storage failure does not invalidate the online server reply.
        }
        requireCurrent();
      }
      _candidatePhysicalNetwork = network;
      _candidateNetworkKey = key;
      _candidateOfflineNetworkKey = offlineKey;
      _candidateRef = payload.materialCandidate!.candidateRef;
      payload = payload.copyWith(candidateMaterials: materialized);
    } else if (discoverCandidates && catalog == null) {
      // Older servers still own the legacy Smart Connect path.
      payload = await resolve();
      requireCurrent();
      _candidateRef = null;
      _candidateNetworkKey = null;
      _candidateOfflineNetworkKey = null;
    }
    _transportCatalog = payload.transportCatalog;
    _offlineState = null;
    final prepared = await _prepareManagedProfile(payload, offline: invitation != null,
        smartAccessVpnFallback: smartAccessVpnFallback,
        suppressWarpRuntime: suppressWarpRuntime || invitation != null, ownerGeneration: generation);
    requireCurrent();
    if (invitation == null) onMaterialOrigin?.call('managed_get');
    return prepared;
  }

  void _recordCandidateProbe(
      domain.TransportCandidate candidate, SmartConnectCandidateProbeResult result,
      {String candidateVariant = ''}) {
    try {
      _observability?.recordCandidateProbe(
          failureKind: result.failureKind, duration: result.duration,
          probeStage: result.probeStage, http64kFailure: result.http64kFailure,
          http64kObservation: result.http64kObservation, probeError: result.probeError);
    } on Object {
      // Diagnostic validation must not turn a working candidate into a failed connect.
    }
    final transport = _candidateTransport(candidate);
    if (transport.isEmpty) return;
    if (_connectionCoordinator.actionInFlight) {
      _connectionDiagnostic?.recordCandidate(candidate.nodeCode, transport, result);
    }
    final bootstrapper = _bootstrapper;
    if (bootstrapper is AppFirstRuntimeBootstrapper && !bootstrapper.connectionDiagnostics.collecting) return;
    if (_candidateProbeReports.length >= 16) return;
    _candidateProbeReports.add({
      'candidate_ref': candidate.candidateRef,
      'candidate_transport': transport,
      if (candidateVariant.isNotEmpty) 'candidate_variant': candidateVariant,
      'stage': 'probe',
      if (RuntimeCandidateProbeResult.probeStages.contains(result.probeStage))
        'probe_stage': result.probeStage,
      'connected': result.profile != null,
      'failure_kind': result.failureKind,
      'duration_ms': result.duration.inMilliseconds,
      if (RuntimeCandidateProbeResult.probeErrorFromWire(result.probeError) case final detail?)
        'probe_error': detail,
      if (result.preparation case final preparation?)
        'preparation': preparation,
    });
  }

  Future<RuntimeCandidateProbeResult> _probeManagedCandidate(RuntimeCandidateProbing probing,
      ManagedProfilePayload payload, {required String context, required Future<void> cancelled,
      required Duration timeout, required int generation, required void Function() requireCurrent}) async {
    if (_usesOwnedWindowsDns) {
      try {
        payload = applyWindowsOwnedDns(payload,
            preset: _clientExperience.routingPreferences.dnsPreset);
      } on RoutingCatalogFailure {
        return RuntimeCandidateProbeResult.adapterFailed;
      }
    }
    final probeId = 'candidate_${generation}_${math.Random.secure().nextInt(1 << 32)}';
    final result = probing.probeCandidate(probeId: probeId, payload: payload,
        timeout: _withinConnectBudget(timeout), expectedNetworkContext: context);
    var settled = false;
    var stopped = false;
    Future<void>? cleanup;
    unawaited(cancelled.then((_) {
      stopped = true;
      if (!settled) {
        cleanup = probing.cancelCandidateProbe(probeId);
        unawaited(cleanup!.then<void>((_) {}, onError: (Object _) {}));
      }
    }));
    try {
      final receipt = await result;
      requireCurrent();
      return stopped && !RuntimeCandidateProbeResult.localFailureKinds.contains(receipt.failureKind)
          ? RuntimeCandidateProbeResult(success: false,
              failureKind: 'cancelled', duration: receipt.duration,
              probeStage: receipt.probeStage, probeError: receipt.probeError)
          : receipt;
    } finally {
      settled = true;
      if (cleanup != null) await cleanup;
    }
  }

  // A downloaded profile still needs candidate selection. Only a previous
  // protected connection with a current access window may start immediately.
  bool _canResumeProven(ManagedProfileCacheInputs inputs, ManagedProfilePayload profile,
      {bool activeSession = false}) {
    final candidate = profile.materialCandidate;
    final access = profile.freeProfileAccess;
    final service = _bootstrapper;
    if (!profile.resumeProven || profile.cacheEntryId.isEmpty || candidate == null ||
        access == null || !access.hasKnownAccessState || access.needsConservativePresentation ||
        access.accessState == 'expired_or_blocked' || access.isPending ||
        _cachedProfileFallbackGate.preferProvenProfile || _accessDenialPending ||
        _subscriptionInfo?.lane == 'expiredOrBlocked' ||
        _invitationAuthority != null || service is AppFirstRuntimeBootstrapper && service.invitationNetworkDeferred ||
        _runtimeEngine is! RuntimeCandidateProbing || _warpRuntimeRetryPending) return false;
    // A cold start must try the original preference again. A running service
    // can keep the verified replacement until the user disconnects.
    final manual = activeSession ? inputs.manualRoute(profile.transportCatalog!, proven: candidate) : null;
    return inputs.matchesRoute(candidate, manual) &&
        (candidate.nodeCode == inputs.preferredNodeCode || !_activeAutomaticNodeExclusions().contains(candidate.nodeCode)) &&
        (inputs.preferredCountryCode.isEmpty ||
            candidate.nodeCountryCode(profile.transportCatalog!.candidates) == inputs.preferredCountryCode) &&
        (candidate.warpMode == null || _explicitWarpRuntimeConsent == true &&
            (_clientExperience.routingPreferences.connectionHelper != WarpRuntimeTransport.psiphon ||
              candidate.warpMode == 'proxy_over_warp' && candidate.network == 'tcp'));
  }

  void _bindResumeNetwork(RuntimeCandidateNetwork network) {
    _candidatePhysicalNetwork = network;
    _candidateNetworkKey = network.selectionKey;
    _candidateOfflineNetworkKey = _offlineCandidateNetworkKey(
        network.selectionKey!, network.contextRef!, network.networkClass);
    _candidateNetworkClass = network.networkClass;
    _candidateCarrierMccMnc = network.mccMnc;
    _candidateCarrierName = network.carrierName;
    _candidateAccessNetworkAsn = null;
  }

  Future<ManagedProfilePayload?> _prepareProvenStart(ManagedProfilePayload profile, int generation) async {
    _setPhase(ConnectionPhase.preparing, generation);
    _observability?.enterProfilePhase();
    try {
      final revision = _managedProfileRevision;
      final prepared = await _prepareManagedProfile(profile, offline: true, ownerGeneration: generation);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation) || revision != _managedProfileRevision) {
        throw const ConnectionOperationSuperseded();
      }
      _transportCatalog = profile.transportCatalog;
      _candidateRef = profile.materialCandidate!.candidateRef;
      _offlineState = null;
      return prepared;
    } on BootstrapFailure catch (error) {
      // A required policy or lease can still be fetched before staging.
      if (error.operation != 'routing_catalog' && error.code != 'managed_profile_superseded') rethrow;
      return null;
    }
  }

  Future<ManagedProfilePayload> _resolveCachedCandidateProfile(ManagedProfileCacheInputs inputs,
      ManagedProfilePayload cached, {required int generation, String recoveryCandidateRef = '',
      Set<String> excludedCandidateRefs = const {}, bool coldConnect = false,
      Map<String, ManagedProfilePayload>? automaticWhitelistMaterials}) async {
    final engine = _runtimeEngine;
    final cache = _bootstrapper;
    final catalog = cached.transportCatalog;
    final automaticWhitelist = automaticWhitelistMaterials != null;
    final profileRevision = _managedProfileRevision;
    void requireCurrent() {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
          profileRevision != _managedProfileRevision) throw const ConnectionOperationSuperseded();
    }
    final cancelled = _connectionCoordinator.actionInFlight
        ? _connectionCoordinator.whenOperationEnds(generation)
        : _connectionCoordinator.whenOperationChanges(generation);
    if (cached.outageProbeOnly && (catalog == null || engine is! RuntimeCandidateProbing ||
        cache is! CachedManagedProfileBootstrapper || automaticWhitelist)) {
      throw const BootstrapFailure('Не удалось проверить доступ. Попробуй подключиться ещё раз.',
          code: 'candidate_network_unavailable');
    }
    var selected = cached;
    _candidateNetworkKey = null;
    _candidateOfflineNetworkKey = null;
    if (catalog != null && engine is RuntimeCandidateProbing && cache is CachedManagedProfileBootstrapper) {
      final probing = engine as RuntimeCandidateProbing;
      final service = cache as CachedManagedProfileBootstrapper;
      final cachedWarpAllowed = _explicitWarpRuntimeConsent == true;
      final manualWhitelistProfile = whitelistProfile(inputs.preferredCandidateRef);
      final manualRoute = inputs.manualRoute(catalog,
          proven: cached.resumeProven ? cached.materialCandidate : null);
      final helperTransport = _clientExperience.routingPreferences.connectionHelper;
      final features = _runtimeSnapshot?.availableTransportFeatures ?? const <RuntimeTransportFeature>{};
      final candidateRefs = catalog.candidates.where((candidate) =>
          inputs.matchesRoute(candidate, manualRoute) &&
          (candidate.warpMode == 'warp_direct' || inputs.preferredCountryCode.isEmpty ||
              candidate.nodeCountryCode(catalog.candidates) == inputs.preferredCountryCode) &&
          (candidate.warpMode == null || cachedWarpAllowed &&
            (helperTransport != WarpRuntimeTransport.psiphon ||
                candidate.warpMode == 'proxy_over_warp' && candidate.network == 'tcp')))
          .map((candidate) => candidate.candidateRef).toSet();
      final materialClock = Stopwatch()..start();
      final available = automaticWhitelistMaterials ?? await service.loadCachedManagedCandidateProfiles(inputs,
          candidateRefs: candidateRefs, runtimeFeatures: features,
          coreRelease: _runtimeSnapshot?.coreVersion);
      requireCurrent();
      _observability?._recordCachedCandidateMaterials(materialClock.elapsed);
      final network = await Future.any<RuntimeCandidateNetwork>([
        probing.readCandidateNetwork(),
        cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
      ]);
      requireCurrent();
      final key = network.selectionKey;
      final context = network.contextRef;
      if (automaticWhitelist && (network.networkAvailable == false || network.captivePortal == true)) {
        throw const BootstrapFailure('Рабочее подключение не найдено.', code: 'candidate_selection_exhausted');
      }
      if (key == null || key.isEmpty || context == null || context.isEmpty) {
        throw _missingCandidateNetwork(network);
      }
      _candidateNetworkClass = network.networkClass;
      _candidateCarrierMccMnc = network.mccMnc;
      _candidateCarrierName = network.carrierName;
      _candidateAccessNetworkAsn = null;
      if (recoveryCandidateRef.isEmpty && !automaticWhitelist) {
        final remembered = await service.successfulCandidateRef(
            inputs, _offlineCandidateNetworkKey(key, context, network.networkClass));
        requireCurrent();
        if (remembered != null) _candidateSelector.restoreSuccess(key, remembered);
      }
      try {
        final cachedCandidates = automaticWhitelist
            ? available.values.map((payload) => payload.materialCandidate!).where((candidate) =>
                inputs.preferredCountryCode.isEmpty || candidate.countryCode == inputs.preferredCountryCode).toList()
            : catalog.candidates.where((candidate) =>
                candidateRefs.contains(candidate.candidateRef) && available.containsKey(candidate.candidateRef)).toList();
        final warpCandidates = cachedCandidates.where((candidate) =>
            candidate.warpMode != null && candidate.warpMode != 'warp_direct').toList();
        final directWarpCandidates = cachedCandidates.where((candidate) =>
            candidate.warpMode == 'warp_direct').toList();
        final ordinaryCandidates = cachedCandidates.where((candidate) => candidate.warpMode == null).toList();
        // A probe that joins and then leaves Teams consumes the paired call.
        // Only consider a real start after the independently testable routes.
        final groups = automaticWhitelist
            ? [cachedCandidates.where((candidate) => candidate.transport != 'vk_teams').toList()]
            : manualWhitelistProfile.isNotEmpty
            ? [cachedCandidates]
            : [warpCandidates, ordinaryCandidates, directWarpCandidates];
        var found = false;
        for (final group in groups) {
          if (group.isEmpty) continue;
          final room = automaticWhitelist ? null :
              _pairedCallConnection(manualWhitelistProfile, group, available, excludedCandidateRefs);
          if (room != null) {
            selected = room;
            found = true;
            break;
          }
          final alternateHelper = identical(group, warpCandidates) &&
              helperTransport != WarpRuntimeTransport.wireguard;
          final helperTimeout = Duration(seconds: helperTransport == WarpRuntimeTransport.psiphon ? 60 : 30);
          final twoWaveWarp = coldConnect && inputs.hostPlatform == HostPlatform.android &&
              identical(group, warpCandidates) && group.length > 3;
          try {
            selected = await _candidateSelector.select(
              onSelected: (ref, udp) => _limitedCandidate = udp == false ? (generation, ref) : null,
              catalog: TransportCandidateCatalog(revision: catalog.revision,
                  selectedCandidateRef: catalog.selectedCandidateRef,
                  candidates: group),
              network: key, platform: inputs.hostPlatform,
              ipv6Available: network.ipv6Available,
              networkClass: network.networkClass,
              contextGeneration: context,
              cancelled: _connectionCoordinator.whenOperationEnds(generation),
              recoveryCandidateRef: recoveryCandidateRef, excludedCandidateRefs: excludedCandidateRefs,
              manualCandidateRef: manualRoute?.candidateRef ?? '',
              diversifyFailedHandoffs: _isWindowsAutoRoute(inputs) && identical(group, ordinaryCandidates),
              selectionTimeout: _withinConnectBudget(automaticWhitelist ? _dnsCandidateSelectionTimeout * 2
                  : alternateHelper ? helperTimeout : manualWhitelistProfile.isNotEmpty
                  ? _dnsCandidateTimeoutFor(inputs)
                  : identical(group, directWarpCandidates)
                  ? const Duration(seconds: 4)
                  : identical(group, warpCandidates)
                      ? Duration(seconds: twoWaveWarp ? 8 : 5)
                      : warpCandidates.isNotEmpty
                          ? const Duration(seconds: 7)
                          : const Duration(seconds: 12)),
              excludeProbeCleanupFromBudget: twoWaveWarp,
              serialProbes: alternateHelper || manualWhitelistProfile.isNotEmpty,
              spreadProfiles: automaticWhitelist,
              mixTcpUdpProbes: inputs.hostPlatform != HostPlatform.windows &&
                  inputs.hostPlatform != HostPlatform.android &&
                  identical(group, ordinaryCandidates),
              probeSettlementTimeout: _candidateWorkTimeout,
              probeTimeout: automaticWhitelist ? _dnsCandidateSelectionTimeout
                  : alternateHelper ? helperTimeout : manualWhitelistProfile.isNotEmpty
                  ? _dnsCandidateTimeoutFor(inputs)
                  : identical(group, ordinaryCandidates)
                  ? _ordinaryCandidateProbeTimeout(inputs, initialAndroidPreparation: coldConnect)
                  : const Duration(seconds: 4),
              onProbeResult: (candidate, result) {
                if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
                final exact = available[candidate.candidateRef];
                _recordCandidateProbe(candidate, result, candidateVariant:
                    exact?.materialCandidate?.candidateRef == candidate.candidateRef
                        ? _materialBridgeVariant(exact!) : '');
              },
              probe: (candidate, stop, timeout) async {
                final exact = available[candidate.candidateRef]!;
                final probePayload = exact.copyWith(warpPolicy: candidate.warpMode == null
                    ? exact.warpPolicy.withUserConsent(false)
                    : exact.warpPolicy.withClientLocalDefaults().withTransport(helperTransport).copyWith(
                        mode: candidate.warpMode, userConsented: true));
                final checked = await _probeManagedCandidate(probing, probePayload,
                    context: context, cancelled: stop, timeout: timeout,
                    generation: generation, requireCurrent: requireCurrent);
                return checked.success
                    ? SmartConnectCandidateProbeResult.success(exact, udpAvailable: checked.udpAvailable, duration: checked.duration,
                        probeStage: checked.probeStage)
                    : SmartConnectCandidateProbeResult.failure(checked.failureKind, duration: checked.duration,
                        probeStage: checked.probeStage, http64kFailure: checked.http64kFailure,
                        http64kObservation: checked.http64kObservation, probeError: checked.probeError);
              },
            );
            found = true;
            break;
          } on SmartConnectSelectionExhausted {
            // Try the next eligible group in the same order as an online connection.
          }
        }
        if (!found && automaticWhitelist) {
          final calls = cachedCandidates.where((candidate) => candidate.transport == 'vk_teams' &&
              (network.ipv6Available != false || candidate.family != 'ipv6')).toList();
          final room = _pairedCallConnection('vk_teams_hy2', calls, available, excludedCandidateRefs);
          if (room != null) {
            selected = room;
            found = true;
          }
        }
        if (!found && automaticWhitelist && inputs.preferredCountryCode.isNotEmpty && !inputs.temporary) {
          for (final profile in available.values) {
            final code = profile.materialCandidate!.countryCode;
            if (code != inputs.preferredCountryCode && code != 'ZZ' && RegExp(r'^[A-Z]{2}$').hasMatch(code)) {
              throw _CachedCountryUnavailable(code);
            }
          }
        }
        if (!found && manualRoute != null && inputs.preferredCandidateRef.isNotEmpty) {
          throw _ManualRouteExhausted(manualRoute, catalog);
        }
        if (!found) throw const SmartConnectSelectionExhausted();
      } on SmartConnectSelectionExhausted {
        throw const BootstrapFailure('Рабочее подключение не найдено. Проверь сеть и попробуй ещё раз.',
            code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');
      }
      requireCurrent();
      final currentNetwork = await Future.any<RuntimeCandidateNetwork>([
        probing.readCandidateNetwork(),
        cancelled.then<RuntimeCandidateNetwork>((_) => throw const ConnectionOperationSuperseded()),
      ]);
      final selectedInputs = automaticWhitelist
          ? inputs.forWhitelist(selected.materialCandidate!.profileRef) : inputs;
      final currentProfile = await service.loadCachedManagedProfile(selectedInputs,
          selectedCandidateRef: selected.materialCandidate!.candidateRef, runtimeFeatures: features,
          coreRelease: _runtimeSnapshot?.coreVersion);
      requireCurrent();
      if (currentProfile == null || currentProfile.cacheEntryId != selected.cacheEntryId ||
          currentProfile.outageProbeOnly != selected.outageProbeOnly) {
        throw const BootstrapFailure('Подготовка подключения отменена.', code: 'managed_profile_superseded', statusCode: 409);
      }
      if (currentNetwork.contextRef != context || currentNetwork.selectionKey != key) {
        throw const BootstrapFailure('Сеть изменилась. Подключись ещё раз.', code: 'candidate_network_changed');
      }
      _candidatePhysicalNetwork = network;
      _candidateNetworkKey = key;
      _candidateOfflineNetworkKey = _offlineCandidateNetworkKey(key, context, network.networkClass);
      if (!automaticWhitelist) selected = selected.copyWith(candidateMaterials: available);
    }
    if (!automaticWhitelist && selected.transportCatalog != null &&
        !usesSelectedWhitelistProfile(selected.materialCandidate ?? selected.transportCatalog!.selected,
            inputs.preferredCandidateRef)) {
      throw const BootstrapFailure('Рабочее подключение не найдено. Проверь сеть и попробуй ещё раз.',
          code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');
    }
    _transportCatalog = selected.transportCatalog;
    _candidateRef = selected.materialCandidate?.candidateRef;
    return selected;
  }

  bool _canUseAutomaticWhitelist(ManagedProfileCacheInputs inputs) {
    final service = _bootstrapper;
    return inputs.temporary == (_temporaryRoute != null) &&
        _clientExperience.autoWhitelistEnabled && inputs.preferredCandidateRef.isEmpty &&
        inputs.preferredNodeCode.isEmpty && const {HostPlatform.android, HostPlatform.windows}.contains(inputs.hostPlatform) &&
        service is AppFirstRuntimeBootstrapper && !service.transportManifestEnabled &&
        _runtimeEngine is RuntimeCandidateProbing &&
        _invitationAuthority == null && !service.invitationNetworkDeferred &&
        _pendingFirstProviderQaAdmissionId == null && !_localSmartAccessSelected &&
        _tcpFallbackFromRevision.isEmpty && !_accessDenialPending &&
        _subscriptionInfo?.lane != 'expiredOrBlocked' &&
        _cachedProfileFallbackGate.canFallback(cachedProfileAvailable: true, inputsVerified: true);
  }

  bool _shouldTryAutomaticWhitelist(Object error) => error is TimeoutException ||
      error is BootstrapFailure && !error.sessionRejected && error.operationalErrorCode != 'API-011' &&
          (error.code == 'candidate_selection_exhausted' || _isTransientProfileFailure(error));

  Future<Map<String, ManagedProfilePayload>> _readAutomaticWhitelistCache(ManagedProfileCacheInputs inputs) =>
      (_bootstrapper as AppFirstRuntimeBootstrapper).loadCachedWhitelistProfiles(inputs,
          runtimeFeatures: _runtimeSnapshot?.availableTransportFeatures ?? const {},
          coreRelease: _runtimeSnapshot?.coreVersion)
          .timeout(const Duration(seconds: 2), onTimeout: () => const {});

  Future<ManagedProfilePayload?> _prepareAutomaticWhitelist(ManagedProfileCacheInputs inputs, {
    required int generation,
    required int profileRevision,
    Set<String> excludedCandidateRefs = const {},
    Map<String, ManagedProfilePayload>? cachedMaterials,
    String failedRelay = '',
    TransportCandidateCatalog? freshCatalog,
  }) async {
    if (!_canUseAutomaticWhitelist(inputs)) return null;
    void requireCurrent() {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
          profileRevision != _managedProfileRevision) throw const ConnectionOperationSuperseded();
    }
    requireCurrent();
    var materials = cachedMaterials ?? await _readAutomaticWhitelistCache(inputs);
    requireCurrent();
    if (materials.isEmpty && freshCatalog != null) {
      final service = _bootstrapper as AppFirstRuntimeBootstrapper;
      final cancelled = _connectionCoordinator.whenOperationEnds(generation);
      await service.prefetchWhitelistProfiles(inputs, freshCatalog,
          runtimeFeatures: _runtimeSnapshot?.availableTransportFeatures ?? const {},
          coreRelease: _runtimeSnapshot?.coreVersion, cancelled: cancelled);
      requireCurrent();
      materials = await _readAutomaticWhitelistCache(inputs);
      requireCurrent();
    }
    if (excludedCandidateRefs.any(isAutomaticWhitelistPreference)) {
      materials = Map.of(materials)..removeWhere((ref, _) =>
          excludedCandidateRefs.contains(automaticWhitelistPreference(whitelistProfile(ref))));
    }
    if (materials.isEmpty || !_canUseAutomaticWhitelist(inputs)) return null;
    _update(() => _runtimeHeadline = 'Подбираем способ обхода…');
    final ManagedProfilePayload selected;
    try {
      selected = await _resolveCachedCandidateProfile(inputs, materials.values.first,
          generation: generation, excludedCandidateRefs: excludedCandidateRefs,
          automaticWhitelistMaterials: materials, recoveryCandidateRef: failedRelay);
    } on BootstrapFailure catch (error) {
      if (error.code == 'candidate_selection_exhausted') return null;
      rethrow;
    }
    requireCurrent();
    if (!_canUseAutomaticWhitelist(inputs)) return null;
    final prepared = await _prepareManagedProfile(selected, offline: true,
        suppressWarpRuntime: true, ownerGeneration: generation);
    requireCurrent();
    return _canUseAutomaticWhitelist(inputs) ? prepared : null;
  }

  String _offlineCandidateNetworkKey(String nativeKey, String contextRef, String? networkClass) {
    // Android Wi-Fi keys use a network handle, which can be reused after a reboot.
    // Bind its ASN preference to this network context; cellular has a stable MCC-MNC key.
    if (_appContext.hostPlatform == HostPlatform.android && networkClass != 'cellular') {
      return '$nativeKey:$contextRef';
    }
    return nativeKey;
  }

  ManagedProfileCacheInputs get _managedProfileCacheInputs =>
      _connectionCacheInputs();

  ManagedProfileCacheInputs _connectionCacheInputs({bool automaticCandidate = false}) =>
      ManagedProfileCacheInputs(
        hostPlatform: _appContext.hostPlatform,
        routeMode: _pendingFirstProviderQaAdmissionId == null ? _selectedRouteMode : RouteMode.selectiveServices,
        selectedApps: _selectedRouteMode == RouteMode.selectedApps ||
                _selectedRouteMode == RouteMode.excludedApps
            ? List<String>.of(_selectedAppIds)
            : const <String>[],
        temporary: _temporaryRoute != null,
        preferredNodeCode: _temporaryRoute == null && _clientExperience.interfaceMode == PokrovInterfaceMode.advanced
            ? _preferredNodeCode : '',
        preferredVariantId: _temporaryRoute == null && _clientExperience.interfaceMode == PokrovInterfaceMode.advanced
            ? _preferredVariantId : 'direct',
        preferredCountryCode: _temporaryRoute?.country ?? _clientExperience.preferredCountryCode,
        preferredCandidateRef: _temporaryRoute?.candidate ??
            (!automaticCandidate && _clientExperience.interfaceMode == PokrovInterfaceMode.advanced
                ? _clientExperience.preferredCandidateRef : ''),
      );

  static const _whitelistRollbackMessage =
      'Выбранный обход недоступен. Режим «Авто» восстановил подключение.';

  bool _hasRelayChoices(String ref) {
    final profile = whitelistProfile(ref);
    return relayHost(ref).isNotEmpty || relayProfiles.contains(profile) &&
        (_transportCatalog?.candidates.any((row) =>
            row.profileRef == profile && relayHost(row.candidateRef).isNotEmpty) ?? false);
  }

  String _androidWhitelistPin(ManagedProfileCacheInputs inputs) {
    final ref = inputs.preferredCandidateRef;
    if (_hasRelayChoices(ref)) return '';
    if (inputs.hostPlatform != HostPlatform.android || ref.isEmpty) return '';
    final candidate = _reportedCandidate(ref);
    if (candidate != null) return candidate.usesWhitelistTransport ? ref : '';
    return whitelistProfile(ref).isEmpty ? '' : ref;
  }

  bool _unavailablePinnedCandidate(BootstrapFailure error) =>
      error.code == 'candidate_selection_exhausted' || error.isUnavailableManagedCandidate;

  Future<ManagedProfilePayload> _prepareManagedProfile(
    ManagedProfilePayload payload, {
    bool suppressWarpRuntime = false,
    bool offline = false,
    bool recoveryOnly = false,
    Future<void> Function()? confirmReserve,
    ManagedProfileCacheInputs? rebootInputs,
    int? ownerGeneration,
    String? localSmartAccessState,
    bool? physicalIpv6Available,
    bool smartAccessVpnFallback = false,
  }) async {
    final generation =
        ownerGeneration ?? _connectionCoordinator.operationGeneration;
    if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
      throw const ConnectionOperationSuperseded();
    }
    final profileRevision = _managedProfileRevision;
    final preparationClock = Stopwatch()..start();
    final preparationBudget = _withinConnectBudget(_actionTimeout);
    final catalogAppScopeRequired = _routingCatalogEnabled &&
        _appContext.hostPlatform == HostPlatform.android &&
        _clientExperience.catalogVerifiedRuPreset &&
        (payload.routeMode == RouteMode.selectedApps ||
            payload.routeMode == RouteMode.excludedApps);
    final optionalCatalog = payload.routeMode != RouteMode.selectiveServices &&
        !catalogAppScopeRequired;
    final canUseBaseRuRules = const {HostPlatform.android, HostPlatform.windows}
            .contains(_appContext.hostPlatform) &&
        payload.routeMode == RouteMode.allExceptRu &&
        localSmartAccessState == null && _pendingFirstProviderQaAdmissionId == null;
    final cancelled = _connectionCoordinator.actionInFlight
        ? _connectionCoordinator.whenOperationEnds(generation)
        : _connectionCoordinator.whenOperationChanges(generation);
    final baseWarpPolicy = payload.warpPolicy.withClientLocalDefaults();
    final warpStatus = offline || localSmartAccessState != null || _pendingFirstProviderQaAdmissionId != null
        ? null
        : await _fetchWarpStatusOrNull(
            ownerGeneration: generation, cancelled: cancelled);
    if (_disposed ||
        !_connectionCoordinator.ownsOperation(generation) ||
        profileRevision != _managedProfileRevision) {
      throw const ConnectionOperationSuperseded();
    }
    final serverDisplayWarpPolicy =
        warpStatus?.applyTo(baseWarpPolicy) ?? baseWarpPolicy;
    final explicitRetryRequested =
        _warpRuntimeRetryPending && _explicitWarpRuntimeConsent == true;
    final displayWarpPolicy = explicitRetryRequested
        ? serverDisplayWarpPolicy.copyWith(
            state: 'consented',
            userConsented: true,
          )
        : serverDisplayWarpPolicy;
    final helperWarpPolicy = displayWarpPolicy.withTransport(
        _clientExperience.routingPreferences.connectionHelper);
    // Saved/server consent is retained, but Auto requires a current manual
    // WARP choice before admitting a chain or a direct WARP reserve.
    final warpConsentStillValid =
        _explicitWarpRuntimeConsent == true &&
            displayWarpPolicy.canOfferRuntime;
    final selectedWarpMode = payload.materialCandidate?.warpMode;
    final catalogHasWarpCandidates = payload.transportCatalog?.candidates.any(
        (candidate) => candidate.warpMode != null) ?? false;
    final warpRuntimeAttemptEnabled = !suppressWarpRuntime &&
        (!catalogHasWarpCandidates || selectedWarpMode != null) &&
        warpConsentStillValid &&
        (explicitRetryRequested ||
            _warpRuntimeAttemptAllowed(displayWarpPolicy));
    if (selectedWarpMode != null && !warpRuntimeAttemptEnabled) {
      throw const BootstrapFailure(
        'Настройки подключения изменились. Подключись ещё раз.',
        code: 'managed_profile_superseded',
        statusCode: 409,
        operation: 'managed_profile',
      );
    }
    final connectionPreference = rebootInputs ?? _managedProfileCacheInputs;
    final requestedPreferred = connectionPreference.preferredNodeCode.trim().toLowerCase();
    final requestedVariant = requestedPreferred.isEmpty
        ? 'direct'
        : normalizeClientLocationVariantId(connectionPreference.preferredVariantId) ?? 'direct';
    if (requestedPreferred.isNotEmpty &&
        requestedVariant != 'direct' &&
        warpRuntimeAttemptEnabled) {
      throw const BootstrapFailure(
        'WARP пока нельзя использовать с вариантом «Через мост». Выключи WARP или выбери «Обычный».',
      );
    }
    var runtimePayload = payload.copyWith(
      // A bundled Auto winner can differ from the original profile hint.
      // Stage and display the exact material's node, not the catalog choice.
      resolvedNodeCode: payload.materialCandidate?.nodeCode ?? payload.resolvedNodeCode,
      // A server-reported fallback/error is a circuit breaker, not a cosmetic
      // status. Keep the person's consent visible, but stage the ordinary VPN
      // until they explicitly toggle WARP off and on to retry it.
      warpPolicy: helperWarpPolicy.copyWith(
          mode: helperWarpPolicy.transport == WarpRuntimeTransport.psiphon
              ? 'proxy_over_warp' : selectedWarpMode ?? displayWarpPolicy.mode,
          userConsented: warpRuntimeAttemptEnabled),
      quickSettingsEligible: !payload.outageProbeOnly && !connectionPreference.temporary &&
          _appContext.hostPlatform == HostPlatform.android &&
           (payload.materialCandidate?.usesWhitelistTransport != true || connectionPreference.whitelist.isNotEmpty) &&
          localSmartAccessState == null &&
          _clientExperience.firstRouteScopeConfirmed &&
          _clientExperience.firstRouteScopeMode == _selectedRouteMode &&
          !catalogAppScopeRequired,
    );
    if (!recoveryOnly && !warpRuntimeAttemptEnabled && _pendingFirstProviderQaAdmissionId == null) {
      runtimePayload = connectionPreference.withAutoBridgeReserve(runtimePayload, _runtimeSnapshot?.coreVersion);
    }
    late final ManagedProfilePayload configuredPayload;
    var catalogUsingCache = false;
    try {
      CatalogDomainPolicy? catalogPolicy;
      var nativeCatalogWindowVersion = 0;
      var nativeCatalogControlVersion = 0;
      var nativeSmartAccessLeaseVersion = 0;
      final catalogService = _bootstrapper;
      if (_routingCatalogEnabled &&
          catalogService is AppFirstRoutingCatalogService) {
        RoutingCatalogFetchResult? result;
        try {
          result = await (catalogService as AppFirstRoutingCatalogService)
              .fetchRoutingCatalog(
                hostPlatform: _appContext.hostPlatform,
                cacheOnly: offline,
                cancelled: cancelled,
              )
              .timeout(_actionTimeout);
        } on BootstrapFailure catch (error) {
          final catalogDisabled = error.statusCode == HttpStatus.serviceUnavailable &&
              (error.code == 'routing_catalog_disabled' ||
                  error.code == 'routing_catalog_unavailable');
          final catalogUnavailable = !error.sessionRejected &&
              (const {
                HttpStatus.requestTimeout, HttpStatus.tooManyRequests,
                HttpStatus.internalServerError, HttpStatus.badGateway,
                HttpStatus.serviceUnavailable, HttpStatus.gatewayTimeout,
              }.contains(error.statusCode) ||
              (error.statusCode == null &&
                  const {'API-002', 'API-008'}.contains(error.operationalCode)));
          if (!(optionalCatalog && catalogDisabled) &&
              !(canUseBaseRuRules && catalogUnavailable)) rethrow;
        } on RoutingCatalogFailure catch (error) {
          final missingCache = offline && optionalCatalog &&
              error.code == 'catalog_cache_unavailable';
          final missingResponse = canUseBaseRuRules &&
              error.code == 'catalog_response_invalid';
          if (!missingCache && !missingResponse) rethrow;
        } on TimeoutException {
          if (!canUseBaseRuRules) rethrow;
        }
        if (_disposed ||
            !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) {
          throw const ConnectionOperationSuperseded();
        }
        if (catalogAppScopeRequired && result == null) {
          throw const RoutingCatalogFailure('catalog_discovery_unavailable');
        }
        if (result != null) {
          final native = await _withRuntimeActionTimeout(
              'snapshot', _runtimeEngine.snapshot,
              ownerGeneration: generation);
          nativeCatalogWindowVersion = native.routingCatalogWindowVersion;
          nativeCatalogControlVersion = native.routingCatalogControlVersion;
          nativeSmartAccessLeaseVersion = native.smartAccessLeaseVersion;
          final access = payload.freeProfileAccess;
          if (localSmartAccessState == null && (access == null ||
              !access.hasKnownAccessState || !access.isConsistent)) {
            throw const RoutingCatalogFailure('catalog_profile_access_invalid');
          }
          final accessState = localSmartAccessState ?? access!.accessState;
          final catalogProjection =
              RoutingCatalogPolicy.fromVerified(result.catalog);
          if (catalogAppScopeRequired) {
            final selected = _selectedAppIds.toSet();
            final binding = await const CatalogAndroidDiscovery()
                .inspectDirectCandidates(catalogProjection,
                    accessState: accessState, fresh: true);
            if (_disposed ||
                !_connectionCoordinator.ownsOperation(generation) ||
                profileRevision != _managedProfileRevision ||
                !_clientExperience.catalogVerifiedRuPreset ||
                !setEquals(_selectedAppIds.toSet(), selected) ||
                selected.isEmpty ||
                !selected.every((id) =>
                    binding.matchedSigners.containsKey(id) &&
                    binding.matchedLineages.containsKey(id))) {
              throw const RoutingCatalogFailure('catalog_app_scope_changed');
            }
            runtimePayload = runtimePayload.copyWith(
              catalogAppDigest: binding.catalogDigest,
              catalogAppExpiresAt: binding.expiresAt.toUtc().toIso8601String(),
              catalogAppSigners: {
                for (final id in selected) id: binding.matchedSigners[id]!,
              },
              catalogAppLineages: {
                for (final id in selected) id: binding.matchedLineages[id]!,
              },
            );
          }
          final catalogMode = switch (payload.routeMode) {
            RouteMode.selectiveServices => CatalogRoutingMode.selective,
            RouteMode.fullTunnel => CatalogRoutingMode.full,
            RouteMode.allExceptRu => CatalogRoutingMode.smartSafe,
            RouteMode.selectedApps => CatalogRoutingMode.includeApps,
            RouteMode.excludedApps => CatalogRoutingMode.excludeApps,
          };
          CatalogDomainPolicy compile(SmartAccessProfileLeases? leases) =>
              compileCatalogDomainPolicy(
                policy: catalogProjection,
                mode: catalogMode,
                platform: _appContext.hostPlatform.name,
                accessState: accessState,
                vpnAvailable: localSmartAccessState == null,
                now: DateTime.now(),
                selectedServiceIds:
                    payload.routeMode == RouteMode.selectiveServices
                        ? _clientExperience
                            .routingPreferences.selectedCatalogServiceIds
                        : const {},
                smartAccessProfile: leases,
              );
          final qaAdmissionId = _pendingFirstProviderQaAdmissionId;
          if (qaAdmissionId != null) {
            final qaService = _bootstrapper;
            final actualCandidate = payload.materialCandidate;
            final actualCore = native.coreModuleSha256;
            if (offline || result.usingCache || qaService is! AppFirstRuntimeBootstrapper ||
                actualCandidate == null || actualCandidate.warpMode != null ||
                native.coreVersion == null || actualCore == null || nativeSmartAccessLeaseVersion != 1 ||
                nativeCatalogControlVersion != 4 || payload.routeMode != RouteMode.selectiveServices) {
              throw const RoutingCatalogFailure('smart_access_qa_scope_unavailable');
            }
            bool qaCurrent() => !_disposed && _connectionCoordinator.ownsOperation(generation) &&
                profileRevision == _managedProfileRevision && _pendingFirstProviderQaAdmissionId == qaAdmissionId &&
                preparationClock.elapsed < preparationBudget;
            final permit = await qaService.claimFirstProviderQa(admissionId: qaAdmissionId,
              hostPlatform: _appContext.hostPlatform,
              baseProfile: runtimePayload.configPayload, catalog: result.catalog,
              coreVersion: native.coreVersion!, coreModuleSha256: actualCore, operationIsCurrent: qaCurrent,
              remainingBudget: preparationBudget - preparationClock.elapsed, cancelled: cancelled);
            if (!qaCurrent()) throw const ConnectionOperationSuperseded();
            final bound = await SmartAccessProfileLeases.bind(baseProfile: runtimePayload.configPayload, leases: [permit.grant]);
            if (!qaCurrent()) throw const ConnectionOperationSuperseded();
            catalogPolicy = compileFirstProviderQaDomainPolicy(policy: catalogProjection, permit: permit,
              profile: bound, accessState: accessState, now: DateTime.now().toUtc());
            _activeFirstProviderQa = (permit: permit, generation: generation, profileRevision: profileRevision,
              transportCandidateRef: actualCandidate.candidateRef, profileDigest: null, requestId: null);
          } else {
            catalogPolicy = compile(null);
          }
          if (qaAdmissionId == null && !offline && !smartAccessVpnFallback && _smartAccessEligible &&
              !result.usingCache &&
              const {CatalogRoutingMode.selective, CatalogRoutingMode.smartSafe}.contains(catalogMode) &&
              nativeSmartAccessLeaseVersion == 1 &&
              catalogService is AppFirstSmartAccessService &&
              (catalogService as AppFirstSmartAccessService)
                  .smartAccessEnabled) {
            final wanted = catalogProjection.services
                .where((service) =>
                    (catalogMode != CatalogRoutingMode.selective ||
                     catalogPolicy!.selectedServiceIds.contains(service.id)) &&
                    service.intents[catalogMode] ==
                        CatalogRouteAction.approvedGateway)
                .map((service) => service.id)
                .toSet();
            if (wanted.isNotEmpty) {
              bool current() =>
                  !_disposed &&
                  _connectionCoordinator.ownsOperation(generation) &&
                  profileRevision == _managedProfileRevision &&
                  preparationClock.elapsed < preparationBudget;
              Duration remaining() {
                if (preparationClock.elapsed >= preparationBudget) {
                  throw const RoutingCatalogFailure(
                      'smart_access_budget_exhausted');
                }
                if (!current()) throw const ConnectionOperationSuperseded();
                return preparationBudget - preparationClock.elapsed;
              }

              bool authorityUnavailable(BootstrapFailure error) =>
                  (error.statusCode == HttpStatus.internalServerError &&
                      localSmartAccessState == null) ||
                  error.code == 'smart_access_admission_paused' ||
                  error.code == 'smart_access_access_denied' ||
                  error.code == 'smart_access_policy_changed' ||
                  (error.statusCode == null &&
                      error.operationalCode == 'API-002') ||
                  const {
                    HttpStatus.requestTimeout,
                    HttpStatus.tooManyRequests,
                    HttpStatus.badGateway,
                    HttpStatus.serviceUnavailable,
                    HttpStatus.gatewayTimeout
                  }.contains(error.statusCode);
              VerifiedSmartAccessProviderPolicy? providers;
              try {
                providers = await (catalogService as AppFirstSmartAccessService)
                    .fetchSmartAccessProviders(
                        hostPlatform: _appContext.hostPlatform,
                        operationIsCurrent: current,
                        remainingBudget: remaining(),
                        cancelled: cancelled);
              } on BootstrapFailure catch (error) {
                if (!authorityUnavailable(error)) rethrow;
                remaining();
                // The catalog already declares a protected per-service fallback.
                // An unavailable authority does not prove that a provider failed.
              } on RoutingCatalogFailure catch (error) {
                if (error.code != 'smart_access_policy_not_current') rethrow;
                remaining();
              }
              final grants = <VerifiedSmartAccessLease>[];
              if (providers != null) {
                final candidates =
                    await _connectionCoordinator.selectSmartAccessCapabilities(
                        catalog: result.catalog,
                        providers: providers,
                        serviceIds: wanted,
                        platform: _appContext.hostPlatform.name,
                        now: DateTime.now(),
                        selectedProviderId: _clientExperience.routingPreferences.smartDnsProviderId,
                        isCurrent: current);
                remaining();
                final digest = await smartAccessProfileSha256(
                    runtimePayload.configPayload);
                for (final candidate in candidates) {
                  try {
                    grants.add(await (catalogService
                            as AppFirstSmartAccessService)
                        .requestSmartAccessLease(
                            hostPlatform: _appContext.hostPlatform,
                            catalog: result.catalog,
                            providerPolicy: providers,
                            capabilityId: candidate['capability_id']! as String,
                            profileSha256: digest,
                            origin: candidate['origin']! as String,
                            family: candidate['family']! as String,
                            feature: candidate['feature']! as String,
                            routeMode: catalogMode == CatalogRoutingMode.smartSafe ? 'smart_safe' : 'selective',
                            operationIsCurrent: current,
                            remainingBudget: remaining(),
                            cancelled: cancelled));
                  } on BootstrapFailure catch (error) {
                    if (!authorityUnavailable(error)) rethrow;
                    remaining();
                    if (error.code.startsWith('smart_access_')) grants.clear();
                    // No repeated requests to the same unavailable/rate-limited
                    // authority. Remaining services keep their declared fallback.
                    break;
                  }
                }
              }
              remaining();
              if (grants.isNotEmpty) {
                final bound = await SmartAccessProfileLeases.bind(
                    baseProfile: runtimePayload.configPayload, leases: grants,
                    routeMode: catalogMode == CatalogRoutingMode.smartSafe ? 'smart_safe' : 'selective');
                if (!current()) throw const ConnectionOperationSuperseded();
                catalogPolicy = compile(bound);
              }
            }
          }
          catalogUsingCache = result.usingCache;
        }
      }
      if (_disposed ||
          !_connectionCoordinator.ownsOperation(generation) ||
          profileRevision != _managedProfileRevision) {
        throw const ConnectionOperationSuperseded();
      }
      final routedPayload = applyPokrovRoutingPreferences(
        runtimePayload,
        _pendingFirstProviderQaAdmissionId == null ? _clientExperience.routingPreferences
            : _clientExperience.routingPreferences.copyWith(localDpiEnabled: false,
                selectedCatalogServiceIds: {_activeFirstProviderQa!.permit.serviceId}),
        hostPlatform: _appContext.hostPlatform,
        catalogPolicy: catalogPolicy,
        catalogAccessState: localSmartAccessState,
        physicalIpv6Available: physicalIpv6Available,
        nativeCatalogWindowVersion: nativeCatalogWindowVersion,
        nativeSmartAccessLeaseVersion: nativeSmartAccessLeaseVersion,
        defaultRuAppPackageIds: _appContext.hostPlatform == HostPlatform.android
            ? pokrovRuAppCatalog.map((entry) => entry.packageId).toList()
            : const <String>[],
      );
      // Explicit QA proves only the admitted service on the chosen candidate.
      configuredPayload = _pendingFirstProviderQaAdmissionId == null &&
              !warpRuntimeAttemptEnabled &&
              _runtimeSnapshot?.availableTransportFeatures.contains(RuntimeTransportFeature.youtubeFailover) == true
          ? applyPokrovYouTubeFailover(routedPayload,
              autoCountry: _clientExperience.preferredCountryCode.isEmpty &&
                  _preferredNodeCode.isEmpty && _clientExperience.preferredCandidateRef.isEmpty)
          : routedPayload;
      if (_pendingFirstProviderQaAdmissionId != null) {
        _validateFirstProviderQaRuleOrder(configuredPayload.configPayload,
          _activeFirstProviderQa!.permit);
      }
      final grants = catalogPolicy?.smartAccessProfile?.byService.values
          .expand((group) => group);
      if (localSmartAccessState != null && (grants == null || grants.isEmpty ||
          catalogPolicy!.rules.any((rule) => rule.fallbackReason == 'gateway_unavailable_blocked'))) {
        throw const RoutingCatalogFailure('catalog_gateway_lease_missing');
      }
      if (catalogPolicy != null &&
          catalogPolicy.rules
              .any((rule) => rule.action != CatalogRouteAction.block)) {
        if (catalogService is! AppFirstSmartAccessService ||
            !(catalogService as AppFirstSmartAccessService)
                .smartAccessControlAvailable) {
          throw const RoutingCatalogFailure(
              'catalog_control_trust_unconfigured');
        }
        if (nativeCatalogControlVersion != 4) {
          throw const RoutingCatalogFailure(
              'catalog_native_control_unsupported');
        }
        _preparedCatalogPolicies[configuredPayload] = catalogPolicy;
      }
      if (grants != null && grants.isNotEmpty) {
        _preparedSmartAccessGrants[configuredPayload] =
            List.unmodifiable(grants);
      }
    } on RoutingCatalogFailure catch (error) {
      throw BootstrapFailure(
          switch (error.code) {
            'catalog_native_window_unsupported' ||
            'catalog_native_control_unsupported' ||
            'smart_access_native_unsupported' =>
              'Для этих правил нужно обновить модуль подключения.',
            'smart_access_budget_exhausted' =>
              'Подготовка маршрута сервиса заняла слишком долго. Повтори подключение.',
            'catalog_clock_rollback' =>
              'Не удалось подтвердить время устройства. Проверь дату и время, затем повтори подключение.',
            'catalog_process_scope_invalid' =>
              'Не удалось применить правила для приложений. Выбери приложения ещё раз.',
            'catalog_process_dns_transport_unsupported' =>
              'Для выбора приложений в Windows включи DNS через VPN.',
            'catalog_dns_lane_invalid' =>
              'Не удалось применить настройки DNS. Проверь выбранный DNS и повтори подключение.',
            'catalog_gateway_lease_missing' =>
              'Для этого режима ещё не подготовлен маршрут сервиса.',
            _ =>
              'Правила подключения недоступны. Обнови их и повтори попытку.',
          },
          code: error.code,
          operation: 'routing_catalog');
    }
    if (recoveryOnly) return configuredPayload;
    if (confirmReserve != null) await confirmReserve();
    if (!_disposed) {
      final resolvedAutomatic = configuredPayload.resolvedNodeCode.trim().toLowerCase();
      // Server stickiness is an automatic routing hint, not proof of a manual
      // choice or of the profile actually staged on this device. Only the
      // authoritative resolved code may later identify a failed auto node.
      _update(() {
        _managedWarpPolicy = displayWarpPolicy;
        _warpRuntimeRetryPending = false;
        if (localSmartAccessState == null) _freeProfileAccess = payload.freeProfileAccess;
        _warpRuntimeConsent = warpConsentStillValid;
        _smartConnectProfile = payload.smartConnect;
        if (!connectionPreference.temporary) _preferredNodeCode = requestedPreferred;
        _resolvedProfileNodeCode = payload.transportCatalog != null ? resolvedAutomatic
            : requestedPreferred.isNotEmpty ? requestedPreferred : resolvedAutomatic;
        _resolvedProfileVariantId =
            requestedPreferred.isNotEmpty ? requestedVariant : 'direct';
        // Consumer copy: no infra hostnames on the first layer.
        _runtimeHeadline = catalogUsingCache
            ? 'Настройки готовы. Используем сохранённые правила сервисов.'
            : 'Настройки обновлены.';
      });
    }
    return configuredPayload;
  }

  bool _warpRuntimeAttemptAllowed(WarpRuntimePolicy policy) {
    final state = policy.state.trim().toLowerCase();
    return !const <String>{
      'fallback',
      'baseline_fallback',
      'degraded',
      'error',
      'failed',
      'runtime_error',
    }.contains(state);
  }

  Duration get _cachedProfileRefreshDeadline {
    return CachedProfileFallbackGate.refreshDeadline(
      _actionTimeout,
    );
  }

  bool _hasFreshCachedManagedProfile(String? path) {
    final normalizedPath = path?.trim() ?? '';
    if (normalizedPath.isEmpty) {
      return false;
    }
    try {
      final file = File(normalizedPath);
      if (!file.existsSync()) {
        return false;
      }
      if (!CachedProfileFallbackGate.isCacheTimestampFresh(
        modifiedAt: file.lastModifiedSync(),
        now: DateTime.now(),
      )) {
        return false;
      }
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) {
        return false;
      }
      return _runtimeConfigMap(decoded)['outbounds'] is List;
    } on Object {
      return false;
    }
  }

  Future<RuntimeSnapshot> _migrateCachedAndroidManagedProfile(
      RuntimeSnapshot snapshot,
      {required int ownerGeneration}) async {
    final profileRevision = _managedProfileRevision;
    final path = snapshot.stagedConfigPath?.trim() ?? '';
    if (path.isEmpty) {
      return snapshot;
    }
    try {
      final raw = await File(path).readAsString();
      if (_disposed ||
          !_connectionCoordinator.ownsOperation(ownerGeneration) ||
          profileRevision != _managedProfileRevision) {
        throw const ConnectionOperationSuperseded();
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return snapshot;
      }
      final config = _runtimeConfigMap(decoded);
      final dns = _runtimeConfigMap(config['dns']);
      final rawServers = dns['servers'];
      if (rawServers is! List) {
        return snapshot;
      }
      var changed = false;
      var localServerTag = '';
      final servers = rawServers.map((rawServer) {
        final server = _runtimeConfigMap(rawServer);
        final isLegacyLocal =
            (server['address'] ?? '').toString().trim().toLowerCase() ==
                'local';
        final isTypedLocal =
            (server['type'] ?? '').toString().trim().toLowerCase() == 'local';
        if (isLegacyLocal) {
          server['type'] = 'local';
          server.remove('address');
          server.remove('address_resolver');
          changed = true;
        }
        if (isLegacyLocal || isTypedLocal) {
          localServerTag = (server['tag'] ?? '').toString().trim();
        }
        return server;
      }).toList(growable: false);
      final rawOutbounds = config['outbounds'];
      if (localServerTag.isNotEmpty && rawOutbounds is List) {
        config['outbounds'] = rawOutbounds.map((rawOutbound) {
          final outbound = _runtimeConfigMap(rawOutbound);
          final server = (outbound['server'] ?? '').toString().trim();
          if (server.isNotEmpty &&
              InternetAddress.tryParse(server) == null &&
              outbound['domain_resolver'] != localServerTag) {
            outbound['domain_resolver'] = localServerTag;
            changed = true;
          }
          return outbound;
        }).toList(growable: false);
      }
      dns['servers'] = servers;
      config['dns'] = dns;
      final basePayload = ManagedProfilePayload(
        profileName: 'pokrov-cached-android',
        killSwitch: _clientExperience.routingPreferences.killSwitch,
        configPayload: jsonEncode(config),
        materializedForRuntime: true,
        routeMode: _selectedRouteMode,
      );
      if (!changed) {
        return snapshot;
      }
      return await _withRuntimeActionTimeout(
        'migrateCachedAndroidProfile',
        () => _stageManagedProfileWithLeaseBinding(
          basePayload,
        ),
        ownerGeneration: ownerGeneration,
      );
    } on ConnectionOperationSuperseded {
      rethrow;
    } on Object {
      return snapshot;
    }
  }

  bool _isTransientProfileFailure(BootstrapFailure error) {
    if (error.operation == 'routing_catalog' || error.operation == 'local_state' || error.code.startsWith('candidate_') ||
        error.code == 'managed_profile_superseded') return false;
    final statusCode = error.statusCode;
    return statusCode == null ||
        statusCode == HttpStatus.requestTimeout ||
        statusCode == HttpStatus.tooManyRequests ||
        statusCode == HttpStatus.internalServerError ||
        statusCode == HttpStatus.badGateway ||
        statusCode == HttpStatus.serviceUnavailable ||
        statusCode == HttpStatus.gatewayTimeout;
  }

  Future<String?> _classifyOfflineFailure(int generation) async {
    final service = _bootstrapper;
    if (service is! CachedManagedProfileBootstrapper) return null;
    final engine = _runtimeEngine;
    try {
      final network = engine is RuntimeNetworkAvailability
          ? await (engine as RuntimeNetworkAvailability).readNetworkAvailability()
              .timeout(const Duration(seconds: 2), onTimeout: () => const RuntimeNetworkStatusObservation())
          : const RuntimeNetworkStatusObservation();
      final state = await (service as CachedManagedProfileBootstrapper).classifyManagedProfileFailure(
        _managedProfileCacheInputs, networkAvailable: network.networkAvailable,
        captivePortal: network.captivePortal);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return null;
      _offlineState = state;
      return switch (state) {
        ManagedProfileOfflineState.noNetwork => 'Нет сети. Подключись к Wi-Fi или мобильному интернету.',
        ManagedProfileOfflineState.captivePortal => 'Войди в сеть Wi-Fi, затем повтори подключение.',
        ManagedProfileOfflineState.accessEnded => 'Срок доступа истёк. Подключись к сети и продли доступ.',
        ManagedProfileOfflineState.apiUnavailable => 'Сервис настроек временно недоступен. Попробуй ещё раз.',
      };
    } on Object { return null; }
  }

  Map<String, dynamic> _runtimeConfigMap(Object? value) {
    if (value is Map<String, dynamic>) {
      return Map<String, dynamic>.from(value);
    }
    if (value is Map) {
      return value.map(
        (key, item) => MapEntry(key.toString(), item),
      );
    }
    return <String, dynamic>{};
  }

  Future<WarpControlStatus?> _fetchWarpStatusOrNull({
    required int ownerGeneration,
    required Future<void> cancelled,
  }) async {
    final service = _warpActionService;
    if (service == null) {
      return null;
    }
    try {
      return await service.fetchWarpStatus(
        hostPlatform: _appContext.hostPlatform,
        cancelled: cancelled,
      );
    } on BootstrapFailure catch (error) {
      if (_disposed || !_connectionCoordinator.ownsOperation(ownerGeneration)) {
        throw const ConnectionOperationSuperseded();
      }
      if (!_disposed && error.statusCode != null) {
        _update(() {
          _runtimeHeadline = error.message;
        });
      }
      return null;
    }
  }

  Set<WarpRuntimeTransport> get availableConnectionHelpers {
    final features = _runtimeSnapshot?.availableTransportFeatures ?? const <RuntimeTransportFeature>{};
    return {WarpRuntimeTransport.wireguard,
      if (features.contains(RuntimeTransportFeature.warpMasqueH2)) WarpRuntimeTransport.masqueH2,
      if (features.contains(RuntimeTransportFeature.psiphonTcp)) WarpRuntimeTransport.psiphon};
  }

  String get _connectionHelperLabel =>
      _clientExperience.routingPreferences.connectionHelper == WarpRuntimeTransport.psiphon ? 'Psiphon' : 'WARP';

  Future<void> setConnectionHelper(WarpRuntimeTransport value) async {
    if (_warpPolicyBusy || !availableConnectionHelpers.contains(value)) return;
    setRoutingPreferences(_clientExperience.routingPreferences.copyWith(connectionHelper: value));
    _update(() => _managedWarpPolicy = _managedWarpPolicy.withTransport(value));
    if (_warpRuntimeConsent) await setWarpRuntimeConsent(true);
  }

  Future<void> setWarpRuntimeConsent(bool value, {bool reconnect = true, WarpRuntimeTransport? transport}) async {
    if (_warpPolicyBusy) {
      return;
    }
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    final owner = _settingsOwner;
    final localPolicy = _managedWarpPolicy.withClientLocalDefaults().withTransport(
        transport ?? _clientExperience.routingPreferences.connectionHelper);
    final helperLabel = localPolicy.transport == WarpRuntimeTransport.psiphon ? 'Psiphon' : 'WARP';
    if (value && !availableConnectionHelpers.contains(localPolicy.transport)) {
      _notify('Обнови POKROV, чтобы включить выбранный способ подключения.', tone: PokrovSnackTone.danger);
      return;
    }
    final requestedEnabled = value && localPolicy.canOfferRuntime;
    _update(() {
      _warpPolicyBusy = true;
      _managedWarpPolicy = localPolicy;
      // Apply the person's choice before awaiting the server. A stale status
      // or managed profile can arrive while that request is in flight.
      _explicitWarpRuntimeConsent = requestedEnabled;
    });
    try {
      final service = _warpActionService;
      var status = WarpControlStatus.fromPolicy(localPolicy).copyWith(
        consented: requestedEnabled,
        canEnable: !requestedEnabled,
        state: requestedEnabled ? 'consented' : 'revoked',
        source: localPolicy.source,
      );
      if (service != null) {
        try {
          status = await service.setWarpConsent(
            hostPlatform: _appContext.hostPlatform,
            enabled: requestedEnabled,
            reasonCode: requestedEnabled ? 'user_consented' : 'user_disabled',
          );
        } on BootstrapFailure {
          status = status.copyWith(
            state: requestedEnabled ? 'consented_local' : 'revoked',
            source: 'client_local',
          );
        } on Object {
          status = status.copyWith(
            state: requestedEnabled ? 'consented_local' : 'revoked',
            source: 'client_local',
          );
        }
      }
      final servicePolicy = status.applyTo(localPolicy);
      final nextPolicy = requestedEnabled
          ? servicePolicy.copyWith(
              userConsented: true,
              state: 'consented',
              source: servicePolicy.hasServerManagedMaterial
                  ? servicePolicy.source
                  : 'client_local',
            )
          : localPolicy.copyWith(
              state: 'revoked',
              userConsented: false,
              mode: servicePolicy.mode,
              source: 'client_local',
            );
      final enabled = requestedEnabled && nextPolicy.canOfferRuntime;
      if (_disposed || owner != _settingsOwner) {
        return;
      }
      _update(() {
        _managedWarpPolicy = nextPolicy;
        _warpRuntimeConsent = enabled;
        _warpRuntimeRetryPending = enabled;
        _managedProfileDirty = true;
        _cachedProfileFallbackGate.markUserChange();
        _runtimeHeadline = wasConnected
            ? enabled
                ? 'Включаем $helperLabel…'
                : 'Выключаем $helperLabel…'
            : enabled
                ? '$helperLabel включится при следующем подключении.'
                : '$helperLabel выключен для следующих подключений.';
      });
      _invalidateQuickSettingsProfile();
      if (wasConnected && reconnect) {
        await _reconnectAfterManagedProfileChange(
          progressMessage: enabled ? 'Включаем $helperLabel…' : 'Выключаем $helperLabel…',
          successMessage: enabled ? '$helperLabel включён.' : '$helperLabel выключен.',
        );
      }
    } on BootstrapFailure catch (error) {
      if (_disposed) {
        return;
      }
      _update(() {
        _runtimeHeadline = error.message;
      });
      _notify(error.message, tone: PokrovSnackTone.danger);
    } finally {
      if (!_disposed) {
        _update(() {
          _warpPolicyBusy = false;
        });
      }
    }
  }

  void _invalidateQuickSettingsProfile() {
    if (_connectionFailureDiagnostic?.source == PokrovConnectionFailureSource.runtimeRecovery) {
      _connectionFailureDiagnostic = null;
    }
    _connectionCoordinator.invalidateTransportRoutingIntent();
    _managedProfileLifecycle.invalidate();
  }

  Future<bool> _waitForQuickSettingsInvalidation(int revision) =>
      _managedProfileLifecycle.waitForInvalidation(revision);

  Future<void> _toggleRuntime({bool reconnectAfterDisconnect = false}) {
    final observability = _observability;
    if (observability == null || _runtimeBusy) {
      return _toggleRuntimeObserved(
        reconnectAfterDisconnect: reconnectAfterDisconnect,
      );
    }
    final beginsWithDisconnect =
        _runtimeSnapshot?.phase == RuntimePhase.running;
    return observability.runConnectionAction(
      () async {
        try {
          await _toggleRuntimeObserved(
            reconnectAfterDisconnect: reconnectAfterDisconnect,
          );
        } finally {
          observability.observeConnection(_connectionExperience);
        }
      },
      beginsWithDisconnect: beginsWithDisconnect,
    );
  }

  Future<void> _toggleRuntimeObserved({
    bool reconnectAfterDisconnect = false,
  }) async {
    final startingGeneration = _connectionCoordinator.operationGeneration;
    final command = _commandNumber;
    if (_runtimeBusy) {
      if (_connectionCoordinator.canCancelPrimaryConnect) {
        await _cancelPrimaryConnect();
        return;
      }
      _update(() {
        _runtimeHeadline = 'POKROV уже обновляется. Подожди немного.';
      });
      return;
    }
    if (_warpPolicyBusy && _runtimeSnapshot?.phase != RuntimePhase.running) {
      _update(() {
        _runtimeHeadline = 'POKROV уже обновляется. Подожди немного.';
      });
      return;
    }
    _cancelPostConnectHostHealthPolling();

    _stopTransportPolicyRefresh();
    if (_runtimeSnapshot?.phase != RuntimePhase.running &&
        !await _authorizeWindowsTunnelConnect()) {
      return;
    }

    // Permission/scope sheets yield to the event loop. Another action can
    // acquire the single runtime owner while they are open.
    if (_disposed ||
        _runtimeBusy ||
        command != _commandNumber ||
        !_connectionCoordinator.ownsOperation(startingGeneration)) return;

    final actionIntent = _runtimeSnapshot?.phase == RuntimePhase.running
        ? reconnectAfterDisconnect
            ? ConnectionTransitionIntent.reconnect
            : ConnectionTransitionIntent.disconnect
        : ConnectionTransitionIntent.connect;
    _update(() {
      _connectionFailureMessage = null;
      _routeOffer = null;
      _handoffIssue = null;
      _activePhase = actionIntent == ConnectionTransitionIntent.reconnect
          ? ConnectionPhase.recovering
          : actionIntent == ConnectionTransitionIntent.disconnect
              ? null
              : ConnectionPhase.preparing;
      if (actionIntent != ConnectionTransitionIntent.disconnect) {
        _connectionFailureDiagnostic = null;
      }
      _connectionCoordinator.beginAction(
        actionIntent,
        recordAttempt: actionIntent == ConnectionTransitionIntent.connect,
        allowConnectCancellation: const {
              HostPlatform.android,
              HostPlatform.windows,
              HostPlatform.linux
            }.contains(_appContext.hostPlatform) &&
            _runtimeEngine is RuntimeConnectCancellation,
        onSlowStage: _handleSlowConnectionStage,
      );
    });
    if (actionIntent != ConnectionTransitionIntent.disconnect) {
      _candidateRef = null;
      _candidateNetworkClass = null;
      _candidateCarrierMccMnc = null;
      _candidateCarrierName = null;
      _candidateAccessNetworkAsn = null;
    }
    if (actionIntent == ConnectionTransitionIntent.connect) {
      if (!_automaticFailoverInFlight) {
        unawaited(_connectionDiagnostic?.finish('unknown'));
        final bootstrapper = _bootstrapper;
        _connectionDiagnostic = bootstrapper is AppFirstRuntimeBootstrapper
            ? bootstrapper.connectionDiagnostics.beginAttempt(_appContext.hostPlatform, _connectionAttemptNumber)
            : null;
      }
      _candidateProbeReports.clear();
      _runtimeStatsDelivery = null;
      unawaited(_reportClientLifecycle('connect_requested'));
    }
    final generation = _connectionCoordinator.operationGeneration;
    final diagnostic = actionIntent == ConnectionTransitionIntent.connect ||
            actionIntent == ConnectionTransitionIntent.reconnect ? _connectionDiagnostic : null;
    diagnostic?.enter(ConnectionDiagnosticStage.profile);
    Future<T> runOwnedRuntimeAction<T>(
      String operation,
      Future<T> Function() action,
    ) =>
        _withRuntimeActionTimeout(operation, action,
            ownerGeneration: generation);
    final completion = Completer<void>();
    final profileAttempt = _observability?._attempt;
    var materialOrigin = 'unknown';
    var materialStageAcknowledged = false;
    if (actionIntent != ConnectionTransitionIntent.disconnect) {
      _primaryConnectCompletion = completion;
    }
    var failureOperation = 'snapshot';
    var failureStage = ConnectionStage.profile;
    var attemptedWhitelistPin = '';
    try {
      RuntimeSnapshot snapshot = _runtimeSnapshot ??
          await runOwnedRuntimeAction('snapshot', _runtimeEngine.snapshot);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }

      // Restored staged profiles skip initialize; selection still needs the
      // current host inventory rather than a missing pre-action snapshot.
      _runtimeSnapshot = snapshot;
      final smartAccessVpnFallback = _isCurrentSmartAccessVpnFallback(snapshot);
      if ((_protectedHandoffActive &&
              (actionIntent == ConnectionTransitionIntent.connect || reconnectAfterDisconnect)) ||
          (reconnectAfterDisconnect && snapshot.phase == RuntimePhase.running &&
              _runtimeEngine is RuntimeProtectedHandoff &&
              !(_bootstrapper is AppFirstTransportManifestService &&
                  (_bootstrapper as AppFirstTransportManifestService).transportManifestEnabled))) {
        await _recoverCandidateConnection(snapshot, _activeCandidateRef ?? _candidateRef ?? '',
            ownerGeneration: generation);
        return;
      }

      if (snapshot.phase == RuntimePhase.running) {
        if (!reconnectAfterDisconnect) _smartAccessRouteProfile = null;
        if (_runtimeIntent == ConnectionTransitionIntent.connect) {
          // The pre-busy guess was made without a snapshot; fix the copy
          // before the disconnect actually starts.
          _update(() {
            _runtimeIntent = reconnectAfterDisconnect
                ? ConnectionTransitionIntent.reconnect
                : ConnectionTransitionIntent.disconnect;
          });
        }
        if (reconnectAfterDisconnect) await _recordTrafficBeforeReplacement(generation);
        var current = await runOwnedRuntimeAction(
          'disconnect',
          _runtimeEngine.disconnect,
        );
        current = await _settleRuntimeDisconnectTransition(
          current,
          ownerGeneration: generation,
        );
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          return;
        }
        _update(() {
          _runtimeSnapshot = current;
          _runtimeHeadline = current.phase != RuntimePhase.running &&
                  current.lastFailureKind == null
              ? null
              : current.message;
        });
        if (!_runtimeStopConfirmed(current)) {
          throw const BootstrapFailure(
              'Остановка прежнего подключения не подтверждена. Проверь состояние POKROV.');
        }
        _protectedHandoffActive = false;
        _activeCandidateRef = null;
        if (!reconnectAfterDisconnect) {
          trafficSession.stop();
          _recordProtectionEvent(
            kind: 'disconnected',
            title: 'Защита выключена',
            detail: 'Ты отключил соединение.',
            tone: PokrovProtectionEventTone.neutral,
          );
          _activeHelperPath = null;
          return;
        }
        snapshot = current;
      }

      if (_subscriptionInfo?.lane == 'expiredOrBlocked') {
        final refreshedSubscription = await _refreshSubscriptionInfo();
        if (_disposed || !_connectionCoordinator.ownsOperation(generation))
          return;
        if (refreshedSubscription && _subscriptionInfo?.lane == 'expiredOrBlocked') {
          _update(() {
            _runtimeHeadline =
                'Доступ не активен. Продли доступ, чтобы подключиться.';
          });
          return;
        }
      }

      failureOperation = 'trusted_wifi';
      if (await _blockConnectOnTrustedWifi(ownerGeneration: generation)) {
        return;
      }

      if (!_canPrimaryConnect(snapshot)) {
        _update(() {
          _runtimeHeadline =
              'На этом устройстве еще нужно завершить подготовку.';
        });
        return;
      }

      // A user-owned route, location, app, or WARP change clears the host
      // reusable profile first. Do not let a fresh stage race that clear.
      failureOperation = 'profile_invalidation';
      final invalidated = await _waitForQuickSettingsInvalidation(
        _managedProfileRevision,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      if (!invalidated) {
        _update(() {
          _runtimeHeadline =
              'Не удалось обновить настройки для быстрого подключения. Попробуй ещё раз.';
        });
        return;
      }
      final profileRevision = _managedProfileRevision;

      RuntimeSnapshot current = snapshot;
      var usedCachedProfile = false;
      ManagedProfilePayload? resumed;
      ManagedProfilePayload? outageProbe;

      if (current.canInitialize &&
          current.phase == RuntimePhase.artifactReady) {
        failureOperation = 'core_initialize';
        failureStage = ConnectionStage.coreStart;
        diagnostic?.enter(ConnectionDiagnosticStage.core);
        current = await runOwnedRuntimeAction(
          'initialize',
          _runtimeEngine.initialize,
        );
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          return;
        }
        _update(() {
          _runtimeSnapshot = current;
          _runtimeHeadline = null;
        });
        if (!const {
          RuntimePhase.initialized,
          RuntimePhase.configStaged,
          RuntimePhase.running,
        }.contains(current.phase)) {
          throw const BootstrapFailure(
            'Запуск POKROV Core не подтверждён. Попробуй подключиться ещё раз.',
            operation: 'initialize',
            code: 'core_initialize_unconfirmed',
          );
        }
        diagnostic?.enter(ConnectionDiagnosticStage.profile);
      }

      final transportService = _bootstrapper;
      if (transportService is AppFirstTransportManifestService &&
          (transportService as AppFirstTransportManifestService)
              .transportManifestEnabled &&
          (_selectedRouteMode == RouteMode.fullTunnel ||
              (_selectedRouteMode == RouteMode.allExceptRu &&
                  const {HostPlatform.android, HostPlatform.windows}
                      .contains(_appContext.hostPlatform)) ||
              (_selectedRouteMode == RouteMode.selectiveServices &&
                  (!_localSmartAccessSelected || smartAccessVpnFallback) &&
                  const {HostPlatform.android, HostPlatform.windows}
                      .contains(_appContext.hostPlatform)) ||
              (const {RouteMode.selectedApps, RouteMode.excludedApps}
                      .contains(_selectedRouteMode) &&
                  _appContext.hostPlatform == HostPlatform.android &&
                  (!_routingCatalogEnabled ||
                      !_clientExperience.catalogVerifiedRuPreset)))) {
        failureOperation = 'transport_manifest_connect';
        failureStage = ConnectionStage.profile;
        if (_runtimeEngine is! RuntimeBoundConnectivityProbe) {
          _transportSelectionFail('transport_runtime_unavailable');
        }
        if (!_foregroundAutoConnect && _appContext.hostPlatform == HostPlatform.android) {
          diagnostic?.enter(ConnectionDiagnosticStage.permission);
          if (!await _authorizeAndroidVpnConnect()) {
            _finishConnectionDiagnostic('cancelled');
            return;
          }
          diagnostic?.complete('unknown');
          diagnostic?.enter(ConnectionDiagnosticStage.profile);
        } else if (!_foregroundAutoConnect && !await _authorizeAndroidVpnConnect()) {
          return;
        }
        if (_disposed || !_connectionCoordinator.ownsOperation(generation))
          return;
        final proven = await _connectWithTransportManifest(current, generation,
            smartAccessVpnFallback: smartAccessVpnFallback, diagnostic: diagnostic);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation))
          return;
        _runtimeStatsSnapshotAttempt = _connectionAttemptNumber;
        diagnostic?.recordRuntime(proven);
        if (proven.phase == RuntimePhase.running) diagnostic?.confirmPermission();
        _finishAndroidVpnPermission(proven);
        _update(() {
          _runtimeSnapshot = proven;
          _managedProfileDirty = false;
          _runtimeHeadline = proven.isCleanlyHealthy
              ? 'POKROV подключен.'
              : 'Соединение запущено. Проверка защиты не завершена.';
        });
        if (proven.isCleanlyHealthy) _finalizeProvenConnection(proven);
        _startTransportPolicyRefresh();
        return;
      }

      final cacheInputs = _managedProfileCacheInputs;
      attemptedWhitelistPin = _androidWhitelistPin(cacheInputs);
      final cacheService = _bootstrapper is CachedManagedProfileBootstrapper
          ? _bootstrapper as CachedManagedProfileBootstrapper
          : null;
      final repeatConnect = actionIntent == ConnectionTransitionIntent.connect &&
          const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform);
      Future<ManagedProfilePayload?> readCache() async {
        final migration = _connectionPreferenceMigration;
        if (migration != null) await migration;
        if (_localSmartAccessSelected) return null;
        if (_disposed ||
            !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) {
          throw const ConnectionOperationSuperseded();
        }
        final cached = cacheService != null &&
                !_automaticFailoverInFlight &&
                _tcpFallbackFromRevision.isEmpty
            ? await cacheService
                .loadCachedManagedProfile(
                  cacheInputs,
                  preferProven: repeatConnect || _cachedProfileFallbackGate.preferProvenProfile,
                  runtimeFeatures: current.availableTransportFeatures,
                  coreRelease: current.coreVersion,
                )
                .timeout(const Duration(seconds: 2), onTimeout: () => null)
            : null;
        if (_disposed ||
            !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) {
          throw const ConnectionOperationSuperseded();
        }
        return cached;
      }

      var cachedPayload = await readCache();
      final cachedProfileAvailable = cacheService == null
          ? _hasFreshCachedManagedProfile(current.stagedConfigPath)
          : cachedPayload != null;
      final mayReuseCachedProfile = _pendingFirstProviderQaAdmissionId == null &&
          !_localSmartAccessSelected && !_automaticFailoverInFlight && _tcpFallbackFromRevision.isEmpty;
      final cachedProfileFallbackAllowed = mayReuseCachedProfile &&
          _cachedProfileFallbackGate.canFallback(
            cachedProfileAvailable: cachedProfileAvailable, inputsVerified: cachedPayload != null);
      final firstActivation = !cachedProfileAvailable &&
          (current.stagedConfigPath?.trim().isEmpty ?? true) &&
          actionIntent == ConnectionTransitionIntent.connect &&
          !_automaticFailoverInFlight && _tcpFallbackFromRevision.isEmpty &&
          const {HostPlatform.android, HostPlatform.windows}
              .contains(_appContext.hostPlatform);
      final initialProfilePreparation = firstActivation &&
          cacheInputs.preferredNodeCode.trim().isEmpty &&
          cacheInputs.preferredCandidateRef.trim().isEmpty &&
          cacheInputs.preferredVariantId == 'direct';
      if (cacheService == null &&
          cachedProfileAvailable &&
          _appContext.hostPlatform == HostPlatform.android) {
        failureOperation = 'cached_profile_migration';
        failureStage = ConnectionStage.profile;
        current = await _migrateCachedAndroidManagedProfile(current,
            ownerGeneration: generation);
        if (_disposed ||
            !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) {
          throw const ConnectionOperationSuperseded();
        }
      }

      final shouldRefreshManagedProfile = _managedProfileDirty ||
          (current.stagedConfigPath ?? '').isEmpty ||
          ((_appContext.hostPlatform == HostPlatform.android ||
                  _appContext.hostPlatform == HostPlatform.windows) &&
              (actionIntent == ConnectionTransitionIntent.connect ||
                  actionIntent == ConnectionTransitionIntent.reconnect));
      if (shouldRefreshManagedProfile) {
        ManagedProfilePayload? managedProfile;
        var selectedCacheInputs = cacheInputs;
        final savedBypass = !cachedProfileAvailable && _canUseAutomaticWhitelist(cacheInputs)
            ? await _readAutomaticWhitelistCache(cacheInputs) : null;
        final refreshClock = Stopwatch()..start();
        try {
          try {
            failureOperation = 'managed_profile_refresh';
            failureStage = ConnectionStage.profile;
            if (repeatConnect && cachedProfileFallbackAllowed && cachedPayload != null &&
                _canResumeProven(cacheInputs, cachedPayload)) {
              resumed = await _prepareProvenStart(cachedPayload, generation);
              if (resumed != null) materialOrigin = 'cached_fallback';
            }
            managedProfile = resumed ?? await _resolveManagedProfile(
              ownerGeneration: generation, previousProfile: cachedPayload,
              onMaterialOrigin: (origin) => materialOrigin = origin,
              initialProfilePreparation: initialProfilePreparation,
              awaitActivation: firstActivation && savedBypass?.isNotEmpty != true,
              coldConnect: actionIntent == ConnectionTransitionIntent.connect,
              smartAccessVpnFallback: smartAccessVpnFallback,
              deadline: cachedProfileFallbackAllowed || savedBypass?.isNotEmpty == true
                  ? _cachedProfileRefreshDeadline
                  : initialProfilePreparation ? _initialProfilePreparationTimeout : _actionTimeout,
            );
            if (_temporaryRoute != null) selectedCacheInputs = _managedProfileCacheInputs;
          } on Object catch (error) {
            refreshClock.stop();
            if (error is BootstrapFailure && !error.sessionRejected &&
                (error.statusCode == 401 || error.statusCode == 403)) {
              _cachedProfileFallbackGate.markAuthorizationDenied();
            }
            if (cacheInputs.temporary != (_temporaryRoute != null) ||
                !(error is TimeoutException || error is BootstrapFailure && _isTransientProfileFailure(error)) ||
                !mayReuseCachedProfile || _cachedProfileFallbackGate.authorizationDenied) rethrow;
            // Startup may still be restoring the protected state when the
            // first lookup completes. Check the current authorization on reuse.
            cachedPayload = await readCache();
            if (!_cachedProfileFallbackGate.canFallback(
                cachedProfileAvailable: cacheService == null ? cachedProfileAvailable : cachedPayload != null,
                inputsVerified: cachedPayload != null)) rethrow;
            usedCachedProfile = true;
            final classificationClock = Stopwatch()..start();
            await _classifyOfflineFailure(generation);
            if (!_disposed &&
                _connectionCoordinator.ownsOperation(generation) &&
                profileRevision == _managedProfileRevision) {
              _observability?._recordManagedProfileFallback(
                failure: error,
                refreshElapsed: refreshClock.elapsed,
                offlineClassificationElapsed: classificationClock.elapsed,
              );
            }
            if (cachedPayload != null) {
              // Restaging an authorized entry must not renew its cache timestamp.
              final selected = await _resolveCachedCandidateProfile(cacheInputs, cachedPayload,
                  generation: generation, coldConnect: actionIntent == ConnectionTransitionIntent.connect);
              managedProfile = await _prepareManagedProfile(selected,
                  offline: true, ownerGeneration: generation,
                  smartAccessVpnFallback: smartAccessVpnFallback);
              materialOrigin = 'cached_fallback';
            }
          }
        } on Object catch (error) {
          if (!_shouldTryAutomaticWhitelist(error)) rethrow;
          final bypass = await _prepareAutomaticWhitelist(cacheInputs, generation: generation,
              profileRevision: profileRevision, cachedMaterials: savedBypass,
              freshCatalog: !usedCachedProfile && error is BootstrapFailure &&
                  error.code == 'candidate_selection_exhausted' ? _transportCatalog : null);
          if (bypass == null) rethrow;
          managedProfile = bypass;
          selectedCacheInputs = cacheInputs.forWhitelist(bypass.materialCandidate!.profileRef);
          usedCachedProfile = true;
          materialOrigin = 'cached_fallback';
        }
        final resolvedProfile = managedProfile;
        if (resolvedProfile != null) {
          if (resolvedProfile.outageProbeOnly) outageProbe = resolvedProfile;
          // A stage timeout has an unknown mutation outcome and cannot fall
          // through to connect using the previous snapshot.
          failureOperation = 'managed_profile_stage';
          current = await runOwnedRuntimeAction(
            'stageManagedProfile',
            () => _stageManagedProfileWithLeaseBinding(resolvedProfile),
          );
          if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
            return;
          }
          if (profileRevision != _managedProfileRevision) {
            _update(() {
              _runtimeSnapshot = current;
              _managedProfileDirty = true;
              _runtimeHeadline =
                  'Настройки изменились. Подключись еще раз, чтобы обновить профиль.';
            });
            return;
          }
          final stagedPolicy = _preparedCatalogPolicies[resolvedProfile];
          final stagedBinding = _connectionCoordinator.stagedSmartAccessLeases;
          materialStageAcknowledged = current.phase == RuntimePhase.configStaged &&
              current.canConnect && (current.lastFailureKind == null || current.isGuardedWindowsStage) &&
              current.stagedProfileDigest != null &&
              stagedBinding?.profileDigest == current.stagedProfileDigest;
          _smartAccessRouteProfile = stagedPolicy != null && stagedBinding != null &&
              (!stagedPolicy.vpnAvailable || smartAccessVpnFallback ||
                  (_localSmartAccessSelected && stagedPolicy.smartAccessProfile == null))
              ? (policy: stagedPolicy, digest: stagedBinding.profileDigest) : null;
          _update(() {
            _runtimeSnapshot = current;
            _runtimeHeadline = null;
            _managedProfileDirty = false;
            _rememberStagedHelper(resolvedProfile.warpPolicy);
            _stagedTcpFallbackFromRevision =
                resolvedProfile.tcpFallbackFromRevision;
            _stagedNodeCode = _resolvedProfileNodeCode;
            _stagedVariantId = _resolvedProfileVariantId;
            _rememberStagedCandidateVariant(resolvedProfile, generation);
            _stagedCacheInputs = selectedCacheInputs;
            _stagedProfileCacheEntryId = resolvedProfile.cacheEntryId;
            if (!usedCachedProfile && resumed == null) {
              _cachedProfileFallbackGate.markFreshProfileStaged();
            }
          });
        }
      }

      if ((current.stagedConfigPath ?? '').isNotEmpty || current.canConnect) {
        failureOperation = 'vpn_permission';
        failureStage = ConnectionStage.permission;
        if (!_foregroundAutoConnect && _appContext.hostPlatform == HostPlatform.android) {
          diagnostic?.enter(ConnectionDiagnosticStage.permission);
        }
        if (!_foregroundAutoConnect && !await _authorizeAndroidVpnConnect()) {
          _finishConnectionDiagnostic('cancelled');
          return;
        }
        if (diagnostic?.stage == ConnectionDiagnosticStage.permission) {
          diagnostic?.complete('unknown');
        }
        if (outageProbe != null) {
          final network = await runOwnedRuntimeAction('candidateNetwork',
              (_runtimeEngine as RuntimeCandidateProbing).readCandidateNetwork);
          final authorized = await cacheService!.loadCachedManagedProfile(cacheInputs,
              selectedCandidateRef: outageProbe.materialCandidate!.candidateRef,
              runtimeFeatures: current.availableTransportFeatures, coreRelease: current.coreVersion);
          if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
          if (_accessDenialPending || _cachedProfileFallbackGate.authorizationDenied ||
              profileRevision != _managedProfileRevision || authorized == null ||
              authorized.cacheEntryId != outageProbe.cacheEntryId || !authorized.outageProbeOnly ||
              network.contextRef != _candidatePhysicalNetwork?.contextRef || network.selectionKey != _candidateNetworkKey) {
            throw const BootstrapFailure('Условия подключения изменились. Подключись ещё раз.',
                code: 'managed_profile_superseded', statusCode: 409);
          }
        }
        if (resumed != null) {
          // Permission dialogs can outlive a network change or a withdrawal.
          final network = await runOwnedRuntimeAction('candidateNetwork',
              (_runtimeEngine as RuntimeCandidateProbing).readCandidateNetwork);
          final authorized = await readCache();
          if (_accessDenialPending || _cachedProfileFallbackGate.authorizationDenied ||
              authorized == null || authorized.cacheEntryId != resumed.cacheEntryId ||
              !_canResumeProven(cacheInputs, authorized)) {
            throw const BootstrapFailure('Права доступа изменились. Подключись ещё раз.',
                code: 'managed_profile_superseded', statusCode: 409);
          }
          final key = network.selectionKey;
          final context = network.contextRef;
          if (key == null || key.isEmpty || context == null || context.isEmpty) {
            throw const BootstrapFailure('Не удалось проверить сеть. Попробуй подключиться ещё раз.',
                code: 'candidate_network_unavailable');
          }
          _bindResumeNetwork(network);
        }
        if (actionIntent == ConnectionTransitionIntent.connect) {
          unawaited(
            _reportFirstSessionEvent(
              'connect_requested',
              stage: 'connect',
              result: 'started',
            ),
          );
        }
        final warpRuntimeAttempted =
            _warpRuntimeConsent && _stagedProfileUsesWarp;
        _activeHelperPath = warpRuntimeAttempted ? _stagedHelperPath : null;
        failureOperation = 'core_connect';
        failureStage = ConnectionStage.coreStart;
        diagnostic?.enter(ConnectionDiagnosticStage.core);
        if (materialStageAcknowledged && !_disposed && _connectionCoordinator.ownsOperation(generation) &&
            profileRevision == _managedProfileRevision) {
          _observability?._completeProfileMaterialStage(profileAttempt, materialOrigin: materialOrigin);
        }
        _setPhase(ConnectionPhase.activating, generation);
        Future<RuntimeSnapshot> Function() connectAction = _runtimeEngine.connect;
        final qa = _activeFirstProviderQa;
        if (qa != null) {
          final engine = _runtimeEngine;
          if (engine is! RuntimeCoreIdentityConnect || engine is! RuntimeBootClock ||
              engine is! RuntimeTransportNetworkContext ||
              (_appContext.hostPlatform == HostPlatform.android && engine is! RuntimeConnectProgress)) {
            throw const RoutingCatalogFailure('smart_access_qa_connect_unsupported');
          }
          final startedAt = await (engine as RuntimeBootClock).readBootClock();
          final networkRef = await (engine as RuntimeTransportNetworkContext).readTransportNetworkContext();
          final permitRemaining = qa.permit.expiresAt.difference(DateTime.now().toUtc());
          bool qaCurrent() => !_disposed && _connectionCoordinator.ownsOperation(generation) &&
              identical(_activeFirstProviderQa?.permit, qa.permit) && qa.generation == generation &&
              qa.profileRevision == _managedProfileRevision && profileRevision == _managedProfileRevision &&
              qa.profileDigest != null && current.stagedProfileDigest == qa.profileDigest &&
              current.coreModuleSha256 == qa.permit.payload['core_module_sha256'] &&
              DateTime.now().toUtc().isBefore(qa.permit.expiresAt);
          if (!qaCurrent()) throw const ConnectionOperationSuperseded();
          connectAction = () => (engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
            expectedCoreModuleSha256: current.coreModuleSha256!, expectedProfileDigest: qa.profileDigest!,
            expectedNetworkContextRef: networkRef, budgetStartedAt: startedAt,
            budget: _withinConnectBudget(permitRemaining < _actionTimeout ? permitRemaining : _actionTimeout),
            onRequestCreated: (requestId) {
              if (!qaCurrent()) throw const ConnectionOperationSuperseded();
              _activeFirstProviderQa = (permit: qa.permit, generation: qa.generation,
                profileRevision: qa.profileRevision, transportCandidateRef: qa.transportCandidateRef,
                profileDigest: qa.profileDigest, requestId: requestId);
              _connectionCoordinator.bindCancellableConnect(requestId, generation: generation);
            });
        }
        Future<RuntimeSnapshot?> activate() async {
          failureOperation = 'core_connect';
          failureStage = ConnectionStage.coreStart;
          final launch = Stopwatch()..start();
          _ResumeReserve? reserve;
          try {
            final launching = runOwnedRuntimeAction('connect', () {
              final pending = connectAction();
              final primary = resumed;
              if (primary != null && _resumeRefreshGeneration != generation) {
                _resumeRefreshGeneration = generation;
                final refresh = _refreshManagedProfileCache(alternativesOnly: true, startingRef: _candidateRef);
                reserve = _ResumeReserve(this, cacheInputs, primary, generation, profileRevision,
                    _candidatePhysicalNetwork!, refresh);
              }
              return pending;
            });
            final race = reserve;
            var started = await (race?.awaitStart(launching) ?? launching);
            diagnostic?.recordTunnelStart(launch.elapsedMilliseconds);
            failureOperation = 'tunnel_settle';
            failureStage = ConnectionStage.tunnel;
            while (true) {
              if (race?.stoppedForSwitch != true) {
                started = await _settleRuntimeTransition(started,
                  ownerGeneration: generation,
                  waitForEgressProof: qa != null || race != null,
                  resumeReserve: race,
                  boundAndroidQa: qa != null && _appContext.hostPlatform == HostPlatform.android,
                );
              }
              if (race == null) return started;
              if (await race.switchIfNeeded(started)) return null;
              if (race.stoppedForSwitch || _isTerminalConnectSnapshot(started) ||
                  !started.supportsLiveConnect || !(started.connectionPending ||
                  started.phase == RuntimePhase.running && started.isCoreEgressValidationPending)) return started;
              if (!race.current || race.due) {
                return _settleRuntimeTransition(started, ownerGeneration: generation, waitForEgressProof: true);
              }
            }
          } finally {
            reserve?.close();
          }
        }

        final stagedDigest = current.stagedProfileDigest;
        final first = await activate();
        if (first == null) return;
        current = first;
        if (_appContext.hostPlatform == HostPlatform.windows &&
            actionIntent == ConnectionTransitionIntent.connect && qa == null &&
            !_disposed && _connectionCoordinator.ownsOperation(generation) &&
            profileRevision == _managedProfileRevision && !_accessDenialPending &&
            !_cachedProfileFallbackGate.authorizationDenied &&
            current.supportsLiveConnect && !current.connectionPending &&
            current.phase == RuntimePhase.configStaged &&
            stagedDigest != null && current.stagedProfileDigest == stagedDigest &&
            ((current.lastFailureKind == 'transition_guard_failed' && current.protectionRetained) ||
                (cacheInputs.routeMode == RouteMode.allExceptRu &&
                    const {'core_start_failed', 'network_context_unavailable'}.contains(current.lastFailureKind)))) {
          // Windows confirmed rollback and retained this profile. Retry once
          // under the same deadline and keep any native transition guard.
          diagnostic?.recordRuntime(current);
          final retry = await activate();
          if (retry == null) return;
          current = retry;
        }
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          return;
        }
        _finishAndroidVpnPermission(current);
        diagnostic?.recordRuntime(current);
        if (_appContext.hostPlatform == HostPlatform.windows && current.lastFailureKind == 'transition_guard_failed') {
          // A local guard refusal says nothing about reachability of the chosen exit.
          // Replacing its profile here would hide the failure behind a digest mismatch.
          final code = OperationalFailureMapper.connection(current.lastFailureKind);
          _finishConnectionDiagnostic('failed', errorCode: code);
          _update(() {
            _runtimeSnapshot = current;
            _activePhase = ConnectionPhase.actionRequired;
            _runtimeHeadline = _connectionFailureMessage = current.message;
          });
          unawaited(_reportClientRuntimeError(code, failureKind: 'transition_guard_failed',
              failureOperation: 'core_connect'));
          return;
        }
        if (current.lastFailureKind == 'vpn_permission_denied') {
          diagnostic?.complete('unknown');
          diagnostic?.enter(ConnectionDiagnosticStage.permission);
          _finishConnectionDiagnostic('failed',
              errorCode: OperationalFailureMapper.connection(current.lastFailureKind));
          // A refusal is the user's decision, not a failed server. Retrying
          // another candidate or the helper would open the system dialog again.
          _update(() {
            _runtimeSnapshot = current;
            _activePhase = ConnectionPhase.actionRequired;
            _runtimeHeadline = _connectionFailureMessage = current.message;
          });
          unawaited(_reportClientRuntimeError('vpn_permission_denied'));
          return;
        } else if (current.phase == RuntimePhase.running || current.hasCoreEgressProbeFailure) {
          diagnostic?.confirmPermission();
          diagnostic?.enter(ConnectionDiagnosticStage.egress);
        }
        var warpFallbackUsed = false;
        if (_transportCatalog == null && current.phase != RuntimePhase.running && warpRuntimeAttempted) {
          final fallback = await runOwnedRuntimeAction(
            'applyWarpFallback',
            () => _runtimeEngine.applyWarp(enabled: false),
          );
          if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
            return;
          }
          var baselineReady = fallback.applied;
          if (!baselineReady &&
              fallback.reason == 'smart_access_restage_required') {
            if (profileRevision != _managedProfileRevision) {
              throw const ConnectionOperationSuperseded();
            }
            final baselineProfile = await _resolveManagedProfile(
                deadline: _actionTimeout,
                suppressWarpRuntime: true,
                ownerGeneration: generation);
            current = await runOwnedRuntimeAction('stageWarpFallbackProfile',
                () => _stageManagedProfileWithLeaseBinding(baselineProfile));
            if (_disposed || !_connectionCoordinator.ownsOperation(generation))
              return;
            baselineReady = current.canConnect;
            if (baselineReady) {
              _stagedTcpFallbackFromRevision =
                  baselineProfile.tcpFallbackFromRevision;
              _stagedNodeCode = _resolvedProfileNodeCode;
              _stagedVariantId = _resolvedProfileVariantId;
              _rememberStagedCandidateVariant(baselineProfile, generation);
              _stagedCacheInputs = _managedProfileCacheInputs;
              _stagedProfileCacheEntryId = baselineProfile.cacheEntryId;
              _managedProfileDirty = false;
            }
          }
          if (baselineReady) {
            _activeHelperPath = null;
            _update(() {
              _stagedHelperPath = null;
              _managedWarpPolicy = _managedWarpPolicy.copyWith(
                state: 'fallback',
                userConsented: true,
              );
              _runtimeHeadline =
                  '$_connectionHelperLabel временно недоступен. Подключаем обычный VPN…';
            });
            current = await runOwnedRuntimeAction(
              'connectWithoutWarp',
              _runtimeEngine.connect,
            );
            current = await _settleRuntimeTransition(
              current,
              ownerGeneration: generation,
            );
            if (_disposed ||
                !_connectionCoordinator.ownsOperation(generation)) {
              return;
            }
            warpFallbackUsed = current.phase == RuntimePhase.running;
            unawaited(_reportWarpRuntimeFallback(current));
          }
        }
        if (current.phase == RuntimePhase.running) {
          if (_isConnectionProven(current)) {
            _finalizeProvenConnection(current);
          }
          _schedulePostConnectHostHealthRefresh(current);
        }
        _update(() {
          _runtimeSnapshot = current;
          _runtimeHeadline = warpFallbackUsed
              ? 'POKROV подключен. $_connectionHelperLabel временно на паузе.'
              : current.phase == RuntimePhase.running && usedCachedProfile
                  ? current.isCoreEgressValidationPending
                      ? 'Проверяем выход через VPN…'
                      : current.hasCoreEgressValidationFailure
                          ? 'Выход через VPN не подтверждён.'
                          : 'POKROV подключен по сохраненным настройкам. Сервис обновим позже.'
                  : current.phase == RuntimePhase.running
                      ? current.isCoreEgressValidationPending
                          ? 'Проверяем выход через VPN…'
                          : current.isCleanlyHealthy
                              ? materialCandidate?.warpMode == 'warp_direct'
                                  ? 'POKROV подключен: WARP · бесплатный. Страна выхода неизвестна.'
                                  : materialCandidate?.warpMode == 'warp_over_proxy'
                                  ? 'POKROV подключен через WARP. Страна выхода неизвестна.'
                                  : 'POKROV подключен.'
                              : current.hasCoreEgressValidationFailure
                                  ? 'Выход через VPN не подтверждён.'
                                  : 'POKROV подключен, но требует внимания.'
                      : current.message;
        });
        if (current.phase == RuntimePhase.running) {
          _recordProtectionEvent(
            kind: current.isCoreEgressValidationPending
                ? 'egress_checking'
                : current.hasCoreEgressValidationFailure
                    ? 'egress_failed'
                    : 'connected',
            title: warpFallbackUsed
                ? 'Обычная защита включена'
                : current.isCoreEgressValidationPending
                    ? 'Проверяем выход через VPN'
                    : current.hasCoreEgressValidationFailure
                        ? 'Выход через VPN не подтверждён'
                        : usedCachedProfile
                            ? 'Защита включена по сохраненным настройкам'
                            : current.isCleanlyHealthy
                                ? 'Защита включена'
                                : 'Защита включена с предупреждением',
            detail: warpFallbackUsed
                ? '$_connectionHelperLabel не прошёл проверку. POKROV сохранил рабочий обычный VPN.'
                : current.isCoreEgressValidationPending
                    ? 'Проверяем интернет через выбранный сервер.'
                    : current.hasCoreEgressValidationFailure
                        ? 'Не удалось проверить интернет через выбранный сервер.'
                        : usedCachedProfile
                            ? 'Сервер не ответил вовремя. Использованы последние проверенные настройки.'
                            : current.isCleanlyHealthy
                                ? 'Проверка соединения прошла.'
                                : 'Соединение запущено. Одна из проверок требует внимания.',
            tone: warpFallbackUsed
                ? PokrovProtectionEventTone.warning
                : usedCachedProfile
                    ? PokrovProtectionEventTone.warning
                    : current.isCleanlyHealthy
                        ? PokrovProtectionEventTone.success
                        : PokrovProtectionEventTone.warning,
          );
        }
        if ((current.phase != RuntimePhase.running ||
                current.hasCoreEgressProbeFailure) &&
            _handleFailedManagedProfile(current)) {
          return;
        }
        if (current.phase != RuntimePhase.running || current.hasCoreEgressProbeFailure) {
          _finishConnectionDiagnostic('failed',
              errorCode: OperationalFailureMapper.connection(current.lastFailureKind),
              egressDurationMs: current.egressProbeObservation?.elapsedMs);
        }
        if (current.phase != RuntimePhase.running &&
            current.message.trim().isNotEmpty) {
          unawaited(
            _reportClientRuntimeError(
              current.lastFailureKind ?? 'connect_not_running',
            ),
          );
          unawaited(_reportWarpRuntimeFallback(current));
          _notify(
            current.message,
            tone: PokrovSnackTone.danger,
          );
        }
      }
    } on ConnectionOperationSuperseded {
      return;
    } on BootstrapFailure catch (error) {
      if (!_connectionCoordinator.ownsOperation(generation)) return;
      if (_pendingFirstProviderQaAdmissionId != null &&
          error.operation == 'routing_catalog' &&
          RegExp(r'^(?:routing_catalog|catalog|smart_access)_[a-z0-9_]{1,64}$')
              .hasMatch(error.code)) {
        _firstProviderQaControlDiagnostic = {
          'control_delivery': 'failed',
          'failure_operation': 'routing_catalog',
          'control_reason': error.code,
        };
      }
      if (diagnostic?.stage == null && diagnostic?.finished == false) {
        diagnostic?.enter(ConnectionDiagnosticStage.profile);
      }
      final snapshot = _runtimeSnapshot;
      if (failureOperation == 'managed_profile_refresh' &&
          _unavailablePinnedCandidate(error) && attemptedWhitelistPin.isNotEmpty &&
          !_hasRelayChoices(attemptedWhitelistPin) &&
          _managedProfileCacheInputs.preferredCandidateRef == attemptedWhitelistPin &&
          snapshot != null && _scheduleCandidateRecovery(snapshot,
              previousCandidateRef: attemptedWhitelistPin, profileErrorCode: error.operationalErrorCode)) return;
      if (diagnostic != null) _finishConnectionDiagnostic('failed', errorCode: error.operationalErrorCode);
      final localKind = error.localPreparationKind;
      final businessOperation = _bootstrapFailureOperation(error.operation) ??
          (failureStage == ConnectionStage.profile && error.operation == null &&
              (localKind != null || managedProfileFailureKinds.contains(error.apiFailureKind))
              ? 'managed_profile_refresh' : null);
      final apiKind = OperationalAttributePolicy.prepareFailureAttributes(
          apiFailureKind: error.apiFailureKind)['api_failure_kind'] as String?;
      final preparingProfile = failureOperation == 'managed_profile_refresh';
      _observability?.recordConnectionFailure(
        stage: failureStage,
        errorCode: error.operationalErrorCode,
        errorOrigin: switch (error) {
          _ when localKind != null => ObservabilityErrorOrigin.client,
          BootstrapFailure(code: 'candidate_selection_exhausted') => ObservabilityErrorOrigin.core,
          BootstrapFailure(apiFailureKind: 'managed_path_invalid') => ObservabilityErrorOrigin.client,
          _ => ObservabilityErrorOrigin.portal,
        },
        preparationFailure: failureStage == ConnectionStage.profile ? error : null,
        failureKind: apiKind ?? localKind,
        failureOperation: businessOperation,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      final offlineMessage = failureOperation == 'managed_profile_refresh' &&
          error.operationalErrorCode != 'API-011' && _isTransientProfileFailure(error)
          ? await _classifyOfflineFailure(generation) : null;
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      final offer = preparingProfile ? await _alternativeFor(error) : null;
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      _routeOffer = offer;
      final message = _routeOffer?.message ?? offlineMessage ?? _bootstrapFailureMessage(error, preparingProfile: preparingProfile);
      _update(() {
        _activePhase = ConnectionPhase.actionRequired;
        _runtimeHeadline = _connectionFailureMessage = message;
      });
      unawaited(_reportClientRuntimeError(error.operationalErrorCode,
          failureKind: apiKind ?? localKind ?? (_runtimeStatsSnapshotAttempt == _connectionAttemptNumber
              ? '' : connectionClosedGuardCodes.contains(error.code) ? error.code : 'unknown'),
          failureReason: error.reason,
          failureRequestId: error.requestId,
          failureOperation: businessOperation,
          failureHttpStatus: error.httpStatusForDiagnostics));
      _notify(message, tone: PokrovSnackTone.danger);
    } on Object catch (error, stack) {
      if (!_connectionCoordinator.ownsOperation(generation)) return;
      final closedFailure = _connectionPlatformFailureCode(error);
      final profileFailureKind = switch ((failureOperation, error)) {
        ('managed_profile_refresh', TimeoutException()) => 'profile_preparation_timeout',
        ('managed_profile_refresh' || 'managed_profile_stage' || 'cached_profile_migration', FileSystemException()) =>
          'local_profile_storage',
        ('managed_profile_refresh', TransportManifestFailure(managedProfileFailureKind: final kind))
            when managedProfileFailureKinds.contains(kind) => kind,
        _ => null,
      };
      final manifestFailure = profileFailureKind != null && error is TransportManifestFailure ? error : null;
      final errorCode = OperationalFailureMapper.connection(closedFailure,
          timedOut: error is TimeoutException);
      if (error is RuntimeBoundConnectFailure && error.egressProbeObservation != null) {
        diagnostic?.recordEgressFailure(error.egressProbeObservation!, errorCode);
      }
      if (diagnostic != null) _finishConnectionDiagnostic('failed', errorCode: errorCode);
      final closedOperation = error is RuntimeBoundConnectFailure ? error.operation
          : connectionFailureOperations.contains(failureOperation) ? failureOperation : null;
      _observability?.recordConnectionFailure(
        stage: failureStage,
        errorCode: errorCode,
        failureKind: closedFailure,
        failureOperation: closedOperation,
        profileFailureKind: profileFailureKind,
        profileHttpStatus: manifestFailure?.observedHttpStatus,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      final offlineMessage = failureOperation == 'managed_profile_refresh' && error is TimeoutException
          ? await _classifyOfflineFailure(generation) : null;
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      final message = offlineMessage ?? switch (profileFailureKind) {
        'profile_preparation_timeout' => 'Не удалось вовремя подготовить настройки VPN. Попробуй подключиться ещё раз.',
        'local_profile_storage' => 'POKROV не смог прочитать или сохранить настройки VPN на устройстве. Перезапусти приложение и попробуй снова.',
        'transport_catalog_incompatible' => 'Эта версия POKROV не поддерживает полученный список маршрутов. Проверь обновления приложения.',
        'transport_catalog_selection_mismatch' => 'Сервис не подтвердил выбранный маршрут. Попробуй «Авто» или выбери другую страну.',
        _ when manifestFailure != null => 'Не удалось проверить полученные настройки VPN. Попробуй подключиться ещё раз.',
        _ when failureOperation == 'managed_profile_refresh' && closedFailure == null =>
          'Не удалось подготовить настройки VPN. Попробуй ещё раз. Если ошибка повторится, отправь отчёт из «Диагностики».',
        _ => _runtimeUnexpectedErrorMessage(error),
      };
      _update(() {
        _activePhase = ConnectionPhase.actionRequired;
        _runtimeHeadline = _connectionFailureMessage = message;
        _connectionFailureDiagnostic = PokrovConnectionFailureDiagnostic.fromError(error);
      });
      _recordProtectionEvent(
        kind: 'connect_unexpected_$failureOperation',
        title: 'Подключение не началось',
        detail: _unexpectedConnectionDiagnostic(failureOperation, error, stack),
        tone: PokrovProtectionEventTone.error,
      );
      unawaited(_reportClientRuntimeError(errorCode,
          failureKind: profileFailureKind ?? closedFailure ?? 'connect_unexpected',
          failureOperation: manifestFailure == null ? closedOperation : 'managed_profile',
          failureHttpStatus: manifestFailure?.observedHttpStatus,
          failureRequestId: manifestFailure?.requestId,
          egressProbeObservation: error is RuntimeBoundConnectFailure ? error.egressProbeObservation : null));
      _notify(message, tone: PokrovSnackTone.danger);
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          if (_activePhase != ConnectionPhase.actionRequired) _activePhase = null;
          if (_temporaryRoute != null && !retainsProtection && !_candidateRecoveryPending &&
              _runtimeSnapshot?.phase != RuntimePhase.running) _clearRouteAlternative();
          _connectionCoordinator.finishAction();
        });
      }
      if (_connectionCoordinator.ownsOperation(generation) && !_candidateRecoveryPending &&
          _runtimeSnapshot?.phase != RuntimePhase.running) {
        if (!_automaticFailoverInFlight && !_warpFallbackInFlight) unawaited(diagnostic?.finish('unknown'));
        _connectionCoordinator.clearAttempt();
      }
      if (!completion.isCompleted) completion.complete();
      if (identical(_primaryConnectCompletion, completion)) {
        _primaryConnectCompletion = null;
      }
      await _enforceKnownAccessDenial();
      if (!_disposed) unawaited(_reportClientLifecycle("runtime_observed"));
      _publish();
    }
  }

  Future<void> _cancelPrimaryConnect() async {
    final engine = _runtimeEngine;
    final requestId = _connectionCoordinator.cancellableConnectRequestId;
    final completion = _primaryConnectCompletion;
    if (!const {HostPlatform.android, HostPlatform.windows, HostPlatform.linux}
            .contains(_appContext.hostPlatform) ||
        engine is! RuntimeConnectCancellation ||
        !_connectionCoordinator.canCancelPrimaryConnect ||
        completion == null) return;

    _cancelAutomaticFailover();
    _cancelPostConnectHostHealthPolling();
    _stopTransportPolicyRefresh();
    _update(() {
      // Keep the single action owner busy until old work has settled. Advancing
      // the generation prevents its remaining stages and fallback from starting.
      _connectionCoordinator.beginAction(ConnectionTransitionIntent.disconnect);
      _runtimeHeadline = 'Отменяем подключение…';
    });
    final generation = _connectionCoordinator.operationGeneration;
    try {
      Object? cancellationError;
      try {
        await _cancelOwnedConnect(
            engine as RuntimeConnectCancellation, requestId);
      } on Object catch (error) {
        cancellationError = error;
      }
      // Acknowledging the request is not proof that the host stopped. Do not
      // release the action owner while its old connect pipeline can still run.
      await completion.future.timeout(_actionTimeout);
      await _joinRuntimeActions();
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      var current = await _withRuntimeActionTimeout(
          'cancelConnectSnapshot', _runtimeEngine.snapshot,
          ownerGeneration: generation);
      if (!_protectedHandoffActive) {
        current = await _settleRuntimeDisconnectTransition(current, ownerGeneration: generation);
      }
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      _update(() => _runtimeSnapshot = current);
      if (cancellationError != null) throw cancellationError;
      if (!_protectedHandoffActive && !_runtimeStopConfirmed(current)) {
        throw const BootstrapFailure(
            'Остановка подключения ещё не подтверждена. Проверь состояние POKROV.',
            code: 'connect_cancel_unconfirmed',
            operation: 'cancel_connect');
      }
      _finishConnectionDiagnostic('cancelled');
      _update(() {
        _runtimeHeadline = _protectedHandoffActive
            ? 'Восстановление отменено. Повтори подключение или отключи POKROV.'
            : 'Попытка подключения отменена.';
      });
    } on ConnectionOperationSuperseded {
      return;
    } on Object catch (error) {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation))
        return;
      final message = error is BootstrapFailure
          ? error.message
          : 'Отмена подключения не подтверждена. Проверь состояние POKROV.';
      _update(() {
        _activePhase = ConnectionPhase.actionRequired;
        _runtimeHeadline = message;
      });
      _notify(message, tone: PokrovSnackTone.danger);
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _update(() {
          if (_activePhase != ConnectionPhase.actionRequired) {
            _activePhase = _protectedHandoffActive ? ConnectionPhase.actionRequired : null;
          }
          _connectionCoordinator.finishAction(
              clearAttempt: _runtimeSnapshot?.phase != RuntimePhase.running);
        });
        await _enforceKnownAccessDenial();
        if (!_disposed) _publish();
      }
    }
  }

  String? get _connectionDelay {
    if (_runtimeBusy && _connectDeadline?.clock.isRunning == false && canCancel) {
      return 'Готовим доступ. VPN пока не включён.';
    }
    if (!_connectionCoordinator.slowStageVisible || !_runtimeBusy) return null;
    return switch (_connectionDiagnostic?.stage) {
      ConnectionDiagnosticStage.profile => 'Подбираем рабочий сервер. Это занимает дольше обычного.',
      ConnectionDiagnosticStage.permission => 'Ждём разрешения на подключение к VPN.',
      ConnectionDiagnosticStage.core => 'Запуск VPN занимает дольше обычного. Подключение ещё не подтверждено.',
      ConnectionDiagnosticStage.egress => 'Проверяем, открываются ли сайты через VPN.',
      ConnectionDiagnosticStage.routeSwitch => 'Проверяем другой способ подключения.',
      null => 'Подключение занимает дольше обычного. Продолжаем проверку.',
    };
  }

  void _handleSlowConnectionStage() {
    if (_disposed || !_connectionCoordinator.slowStageVisible) {
      return;
    }
    final presentation = _connectionCoordinator.presentation;
    _recordProtectionEvent(
      kind: 'connection_slow_stage',
      title: 'Подключение занимает больше времени',
      detail: '${presentation.title}. ${presentation.subtitle}',
      tone: PokrovProtectionEventTone.warning,
    );
  }

  void _finishAndroidVpnPermission(RuntimeSnapshot snapshot) {
    if (_appContext.hostPlatform != HostPlatform.android) {
      return;
    }
    final denied = snapshot.lastFailureKind == 'vpn_permission_denied';
    final granted = snapshot.phase == RuntimePhase.running;
    final wasRequesting = _firstSessionCoordinator.vpnPermissionState ==
        FirstSessionVpnPermissionState.requesting;
    if (!denied &&
        !granted &&
        _firstSessionCoordinator.vpnPermissionState !=
            FirstSessionVpnPermissionState.requesting) {
      return;
    }
    _firstSessionCoordinator.finishVpnPermissionRequest(
      granted: granted,
      denied: denied,
    );
    if (denied || (granted && wasRequesting)) {
      unawaited(
        _reportFirstSessionEvent(
          'vpn_permission_result',
          stage: 'vpn_permission',
          result: granted ? 'success' : 'failure',
          errorCode: denied ? 'vpn_permission_denied' : '',
          retryable: denied,
        ),
      );
    }
  }

  Future<void> _syncSuccessfulConnectionExperience(
    RuntimeSnapshot snapshot,
  ) async {
    final service = _experienceService;
    if (service == null) {
      return;
    }
    final attemptDurationMs = _connectionAttemptDurationMs();
    _connectionAttemptStartedAt = null;
    final reports = _pendingCandidateProbeReports();
    if (reports.isNotEmpty) _candidateProbeReportInFlight = true;
    final reportAttempt = _connectionAttemptNumber;
    try {
      final candidate = _reportedCandidate(_activeCandidateRef ?? _candidateRef);
      final accepted = await service.reportRuntimeStats(
        hostPlatform: _appContext.hostPlatform,
        runtimePhase: snapshot.phase.name,
        connected: snapshot.phase == RuntimePhase.running,
        connectivitySnapshot: snapshot,
        selectedNodeCode: const {'warp_over_proxy', 'warp_direct'}.contains(materialCandidate?.warpMode)
            ? ''
            : candidate?.nodeCode ?? (_activeNodeCode.isNotEmpty
                ? _activeNodeCode
                : _resolvedProfileNodeCode),
        routeMode: _selectedRouteMode.name,
        durationMs: attemptDurationMs,
        attemptNumber:
            _connectionAttemptNumber > 0 ? _connectionAttemptNumber : null,
        networkClass: _candidateNetworkClass ?? '',
        carrierMccMnc: _candidateCarrierMccMnc ?? '',
        carrierName: _candidateCarrierName ?? '',
        accessNetworkAsn: _candidateAccessNetworkAsn ?? '',
        candidateTransport: _candidateTransport(candidate),
        candidateRef: candidate?.candidateRef ?? '',
        candidateVariant: candidate == null ? '' : _activeVariantId,
        candidateProbes: reports,
        onDeliveryReceipt: (receipt) => _acceptRuntimeStatsDelivery(receipt,
            attempt: reportAttempt, phase: snapshot.phase.name),
      );
      if (accepted) _ackCandidateProbeReports(reports);
    } catch (error) {
      if (reports.isNotEmpty) _recordRuntimeStatsDeliveryFailure(error);
      // UX telemetry must never turn a working tunnel into a failed connect.
    } finally {
      if (reports.isNotEmpty) _candidateProbeReportInFlight = false;
    }
    try {
      await service.completeAccountOnboarding(
        hostPlatform: _appContext.hostPlatform,
      );
    } catch (_) {
      // Account-scoped onboarding sync is best-effort and retried on connect.
    }
  }

  bool _isConnectionProven(RuntimeSnapshot snapshot) =>
      snapshot.isCleanlyHealthy &&
      (snapshot.transportLeaseActive != true ||
          _connectionCoordinator.hasActiveTransportLease);

  ConnectionExperienceState get _connectionExperience =>
      _connectionCoordinator.experience;

  ConnectionPresentation get _connectionPresentation =>
      ConnectionPresentation.fromExperience(
        _connectionExperience,
        primaryConnectEnabled: _canPrimaryConnect(_runtimeSnapshot),
        canCancelConnect: canCancel,
        // A failed proposal may still own the recovery machinery while the
        // host proves the previous tunnel. Do not release that ownership.
        retainsProtection: retainsProtection && !previousSettingsActive,
        canResumeProtection: _canResumeWindowsGuard,
      );

  int _recoveryPublication = 0;

  // Stage nothing here. The service may use these exact, already assembled
  // profiles only while it still owns the verified tunnel that requested them.
  Future<void> _publishRecoveryProfiles(int generation) async {
    final engine = _runtimeEngine;
    final cache = _bootstrapper;
    final inputs = _stagedCacheInputs;
    final snapshot = _runtimeSnapshot;
    final digest = snapshot?.effectiveProfileDigest;
    final selected = materialCandidate;
    if ((_appContext.hostPlatform != HostPlatform.android && _appContext.hostPlatform != HostPlatform.windows) ||
        engine is! RuntimeRecoveryProfiles ||
        cache is! CachedManagedProfileBootstrapper || inputs == null || snapshot == null ||
        digest == null || selected == null || _activeCandidateRef != selected.candidateRef ||
        selected.usesWhitelistTransport || selected.warpMode != null || _stagedProfileUsesWarp ||
        inputs.routeMode == RouteMode.selectiveServices ||
        _activeFirstProviderQa != null || _invitationAuthority != null || _smartAccessRouteProfile != null ||
        snapshot.transportLeaseActive == true || snapshot.transportProofPending == true) return;
    final serial = ++_recoveryPublication;
    final revision = _managedProfileRevision;
    bool current() => !_disposed && _recoveryPublication == serial && revision == _managedProfileRevision &&
        _connectionCoordinator.ownsOperation(generation) && !_managedProfileDirty && !_accessDenialPending &&
        !_cachedProfileFallbackGate.authorizationDenied && _runtimeSnapshot?.effectiveProfileDigest == digest &&
        _runtimeSnapshot?.isCleanlyHealthy == true;
    if (!current()) return;
    final service = cache as CachedManagedProfileBootstrapper;
    final profiles = <ManagedProfilePayload>[];
    try {
      final catalog = _transportCatalog;
      if (catalog == null) return;
      final allowed = _eligibleResumeCandidates(inputs, selected, catalog, _activePhysicalNetwork);
      final primary = await service.loadCachedManagedProfile(inputs, preferProven: true,
          selectedCandidateRef: selected.candidateRef, runtimeFeatures: snapshot.availableTransportFeatures,
          coreRelease: snapshot.coreVersion);
      if (!current()) return;
      final now = DateTime.now().toUtc();
      if (primary == null || primary.freeProfileAccess == null || !primary.resumeProven ||
          primary.cacheEntryId != _stagedProfileCacheEntryId ||
          primary.recoveryUntil?.isAfter(now) != true || !_canResumeProven(inputs, primary, activeSession: true) ||
          primary.freeProfileAccess?.accessState != _freeProfileAccess?.accessState) {
        await (engine as RuntimeRecoveryProfiles).configureRecoveryProfiles(digest, const [], null);
        return;
      }
      final materials = await service.loadCachedManagedCandidateProfiles(inputs,
          candidateRefs: allowed.map((candidate) => candidate.candidateRef).toSet(),
          runtimeFeatures: snapshot.availableTransportFeatures, coreRelease: snapshot.coreVersion);
      if (!current()) return;
      final alternatives = inputs.reserves(selected, allowed.where((candidate) {
        final row = materials[candidate.candidateRef];
        return row != null && row.recoveryUntil?.isAfter(now) == true &&
            row.freeProfileAccess?.accessState == primary.freeProfileAccess?.accessState &&
            row.transportCatalog?.revision == primary.transportCatalog?.revision;
      }), catalog, proven: selected);
      for (final candidate in alternatives) {
        final row = materials[candidate.candidateRef]!;
        final ManagedProfilePayload prepared;
        try {
          prepared = await _prepareManagedProfile(row, offline: true, suppressWarpRuntime: true,
              ownerGeneration: generation, recoveryOnly: true);
        } on FormatException {
          // A malformed route must not discard the other independent reserve.
          if (!current()) return;
          continue;
        }
        if (!current()) return;
        if (_preparedCatalogPolicies[prepared] == null && _preparedSmartAccessGrants[prepared] == null &&
            prepared.catalogAppSigners.isEmpty && prepared.coreEgressProbeRequired) {
          profiles.add(prepared);
        }
      }
      if (current()) {
        await (engine as RuntimeRecoveryProfiles).configureRecoveryProfiles(
            digest, profiles, primary.recoveryUntil);
      }
      if (current() && cache is ExitContinuityService) {
        final grant = await (cache as ExitContinuityService).requestRecoveryGrant(inputs,
            features: snapshot.availableTransportFeatures, coreRelease: snapshot.coreVersion,
            accessState: primary.freeProfileAccess!.accessState, current: current);
        if (!current() || grant == null) return;
        _exitContinuity?.close();
        _exitContinuity = _ExitContinuity(this, generation, selected, inputs, digest, grant)..start();
        if (engine is MobileArtifactRuntimeEngine) await engine.configureRecoveryAccess(digest, grant.access);
      }
    } on Object {
      // A failure preparing optional alternatives must not replace the live tunnel.
    }
  }

  Iterable<domain.TransportCandidate> _eligibleResumeCandidates(ManagedProfileCacheInputs inputs,
      domain.TransportCandidate selected, TransportCandidateCatalog catalog,
      RuntimeCandidateNetwork? network, {bool reboot = false}) {
    final excluded = _activeAutomaticNodeExclusions();
    final manual = reboot ? selected : inputs.manualRoute(catalog, proven: selected);
    return catalog.candidates.where((candidate) =>
        candidate.candidateRef != selected.candidateRef &&
        inputs.matchesRoute(candidate, manual, allowCountryChange: reboot) && candidate.warpMode == null &&
        !candidate.usesWhitelistTransport && (network?.ipv6Available != false || candidate.family != 'ipv6') &&
        (reboot ? candidate.countryCode != selected.countryCode && candidate.countryCode != 'ZZ' :
            inputs.preferredCountryCode.isEmpty || candidate.nodeCountryCode(catalog.candidates) == inputs.preferredCountryCode) &&
        (candidate.nodeCode == inputs.preferredNodeCode || !excluded.contains(candidate.nodeCode)));
  }

  void _scheduleOutageRecheck(int generation) {
    bool active() => !_disposed && _outageGeneration == generation &&
        _connectionCoordinator.ownsOperation(generation) && !_accessDenialPending &&
        !_cachedProfileFallbackGate.authorizationDenied && _runtimeSnapshot?.isCleanlyHealthy == true;
    if (!active() || _outageRetry?.isActive == true) return;
    // Spread recovery reads across clients. The exit enforces the deadline
    // even if the UI sleeps or the phone cannot reach either API.
    _outageRetry = Timer(Duration(seconds: 30 + math.Random().nextInt(15)), () async {
      if (!active()) return;
      await _refreshManagedProfileCache();
      _scheduleOutageRecheck(generation);
    });
  }

  void _finalizeProvenConnection(RuntimeSnapshot snapshot) {
    if (_isConnectionProven(snapshot) && !_managedProfileDirty) {
      _workingSettings = _savedSettings;
      _verifiedPreviousDigest = null;
      _settingsFailed = false;
    }
    if (_runtimeStatsSnapshotAttempt == _connectionAttemptNumber && _isConnectionProven(snapshot)) {
      _connectionDiagnostic?.recordRuntime(snapshot);
      _connectionDiagnostic?.confirmPermission();
      _finishConnectionDiagnostic('verified', egressDurationMs: snapshot.egressProbeObservation?.elapsedMs);
    }
    final directWarp = materialCandidate?.warpMode == 'warp_direct';
    final cacheService = _bootstrapper;
    final cacheInputs = _stagedCacheInputs;
    Future<void>? savedProof;
    if (_isConnectionProven(snapshot) && !_accessDenialPending && !_cachedProfileFallbackGate.authorizationDenied &&
        _invitationAuthority == null && cacheService is CachedManagedProfileBootstrapper &&
        cacheInputs != null) {
      savedProof = (cacheService as CachedManagedProfileBootstrapper)
          .markManagedProfileProven(cacheInputs, _stagedProfileCacheEntryId,
              networkSelectionKey: directWarp ? null : _candidateNetworkKey,
              offlineNetworkSelectionKey: directWarp ? null : _candidateOfflineNetworkKey);
    }
    if (_candidateNetworkKey != null && _candidateRef != null) {
      if (!directWarp) _candidateSelector.recordSuccess(_candidateNetworkKey!, _candidateRef!);
      _activeCandidateRef = _candidateRef;
      if (!_managedProfileDirty) _requestedCountryCatalog = null;
      final candidate = _reportedCandidate(_activeCandidateRef);
      final temporary = _temporaryRoute;
      if (_pendingRebootNotice && temporary != null && snapshot.isCleanlyHealthy &&
          candidate != null && candidate.countryCode == temporary.country && candidate.warpMode == null &&
          (snapshot.activeDisplayNodeCode == null || snapshot.activeDisplayNodeCode == candidate.nodeCode)) {
        _pendingRebootNotice = false;
        _notify('Сервер перезагружается. До отключения VPN вы подключены через ${temporary.target}.');
      }
      final digest = snapshot.effectiveProfileDigest;
      final sameConfirmedWindowsProfile = _appContext.hostPlatform == HostPlatform.windows &&
          snapshot.stagedProfileDigest == null && snapshot.stagedConfigPath == null &&
          snapshot.profileIdentityOrigin == _windowsServiceProfileIdentityOrigin &&
          _confirmedCandidate?.candidate.candidateRef == _activeCandidateRef &&
          _confirmedCandidate?.digest == digest;
      _confirmedCandidate = candidate != null && digest != null &&
              (digest == snapshot.stagedProfileDigest || sameConfirmedWindowsProfile) && _isConnectionProven(snapshot)
          ? (generation: _connectionCoordinator.operationGeneration, digest: digest, candidate: candidate)
          : null;
      _activePhysicalNetwork = _candidatePhysicalNetwork;
      _diagnosticsCoordinator.startRuntimePolling(_refreshDesktopRuntimeSnapshot);
      final generation = _connectionCoordinator.operationGeneration;
      final completion = _primaryConnectCompletion?.future ?? Future<void>.value();
      unawaited(completion.then((_) async {
        if (!_disposed && _connectionCoordinator.ownsOperation(generation) && _runtimeSnapshot?.isCleanlyHealthy == true) {
          if (candidate != null && cacheInputs != null && _udpSearch?.generation != generation &&
              (_limitedCandidate == (generation, candidate.candidateRef) || candidate.protocol == 'naive')) {
            _udpSearch?.close();
            _udpSearch = _UdpUpgradeSearch(this, generation, candidate, cacheInputs)..start();
          }
          if (savedProof != null && _runtimeEngine is RuntimeRecoveryProfiles) {
            unawaited(savedProof.then((_) => _publishRecoveryProfiles(generation)));
          }
          if (_invitationAuthority == null && _resumeRefreshGeneration != generation) {
            await _refreshManagedProfileCache(alternativesOnly: true);
            _scheduleOutageRecheck(generation);
          }
        }
      }));
    } else if (_isCurrentSmartAccessProfile(snapshot)) {
      _diagnosticsCoordinator.startRuntimePolling(_refreshDesktopRuntimeSnapshot);
    }
    _automaticFailoverAttempts = 0;
    _automaticFailoverInFlight = false;
    _promoteStagedLocationAfterFreshConnect();
    final firstVerifiedConnect = !_connectHintDismissed;
    _dismissConnectHint();
    _firstSessionCoordinator.finishVpnPermissionRequest(
      granted: true,
      denied: false,
    );
    if (firstVerifiedConnect &&
        _firstSessionCoordinator.markFirstVerifiedConnectSeen()) {
      unawaited(
        _reportFirstSessionEvent(
          'first_verified_connect',
          stage: 'connect',
          result: 'success',
        ),
      );
    }
    if (_invitationAuthority != null && _bootstrapper is AppFirstRuntimeBootstrapper) {
      final generation = _connectionCoordinator.operationGeneration;
      unawaited((_bootstrapper as AppFirstRuntimeBootstrapper).completeOfflineInvitationConnect(
          _appContext.hostPlatform, operationIsCurrent: () => !_disposed &&
              _connectionCoordinator.ownsOperation(generation)).then((_) async {
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
        await _syncSuccessfulConnectionExperience(snapshot);
        await _observability?.flush();
      }));
    } else {
      unawaited(_syncSuccessfulConnectionExperience(snapshot));
    }
  }

  void _schedulePostConnectHostHealthRefresh(
    RuntimeSnapshot connectedSnapshot,
  ) {
    if (_appContext.hostPlatform != HostPlatform.android ||
        connectedSnapshot.coreEgressValidated == true) {
      return;
    }
    final staged = _stagedCandidateVariant;
    final usesDnsCarrier = staged != null &&
        staged.generation == _connectionCoordinator.operationGeneration &&
        const {'vless_dnstt_noise', 'vless_slipstream_tls'}
            .contains(_candidateTransport(_reportedCandidate(staged.candidateRef)));
    // Keep observing through the Android host watchdog (65 s for a DNS carrier,
    // 55 s otherwise), so a failed probe reaches the existing recovery path.
    _diagnosticsCoordinator.startHealthPolling(
      interval: const Duration(milliseconds: 750),
      pollCount: usesDnsCarrier ? 90 : 76,
      canContinue: () => !_disposed,
      onPoll: (generation) => unawaited(
        _refreshPostConnectHostHealth(connectedSnapshot, generation),
      ),
    );
  }

  Future<void> _refreshPostConnectHostHealth(
    RuntimeSnapshot connectedSnapshot,
    int generation,
  ) async {
    if (_disposed ||
        !_diagnosticsCoordinator.isCurrentHealthGeneration(generation) ||
        _runtimeSnapshot?.phase != RuntimePhase.running ||
        !_diagnosticsCoordinator.beginHealthPoll(generation)) {
      return;
    }
    try {
      final refreshed = await _withRuntimeActionTimeout(
        'postConnectHealthSnapshot',
        _runtimeEngine.snapshot,
      );
      if (_disposed ||
          !_diagnosticsCoordinator.isCurrentHealthGeneration(generation) ||
          _runtimeSnapshot?.phase != RuntimePhase.running) {
        return;
      }
      final connectedPath = connectedSnapshot.stagedConfigPath?.trim() ?? '';
      final refreshedPath = refreshed.stagedConfigPath?.trim() ?? '';
      if (connectedPath.isNotEmpty &&
          refreshedPath.isNotEmpty &&
          connectedPath != refreshedPath) {
        return;
      }
      if (_runtimeStatsSnapshotAttempt == _connectionAttemptNumber) {
        _connectionDiagnostic?.recordRuntime(refreshed);
      }
      if (refreshed.phase != RuntimePhase.running ||
          refreshed.hasCoreEgressProbeFailure) {
        _cancelPostConnectHostHealthPolling();
        if (_transportCatalog != null && _candidateRef != null) {
          if (!_scheduleCandidateRecovery(refreshed) && !_candidateRecoveryPending) {
            _recordDiagnosticEgressFailure(refreshed);
            _finishConnectionDiagnostic('failed');
          }
          return;
        }
        final shouldFallbackFromWarp = _activeConnectUsedWarp &&
            !_warpFallbackInFlight &&
            _mustRefreshProfileAfterRuntimeFailure(refreshed);
        if (shouldFallbackFromWarp) {
          _recordDiagnosticEgressFailure(refreshed);
          _connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
          _warpFallbackInFlight = true;
          _update(() {
            _runtimeSnapshot = refreshed;
            _managedWarpPolicy = _managedWarpPolicy.copyWith(
              state: 'fallback',
              userConsented: true,
            );
            _runtimeHeadline =
                '$_connectionHelperLabel временно недоступен. Подключаем обычный VPN…';
          });
          unawaited(_retryWithoutWarpAfterEgressFailure(refreshed));
          _publish();
          return;
        }
        if (!_handleFailedManagedProfile(refreshed)) {
          _recordDiagnosticEgressFailure(refreshed);
          _finishConnectionDiagnostic('failed');
        }
        _publish();
        return;
      }
      _update(() {
        _runtimeSnapshot = refreshed;
        if (refreshed.isCoreEgressValidationPending) {
          _runtimeHeadline = 'Проверяем выход через VPN…';
        } else if (refreshed.hasDegradedHostDiagnostics) {
          _runtimeHeadline =
              'Соединение запущено, но его проверка требует внимания.';
        } else if (refreshed.isCleanlyHealthy) {
          _runtimeHeadline = 'POKROV подключен.';
        }
      });
      _publish();
      if (refreshed.coreEgressValidated == true) {
        _finalizeProvenConnection(refreshed);
        _cancelPostConnectHostHealthPolling();
      }
    } on Object {
      // The host snapshot is advisory here; the normal refresh lane retries it.
    } finally {
      _diagnosticsCoordinator.finishHealthPoll(generation);
    }
  }

  void _cancelPostConnectHostHealthPolling() =>
      _diagnosticsCoordinator.stopHealthPolling();

  Future<void> _retryWithoutWarpAfterEgressFailure(
    RuntimeSnapshot warpFailure,
  ) async {
    if (_disposed) {
      _warpFallbackInFlight = false;
      return;
    }
    _update(() {
      _runtimeBusy = true;
      _runtimeIntent = ConnectionTransitionIntent.reconnect;
    });
    final generation = _connectionCoordinator.operationGeneration;
    Future<T> runOwnedRuntimeAction<T>(
      String operation,
      Future<T> Function() action,
    ) =>
        _withRuntimeActionTimeout(operation, action,
            ownerGeneration: generation);
    try {
      final fallback = await runOwnedRuntimeAction(
        'applyWarpFallback',
        () => _runtimeEngine.applyWarp(enabled: false),
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      var baselineReady = fallback.applied;
      var fallbackReported = false;
      if (baselineReady) {
        _stagedHelperPath = null;
      }
      if (!baselineReady) {
        // A process restart can preserve the host's reusable profile while the
        // Dart runtime no longer has the original staged payload. Re-resolve
        // and stage a fresh baseline profile instead of asking the person to
        // understand this internal cache boundary.
        await _reportWarpRuntimeFallback(warpFailure);
        fallbackReported = true;
        final baselineProfile = await _resolveManagedProfile(
          deadline: _actionTimeout,
          suppressWarpRuntime: true,
          ownerGeneration: generation,
        );
        final staged = await runOwnedRuntimeAction(
          'stageWarpFallbackProfile',
          () => _stageManagedProfileWithLeaseBinding(baselineProfile),
        );
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
          return;
        }
        baselineReady = staged.canConnect ||
            (staged.stagedConfigPath?.trim().isNotEmpty ?? false);
        _update(() {
          _runtimeSnapshot = staged;
          _managedProfileDirty = !baselineReady;
          _stagedHelperPath = null;
          _stagedTcpFallbackFromRevision =
              baselineReady ? baselineProfile.tcpFallbackFromRevision : '';
          _stagedNodeCode = baselineReady ? _resolvedProfileNodeCode : '';
          _stagedVariantId =
              baselineReady ? _resolvedProfileVariantId : 'direct';
          if (baselineReady) {
            _rememberStagedCandidateVariant(baselineProfile, generation);
          } else {
            _stagedCandidateVariant = null;
          }
          _stagedCacheInputs = _managedProfileCacheInputs;
          _stagedProfileCacheEntryId =
              baselineReady ? baselineProfile.cacheEntryId : '';
          _managedWarpPolicy = _managedWarpPolicy.copyWith(
            state: 'fallback',
            userConsented: true,
          );
        });
      }
      if (!baselineReady) {
        _update(() {
          _runtimeHeadline =
              '$_connectionHelperLabel не прошёл проверку. Выключи его и повтори подключение.';
        });
        if (!fallbackReported) {
          unawaited(_reportWarpRuntimeFallback(warpFailure));
        }
        return;
      }

      _activeHelperPath = null;
      if (!fallbackReported) {
        unawaited(_reportWarpRuntimeFallback(warpFailure));
      }
      var current = await runOwnedRuntimeAction(
        'connectWithoutWarp',
        _runtimeEngine.connect,
      );
      current = await _settleRuntimeTransition(
        current,
        ownerGeneration: generation,
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      _update(() {
        _runtimeSnapshot = current;
        _runtimeHeadline = current.phase == RuntimePhase.running
            ? 'POKROV подключен. $_connectionHelperLabel временно на паузе.'
            : current.message.trim().isEmpty
                ? 'Обычный VPN тоже не подключился. Выбери другую страну.'
                : current.message;
      });
      if (current.phase == RuntimePhase.running) {
        if (_isConnectionProven(current)) {
          _finalizeProvenConnection(current);
        }
        _schedulePostConnectHostHealthRefresh(current);
        _recordProtectionEvent(
          kind: 'warp_fallback_connected',
          title: 'Обычная защита включена',
          detail:
              '$_connectionHelperLabel не прошёл проверку. POKROV сохранил рабочий обычный VPN.',
          tone: PokrovProtectionEventTone.warning,
        );
      } else if (_mustRefreshProfileAfterRuntimeFailure(current)) {
        _managedProfileDirty = true;
        _stagedNodeCode = '';
        _stagedVariantId = 'direct';
        _cachedProfileFallbackGate.markRuntimeFailure();
      }
      _publish();
    } on ConnectionOperationSuperseded {
      return;
    } on Object catch (error) {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      _update(() {
        _runtimeHeadline = _runtimeUnexpectedErrorMessage(error);
      });
    } finally {
      if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _warpFallbackInFlight = false;
        _update(() {
          _runtimeBusy = false;
          _runtimeIntent = ConnectionTransitionIntent.none;
        });
      }
    }
  }

  bool _mustRefreshProfileAfterRuntimeFailure(RuntimeSnapshot snapshot) {
    if (_appContext.hostPlatform != HostPlatform.android) {
      return false;
    }
    return snapshot.hasCoreEgressProbeFailure ||
        snapshot.lastFailureKind?.trim() == 'core_egress_probe_unavailable';
  }

  Set<String> _activeAutomaticNodeExclusions() {
    final now = DateTime.now().toUtc();
    return <String>{
      for (final entry in _automaticNodeQuarantineUntil.entries)
        if (entry.value.isAfter(now)) entry.key,
    };
  }

  void _quarantineAutomaticNode(String nodeCode) {
    final normalized = nodeCode.trim().toLowerCase();
    if (normalized.isEmpty) {
      return;
    }
    final now = DateTime.now().toUtc();
    final retained = _automaticNodeQuarantineUntil.entries
        .where(
          (entry) => entry.key != normalized && entry.value.isAfter(now),
        )
        .toList(growable: false)
      ..sort((a, b) => b.value.compareTo(a.value));
    _automaticNodeQuarantineUntil
      ..clear()
      ..addEntries(
        retained.take(_maxAutomaticNodeQuarantineEntries - 1),
      )
      ..[normalized] = now.add(_automaticNodeQuarantineTtl);
    _clientExperience = _clientExperience.copyWith(
      automaticNodeQuarantineUntil: <String, String>{
        for (final entry in _automaticNodeQuarantineUntil.entries)
          entry.key: entry.value.toIso8601String(),
      },
    );
    _queueClientExperienceWrite();
  }

  void _cancelAutomaticFailover() {
    _automaticFailoverGeneration += 1;
    _automaticFailoverAttempts = 0;
    _automaticFailoverInFlight = false;
    _tcpFallbackFromRevision = '';
  }

  bool _isCurrentSmartAccessProfile(RuntimeSnapshot? snapshot) {
    final captured = _smartAccessRouteProfile;
    final now = DateTime.now().toUtc();
    return captured != null &&
        _localSmartAccessSelected && snapshot != null &&
        (snapshot.effectiveProfileDigest ?? snapshot.stagedProfileDigest) == captured.digest &&
        now.isBefore(captured.policy.expiresAt) &&
        !_connectionCoordinator.isCatalogRevoked(captured.policy.payloadSha256, now) &&
        !_connectionCoordinator.isCatalogServiceRevoked(captured.policy.payloadSha256,
            captured.policy.selectedServiceIds, now) &&
        setEquals(captured.policy.selectedServiceIds,
            _clientExperience.routingPreferences.selectedCatalogServiceIds);
  }

  bool _isCurrentSmartAccessVpnFallback(RuntimeSnapshot? snapshot) =>
      _smartAccessRouteProfile?.policy.vpnAvailable == true &&
      _isCurrentSmartAccessProfile(snapshot);

  bool _isLocalSmartAccessFailure(RuntimeSnapshot failed) {
    return _smartAccessRouteProfile?.policy.vpnAvailable == false &&
        _isCurrentSmartAccessProfile(failed) &&
        const {'core_egress_dns_failed', 'core_egress_connect_failed', 'core_egress_tls_failed',
          'core_egress_probe_failed', 'core_egress_timeout', 'core_smart_access_lease_expired'}
            .contains(failed.lastFailureKind);
  }

  void _recoverUnexpectedNativeStop(RuntimeSnapshot? previous, RuntimeSnapshot current,
      String? previousCandidateRef) {
    if (_disposed || _runtimeBusy || _runtimeActionsInFlight.isNotEmpty ||
        previous?.phase != RuntimePhase.running || !_runtimeStopConfirmed(current) ||
        _transportCatalog == null || previousCandidateRef == null ||
        const {'user_requested', 'quick_settings', 'vpn_permission_revoked',
            'command_server_requested'}.contains(current.lastStopReason)) return;
    _scheduleCandidateRecovery(current, previousCandidateRef: previousCandidateRef);
  }

  bool _scheduleCandidateRecovery(RuntimeSnapshot failed, {String? previousCandidateRef, String? profileErrorCode}) {
    if (_accessDenialPending || _cachedProfileFallbackGate.authorizationDenied) return false;
    if (_candidateRecoveryPending || _activePhase == ConnectionPhase.actionRequired) return false;
    final localFailure = _isLocalSmartAccessFailure(failed) ? _smartAccessRouteProfile : null;
    final currentRef = localFailure != null ? '' : previousCandidateRef ?? _activeCandidateRef ?? _candidateRef;
    if (currentRef == null) return false;
    _candidateRecoveryPending = true;
    if (profileErrorCode == null) {
      _recordDiagnosticEgressFailure(failed);
    } else {
      _connectionDiagnostic?.complete('failed', errorCode: profileErrorCode);
    }
    _connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
    final command = _commandNumber;
    final budget = _currentConnectBudget;
    final completing = _primaryConnectCompletion?.future;
    unawaited(() async {
      if (completing != null) await completing;
      try {
        if (_disposed || command != _commandNumber) return;
        await _replaceCommand(() => _recoverCandidateConnection(failed, currentRef,
            confirmedFailure: true, pinnedProfileFailed: profileErrorCode != null,
            smartAccessFallback: localFailure), automatic: true,
            connectBudget: true, inheritedConnectBudget: budget);
      } finally { _candidateRecoveryPending = false; }
    }());
    return true;
  }

  Future<void> _recoverCandidateConnection(RuntimeSnapshot? failed, String currentRef,
      {int? ownerGeneration, bool confirmedFailure = false, bool preferCachedProfile = false,
      bool pinnedProfileFailed = false,
      _ResumeReserve? resumeReserve,
      ManagedProfileCacheInputs? rebootInputs,
      ({ManagedProfilePayload profile, RuntimeCandidateNetwork network, bool fresh})? verifiedReserve,
      ({CatalogDomainPolicy policy, String digest})? smartAccessFallback}) async {
    final engine = _runtimeEngine;
    _cancelPostConnectHostHealthPolling();
    final ownsAction = ownerGeneration == null;
    if (ownsAction) {
      _connectionCoordinator.beginAction(ConnectionTransitionIntent.recover,
          allowConnectCancellation: engine is RuntimeConnectCancellation);
    }
    final generation = ownerGeneration ?? _connectionCoordinator.operationGeneration;
    final completion = ownsAction ? Completer<void>() : null;
    if (completion != null) _primaryConnectCompletion = completion;
    _update(() {
      _handoffIssue = null;
      _activePhase = ConnectionPhase.recovering;
      _runtimeSnapshot = failed;
      if (_appContext.hostPlatform == HostPlatform.android) {
        _connectionFailureDiagnostic = confirmedFailure
            ? PokrovConnectionFailureDiagnostic.fromRecovery(failed) : null;
      }
      _runtimeHeadline = 'Восстанавливаем защищённое подключение…';
    });
    String? terminalCode;
    try {
      final retryInitialActivation = _activeCandidateRef == null &&
          !retainsProtection && failed != null && _runtimeStopConfirmed(failed);
      if (!retryInitialActivation && engine is! RuntimeProtectedHandoff) {
        throw const BootstrapFailure('Для восстановления соединения обнови POKROV.', code: 'protected_handoff_unavailable');
      }
      // Profile preparation and probes must also retain the existing tunnel
      // when a manual replacement is cancelled before native handoff starts.
      if (failed?.phase == RuntimePhase.running) _protectedHandoffActive = true;
      // Keep the failed owner's binding across healthy diagnostic reads made
      // while profile preparation is still in flight.
      _pendingNativeRecovery = const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) &&
              failed != null && _canBindNativeRecoverySnapshot(failed) &&
              _activeCandidateRef != null && _activeCandidateRef == _candidateRef
          ? (command: _commandNumber, profileRevision: _managedProfileRevision,
              candidateRef: _activeCandidateRef!, failedAt: DateTime.now().toUtc(),
              replaced: false, snapshot: failed) : null;
      final invalidated = await _waitForQuickSettingsInvalidation(_managedProfileRevision);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      if (!invalidated) {
        throw const BootstrapFailure(
            'Не удалось обновить настройки для быстрого подключения. Попробуй ещё раз.');
      }
      var cacheInputs = _managedProfileCacheInputs;
      final profileRevision = _managedProfileRevision;
      final retainedSmartProfile = _smartAccessRouteProfile;
      final smartAccessVpnFallback = smartAccessFallback != null ||
          _isCurrentSmartAccessVpnFallback(failed);
      if (smartAccessFallback != null) {
        if (!identical(_smartAccessRouteProfile?.policy, smartAccessFallback.policy) ||
            _smartAccessRouteProfile?.digest != smartAccessFallback.digest || failed == null ||
            !_isLocalSmartAccessFailure(failed)) throw const ConnectionOperationSuperseded();
      }
      if (smartAccessVpnFallback) {
        final service = _bootstrapper;
        if (service is AppFirstTransportManifestService &&
            (service as AppFirstTransportManifestService).transportManifestEnabled) {
          final current = await _connectWithTransportManifest(failed!, generation,
              smartAccessVpnFallback: true);
          if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
          _update(() {
            _runtimeSnapshot = current;
            _activePhase = current.isCleanlyHealthy ? null : ConnectionPhase.actionRequired;
          });
          if (current.isCleanlyHealthy) {
            _protectedHandoffActive = false;
            _finalizeProvenConnection(current);
          } else {
            terminalCode = current.lastFailureKind ?? 'connect_not_running';
          }
          return;
        }
        if (engine is! RuntimeCandidateProbing) {
          throw const BootstrapFailure('Для восстановления соединения обнови POKROV.',
              code: 'candidate_probe_unavailable');
        }
      }
      // A new Bitrix call can move the relay without changing its candidate ref.
      // Refresh the manually selected route before excluding that candidate.
      final refreshBitrix = confirmedFailure && !pinnedProfileFailed &&
          relayHost(currentRef).isEmpty && whitelistProfile(currentRef) == 'bitrix_hy2' &&
          whitelistProfile(cacheInputs.preferredCandidateRef) == 'bitrix_hy2';
      final failedActivations = <String>{
        if (confirmedFailure && currentRef.isNotEmpty && !refreshBitrix) currentRef,
      };
      var whitelistPin = _androidWhitelistPin(cacheInputs);
      if (confirmedFailure && currentRef == whitelistPin &&
          !pinnedProfileFailed && failed?.hasCoreEgressProbeFailure != true) {
        whitelistPin = '';
      }
      var rolledBackWhitelist = false;
      bool rollbackWhitelistSelection() {
        if (whitelistPin.isEmpty || rolledBackWhitelist ||
            profileRevision != _managedProfileRevision) return false;
        cacheInputs = _connectionCacheInputs(automaticCandidate: true);
        failedActivations.add(whitelistPin);
        rolledBackWhitelist = true;
        return true;
      }
      if (confirmedFailure && currentRef == whitelistPin && !refreshBitrix) rollbackWhitelistSelection();
      if (confirmedFailure && currentRef.isNotEmpty && !refreshBitrix && _candidateNetworkKey != null) {
        _candidateSelector.recordFailure(_candidateNetworkKey!, currentRef,
            failed?.lastFailureKind ?? '');
      }
      var pickedAutomaticBypass = false;
      Future<ManagedProfilePayload?> recoverWithBypass() async {
        final payload = await _prepareAutomaticWhitelist(cacheInputs, generation: generation,
            profileRevision: profileRevision, excludedCandidateRefs: failedActivations,
            failedRelay: confirmedFailure && relayHost(currentRef).isNotEmpty ? currentRef : '');
        if (payload != null) pickedAutomaticBypass = true;
        return payload;
      }
      Future<ManagedProfilePayload?> recoverCached({bool offline = false}) async {
        final migration = _connectionPreferenceMigration;
        if (migration != null) await migration;
        final cacheService = _bootstrapper;
        if (cacheService is! CachedManagedProfileBootstrapper || _tcpFallbackFromRevision.isNotEmpty ||
            !_cachedProfileFallbackGate.canFallback(cachedProfileAvailable: true, inputsVerified: true)) return null;
        final cached = await (cacheService as CachedManagedProfileBootstrapper).loadCachedManagedProfile(
            cacheInputs, preferProven: true,
            runtimeFeatures: _runtimeSnapshot?.availableTransportFeatures ?? const {},
            coreRelease: _runtimeSnapshot?.coreVersion)
            .timeout(const Duration(seconds: 2), onTimeout: () => null);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) throw const ConnectionOperationSuperseded();
        if (cached == null || !_cachedProfileFallbackGate.canFallback(
            cachedProfileAvailable: true, inputsVerified: true)) return null;
        // A cache without a catalog cannot skip a known failed candidate.
        if (confirmedFailure && cached.transportCatalog == null) return null;
        if (offline) await _classifyOfflineFailure(generation);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
            profileRevision != _managedProfileRevision) throw const ConnectionOperationSuperseded();
        final selected = await _resolveCachedCandidateProfile(cacheInputs, cached,
            generation: generation, recoveryCandidateRef: currentRef, excludedCandidateRefs: failedActivations);
        // Preserve the authorized entry and its expiry; probing does not renew it.
        return _prepareManagedProfile(selected, offline: true, ownerGeneration: generation,
            smartAccessVpnFallback: smartAccessVpnFallback);
      }
      for (var activation = 0; activation < 3; activation++) {
      _connectionDiagnostic?.enter(ConnectionDiagnosticStage.profile);
      final refreshBitrixEndpoint = refreshBitrix && activation == 0;
      // On a fresh account the first acknowledged node can supply only one
      // transport. After two failed tunnels, check the live pool once for
      // newly acknowledged alternatives before activating that kind again.
      final refreshLimitedCatalog = activation == 1 && confirmedFailure &&
          failedActivations.length >= 2 && _isWindowsAutoRoute(cacheInputs) &&
          _transportCatalog?.candidates.where((candidate) =>
              candidate.warpMode == null && usesSelectedWhitelistProfile(candidate, ''))
              .map((candidate) => (candidate.network, candidate.protocol)).toSet().length == 1;
      var usedCachedProfile = false;
      ManagedProfilePayload? payload;
      var triedBypass = false;
      final reserve = activation == 0 ? resumeReserve : null;
      if (activation == 0 && verifiedReserve != null) {
        payload = await _prepareManagedProfile(verifiedReserve.profile, offline: true, rebootInputs: rebootInputs,
            ownerGeneration: generation, suppressWarpRuntime: true, confirmReserve: () async {
          final latest = await (engine as RuntimeCandidateProbing).readCandidateNetwork()
              .timeout(_candidateWorkTimeout);
          if (_disposed || !_connectionCoordinator.ownsOperation(generation) ||
              profileRevision != _managedProfileRevision ||
              _runtimeSnapshot?.effectiveProfileDigest != failed?.effectiveProfileDigest ||
              _accessDenialPending || _cachedProfileFallbackGate.authorizationDenied) {
            throw const ConnectionOperationSuperseded();
          }
          if (latest.contextRef != verifiedReserve.network.contextRef ||
              latest.selectionKey != verifiedReserve.network.selectionKey ||
              latest.networkAvailable == false || latest.captivePortal == true) {
            // No handoff has started. The displayed route still belongs to the old tunnel.
            _protectedHandoffActive = false;
            _activePhase = null;
            _pendingNativeRecovery = null;
            _runtimeHeadline = 'Сеть изменилась. VPN продолжает работать.';
            if (_runtimeSnapshot?.isCleanlyHealthy == true) _finalizeProvenConnection(_runtimeSnapshot!);
            throw const ConnectionOperationSuperseded();
          }
        });
        _transportCatalog = verifiedReserve.profile.transportCatalog;
        _candidateRef = verifiedReserve.profile.materialCandidate!.candidateRef;
        _bindResumeNetwork(verifiedReserve.network);
        usedCachedProfile = !verifiedReserve.fresh;
      } else if (reserve != null) {
        if (!reserve.current) throw const ConnectionOperationSuperseded();
        payload = await _prepareManagedProfile(reserve.selected, offline: true, ownerGeneration: generation,
            smartAccessVpnFallback: smartAccessVpnFallback);
        if (!reserve.current) throw const ConnectionOperationSuperseded();
        usedCachedProfile = true;
      } else if (!refreshBitrixEndpoint && !refreshLimitedCatalog && (confirmedFailure || preferCachedProfile)) {
        // A failed manual bypass still leaves the other saved bypass methods available.
        if (rolledBackWhitelist || confirmedFailure && relayHost(currentRef).isNotEmpty &&
            cacheInputs.preferredCandidateRef.isEmpty) {
          triedBypass = true;
          payload = await recoverWithBypass();
        }
        try {
          // Network movement can make the API unreachable. Probe authorized saved
          // material first; only a confirmed failure excludes the current route.
          if (payload == null && !pickedAutomaticBypass) payload = await recoverCached();
        } on BootstrapFailure catch (error) {
          if (error.code != 'candidate_selection_exhausted') rethrow;
        }
        if (payload == null && !triedBypass) {
          triedBypass = true;
          payload = await recoverWithBypass();
        }
        usedCachedProfile = payload != null;
      }
      if (payload == null) {
      try {
        payload = await _resolveManagedProfile(ownerGeneration: generation,
            cacheInputs: cacheInputs,
            smartAccessVpnFallback: smartAccessVpnFallback,
            recoveryCandidateRef: currentRef, excludedCandidateRefs: failedActivations, deadline: _actionTimeout);
        if (_temporaryRoute != null) cacheInputs = _managedProfileCacheInputs;
      } on Object catch (error) {
        if (cacheInputs.temporary != (_temporaryRoute != null)) rethrow;
        if (error is BootstrapFailure && _unavailablePinnedCandidate(error) &&
            rollbackWhitelistSelection()) {
          _connectionDiagnostic?.complete('failed', errorCode: error.operationalErrorCode);
          _connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
          continue;
        }
        if (error is BootstrapFailure && !error.sessionRejected &&
            (error.statusCode == 401 || error.statusCode == 403)) {
          _cachedProfileFallbackGate.markAuthorizationDenied();
        }
        final transient = error is TimeoutException || error is BootstrapFailure && _isTransientProfileFailure(error);
        final tryBypass = !triedBypass && _canUseAutomaticWhitelist(cacheInputs) &&
            _shouldTryAutomaticWhitelist(error);
        if (refreshBitrixEndpoint || smartAccessFallback != null || (!transient && !tryBypass)) rethrow;
        if (transient) {
          try {
            payload = await recoverCached(offline: true);
          } on BootstrapFailure catch (failure) {
            if (failure.code != 'candidate_selection_exhausted' || !tryBypass) rethrow;
          }
        }
        if (payload == null && tryBypass) payload = await recoverWithBypass();
        if (payload == null) rethrow;
        usedCachedProfile = true;
      }
      }
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      if (usedCachedProfile && !_cachedProfileFallbackGate.canFallback(
          cachedProfileAvailable: true, inputsVerified: true)) {
        throw const BootstrapFailure('Доступ не активен. Продли доступ, чтобы подключиться.',
            code: 'managed_profile_access_denied', statusCode: 403);
      }
      final prepared = payload;
      if (smartAccessVpnFallback && (profileRevision != _managedProfileRevision ||
          !setEquals((smartAccessFallback ?? retainedSmartProfile)!.policy.selectedServiceIds,
              _clientExperience.routingPreferences.selectedCatalogServiceIds))) {
        throw const ConnectionOperationSuperseded();
      }
      RuntimeSnapshot current;
      _connectionDiagnostic?.enter(ConnectionDiagnosticStage.core);
      if (reserve != null) {
        if (!retryInitialActivation) await _recordTrafficBeforeReplacement(generation);
        final updated = await reserve.verify(failed: true);
        final latest = await _withRuntimeActionTimeout('resumeSnapshot', _runtimeEngine.snapshot,
            ownerGeneration: generation);
        if (!reserve.current) throw const ConnectionOperationSuperseded();
        if (latest.coreEgressValidated == true && latest.phase == RuntimePhase.running) {
          _protectedHandoffActive = false;
          _update(() {
            _runtimeSnapshot = latest;
            _activePhase = null;
            _runtimeHeadline = null;
          });
          if (_isConnectionProven(latest)) _finalizeProvenConnection(latest);
          _schedulePostConnectHostHealthRefresh(latest);
          return;
        }
        if (updated == null || updated.cacheEntryId != prepared.cacheEntryId ||
            latest.connectionPending || retryInitialActivation && !_runtimeStopConfirmed(latest)) {
          throw const BootstrapFailure('Сеть или доступ изменились. Подключись ещё раз.',
              code: 'managed_profile_superseded', statusCode: 409);
        }
        _transportCatalog = updated.transportCatalog;
        _candidateRef = updated.materialCandidate!.candidateRef;
        _bindResumeNetwork(reserve.network);
      }
      if (retryInitialActivation) {
        // A stopped runtime has no live owner to replace. Stage/connect retains
        // any native transition guard, both on initial failure and recovery.
        current = await _withRuntimeActionTimeout('stageManagedProfile',
            () => _stageManagedProfileWithLeaseBinding(prepared), ownerGeneration: generation);
        if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
        _update(() => _runtimeSnapshot = current);
        if (reserve != null && !reserve.current) throw const ConnectionOperationSuperseded();
        current = await _withRuntimeActionTimeout('connect', _runtimeEngine.connect,
            ownerGeneration: generation);
      } else {
        _protectedHandoffActive = true;
        if (confirmedFailure && !pinnedProfileFailed && _pendingNativeRecovery?.replaced == false) {
          RuntimeSnapshot? recovered;
          try {
            recovered = await _withRuntimeActionTimeout('protectedHandoffSnapshot',
                _runtimeEngine.snapshot, ownerGeneration: generation);
          } on ConnectionOperationSuperseded {
            rethrow;
          } on Object {
            // An unavailable read cannot retire retained protection.
          }
          if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
          // The original tunnel can recover while the alternate is prepared.
          if (recovered != null && _reconcileHealthyNativeRecovery(recovered, beforeReplacement: true)) {
            final proven = recovered;
            _update(() => _runtimeSnapshot = proven);
            _finalizeProvenConnection(proven);
            return;
          }
        }
        if (reserve == null) await _recordTrafficBeforeReplacement(generation);
        try {
          current = await _withRuntimeActionTimeout('replaceManagedProfile',
              () => _stageManagedProfileWithLeaseBinding(prepared, replaceProtected: true), ownerGeneration: generation);
        } on Object {
          try {
            final fresh = await _withRuntimeActionTimeout('protectedHandoffSnapshot',
                _runtimeEngine.snapshot, ownerGeneration: generation);
            if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
              throw const ConnectionOperationSuperseded();
            }
            _update(() => _runtimeSnapshot = fresh);
          } on ConnectionOperationSuperseded {
            rethrow;
          } on Object {
            // An unavailable read cannot retire retained protection.
          }
          rethrow;
        }
      }
      current = await _settleRuntimeTransition(current, ownerGeneration: generation,
          waitForEgressProof: true);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      if (current.hasCoreEgressProbeFailure) {
        _recordDiagnosticEgressFailure(current);
      }
      final fallbackPolicy = _preparedCatalogPolicies[prepared];
      final fallbackDigest = current.effectiveProfileDigest ?? current.stagedProfileDigest;
      _smartAccessRouteProfile = smartAccessVpnFallback && current.isCleanlyHealthy &&
          fallbackPolicy != null && fallbackDigest != null
          ? (policy: fallbackPolicy, digest: fallbackDigest) : null;
      final profileInputsChanged = profileRevision != _managedProfileRevision;
      final restoredAutomaticSelection = rolledBackWhitelist && !profileInputsChanged &&
          _isConnectionProven(current);
      if (!usedCachedProfile && !profileInputsChanged) _cachedProfileFallbackGate.markFreshProfileStaged();
      final tryNext = !profileInputsChanged && activation < 2 && current.hasCoreEgressProbeFailure &&
          _transportCatalog != null && _candidateRef != null;
      final moved = activation == 0 && !profileInputsChanged && current.isCleanlyHealthy &&
          rebootInputs != null && verifiedReserve != null &&
          (current.activeDisplayNodeCode == null || current.activeDisplayNodeCode == prepared.materialCandidate?.nodeCode);
      _update(() {
        if (moved) {
          final country = rebootInputs.preferredCountryCode;
          _temporaryRoute = _RouteAlternative(country, rebootInputs.preferredCandidateRef, _throughCountry(country, country), '');
          cacheInputs = rebootInputs;
        }
        _runtimeSnapshot = current;
        _stagedCacheInputs = prepared.materialCandidate?.usesWhitelistTransport == true &&
                cacheInputs.whitelist.isEmpty
            ? cacheInputs.forWhitelist(prepared.materialCandidate!.profileRef) : cacheInputs;
        _stagedProfileCacheEntryId = prepared.cacheEntryId;
        _stagedNodeCode = _resolvedProfileNodeCode;
        _stagedVariantId = _resolvedProfileVariantId;
        _rememberStagedCandidateVariant(prepared, generation);
        _pendingNativeRecovery = const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform) && !retryInitialActivation &&
                _canBindNativeRecoverySnapshot(current, replaced: true) &&
                _candidateRef != null && prepared.materialCandidate?.candidateRef == _candidateRef
            ? (command: _commandNumber, profileRevision: profileRevision, candidateRef: _candidateRef!,
                failedAt: DateTime.now().toUtc(), replaced: true, snapshot: current) : null;
        _rememberStagedHelper(prepared.warpPolicy);
        _activeHelperPath = _stagedHelperPath;
        if (restoredAutomaticSelection) {
          _clientExperience = _clientExperience.copyWith(preferredCandidateRef: '');
        }
        _managedProfileDirty = profileInputsChanged || !current.isCleanlyHealthy;
        _activePhase = current.isCleanlyHealthy ? null : tryNext ? ConnectionPhase.recovering : ConnectionPhase.actionRequired;
        _runtimeHeadline = current.isCleanlyHealthy
            ? restoredAutomaticSelection
                ? _whitelistRollbackMessage
                : usedCachedProfile ? 'POKROV подключен по сохраненным настройкам. Сервис обновим позже.' : 'POKROV подключен.'
            : tryNext ? 'Проверяем другое защищённое подключение…'
            : 'Не удалось восстановить подключение. Попробуй ещё раз или отключи POKROV.';
      });
      if (restoredAutomaticSelection) {
        _invalidateQuickSettingsProfile();
        _queueClientExperienceWrite();
      }
      if (current.isCleanlyHealthy) {
        _protectedHandoffActive = false;
        _finalizeProvenConnection(current);
        if (moved) _notify('Сервер перезагружается. До отключения VPN вы подключены через ${_temporaryRoute!.target}.');
      }
      if (!tryNext) {
        if (!current.isCleanlyHealthy) {
          terminalCode = current.lastFailureKind ?? 'connect_not_running';
          _handoffIssue = switch (terminalCode) {
            'runtime_busy' || 'network_context_unavailable' || 'profile_identity_mismatch' => terminalCode,
            _ => PokrovConnectionFailureDiagnostic.fromRecovery(current)?.recoveryFailureKind ??
                'connect_not_running',
          };
        }
        return;
      }
      _connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
      failedActivations.add(_candidateRef!);
      if (_candidateRef == whitelistPin) rollbackWhitelistSelection();
      if (_candidateNetworkKey != null) _candidateSelector.recordFailure(
          _candidateNetworkKey!, _candidateRef!, current.lastFailureKind ?? '');
      }
    } on ConnectionOperationSuperseded {
      return;
    } on Object catch (error, stack) {
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      final offlineMessage = error is TimeoutException || error is BootstrapFailure &&
          error.operationalErrorCode != 'API-011' && _isTransientProfileFailure(error)
          ? await _classifyOfflineFailure(generation) : null;
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      terminalCode = error is BootstrapFailure ? error.operationalErrorCode
          : _runtimeSnapshot?.lastFailureKind ?? 'connect_unexpected';
      _handoffIssue = _connectionPlatformFailureCode(error) ?? switch (error) {
        BootstrapFailure() when KnownOperationalErrorCodes.contains(error.operationalErrorCode) => error.operationalErrorCode,
        RoutingCatalogFailure() when const {
          'smart_access_recovery_requires_stopped_runtime', 'smart_access_native_recovery_required',
          'smart_access_stage_revoked', 'smart_access_native_recovery_unsupported',
          'smart_access_restriction_ack_unconfirmed',
        }.contains(error.code) => error.code,
        RoutingCatalogFailure() => 'catalog_unavailable',
        PlatformException(code: 'runtime_busy') || PlatformException(details: 'runtime_busy') => 'runtime_busy',
        PlatformException() when const {
          'protected_handoff_unavailable', 'smart_access_lease_read_unconfirmed',
          'smart_access_restriction_ack_unconfirmed', 'smart_access_restriction_read_unconfirmed',
        }.contains(error.code) => error.code,
        PlatformException() => 'platform_failed',
        TimeoutException() => 'request_timeout',
        _ => 'connect_unexpected',
      };
      _recordProtectionEvent(
        kind: 'connect_unexpected_switch',
        title: 'Не удалось переключить соединение',
        detail: _unexpectedConnectionDiagnostic('settings_apply', error, stack),
        tone: PokrovProtectionEventTone.warning,
      );
      if (_protectedHandoffActive && _appContext.hostPlatform == HostPlatform.windows &&
          error is PlatformException && error.code == 'smart_access_restriction_ack_unconfirmed') {
        _recordProtectionEvent(
          kind: 'restriction_ack_failed',
          title: 'Не удалось подтвердить правила защиты',
          detail: switch (error.details) {
            'service_unavailable' => 'Служба POKROV недоступна.',
            'server_untrusted' => 'Не удалось проверить подлинность службы POKROV.',
            'protocol_incompatible' => 'Приложение не смогло распознать ответ службы POKROV.',
            'runtime_busy' => 'Служба POKROV занята другой операцией.',
            'smart_access_restriction_ack_unavailable' => 'Служба POKROV не может подтвердить правила защиты.',
            'smart_access_restriction_ack_unconfirmed' => 'Модуль подключения не подтвердил правила защиты.',
            'smart_access_restriction_ack_invalid' => 'Служба POKROV отклонила запрос подтверждения правил.',
            'not_ready' => 'Служба POKROV пока не готова подтвердить правила.',
            'command_rejected' => 'Служба POKROV отклонила команду подтверждения.',
            _ => 'Подтверждение от службы POKROV не получено.',
          },
          tone: PokrovProtectionEventTone.error,
        );
      }
      final offer = await _alternativeFor(error);
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) return;
      _update(() {
        _activePhase = ConnectionPhase.actionRequired;
        _routeOffer = offer;
        _runtimeHeadline = _connectionFailureMessage = _routeOffer?.message ?? offlineMessage ?? (error is BootstrapFailure ? _bootstrapFailureMessage(error)
            : 'Не удалось восстановить подключение. Попробуй ещё раз или отключи POKROV.');
      });
    } finally {
      if (terminalCode != null &&
          !_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _finishConnectionDiagnostic('failed',
            errorCode: KnownOperationalErrorCodes.contains(terminalCode)
                ? terminalCode : OperationalFailureMapper.connection(terminalCode));
        await _reportClientLifecycle('failed', errorCode: terminalCode, retryable: true);
        if (!_disposed && _connectionCoordinator.ownsOperation(generation)) {
          _connectionCoordinator.clearAttempt();
        }
      }
      if (ownsAction && !_disposed && _connectionCoordinator.ownsOperation(generation)) {
        _connectionCoordinator.finishAction();
        await _enforceKnownAccessDenial();
        _publish();
      }
      if (completion != null) {
        if (!completion.isCompleted) completion.complete();
        if (identical(_primaryConnectCompletion, completion)) _primaryConnectCompletion = null;
      }
    }
  }

  bool _handleFailedManagedProfile(RuntimeSnapshot failed) {
    if (_isLocalSmartAccessFailure(failed)) return _scheduleCandidateRecovery(failed);
    if (_transportCatalog != null && _candidateRef != null) return _scheduleCandidateRecovery(failed);
    final mustRefreshProfile = _mustRefreshProfileAfterRuntimeFailure(failed);
    final confirmedFailure = failed.hasCoreEgressProbeFailure;
    final failedNodeCode = _stagedNodeCode.trim().toLowerCase();
    final confirmedAutomaticNodeFailure = confirmedFailure &&
        _preferredNodeCode.trim().isEmpty &&
        failedNodeCode.isNotEmpty;
    final failedLabRevision = _stagedTcpFallbackFromRevision;
    final confirmedLabFailure = confirmedFailure &&
        failedLabRevision.isNotEmpty &&
        _tcpFallbackFromRevision.isEmpty;
    final shouldRetryAutomatically =
        (confirmedLabFailure || confirmedAutomaticNodeFailure) &&
            !_automaticFailoverInFlight &&
            _automaticFailoverAttempts < _maxAutomaticFailoverAttempts;
    if (confirmedAutomaticNodeFailure) {
      _quarantineAutomaticNode(failedNodeCode);
    }
    _update(() {
      _runtimeSnapshot = failed;
      if (mustRefreshProfile) {
        _managedProfileDirty = true;
        _stagedNodeCode = '';
        _stagedVariantId = 'direct';
        _stagedTcpFallbackFromRevision = '';
      }
      if (shouldRetryAutomatically && confirmedLabFailure) {
        _tcpFallbackFromRevision = failedLabRevision;
      }
      _runtimeHeadline = shouldRetryAutomatically
          ? confirmedLabFailure
              ? 'Основное подключение не ответило. Пробуем резервное…'
              : 'Не удалось подключиться. Пробуем другой сервер…'
          : failed.message.trim().isEmpty
              ? 'Подключение остановлено. Попробуй ещё раз.'
              : failed.message;
    });
    // Preserve the downloaded/proven cache for a manual offline retry.
    // Automatic failover still requires a newly selected server profile.
    if (mustRefreshProfile) {
      _cachedProfileFallbackGate.markRuntimeFailure();
    }
    if (shouldRetryAutomatically) {
      _recordDiagnosticEgressFailure(failed);
      _connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
      _automaticFailoverAttempts += 1;
      _automaticFailoverInFlight = true;
      unawaited(
        _retryAutomaticLocationAfterEgressFailure(_automaticFailoverGeneration),
      );
    }
    return shouldRetryAutomatically;
  }

  Future<void> _retryAutomaticLocationAfterEgressFailure(
    int ownerGeneration,
  ) async {
    final budget = _currentConnectBudget;
    final retryIndex = (_automaticFailoverAttempts - 1).clamp(0, 1);
    final retryDelay = Duration(
      milliseconds: (250 << retryIndex) + math.Random().nextInt(251),
    );
    await Future<void>.delayed(retryDelay);
    try {
      if (_disposed ||
          ownerGeneration != _automaticFailoverGeneration ||
          (_preferredNodeCode.trim().isNotEmpty &&
              _tcpFallbackFromRevision.isEmpty)) {
        return;
      }
      await _replaceCommand(
          () => _toggleRuntime(reconnectAfterDisconnect: true),
          automatic: true, connectBudget: true, inheritedConnectBudget: budget);
    } finally {
      if (ownerGeneration == _automaticFailoverGeneration) {
        _automaticFailoverInFlight = false;
      }
    }
  }

  BootstrapFailure _missingCandidateNetwork(RuntimeCandidateNetwork network) {
    final noKey = network.selectionKey?.isNotEmpty != true;
    final noContext = network.contextRef?.isNotEmpty != true;
    return BootstrapFailure('Не удалось проверить сеть. Попробуй подключиться ещё раз.',
        code: noKey && noContext ? 'candidate_network_unavailable'
            : noKey ? 'candidate_key_missing' : 'candidate_context_missing');
  }

  String _bootstrapFailureMessage(BootstrapFailure error, {bool preparingProfile = false}) {
    if (error.operationalErrorCode == 'API-011') {
      return 'Сервер ещё не подготовил подключение. Попробуй ещё раз позже.';
    }
    if (!preparingProfile || error.reason != null) return error.message;
    return switch (error.apiFailureKind) {
      'request_timeout' => 'Не удалось вовремя получить настройки VPN. Попробуй подключиться ещё раз.',
      'origin_timeout' => 'Не удалось вовремя связаться с сервисом загрузки настроек VPN. Попробуй ещё раз.',
      'request_socket' || 'request_http' || 'origin_socket' || 'origin_http' =>
        'Не удалось загрузить настройки VPN. Проверь интернет и попробуй ещё раз.',
      'request_tls' || 'origin_tls' =>
        'Не удалось безопасно связаться с сервисом загрузки настроек VPN. Проверь дату и время на устройстве, затем попробуй ещё раз.',
      _ => error.message,
    };
  }

  String _runtimeUnexpectedErrorMessage(Object error) {
    return switch (error) {
      PlatformException(code: 'runtime_busy') when _appContext.hostPlatform == HostPlatform.windows =>
        'Служба POKROV занята. Подожди несколько секунд и подключись снова.',
      PlatformException(code: 'profile_write_failed') =>
        'Не удалось сохранить настройки VPN. Проверь свободное место на системном диске и попробуй снова.',
      PlatformException(code: 'profile_security_failed') =>
        'Windows не удалось ограничить доступ к настройкам VPN. В разделе «Помощь» нажми «Открыть диагностику» и отправь отчёт.',
      PlatformException(code: 'transition_guard_failed') =>
        'POKROV не смог защитить соединение при запуске VPN. В разделе «Помощь» нажми «Открыть диагностику» и отправь отчёт.',
      PlatformException(code: 'profile_identity_failed' || 'profile_identity_mismatch' ||
          'profile_request_invalid' || 'profile_payload_invalid' || 'managed_profile_stage_failed') =>
        'Не удалось подготовить настройки VPN. В разделе «Помощь» нажми «Проверить соединение».',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_probe_failed') =>
        'Не удалось подтвердить выход через VPN.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_probe_unavailable') =>
        'Проверка выхода через VPN недоступна.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_dns_failed') =>
        'Не удалось определить адрес сервера проверки через VPN.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_connect_failed') =>
        'Не удалось соединиться с сервером проверки через VPN.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_tls_failed') =>
        'Не удалось установить защищённое соединение с сервером проверки через VPN.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_tls_timeout') =>
        'Не удалось вовремя установить защищённое соединение с сервером проверки.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_response_timeout') =>
        'Сервер проверки не ответил вовремя после установки соединения.',
      RuntimeBoundConnectFailure(failureKind: 'core_egress_timeout' || 'connect_deadline' || 'deadline_exceeded') =>
        'Проверка подключения не завершилась вовремя.',
      RuntimeBoundConnectFailure(failureKind: 'profile_payload_invalid') =>
        'POKROV отклонил некорректные настройки подключения.',
      TimeoutException() =>
        'POKROV не дождался ответа. Попробуй ещё раз, а если не поможет — напиши в поддержку.',
      _ =>
        'POKROV не смог начать подключение. Попробуй ещё раз, а если не поможет — напиши в поддержку: диагностику можно приложить прямо в чате.',
    };
  }

  Future<void> _reportWarpRuntimeFallback(RuntimeSnapshot snapshot) async {
    final generation = _connectionCoordinator.operationGeneration;
    final service = _warpActionService;
    if (service == null ||
        !_warpRuntimeConsent ||
        !_managedWarpPolicy.canOfferRuntime) {
      return;
    }
    try {
      final failureKind = snapshot.lastFailureKind?.trim() ?? '';
      final diagnosticsSummary = snapshot.hostDiagnosticsSummary?.trim() ?? '';
      final status = await service.reportWarpRuntimeEvent(
        hostPlatform: _appContext.hostPlatform,
        eventName: 'runtime_fallback',
        state: 'fallback',
        reasonCode:
            failureKind.isNotEmpty ? failureKind : 'connect_not_running',
        message: snapshot.message,
        meta: <String, Object?>{
          'phase': snapshot.phase.name,
          'lane': snapshot.lane.name,
          'host_health': snapshot.hostHealth.name,
          'dns_state': snapshot.dnsState.name,
          'uplink_state': snapshot.uplinkState.name,
          if (diagnosticsSummary.isNotEmpty)
            'host_diagnostics_summary': diagnosticsSummary,
        },
      );
      if (_disposed || !_connectionCoordinator.ownsOperation(generation)) {
        return;
      }
      final nextPolicy = status.applyTo(_managedWarpPolicy).copyWith(
            // Telemetry is advisory: it may refresh runtime availability, but
            // it never owns a person's enable/revoke decision.
            userConsented: _warpRuntimeConsent,
          );
      _update(() {
        _managedWarpPolicy = nextPolicy;
      });
    } on BootstrapFailure {
      // Runtime fallback telemetry must never block the user's connect flow.
    }
  }

  Future<RuntimeSnapshot> _settleRuntimeTransition(
    RuntimeSnapshot snapshot, {
    int? ownerGeneration,
    bool waitForEgressProof = false,
    bool boundAndroidQa = false,
    _ResumeReserve? resumeReserve,
  }) async {
    final engine = _runtimeEngine;
    final RuntimeConnectCancellation? cancellation =
        engine is RuntimeConnectCancellation
            ? engine as RuntimeConnectCancellation
            : null;
    final requestId = cancellation?.connectRequestForSnapshot(snapshot);
    try {
      return await _settleOwnedRuntimeTransition(snapshot,
          ownerGeneration: ownerGeneration,
          requestId: requestId,
          waitForEgressProof: waitForEgressProof,
          boundAndroidQa: boundAndroidQa,
          resumeReserve: resumeReserve,
          deadline: requestId == null
              ? null
              : _withinConnectBudget(snapshot.connectionPending || waitForEgressProof
                  ? _nativeConnectSettlementTimeout : const Duration(milliseconds: 4500)));
    } on Object catch (error) {
      if (error is TimeoutException || error is ConnectionOperationSuperseded) {
        await _cancelOwnedConnect(cancellation, requestId);
      }
      rethrow;
    }
  }

  Future<RuntimeSnapshot> _settleOwnedRuntimeTransition(
    RuntimeSnapshot snapshot, {
    required String? requestId,
    required bool boundAndroidQa,
    int? ownerGeneration,
    Duration? deadline,
    _ResumeReserve? resumeReserve,
    bool waitForEgressProof = false,
  }) async {
    final generation =
        ownerGeneration ?? _connectionCoordinator.operationGeneration;
    if (!_connectionCoordinator.ownsOperation(generation)) {
      throw const ConnectionOperationSuperseded();
    }
    if (boundAndroidQa && (requestId == null || _runtimeEngine is! RuntimeConnectProgress)) {
      throw const RoutingCatalogFailure('smart_access_qa_connect_unsupported');
    }
    bool proofPending(RuntimeSnapshot value) => waitForEgressProof &&
        (value.connectionPending ||
            value.phase == RuntimePhase.running && value.isCoreEgressValidationPending);
    if (snapshot.phase == RuntimePhase.running && !proofPending(snapshot) ||
        !snapshot.supportsLiveConnect ||
        _isTerminalConnectSnapshot(snapshot)) {
      return snapshot;
    }

    var current = snapshot;
    // Android returns from MethodChannel before its notification and VPN
    // consent sheets complete. Keep reading the host-owned pending state rather
    // than relying on a localized status message or a lifecycle resume.
    final maxAttempts = current.connectionPending || proofPending(current) ? 180 : 10;
    final elapsed = Stopwatch()..start();
    for (var attempt = 0; attempt < maxAttempts; attempt += 1) {
      final remaining = deadline == null ? null : deadline - elapsed.elapsed;
      if (remaining != null && remaining <= Duration.zero) break;
      final delay = remaining != null && remaining < const Duration(milliseconds: 450)
          ? remaining : const Duration(milliseconds: 450);
      if (resumeReserve == null) {
        await Future<void>.delayed(delay);
      } else {
        await resumeReserve.waitForSnapshot(delay);
      }
      final snapshotBudget =
          deadline == null ? null : deadline - elapsed.elapsed;
      if (snapshotBudget != null && snapshotBudget <= Duration.zero) break;
      final pending = _withRuntimeActionTimeout(
        'settleSnapshot',
        boundAndroidQa
            ? () => (_runtimeEngine as RuntimeConnectProgress).snapshotForConnectRequest(requestId!)
            : _runtimeEngine.snapshot,
        ownerGeneration: generation,
      );
      current = await (snapshotBudget == null
          ? pending
          : pending.timeout(snapshotBudget));
      if (!_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (_disposed) {
        return current;
      }
      _update(() {
        _runtimeSnapshot = current;
        _runtimeHeadline = null;
      });
      if (resumeReserve != null) await resumeReserve.observePermission(current);
      if (current.phase == RuntimePhase.running && !proofPending(current)) {
        return current;
      }
      if (resumeReserve?.due == true || _isTerminalConnectSnapshot(current) ||
          !current.connectionPending && !proofPending(current)) {
        return current;
      }
    }
    if (current.connectionPending || proofPending(current)) {
      throw TimeoutException('runtime connection did not settle');
    }
    return current;
  }

  bool _runtimeStopConfirmed(RuntimeSnapshot snapshot) =>
      snapshot.phase != RuntimePhase.running &&
      snapshot.phase != RuntimePhase.artifactMissing &&
      !snapshot.protectionRetained &&
      !snapshot.connectionPending &&
      snapshot.supportsLiveConnect;

  Future<RuntimeSnapshot> _settleRuntimeDisconnectTransition(
    RuntimeSnapshot snapshot, {
    int? ownerGeneration,
  }) async {
    final generation =
        ownerGeneration ?? _connectionCoordinator.operationGeneration;
    if (!_connectionCoordinator.ownsOperation(generation)) {
      throw const ConnectionOperationSuperseded();
    }
    if (snapshot.phase != RuntimePhase.running && !snapshot.connectionPending) {
      return snapshot;
    }

    var current = snapshot;
    for (var attempt = 0; attempt < 15; attempt += 1) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      current = await _withRuntimeActionTimeout(
        'disconnectSnapshot',
        _runtimeEngine.snapshot,
        ownerGeneration: generation,
      );
      if (!_connectionCoordinator.ownsOperation(generation)) {
        throw const ConnectionOperationSuperseded();
      }
      if (_disposed) {
        return current;
      }
      _update(() {
        _runtimeSnapshot = current;
        _runtimeHeadline = null;
      });
      if (current.phase != RuntimePhase.running && !current.connectionPending) {
        return current;
      }
    }
    return current;
  }

  bool _isTerminalConnectSnapshot(RuntimeSnapshot snapshot) =>
      !snapshot.connectionPending &&
      snapshot.lastFailureKind != null &&
      snapshot.lastFailureKind != 'notification_permission_denied';

  bool _canPrimaryConnect(RuntimeSnapshot? snapshot) {
    if (snapshot == null) {
      return false;
    }
    if (snapshot.phase == RuntimePhase.running) {
      return true;
    }
    if (_warpPolicyBusy && !_connectionCoordinator.actionInFlight) {
      return false;
    }
    if (!snapshot.supportsLiveConnect) {
      return false;
    }
    return snapshot.phase != RuntimePhase.artifactMissing;
  }

  void _promoteStagedLocationAfterFreshConnect() {
    if (materialCandidate?.warpMode == 'warp_over_proxy' ||
        materialCandidate?.warpMode == 'warp_direct') {
      _update(() {
        _activeNodeCode = '';
        _activeVariantId = 'direct';
      });
      return;
    }
    final staged = _stagedNodeCode.trim().toLowerCase();
    final stagedVariant =
        normalizeClientLocationVariantId(_stagedVariantId) ?? 'direct';
    // A profile staged for a preceding failed connect is still fresh. Promote
    // it only once its later reconnect is confirmed running.
    if (staged.isEmpty ||
        (staged == _activeNodeCode && stagedVariant == _activeVariantId)) {
      return;
    }
    _update(() {
      _activeNodeCode = staged;
      _activeVariantId = stagedVariant;
    });
  }

  void selectRouteMode(RouteMode mode) {
    // Same selection tick as the theme and location picks — one class of
    // interaction, one haptic.
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    _update(() {
      _selectedRouteMode = mode;
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _clientExperience = _clientExperience.copyWith(
        firstRouteScopeConfirmed: true,
        firstRouteScopeMode: mode,
      );
    });
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
    if (wasConnected && !_selectedAppsRouteNeedsSelection) {
      unawaited(
        _reconnectAfterManagedProfileChange(
          progressMessage: 'Применяем новый режим маршрутизации…',
          successMessage: 'Режим маршрутизации применён.',
        ),
      );
    }
  }

  void setRoutingPreferences(PokrovRoutingPreferences preferences) {
    _update(() {
      _clientExperience = _clientExperience.copyWith(
        routingPreferences: preferences,
      );
      _startAndroidNetworkPolicyObservation();
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _runtimeHeadline =
          'Правила сохранены. Применим при следующем подключении.';
    });
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
  }

  Future<bool> applyRoutingPreferences(PokrovRoutingPreferences preferences) async {
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    if (!wasConnected) {
      if (_runtimeBusy) {
        _update(() {
          _runtimeHeadline = 'Настройки сохранены. Повтори применение после текущего действия.';
        });
        return false;
      }
      _update(() {
        _runtimeHeadline =
            'Правила сохранены. Они применятся при следующем подключении.';
      });
      _notify(
        'Правила сохранены. Подключи POKROV, чтобы применить.',
        tone: PokrovSnackTone.success,
      );
      return true;
    }
    return _applyRoutingPreferencesToRunningTunnel(preferences);
  }

  Future<bool> _applyRoutingPreferencesToRunningTunnel(
    PokrovRoutingPreferences preferences,
  ) async {
    if (preferences.pauseOnTrustedWifi) {
      if (!await _pauseRunningTunnelOnTrustedWifi()) return false;
    }
    if (_disposed) {
      return false;
    }
    if (_runtimeSnapshot?.phase != RuntimePhase.running) {
      return true;
    }
    return _reconnectAfterManagedProfileChange(
      progressMessage: 'Применяем правила подключения…',
      successMessage: 'Правила подключения применены.',
    );
  }

  Future<void> _saveConnectionPreference(PokrovClientExperienceState next) async {
    _clearRouteAlternative();
    final previousBinding = _managedProfileCacheInputs.binding('', '');
    final countryChanged = next.preferredCountryCode != _clientExperience.preferredCountryCode;
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    var changed = false;
    _update(() {
      _clientExperience = next;
      _preferredNodeCode = next.preferredNodeCode;
      _preferredVariantId = next.preferredVariantId;
      changed = previousBinding != _managedProfileCacheInputs.binding('', '');
      if (changed) {
        _cancelAutomaticFailover();
        if (countryChanged && !wasConnected) _transportCatalog = null;
        _stagedNodeCode = '';
        _stagedVariantId = 'direct';
        _managedProfileDirty = true;
        _cachedProfileFallbackGate.markUserChange();
      }
    });
    _queueClientExperienceWrite();
    if (!changed) return;
    _invalidateQuickSettingsProfile();
    if (wasConnected) {
      await _reconnectAfterManagedProfileChange(
        progressMessage: 'Применяем выбор подключения…',
        successMessage: 'Выбор подключения применён.',
        requestedCandidateRef: pinnedCandidatePreference(next.preferredCandidateRef),
      );
    } else if (countryChanged) {
      unawaited(refreshTransportCatalog(force: true));
    }
  }

  Future<void> setInterfaceMode(PokrovInterfaceMode mode) async {
    if (_nodePreferenceBusy || mode == _clientExperience.interfaceMode) return;
    var country = _clientExperience.preferredCountryCode;
    if (mode == PokrovInterfaceMode.simple) {
      for (final candidate in _transportCatalog?.candidates ?? const <domain.TransportCandidate>[]) {
        if (candidate.warpMode != 'warp_direct' &&
            (candidate.candidateRef == _clientExperience.preferredCandidateRef ||
            _preferredNodeCode.isNotEmpty && candidate.nodeCode == _preferredNodeCode)) {
          country = candidate.nodeCountryCode(_transportCatalog!.candidates);
          break;
        }
      }
    }
    await _saveConnectionPreference(_clientExperience.copyWith(
      interfaceMode: mode, preferredCountryCode: country,
      preferredNodeCode: mode == PokrovInterfaceMode.simple ? '' : _preferredNodeCode,
      preferredVariantId: mode == PokrovInterfaceMode.simple ? 'direct' : _preferredVariantId,
      preferredCandidateRef: mode == PokrovInterfaceMode.simple ? '' : _clientExperience.preferredCandidateRef,
    ));
  }

  Future<void> setPreferredCountry(String value) async {
    final country = value.trim().toUpperCase();
    if (_nodePreferenceBusy || !RegExp(r'^[A-Z]{2}$').hasMatch(country)) return;
    await _saveConnectionPreference(_clientExperience.copyWith(
      preferredCountryCode: country, preferredNodeCode: '',
      preferredVariantId: 'direct', preferredCandidateRef: '',
    ));
  }

  Future<void> setAutoWhitelistEnabled(bool enabled) async {
    if (_runtimeBusy || _nodePreferenceBusy || enabled == _clientExperience.autoWhitelistEnabled) return;
    final clearManual = !enabled && whitelistProfile(_clientExperience.preferredCandidateRef).isNotEmpty;
    await _saveConnectionPreference(_clientExperience.copyWith(
      autoWhitelistEnabled: enabled,
      preferredCandidateRef: clearManual ? '' : null,
    ));
  }

  Future<void> setPreferredCandidate(String value, {bool enableManual = false, bool fromPicker = false}) async {
    final candidateRef = value.trim();
    if (_nodePreferenceBusy ||
        (!enableManual && !fromPicker && _clientExperience.interfaceMode != PokrovInterfaceMode.advanced)) return;
    if (candidateRef.isEmpty && enableManual) {
      final clearManual = whitelistProfile(_clientExperience.preferredCandidateRef).isNotEmpty;
      await _saveConnectionPreference(_clientExperience.copyWith(
          preferredCandidateRef: clearManual ? '' : null, autoWhitelistEnabled: true));
      return;
    }
    final profile = whitelistProfile(candidateRef);
    if (profile.isNotEmpty && !enableManual) return;
    final automatic = isAutomaticWhitelistPreference(candidateRef);
    final catalog = fromPicker ? locationTransportCatalog : _transportCatalog;
    final candidates = enableManual ? whitelistCandidates : catalog?.candidates ?? const [];
    if (!candidates.any((candidate) => automatic
        ? candidate.profileRef == profile : candidate.candidateRef == candidateRef)) return;
    await _saveConnectionPreference(_clientExperience.copyWith(
      interfaceMode: PokrovInterfaceMode.advanced,
      preferredCountryCode: '', preferredNodeCode: '',
      preferredVariantId: 'direct', preferredCandidateRef: candidateRef,
      autoWhitelistEnabled: enableManual ? true : null,
    ));
  }

  Future<void> setPreferredLocation(
    String nodeCode,
    String variantId, {
    bool reconnect = true,
    bool? withWarp,
  }) async {
    final smartConnect = _smartConnectProfile;
    final normalized = nodeCode.trim().toLowerCase();
    final normalizedVariant = normalizeClientLocationVariantId(variantId);
    final catalogCity = _locationsCatalog?.cityForNode(normalized);
    final knownCatalogCode = catalogCity != null;
    final catalogConfirmsVariant = catalogCity == null
        ? normalizedVariant == 'direct'
        : normalizedVariant != null && catalogCity.supportsVariant(normalizedVariant);
    if (normalized.isEmpty ||
        normalizedVariant == null ||
        !catalogConfirmsVariant ||
        _nodePreferenceBusy ||
        (smartConnect == null && !knownCatalogCode)) {
      return;
    }
    if (normalizedVariant != 'direct' &&
        (withWarp ?? _warpRuntimeConsent) &&
        _managedWarpPolicy.canOfferRuntime) {
      const message =
          'WARP пока нельзя использовать с вариантом «Через мост». Выключи WARP или выбери «Обычный».';
      _update(() {
        _runtimeHeadline = message;
      });
      _notify(message, tone: PokrovSnackTone.danger);
      return;
    }

    _cancelAutomaticFailover();
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    final previousPreferredNodeCode = _preferredNodeCode;
    final previousPreferredVariantId = _preferredVariantId;
    final previousStagedNodeCode = _stagedNodeCode;
    final previousStagedVariantId = _stagedVariantId;
    final previousManagedProfileDirty = _managedProfileDirty;
    final previousHeadline = _runtimeHeadline;
    final experienceAtRequest = _clientExperience;
    final owner = _settingsOwner;
    _update(() {
      _nodePreferenceBusy = true;
    });
    try {
      var confirmed = normalized;
      final service = _nodePreferenceService;
      if (service != null && smartConnect != null) {
        final locations = _locationsCatalog;
        // Ordinary node eligibility follows the locations policy, not the
        // transport of the last candidate (which can be a legacy lab alias).
        final preference = _transportCatalog != null && knownCatalogCode && locations != null &&
                locations.transportProfile.trim().isNotEmpty && locations.profileRevision.trim().isNotEmpty
            ? SmartConnectProfile(
                eligible: smartConnect.eligible, fallbackRequired: smartConnect.fallbackRequired,
                shortlistReason: smartConnect.shortlistReason, shortlistLimit: smartConnect.shortlistLimit,
                shortlistRevision: smartConnect.shortlistRevision,
                transportProfile: locations.transportProfile, profileRevision: locations.profileRevision,
                fallbackOrder: smartConnect.fallbackOrder, shortlist: smartConnect.shortlist,
                stickiness: smartConnect.stickiness)
            : smartConnect;
        final result = await service.setPreferredSmartConnectNode(
          hostPlatform: _appContext.hostPlatform,
          smartConnect: preference,
          nodeCode: normalized,
        );
        if (_disposed) {
          return;
        }
        confirmed = result.preferredNodeCode.trim().toLowerCase();
        if (confirmed.isEmpty) {
          throw const BootstrapFailure('Не удалось подтвердить выбор сервера.');
        }
      }
      if (_disposed) {
        return;
      }
      if (owner != _settingsOwner) return;
      final confirmedVariant =
          confirmed == normalized ? normalizedVariant : 'direct';
      final recentCodes = <String>[
        confirmed,
        ..._clientExperience.recentNodeCodes.where((item) => item != confirmed),
      ].take(12).toList(growable: false);
      _update(() {
        _clearRouteAlternative();
        _preferredNodeCode = confirmed;
        _preferredVariantId = confirmedVariant;
        _stagedNodeCode = '';
        _stagedVariantId = 'direct';
        _managedProfileDirty = true;
        _cachedProfileFallbackGate.markUserChange();
        _runtimeHeadline = wasConnected
            ? 'Переключаем сервер…'
            : 'Сервер выбран. Он будет использован при подключении.';
        _clientExperience = _clientExperience.copyWith(
          recentNodeCodes: recentCodes,
          interfaceMode: PokrovInterfaceMode.advanced,
          preferredCountryCode: '',
          preferredCandidateRef: '',
          preferredNodeCode: confirmed,
          preferredVariantId: confirmedVariant,
        );
      });
      _invalidateQuickSettingsProfile();
      _queueClientExperienceWrite();
      if (!reconnect) return;
      if (wasConnected) {
        await _reconnectAfterManagedProfileChange(
          progressMessage: 'Меняем сервер…',
          successMessage: 'Сервер изменён.',
        );
      } else {
        _notify(
          'Сервер выбран. Нажми «Подключить», чтобы включить VPN.',
          tone: PokrovSnackTone.success,
        );
      }
    } on BootstrapFailure catch (error) {
      if (_disposed) {
        return;
      }
      _update(() {
        _preferredNodeCode = identical(_clientExperience, experienceAtRequest)
            ? previousPreferredNodeCode
            : _clientExperience.preferredNodeCode;
        _preferredVariantId = identical(_clientExperience, experienceAtRequest)
            ? previousPreferredVariantId
            : _clientExperience.preferredVariantId;
        _stagedNodeCode = previousStagedNodeCode;
        _stagedVariantId = previousStagedVariantId;
        _managedProfileDirty = previousManagedProfileDirty;
        _runtimeHeadline = previousHeadline;
      });
      _notify(error.message, tone: PokrovSnackTone.danger);
    } on Object {
      if (_disposed) {
        return;
      }
      _update(() {
        _preferredNodeCode = identical(_clientExperience, experienceAtRequest)
            ? previousPreferredNodeCode
            : _clientExperience.preferredNodeCode;
        _preferredVariantId = identical(_clientExperience, experienceAtRequest)
            ? previousPreferredVariantId
            : _clientExperience.preferredVariantId;
        _stagedNodeCode = previousStagedNodeCode;
        _stagedVariantId = previousStagedVariantId;
        _managedProfileDirty = previousManagedProfileDirty;
        _runtimeHeadline = previousHeadline;
      });
      _notify(
        'Не удалось сохранить выбор сервера. Проверь подключение и попробуй ещё раз.',
        tone: PokrovSnackTone.danger,
      );
    } finally {
      if (!_disposed) {
        _update(() {
          _nodePreferenceBusy = false;
        });
      }
    }
  }

  void addSelectedAppId(String value) => addSelectedAppIds([value]);

  bool addSelectedAppIds(Iterable<String> values) {
    final newIds = values
        .map((value) => normalizePokrovSelectedAppIdentifier(
              value,
              hostPlatform: _appContext.hostPlatform,
            ))
        .whereType<String>()
        .toSet()
        .difference(_selectedAppIds.toSet());
    if (newIds.isEmpty) return false;
    if (_selectedAppIds.length + newIds.length > 128) {
      _update(() {
        _runtimeHeadline =
            'Можно выбрать не больше 128 приложений. Удали одно, чтобы добавить другое.';
      });
      _notify(
        'Можно выбрать не больше 128 приложений. Удали одно, чтобы добавить другое.',
        tone: PokrovSnackTone.danger,
      );
      return false;
    }
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    final useSelectedApps = _selectedRouteMode != RouteMode.excludedApps &&
        _appContext.runtimeProfile.supportedRouteModes.contains(RouteMode.selectedApps);
    _update(() {
      _selectedAppIds.addAll(newIds);
      if (useSelectedApps) {
        _selectedRouteMode = RouteMode.selectedApps;
      }
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _clientExperience = _clientExperience.copyWith(
        selectedAppIds: List<String>.unmodifiable(_selectedAppIds),
        catalogVerifiedRuPreset: false,
        firstRouteScopeConfirmed: useSelectedApps ? true : null,
        firstRouteScopeMode: useSelectedApps ? RouteMode.selectedApps : null,
      );
    });
    _recordAndroidSelectedAppCount();
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
    if (wasConnected && !_selectedAppsRouteNeedsSelection) {
      unawaited(
        _reconnectAfterManagedProfileChange(
          progressMessage: 'Применяем список приложений…',
          successMessage: 'Список приложений применён.',
        ),
      );
    }
    return true;
  }

  void applyRuAppPreset(
      RouteMode mode, List<String> appIds, bool verifiedCatalog) {
    if (mode != RouteMode.selectedApps && mode != RouteMode.excludedApps) {
      return;
    }
    if (!_appContext.runtimeProfile.supportedRouteModes.contains(mode)) {
      return;
    }
    final normalized = appIds
        .map(
          (value) => normalizePokrovSelectedAppIdentifier(
            value,
            hostPlatform: _appContext.hostPlatform,
          ),
        )
        .whereType<String>()
        .toSet()
        .toList(growable: false);
    if (normalized.length > 128) {
      _notify('Выбери не больше 128 приложений вручную.',
          tone: PokrovSnackTone.danger);
      return;
    }
    if (normalized.isEmpty) {
      _notify(
        'На устройстве не найдено приложений из RU-каталога.',
        tone: PokrovSnackTone.danger,
      );
      return;
    }
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    _update(() {
      _selectedRouteMode = mode;
      _selectedAppIds
        ..clear()
        ..addAll(normalized);
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _clientExperience = _clientExperience.copyWith(
        selectedAppIds: List<String>.unmodifiable(_selectedAppIds),
        catalogVerifiedRuPreset: verifiedCatalog,
        firstRouteScopeConfirmed: true,
        firstRouteScopeMode: mode,
      );
      _runtimeHeadline = mode == RouteMode.excludedApps
          ? 'RU-приложения пойдут напрямую, остальные — через VPN.'
          : 'Только выбранные RU-приложения пойдут через VPN.';
    });
    _recordAndroidSelectedAppCount();
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
    if (wasConnected) {
      unawaited(
        _reconnectAfterManagedProfileChange(
          progressMessage: 'Применяем RU-пресет…',
          successMessage: 'RU-пресет применён.',
        ),
      );
    } else {
      _notify(
        'RU-пресет сохранён. Подключи POKROV.',
        tone: PokrovSnackTone.success,
      );
    }
  }

  Future<void> setAutomaticLocation() async {
    if (_nodePreferenceBusy || (_preferredNodeCode.trim().isEmpty &&
        _clientExperience.preferredCountryCode.isEmpty && _clientExperience.preferredCandidateRef.isEmpty)) {
      return;
    }

    _cancelAutomaticFailover();
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    _update(() {
      _clearRouteAlternative();
      if (!wasConnected) _transportCatalog = null;
      _preferredNodeCode = '';
      _preferredVariantId = 'direct';
      _stagedNodeCode = '';
      _stagedVariantId = 'direct';
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _runtimeHeadline = wasConnected
          ? 'Подбираем страну и сервер…'
          : 'Автоматический выбор включен. Подключи POKROV, чтобы применить.';
      _clientExperience = _clientExperience.copyWith(
        preferredNodeCode: '',
        preferredVariantId: 'direct',
        preferredCountryCode: '',
        preferredCandidateRef: '',
      );
    });
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
    if (wasConnected) {
      await _reconnectAfterManagedProfileChange(
        progressMessage: 'Включаем автоматический выбор…',
        successMessage: 'Автоматический выбор применён.',
      );
    } else {
      unawaited(refreshTransportCatalog(force: true));
      _notify(
        'Автоматический выбор включен. Подключи POKROV.',
        tone: PokrovSnackTone.success,
      );
    }
  }

  void removeSelectedAppId(String value) {
    final wasConnected = _runtimeSnapshot?.phase == RuntimePhase.running;
    _update(() {
      _selectedAppIds.remove(value);
      _managedProfileDirty = true;
      _cachedProfileFallbackGate.markUserChange();
      _clientExperience = _clientExperience.copyWith(
        selectedAppIds: List<String>.unmodifiable(_selectedAppIds),
        catalogVerifiedRuPreset: false,
      );
    });
    _recordAndroidSelectedAppCount();
    _invalidateQuickSettingsProfile();
    _queueClientExperienceWrite();
    if (wasConnected && !_selectedAppsRouteNeedsSelection) {
      unawaited(
        _reconnectAfterManagedProfileChange(
          progressMessage: 'Применяем список приложений…',
          successMessage: 'Список приложений применён.',
        ),
      );
    }
  }

  void _recordAndroidSelectedAppCount() {
    _observability?.recordAndroidRoutingAppCount(_selectedAppIds.length);
  }

}
