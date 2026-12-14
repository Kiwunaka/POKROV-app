part of '../../../app_first_runtime_bootstrap.dart';

String? pokrovRenewalCode(Uri uri) {
  if (uri.scheme != 'pokrov' ||
      uri.authority != 'renew' ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.hasFragment) {
    return null;
  }
  return RegExp(r'^code=([A-Za-z0-9_-]{22})$').firstMatch(uri.query)?.group(1);
}

class CheckoutDeviceChoice {
  const CheckoutDeviceChoice(this.changeAt, this.devices);
  final DateTime? changeAt;
  final List<({String id, String label})> devices;

  static CheckoutDeviceChoice? parse(Map<String, dynamic> data) {
    if (data['required'] != true) return null;
    return CheckoutDeviceChoice(
      DateTime.tryParse(_clientText(data['change_at'])),
      [
        for (final device in _clientListOfMaps(data['devices']))
          (id: _clientText(device['id']), label: _clientText(device['name'] ?? device['platform']))
      ],
    );
  }
}

class CheckoutQuote {
  CheckoutQuote.fromJson(Map<String, dynamic> data)
      : token = _clientText(data['offer_token']),
        plan = _clientText(data['plan_code']),
        amount = _clientInt(data['final_price_rub']),
        added = _clientInt(data['added_days']),
        remaining = _clientInt(data['remaining_days']),
        loyalty = _clientInt(data['loyalty_days']),
        referral = _clientInt(data['referral_days']),
        transfer = _clientInt(_clientObjectMap(data['switch_offer'])['reward_days']),
        referralDiscount = data['referral_discount_available'] == true,
        awaitingConnection = data['awaiting_first_connection'] == true,
        devices = _clientInt(data['device_limit']),
        until = DateTime.tryParse(_clientText(data['new_expires_at'])),
        promoEndsAt = DateTime.tryParse(_clientText(data['promo_ends_at'])) {
    if (data['valid'] != true || token.isEmpty || amount <= 0 || data['currency'] != 'RUB') {
      throw BootstrapFailure('Условия изменились. Проверь тариф.', code: _clientText(data['reason_code']));
    }
  }

  final String token, plan;
  final int amount, added, remaining, loyalty, referral, transfer, devices;
  final bool referralDiscount, awaitingConnection;
  final DateTime? until, promoEndsAt;

  bool matches(ClientSubscriptionPlan option) =>
      plan == option.id &&
      amount == option.amount &&
      devices == option.deviceLimit &&
      loyalty == option.loyaltyDays &&
      transfer == option.switchDays &&
      added >= option.days + loyalty;
}

class CheckoutMethod {
  const CheckoutMethod(this.provider, this.code, this.label, this.requiresEmail);

  final String provider, code, label;
  final bool requiresEmail;

  static List<CheckoutMethod> available(Map<String, dynamic> data, String plan) {
    if (data['blocked'] == true) return const [];
    const labels = {
      'sbp': 'СБП',
      'card': 'Карта российского банка',
      'foreign_card': 'Карта иностранного банка',
      'crypto': 'Криптовалюта',
    };
    final choices = <String, CheckoutMethod>{};
    for (final provider in _clientListOfMaps(data['providers'])) {
      final plans = provider['supported_plan_codes'];
      if (provider['supports_public'] == false || plans is! List || !plans.contains(plan)) continue;
      for (final method in _clientListOfMaps(provider['payment_methods'])) {
        if (method['available'] != true) continue;
        final code = _clientText(method['code']);
        final label = labels[code];
        if (label == null) continue;
        // The API orders providers. Display each method only once, as on the site.
        choices.putIfAbsent(
            code,
            () =>
                CheckoutMethod(_clientText(provider['code']), code, label, method['requires_email'] == true));
      }
    }
    return [
      for (final code in labels.keys)
        if (choices[code] case final method?) method
    ];
  }
}

Uri _checkoutUri(Object? raw) {
  final uri = Uri.tryParse(_clientText(raw));
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.port != 443) {
    throw const BootstrapFailure('Не удалось получить ссылку на оплату.');
  }
  return uri;
}

/// Persisted before showing a QR or opening a cashier. The phone never receives
/// an app session. Even after the link expires, its ID still identifies the order.
class CheckoutTicket {
  const CheckoutTicket({
    required this.id,
    required this.url,
    required this.code,
    required this.expiresAt,
    this.plan = '',
    this.amount = 0,
    this.request = false,
    this.promoEndsAt,
    this.referralDiscount = false,
  });

  final String id, code, plan;
  final Uri url;
  final DateTime expiresAt;
  final int amount;
  final bool request, referralDiscount;
  final DateTime? promoEndsAt;

  bool get expired => !DateTime.now().isBefore(expiresAt);

  factory CheckoutTicket.fromJson(Map<String, dynamic> data) {
    final request = data['request'] == true;
    final id = _clientText(request ? data['number'] : data['checkout_id']);
    final url = _checkoutUri(request ? data['url'] : data['checkout_url']);
    final code = _clientText(data['check_code']);
    final expiry = data['expires_at'] == null
        ? DateTime.now().add(Duration(seconds: _clientInt(data['expires_in'])))
        : DateTime.parse(_clientText(data['expires_at']));
    if (!const {'pokrov.space', 'pay.pokrov.space', 'app.pokrov.space'}.contains(url.host) ||
        (request
            ? id.isEmpty
            : !RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
                !RegExp(r'^\d{4}$').hasMatch(code) ||
                (url.queryParameters['checkout_ticket'] ?? '').isEmpty)) {
      throw const BootstrapFailure('Не удалось получить ссылку на оплату.');
    }
    return CheckoutTicket(
        id: id,
        url: url,
        code: code,
        expiresAt: expiry,
        request: request,
        promoEndsAt: DateTime.tryParse(_clientText(data['promo_ends_at'])),
        referralDiscount: data['referral_discount_available'] == true,
        amount: _clientInt(data['amount']),
        plan: _clientText(data['plan_code']));
  }

  Map<String, Object?> toJson() => {
        'request': request,
        if (request) ...{
          'number': id,
          'url': url.toString()
        } else ...{
          'checkout_id': id,
          'checkout_url': url.toString(),
          'check_code': code
        },
        'expires_at': expiresAt.toUtc().toIso8601String(),
        'promo_ends_at': promoEndsAt?.toUtc().toIso8601String(),
        'referral_discount_available': referralDiscount,
        'amount': amount,
        'plan_code': plan,
      };
}

class CheckoutOrder {
  CheckoutOrder.fromJson(Map<String, dynamic> data)
      : state = _clientText(data['state']),
        access = _clientText(data['access_status']),
        ref = _clientText(data['order_ref']),
        plan = _clientText(data['plan_code']),
        amount = _clientInt(data['amount']),
        duplicate = _clientText(data['duplicate_status']),
        receipts = _clientListOfMaps(data['payments']),
        canRetry = data['can_retry'] == true,
        awaitingConnection = data['awaiting_first_connection'] == true,
        needsHelp = data['support_required'] == true,
        ticketId = _clientInt(data['ticket_id']),
        nextPoll = _clientInt(data['next_poll_seconds']),
        graceUntil = DateTime.tryParse(_clientText(data['grace_until'])),
        until = DateTime.tryParse(_clientText(data['access_until']));

  final String state, access, ref, plan, duplicate;
  final int amount, nextPoll, ticketId;
  final bool canRetry, awaitingConnection, needsHelp;
  final List<Map<String, dynamic>> receipts;
  final DateTime? graceUntil, until;

  bool get granted => state == 'paid' && access == 'active' && (until != null || awaitingConnection);
  bool get finished => granted && !const {'choose', 'refund_requested', 'refund_pending'}.contains(duplicate);
}

class CheckoutClient {
  CheckoutClient._(this._app, this._host, this._binding);

  final AppFirstRuntimeBootstrapper _app;
  final HostPlatform _host;
  final _RuntimeStatsBinding _binding;
  final _storage = PokrovSecureStorage();

  static Future<CheckoutClient> connect(AppFirstRuntimeBootstrapper app, HostPlatform host) async {
    final state = await app._loadState(host);
    if (state == null || !state.hasSession || state.accountId.isEmpty) {
      throw const BootstrapFailure('Обнови доступ и повтори.', code: 'login_required');
    }
    return CheckoutClient._(app, host, _RuntimeStatsBinding(state.accountId, state.installId));
  }

  String get _key => 'pokrov.checkout.${_host.name}.${_binding.installId}.${_binding.accountId}';

  Future<CheckoutTicket?> pending() async {
    final raw = await _storage.read(key: _key);
    return raw == null ? null : CheckoutTicket.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> save(CheckoutTicket ticket, {CheckoutQuote? quote}) => _storage.write(
      key: _key,
      value: jsonEncode({
        ...ticket.toJson(),
        if (quote != null && quote.plan == 'start_99') ...{
          'promo_ends_at': quote.promoEndsAt?.toUtc().toIso8601String(),
          'referral_discount_available': quote.referralDiscount,
        },
      }));

  Future<void> clear({bool purchased = false}) async {
    await _storage.delete(key: _key);
    if (purchased) await _storage.delete(key: '$_key.plan');
  }

  Future<String?> selected() => _storage.read(key: '$_key.plan');
  Future<void> select(String plan) => _storage.write(key: '$_key.plan', value: plan);

  Future<Map<String, dynamic>> _api(String path, [Map<String, Object?>? body]) =>
      _app._requestClientJsonWithSession(
        hostPlatform: _host,
        method: body == null ? 'GET' : 'POST',
        path: '/api/$path',
        body: body,
        allowInitialTrial: false,
        requiredBinding: _binding,
        requestTimeoutOverride: const Duration(seconds: 20),
      );

  Future<CheckoutQuote> preview(String plan) async =>
      CheckoutQuote.fromJson(await _api('public/offers/preview', {'plan_code': plan}));

  Future<List<CheckoutMethod>> methods(String plan) async =>
      CheckoutMethod.available(await _api('payments/providers'), plan);

  Future<CheckoutTicket> start(
      {required String platform,
      ClientSubscriptionPlan? plan,
      String? keepDeviceId,
      bool request = false}) async {
    final result = await _api(request ? 'client/payment-requests' : 'client/checkout/start', {
      if (!request) 'platform': platform,
      if (plan != null) ...{'plan_code': plan.id, 'expected_amount_rub': plan.amount},
      if (keepDeviceId != null) 'keep_device_id': keepDeviceId,
    });
    return CheckoutTicket.fromJson(
        {...result, 'request': request, 'plan_code': plan?.id, 'amount': plan?.amount});
  }

  Future<({String token, Uri? cashier})> create(
      CheckoutTicket ticket, CheckoutQuote quote, CheckoutMethod method, String email,
      {String? retryToken}) async {
    // This endpoint authenticates the signed checkout ticket, not the app
    // session. An expired ticket must never trigger logout or a second POST.
    if (!_binding.matches(await _app._loadState(_host))) {
      throw const BootstrapFailure('Аккаунт изменился.', code: 'session_changed');
    }
    final http = _app._createHttpClient(_host);
    final Map<String, dynamic> result;
    try {
      result = await _app._requestJson(
          method: 'POST',
          path: '/api/payments/orders/create-public',
          client: http,
          hostPlatform: _host,
          allowRetries: false,
          requireHttps: true,
          requestTimeoutOverride: const Duration(seconds: 25),
          body: {
            'checkout_ticket': ticket.url.queryParameters['checkout_ticket'],
            'plan_code': ticket.plan,
            'currency': 'RUB',
            'offer_token': quote.token,
            'provider': method.provider,
            'payment_method': method.code,
            if (method.requiresEmail) 'buyer_email': email.trim(),
            if (retryToken != null) 'retry_token': retryToken,
          });
    } finally {
      http.close(force: true);
    }
    final token = _clientText(result['payment_return_token']);
    if (token.isEmpty || result['currency'] != 'RUB' || result['amount_rub'] != ticket.amount) {
      throw const BootstrapFailure('Проверь заказ. Сумма не совпала.');
    }
    return (
      token: token,
      cashier: result['payment_url'] == null ? null : _checkoutUri(result['payment_url'])
    );
  }

  Future<String> resume({CheckoutTicket? ticket, String? ref}) async {
    final data = ticket == null
        ? await _api('payments/orders/resume', {if (ref != null) 'order_ref': ref})
        : ticket.request
            ? await _api('client/payment-requests/${Uri.encodeComponent(ticket.id)}')
            : await _api('client/checkout/status', {'checkout_id': ticket.id});
    return _clientText(data['return_token']);
  }

  Future<({CheckoutTicket ticket, String token})> retryLink(String checkoutId) async {
    final result = await _api('client/checkout/status', {'checkout_id': checkoutId, 'retry_link': true});
    return (ticket: CheckoutTicket.fromJson(result), token: _clientText(result['return_token']));
  }

  Future<CheckoutOrder> status(String token, {String? action}) async {
    final result = await _api(action == null ? 'payments/orders/status' : 'payments/orders/resolve', {
      'return_token': token,
      'cabinet': true,
      if (action != null) 'action': action,
    });
    return CheckoutOrder.fromJson(result);
  }

  Future<bool> requestReminders(String number, bool enabled) async {
    final result = await _api('client/payment-requests/reminders', {'number': number, 'enabled': enabled});
    return result['active'] == true;
  }

  Future<String> renewalPlan(String code) async =>
      _clientText((await _api('payments/checkout/renew/details', {'code': code}))['plan_code']);

  Future<void> approve(String code) async {
    final data = await _api('payments/checkout/renew/approve', {'code': code});
    if (data['ok'] != true) throw const BootstrapFailure('Подтверждение не удалось.');
  }

  Future<Map<String, dynamic>> promo(String code) => _api('promo/redeem', {'code': code, 'source': 'code'});

  Future<void> recordRenewal(String event) async {
    try {
      await _api('events', {'event_name': event, 'source': 'app'});
    } on Object {
      // Analytics cannot block checkout.
    }
  }

  Future<void> notice(String action, String plan) async {
    try {
      await _api(
          'client/notifications/checkout', {'action': action, if (action == 'methods') 'plan_code': plan});
    } on Object {
      // Reminder registration cannot block payment.
    }
  }

  Future<Map<String, dynamic>?> annualOffer() async {
    final data = await _api('payments/annual-saving', {});
    return data['offer'] == null ? null : _clientObjectMap(data['offer']);
  }

  Future<void> viewAnnualOffer(String id) async {
    await _api('payments/annual-saving/view', {'id': id, 'surface': 'app'});
  }
}
