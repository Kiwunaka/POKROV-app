part of pokrov_app_shell;

class _LinkQr extends StatelessWidget {
  const _LinkQr(this.ticket, {required this.size});
  final DeviceLinkTicket ticket;
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
        image: true,
        label: 'QR-код для подтверждения на телефоне',
        child: DecoratedBox(
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(22)),
          child: CustomPaint(
            size: Size.square(size),
            painter: _QrPainter(ticket.url.toString()),
          ),
        ),
      );
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.url);
  final String url;

  @override
  void paint(Canvas canvas, Size size) {
    final image = qr.QrImage(qr.QrCode.fromData(data: url, errorCorrectLevel: qr.QrErrorCorrectLevel.M));
    // Four unpainted modules on every edge. Square pixel-aligned modules also
    // survive scanning across a scaled Windows desktop or from a TV.
    final unit = (size.shortestSide / (image.moduleCount + 8)).floorToDouble();
    final offset = ((size.shortestSide - unit * image.moduleCount) / 2).floorToDouble();
    final paint = Paint()
      ..color = const Color(0xff09261d)
      ..isAntiAlias = false;
    for (var y = 0; y < image.moduleCount; y++) {
      for (var x = 0; x < image.moduleCount; x++) {
        if (image.isDark(y, x)) {
          canvas.drawRect(Rect.fromLTWH(offset + x * unit, offset + y * unit, unit, unit), paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) => oldDelegate.url != url;
}

class _DeviceLinkScreen extends StatefulWidget {
  const _DeviceLinkScreen({
    super.key,
    required this.links,
    required this.onReceive,
    this.platform = 'windows',
    this.purpose = 'login',
    this.onBack,
    this.onDone,
    this.notice,
  });
  final DeviceLinkClient links;
  final String platform;
  final String purpose;
  final Future<bool> Function(DeviceLinkTicket) onReceive;
  final VoidCallback? onBack;
  final VoidCallback? onDone;
  final Widget? notice;

  @override
  State<_DeviceLinkScreen> createState() => _DeviceLinkScreenState();
}

class _DeviceLinkScreenState extends State<_DeviceLinkScreen> {
  DeviceLinkTicket? _ticket;
  Timer? _timer;
  bool _alternative = false;
  bool _receiving = false;
  String _status = 'loading';
  int _revision = 0;
  bool get _tv => widget.platform == 'android_tv' || widget.platform == 'google_tv';
  bool get _transfer => widget.purpose == 'transfer';
  bool get _login => widget.purpose == 'login' || _transfer;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _timer?.cancel();
    final ticket = _ticket;
    if (ticket != null &&
        !_receiving &&
        !const {'completed', 'expired', 'declined', 'cancelled'}.contains(_status)) {
      unawaited(widget.links.cancel(ticket));
    }
    super.dispose();
  }

  Future<void> _start() async {
    _timer?.cancel();
    final revision = ++_revision;
    final previous = _ticket;
    if (previous != null) unawaited(widget.links.cancel(previous));
    setState(() {
      _ticket = null;
      _status = 'loading';
      _alternative = false;
    });
    final links = widget.links;
    try {
      final result = await links.start(platform: widget.platform, purpose: widget.purpose);
      if (!mounted || revision != _revision) {
        unawaited(links.cancel(result));
        return;
      }
      setState(() {
        _ticket = result;
        _status = 'pending';
      });
      _schedule(result);
    } on Object {
      if (mounted && revision == _revision) setState(() => _status = 'failed');
    }
  }

  void _schedule(DeviceLinkTicket ticket) {
    final remaining = ticket.expiresAt.difference(DateTime.now());
    _timer = Timer(remaining < ticket.interval ? remaining : ticket.interval, () => unawaited(_poll(ticket)));
  }

  Future<void> _poll(DeviceLinkTicket ticket) async {
    if (!mounted || ticket != _ticket || _receiving) return;
    if (!ticket.expiresAt.isAfter(DateTime.now())) {
      setState(() => _status = 'expired');
      return;
    }
    var next = 'pending';
    try {
      next = await widget.links.status(ticket);
      if (!mounted || ticket != _ticket) return;
      if (_login && (next == 'approved' || next == 'delivered' || next == 'completed')) {
        setState(() {
          _receiving = true;
          _status = 'receiving';
        });
        if (await widget.onReceive(ticket)) return;
        next = 'limit';
      } else if (next == 'completed') {
        setState(() => _status = 'completed');
        widget.onDone?.call();
        return;
      }
    } on BootstrapFailure catch (failure) {
      next = const {
        'request_closed',
        'request_missing',
        'device_changed',
        'session_changed',
        'pairing_session_changed',
        'account_changed'
      }.contains(failure.code)
          ? 'expired'
          : 'offline';
    } on Object {
      next = 'offline';
    }
    if (!mounted || ticket != _ticket) return;
    setState(() {
      _receiving = false;
      _status = next == 'pending' && _status == 'limit' ? 'limit' : next;
    });
    if (const {'pending', 'offline', 'limit'}.contains(_status)) _schedule(ticket);
  }

  @override
  Widget build(BuildContext context) {
    final ticket = _ticket;
    final expired = const {'expired', 'declined', 'cancelled', 'failed'}.contains(_status);
    final heading = switch (_status) {
      'failed' => 'Не удалось получить QR-код',
      'expired' || 'cancelled' => 'Запрос истёк',
      'declined' => _login ? 'Вход отклонён' : 'Действие отменено',
      'receiving' => 'Завершаем вход…',
      'completed' => 'Продолжи на телефоне',
      'limit' => 'Все места заняты',
      _ when widget.purpose == 'devices' => 'Мои устройства',
      _ when widget.purpose == 'renew' => 'Продли на телефоне',
      _ when _transfer => 'Перенести доступ',
      _ when _alternative => 'Вход без камеры',
      _ => 'Войди с телефона',
    };
    final details = switch (_status) {
      'failed' || 'offline' => _status == 'failed'
          ? 'Проверь соединение и запроси код ещё раз.'
          : 'Проверяем связь. Если ты уже подтвердил вход, дождись ответа.',
      'limit' => 'На телефоне выбери, какое устройство заменить, и подтверди вход.',
      'expired' || 'cancelled' || 'declined' => 'Получи новый QR-код и повтори подтверждение с телефона.',
      'receiving' => 'Проверяем доступ. VPN можно будет включить отдельно.',
      _ when widget.purpose == 'devices' => 'Отсканируй код, чтобы управлять устройствами с телефона.',
      _ when widget.purpose == 'renew' =>
        'Отсканируй код и выбери срок на телефоне. После оплаты срок обновится здесь.',
      _ when _transfer =>
        'На старом телефоне открой «Мои устройства» и выбери «Перенести на новый телефон».',
      _ when _alternative =>
        'В кабинете на телефоне открой «Устройства» и нажми «Добавить ТВ». Введи код телевизора и сверь цифры на обоих экранах.',
      _ => 'Наведи камеру на QR-код. Сверь цифры на обоих экранах и подтверди вход.',
    };
    const white = Color(0xffffffff);
    final actionStyle = FilledButton.styleFrom(
      foregroundColor: const Color(0xff003c2d),
      backgroundColor: white,
      minimumSize: Size(0, _tv ? 58 : 48),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
      textStyle:
          TextStyle(fontFamily: ui.pokrovFontFamily, fontSize: _tv ? 21 : 16, fontWeight: FontWeight.w700),
    ).copyWith(
        side: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.focused)
            ? const BorderSide(color: Color(0xffffb343), width: 4)
            : BorderSide.none));
    return PopScope(
      canPop: !_receiving && !_alternative && widget.onBack == null,
      onPopInvokedWithResult: (popped, _) {
        if (popped || _receiving) return;
        if (_alternative) {
          setState(() => _alternative = false);
        } else {
          widget.onBack?.call();
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xff042f27),
        body: SafeArea(child: LayoutBuilder(builder: (context, bounds) {
          final compact = bounds.maxWidth < 710 ||
              (bounds.maxWidth < 930 && MediaQuery.textScalerOf(context).scale(16) > 24);
          final padding = compact ? 20.0 : (bounds.maxWidth * .052).clamp(28.0, 100.0);
          final side = math.min(compact ? bounds.maxWidth - padding * 2 : bounds.maxWidth * .34,
              _transfer ? (bounds.maxHeight * .35).clamp(195.0, 320.0)
                  : (bounds.maxHeight * .54).clamp(225.0, _tv ? 472.0 : 350.0));
          final graphic = expired
              ? Icon(_status == 'declined' ? Icons.close_rounded : Icons.qr_code_rounded,
                  size: math.min(side, 155), color: white)
              : ticket == null || _receiving
                  ? const Center(child: CircularProgressIndicator(color: white))
                  : _alternative
                      ? Container(
                          padding: const EdgeInsets.all(24),
                          decoration: BoxDecoration(color: white, borderRadius: BorderRadius.circular(22)),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            const Text('Код телевизора',
                                style: TextStyle(fontSize: 20, color: Color(0xff00412c))),
                            const SizedBox(height: 12),
                            FittedBox(
                                child: Text(ticket.tvCode,
                                    style: const TextStyle(
                                        fontFamily: ui.pokrovDisplayFontFamily,
                                        fontSize: 36,
                                        fontWeight: FontWeight.w700,
                                        color: Color(0xff00412c)))),
                          ]),
                        )
                      : RepaintBoundary(child: _LinkQr(ticket, size: side));
          final actions =
              Wrap(spacing: 10, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (expired)
              FilledButton.icon(
                  autofocus: true,
                  onPressed: _start,
                  style: actionStyle,
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Получить новый QR-код')),
            if (_tv && _login && ticket != null && ticket.tvCode.isNotEmpty && !expired)
              FilledButton.icon(
                  autofocus: true,
                  style: actionStyle,
                  onPressed: _receiving ? null : () => setState(() => _alternative = !_alternative),
                  icon: Icon(_alternative ? Icons.qr_code_rounded : Icons.keyboard_outlined),
                  label: Text(_alternative ? 'Показать QR-код' : 'Без камеры')),
            if (widget.onBack != null)
              FilledButton.icon(
                autofocus: !expired,
                style: actionStyle,
                onPressed: _receiving ? null : widget.onBack,
                icon: const Icon(Icons.arrow_back_rounded),
                label: const Text('Назад'),
              ),
          ]);
          final explanation =
              Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Semantics(
                liveRegion: true,
                header: true,
                child: Text(heading,
                    style: TextStyle(
                        fontFamily: ui.pokrovDisplayFontFamily,
                        fontWeight: FontWeight.w700,
                        height: 1.16,
                        color: white,
                        letterSpacing: -1,
                        fontSize: compact
                            ? 26
                            : _tv
                                ? 44
                                : 34))),
            const SizedBox(height: 16),
            Text(details,
                style: TextStyle(
                    fontFamily: ui.pokrovFontFamily,
                    color: white,
                    height: 1.4,
                    fontSize: compact
                        ? 16
                        : _tv
                            ? 23
                            : 19,
                    fontWeight: FontWeight.w500)),
            if (ticket != null && !expired && !_receiving) ...[
              if (_transfer) ...[
                const SizedBox(height: 16),
                const Text('Код для ввода вручную', style: TextStyle(color: white, fontSize: 15)),
                SelectableText(ticket.phoneCode, key: const ValueKey('phone-transfer-code'),
                    style: const TextStyle(color: white, fontSize: 24, letterSpacing: 2, fontWeight: FontWeight.w700)),
              ],
              const SizedBox(height: 24),
              Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 16, children: [
                Text('Код для сверки', style: TextStyle(color: white, fontSize: _tv ? 21 : 16)),
                Text(ticket.checkCode,
                    key: const ValueKey('link-check-code'),
                    style: TextStyle(
                        fontFamily: ui.pokrovDisplayFontFamily,
                        letterSpacing: 4,
                        fontSize: _tv ? 30 : 23,
                        fontWeight: FontWeight.w700,
                        color: white)),
              ]),
            ],
            if (widget.notice != null) Padding(padding: const EdgeInsets.only(top: 14), child: widget.notice),
            if (!compact || expired) ...[const SizedBox(height: 23), actions],
          ]);
          return CustomPaint(
              painter: const _LinkBackground(),
              child: SingleChildScrollView(
                padding: EdgeInsets.all(padding),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: math.max(0, bounds.maxHeight - padding * 2)),
                  child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              const Row(mainAxisSize: MainAxisSize.min, children: [
                                ui.PokrovMark(size: 34, color: white),
                                SizedBox(width: 8),
                                Text('POKROV',
                                    style: TextStyle(
                                        fontFamily: ui.pokrovDisplayFontFamily,
                                        color: white,
                                        fontSize: 19,
                                        fontWeight: FontWeight.w700)),
                              ]),
                              if (!compact)
                                Text(
                                    _tv
                                        ? widget.platform == 'google_tv'
                                            ? 'Google TV'
                                            : 'Android TV'
                                        : 'Windows',
                                    style: TextStyle(
                                        fontSize: _tv ? 22 : 16, color: white, fontWeight: FontWeight.w700)),
                            ]),
                        const SizedBox(height: 24),
                        if (!compact)
                          Row(children: [
                            Expanded(child: explanation),
                            const SizedBox(width: 42),
                            SizedBox(width: side, child: Center(child: graphic)),
                          ])
                        else ...[
                          explanation,
                          if (!expired) ...[
                            const SizedBox(height: 18),
                            Center(child: graphic),
                            const SizedBox(height: 18),
                            actions,
                          ],
                        ],
                        const SizedBox(height: 16),
                      ]),
                ),
              ));
        })),
      ),
    );
  }
}

class _LinkBackground extends CustomPainter {
  const _LinkBackground();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment(-.9, -.6),
            end: Alignment(1.13, .82),
            colors: [Color(0xff032e26), Color(0xff004333), Color(0xff008457), Color(0xff8aebc4)],
            stops: [0, .48, .82, 1],
          ).createShader(Offset.zero & size));
    for (int i = 0; i < 21; i++) {
      final y = size.height;
      final x = size.width;
      final t = i / 21;
      canvas.drawPath(
          Path()
            ..moveTo(0, y * (.64 + t * .1))
            ..cubicTo(.35 * x, .36 * y, .6 * x, (1.3 - t * .3) * y, x, (.28 + t * .54) * y),
          Paint()
            ..color = Colors.white.withValues(alpha: .065)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.3);
    }
  }

  @override
  bool shouldRepaint(_LinkBackground oldDelegate) => false;
}

class _PhoneLinkReview extends StatefulWidget {
  const _PhoneLinkReview(
      {required this.id, required this.links, required this.onBrowser, required this.onDevices,
       required this.onLoginProgress, required this.exportSettings});

  final String id;
  final DeviceLinkClient links;
  final Future<bool> Function(Uri) onBrowser;
  final Future<void> Function() onDevices;
  final ValueChanged<bool> onLoginProgress;
  final Map<String, Object?> Function() exportSettings;

  @override
  State<_PhoneLinkReview> createState() => _PhoneLinkReviewState();
}

class _PhoneLinkReviewState extends State<_PhoneLinkReview> {
  DeviceLinkReview? _view;
  bool _busy = false;
  bool _resuming = false;
  String? _error;
  Timer? _timer;
  Uri? _checkout;
  bool _withSettings = true;
  bool _transferNotices = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool? approve, DeviceReplacement? replace}) async {
    if (_busy) return;
    _timer?.cancel();
    final before = _view;
    final onLoginProgress = widget.onLoginProgress;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = replace != null
          ? await widget.links.replaceDevice(widget.id, before!, replace,
              settings: before.purpose == 'transfer' && _withSettings ? widget.exportSettings() : null,
              transferNotices: _transferNotices)
          : approve != null
              ? await widget.links.decide(widget.id, before!, approve: approve)
              : before?.status == 'approved' || before?.status == 'delivered'
                  ? await widget.links.progress(widget.id)
                  : await widget.links.review(widget.id);
      if (result.purpose == 'login' && result.status != before?.status &&
          (result.status == 'approved' || result.status == 'completed')) {
        onLoginProgress(result.status == 'completed');
      }
      if (!mounted) return;
      _view = result;
      if (result.status == 'approved' || result.status == 'delivered') {
        _timer = Timer(const Duration(seconds: 4), () => unawaited(_load()));
      }
      final url = result.checkout;
      if (url != null && result.status == 'completed' && result.purpose == 'renew') {
        if (url.scheme != 'https' || !const {'pay.pokrov.space', 'pokrov.space'}.contains(url.host)) {
          _error = 'Не удалось открыть оплату. Покажи новый QR-код на ТВ.';
        } else {
          _checkout = url;
          await _open(url);
        }
      }
    } on BootstrapFailure catch (failure) {
      if (!mounted) return;
      if (failure.code == 'fresh_auth_required') {
        await _open(deviceLinkBrowserUrl(widget.id, chooseAccount: true));
      } else if (failure.statusCode == 401 || failure.code == 'login_required') {
        _view = DeviceLinkReview.fromJson({'status': 'sign_in'});
      } else {
        _error = switch (failure.code) {
          'request_missing' || 'request_closed' => 'Запрос закрыт. Покажи новый QR-код на устройстве.',
          'account_changed' || 'session_changed' => 'Аккаунт изменился. Обнови данные и сверь код ещё раз.',
          _ => 'Не удалось проверить запрос. Проверь соединение и обнови данные.',
        };
      }
    } on Object {
      if (mounted) _error = 'Не удалось проверить запрос. Проверь соединение и обнови данные.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(Uri url) async {
    try {
      if (await widget.onBrowser(url)) {
        if (mounted) Navigator.pop(context);
        return;
      }
    } on Object {
      // The user can retry in the same sheet without authorizing another request.
    }
    if (mounted) setState(() => _error = 'Не удалось открыть браузер. Повтори переход.');
  }

  Future<void> _devices() async {
    await widget.onDevices();
    if (!mounted) return;
    _resuming = true;
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final data = _view;
    final status = data?.status;
    final transfer = data?.purpose == 'transfer';
    final login = data?.purpose == 'login' || data?.purpose == '' || transfer;
    final devices = data?.purpose == 'devices';
    final ready = status == 'ready';
    final full = status == 'limit';
    final onlyPhone = full && data?.onlyCurrentDevice == true && data?.replacements.isEmpty == true;
    final profile = status == 'wrong_account' || status == 'sign_in';
    final tv = data?.television == true;
    final target = transfer ? 'нового телефона' : tv ? 'ТВ' : 'ПК';
    final title = switch (status) {
      'limit' => 'Все места заняты',
      'approved' || 'delivered' => 'Ждём ответ от $target',
      'phone_required' => 'Открой POKROV на старом телефоне',
      'completed' => login ? 'Вход подтверждён' : 'Готово',
      'declined' => 'Запрос отклонён',
      'expired' || 'cancelled' => 'Запрос закрыт',
      'sign_in' => 'Войди для подтверждения',
      'wrong_account' => 'ТВ связан с другим аккаунтом',
      'ready' when devices => 'Мои устройства',
      'ready' when transfer => 'Перенести доступ?',
      'ready' when !login => data!.lifetime ? 'Бессрочный доступ' : 'Продление на ТВ',
      'ready' => tv ? 'Это твой телевизор?' : 'Это твой компьютер?',
      _ => _error == null ? 'Проверяем запрос…' : 'Проверь соединение',
    };
    final primary = transfer ? 'Подтвердить перенос' : full
        ? onlyPhone ? 'Посмотреть устройства' : 'Выбрать устройство'
        : devices
            ? 'Открыть устройства'
            : !login
                ? 'Выбрать срок'
                : _resuming
                    ? 'Продолжить вход на $target'
                    : 'Подтвердить вход';
    final prompt = transfer
        ? 'Сверь названия телефонов и цифры. Старый телефон потеряет доступ, когда новый подтвердит вход.'
        : login
        ? 'Сверь код на обоих экранах. Подтверди вход, только если узнаёшь устройство.'
        : devices
            ? 'Изменения затронут только выбранный аккаунт.'
            : data?.lifetime == true
                ? 'Продление не требуется.'
                : 'Сверь код и выбери срок на телефоне.';
    final tokens = PokrovPalette.of(context);
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(18, 0, 18, 22 + MediaQuery.viewPaddingOf(context).bottom),
      child:
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        ui.PokrovBanner(
            child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Row(mainAxisSize: MainAxisSize.min, children: [
              ui.PokrovMark(color: Colors.white, size: 26),
              SizedBox(width: 8),
              Flexible(
                  child: Text('POKROV',
                      style: TextStyle(
                          fontFamily: ui.pokrovDisplayFontFamily,
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                          color: Colors.white))),
            ]),
            const SizedBox(height: 12),
            Semantics(
                header: true,
                liveRegion: true,
                child: Text(title,
                    style: const TextStyle(
                        fontFamily: ui.pokrovDisplayFontFamily,
                        fontSize: 21,
                        height: 1.25,
                        color: Colors.white,
                        fontWeight: FontWeight.w700))),
            if (ready || full) ...[
              const SizedBox(height: 8),
              Text(
                  onlyPhone
                      ? 'Место занято этим телефоном. Для входа на $target освободи место через кабинет или выбери другой аккаунт.'
                      : full
                      ? 'Выбери старое устройство. Оно потеряет доступ только после входа на новом. Срок и число мест сохранятся.'
                      : prompt,
                  style: const TextStyle(
                      fontFamily: ui.pokrovFontFamily,
                      fontWeight: FontWeight.w500,
                      fontSize: 15,
                      height: 1.4,
                      color: Colors.white)),
            ],
          ]),
        )),
        const SizedBox(height: 16),
        if (ready || full) ...[
          ui.PokrovCard(
              padding: const EdgeInsets.all(18),
              child: Column(children: [
                Icon(transfer ? Icons.smartphone_rounded : tv ? Icons.tv_rounded : Icons.desktop_windows_rounded, color: tokens.accent),
                if (transfer && data!.replacements.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('С этого телефона · ${data.replacements.single.name}', textAlign: TextAlign.center),
                  const Icon(Icons.arrow_downward_rounded),
                  const Text('На новый телефон'),
                ],
                const SizedBox(height: 6),
                Text(data!.name,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                Text('Аккаунт · ${data.account}', textAlign: TextAlign.center),
                const SizedBox(height: 12),
                Text(data.checkCode,
                    key: const ValueKey('phone-link-check'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontFamily: ui.pokrovDisplayFontFamily,
                        fontSize: 29,
                        letterSpacing: 4,
                        color: tokens.ink,
                        fontWeight: FontWeight.w700)),
                const SizedBox(height: 10),
                Text(
                    data.existingDevice && login
                        ? 'Это устройство уже занимает место'
                        : data.limit == null
                            ? 'Без ограничения устройств'
                            : 'Занято мест · ${data.count} из ${data.limit}',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: tokens.muted)),
              ])),
          if (transfer) ...[
            CheckboxListTile(
              contentPadding: EdgeInsets.zero, value: _withSettings, title: const Text('Предложить мои настройки'),
              subtitle: const Text('На новом телефоне можно проверить и изменить выбор.'),
              onChanged: _busy ? null : (v) => setState(() => _withSettings = v == true),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero, value: _transferNotices, title: const Text('Перенести напоминания'),
              subtitle: const Text('Если они приходят сюда, отправлять их на новый телефон.'),
              onChanged: _busy ? null : (v) => setState(() => _transferNotices = v == true),
            ),
          ],
          const SizedBox(height: 14),
        ] else if (profile)
          const Text('Войди в кабинете только для этого действия. Аккаунт и VPN на телефоне сохранятся.')
        else if (status == 'expired' || status == 'cancelled')
          Text('Покажи новый QR-код на $target и отсканируй его телефоном.')
        else if (status == 'completed' && transfer)
          const Text('Доступ перенесён. Продолжи на новом телефоне.')
        else if (status == 'completed' && login)
          Text('На $target нажми «Подключить», чтобы включить VPN.'),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null) ...[
          Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(_error!, style: TextStyle(color: tokens.danger))),
          FilledButton(
              onPressed: _busy ? null : () => _checkout != null ? _open(_checkout!) : _load(),
              child: Text(_checkout != null ? 'Перейти к оплате' : 'Обновить данные')),
        ] else if (ready || full) ...[
          if (login || devices || data!.lifetime == false)
            FilledButton(
                key: const ValueKey('phone-link-confirm'),
                onPressed: _busy
                    ? null
                    : () async {
                        if (transfer && data!.replacements.length == 1) {
                          await _load(replace: data.replacements.single);
                        } else if (full && data!.replacements.isNotEmpty) {
                          final selected = await _chooseReplacement(context, data);
                          if (mounted && selected != null) await _load(replace: selected);
                        } else if (full || devices) {
                          await _devices();
                          if (mounted && devices && _view?.status == 'ready') await _load(approve: true);
                        } else {
                          await _load(approve: true);
                        }
                      },
                style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
                child: Text(primary)),
          if (login)
            TextButton(onPressed: _busy ? null : () => _load(approve: false), child: const Text('Отклонить')),
        ],
        if (!transfer && (profile || ((ready || full) && login)))
          OutlinedButton(
              onPressed: _busy ? null : () => _open(deviceLinkBrowserUrl(widget.id, chooseAccount: true)),
              child: Text(profile
                  ? devices
                      ? 'Войти для управления'
                      : login
                          ? 'Войти в кабинет'
                          : 'Войти для продления'
                  : 'Другой аккаунт')),
        if (!ready && !full && !_busy)
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Закрыть')),
      ]),
    );
  }
}
