part of pokrov_app_shell;

extension _CheckoutNavigation on _PokrovSeedShellState {
  Future<void> _openNativeCheckout({bool restore = false, String? orderRef, String? preferredPlan}) async {
    if (!mounted || _accountSessionChanging || pokrovPrivateClient) return;
    if (_checkoutOpen) {
      final page = _checkoutPage.currentState;
      final code = _websiteRenewalCode;
      if (page != null && page.step == _CheckoutStep.plans && !page.busy && code != null) {
        _websiteRenewalCode = null;
        await page._approve(code);
      }
      return;
    }
    final host = widget.appContext.hostPlatform;
    if (!const {HostPlatform.android, HostPlatform.windows, HostPlatform.linux}.contains(host)) {
      if (!restore) await _openCabinetWithHandoff('/subscription/');
      return;
    }
    final revision = _accountUiRevision;
    final bootstrap = _bootstrapper;
    _checkoutOpen = true;
    try {
      final client = bootstrap is AppFirstRuntimeBootstrapper
          ? await CheckoutClient.connect(bootstrap, host)
          : bootstrap is CheckoutClient
              ? bootstrap as CheckoutClient
              : null;
      if (client == null) return;
      final ticket = await client.pending();
      if (!mounted || revision != _accountUiRevision) return;
      _setCheckoutPending(ticket != null);
      final approval = _websiteRenewalCode;
      if (restore && ticket == null && (approval == null || _subscriptionInfo == null)) return;
      _websiteRenewalCode = null;
      final screen = _CheckoutScreen(
        key: _checkoutPage,
        shell: this,
        client: client,
        initial: ticket,
        orderRef: orderRef,
        preferredPlan: preferredPlan,
        approval: approval,
        revision: revision,
      );
      await Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => _television == null
              ? screen
              : Theme(
                  data: ui
                      .pokrovUiTheme(brightness: Brightness.dark)
                      .copyWith(scaffoldBackgroundColor: _tvInk, focusColor: const Color(0x66ffffff)),
                  child: _TvViewport(child: screen))));
    } on Object {
      if (mounted && revision == _accountUiRevision && (!restore || _websiteRenewalCode != null)) {
        showPokrovSnack(context, 'Не удалось открыть оплату. Обнови доступ и повтори.',
            tone: PokrovSnackTone.danger);
      }
    } finally {
      _checkoutOpen = false;
    }
  }
}

String _rubles(int amount) {
  final digits = amount.toString();
  final text = digits.length < 4
      ? digits
      : '${digits.substring(0, digits.length - 3)} ${digits.substring(digits.length - 3)}';
  return '$text ₽';
}

String _checkoutDate(DateTime value) {
  final date = value.toLocal();
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(date.day)}.${pad(date.month)}.${date.year}, ${pad(date.hour)}:${pad(date.minute)}';
}

String _deviceCount(int count) => switch (count) {
      1 => '1 устройство',
      2 || 3 || 4 => '$count устройства',
      _ => '$count устройств',
    };

String _paymentMethod(String code) => switch (code) {
      'sbp' => 'СБП',
      'card' => 'Карта',
      'foreign_card' => 'Иностранная карта',
      'crypto' => 'Криптовалюта',
      _ => 'Оплата',
    };

List<ClientSubscriptionPlan> _sortCheckoutPlans(List<ClientSubscriptionPlan> plans) {
  final welcome = plans.any((p) => p.id == 'start_99');
  final promotion = plans.where((p) => p.promoPlan && p.id != 'start_99' && p.id != '1_month').firstOrNull;
  final ids = <String>{
    if (welcome) 'start_99',
    '1_month',
    if (!welcome) '3_months',
    if (welcome && promotion != null) promotion.id,
    '12_months',
    for (final p in plans) p.id,
  };
  return [for (final id in ids) ...plans.where((p) => p.id == id)];
}

enum _CheckoutStep { loading, plans, methods, qr, status, approved, error }

class _CheckoutScreen extends StatefulWidget {
  const _CheckoutScreen(
      {super.key,
      required this.shell,
      required this.client,
      required this.revision,
      this.initial,
      this.approval,
      this.preferredPlan,
      this.orderRef});
  final _PokrovSeedShellState shell;
  final CheckoutClient client;
  final int revision;
  final CheckoutTicket? initial;
  final String? approval, orderRef, preferredPlan;

  @override
  State<_CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends State<_CheckoutScreen> with WidgetsBindingObserver {
  _PokrovSeedShellState get shell => widget.shell;
  CheckoutClient get client => widget.client;
  bool get current => mounted && shell.mounted && widget.revision == shell._accountUiRevision;
  bool get tv => shell._television != null;
  bool get desktop => !tv && shell._desktop;
  String get platform => shell._television?.id ?? shell.widget.appContext.hostPlatform.name;
  ClientSubscriptionInfo? get info => shell._subscriptionInfo;
  ClientSubscriptionPlan? get choice => plans.where((p) => p.id == selected).firstOrNull;
  bool get plansReady => plans.isNotEmpty && plans.every((p) => p.amount > 0 && p.days > 0 && p.deviceLimit > 0);
  CheckoutDeviceChoice? get devices => selected == 'start_99' || tv ? info?.startDeviceChoice : null;
  final email = TextEditingController();
  Timer? timer;
  List<ClientSubscriptionPlan> plans = const [];
  String selected = '';
  String? keepDevice;
  String? token;
  CheckoutTicket? ticket;
  CheckoutOrder? order;
  CheckoutQuote? quote;
  List<CheckoutMethod> methods = const [];
  CheckoutMethod? method;
  Uri? cashier;
  _CheckoutStep step = _CheckoutStep.loading;
  String error = '';
  String message = '';
  bool busy = false;
  bool checking = false;
  bool seenAnnual = false;
  bool retry = false;
  bool? reminders;
  bool noInvoice = false;
  Map<String, dynamic>? annual;
  int interval = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ticket = widget.initial;
    _start();
  }

  @override
  void dispose() {
    timer?.cancel();
    email.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    timer?.cancel();
    if (state == AppLifecycleState.resumed && (step == _CheckoutStep.qr || step == _CheckoutStep.status)) {
      unawaited(_check());
    }
  }

  Future<void> _start() async {
    var failedStep = 'Не удалось загрузить тарифы. Попробуй ещё раз.';
    try {
      if (info == null && ticket == null) await shell._refreshSubscriptionInfo();
      if (!current) return;
      plans = _sortCheckoutPlans(info?.plans ?? []);
      if (ticket != null && widget.orderRef == null) {
        selected = ticket!.plan;
        setState(() => step = _CheckoutStep.status);
        await _check();
        return;
      }
      if (widget.orderRef != null) ticket = null;
      if (!tv || widget.orderRef != null) {
        failedStep = widget.orderRef == null
            ? 'Не удалось проверить, есть ли незавершённые платежи. Повтори проверку.'
            : 'Не удалось узнать статус заказа. Повтори проверку.';
        final pending = await client.resume(ref: widget.orderRef);
        if (!current) return;
        if (pending.isNotEmpty) {
          token = pending;
          step = _CheckoutStep.status;
          setState(() {});
          await _check();
          return;
        }
      }
      if (tv) {
        if (devices != null && plans.any((p) => p.id == 'start_99')) {
          setState(() => step = _CheckoutStep.plans);
        } else {
          failedStep = 'Не удалось получить QR-код. Попробуй ещё раз.';
          await _showQr(null);
        }
        return;
      }
      failedStep = 'Не удалось восстановить выбор тарифа. Попробуй ещё раз.';
      final saved = widget.preferredPlan ?? await client.selected();
      if (!current) return;
      selected = saved == null || saved.isEmpty ? plans.firstOrNull?.id ?? '' : saved;
      if (plansReady && choice == null && saved != null) _noLongerAvailable(saved);
      setState(() => step = _CheckoutStep.plans);
      if (widget.approval != null) {
        await _approve(widget.approval!);
      } else if (plans.isNotEmpty) {
        unawaited(_annualSaving());
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current && step == _CheckoutStep.plans && ModalRoute.of(context)?.isCurrent == true) {
            unawaited(client.recordRenewal('renewal_viewed'));
          }
        });
      }
    } on Object catch (failure) {
      if (!current) return;
      setState(() {
        step = _CheckoutStep.error;
        error = switch (failure) {
          BootstrapFailure(code: 'session_changed' || 'login_required') =>
            'Данные входа изменились. Открой раздел «Доступ» ещё раз.',
          BootstrapFailure(apiFailureKind: 'request_tls' || 'origin_tls') =>
            'Не удалось установить безопасное соединение с POKROV. Проверь дату и время на устройстве.',
          BootstrapFailure(
            apiFailureKind: 'request_socket' || 'request_timeout' || 'request_http' ||
                'origin_socket' || 'origin_timeout' || 'origin_http',
          ) ||
          TimeoutException() || SocketException() =>
            'Не удалось связаться с POKROV. Проверь подключение и повтори.',
          _ => failedStep,
        };
      });
    }
  }

  void _noLongerAvailable(String id) {
    selected = '';
    error = id == 'start_99'
        ? 'Приветственный месяц больше недоступен. Выбери другой тариф.'
        : 'Условия изменились. Проверь цену и выбери тариф ещё раз.';
  }

  Future<void> _annualSaving() async {
    bool eligible(String id, int price) =>
        plans.any((p) => p.id == id && p.amount == price && p.discount == 0);
    if (!eligible('1_month', 250) ||
        !eligible('3_months', 700) ||
        !eligible('12_months', 2000) ||
        !plans.any((p) => p.id == '12_months' && p.days == 365 && p.loyaltyDays == 51)) return;
    try {
      final result = await client.annualOffer();
      if (current && result != null) setState(() => annual = result);
    } on Object {
      // The regular price card remains usable without the experiment.
    }
  }

  Future<void> _annualVisible() async {
    if (seenAnnual || annual == null) return;
    seenAnnual = true;
    try {
      await client.viewAnnualOffer(annual!['id'] as String);
    } on Object {
      // A missed impression must not affect checkout.
    }
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy || !current) return;
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await task();
    } on Object catch (failure) {
      if (!current) return;
      final code = failure is BootstrapFailure ? failure.code : '';
      if (ticket != null && step == _CheckoutStep.methods) {
        setState(() {
          step = _CheckoutStep.status;
          error = 'Не удалось получить ответ от кассы. Проверим этот же заказ.';
        });
        await _check();
      } else if (ticket != null) {
        setState(() => error = 'Не удалось сохранить изменение. Проверь заказ и повтори.');
      } else if (const {
            'start_99_already_used',
            'checkout_quote_changed',
            'checkout_plan_inactive',
            'keep_device_required',
            'keep_device_invalid'
          }.contains(code) ||
          (failure is BootstrapFailure && failure.statusCode == 409)) {
        await _refreshPlans();
        if (current)
          setState(() {
            step = _CheckoutStep.plans;
            _noLongerAvailable(code == 'start_99_already_used' ? 'start_99' : '');
          });
      } else {
        setState(() => error = 'Не удалось продолжить. Проверь интернет и повтори.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _refreshPlans() async {
    final ok = await shell._refreshSubscriptionInfo();
    if (!current || !ok) return;
    setState(() {
      annual = null;
      plans = _sortCheckoutPlans(info!.plans);
      if (plansReady && selected.isNotEmpty && choice == null) _noLongerAvailable(selected);
      keepDevice = null;
    });
  }

  Future<void> _choose({bool request = false}) => _run(() async {
        final plan = choice;
        if (plan == null) return;
        if (devices != null && keepDevice == null) {
          setState(() => error = 'Выбери устройство, на котором останется подписка.');
          return;
        }
        await client.select(plan.id);
        final checked = await client.preview(plan.id);
        if (!current) return;
        if (!checked.matches(plan)) {
          throw const BootstrapFailure('Условия изменились.', code: 'checkout_quote_changed');
        }
        quote = checked;
        if (!request) unawaited(client.recordRenewal('renewal_clicked'));
        if (request || desktop) {
          await _showQr(plan, request: request);
        } else {
          await _showMethods();
        }
      });

  Future<void> _showMethods() async {
    final available = await client.methods(selected);
    if (!current) return;
    if (available.isEmpty) {
      setState(() => error = 'Сейчас нет доступных способов оплаты. Попробуй позже.');
      return;
    }
    unawaited(client.notice('methods', selected));
    setState(() {
      methods = available;
      method = null;
      step = _CheckoutStep.methods;
    });
  }

  Future<CheckoutTicket> _beginTicket(ClientSubscriptionPlan? plan, {bool request = false}) async {
    final result = await client.start(
        platform: platform, plan: plan, request: request, keepDeviceId: devices == null ? null : keepDevice);
    await client.save(result, quote: quote);
    noInvoice = false;
    ticket = result;
    if (current) shell._setCheckoutPending(true);
    return result;
  }

  Future<void> _showQr(ClientSubscriptionPlan? plan, {bool request = false}) async {
    await _beginTicket(plan, request: request);
    if (!current) return;
    setState(() {
      step = _CheckoutStep.qr;
    });
    _schedule(6);
  }

  Future<void> _pay() => _run(() async {
        final payment = method!;
        final currentQuote = quote!;
        if (payment.requiresEmail && !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email.text.trim())) {
          setState(() => error = 'Укажи почту для чека или выбери другой способ.');
          return;
        }
        final currentTicket = ticket ?? await _beginTicket(choice!);
        if (!current) return;
        final invoice = await client.create(currentTicket, currentQuote, payment, email.text,
            retryToken: retry ? token : null);
        if (!current) return;
        token = invoice.token;
        cashier = invoice.cashier;
        order = null;
        retry = false;
        setState(() => step = _CheckoutStep.status);
        if (cashier != null) await _launch(cashier!);
        if (current) await _check();
      });

  Future<void> _launch(Uri url) async {
    try {
      if (await shell._launchExternalHandoff(url)) {
        if (current && url == cashier) setState(() => cashier = null);
        return;
      }
    } on Object {
      // A missing browser must leave the same order available in the app.
    }
    if (current) setState(() => error = 'Не удалось открыть браузер. Повтори переход к этому заказу.');
  }

  void _schedule(int seconds) {
    timer?.cancel();
    interval = seconds;
    if (seconds <= 0 || !current) return;
    timer = Timer(Duration(seconds: seconds), () {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) unawaited(_check());
    });
  }

  Future<void> _check({String? action}) async {
    if (checking || !current) return;
    timer?.cancel();
    setState(() => checking = true);
    try {
      final key = token ?? await client.resume(ticket: ticket, ref: widget.orderRef);
      if (!current) return;
      if (key.isEmpty) {
        noInvoice = true;
        error = '';
        if (ticket != null &&
            ticket!.plan.isNotEmpty &&
            plans.isNotEmpty &&
            choice?.amount != ticket!.amount) {
          await client.clear();
          if (!current) return;
          final old = ticket!.plan;
          ticket = null;
          shell._setCheckoutPending(false);
          step = _CheckoutStep.plans;
          _noLongerAvailable(old);
          return;
        }
        if (ticket?.expired == true) {
          await client.clear();
          if (!current) return;
          ticket = null;
          shell._setCheckoutPending(false);
          step = _CheckoutStep.error;
          error = 'Срок ссылки истёк. Счёт не был создан.';
          return;
        }
        if (ticket != null && (desktop || tv || ticket!.request)) step = _CheckoutStep.qr;
        _schedule(6);
        return;
      }
      token = key;
      noInvoice = false;
      final result = await client.status(key, action: action);
      if (!current) return;
      if (retry && step == _CheckoutStep.qr && result.canRetry) {
        _schedule(6);
        return;
      }
      final mustRefresh = result.granted && (order?.granted != true || result.until != order?.until);
      order = result;
      selected = result.plan;
      step = _CheckoutStep.status;
      error = '';
      if (action != null && result.ticketId > 0) message = 'Обращение отправлено. Ответ придёт в поддержку.';
      if (mustRefresh) {
        shell._bonusSummaryRequested = false;
        unawaited(shell._refreshAccountSummary());
      }
      if (result.finished && widget.orderRef == null) {
        if (ticket != null) await client.clear(purchased: true);
        if (current) shell._setCheckoutPending(false);
      } else if (!result.finished) {
        shell._setCheckoutPending(true);
      }
      _schedule(result.nextPoll);
    } on Object {
      if (current) {
        error = 'Пока нет ответа. Повторно платить не нужно.';
        _schedule(10);
      }
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  Future<void> _retry() => _run(() async {
        final previous = order;
        if (previous == null || ticket == null) return;
        await _check();
        if (!current || order?.canRetry != true || error.isNotEmpty) return;
        if (!ticket!.request) {
          final link = await client.retryLink(ticket!.id);
          if (!current) return;
          await client.save(link.ticket, quote: quote);
          if (!current) return;
          token = link.token;
          ticket = link.ticket;
        }
        if (desktop || tv || ticket!.request) {
          retry = true;
          setState(() => step = _CheckoutStep.qr);
          _schedule(6);
          return;
        }
        final latest = await client.preview(previous.plan);
        if (!current) return;
        if (latest.amount != previous.amount || latest.plan != previous.plan) {
          setState(() => error = 'Условия изменились. Обратись за помощью по этому заказу.');
          return;
        }
        quote = latest;
        retry = true;
        await _showMethods();
      });

  Future<void> _editPlan() => _run(() async {
        await _check();
        if (!current || !noInvoice || token != null || error.isNotEmpty) return;
        timer?.cancel();
        await client.clear();
        if (!current) return;
        shell._setCheckoutPending(false);
        ticket = null;
        quote = null;
        message = '';
        await _refreshPlans();
        if (current) setState(() => step = _CheckoutStep.plans);
      });

  Future<void> _requestReminders(bool enabled) => _run(() async {
        final active = await client.requestReminders(ticket!.id, enabled);
        if (!current) return;
        setState(() {
          reminders = enabled;
          message = !enabled
              ? 'Напоминания отключены.'
              : active
                  ? 'Перед продлением напомним близкому за три дня, тебе — за сутки.'
                  : 'Согласие сохранено. Близкий тоже должен подтвердить напоминания.';
        });
      });

  Future<String?> _input({required String title, required String hint, required int length}) async {
    var value = '';
    return showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
              title: Text(title),
              content: TextField(
                autofocus: true,
                autocorrect: false,
                maxLength: length,
                decoration: InputDecoration(labelText: hint),
                onChanged: (text) => value = text.trim(),
                onSubmitted: (text) => Navigator.pop(context, text.trim()),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
                FilledButton(onPressed: () => Navigator.pop(context, value), child: const Text('Проверить')),
              ],
            ));
  }

  Future<void> _promo() async {
    final code = await _input(title: 'Применить скидку', hint: 'Промокод', length: 20);
    if (!current || code == null || code.isEmpty) return;
    await _run(() async {
      try {
        final response = await client.promo(code);
        await _refreshPlans();
        if (!current) return;
        setState(() {
          message = response['promo_reason_code'] == 'better_discount'
              ? 'У тебя уже есть скидка выгоднее. Этот код не потрачен.'
              : 'Промокод принят. Проверь итоговую цену в списке.';
        });
      } on BootstrapFailure catch (failure) {
        if (current)
          setState(() => error = switch (failure.code) {
                'promo_not_found' || 'promo_invalid' => 'Промокод не подошёл. Проверь написание.',
                'promo_expired' || 'promo_inactive' => 'Срок промокода закончился. Текущие цены сохранены.',
                _ => 'Не удалось применить промокод. Проверь его и попробуй снова.',
              });
      }
    });
  }

  Future<void> _approve([String? incoming]) async {
    final code =
        incoming ?? await _input(title: 'Продление на сайте', hint: 'Код с сайта POKROV', length: 22);
    if (!current || code == null) return;
    await _run(() async {
      if (!RegExp(r'^[A-Za-z0-9_-]{22}$').hasMatch(code)) {
        setState(() => error = 'Введи полный код с сайта.');
        return;
      }
      try {
        final id = await client.renewalPlan(code);
        if (!current) return;
        final plan = plans.where((p) => p.id == id).firstOrNull;
        if (plan == null) {
          setState(() => _noLongerAvailable(id));
          return;
        }
        final original = selected;
        setState(() => selected = id);
        final approved = await _confirm(
            'Продлить на сайте?',
            'Подтверди подписку этого аккаунта только для своего заказа на сайте POKROV.'
                '\n\n${plan.title} · ${_deviceCount(plan.deviceLimit)} · ${_rubles(plan.amount)}'
                '\n${_accessMainLabel(shell.widget.appContext, null, null, info)}'
                '\n\nБраузер получит доступ только к продлению. Оплату выберешь на сайте.',
            'Подтвердить');
        if (!current) return;
        if (!approved) {
          setState(() => selected = original);
          return;
        }
        await client.approve(code);
        if (current)
          setState(() {
            step = _CheckoutStep.approved;
            message = '';
          });
      } on BootstrapFailure catch (failure) {
        if (current)
          setState(() => error = failure.statusCode == 410
              ? 'Срок кода истёк. Получи новый код на сайте.'
              : 'Не удалось подтвердить подписку. Повтори или восстанови доступ на сайте.');
      }
    });
  }

  Future<bool> _confirm(String title, String text, String action) async =>
      await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                title: Text(title),
                scrollable: true,
                content: Text(text),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
                  FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
                ],
              )) ??
      false;

  Future<void> _help({bool charged = false}) async {
    final result = order;
    unawaited(client.notice('help', selected));
    if (result == null || result.ticketId > 0) {
      await shell._showSupportHub(initialTicketId: result?.ticketId, human: true);
      return;
    }
    final ok = await _confirm(
        'Передать заказ в поддержку?',
        'Оператор увидит заказ ${result.ref} и результат проверки.'
            '${charged ? " Сообщим, что деньги списались." : ""}',
        'Передать оператору');
    if (current && ok) await _check(action: charged ? 'charged' : 'support');
  }

  void _back() {
    if (busy) return;
    if (step == _CheckoutStep.methods) {
      if (retry) {
        setState(() {
          step = _CheckoutStep.status;
          retry = false;
          error = '';
        });
        unawaited(_check());
      } else {
        setState(() {
          step = _CheckoutStep.plans;
          error = '';
        });
      }
      return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _cancel() async {
    if (busy) return;
    unawaited(client.notice('cancel', selected));
    if (current) Navigator.of(context).pop();
  }

  Widget _devicePicker() {
    final choice = devices!;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('На каком устройстве оставить подписку?',
          style: ui.pokrovTextStyle(context, ui.PokrovText.rowStrong)),
      Text(
          'До конца подарка${choice.changeAt == null ? "" : " (${_checkoutDate(choice.changeAt!)})"} действуют все места. '
          'После него за 100 ₽ останется одно. На тарифе с пятью местами сохранятся все.',
          style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
      for (final item in choice.devices)
        ListTile(
          selected: keepDevice == item.id,
          title: Text(item.label),
          leading: Icon(keepDevice == item.id ? Icons.radio_button_checked : Icons.radio_button_off),
          onTap: busy
              ? null
              : () => setState(() {
                    keepDevice = item.id;
                    error = '';
                  }),
        ),
    ]);
  }

  String _discount(ClientSubscriptionPlan plan) {
    if (plan.discount <= 0) return '';
    final label = switch (plan.discountSource) {
      'referral' => 'За приглашение',
      'promo_code' || 'account_promo' || 'commercial_offer' => 'По акции',
      'reward_wheel' => 'За рулетку',
      _ => 'Скидка',
    };
    return '$label −${_rubles(plan.discount)}';
  }

  ui.PlanOption _option(ClientSubscriptionPlan plan) {
    final saving = plan.id == '12_months' ? annual : null;
    return ui.PlanOption(
      id: plan.id,
      title: plan.id == '12_months' ? 'Год' : plan.title,
      short: '${ruDays(plan.days)} · ${_deviceCount(plan.deviceLimit)}',
      price: _rubles(plan.amount),
      originalPrice: plan.discount > 0 ? _rubles(plan.amount + plan.discount) : '',
      perMonth: plan.loyaltyDays > 0 ? '+${ruDays(plan.loyaltyDays)} за стаж' : 'За стаж — 0 дней',
      saving: saving?['label'] as String? ?? _discount(plan),
      comparison: [
        if (saving != null) saving['comparison'] as String,
        if (plan.switchDays > 0) 'Включено ${ruDays(plan.switchDays)} за переход',
      ].join('\n'),
    );
  }

  Widget _plans() {
    if (tv) {
      return _panel('Подписка с подарком', [
        _devicePicker(),
        ui.PrimaryButton(
            label: 'Продолжить на телефоне',
            onPressed: busy || keepDevice == null ? null : () => _run(() => _showQr(null))),
      ]);
    }
    final welcome = plans.where((p) => p.id == 'start_99').firstOrNull;
    final month = plans.where((p) => p.id == '1_month').firstOrNull;
    final promoEndsAt = choice?.promoEndsAt;
    if (!plansReady) {
      return _panel('Тарифы временно недоступны', [
        const Text('Обнови список через минуту.'),
        ui.PrimaryButton(label: 'Обновить', onPressed: () => _run(_refreshPlans)),
      ]);
    }
    return ui.RenewScreen(
      data: ui.RenewViewData(
        current: _accessMainLabel(shell.widget.appContext, null, null, info),
        plans: plans.map(_option).toList(),
        selectedId: selected,
        introOffer: '',
      ),
      busy: busy,
      error: error,
      onSelect: (id) {
        setState(() {
          selected = id;
          keepDevice = null;
          error = '';
        });
        unawaited(client.select(id).catchError((Object _) {}));
      },
      onAnnualVisible: annual == null ? null : _annualVisible,
      payLabel: desktop ? 'Показать QR-код' : 'Выбрать оплату',
      onPay: () => _choose(),
      onAsk: () => _choose(request: true),
      onBack: _back,
      onActivationCode: () => _showRedeemSheet(context,
          hintCode: shell.widget.appContext.redeemHint,
          onRedeem: (code) => shell._showSeedHandoff('redeem', code)),
      details: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (devices != null) _devicePicker(),
        if (message.isNotEmpty) _message(message),
        if (welcome != null && month != null)
          Text(
              'Первые 30 дней — ${_rubles(welcome.amount)} на одном устройстве. '
              'Продление на пяти устройствах — ${_rubles(month.amount)}'
              '${month.discount > 0 ? " вместо ${_rubles(month.amount + month.discount)}" : ""} за 30 дней. Автосписаний нет.',
              style: ui.pokrovTextStyle(context, ui.PokrovText.body))
        else
          Text('Остаток дней сохранится. Автосписаний нет.',
              style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
        if (promoEndsAt != null && choice?.promoPlan == true)
          Text('Акция до ${_checkoutDate(promoEndsAt)}.',
              style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
        if (choice?.switchUntil case final until?)
          Text('Чтобы получить дни за переход, оплати до ${_checkoutDate(until)}.',
              style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
        Wrap(alignment: WrapAlignment.start, children: [
          ui.LinkButton(label: 'Ввести промокод', onPressed: busy ? null : _promo),
          ui.LinkButton(
              label: 'Уже оплатил другой VPN?',
              onPressed:
                  busy ? null : () => shell._showSeedHandoff('cabinet', '/programs/#competitor_switch')),
          ui.LinkButton(label: 'Подтвердить продление на сайте', onPressed: busy ? null : _approve),
        ]),
      ]),
    );
  }

  Widget _message(String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: ui.PokrovCard(
          color: ui.PokrovColors.accentWash,
          borderColor: ui.PokrovColors.accentBorder,
          padding: const EdgeInsets.all(14),
          child: Text(value, style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle))));

  Widget _summary() {
    final plan = choice!;
    final terms = quote;
    final discount = _discount(plan);
    return ui.PokrovCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(spacing: 12, runSpacing: 4, alignment: WrapAlignment.spaceBetween, children: [
              Text(plan.title, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
              Text(_rubles(plan.amount), style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
            ]),
            const SizedBox(height: 8),
            Text('${ruDays(plan.days)} · ${_deviceCount(plan.deviceLimit)}',
                style: ui.pokrovTextStyle(context, ui.PokrovText.rowStrong)),
            if (discount.isNotEmpty) Text('$discount от ${_rubles(plan.amount + plan.discount)}'),
            if (terms != null) ...[
              if (terms.loyalty > 0) Text('+${ruDays(terms.loyalty)} за стаж'),
              if (terms.referral > 0) Text('+${ruDays(terms.referral)} за приглашение'),
              if (terms.transfer > 0) Text('Включено ${ruDays(terms.transfer)} за переход из другого VPN'),
              const Divider(height: 24),
              Text('Остаток ${ruDays(terms.remaining)} · добавим ${ruDays(terms.added)}'),
              if (terms.awaitingConnection)
                Text('Всего ${ruDays(terms.remaining + terms.added)} с первого подключения.',
                    style: ui.pokrovTextStyle(context, ui.PokrovText.rowStrong))
              else if (terms.until != null)
                Text('Доступ до ${_checkoutDate(terms.until!)}',
                    style: ui.pokrovTextStyle(context, ui.PokrovText.rowStrong)),
              if (terms.referralDiscount && plan.id == 'start_99')
                const Text('Скидка 50 ₽ за приглашение сохранится без ограничения срока.'),
              if (terms.promoEndsAt != null)
                Text(
                    'Скидка ${plan.id == "start_99" ? "на продление " : ""}до ${_checkoutDate(terms.promoEndsAt!)}.'),
            ],
          ],
        ));
  }

  Widget _methods() {
    final payment = method;
    return _panel('Способ оплаты', [
      if (choice != null) _summary(),
      const SizedBox(height: 16),
      for (final item in methods)
        Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: ui.PokrovCard(
              color: payment == item ? ui.PokrovColors.accentWash : ui.PokrovColors.surface,
              borderColor: payment == item ? ui.PokrovColors.accent : ui.PokrovColors.line,
              padding: EdgeInsets.zero,
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
                leading: Icon(switch (item.code) {
                  'sbp' => Icons.account_balance_rounded,
                  'crypto' => Icons.currency_bitcoin_rounded,
                  _ => Icons.credit_card_rounded,
                }),
                selected: payment == item,
                title: Text(item.label),
                subtitle: Text(item.requiresEmail ? 'Нужна почта для чека' : 'Без почты'),
                trailing: Icon(payment == item ? Icons.radio_button_checked : Icons.radio_button_off),
                onTap: busy
                    ? null
                    : () {
                        setState(() {
                          method = item;
                          error = '';
                        });
                        unawaited(client.notice('methods', selected));
                      },
              ),
            )),
      if (payment?.requiresEmail == true)
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: TextField(
              controller: email,
              autocorrect: false,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                  labelText: 'Почта для чека',
                  border: OutlineInputBorder(),
                  helperText: 'Этот адрес не станет способом входа.',
                  helperMaxLines: 2),
            )),
      const SizedBox(height: 12),
      ui.PrimaryButton(
          label: busy ? 'Готовим оплату…' : 'Оплатить ${_rubles(quote!.amount)}',
          onPressed: busy || payment == null ? null : _pay),
      if (!retry) ui.LinkButton(label: 'Отменить оформление', onPressed: busy ? null : _cancel),
    ]);
  }

  Widget _qr() {
    final currentTicket = ticket!;
    if (currentTicket.request) {
      return _panel('Попросить оплатить', [
        if (choice != null) _summary(),
        _message(
            'Заказ № ${currentTicket.id}. Скопируй ссылку и отправь близкому. Он сможет оплатить только твою подписку.'),
        ui.PrimaryButton(
            label: 'Скопировать ссылку',
            icon: Icons.copy_rounded,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: currentTicket.url.toString()));
              if (current) setState(() => message = 'Ссылка скопирована.');
            }),
        ui.LinkButton(label: 'Открыть заказ', onPressed: () => _launch(currentTicket.url)),
        ..._checkActions(),
      ]);
    }
    return Scaffold(
      backgroundColor: tv ? _tvInk : null,
      body: SafeArea(child: LayoutBuilder(builder: (context, bounds) {
        final row = bounds.maxWidth >= 740;
        final side = row
            ? math.min(bounds.maxWidth * .4, (bounds.maxHeight * .74).clamp(290.0, tv ? 520.0 : 400.0))
            : math.min(bounds.maxWidth - 48, 350.0);
        final picture = Semantics(
            label: 'QR-код оплаты заказа',
            image: true,
            child: RepaintBoundary(
              child: DecoratedBox(
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
                child:
                    CustomPaint(size: Size.square(side), painter: _QrPainter(currentTicket.url.toString())),
              ),
            ));
        final info =
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          if (!tv) Align(alignment: Alignment.centerLeft, child: ui.BackCircle(onPressed: _back)),
          const SizedBox(height: 12),
          Text(tv ? 'Продлить на телефоне' : 'Оплати с телефона',
              style: tv
                  ? _tvText(36, weight: FontWeight.w700)
                  : ui.pokrovTextStyle(context, ui.PokrovText.title),
              textScaler: ui.pokrovTitleScaler(context)),
          const SizedBox(height: 12),
          Text(
              tv
                  ? 'Наведи камеру на QR-код. Сверь номер, выбери срок и оплати подписку этого ТВ.'
                  : 'Наведи камеру на QR-код и сверь номер. На телефоне откроется только этот заказ.',
              style: tv ? _tvText(23, color: _tvSecondary) : ui.pokrovTextStyle(context, ui.PokrovText.body)),
          const SizedBox(height: 10),
          Text('№ ${currentTicket.code}',
              style: tv
                  ? _tvText(42, color: _tvMint, weight: FontWeight.w700)
                  : ui.pokrovTextStyle(context, ui.PokrovText.heading)),
          const SizedBox(height: 16),
          if (!row) Center(child: picture),
          if (!tv && choice != null) ...[
            const SizedBox(height: 10),
            _summary(),
          ],
          const SizedBox(height: 12),
          if (!tv)
            ui.PrimaryButton(label: 'Оплатить на компьютере', onPressed: () => _launch(currentTicket.url)),
          if (error.isNotEmpty)
            Text(error, style: tv ? _tvText(18) : ui.pokrovTextStyle(context, ui.PokrovText.body)),
          if (tv) ...[
            FilledButton(
                autofocus: true,
                style: FilledButton.styleFrom(
                    foregroundColor: _tvInk,
                    backgroundColor: _tvMint,
                    minimumSize: const Size(0, 60),
                    textStyle: _tvText(22, weight: FontWeight.w700)),
                onPressed: () => _check(),
                child: Text(checking ? 'Проверяем…' : 'Проверить сейчас')),
            TextButton(onPressed: _back, child: Text('Назад', style: _tvText(22))),
          ] else
            ..._checkActions(),
        ]);
        return Center(
            child: SingleChildScrollView(
          padding: EdgeInsets.all(row ? 32 : 16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120),
            child: row
                ? Row(children: [
                    picture,
                    const SizedBox(width: 40),
                    Expanded(child: info),
                  ])
                : info,
          ),
        ));
      })),
    );
  }

  List<Widget> _checkActions() => [
        if (!tv && ticket != null && token == null)
          ui.LinkButton(label: 'Изменить срок', onPressed: busy || checking ? null : _editPlan),
        if (interval > 0)
          Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('Проверяем каждые $interval сек.', textAlign: TextAlign.center)),
        ui.LinkButton(
            label: checking ? 'Проверяем…' : 'Проверить сейчас', onPressed: checking ? null : _check),
        if (!tv && step == _CheckoutStep.status && order?.granted != true)
          ui.LinkButton(
              label: 'Как проверить оплату', onPressed: () => shell._openHelpGuides(topic: 'payment')),
        ui.LinkButton(label: 'Нужна помощь', onPressed: checking ? null : _help),
      ];

  Widget _status() {
    final result = order;
    final renewalDeadline = quote?.promoEndsAt ?? ticket?.promoEndsAt;
    final success = result?.granted == true;
    final duplicate = result?.duplicate;
    final title = switch (duplicate) {
      'choose' => 'Два списания',
      'refund_requested' => 'Запрос принят',
      'refund_pending' => 'Касса проверяет возврат',
      'refunded' => 'Касса подтвердила возврат',
      'kept' => 'Добавили оба срока',
      _ when success => 'Подписка оплачена',
      _ when noInvoice => 'Счёт пока не создан',
      _ when result?.state == 'paid' && result?.needsHelp == true => 'Платёж получен. Нужна проверка',
      _ when result?.state == 'paid' => 'Платёж получен. Обновляем доступ',
      _ when result?.canRetry == true => 'Оплата не прошла',
      _ when result?.needsHelp == true => 'Нужна проверка оплаты',
      _ => 'Ждём ответ банка',
    };
    return _panel(title, [
      if (result != null)
        Text('Заказ ${result.ref} · ${_rubles(result.amount)}',
            style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle)),
      if (choice != null) Text('${choice!.title} · ${_deviceCount(choice!.deviceLimit)}'),
      if (success) ...[
        _message(result!.awaitingConnection
            ? 'Срок начнётся после первого подключения.'
            : 'Доступ до ${_checkoutDate(result.until!)}.'),
        if (renewalDeadline != null && result.plan == 'start_99')
          Text('Скидка на продление до ${_checkoutDate(renewalDeadline)}.'),
        if ((quote?.referralDiscount ?? ticket?.referralDiscount) == true && result.plan == 'start_99')
          const Text('Скидка 50 ₽ за приглашение сохранена без ограничения срока.'),
      ] else if (result?.canRetry == true) ...[
        _message(
            'Касса подтвердила отказ или отмену. Если деньги списались, сообщи нам до следующей попытки.'),
        if (ticket != null)
          ui.PrimaryButton(
              label: ticket!.request
                  ? 'Вернуться к просьбе'
                  : tv || desktop
                      ? 'Продолжить по QR-коду'
                      : 'Другой способ оплаты',
              onPressed: busy || checking ? null : _retry),
        ui.LinkButton(label: 'Деньги списались', onPressed: checking ? null : () => _help(charged: true)),
      ] else if (noInvoice)
        _message('Касса ещё не получила заказ. Можно проверить ещё раз или вернуться к тарифам.')
      else if (result?.needsHelp == true)
        _message('Обратись в поддержку. Повторно платить не нужно.')
      else ...[
        _message(result?.graceUntil == null
            ? 'Проверим этот заказ автоматически. Повторно платить не нужно.'
            : 'VPN работает до ${_checkoutDate(result!.graceUntil!)}. Повторно платить не нужно.'),
        if (cashier != null && result?.state != 'paid')
          ui.PrimaryButton(label: 'Открыть этот счёт', onPressed: () => _launch(cashier!)),
      ],
      if (duplicate == 'choose') ...[
        const Text('Срок основной покупки сохранится в любом случае.'),
        for (final item in result!.receipts)
          ListTile(
            title: Text(_paymentMethod(item['payment_method']?.toString() ?? '')),
            trailing: Text(item['currency'] == 'RUB'
                ? _rubles((item['amount'] as num).round())
                : '${item["amount"]} ${item["currency"]}'),
          ),
        ui.PrimaryButton(
            label: 'Запросить возврат', onPressed: checking ? null : () => _check(action: 'refund')),
        ui.LinkButton(
            label: 'Оставить дополнительный срок', onPressed: checking ? null : () => _check(action: 'keep')),
      ],
      if (success && duplicate != 'choose') ...[
        const SizedBox(height: 18),
        ui.PrimaryButton(
            label: result!.awaitingConnection ? 'Подключить VPN' : 'Готово',
            onPressed: () {
              Navigator.of(context).pop();
              if (result.awaitingConnection) {
                if (!tv) shell._selectTab(SeedTab.protection);
                if (!shell._connectionManager.retainsProtection) unawaited(shell._toggleRuntimeFromHome());
              }
            }),
        if (ticket?.request == true && reminders != false) ...[
          _message('Можем напоминать близкому о продлении за три дня. Нужны оба согласия. Автосписаний нет.'),
          ui.LinkButton(
              label: reminders == true ? 'Отключить напоминания' : 'Разрешить напоминания',
              onPressed: busy ? null : () => _requestReminders(reminders != true)),
        ],
        if (!tv && info?.emailVerified == false && info?.telegramLinked == false) ...[
          _message('Сохрани доступ, чтобы вернуться на другом устройстве. Это можно сделать позже.'),
          Wrap(children: [
            ui.LinkButton(
                label: 'Добавить почту',
                onPressed: () => _showEmailRecoverySheet(context,
                    appContext: shell.widget.appContext, onOpenHandoff: shell._showSeedHandoff)),
            ui.LinkButton(label: 'Привязать Telegram', onPressed: shell._createTelegramLinkInApp),
            ui.LinkButton(
                label: 'Резервный код', onPressed: () => shell._showSeedHandoff('recovery-code', '')),
          ]),
        ],
      ],
      if (result?.finished != true) ..._checkActions(),
    ]);
  }

  Widget _panel(String title, List<Widget> children) => Scaffold(
        body: SafeArea(
            child: Center(
                child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: tv ? 730 : 540),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Align(alignment: Alignment.centerLeft, child: ui.BackCircle(onPressed: _back)),
                  const SizedBox(height: 12),
                  Text(title,
                      style: tv
                          ? _tvText(36, weight: FontWeight.w700)
                          : ui.pokrovTextStyle(context, ui.PokrovText.title),
                      textScaler: ui.pokrovTitleScaler(context)),
                  const SizedBox(height: 18),
                  if (message.isNotEmpty) _message(message),
                  ...children,
                  if (error.isNotEmpty) _message(error),
                ]),
          ),
        ))),
      );

  @override
  Widget build(BuildContext context) {
    final page = switch (step) {
      _CheckoutStep.loading => const Scaffold(body: Center(child: CircularProgressIndicator())),
      _CheckoutStep.plans => _plans(),
      _CheckoutStep.methods => _methods(),
      _CheckoutStep.qr => _qr(),
      _CheckoutStep.status => _status(),
      _CheckoutStep.approved => _panel('Подписка подтверждена', [
          Text('${choice!.title} · ${_deviceCount(choice!.deviceLimit)}',
              style: ui.pokrovTextStyle(context, ui.PokrovText.rowStrong)),
          _message('Вернись на сайт POKROV. Там проверь сумму и выбери способ оплаты.'),
          ui.PrimaryButton(label: 'Готово', onPressed: _back),
        ]),
      _CheckoutStep.error => _panel(widget.orderRef == null ? 'Оформление подписки' : 'Проверка заказа', [
          ui.PrimaryButton(
              label: 'Повторить',
              onPressed: () {
                setState(() {
                  step = _CheckoutStep.loading;
                  error = '';
                });
                unawaited(_start());
              }),
          ui.LinkButton(label: 'Нужна помощь', onPressed: _help),
        ]),
    };
    return PopScope(
      canPop: !busy && step != _CheckoutStep.methods,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !busy) _back();
      },
      child: page,
    );
  }
}
