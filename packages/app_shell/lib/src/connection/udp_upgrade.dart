part of pokrov_app_shell;

/// This search can probe isolated candidates but cannot modify the running
/// tunnel. Only the button below may request a protected handoff.
class _UdpUpgradeSearch {
  _UdpUpgradeSearch(this.owner, this.generation, this.selected, this.inputs)
      : revision = owner._managedProfileRevision,
        digest = owner._runtimeSnapshot?.effectiveProfileDigest,
        network = owner._activePhysicalNetwork;

  final ConnectionManager owner;
  final int generation;
  final domain.TransportCandidate selected;
  final ManagedProfileCacheInputs inputs;
  final int revision;
  final String? digest;
  final RuntimeCandidateNetwork? network;
  final _stop = Completer<void>();
  Timer? _retry;
  String? _offered;
  bool _checking = false;

  bool get current => !_stop.isCompleted && owner._canOfferRoute &&
      owner._connectionCoordinator.ownsOperation(generation) && !owner._managedProfileDirty &&
      revision == owner._managedProfileRevision && owner._activeCandidateRef == selected.candidateRef &&
      owner._runtimeSnapshot?.effectiveProfileDigest == digest && owner._runtimeSnapshot?.isCleanlyHealthy == true;

  bool get canSearch => digest != null && owner._runtimeEngine is RuntimeProtectedHandoff &&
      owner._runtimeEngine is RuntimeCandidateProbing && owner._bootstrapper is CachedManagedProfileBootstrapper &&
      network?.contextRef?.isNotEmpty == true && network?.selectionKey != null &&
      !selected.usesWhitelistTransport && selected.warpMode == null;

  void close() {
    _retry?.cancel();
    if (!_stop.isCompleted) _stop.complete();
  }

  void start() {
    if (!current) return;
    owner._publish();
    unawaited(owner._connectionCoordinator.whenOperationChanges(generation).then((_) => close()));
    unawaited(_search());
  }

  Future<void> _search({String? accepted}) async {
    if (!current || _checking || owner._runtimeBusy) return;
    final service = owner._bootstrapper;
    final engine = owner._runtimeEngine;
    if (!canSearch) return;
    final context = network!.contextRef!;
    _checking = true;
    if (accepted != null) owner._publish();
    final probing = engine as RuntimeCandidateProbing;
    try {
      final catalog = owner._transportCatalog;
      if (catalog == null) return;
      final allowed = owner._eligibleResumeCandidates(inputs, selected, catalog, network)
          .where((row) => accepted == null || row.candidateRef == accepted)
          .map((row) => row.candidateRef).toSet();
      if (allowed.isEmpty) return;
      final cache = service as CachedManagedProfileBootstrapper;
      final profiles = await cache.loadCachedManagedCandidateProfiles(inputs, candidateRefs: allowed,
          runtimeFeatures: owner._runtimeSnapshot!.availableTransportFeatures, coreRelease: owner._runtimeSnapshot?.coreVersion);
      for (final ref in allowed) {
        if (!current || owner._runtimeBusy) return;
        final material = profiles[ref];
        if (material == null || material.materialCandidate?.candidateRef != ref ||
            material.transportCatalog?.revision != catalog.revision) continue;
        final result = await owner._probeManagedCandidate(probing, material, context: context,
            cancelled: _stop.future, timeout: const Duration(seconds: 4), generation: generation,
            requireCurrent: () { if (!current) throw const ConnectionOperationSuperseded(); });
        if (!result.success || result.udpAvailable != true) continue;
        final latest = await probing.readCandidateNetwork().timeout(owner._candidateWorkTimeout);
        if (!current || owner._runtimeBusy || latest.contextRef != context ||
            latest.selectionKey != network!.selectionKey || latest.networkAvailable == false ||
            latest.captivePortal == true || owner._transportCatalog?.revision != catalog.revision) return;
        if (accepted == null) {
          _offered = ref;
          return;
        }
        // Confirm that the same tunnel and settings still own the action.
        final observed = await engine.snapshot().timeout(owner._candidateWorkTimeout);
        if (!current || owner._runtimeBusy || !observed.isCleanlyHealthy ||
            observed.effectiveProfileDigest != digest) return;
        await owner._replaceCommand(() async {
          if (!current || owner._runtimeBusy) return;
          close();
          await owner._recoverCandidateConnection(observed, selected.candidateRef,
              verifiedReserve: (profile: material, network: latest, fresh: false));
        }, connectBudget: true);
        return;
      }
    } on Object {
      // A stale or unreachable reserve is not a failure of the active tunnel.
    } finally {
      _checking = false;
      if (current) {
        if (accepted != null) {
          _offered = null;
          owner._notify('Новое подключение пока недоступно. VPN продолжает работать.');
        }
        if (_offered == null) {
          _retry = Timer(const Duration(minutes: 1), () => unawaited(_search()));
        }
        owner._publish();
      }
    }
  }
}
