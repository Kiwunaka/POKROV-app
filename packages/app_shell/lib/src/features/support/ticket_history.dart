part of pokrov_app_shell;

extension _TicketNavigation on _PokrovSeedShellState {
  Future<void> _openTicketHistory() async {
    final owner = _accountUiRevision;
    final id = await Navigator.of(context).push<int>(MaterialPageRoute(
      builder: (context) => _TicketHistory(
        service: _supportTicketService,
        outbox: _supportOutbox,
        platform: widget.appContext.hostPlatform,
      ),
    ));
    if (mounted && id != null && owner == _accountUiRevision) {
      await _showSupportHub(initialTicketId: id == 0 ? null : id);
    }
  }

  void _openHelpGuides({String topic = 'connect'}) {
    final platform = widget.appContext.hostPlatform;
    final guide = switch (platform) {
      HostPlatform.android => 'start-android',
      HostPlatform.windows => 'start-windows',
      _ => 'start-ubuntu',
    };
    final system = platform == HostPlatform.linux ? 'Ubuntu Desktop' : platform.label;
    final topics = [
      (
        'connect',
        'Подключение на $system',
        'На экране «Защита» нажми «Подключить». '
            'Если система попросит разрешение на VPN, подтверди его. Затем нажми «Проверить соединение» в разделе «Помощь».',
        '$guide/#step-3'
      ),
      (
        'account',
        'Войти на другом устройстве',
        platform == HostPlatform.windows
            ? 'В разделе «Доступ» нажми «Получить код для входа». Введи код на новом устройстве в течение 10 минут.'
            : 'В разделе «Доступ» открой «Добавить устройство» или «Добавить своё устройство». Нажми «Получить код для входа». Введи код на новом устройстве в течение 10 минут.',
        'sign-in/#code'
      ),
      (
        'backup',
        'Сохранить доступ',
        'В разделе «Доступ» открой «Telegram и почта». Привяжи способ входа. После оплаты нажми «Резервный код» и сохрани его в надёжном месте.',
        'backup-code/'
      ),
      (
        'payment',
        'Проверить оплату',
        'Открой «Доступ». Если платёж ещё обрабатывается, нажми «Проверить оплату». Повторно платить не нужно.',
        'payment/#step-3'
      ),
      if (platform == HostPlatform.linux)
        (
          'terminal',
          'Терминал Ubuntu',
          'Открой инструкцию для командной строки на этом компьютере.',
          'ubuntu-cli/'
        ),
    ];
    String example(String id) {
      final layout = platform == HostPlatform.android
          ? 'mobile'
          : platform == HostPlatform.linux && id == 'connect'
              ? 'ubuntu'
              : platform == HostPlatform.windows && (id == 'account' || id == 'backup')
                  ? 'windows'
                  : 'desktop';
      return 'assets/guides/$layout-$id.webp';
    }

    showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (context) => SafeArea(
            child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text('Пошаговая помощь', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
                  for (final (id, title, text, step) in [
                    ...topics.where((item) => item.$1 == topic),
                    ...topics.where((item) => item.$1 != topic)
                  ])
                    ExpansionTile(
                        initiallyExpanded: id == topic,
                        title: Text(title),
                        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(text),
                          if (id != 'terminal') ...[
                            const SizedBox(height: 12),
                            ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: Image.asset(
                                  example(id),
                                  package: 'pokrov_app_shell',
                                  fit: BoxFit.contain,
                                  semanticLabel: 'Пример с выделенной кнопкой. $title',
                                )),
                          ],
                          TextButton.icon(
                              icon: const Icon(Icons.open_in_new),
                              label: const Text('Полная инструкция'),
                              onPressed: () async {
                                final uri = Uri.parse('https://help.pokrov.space/guides/$step');
                                try {
                                  if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
                                } catch (_) {}
                                if (context.mounted)
                                  showPokrovSnack(context, 'Открой инструкцию, когда появится связь.');
                              }),
                        ]),
                  const SelectableText(
                      '${PlatformProductFacts.supportEmail}\n${PlatformProductFacts.supportBot}'),
                ]))));
  }
}

class _TicketHistory extends StatefulWidget {
  const _TicketHistory({required this.service, required this.outbox, required this.platform});
  final SupportTicketService service;
  final SupportOutbox? outbox;
  final HostPlatform platform;
  @override
  State<_TicketHistory> createState() => _TicketHistoryState();
}

class _TicketHistoryState extends State<_TicketHistory> {
  List<PendingSupportMessage> _pending = [];
  List<SupportTicketThread> _tickets = [];
  StreamSubscription<SupportDelivery>? _listener;
  bool _busy = false;
  bool _failed = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _listener = widget.outbox?.events.listen((_) => _load());
    _load();
  }

  @override
  void dispose() {
    _listener?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final revision = ++_revision;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final pending = await widget.outbox?.pending(widget.platform) ?? [];
      if (mounted && revision == _revision) setState(() => _pending = pending);
      final tickets = await widget.service.listTickets(hostPlatform: widget.platform, limit: 50);
      if (mounted && revision == _revision) setState(() => _tickets = tickets);
    } catch (_) {
      if (mounted && revision == _revision) setState(() => _failed = true);
    } finally {
      if (mounted && revision == _revision) setState(() => _busy = false);
    }
  }

  Future<void> _cancel(PendingSupportMessage item) async {
    try {
      await widget.outbox?.cancel(item);
    } catch (_) {
      if (mounted) showPokrovSnack(context, 'Уже проверяем доставку. Повтори через несколько секунд.');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Мои обращения'), actions: [
          IconButton(tooltip: 'Обновить', onPressed: _busy ? null : _load, icon: const Icon(Icons.refresh)),
        ]),
        body: SafeArea(
            child: Center(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: ListView(padding: const EdgeInsets.all(16), children: [
                      FilledButton.icon(
                          icon: const Icon(Icons.add_comment_outlined),
                          label: const Text('Новый вопрос'),
                          onPressed: () => Navigator.pop(context, 0)),
                      if (_busy) const LinearProgressIndicator(),
                      if (_pending.isNotEmpty) const ui.SectionLabel('На устройстве'),
                      for (final item in _pending)
                        ui.PokrovCard(
                            child: ListTile(
                          title: Text(item.status),
                          subtitle: Text(item.text, maxLines: 5, overflow: TextOverflow.ellipsis),
                          trailing: IconButton(
                              tooltip: 'Отменить отправку',
                              icon: const Icon(Icons.close),
                              onPressed: () => _cancel(item)),
                        )),
                      if (_failed)
                        const Padding(
                            padding: EdgeInsets.all(12),
                            child: SelectableText(
                                'Не удалось обновить историю. Проверь интернет без VPN или смени сеть.\n'
                                '${PlatformProductFacts.supportEmail}\n${PlatformProductFacts.supportBot}')),
                      if (!_busy && !_failed && _tickets.isEmpty && _pending.isEmpty)
                        const Padding(padding: EdgeInsets.all(16), child: Text('Пока нет обращений.')),
                      for (final closed in [false, true])
                        if (_tickets.any((ticket) => ticket.isClosed == closed)) ...[
                          ui.SectionLabel(closed ? 'Решённые' : 'Открытые'),
                          ui.PokrovCard(
                              child: Column(children: [
                            for (final ticket in _tickets.where((t) => t.isClosed == closed))
                              ListTile(
                                  title: Text('№${ticket.id} · ${ticket.subject}',
                                      maxLines: 2, overflow: TextOverflow.ellipsis),
                                  subtitle: Text(
                                      [ticket.statusTitle, ticket.lastMessagePreview]
                                          .where((text) => text.isNotEmpty)
                                          .join('\n'),
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis),
                                  trailing: const Icon(Icons.chevron_right_rounded),
                                  onTap: () => Navigator.pop(context, ticket.id)),
                          ])),
                        ],
                    ])))),
      );
}
