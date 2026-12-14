part of pokrov_app_shell;

extension _IncidentActions on _PokrovSeedShellState {
  Future<void> _showIncident(ClientIncident incident, {String? nodeCode, String? countryCode}) async {
    final care = _clientCare;
    if (care == null) return;
    final owner = _accountUiRevision;
    final support = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => _IncidentDetail(
        incident: incident,
        onWatch: () async {
          if (!mounted || owner != _accountUiRevision) return false;
          return care.watch(incident, nodeCode: nodeCode, countryCode: countryCode);
        },
      ),
    );
    if (support != true || !mounted || owner != _accountUiRevision) return;
    await _showSupportHub(
      human: true,
      incidentId: incident.id,
      initialQuestion: incident.ended
          ? 'После устранения сбоя «${incident.title}» проблема осталась.'
          : 'Нужна помощь со сбоем «${incident.title}».',
    );
  }
}

class _IncidentStatus extends StatefulWidget {
  const _IncidentStatus({super.key, required this.care, required this.nodeCode, required this.onOpen});
  final ClientCare care;
  final String nodeCode;
  final Future<void> Function(ClientIncident, {String? nodeCode, String? countryCode}) onOpen;

  @override
  State<_IncidentStatus> createState() => _IncidentStatusState();
}

class _IncidentStatusState extends State<_IncidentStatus> {
  late var _request = widget.care.incidents();

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _request,
        builder: (context, snapshot) {
          final status = snapshot.data;
          if (status == null) return const SizedBox.shrink();
          final current = status.items.where((item) =>
              !item.ended &&
              item.days == 0 &&
              (item.scope != 'location' || item.nodeCodes.contains(widget.nodeCode)));
          final past = status.items.where((item) => item.ended || item.days > 0);
          Widget row(ClientIncident incident) => ui.PokrovEntryRow(
                icon: incident.ended ? Icons.check_circle_outline : Icons.info_outline,
                title: incident.title,
                hint: incident.summary,
                onTap: () async {
                  await widget.onOpen(incident, nodeCode: widget.nodeCode);
                  if (mounted) setState(() => _request = widget.care.incidents());
                },
              );
          return Padding(
              padding: const EdgeInsets.only(top: 12),
              child: ui.PokrovCard(
                  child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (status.stale)
                    const Padding(
                        padding: EdgeInsets.fromLTRB(14, 14, 14, 0),
                        child: Text(
                          'Не удалось обновить статус. Сведения могли устареть.\n'
                          'Проверь интернет без VPN. Попробуй другую сеть или страну в POKROV.',
                        )),
                  for (final item in current) row(item),
                  if (status.stale)
                    const Padding(
                        padding: EdgeInsets.all(14),
                        child: SelectableText(
                            '${PlatformProductFacts.supportEmail}\n${PlatformProductFacts.supportBot}')),
                  if (past.isNotEmpty)
                    ExpansionTile(title: const Text('Восстановление и компенсации'), children: [
                      for (final item in past)
                        if (item.days > 0)
                          ListTile(
                              title: Text('Добавлено ${ruDays(item.days)}'),
                              subtitle: Text([
                                item.summary,
                                if (item.expires case final end?) 'Доступ до ${_reminderTime(end)}.',
                              ].join('\n')))
                        else
                          row(item),
                    ]),
                  ListTile(
                    title: Text(status.stale
                        ? 'Последний известный статус'
                        : current.isEmpty
                            ? 'О сбоях не сообщалось'
                            : 'Статус сервиса'),
                    subtitle: status.checkedAt == null
                        ? null
                        : Text('Проверено ${_reminderTime(status.checkedAt!)}'),
                    trailing: IconButton(
                        tooltip: 'Обновить статус',
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: snapshot.connectionState == ConnectionState.waiting
                            ? null
                            : () => setState(() => _request = widget.care.incidents())),
                  ),
                ],
              )));
        },
      );
}

class _IncidentDetail extends StatefulWidget {
  const _IncidentDetail({required this.incident, required this.onWatch});
  final ClientIncident incident;
  final Future<bool> Function() onWatch;

  @override
  State<_IncidentDetail> createState() => _IncidentDetailState();
}

class _IncidentDetailState extends State<_IncidentDetail> {
  late bool _subscribed = widget.incident.subscribed;
  bool _busy = false;
  bool _failed = false;
  Future<void> _watch() async {
    if (_busy || _subscribed) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      _subscribed = await widget.onWatch();
    } catch (_) {
      _subscribed = false;
    } finally {
      if (mounted)
        setState(() {
          _busy = false;
          _failed = !_subscribed;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final incident = widget.incident;
    return SafeArea(
        child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(incident.title, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
              const SizedBox(height: 10),
              Text(incident.summary),
              if (incident.action.isNotEmpty) Text(incident.action),
              if (incident.nextUpdate case final time?) Text('Следующее сообщение в ${_reminderTime(time)}.'),
              const SizedBox(height: 15),
              if (!incident.ended) ...[
                if (_subscribed)
                  const Text('Сообщим один раз, когда сервис заработает.')
                else
                  FilledButton(
                      onPressed: _busy ? null : _watch, child: const Text('Сообщить, когда заработает')),
                if (_failed) const Text('Подписку не удалось подтвердить. Проверь связь и выбранный канал.'),
              ],
              OutlinedButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(incident.ended ? 'По-прежнему не работает' : 'Написать в поддержку')),
            ])));
  }
}
