part of '../../app_first_runtime_bootstrap.dart';

enum ConnectionDiagnosticStage {
  profile,
  permission,
  core,
  egress,
  routeSwitch
}

String _diagnosticStageName(ConnectionDiagnosticStage stage) =>
    stage == ConnectionDiagnosticStage.routeSwitch
        ? 'route_switch'
        : stage.name;

Map<String, Object?> _egressObservationJson(
        RuntimeEgressProbeObservation probe) =>
    {
      'stage': probe.stage,
      'outcome': probe.outcome,
      'error_domain': probe.errorDomain,
      'error_code': probe.errorCode,
      'elapsed_ms': probe.elapsedMs,
      'http_local_is_tun': probe.httpLocalIsTun,
      if (probe.target != null) ...{
        'target': probe.target,
        'owner_remaining_ms_at_entry': probe.ownerRemainingMsAtEntry,
        'dns_a_accepted': probe.dnsAAccepted,
      },
    };

final class ConnectionDiagnosticAttempt {
  ConnectionDiagnosticAttempt._(
      this._owner, this._platform, this._binding, this.number)
      : _preferenceRevision = _owner._preferenceRevision;

  final AppFirstConnectionDiagnostics _owner;
  final HostPlatform _platform;
  final _RuntimeStatsBinding _binding;
  final int number;
  final int _preferenceRevision;
  final _steps = <Map<String, Object?>>[];
  final _clock = Stopwatch();
  final _traceClock = Stopwatch()..start();
  final _trace = <Map<String, Object?>>[];
  Timer? _traceTimer;
  Object? _lastRuntime;
  int _traceCount = 0;
  bool _needsDetail = false;
  int _routeCount = 0;
  ConnectionDiagnosticStage? _stage;
  ConnectionDiagnosticStage? _lastStage;
  bool _finished = false;

  bool get finished => _finished;
  ConnectionDiagnosticStage? get stage => _stage;

  void enter(ConnectionDiagnosticStage stage) {
    if (_finished || _stage == stage) return;
    complete('succeeded');
    _stage = stage;
    _lastStage = stage;
    _clock
      ..reset()
      ..start();
    _tracePoint({
      'kind': 'step',
      'stage': _diagnosticStageName(stage),
      'outcome': 'started'
    });
    unawaited(_owner._rememberStage(_platform, _binding, number, stage));
  }

  void complete(String outcome, {String? errorCode, int? durationMs}) {
    final stage = _stage;
    if (_finished || stage == null) return;
    _clock.stop();
    if (_steps.length == 16) _steps.removeAt(0);
    final step = <String, Object?>{
      'stage': _diagnosticStageName(stage),
      'outcome': outcome,
      'duration_ms':
          (durationMs ?? _clock.elapsedMilliseconds).clamp(0, 3600000),
      if (errorCode != null && KnownOperationalErrorCodes.contains(errorCode))
        'error_code': errorCode,
    };
    _steps.add(step);
    _tracePoint({'kind': 'step', ...step});
    _stage = null;
  }

  Map<String, int>? _firstConnect;

  void recordFirstConnect(Map<String, int> timing) {
    if (_canTrace && !_finished && timing.containsKey('ready_exits') && timing.containsKey('ready_bridges')) {
      _firstConnect = timing;
    }
  }

  void recordTunnelStart(int elapsedMs) {
    _firstConnect?.putIfAbsent('tunnel_start_ms', () => elapsedMs.clamp(0, 3600000));
  }

  void recordCandidate(
      String node, String transport, SmartConnectCandidateProbeResult result) {
    if (_finished || !RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(transport))
      return;
    _tracePoint({
      'kind': 'candidate',
      if (RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(node)) 'node': node,
      'transport': transport,
      'passed': result.profile != null,
      'duration_ms': result.duration.inMilliseconds.clamp(0, 3600000),
      if (RuntimeCandidateProbeResult.probeStages.contains(result.probeStage))
        'stage': result.probeStage,
      if (OperationalAttributePolicy.managedProfilePreparation(
              result.preparation)
          case final preparation?)
        'preparation': preparation,
      if (RuntimeCandidateProbeResult.probeErrorFromWire(result.probeError)
          case final error?)
        'error': error,
    });
  }

  int nextProofRoute() => ++_routeCount;

  void recordBoundProbe(int route, String family, RuntimeBoundProbeStage stage,
      RuntimeBoundProbeOutcome outcome, int? durationMs) {
    if (_finished || route > 64) return;
    _tracePoint({
      'kind': 'bound_probe',
      'route': route,
      'family': family,
      'stage': stage.name,
      'outcome': outcome.name,
      if (durationMs != null) 'duration_ms': durationMs.clamp(0, 3600000),
    });
  }

  void recordRuntime(RuntimeSnapshot snapshot) {
    final probe = snapshot.egressProbeObservation;
    final verified = snapshot.isCleanlyHealthy
        ? true
        : snapshot.coreEgressValidated == false
            ? false
            : null;
    final key = (
      snapshot.phase,
      snapshot.dnsState,
      snapshot.uplinkState,
      verified,
      snapshot.protectionRetained,
      snapshot.lastFailureKind,
      probe?.stage,
      probe?.outcome,
      probe?.errorCode
    );
    if (_lastRuntime == key) return;
    _lastRuntime = key;
    _tracePoint({
      'kind': 'runtime',
      'phase': snapshot.phase.name,
      'dns': snapshot.dnsState.name,
      'uplink': snapshot.uplinkState.name,
      if (verified != null) 'egress_validated': verified,
      'protection_retained': snapshot.protectionRetained,
      if (snapshot.lastFailureKind != null)
        'error_code':
            OperationalFailureMapper.connection(snapshot.lastFailureKind),
      if (probe != null) 'probe': _egressObservationJson(probe),
    });
  }

  void recordEgressFailure(
      RuntimeEgressProbeObservation probe, String errorCode) {
    _tracePoint({
      'kind': 'runtime',
      'probe': _egressObservationJson(probe),
      'error_code': errorCode
    });
  }

  bool get _canTrace =>
      _owner._enabled == true &&
      _owner._preferenceRevision == _preferenceRevision;

  void _tracePoint(Map<String, Object?> point) {
    if (!_canTrace || _traceClock.elapsed.inHours >= 24) return;
    if (point['passed'] == false || point['error_code'] != null ||
        point['stage'] == 'route_switch' || point['outcome'] == 'failed' ||
        (point['kind'] == 'bound_probe' && point['outcome'] != 'pass')) {
      _needsDetail = true;
    }
    if (_traceCount >= 64) return;
    final item = {
      ...point,
      'at_ms': _traceClock.elapsedMilliseconds,
      'sequence': _traceCount + 1
    };
    _trace.add(item);
    _traceCount++;
    // Keep the live start marker. A clean success needs only the egress proof.
    if (_traceCount == 1) {
      unawaited(_flushTrace());
    } else if (_needsDetail) {
      _traceTimer ??=
          Timer(const Duration(seconds: 3), () => unawaited(_flushTrace()));
    }
  }

  Future<void> _flushTrace() async {
    _traceTimer?.cancel();
    _traceTimer = null;
    final points = _trace.toList();
    _trace.clear();
    for (var start = 0; start < points.length;) {
      if (!_canTrace) return;
      var end = min(start + 8, points.length);
      while (end > start + 1 &&
          utf8.encode(jsonEncode({'points': points.sublist(start, end)})).length > 2600) {
        end--;
      }
      await _owner._queue(_platform, _binding,
          phase: 'connect_trace',
          detail: {'connection_trace': {'points': points.sublist(start, end)}},
          attempt: number);
      start = end;
    }
  }

  void confirmPermission() {
    final index = _steps.lastIndexWhere((step) =>
        step['stage'] == 'permission' && step['outcome'] == 'unknown');
    if (index != -1) {
      _steps[index]['outcome'] = 'succeeded';
      _tracePoint(
          {'kind': 'step', 'stage': 'permission', 'outcome': 'succeeded'});
    }
  }

  Future<void> finish(
    String outcome, {
    String? errorCode,
    int? egressDurationMs,
    String? network,
    String? transport,
    String? node,
  }) async {
    if (_finished) return;
    if (outcome == 'verified') enter(ConnectionDiagnosticStage.egress);
    final incompleteSwitch = outcome == 'failed' &&
        _stage == ConnectionDiagnosticStage.routeSwitch &&
        _steps.any((step) => step['outcome'] == 'failed');
    complete(
        outcome == 'verified'
            ? 'succeeded'
            : incompleteSwitch
                ? 'unknown'
                : outcome,
        errorCode: errorCode,
        durationMs: _stage == ConnectionDiagnosticStage.egress
            ? egressDurationMs
            : null);
    _finished = true;
    final brief = outcome == 'verified' && !_needsDetail;
    if (brief) _trace.clear();
    final traceDelivery = _flushTrace();
    if (!_canTrace) return;
    unawaited(_owner._rememberStage(_platform, _binding, number, _lastStage,
        finished: true));
    await _owner._queue(
      _platform,
      _binding,
      phase: 'connect_diagnostic',
      detail: {
        'connection_diagnostic': {
          'outcome': outcome,
          'steps': brief ? [_steps.last] : _steps,
          if (_firstConnect != null) 'first_connect': _firstConnect,
        }
      },
      attempt: number,
      network: network,
      transport: transport,
      node: node,
    );
    await traceDelivery;
  }
}

final class AppFirstConnectionDiagnostics {
  AppFirstConnectionDiagnostics._(this._owner);

  final AppFirstRuntimeBootstrapper _owner;
  late final _StartupDiagnostics _startup = _StartupDiagnostics(this);
  ValueNotifier<StartupReceipt?> get startupReceipt => _startup.latest;
  static const _native = MethodChannel('space.pokrov/runtime_engine');
  bool? _enabled;
  bool get collecting => _enabled == true;
  ReleaseHealthMirrorWriter? _releaseHealth;
  int _preferenceRevision = 0;
  int _checkpointRevision = 0;
  Future<void>? _starting;
  _RuntimeStatsBinding? _runBinding;
  Map<String, Object?>? _run;
  Timer? _retry;

  static bool supports(HostPlatform platform) =>
      platform == HostPlatform.android || platform == HostPlatform.windows;

  Future<File> _file(HostPlatform platform, String name) async => File(
      '${(await _owner._supportDirectoryResolver()).path}${Platform.pathSeparator}'
      'connection-diagnostics-$name-${platform.name}.json');

  Future<void> attachReleaseHealth(HostPlatform platform, ReleaseHealthMirrorWriter writer) async {
    _releaseHealth = writer;
    if (await enabled(platform)) writer.setCollectionStart(DateTime.now().toUtc());
  }

  Future<bool> enabled(HostPlatform platform) async {
    if (!supports(platform)) return false;
    if (_enabled case final value?) return value;
    try {
      final file = await _file(platform, 'setting');
      final value = await _withAppFirstStateFileLock(file, () async {
        final backup = File('${file.path}.bak');
        if (!await file.exists() && await backup.exists())
          await backup.rename(file.path);
        if (!await file.exists()) return false;
        final stored = jsonDecode(await file.readAsString());
        // The previous setting covered detailed connection steps only.
        return stored is Map && stored['version'] == 2 && stored['enabled'] == true;
      });
      return _enabled ??= value;
    } on Object {
      return _enabled ??= false;
    }
  }

  Future<void> setEnabled(HostPlatform platform, bool enabled) async {
    if (!supports(platform) || (enabled && _enabled == true)) return;
    final revision = ++_preferenceRevision;
    _enabled = false;
    _retry?.cancel();
    _retry = null;
    _run = null;
    _runBinding = null;
    _owner._runtimeProbeReports.clear();
    _owner._lastNetworkContextAt = null;
    _releaseHealth?.setCollectionStart(null);
    _startup.stop();
    final setting = await _file(platform, 'setting');
    await _withAppFirstStateFileLock(setting, () async {
      if (revision != _preferenceRevision) return;
      Future<void> save() => _owner._stateFileWriter(
          setting, jsonEncode({'version': 2, 'enabled': enabled}));
      // Revoke first. On opt-in discard any legacy, unconsented queue before granting.
      if (!enabled) await save();
      final file = await _file(platform, 'run');
      await _withAppFirstStateFileLock(file, () async {
        if (await file.exists() || await File('${file.path}.bak').exists()) {
          await _owner._stateFileWriter(file, '{}');
        }
      });
      await _owner._runtimeStatsOutbox.clearDiagnostics(platform);
      await _startup.clear(platform);
      if (enabled && revision == _preferenceRevision) {
        await save();
        if (revision != _preferenceRevision) return;
        _enabled = true;
        _releaseHealth?.setCollectionStart(DateTime.now().toUtc());
      }
    });
  }

  ConnectionDiagnosticAttempt? beginAttempt(HostPlatform platform, int number) {
    final binding = _owner._runtimeStatsBindings[platform];
    if (_enabled != true || binding == null || !supports(platform)) return null;
    return ConnectionDiagnosticAttempt._(this, platform, binding, number);
  }

  Future<void> start(
      HostPlatform platform, PreviousExitReport? dartExit) async {
    if (!supports(platform) || !await enabled(platform)) return;
    _startup.flush(platform);
    if (_starting != null) return _starting;
    final pending = _start(platform, dartExit);
    _starting = pending;
    try {
      await pending;
    } finally {
      _starting = null;
    }
  }

  Future<void> _start(
      HostPlatform platform, PreviousExitReport? dartExit) async {
    try {
      final revision = _preferenceRevision;
      final state = await _owner._loadState(platform);
      final binding = _owner._runtimeStatsBindings[platform];
      if (binding == null ||
          !binding.matches(state) ||
          _enabled != true ||
          revision != _preferenceRevision) return;
      final existing = _runBinding;
      if (existing?.accountId == binding.accountId &&
          existing?.installId == binding.installId) {
        if (await _owner._runtimeStatsOutbox
                .nextDiagnosticKey(platform, binding) !=
            null) _deliver(platform);
        return;
      }
      final file = await _file(platform, 'run');
      final previous = await _withAppFirstStateFileLock(file, () async {
        final backup = File('${file.path}.bak');
        if (!await file.exists() && await backup.exists())
          await backup.rename(file.path);
        if (!await file.exists() || await file.length() > 4096) return null;
        try {
          final value = jsonDecode(await file.readAsString());
          return value is Map<String, Object?> ? value : null;
        } on FormatException {
          return null;
        }
      });
      if (previous != null &&
          previous['account'] == binding.accountId &&
          previous['installation'] == binding.installId &&
          previous['run'] != _owner._runtimeReportRunId) {
        await _queuePreviousExit(platform, binding, previous, dartExit);
      }
      await _withAppFirstStateFileLock(file, () async {
        if (_enabled != true || revision != _preferenceRevision) return;
        final exitSequence = ++_owner._runtimeReportSequence;
        _owner._runtimeReportSequence++;
        final run = <String, Object?>{
          'account': binding.accountId,
          'installation': binding.installId,
          'run': _owner._runtimeReportRunId,
          'exit_sequence': exitSequence,
          'started_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
          'version': pokrovClientVersion,
          'build': pokrovClientBuildNumber,
        };
        await _owner._stateFileWriter(file, jsonEncode(run));
        _run = run;
        _runBinding = binding;
      });
      if (await _owner._runtimeStatsOutbox
              .nextDiagnosticKey(platform, binding) !=
          null) _deliver(platform);
    } on Object {
      // Diagnostics can be unavailable while the app and tunnel keep working.
    }
  }

  Future<void> _rememberStage(
      HostPlatform platform,
      _RuntimeStatsBinding binding,
      int number,
      ConnectionDiagnosticStage? stage,
      {bool finished = false}) async {
    final revision = ++_checkpointRevision;
    try {
      final file = await _file(platform, 'run');
      await _withAppFirstStateFileLock(file, () async {
        final run = _run;
        if (_enabled != true ||
            run == null ||
            revision != _checkpointRevision ||
            _runBinding?.accountId != binding.accountId ||
            _runBinding?.installId != binding.installId ||
            ((run['attempt'] as int?) ?? 0) > number) return;
        run['attempt'] = number;
        run['attempt_active'] = !finished;
        if (stage != null) run['stage'] = _diagnosticStageName(stage);
        await _owner._stateFileWriter(file, jsonEncode(run));
      });
    } on Object {
      // Saving the latest stage must not hold up the connection.
    }
  }

  Future<void> _queuePreviousExit(
      HostPlatform platform,
      _RuntimeStatsBinding binding,
      Map<String, Object?> previous,
      PreviousExitReport? dartExit) async {
    final start = previous['started_ms'];
    final run = previous['run'];
    final sequence = previous['exit_sequence'];
    if (start is! int ||
        run is! String ||
        sequence is! int ||
        start <
            DateTime.now()
                .subtract(_RuntimeStatsOutbox.maximumAge)
                .millisecondsSinceEpoch) return;
    final native = <String, ({int at, String kind, String? signature})>{};
    try {
      final records = await _native
          .invokeListMethod<Object?>(
            platform == HostPlatform.windows
                ? 'runtimeEngine.crashDiagnostics'
                : 'runtimeEngine.previousExits',
          )
          .timeout(const Duration(seconds: 2));
      for (final record in records ?? const []) {
        if (record is! Map || record['occurred_at_unix_ms'] is! int) continue;
        final at = record['occurred_at_unix_ms'] as int;
        if (at < start || at > DateTime.now().millisecondsSinceEpoch) continue;
        final component =
            record['error_code'] == 'CRASH-003' ? 'vpn_service' : 'app';
        final kind =
            platform == HostPlatform.windows ? 'native_crash' : record['kind'];
        if (kind is! String ||
            !const {'native_crash', 'anr', 'system_stop'}.contains(kind))
          continue;
        final signature = record['signature'];
        if ((native[component]?.at ?? 0) < at) {
          native[component] = (
            at: at,
            kind: kind,
            signature: signature is String ? signature : null
          );
        }
      }
    } on MissingPluginException {
      // Older runners can still provide the Dart exit marker.
    } on PlatformException {
      // A native exit may be unavailable after the service stopped.
    } on TimeoutException {
      // A slow native process must not block diagnostics for the current run.
    }
    final dartAt = dartExit?.occurredAtUtc?.millisecondsSinceEpoch;
    if (dartExit?.kind == PreviousExitKind.crash &&
        dartAt != null &&
        dartAt >= start &&
        native['app'] == null) {
      native['app'] =
          (at: dartAt, kind: 'dart_crash', signature: dartExit?.crashSignature);
    }
    final stage = previous['stage'];
    if (native.isEmpty &&
        dartExit?.kind == PreviousExitKind.unclean &&
        previous['attempt_active'] == true) {
      native['app'] = (
        at: DateTime.now().millisecondsSinceEpoch,
        kind: 'unknown',
        signature: null
      );
    }
    final signaturePattern = RegExp(r'^[0-9a-f]{16,32}$');
    for (final item in native.entries) {
      final signature = item.value.signature;
      await _queue(
        platform,
        binding,
        phase: 'exit_diagnostic',
        run: run,
        sequence: item.key == 'app' ? sequence : sequence + 1,
        when: DateTime.fromMillisecondsSinceEpoch(item.value.at, isUtc: true),
        version: previous['version'] as String?,
        build: previous['build'] as String?,
        attempt: previous['attempt_active'] == true
            ? previous['attempt'] as int?
            : null,
        detail: {
          'exit_diagnostic': {
            'component': item.key,
            'kind': item.value.kind,
            if (signature != null && signaturePattern.hasMatch(signature))
              'signature': signature,
            if (stage is String) 'last_stage': stage,
          }
        },
      );
    }
  }

  Future<void> _queue(
    HostPlatform platform,
    _RuntimeStatsBinding binding, {
    required String phase,
    required Map<String, Object?> detail,
    String? run,
    int? sequence,
    DateTime? when,
    String? version,
    String? build,
    int? attempt,
    String? network,
    String? transport,
    String? node,
  }) async {
    final revision = _preferenceRevision;
    try {
      if (_enabled != true ||
          !binding.matches(await _owner._loadState(platform)) ||
          revision != _preferenceRevision) return;
      final record = _RuntimeStatsRecord(
          binding,
          jsonEncode({
            'runtime_phase': phase,
            'client_application': 'pokrov',
            'platform': platform.name,
            'app_version': version ?? pokrovClientVersion,
            'build_number': build ?? pokrovClientBuildNumber,
            'report_run_id': run ?? _owner._runtimeReportRunId,
            'report_sequence': sequence ?? ++_owner._runtimeReportSequence,
            'occurred_at': (when ?? DateTime.now().toUtc()).toIso8601String(),
            if (attempt != null) 'attempt_number': attempt,
            if (const {'cellular', 'wifi', 'ethernet', 'other'}
                .contains(network))
              'network_class': network,
            if (transport != null && transport.isNotEmpty)
              'candidate_transport': transport,
            if (node != null && RegExp(r'^[a-z0-9_.-]{1,32}$').hasMatch(node))
              'selected_node_code': node,
            ...detail,
          }));
      if (await _owner._runtimeStatsOutbox.enqueue(platform, record))
        _deliver(platform);
    } on Object {
      // The user-facing connection and crash handling are independent of upload.
    }
  }

  void _deliver(HostPlatform platform) {
    if (_enabled != true || _retry?.isActive == true) return;
    _retry =
        Timer(const Duration(seconds: 2), () => unawaited(_flush(platform)));
  }

  Future<void> _flush(HostPlatform platform) async {
    try {
      final outbox = _owner._runtimeStatsOutbox;
      final packet = await outbox.nextDiagnosticKey(platform, _runBinding);
      if (packet == null || _enabled != true) return;
      await outbox.flush(platform, priorityPacketKey: packet);
      if (_enabled == true &&
          await outbox.nextDiagnosticKey(platform, _runBinding) != null) {
        _retry = Timer(
            const Duration(minutes: 1), () => unawaited(_flush(platform)));
      }
    } on Object {
      // Resume and the next event will retry the same persisted queue.
    }
  }
}
