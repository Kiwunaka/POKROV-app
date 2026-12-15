part of '../../../app_first_runtime_bootstrap.dart';

const _phonePairHost = 'app.pokrov.space';
final _deviceLinkId = RegExp(r'^[a-zA-Z0-9_-]{32}$');

String? pokrovDeviceLinkId(Uri uri) {
  if (uri.scheme != 'https' ||
      uri.authority != _phonePairHost ||
      uri.path != '/device-link/' ||
      uri.hasQuery ||
      !_deviceLinkId.hasMatch(uri.fragment)) {
    return null;
  }
  return uri.fragment;
}

Uri deviceLinkBrowserUrl(String requestId, {bool chooseAccount = false}) {
  if (!_deviceLinkId.hasMatch(requestId)) throw const FormatException('Запрос не найден.');
  // The Android verified path is /device-link/ only. A deliberate browser
  // continuation must not immediately launch this app again.
  return Uri(
      scheme: 'https',
      host: _phonePairHost,
      path: '/device-link/browser/',
      queryParameters: chooseAccount ? const {'choose': '1'} : null,
      fragment: requestId);
}

class DeviceFavorites {
  const DeviceFavorites({required this.nodeCodes, required this.countryCodes, this.initialized = true});

  final List<String> nodeCodes;
  final List<String> countryCodes;
  final bool initialized;
}

class DeviceLinkTicket {
  DeviceLinkTicket._(
      this.id, this.url, this.checkCode, this.tvCode, this.phoneCode, this.expiresAt, this.interval, this._receiver);

  final String id;
  final Uri url;
  final String checkCode;
  final String tvCode;
  final String phoneCode;
  final DateTime expiresAt;
  final Duration interval;
  final String _receiver;
  _StoredBootstrapState? _initialState;
  SimpleKeyPair? _transferKey;
  DevicePairingClaimResult? _accepted;
  Map<String, dynamic>? settings;
  bool settingsUnavailable = false;
  bool remindersTransferred = false;

  factory DeviceLinkTicket.fromJson(Map<String, dynamic> data) {
    final id = _clientText(data['request_id']);
    final url = Uri.tryParse(_clientText(data['url']));
    final receiver = _clientText(data['receiver']);
    final check = _clientText(data['check_code']);
    final lifetime = _clientInt(data['expires_in']);
    final tvCode = _clientText(data['tv_code']);
    final phoneCode = _clientText(data['phone_code']);
    if (url == null ||
        pokrovDeviceLinkId(url) != id ||
        receiver.isEmpty ||
        !RegExp(r'^\d{4}$').hasMatch(check) ||
        lifetime <= 0 ||
        (tvCode.isNotEmpty && !RegExp(r'^TV-[A-Z2-9]{4}-[A-Z2-9]{4}$').hasMatch(tvCode)) ||
        (data['purpose'] == 'transfer' && !RegExp(r'^[A-Z2-9]{4}-[A-Z2-9]{4}$').hasMatch(phoneCode))) {
      throw const BootstrapFailure('Не удалось получить QR-код.');
    }
    return DeviceLinkTicket._(id, url, check, tvCode, phoneCode, DateTime.now().add(Duration(seconds: lifetime)),
        Duration(seconds: _clientInt(data['interval']).clamp(2, 15)), receiver);
  }
}

class DeviceReplacement {
  DeviceReplacement.fromJson(Map<String, dynamic> data)
      : name = _clientText(data['name']),
        platform = _clientText(data['platform']),
        current = data['is_current'] == true,
        lastSeen = DateTime.tryParse(_clientText(data['last_seen_at']))?.toLocal(),
        _proof = _clientText(data['replace']);

  final String name;
  final String platform;
  final bool current;
  final DateTime? lastSeen;
  final String _proof;
}

class DeviceLinkReview {
  DeviceLinkReview.fromJson(Map<String, dynamic> data)
      : status = _clientText(data['status']),
        purpose = _clientText(data['purpose']),
        platform = _clientText(data['platform']),
        name = _clientText(data['device_name']),
        account = _clientText(data['account_label']),
        checkCode = _clientText(data['check_code']),
        review = _clientText(data['review']),
        count = _clientInt(data['device_count']),
        limit = data['device_limit'] == null ? null : _clientInt(data['device_limit']),
        existingDevice = data['existing_device'] == true,
        _targetKey = _clientText(data['target_key']),
        replacements = _clientListOfMaps(data['devices'])
            .map(DeviceReplacement.fromJson)
            .where((d) => d._proof.isNotEmpty)
            .toList(growable: false),
        onlyCurrentDevice = switch (data['devices']) {
          [{'is_current': true}] => true,
          _ => false,
        },
        lifetime = data['lifetime'] == true,
        checkout = _clientUri(data['checkout_url']);

  final String status;
  final String purpose;
  final String platform;
  final String name;
  final String account;
  final String checkCode;
  final String review;
  final int count;
  final int? limit;
  final bool existingDevice;
  final String _targetKey;
  final List<DeviceReplacement> replacements;
  final bool onlyCurrentDevice;
  final bool lifetime;
  final Uri? checkout;

  bool get television => platform == 'android_tv' || platform == 'google_tv';
}

class DeviceReplacementLogin {
  DeviceReplacementLogin._(this.ticket, this.review, this._action);
  final DeviceLinkTicket ticket;
  final DeviceLinkReview review;
  final String _action;
}

// Only the two phones can read the single-use settings envelope. The receiver
// keeps its private key in memory for the lifetime of the on-screen request.
Future<SecretKey> _settingsKey(SimpleKeyPair local, List<int> remote, String id) async {
  final secret = await X25519().sharedSecretKey(
    keyPair: local,
    remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
  );
  if ((await secret.extractBytes()).every((b) => b == 0)) throw const FormatException();
  return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: secret, nonce: utf8.encode(id), info: utf8.encode('pokrov-android-settings-v1'),
  );
}

Future<String> _packSettings(String id, String targetKey, Map<String, Object?> settings) async {
  final sender = await X25519().newKeyPair();
  final key = await _settingsKey(sender, base64Url.decode(targetKey), id);
  final box = await AesGcm.with256bits().encrypt(utf8.encode(jsonEncode(settings)), secretKey: key, aad: utf8.encode(id));
  return base64Url.encode([...(await sender.extractPublicKey()).bytes, ...box.concatenation()]);
}

Future<Map<String, dynamic>> _unpackSettings(DeviceLinkTicket ticket, String packed) async {
  final raw = base64Url.decode(packed);
  final key = await _settingsKey(ticket._transferKey!, raw.sublist(0, 32), ticket.id);
  final box = SecretBox.fromConcatenation(raw.sublist(32), nonceLength: 12, macLength: 16);
  final bytes = await AesGcm.with256bits().decrypt(box, secretKey: key, aad: utf8.encode(ticket.id));
  return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
}

/// Only the screen that created a ticket keeps its receiver proof. The phone
/// gets the public identifier and must make a separate authenticated decision.
class DeviceLinkClient {
  DeviceLinkClient(this._app, this._host);
  final AppFirstRuntimeBootstrapper _app;
  final HostPlatform _host;

  Future<Map<String, dynamic>> _post(String route, Map<String, Object?> body) async {
    final http = _app._createHttpClient(_host);
    try {
      return await _app._requestJson(
        method: 'POST',
        path: '/api/client/device-link/$route',
        body: body,
        client: http,
        hostPlatform: _host,
        allowRetries: false,
        requireHttps: true,
        requestTimeoutOverride: const Duration(seconds: 12),
      );
    } finally {
      http.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _signed(String route, Map<String, Object?> body) =>
      _app._requestClientJsonWithSession(
        hostPlatform: _host,
        method: 'POST',
        path: '/api/client/device-link/$route',
        body: body,
        allowInitialTrial: false,
        requestTimeoutOverride: const Duration(seconds: 15),
      );

  static bool validRecoveryCode(String code) => RegExp(r'^PKR-([A-Z2-9]{4}-){2}[A-Z2-9]{4}$').hasMatch(code);

  Future<String> rotateRecoveryCode() async {
    final response = await _app._requestClientJsonWithSession(
      hostPlatform: _host, method: 'POST', path: '/api/client/recovery-code/rotate',
      allowInitialTrial: false, requestTimeoutOverride: const Duration(seconds: 15),
    );
    final code = _clientText(response['recovery_code']);
    if (response['ok'] != true || !validRecoveryCode(code)) {
      throw const BootstrapFailure('Не удалось получить резервный код.');
    }
    return code;
  }

  Future<DeviceFavorites> favorites({
    String? countryCode,
    String? nodeCode,
    bool? selected,
    List<String>? initialNodeCodes,
    List<String>? initialCountryCodes,
  }) async {
    final data = await _signed('favorites', {
      if (countryCode != null) 'country_code': countryCode,
      if (nodeCode != null) 'node_code': nodeCode,
      if (selected != null) 'selected': selected,
      if (initialNodeCodes != null) 'initial_node_codes': initialNodeCodes,
      if (initialCountryCodes != null) 'initial_country_codes': initialCountryCodes,
    });
    final nodes = data['node_codes'];
    final countries = data['country_codes'];
    if (nodes is! List || countries is! List) {
      throw const BootstrapFailure('Не удалось получить избранное.');
    }
    return DeviceFavorites(
      nodeCodes: List<String>.unmodifiable(nodes.cast<String>()),
      countryCodes: List<String>.unmodifiable(countries.cast<String>()),
      initialized: data['initialized'] == true,
    );
  }

  Future<DeviceLinkTicket> start({String purpose = 'login', String platform = 'windows'}) async {
    final file = await _app._stateFile(_host);
    final state = await _withAppFirstStateFileLock(
            file, () => _app._loadStateFromFile(_host, file, allowMissingSession: true)) ??
        await _app._loadOrCreateState(_host);
    final key = purpose == 'transfer' ? await X25519().newKeyPair() : null;
    final body = <String, Object?>{
      'purpose': purpose,
      if (key != null) 'target_key': base64Url.encode((await key.extractPublicKey()).bytes),
      'platform': platform,
      'device_name': await _app._deviceName(_host),
      'os_version': _app._trim(Platform.operatingSystemVersion, 64),
      'app_version': pokrovClientVersion,
    };
    final signed =
        purpose == 'renew' || purpose == 'devices' ||
        (state.hasSession && !_app._sessionAccountProof(state).legacySession);
    final result = signed ? await _signed('start', body) : await _post('start', body);
    final ticket = DeviceLinkTicket.fromJson(result);
    final source = signed ? await _app._loadState(_host) : state;
    if (source == null || source.installId != state.installId || source.accountId != state.accountId) {
      throw const BootstrapFailure('Аккаунт изменился. Получи новый QR-код.', code: 'session_changed');
    }
    ticket._initialState = source;
    ticket._transferKey = key;
    return ticket;
  }

  Future<String> phoneRequest(String code) async {
    final data = await _signed('phone', {'code': code});
    final id = _clientText(data['request_id']);
    if (!_deviceLinkId.hasMatch(id) || data['purpose'] != 'transfer') {
      throw const BootstrapFailure('Проверь код на новом телефоне.');
    }
    return id;
  }

  Future<Map<String, dynamic>> _poll(DeviceLinkTicket ticket, String operation) =>
      _post('poll', {'request_id': ticket.id, 'receiver': ticket._receiver, 'operation': operation});

  Future<String> status(DeviceLinkTicket ticket) async {
    if (ticket._accepted != null) return 'approved';
    return _clientText((await _poll(ticket, 'status'))['status']);
  }

  Future<void> cancel(DeviceLinkTicket ticket) async {
    try {
      final result = await _poll(ticket, 'cancel');
      final staged = ticket._accepted;
      if (result['status'] != 'cancelled' || staged == null || staged.existingDevice) return;
      // The receiving phone saved a pair, but its first use never reached the
      // server. Only a confirmed cancellation can undo this account switch.
      final file = await _app._stateFile(_host);
      await _withAppFirstStateFileLock(file, () async {
        final current = await _app._loadStateFromFile(_host, file, allowMissingSession: true);
        if (current?.installId != staged.installId || current?.accountId != staged.accountId) return;
        await _app._persistStateToFile(hostPlatform: _host, file: file, state: ticket._initialState!);
        await _app._sessionSecretStore.deleteSessionToken(hostPlatform: _host, installId: staged.installId);
      });
    } on Object {
      // Leave local metadata untouched if the server outcome is unknown.
    }
  }

  Future<DevicePairingClaimResult?> receive(DeviceLinkTicket ticket) async {
    if (ticket._accepted != null) return _confirmSaved(ticket);
    final state = ticket._initialState!;
    final file = await _app._stateFile(_host);
    final current = await _withAppFirstStateFileLock(
        file, () => _app._loadStateFromFile(_host, file, allowMissingSession: true));
    _app._requireSamePairingSession(state, current);
    final data = await _poll(ticket, 'receive');
    final status = _clientText(data['status']);
    if (status == 'limit' || status == 'pending') return null;
    final installId = _clientText(data['install_id']);
    if ((status != 'completed' && status != 'delivered') || data['ok'] != true || installId.isEmpty) {
      throw const BootstrapFailure('Этот запрос закрыт. Получи новый QR-код.', code: 'request_closed');
    }
    final packed = _clientText(data['settings_box']);
    if (ticket._transferKey != null && packed.isNotEmpty) {
      try {
        ticket.settings = await _unpackSettings(ticket, packed);
      } on Object {
        ticket.settingsUnavailable = true;
      }
    }
    final receipt = await _app._acceptPairingReceipt(
      hostPlatform: _host,
      file: file,
      state: state,
      requestAccountId: _app._sessionAccountProof(state).accountId,
      pairedInstallId: installId,
      receipt: data,
    );
    if (status == 'completed') return receipt;
    ticket._accepted = receipt;
    ticket._transferKey = null;
    return _confirmSaved(ticket);
  }

  Future<DevicePairingClaimResult> _confirmSaved(DeviceLinkTicket ticket) async {
    final response = await _signed('accept', {'request_id': ticket.id, 'receiver': ticket._receiver});
    if (response['status'] != 'completed') {
      throw const BootstrapFailure('Перенос отменён. Попробуй ещё раз.', code: 'request_closed');
    }
    ticket.remindersTransferred = response['transfer_notices'] == true;
    return ticket._accepted!;
  }

  Future<DeviceReplacementLogin> replacementLogin({String? email, required String code}) async {
    final ticket = await start(platform: _host.name);
    try {
      final proof = await _post('identify', {
        'request_id': ticket.id, 'receiver': ticket._receiver,
        if (email != null) 'email': email, 'code': code,
      });
      final key = _clientText(proof['action_key']);
      if (key.isEmpty) throw const BootstrapFailure('Войди ещё раз.');
      final view = DeviceLinkReview.fromJson(await _post('review', {'request_id': ticket.id, 'action_key': key}));
      return DeviceReplacementLogin._(ticket, view, key);
    } on Object {
      await cancel(ticket);
      rethrow;
    }
  }

  Future<DevicePairingClaimResult> completeLogin(DeviceReplacementLogin login, DeviceReplacement? selected) async {
    final ticket = login.ticket;
    final result = await _post('decide', {
      'request_id': ticket.id, 'action_key': login._action, 'review': login.review.review,
      'approve': true, if (selected != null) 'replace': selected._proof,
    });
    if (result['status'] != 'approved') throw const BootstrapFailure('Список устройств изменился. Войди ещё раз.');
    final receipt = await receive(ticket);
    if (receipt == null) throw const BootstrapFailure('Список устройств изменился. Войди ещё раз.');
    return receipt;
  }

  Future<DeviceLinkReview> replaceDevice(
    String id,
    DeviceLinkReview view,
    DeviceReplacement selected, {
    Map<String, Object?>? settings,
    bool transferNotices = false,
  }) async => DeviceLinkReview.fromJson(await _signed('decide', {
        'request_id': id, 'review': view.review, 'approve': true, 'replace': selected._proof,
        'transfer_notices': transferNotices,
        if (settings != null) 'settings_box': await _packSettings(id, view._targetKey, settings),
      }));

  Future<DeviceLinkReview> progress(String id) async =>
      DeviceLinkReview.fromJson(await _post('review', {'request_id': id}));

  Future<DeviceLinkReview> review(String id) async =>
      DeviceLinkReview.fromJson(await _signed('review', {'request_id': id}));

  Future<DeviceLinkReview> decide(String id, DeviceLinkReview view, {required bool approve}) async =>
      DeviceLinkReview.fromJson(await _signed('decide', {
        'request_id': id,
        'review': view.review,
        'approve': approve,
      }));
}
