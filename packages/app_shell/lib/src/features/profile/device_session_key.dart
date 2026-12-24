part of '../../../app_first_runtime_bootstrap.dart';

const _missingDeviceSession = BootstrapFailure(
  'Сохраненная сессия устройства недоступна. Используй почту или код, '
  'чтобы восстановить доступ.',
  code: 'device_recovery_required',
);

extension _DeviceSessionKey on AppFirstRuntimeBootstrapper {
  PokrovSecureStorage? get _deviceKeyStorage => switch (_sessionSecretStore) {
    FlutterSecureAppFirstSessionSecretStore store => store._storage,
    _ => null,
  };

  String _deviceKeySlot(HostPlatform host, _StoredBootstrapState state) =>
      'pokrov.app_first.device.${host.name}.${state.installId}.${state.accountId}';

  bool _sameLogin(_StoredBootstrapState? current, _StoredBootstrapState state) =>
      current != null && current.installId == state.installId &&
      current.accountId == state.accountId && current.sessionToken == state.sessionToken &&
      current.refreshToken == state.refreshToken;

  Future<void> _forgetDeviceKey(HostPlatform host, _StoredBootstrapState state) async {
    try {
      await _deviceKeyStorage?.delete(key: _deviceKeySlot(host, state));
    } on Object {
      // Server-side revocation remains authoritative even if cleanup fails.
    }
  }

  Future<void> _ensureDeviceKey(HostPlatform host, _StoredBootstrapState state) async {
    final storage = _deviceKeyStorage;
    if (storage == null) return;
    try {
      if (!state.hasSession || state.refreshToken.isEmpty ||
          state.accountId.isEmpty || state.invitationId.isNotEmpty) return;
      final slot = _deviceKeySlot(host, state);
      if ((await storage.read(key: slot) ?? '').isNotEmpty) return;
      final client = _createHttpClient(host);
      try {
        final response = await _requestJson(
          method: 'POST', path: '/api/client/session/device-key', hostPlatform: host,
          client: client, bearerToken: state.sessionToken,
          requestTimeoutOverride: const Duration(seconds: 3),
          requireHttps: !AppFirstRuntimeBootstrapper._loopbackHosts.contains(Uri.parse(apiBaseUrl).host),
          body: {'refresh_token': state.refreshToken},
        );
        final key = response['device_key'];
        if (key is! String || !RegExp(r'^pkr_dk_[A-Za-z0-9_-]{32,120}$').hasMatch(key)) return;
        final file = await _stateFile(host);
        await _withAppFirstStateFileLock(file, () async {
          final current = await _loadStateFromFile(host, file, allowMissingSession: true);
          if (_sameLogin(current, state)) await storage.write(key: slot, value: key);
        });
      } finally {
        client.close(force: true);
      }
    } on Object {
      // Enrollment is retried on the next authenticated subscription read.
    }
  }

  Future<_StoredBootstrapState> _resumeWithDeviceKey(
    HostPlatform host, _StoredBootstrapState state, BootstrapFailure failure,
  ) async {
    final storage = _deviceKeyStorage;
    final slot = _deviceKeySlot(host, state);
    final String? key;
    try {
      key = await storage?.read(key: slot);
    } on Object {
      throw AppFirstRuntimeBootstrapper._localReadFailure;
    }
    if (storage == null || key == null || key.isEmpty || state.invitationId.isNotEmpty) {
      if (identical(failure, _missingDeviceSession)) throw failure;
      return _rejectSession(host, state, failure);
    }
    final file = await _stateFile(host);
    const changed = BootstrapFailure('Сессия изменилась. Повтори вход.', code: 'session_changed');
    Future<void> checkLogin() async {
      final current = await _loadStateFromFile(host, file, allowMissingSession: true);
      if (!_sameLogin(current, state) || await storage.read(key: slot) != key) throw changed;
    }
    await _withAppFirstStateFileLock(file, checkLogin);
    final client = _createHttpClient(host);
    try {
      final receipt = await _requestJson(
        method: 'POST', path: '/api/client/session/resume', hostPlatform: host,
        client: client,
        requireHttps: !AppFirstRuntimeBootstrapper._loopbackHosts.contains(Uri.parse(apiBaseUrl).host),
        body: {'install_id': state.installId, 'device_key': key},
      );
      final session = _readMap(receipt['session']);
      final pair = _sessionPairFromResponse(receipt);
      final canonical = _readText(session['canonical_account_id']);
      if (pair == null || pair.refreshToken.isEmpty || canonical.isEmpty ||
          session['scope'] != 'client' ||
          (canonical != state.accountId && _readText(session['account_id']) != state.accountId)) {
        throw const BootstrapFailure('Не удалось подтвердить сессию устройства.', operationalCode: 'API-008');
      }
      return await _withAppFirstStateFileLock(file, () async {
        await checkLogin();
        final next = state.copyWith(sessionToken: pair.accessToken,
          refreshToken: pair.refreshToken, expectsSecureSessionToken: true);
        await _persistStateToFile(hostPlatform: host, file: file, state: next);
        return next;
      });
    } on BootstrapFailure catch (error) {
      if (const {'session_revoked', 'device_revoked', 'device_not_found', 'account_unavailable',
          'account_not_found', 'session_identity_changed'}.contains(error.code)) {
        return _rejectSession(host, state, error);
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }
}
