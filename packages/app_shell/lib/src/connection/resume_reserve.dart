part of pokrov_app_shell;

/// One resumed start owns the clock and the native connection. A probe can
/// wake that owner, but it never stages a profile or starts a second tunnel.
class _ResumeReserve {
  _ResumeReserve(this.owner, this.inputs, this.primary, this.generation,
      this.revision, this.network, this.refresh) {
    _arm(Duration.zero);
    unawaited(owner._connectionCoordinator.whenOperationEnds(generation).then((_) => close()));
    if (inputs.hostPlatform == HostPlatform.windows) unawaited(_probe());
  }

  final ConnectionManager owner;
  final ManagedProfileCacheInputs inputs;
  final ManagedProfilePayload primary;
  final int generation;
  final int revision;
  RuntimeCandidateNetwork network;
  final Future<bool> refresh;
  final _stop = Completer<void>();
  late Timer _timer;
  bool _elapsed = false;
  bool _waitingForPermission = false;
  ManagedProfilePayload? _winner;
  var _ready = Completer<void>();
  Future<void> get ready => _ready.future;
  bool get due => _ready.isCompleted;
  CachedManagedProfileBootstrapper get _cache => owner._bootstrapper as CachedManagedProfileBootstrapper;
  RuntimeCandidateProbing get _engine => owner._runtimeEngine as RuntimeCandidateProbing;

  bool get current => !_stop.isCompleted && !owner._disposed &&
      owner._connectionCoordinator.ownsOperation(generation) && revision == owner._managedProfileRevision &&
      !owner._accessDenialPending && !owner._cachedProfileFallbackGate.authorizationDenied;

  void close() {
    _timer.cancel();
    if (!_stop.isCompleted) _stop.complete();
  }

  void _arm(Duration elapsed) {
    _timer = Timer(const Duration(seconds: 5) - elapsed, () {
      _elapsed = true;
      _signal();
    });
  }

  Future<void> observePermission(RuntimeSnapshot snapshot) async {
    if (!_waitingForPermission || snapshot.vpnPermissionPending || !current ||
        !snapshot.connectionPending && snapshot.phase != RuntimePhase.running) return;
    _waitingForPermission = false;
    _arm(Duration(milliseconds: (snapshot.startAfterPermissionAgeMs ?? 0).clamp(0, 5000)));
    RuntimeCandidateNetwork latest;
    try {
      latest = await _engine.readCandidateNetwork().timeout(owner._candidateWorkTimeout);
    } on Object {
      // The service may already have the tunnel. A missing network identity
      // cannot authorize a probe or bind a success to the pre-dialog network.
      latest = const RuntimeCandidateNetwork();
    }
    if (!current) return;
    if (!_usable(latest)) {
      owner._candidatePhysicalNetwork = null;
      owner._candidateNetworkKey = null;
      owner._candidateOfflineNetworkKey = null;
      return;
    }
    network = latest;
    owner._bindResumeNetwork(latest);
    if (snapshot.coreEgressValidated != true) unawaited(_probe());
  }

  void _signal() {
    if (current && _winner != null && _elapsed && !due) _ready.complete();
  }

  bool _sameNetwork(RuntimeCandidateNetwork value) =>
      value.contextRef == network.contextRef && value.selectionKey == network.selectionKey;

  bool _usable(RuntimeCandidateNetwork value) =>
      value.contextRef?.isNotEmpty == true && value.selectionKey?.isNotEmpty == true &&
      value.networkAvailable != false && value.captivePortal != true;

  Future<void> _probe() async {
    try {
      final selected = primary.materialCandidate!;
      if (selected.warpMode != null || selected.usesWhitelistTransport ||
          inputs.preferredCandidateRef.isNotEmpty || !_usable(network)) return;
      final tried = <String, String>{};
      for (var pass = 0; current && pass < 2; pass++) {
        if (pass == 1 && !await Future.any([refresh, _stop.future.then((_) => false)])) return;
        if (!current) return;
        final catalog = (pass == 0 ? primary.transportCatalog : owner._transportCatalog);
        if (catalog == null) return;
        final excluded = owner._activeAutomaticNodeExclusions();
        final refs = catalog.candidates.where((candidate) =>
            candidate.candidateRef != selected.candidateRef && candidate.warpMode == null &&
            !candidate.usesWhitelistTransport && (network.ipv6Available != false || candidate.family != 'ipv6') &&
            (inputs.preferredCountryCode.isEmpty ||
                candidate.nodeCountryCode(catalog.candidates) == inputs.preferredCountryCode) &&
            (inputs.preferredNodeCode.isEmpty
                ? !excluded.contains(candidate.nodeCode) : candidate.nodeCode == inputs.preferredNodeCode))
            .map((candidate) => candidate.candidateRef).toSet();
        final profiles = refs.isEmpty ? const <String, ManagedProfilePayload>{} :
            await _cache.loadCachedManagedCandidateProfiles(inputs, candidateRefs: refs,
                runtimeFeatures: owner._runtimeSnapshot?.availableTransportFeatures,
                coreRelease: owner._runtimeSnapshot?.coreVersion);
        if (!current) return;
        final alternatives = SmartConnectCandidateSelector.cacheAlternatives(selected,
            catalog.candidates.where((c) => profiles.containsKey(c.candidateRef)),
            countryOnly: inputs.preferredCountryCode.isNotEmpty, catalog: catalog);
        for (final candidate in alternatives) {
          final payload = profiles[candidate.candidateRef]!;
          if (payload.cacheEntryId.isEmpty || tried[candidate.candidateRef] == payload.configPayload) continue;
          tried[candidate.candidateRef] = payload.configPayload;
          final result = await owner._probeManagedCandidate(_engine,
              payload.copyWith(warpPolicy: payload.warpPolicy.withUserConsent(false)),
              context: network.contextRef!, cancelled: _stop.future,
              timeout: const Duration(seconds: 8), generation: generation,
              requireCurrent: () {
                if (!current) throw const ConnectionOperationSuperseded();
              });
          if (!current) return;
          owner._recordCandidateProbe(candidate, result.success
              ? SmartConnectCandidateProbeResult.success(payload, duration: result.duration, probeStage: result.probeStage)
              : SmartConnectCandidateProbeResult.failure(result.failureKind, duration: result.duration,
                  probeStage: result.probeStage, probeError: result.probeError),
              candidateVariant: owner._materialBridgeVariant(payload));
          if (result.failureKind == 'network_changed') {
            final latest = await _engine.readCandidateNetwork();
            if (current && _usable(latest) && !_sameNetwork(latest)) _restart(latest);
            return;
          }
          if (result.success) {
            _winner = payload;
            _signal();
            return;
          }
        }
      }
    } on Object {
      // The primary still owns its ordinary settle and recovery path.
    }
  }

  void _restart(RuntimeCandidateNetwork latest) {
    network = latest;
    _winner = null;
    if (due) _ready = Completer<void>();
    unawaited(_probe());
  }

  Future<ManagedProfilePayload?> verify({bool failed = false}) async {
    final winner = _winner;
    if (!current || winner == null || !failed && !due) return null;
    try {
      final proven = await _cache.loadCachedManagedProfile(inputs, preferProven: true,
          runtimeFeatures: owner._runtimeSnapshot?.availableTransportFeatures,
          coreRelease: owner._runtimeSnapshot?.coreVersion);
      if (!current || proven == null || proven.cacheEntryId != primary.cacheEntryId ||
          !owner._canResumeProven(inputs, proven)) return null;
      final refreshed = await _cache.loadCachedManagedProfile(inputs,
          selectedCandidateRef: winner.materialCandidate!.candidateRef,
          runtimeFeatures: owner._runtimeSnapshot?.availableTransportFeatures,
          coreRelease: owner._runtimeSnapshot?.coreVersion);
      if (!current) return null;
      final latest = await _engine.readCandidateNetwork();
      if (!current) return null;
      if (_usable(latest) && !_sameNetwork(latest)) {
        _restart(latest);
        return null;
      }
      if (!_usable(latest) || refreshed == null || refreshed.configPayload != winner.configPayload ||
          refreshed.materialCandidate?.candidateRef != winner.materialCandidate?.candidateRef ||
          refreshed.transportCatalog?.revision != winner.transportCatalog?.revision ||
          refreshed.freeProfileAccess?.accessState != primary.freeProfileAccess?.accessState) return null;
      return refreshed;
    } on Object {
      return null;
    }
  }

  Future<void> waitForSnapshot(Duration delay) async {
    final tick = Completer<void>();
    final timer = Timer(delay, tick.complete);
    try {
      await Future.any([tick.future, ready, _stop.future]);
    } finally {
      timer.cancel();
    }
  }

  bool stoppedForSwitch = false;
  late final ManagedProfilePayload selected;

  /// A Windows Start can own its IPC call for the whole egress check. Never
  /// trust its old return value after cancellation, even if it reports success.
  Future<RuntimeSnapshot> awaitStart(Future<RuntimeSnapshot> start) async {
    if (inputs.hostPlatform == HostPlatform.android) {
      final result = await start;
      if (result.vpnPermissionPending) {
        _waitingForPermission = true;
        _timer.cancel();
        _elapsed = false;
      } else if (current && result.coreEgressValidated != true) {
        unawaited(_probe());
      }
      return result;
    }
    final engine = owner._runtimeEngine;
    if (engine is! RuntimeConnectCancellation) return start;
    final control = engine as RuntimeConnectCancellation;
    final request = control.activeConnectRequestId;
    if (request == null) return start;
    var returned = false;
    final joined = start.whenComplete(() => returned = true);
    while (current && !returned) {
      final result = await Future.any<RuntimeSnapshot?>([joined, ready.then((_) => null)]);
      if (result != null) return result;
      if (await verify() == null) {
        if (!due) continue;
        break;
      }
      if (!current || returned || control.activeConnectRequestId != request) break;
      RuntimeSnapshot observed;
      try {
        observed = await owner._withRuntimeActionTimeout('resumeSnapshot', engine.snapshot,
            ownerGeneration: generation);
      } on Object {
        break;
      }
      if (!current || returned || control.activeConnectRequestId != request ||
          observed.phase == RuntimePhase.running || observed.protectionRetained ||
          observed.coreEgressValidated == true) break;
      await owner._cancelOwnedConnect(control, request);
      try {
        await joined;
      } on Object {
        // Only a new host observation can confirm the result of stopping.
      }
      return _confirmedStop();
    }
    return joined;
  }

  Future<RuntimeSnapshot> _confirmedStop() async {
    if (!current) throw const ConnectionOperationSuperseded();
    final engine = owner._runtimeEngine;
    var observed = await owner._withRuntimeActionTimeout('resumeSnapshot', engine.snapshot,
        ownerGeneration: generation);
    if (observed.connectionPending) {
      observed = await owner._settleRuntimeDisconnectTransition(observed, ownerGeneration: generation);
    }
    stoppedForSwitch = owner._runtimeStopConfirmed(observed) || observed.isGuardedWindowsStage;
    if (!stoppedForSwitch && observed.phase != RuntimePhase.running) {
      throw const BootstrapFailure('Не удалось подтвердить остановку подключения. Проверь состояние VPN.',
          code: 'connect_cancel_unconfirmed', operation: 'cancel_connect');
    }
    return observed;
  }

  Future<bool> switchIfNeeded(RuntimeSnapshot observed) async {
    if (!current || _winner == null || observed.coreEgressValidated == true || observed.vpnPermissionPending ||
        observed.transportLeaseActive == true || observed.transportProofPending == true) return false;
    final failed = observed.hasCoreEgressProbeFailure;
    if (!failed && !(due && (observed.connectionPending || stoppedForSwitch ||
        observed.phase == RuntimePhase.running && observed.isCoreEgressValidationPending))) return false;
    final alternate = await verify(failed: failed);
    if (alternate == null || !current) return false;
    if (observed.connectionPending && observed.phase != RuntimePhase.running) {
      final engine = owner._runtimeEngine;
      final request = owner._connectionCoordinator.cancellableConnectRequestId;
      if (observed.protectionRetained || engine is! RuntimeConnectCancellation || request == null ||
          (engine as RuntimeConnectCancellation).activeConnectRequestId != request) return false;
      await owner._cancelOwnedConnect(engine as RuntimeConnectCancellation, request);
      observed = await _confirmedStop();
    }
    if (!current || observed.coreEgressValidated == true) return false;
    selected = alternate;
    if (failed) owner._recordDiagnosticEgressFailure(observed);
    owner._connectionDiagnostic?.enter(ConnectionDiagnosticStage.routeSwitch);
    await owner._recoverCandidateConnection(observed, primary.materialCandidate!.candidateRef,
        ownerGeneration: generation, confirmedFailure: true, resumeReserve: this);
    return true;
  }
}
