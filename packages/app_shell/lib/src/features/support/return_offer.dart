part of pokrov_app_shell;

class _ReturnGiftCard extends StatefulWidget {
  const _ReturnGiftCard({
    super.key,
    required this.care,
    required this.onOpen,
    required this.intro,
    required this.bonusDays,
    required this.onCheckout,
    required this.onRewards,
    required this.onHistory,
  });
  final ClientCare care;
  final Future<void> Function() onOpen;
  final ClientSubscriptionPlan? intro;
  final int bonusDays;
  final Future<void> Function(String?) onCheckout;
  final VoidCallback onRewards;
  final VoidCallback onHistory;
  @override
  State<_ReturnGiftCard> createState() => _ReturnGiftCardState();
}

class _ReturnGiftCardState extends State<_ReturnGiftCard> {
  late Future<ClientReturnOffer> _offer = widget.care.offer();

  @override
  Widget build(BuildContext context) => FutureBuilder<ClientReturnOffer>(
        future: _offer,
        builder: (context, snapshot) {
          final offer = snapshot.data;
          final intro = widget.intro;
          if (offer == null || (!offer.showOffer && !offer.trialEnded)) return const SizedBox.shrink();
          if (offer.paymentPending || offer.supportPending) {
            return ui.PokrovCard(
                child: ui.PokrovEntryRow(
              icon: offer.paymentPending ? Icons.receipt_long_outlined : Icons.forum_outlined,
              title: offer.paymentPending ? 'Проверить оплату' : 'Мои обращения',
              hint: offer.paymentPending
                  ? 'Пока платёж проверяется, повторно платить не нужно'
                  : 'Проверь ответ специалиста',
              onTap: offer.paymentPending ? () => widget.onCheckout(null) : widget.onHistory,
            ));
          }
          final firstOffer = offer.trialEnded && intro != null && intro.days > 0 && intro.price.isNotEmpty;
          if (!offer.showOffer && !firstOffer) return const SizedBox.shrink();
          return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: ui.PokrovCard(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (firstOffer) ...[
                  ui.PokrovEntryRow(
                      icon: Icons.calendar_month_outlined,
                      title:
                          '${ruDays(intro.days)}${intro.loyaltyDays > 0 ? ' + ${intro.loyaltyDays} в подарок' : ''} за ${intro.price}',
                      hint: 'На одном устройстве',
                      onTap: () => widget.onCheckout(intro.id)),
                  if (offer.bonusAvailable)
                    ui.PokrovEntryRow(
                        icon: Icons.send_outlined,
                        title: 'Ещё ${ruDays(widget.bonusDays)} за Telegram',
                        hint: 'Бонус пока не использован',
                        onTap: widget.onRewards),
                  TextButton(onPressed: () => widget.onCheckout(null), child: const Text('Все тарифы')),
                ],
                if (offer.showOffer)
                  ui.PokrovEntryRow(
                    icon: offer.trialSurvey ? Icons.rate_review_outlined : Icons.card_giftcard_rounded,
                    title: offer.trialSurvey
                        ? 'Что помешало продолжить?'
                        : offer.activated
                            ? 'Ещё 3 дня за ответ'
                            : 'Подарок за возвращение',
                    hint: offer.trialSurvey
                        ? 'Короткий опрос по желанию'
                        : offer.activated
                            ? 'Один вопрос о работе POKROV'
                            : '10 дней сразу или 13 дней с ответом',
                    onTap: () async {
                      await widget.onOpen();
                      if (mounted) setState(() => _offer = widget.care.offer());
                    },
                  ),
              ])));
        },
      );
}

class _ReturnOfferPage extends StatefulWidget {
  const _ReturnOfferPage({required this.care, required this.current, required this.onActivated});
  final ClientCare care;
  final bool Function() current;
  final VoidCallback onActivated;

  @override
  State<_ReturnOfferPage> createState() => _ReturnOfferPageState();
}

class _ReturnOfferPageState extends State<_ReturnOfferPage> {
  static const _reasons = {
    'price': 'Цена',
    'speed': 'Скорость',
    'unstable': 'Нестабильная связь',
    'payment': 'Не получилось оплатить',
    'other_vpn': 'Выбрал другой VPN',
    'not_needed': 'Пока нет необходимости',
    'other': 'Другое',
  };
  final _comment = TextEditingController();
  ClientReturnOffer? _offer;
  bool _busy = false;
  bool _answering = false;
  bool _answered = false;
  bool _help = false;
  String? _reason;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final offer = await widget.care.offer(viewed: true);
      if (!mounted || !widget.current()) return;
      setState(() {
        _offer = offer;
        _answering = offer.trialSurvey;
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось проверить условия. Проверь связь и повтори.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _decline() async {
    if (_busy || !widget.current()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.care.declineTrialSurvey();
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось сохранить отказ. Проверь связь и повтори.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || !widget.current() || (_answering && _reason == null)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_offer!.trialSurvey) {
        final help = await widget.care.answerTrial(_reason!, _comment.text);
        if (!mounted || !widget.current()) return;
        setState(() {
          _help = help;
          _answered = true;
          _answering = false;
        });
      } else {
        final offer = await widget.care.activate(
          reason: _answering ? _reason : null,
          comment: _answering ? _comment.text : '',
        );
        if (!mounted || !widget.current()) return;
        setState(() {
          _offer = offer;
          _answered = _answering && offer.activated && !offer.canAnswer;
          _help = offer.help;
          _answering = false;
        });
        if (offer.activated) widget.onActivated();
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Ответ сервера не получен. Проверь связь и повтори.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _gift(BuildContext context, ClientReturnOffer offer) {
    final active = offer.activated;
    return ui.PokrovBanner(
        connected: active,
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(active ? Icons.check_circle_outline : Icons.card_giftcard_rounded,
                  color: Colors.white, size: 25),
              const SizedBox(width: 9),
              Expanded(
                  child: Text(
                      active
                          ? _answered
                              ? 'Спасибо за ответ!'
                              : 'Подарок активирован'
                          : 'С возвращением!',
                      style:
                          const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600))),
            ]),
            const SizedBox(height: 18),
            Text(active ? '${ruDays(offer.days)} доступа' : '10 дней в подарок',
                style: ui.pokrovTextStyle(context, ui.PokrovText.title).copyWith(color: Colors.white)),
            const SizedBox(height: 8),
            Text(
                active
                    ? offer.endsAt == null
                        ? 'Проверь срок в разделе «Доступ».'
                        : 'Доступ до ${_reminderTime(offer.endsAt!)}.'
                    : 'Ответь на один вопрос и получи ещё 3 дня. Оплата не нужна.',
                style: const TextStyle(color: Colors.white, height: 1.4, fontSize: 16)),
            if (!active && offer.extra.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(offer.extra, style: const TextStyle(color: Colors.white, height: 1.4)),
            ],
            if (!active && offer.deadline != null) ...[
              const SizedBox(height: 12),
              Text('Забери до ${_reminderTime(offer.deadline!)}.',
                  style: const TextStyle(color: Colors.white)),
            ],
          ]),
        ));
  }

  @override
  Widget build(BuildContext context) {
    final offer = _offer;
    final trial = offer?.trialSurvey == true;
    final heading = ui.pokrovTextStyle(context, ui.PokrovText.heading);
    return Scaffold(
        appBar: AppBar(title: Text(trial ? 'Пробный доступ' : 'Подарок за возвращение')),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 620),
                  child: ListView(padding: const EdgeInsets.all(20), children: [
                    if (_busy) const LinearProgressIndicator(),
                    if (offer != null) ...[
                      if (offer.paymentPending || offer.supportPending) ...[
                        Text(offer.paymentPending ? 'Сначала проверим оплату' : 'Продолжим с поддержкой',
                            style: heading),
                        FilledButton(
                            onPressed: () =>
                                Navigator.pop(context, offer.paymentPending ? 'payment' : 'history'),
                            child: Text(offer.paymentPending ? 'Проверить оплату' : 'Открыть помощь')),
                      ] else if (_answering) ...[
                        Text('Что помешало продолжить?', style: heading),
                        const SizedBox(height: 8),
                        Text(trial
                            ? 'Ответ по желанию. Можно закрыть этот экран.'
                            : offer.activated
                                ? 'Добавим 3 дня к текущему сроку. Подойдёт любой ответ.'
                                : 'Добавим 13 дней с момента отправки. Подойдёт любой ответ.'),
                        const SizedBox(height: 16),
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final entry in _reasons.entries)
                            ChoiceChip(
                                label: Text(entry.value),
                                selected: entry.key == _reason,
                                onSelected: _busy ? null : (_) => setState(() => _reason = entry.key)),
                        ]),
                        const SizedBox(height: 16),
                        TextField(
                            controller: _comment,
                            minLines: 2,
                            maxLines: 4,
                            maxLength: 500,
                            decoration: const InputDecoration(
                                labelText: 'Комментарий по желанию', border: OutlineInputBorder())),
                        FilledButton(
                            onPressed: _busy || _reason == null ? null : _submit,
                            child: Text(trial
                                ? 'Отправить ответ'
                                : offer.activated
                                    ? 'Получить ещё 3 дня'
                                    : 'Получить 13 дней')),
                        TextButton(
                            onPressed: _busy
                                ? null
                                : () {
                                    if (trial) {
                                      unawaited(_decline());
                                    } else {
                                      setState(() => _answering = false);
                                    }
                                  },
                            child: Text(trial ? 'Пропустить опрос' : 'Отмена')),
                      ] else if (trial && _answered)
                        Text('Спасибо за ответ!', style: heading)
                      else if (offer.activated || offer.available) ...[
                        _gift(context, offer),
                        const SizedBox(height: 20),
                        if (offer.activated) ...[
                          if (offer.canAnswer)
                            ui.PrimaryButton(
                                label: 'Ответить и получить ещё 3 дня',
                                onPressed: _busy ? null : () => setState(() => _answering = true)),
                          const SizedBox(height: 10),
                          ui.SecondaryButton(label: 'Готово', onPressed: () => Navigator.pop(context)),
                        ] else ...[
                          ui.PrimaryButton(label: 'Забрать 10 дней', onPressed: _busy ? null : _submit),
                          const SizedBox(height: 10),
                          ui.SecondaryButton(
                              label: 'Ответить и получить 13 дней',
                              onPressed: _busy ? null : () => setState(() => _answering = true)),
                        ],
                      ] else
                        const Text('Сейчас предложение недоступно. Проверь срок в разделе «Доступ».'),
                      if (_help || _answered && const {'payment', 'speed', 'unstable'}.contains(_reason))
                        Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: ui.SecondaryButton(
                                label: 'Получить помощь', onPressed: () => Navigator.pop(context, 'help'))),
                    ],
                    if (_error != null) ...[
                      Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                      if (_offer == null)
                        FilledButton(onPressed: _busy ? null : _load, child: const Text('Повторить')),
                    ],
                  ]),
                ))));
  }
}
