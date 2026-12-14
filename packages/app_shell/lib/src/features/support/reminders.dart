part of pokrov_app_shell;

String _reminderTime(DateTime local) {
  const months = [
    'января',
    'февраля',
    'марта',
    'апреля',
    'мая',
    'июня',
    'июля',
    'августа',
    'сентября',
    'октября',
    'ноября',
    'декабря'
  ];
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.day} ${months[local.month - 1]}, ${two(local.hour)}:${two(local.minute)}';
}

String _localReminderZone() {
  final minutes = DateTime.now().timeZoneOffset.inMinutes;
  return "${minutes < 0 ? '-' : '+'}${(minutes.abs() ~/ 60).toString().padLeft(2, '0')}:${(minutes.abs() % 60).toString().padLeft(2, '0')}";
}

extension _ReminderActions on _PokrovSeedShellState {
  Future<void> _openRenewalNotice(String noticeId) async {
    final owner = _accountUiRevision;
    _selectTab(SeedTab.access);
    await _refreshAccountSummary();
    if (!mounted || owner != _accountUiRevision || _selectedIndex != SeedTab.access.index) return;
    if (_pendingCheckout) return _openNativeCheckout();
    final live = _subscriptionInfo;
    if (_subscriptionReadFailed || live == null || live.lifetime) return;
    final expiry = DateTime.tryParse(live.expiresAt);
    if (expiry == null) return;
    final remindedAt = noticeId.startsWith('access.') ? int.tryParse(noticeId.split('.').last) : null;
    if (remindedAt != null && expiry.millisecondsSinceEpoch ~/ 1000 > remindedAt) return;
    if (noticeId == 'trial' && live.lane != 'trialPremium') return;
    if (remindedAt == null && live.daysLeft > (noticeId == 'trial' ? 2 : 3)) return;
    await _openNativeCheckout();
  }

  Future<void> _resumeNoticeCheckout() async {
    final owner = _accountUiRevision;
    try {
      final status = await _clientCare?.offer();
      if (!mounted || owner != _accountUiRevision) return;
      if (status?.supportPending == true && status?.paymentPending != true) {
        _openTicketHistory();
        return;
      }
      final plan = status?.checkoutPlan ?? '';
      if (plan.isEmpty && status?.paymentPending != true) {
        _selectTab(SeedTab.access);
        return;
      }
      await _openNativeCheckout(preferredPlan: plan.isEmpty ? null : plan);
    } catch (_) {
      if (mounted && owner == _accountUiRevision) {
        showPokrovSnack(context, 'Не удалось проверить покупку. Открой «Доступ», когда появится связь.');
      }
    }
  }

  Future<bool> _prepareReminderDevice() async {
    if (!_hasPushBridge) return true;
    final owner = _accountUiRevision;
    final status = await _PokrovSeedShellState._pushChannel.invokeMapMethod<String, Object?>('status');
    if (!mounted || owner != _accountUiRevision || status?['available'] != true) return false;
    if (status?['enabled'] != true) {
      await _PokrovSeedShellState._pushChannel.invokeMethod<void>('enable');
      if (!mounted || owner != _accountUiRevision) return false;
      if (!_notificationsForeground) await WidgetsBinding.instance.endOfFrame;
    }
    await _syncPushRegistration();
    return mounted && owner == _accountUiRevision && _pushRegistration != null && !_canEnablePush;
  }

  Future<bool> _requestTrialReminder() async {
    final care = _clientCare;
    final owner = _accountUiRevision;
    bool current() => mounted && owner == _accountUiRevision;
    try {
      if (care == null) throw StateError('unavailable');
      final previous = await care.reminders();
      if (!current()) return false;
      final chooseDevice = previous.primary.isEmpty && previous.device.isEmpty;
      if ((chooseDevice && !await _prepareReminderDevice()) ||
          (previous.primary.isNotEmpty && !previous.channels.contains(previous.primary))) {
        if (!current()) return false;
        return _openReminderPreferences(trial: true);
      }
      if (!current()) return false;
      final saved = await care.reminders({
        'enabled': true,
        'trial': true,
        if (previous.primary.isEmpty) 'primary': 'app',
        if (chooseDevice) 'use_this_device': true,
        'timezone': _localReminderZone(),
      });
      if (!current()) return false;
      final time = saved.confirmedTime;
      if (time == null) return _openReminderPreferences(trial: true);
      showPokrovSnack(context, 'Напоминание запланировано на ${_reminderTime(time)}.',
          tone: PokrovSnackTone.success);
      return true;
    } catch (_) {
      if (current()) {
        showPokrovSnack(context, 'Напоминание не подтверждено. Проверь связь и выбери канал в настройках.',
            tone: PokrovSnackTone.danger);
      }
      return false;
    }
  }

  Future<bool> _openReminderPreferences({bool trial = false}) async {
    final care = _clientCare;
    if (care == null) return false;
    final owner = _accountUiRevision;
    return await Navigator.of(context).push<bool>(MaterialPageRoute(
          builder: (context) => _ReminderPreferences(
            care: care,
            trial: trial,
            prepareDevice: _prepareReminderDevice,
            current: () => mounted && owner == _accountUiRevision,
          ),
        )) ??
        false;
  }

  Future<void> _openReturnOffer() async {
    final care = _clientCare;
    if (care == null) return;
    final owner = _accountUiRevision;
    final action = await Navigator.of(context).push<String>(MaterialPageRoute(
      builder: (context) => _ReturnOfferPage(
        care: care,
        current: () => mounted && owner == _accountUiRevision,
        onActivated: () => unawaited(_refreshAccountSummary()),
      ),
    ));
    if (!mounted || owner != _accountUiRevision) return;
    if (action == 'help') await _showSupportHub();
    if (action == 'history') await _openTicketHistory();
    if (action == 'payment') _showSeedHandoff('renew', '');
  }
}

class _ReminderPreferences extends StatefulWidget {
  const _ReminderPreferences({
    required this.care,
    required this.trial,
    required this.prepareDevice,
    required this.current,
  });
  final ClientCare care;
  final bool trial;
  final Future<bool> Function() prepareDevice;
  final bool Function() current;

  @override
  State<_ReminderPreferences> createState() => _ReminderPreferencesState();
}

class _ReminderPreferencesState extends State<_ReminderPreferences> {
  static const _topics = {
    'trial': 'За сутки до конца пробного доступа',
    'renewal': 'Пора продлить подписку',
    'checkout': 'Если я не закончил покупку',
    'offers': 'Бонусы и подарки за возвращение',
    'feedback': 'Короткие опросы о работе POKROV',
    'help': 'Помощь с первым подключением',
  };
  static const _names = {'app': 'Приложение', 'telegram': 'Telegram', 'email': 'Почта'};
  ClientReminders? _data;
  late Set<String> _selected;
  String _primary = '';
  String _backup = '';
  String _device = '';
  String _country = '';
  bool _useHere = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final data = await widget.care.reminders();
      if (!mounted || !widget.current()) return;
      setState(() {
        _data = data;
        _selected = {
          ...data.selected,
          if (widget.trial) ...['enabled', 'trial']
        };
        _primary = data.channels.contains(data.primary) ? data.primary : '';
        _backup = data.channels.contains(data.backup) ? data.backup : '';
        _device = data.devices.containsKey(data.device) ? data.device : '';
        _useHere = _device.isNotEmpty && _device == data.thisDevice;
        _country = data.country;
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось получить настройки. Проверь связь.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_busy || !widget.current()) return;
    final enabled = _selected.contains('enabled');
    final app = _primary == 'app' || _backup == 'app';
    if (enabled && (_selected.contains('offers') || _selected.contains('feedback')) && _country.isEmpty) {
      setState(() => _error = 'Для опросов и предложений укажи страну или выключи эти два пункта.');
      return;
    }
    if (enabled && (_primary.isEmpty || app && !_useHere && _device.isEmpty)) {
      setState(() => _error = _primary.isEmpty ? 'Выбери основной канал.' : 'Выбери одно устройство.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (enabled && app && _useHere && !await widget.prepareDevice()) {
        if (mounted)
          setState(() => _error =
              'На этом устройстве уведомления недоступны. Разреши их в настройках телефона или выбери другой канал.');
        return;
      }
      if (!mounted || !widget.current()) return;
      final here = enabled && app && _useHere ? await widget.care.reminders() : null;
      if (!mounted || !widget.current()) return;
      if (here != null && !here.devices.containsKey(here.thisDevice)) {
        setState(() => _error = 'Устройство не удалось подтвердить. Выбери другой канал или повтори.');
        return;
      }
      final result = await widget.care.reminders({
        'enabled': enabled,
        'timezone': _localReminderZone(),
        for (final name in _topics.keys) name: _selected.contains(name),
        if (enabled) ...{
          'primary': _primary,
          'backup': _backup.isEmpty ? null : _backup,
          if (app) 'device_id': here?.thisDevice ?? _device,
          if (_country != _data?.country) 'country': _country.isEmpty ? null : _country,
        },
      });
      if (!mounted || !widget.current()) return;
      if (enabled && !result.deliverable) {
        setState(() => _error = 'Доставку пока не удалось подтвердить. Выбери другой канал.');
        return;
      }
      final time = result.confirmedTime;
      showPokrovSnack(
          context,
          !enabled
              ? 'Напоминания выключены во всех каналах.'
              : time != null
                  ? 'Напоминание запланировано на ${_reminderTime(time)}.'
                  : 'Настройки сохранены.');
      Navigator.of(context).pop(time != null);
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось сохранить выбор. Проверь связь и повтори.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _toggle(String key, String title) => SwitchListTile(
        value: _selected.contains(key),
        title: Text(title),
        subtitle: (key == 'offers' || key == 'feedback') && (_data?.countries.isEmpty ?? true)
            ? const Text('Сейчас недоступно')
            : null,
        onChanged: _busy ||
                ((key == 'offers' || key == 'feedback') &&
                    (_data?.countries.isEmpty ?? true) &&
                    !_selected.contains(key))
            ? null
            : (value) => setState(() {
                  if (value) {
                    _selected.add(key);
                  } else {
                    _selected.remove(key);
                  }
                }),
      );

  Widget _choice(String title, String value, Map<String, String> options, ValueChanged<String> change) =>
      Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: InputDecorator(
            decoration: InputDecoration(labelText: title, border: const OutlineInputBorder()),
            child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
              value: value,
              isExpanded: true,
              isDense: true,
              items: [
                for (final entry in options.entries)
                  DropdownMenuItem(
                      value: entry.key, child: Text(entry.value, overflow: TextOverflow.ellipsis))
              ],
              onChanged: _busy
                  ? null
                  : (v) {
                      if (v != null) setState(() => change(v));
                    },
            )),
          ));

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final channels = {
      for (final entry in _names.entries)
        if (entry.key == 'app' || data?.channels.contains(entry.key) == true) entry.key: entry.value
    };
    return Scaffold(
        appBar: AppBar(title: const Text('Напоминания')),
        bottomNavigationBar: SafeArea(
            top: false,
            child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 16),
                child: Align(
                    heightFactor: 1,
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 584),
                        child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (_error != null)
                                Padding(
                                    padding: const EdgeInsets.only(bottom: 12),
                                    child: Text(_error!,
                                        style: TextStyle(color: Theme.of(context).colorScheme.error))),
                              ui.PrimaryButton(
                                  onPressed: _busy
                                      ? null
                                      : data == null
                                          ? _load
                                          : _save,
                                  label: data == null ? 'Повторить' : 'Сохранить'),
                            ]))))),
        body: SafeArea(
          child: Center(
              child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 620),
                  child: ListView(
                    padding: const EdgeInsets.all(18),
                    children: [
                      if (_busy) const LinearProgressIndicator(),
                      if (data != null) ...[
                        if (widget.trial)
                          const Text('Чтобы напомнить о конце пробного доступа, выбери доступный канал.'),
                        ui.PokrovCard(child: _toggle('enabled', 'Получать напоминания')),
                        if (_selected.contains('enabled')) ...[
                          const ui.SectionLabel('Куда писать'),
                          _choice('Основной канал', _primary, {'': 'Выбери канал', ...channels}, (v) {
                            _primary = v;
                            if (_backup == v) _backup = '';
                          }),
                          _choice(
                              'Резервный канал',
                              _backup,
                              {'': 'Без резерва', ...(Map.of(channels)..remove(_primary))},
                              (v) => _backup = v),
                          if (_primary == 'app' || _backup == 'app') ...[
                            _choice('Устройство', _useHere ? '__here' : _device, {
                              '': 'Выбери устройство',
                              for (final entry in data.devices.entries)
                                if (entry.key != data.thisDevice) entry.key: entry.value,
                              '__here': data.devices.containsKey(data.thisDevice)
                                  ? '${data.devices[data.thisDevice]} · Это устройство'
                                  : 'Это устройство'
                            }, (v) {
                              _useHere = v == '__here';
                              _device = _useHere ? '' : v;
                            }),
                            if (widget.care.platform != HostPlatform.android)
                              const Text('На компьютере напоминания появляются, пока POKROV запущен.'),
                          ],
                          const Text(
                              'Резервный канал используем, только если основной недоступен. Не больше одного напоминания за 24 часа.'),
                          const ui.SectionLabel('О чём напомнить'),
                          ui.PokrovCard(
                              child: Column(children: [
                            for (final entry in _topics.entries) _toggle(entry.key, entry.value),
                          ])),
                          if (_selected.contains('offers') || _selected.contains('feedback')) ...[
                            const SizedBox(height: 14),
                            _choice(
                                'Страна проживания',
                                _country,
                                {
                                  '': 'Не указана',
                                  for (final code in {...data.countries, if (_country.isNotEmpty) _country})
                                    code: _locationCountryDisplayName(code, code)
                                },
                                (v) => _country = v),
                            const Text(
                                'Опросы и предложения доступны в отдельных странах. Страна подключения VPN на выбор не влияет.'),
                          ],
                          if (_selected.contains('trial') && data.confirmedTime != null)
                            Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child:
                                    Text('Сейчас запланировано на ${_reminderTime(data.confirmedTime!)}.')),
                        ],
                      ],
                    ],
                  ))),
        ));
  }
}
