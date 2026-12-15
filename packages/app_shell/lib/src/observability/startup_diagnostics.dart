part of '../../app_first_runtime_bootstrap.dart';

typedef StartupReceipt = ({String code, bool delivered});

const _startupOperations = {
  '/api/client/session/start-trial': 'activation',
  '/api/auth/email/otp/start': 'email_start',
  '/api/auth/email/otp/finish': 'email_finish',
  '/api/client/device-pairing/claim': 'pairing',
};

const _startupCauses = {
  'timeout', 'network', 'proxy', 'tls', 'invalid_response', 'denied',
  'limited', 'server', 'rejected', 'unknown',
};

String _startupCause(Object error) {
  if (error is FormatException) return 'invalid_response';
  if (error is TimeoutException) return 'timeout';
  if (error is! BootstrapFailure) return 'unknown';
  if (error._proxyConnectFailure) return 'proxy';
  return switch (error.apiFailureKind) {
    'origin_timeout' || 'request_timeout' => 'timeout',
    'request_tls' || 'origin_tls' => 'tls',
    'origin_socket' || 'request_socket' => 'network',
    'request_http' || 'origin_http' => 'invalid_response',
    _ when error.operationalErrorCode == 'API-008' => 'invalid_response',
    _ => switch (error.httpStatusForDiagnostics ?? error.statusCode ?? 0) {
      401 || 403 => 'denied',
      429 => 'limited',
      408 || 504 => 'timeout',
      >= 500 => 'server',
      >= 400 => 'rejected',
      _ => 'unknown',
    },
  };
}

final class _StartupAttempt {
  _StartupAttempt(this.queue, this.platform, this.operation)
      : revision = queue.consent._preferenceRevision;

  final _StartupDiagnostics queue;
  final HostPlatform platform;
  final String operation;
  final int revision;
  final _clock = Stopwatch()..start();
  final _when = DateTime.now().toUtc();
  final _network = _networkAtStart();
  int _attempts = 0;
  String? _firstFailure;

  static Future<String> _networkAtStart() async {
    try {
      final result = await _appFirstRuntimeEngineChannel
          .invokeMapMethod<String, dynamic>('runtimeEngine.candidateNetwork')
          .timeout(const Duration(milliseconds: 700));
      final value = result?['network_class'];
      if (value is String && _StartupDiagnostics.networks.contains(value)) return value;
    } on Object {
      // Never substitute the network used later for delivery.
    }
    return 'unknown';
  }

  void started() => _attempts++;
  void retry(BootstrapFailure failure) => _firstFailure ??= _startupCause(failure);

  Future<Map<String, dynamic>> track(Future<Map<String, dynamic>> Function() send) async {
    try {
      final result = await send();
      if (operation == 'activation' && queue.consent._owner._sessionPairFromResponse(result) == null) {
        _record('failed', 'invalid_response');
      } else if (_firstFailure != null && _attempts > 1) {
        _record('recovered', _firstFailure!);
      }
      return result;
    } on Object catch (error) {
      if (_attempts > 0) _record('failed', _startupCause(error));
      rethrow;
    }
  }

  void _record(String outcome, String cause) {
    _clock.stop();
    unawaited(queue.save(this, outcome, cause));
  }
}

/// Separate from the authenticated outbox. Login and account rebinding must
/// never add a device, session or account to a pre-login report.
final class _StartupDiagnostics {
  _StartupDiagnostics(this.consent);
  final AppFirstConnectionDiagnostics consent;
  final latest = ValueNotifier<StartupReceipt?>(null);
  static const networks = {'wifi', 'ethernet', 'cellular', 'other', 'unknown'};
  static const _ttl = Duration(days: 7);
  static const _capacity = 16;
  static const _alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  static final _codePattern = RegExp(r'^P(?:-[A-Z2-7]{4}){4}$');
  Timer? _retry;
  HttpClient? _sending;
  bool _busy = false;
  bool _again = false;

  _StartupAttempt? begin(HostPlatform platform, String path) {
    final operation = _startupOperations[path];
    if (operation == null || !consent.collecting || !AppFirstConnectionDiagnostics.supports(platform)) return null;
    return _StartupAttempt(this, platform, operation);
  }

  bool _active(int revision) => consent.collecting && revision == consent._preferenceRevision;

  void stop() {
    _retry?.cancel();
    _retry = null;
    _again = false;
    _sending?.close(force: true);
    latest.value = null;
  }

  Future<void> clear(HostPlatform platform) async {
    final file = await consent._file(platform, 'startup');
    await _withAppFirstStateFileLock(file, () async {
      if (await file.exists() || await File(file.path + '.bak').exists()) {
        await consent._owner._stateFileWriter(file, '{"pending":[]}');
      }
    });
  }

  Future<void> save(_StartupAttempt attempt, String outcome, String cause) async {
    try {
      if (!_active(attempt.revision)) return;
      final random = Random.secure();
      final code = 'P-' + List.generate(4, (_) =>
          List.generate(4, (_) => _alphabet[random.nextInt(32)]).join()).join('-');
      final record = <String, dynamic>{
        'code': code, 'platform': attempt.platform.name, 'operation': attempt.operation,
        'app_version': pokrovClientVersion, 'build_number': pokrovClientBuildNumber,
        'occurred_at_ms': attempt._when.millisecondsSinceEpoch,
        'cause': cause, 'outcome': outcome, 'attempts': attempt._attempts.clamp(1, 32),
        'duration_ms': attempt._clock.elapsedMilliseconds.clamp(0, 3600000),
        'network_class': await attempt._network,
      };
      if (!_active(attempt.revision)) return;
      final file = await consent._file(attempt.platform, 'startup');
      await _withAppFirstStateFileLock(file, () async {
        if (!_active(attempt.revision)) return;
        final pending = await _read(file, attempt.platform);
        if (pending.length >= _capacity) pending.removeAt(0);
        pending.add(record);
        await consent._owner._stateFileWriter(file, jsonEncode({'pending': pending}));
        if (_active(attempt.revision)) latest.value = (code: code, delivered: false);
      });
      if (_active(attempt.revision)) flush(attempt.platform);
    } on Object {
      // Reporting cannot change the outcome of activation or login.
    }
  }

  Future<List<Map<String, dynamic>>> _read(File file, HostPlatform platform) async {
    final backup = File(file.path + '.bak');
    if (!await file.exists() && await backup.exists()) await backup.rename(file.path);
    if (!await file.exists()) return [];
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final result = <Map<String, dynamic>>[];
    if (await file.length() <= 16384) {
      try {
        final data = jsonDecode(await file.readAsString());
        if (data is Map && data['pending'] is List) {
          final rows = data['pending'] as List;
          for (final item in rows.take(_capacity)) {
            if (item case {
              'code': String code, 'platform': String os, 'operation': String operation,
              'app_version': String version, 'build_number': String build, 'occurred_at_ms': int at,
              'cause': String cause, 'outcome': 'failed' || 'recovered', 'attempts': int attempts,
              'duration_ms': int duration, 'network_class': String network,
            }) {
              if (item.length == 11 && _codePattern.hasMatch(code) && os == platform.name &&
                  _startupOperations.containsValue(operation) && _startupCauses.contains(cause) &&
                  networks.contains(network) && attempts >= 1 && attempts <= 32 &&
                  duration >= 0 && duration <= 3600000 && at > now - _ttl.inMilliseconds &&
                  at <= now + const Duration(minutes: 5).inMilliseconds &&
                  RegExp(r'^\d{1,3}\.\d{1,3}\.\d{1,3}$').hasMatch(version) &&
                  RegExp(r'^\d{1,10}$').hasMatch(build)) result.add(item as Map<String, dynamic>);
            }
          }
          if (rows.length == result.length) return result;
        }
      } on FormatException {
        // Discard damaged records instead of forwarding arbitrary local bytes.
      }
    }
    await consent._owner._stateFileWriter(file, jsonEncode({'pending': result}));
    return result;
  }

  void flush(HostPlatform platform) {
    if (!consent.collecting || consent._owner.invitationNetworkDeferred) return;
    if (_busy) {
      _again = true;
      return;
    }
    _retry?.cancel();
    _busy = true;
    unawaited(_drain(platform, consent._preferenceRevision));
  }

  Future<void> _drain(HostPlatform platform, int revision) async {
    try {
      final file = await consent._file(platform, 'startup');
      final records = await _withAppFirstStateFileLock(file, () => _read(file, platform));
      if (!_active(revision) || records.isEmpty) return;
      latest.value = (code: records.last['code'] as String, delivered: false);
      for (final record in records) {
        if (!_active(revision)) return;
        final accepted = await _deliver(platform, record);
        if (!_active(revision)) return;
        await _withAppFirstStateFileLock(file, () async {
          if (!_active(revision)) return;
          final pending = await _read(file, platform);
          pending.removeWhere((item) => item['code'] == record['code']);
          await consent._owner._stateFileWriter(file, jsonEncode({'pending': pending}));
          if (_active(revision) && latest.value?.code == record['code']) {
            latest.value = accepted ? (code: record['code'] as String, delivered: true) : null;
          }
        });
      }
    } on Object {
      if (_active(revision)) _retry = Timer(const Duration(minutes: 1), () => flush(platform));
    } finally {
      _busy = false;
      if (_again && consent.collecting) {
        _again = false;
        flush(platform);
      }
    }
  }

  Future<bool> _deliver(HostPlatform platform, Map<String, dynamic> record) async {
    final owner = consent._owner;
    final client = _sending = owner._createHttpClient(platform);
    try {
      final response = await PortalCorrelationScope.run(
        OperationalIdFactory().uuidV4(),
        () => owner._requestJsonDirect(
          method: 'POST', path: '/api/public/diagnostics/startup',
          hostPlatform: platform, client: client, body: record,
          requireHttps: !AppFirstRuntimeBootstrapper._loopbackHosts.contains(Uri.parse(owner.apiBaseUrl).host),
          allowRetries: false, maximumResponseBytes: 512,
        ),
      ).timeout(const Duration(seconds: 6));
      if (response['ok'] != true) throw const FormatException('startup_report_not_acknowledged');
      return true;
    } on BootstrapFailure catch (failure) {
      if (const {400, 413, 422}.contains(failure.statusCode)) return false;
      rethrow;
    } finally {
      client.close(force: true);
      _sending = null;
    }
  }
}
