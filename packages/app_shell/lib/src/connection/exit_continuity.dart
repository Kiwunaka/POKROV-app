part of pokrov_app_shell;

/// The timer can only start another read. A move requires confirmation of the
/// same material after a successful probe, while the initial tunnel still owns it.
class _ExitContinuity {
  _ExitContinuity(this.owner, this.generation, this.selected, this.inputs, this.digest, this.grant)
      : revision = owner._managedProfileRevision;

  final ConnectionManager owner;
  final int generation;
  final domain.TransportCandidate selected;
  final ManagedProfileCacheInputs inputs;
  final String digest;
  final ExitRecoveryGrant grant;
  final int revision;
  Timer? _timer;
  Completer<void>? _pending;
  bool _closed = false;

  bool get current => !_closed && !owner._disposed && !owner._managedProfileDirty &&
      owner._connectionCoordinator.ownsOperation(generation) && revision == owner._managedProfileRevision &&
      owner._activeCandidateRef == selected.candidateRef && owner._runtimeSnapshot?.effectiveProfileDigest == digest &&
      grant.access.until.isAfter(DateTime.now().toUtc());

  bool get ready => current && owner._canOfferRoute && !owner._runtimeBusy &&
      owner._runtimeSnapshot?.isCleanlyHealthy == true;

  void close() {
    _closed = true;
    _timer?.cancel();
    if (_pending?.isCompleted == false) _pending!.complete();
  }

  void start() {
    if (!current || owner._runtimeEngine is! RuntimeProtectedHandoff ||
        owner._runtimeEngine is! RuntimeCandidateProbing || selected.nodeCode.isEmpty ||
        !const {'vless', 'hysteria2'}.contains(selected.protocol)) return;
    unawaited(owner._connectionCoordinator.whenOperationChanges(generation).then((_) => close()));
    unawaited(_check());
  }

  Iterable<ManagedProfilePayload> _alternatives(ManagedProfilePayload profile, RuntimeCandidateNetwork network, bool reboot) sync* {
    final catalog = profile.transportCatalog;
    if (catalog == null) return;
    final materials = profile.candidateMaterials;
    final eligible = owner._eligibleResumeCandidates(inputs, selected, catalog, network, reboot: reboot)
        .where((row) => row.nodeCode != selected.nodeCode && materials.containsKey(row.candidateRef)).toList();
    // An isolated exit is still working. Preserve its country, protocol and
    // ingress before considering the diverse reserves used after a failure.
    final equivalent = eligible.where((row) => inputs.matchesRoute(row, selected, allowCountryChange: reboot)).toList()
      ..sort((a, b) => a.priority.compareTo(b.priority));
    for (final row in {...equivalent, if (!reboot) ...inputs.reserves(selected, eligible, catalog, proven: selected)}) {
      final material = materials[row.candidateRef]!;
      if (material.freeProfileAccess?.accessState == grant.access.accessState &&
          material.materialCandidate?.nodeCode == row.nodeCode) yield material;
    }
  }

  Future<void> _check() async {
    var delay = 30;
    final pending = _pending = Completer<void>();
    final engine = owner._runtimeEngine;
    final probing = engine as RuntimeCandidateProbing;
    final country = inputs.preferredCountryCode.isNotEmpty ? inputs.preferredCountryCode :
        inputs.preferredNodeCode.isNotEmpty || inputs.preferredCandidateRef.isNotEmpty ? selected.countryCode : '';
    Future<ExitReview?> read() => grant.review(selected.nodeCode, country == 'XB' ? 'DE' : country, pending.future);
    try {
      if (!ready) return;
      final notice = await read();
      if (notice == null) {
        delay = 300;
        return;
      }
      if (!ready || notice.profile == null) return;
      final reboot = notice.rebootCountry.isNotEmpty;
      if (reboot && (notice.rebootCountry != (selected.countryCode == 'XB' ? 'DE' : selected.countryCode) ||
          selected.usesWhitelistTransport || selected.warpMode != null || inputs.whitelist.isNotEmpty)) return;
      final network = await probing.readCandidateNetwork().timeout(owner._candidateWorkTimeout);
      final context = network.contextRef;
      if (!ready || context == null || context.isEmpty || network.selectionKey == null ||
          network.networkAvailable == false || network.captivePortal == true) return;
      for (final material in _alternatives(notice.profile!, network, reboot)) {
        if (!ready) return;
        final check = await owner._probeManagedCandidate(probing, material, context: context,
            cancelled: pending.future, timeout: const Duration(seconds: 4), generation: generation,
            requireCurrent: () { if (!ready) throw const ConnectionOperationSuperseded(); });
        if (!ready) return;
        if (!check.success) continue;
        var replacement = material;
        if (notice.switchAfter == 0) {
          final latest = await read();
          if (!ready || latest == null || latest.switchAfter != 0 || latest.profile == null) return;
          if (latest.rebootCountry != notice.rebootCountry) return;
          final verified = _alternatives(latest.profile!, network, reboot).where((row) =>
              row.materialCandidateRef == material.materialCandidateRef && row.resolvedNodeCode == material.resolvedNodeCode &&
              row.configPayload == material.configPayload).firstOrNull;
          if (verified == null) return;
          replacement = verified;
        }
        final cache = owner._bootstrapper as CachedManagedProfileBootstrapper;
        final temporary = reboot ? inputs.forReboot(replacement.materialCandidate!) : null;
        if (!reboot || notice.switchAfter == 0) {
          await cache.cacheResolvedManagedProfile(temporary ?? inputs, replacement,
              candidateOnly: !reboot, cancelled: pending.future);
        }
        if (!ready) return;
        if (notice.switchAfter > 0) {
          delay = notice.switchAfter.clamp(15, 300);
          return;
        }
        final latestNetwork = await probing.readCandidateNetwork().timeout(owner._candidateWorkTimeout);
        if (!ready || latestNetwork.contextRef != context || latestNetwork.selectionKey != network.selectionKey ||
            latestNetwork.networkAvailable == false || latestNetwork.captivePortal == true) return;
        final observed = await engine.snapshot().timeout(owner._candidateWorkTimeout);
        if (!ready || owner._commandTail != null || !observed.isCleanlyHealthy || observed.effectiveProfileDigest != digest) return;
        await owner._replaceCommand(() async {
          if (!ready) return;
          close();
          await owner._recoverCandidateConnection(observed, selected.candidateRef,
              rebootInputs: temporary, verifiedReserve: (profile: replacement, network: latestNetwork, fresh: true));
        }, automatic: true, connectBudget: true);
        return;
      }
    } on Object {
      // A failed review does not invalidate a working tunnel.
    } finally {
      if (!pending.isCompleted) pending.complete();
      _pending = null;
      if (current) _timer = Timer(Duration(seconds: delay), () => unawaited(_check()));
    }
  }
}
