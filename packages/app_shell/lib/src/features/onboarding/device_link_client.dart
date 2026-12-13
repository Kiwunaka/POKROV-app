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

class DeviceLinkTicket {
  DeviceLinkTicket._(
      this.id, this.url, this.checkCode, this.tvCode, this.expiresAt, this.interval, this._receiver);

  final String id;
  final Uri url;
  final String checkCode;
  final String tvCode;
  final DateTime expiresAt;
  final Duration interval;
  final String _receiver;
  _StoredBootstrapState? _initialState;

  factory DeviceLinkTicket.fromJson(Map<String, dynamic> data) {
    final id = _clientText(data['request_id']);
    final url = Uri.tryParse(_clientText(data['url']));
    final receiver = _clientText(data['receiver']);
    final check = _clientText(data['check_code']);
    final lifetime = _clientInt(data['expires_in']);
    final tvCode = _clientText(data['tv_code']);
    if (url == null ||
        pokrovDeviceLinkId(url) != id ||
        receiver.isEmpty ||
        !RegExp(r'^\d{4}$').hasMatch(check) ||
        lifetime <= 0 ||
        (tvCode.isNotEmpty && !RegExp(r'^TV-[A-Z2-9]{4}-[A-Z2-9]{4}$').hasMatch(tvCode))) {
      throw const BootstrapFailure('Не удалось получить QR-код.');
    }
    return DeviceLinkTicket._(id, url, check, tvCode, DateTime.now().add(Duration(seconds: lifetime)),
        Duration(seconds: _clientInt(data['interval']).clamp(2, 15)), receiver);
  }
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
  final bool onlyCurrentDevice;
  final bool lifetime;
  final Uri? checkout;

  bool get television => platform == 'android_tv' || platform == 'google_tv';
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

  Future<DeviceLinkTicket> start({String purpose = 'login', String platform = 'windows'}) async {
    final file = await _app._stateFile(_host);
    final state = await _withAppFirstStateFileLock(
            file, () => _app._loadStateFromFile(_host, file, allowMissingSession: true)) ??
        await _app._loadOrCreateState(_host);
    final body = <String, Object?>{
      'purpose': purpose,
      'platform': platform,
      'device_name': await _app._deviceName(_host),
      'os_version': _app._trim(Platform.operatingSystemVersion, 64),
      'app_version': pokrovClientVersion,
    };
    final signed =
        purpose != 'login' || (state.hasSession && !_app._sessionAccountProof(state).legacySession);
    final result = signed ? await _signed('start', body) : await _post('start', body);
    final ticket = DeviceLinkTicket.fromJson(result);
    final source = signed ? await _app._loadState(_host) : state;
    if (source == null || source.installId != state.installId || source.accountId != state.accountId) {
      throw const BootstrapFailure('Аккаунт изменился. Получи новый QR-код.', code: 'session_changed');
    }
    ticket._initialState = source;
    return ticket;
  }

  Future<Map<String, dynamic>> _poll(DeviceLinkTicket ticket, String operation) =>
      _post('poll', {'request_id': ticket.id, 'receiver': ticket._receiver, 'operation': operation});

  Future<String> status(DeviceLinkTicket ticket) async =>
      _clientText((await _poll(ticket, 'status'))['status']);

  Future<void> cancel(DeviceLinkTicket ticket) async {
    try {
      await _poll(ticket, 'cancel');
    } on Object {
      // The unclaimed request expires and no device is issued without a receiver.
    }
  }

  Future<DevicePairingClaimResult?> receive(DeviceLinkTicket ticket) async {
    final state = ticket._initialState!;
    final file = await _app._stateFile(_host);
    final current = await _withAppFirstStateFileLock(
        file, () => _app._loadStateFromFile(_host, file, allowMissingSession: true));
    _app._requireSamePairingSession(state, current);
    final data = await _poll(ticket, 'receive');
    final status = _clientText(data['status']);
    if (status == 'limit' || status == 'pending') return null;
    final installId = _clientText(data['install_id']);
    if (status != 'completed' || data['ok'] != true || installId.isEmpty) {
      throw const BootstrapFailure('Этот запрос закрыт. Получи новый QR-код.', code: 'request_closed');
    }
    return _app._acceptPairingReceipt(
      hostPlatform: _host,
      file: file,
      state: state,
      requestAccountId: _app._sessionAccountProof(state).accountId,
      pairedInstallId: installId,
      receipt: data,
    );
  }

  Future<DeviceLinkReview> review(String id) async =>
      DeviceLinkReview.fromJson(await _signed('review', {'request_id': id}));

  Future<DeviceLinkReview> decide(String id, DeviceLinkReview view, {required bool approve}) async =>
      DeviceLinkReview.fromJson(await _signed('decide', {
        'request_id': id,
        'review': view.review,
        'approve': approve,
      }));
}
