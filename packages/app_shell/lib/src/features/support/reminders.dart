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

  Future<void> _confirmTransferredReminders() async {
    final owner = _accountUiRevision;
    bool current() => mounted && owner == _accountUiRevision;
    try {
      final status = await _PokrovSeedShellState._pushChannel.invokeMapMethod<String, Object?>('status');
      if (!mounted || owner != _accountUiRevision) return;
      if (status?['available'] == true) {
        if (status?['enabled'] == true) return;
        final allow = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Получать напоминания на этом телефоне?'),
            content: const Text('Ты перенёс напоминания со старого телефона. Разреши уведомления в Android. '
                'Без разрешения сможем напомнить только по выбранному резервному каналу.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Позже')),
              FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Разрешить')),
            ],
          ),
        );
        if (!current() || allow != true) return;
        if (await _prepareReminderDevice()) return;
      }
    } on Exception {
      // Push setup must not block importing the rest of the phone settings.
    }
    if (current()) {
      showPokrovSnack(context, 'Доступ перенесён. Доставку уведомлений пока не удалось подтвердить. Проверь «Напоминания».');
    }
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
          builder: (context) => ReminderPreferencesPage(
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

class ReminderPreferencesPage extends StatefulWidget {
  const ReminderPreferencesPage({
    super.key,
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
  State<ReminderPreferencesPage> createState() => _ReminderPreferencesState();
}

class _ReminderPreferencesState extends State<ReminderPreferencesPage> {
  static const _topics = {
    'trial': 'За сутки до конца пробного доступа',
    'renewal': 'Пора продлить подписку',
    'checkout': 'Если я не закончил покупку',
    'help': 'Помощь с первым подключением',
  };
  static const _regionalTopics = {
    'offers': 'Бонусные предложения',
    'feedback': 'Опросы о POKROV',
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

  void _showPreferences(ClientReminders data) {
    _data = data;
    _selected = {...data.selected};
    _primary = data.availablePrimary;
    _backup = data.availableBackup;
    _device = data.devices.containsKey(data.device) ? data.device : '';
    _useHere = _device.isNotEmpty && _device == data.thisDevice;
    _country = data.country;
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
        _showPreferences(data);
        if (widget.trial) _selected.addAll(['enabled', 'trial']);
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось получить настройки. Проверь связь.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_busy || !widget.current()) return;
    final data = _data!;
    final enabled = _selected.contains('enabled');
    final app = _primary == 'app' || _backup == 'app';
    final countryChanged = _country != data.country;
    final changes = <String, Object?>{
      if (enabled != data.selected.contains('enabled')) 'enabled': enabled,
      if (enabled)
        for (final name in [..._topics.keys, ..._regionalTopics.keys])
          if (_selected.contains(name) != data.selected.contains(name)) name: _selected.contains(name),
      if (enabled && countryChanged) 'country': _country.isEmpty ? null : _country,
    };
    if (enabled) {
      for (final entry in _regionalTopics.entries) {
        if (_selected.contains(entry.key) &&
            (countryChanged || !data.selected.contains(entry.key)) &&
            !data.allows(entry.key, _country)) {
          setState(() => _error = _country.isEmpty
              ? 'Укажи страну или отключи «${entry.value}».'
              : 'Чтобы сохранить страну, отключи «${entry.value}».');
          return;
        }
      }
    }
    final deviceChanged = app &&
        (_useHere ? data.thisDevice.isEmpty || data.thisDevice != data.device : _device != data.device);
    final channelChanged = _primary != data.availablePrimary || _backup != data.availableBackup;
    final needsDelivery = enabled && (changes.containsValue(true) || channelChanged || deviceChanged);
    if (needsDelivery && (_primary.isEmpty || app && !_useHere && _device.isEmpty)) {
      setState(() => _error = _primary.isEmpty ? 'Выбери основной канал.' : 'Выбери одно устройство.');
      return;
    }
    final prepareHere = enabled &&
        app &&
        _useHere &&
        (deviceChanged || changes['enabled'] == true || (data.primary != 'app' && data.backup != 'app'));
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (prepareHere && !await widget.prepareDevice()) {
        if (mounted)
          setState(() => _error =
              'На этом устройстве уведомления недоступны. Разреши их в настройках телефона или выбери другой канал.');
        return;
      }
      if (!mounted || !widget.current()) return;
      final here = prepareHere ? await widget.care.reminders() : null;
      if (!mounted || !widget.current()) return;
      if (here != null && !here.devices.containsKey(here.thisDevice)) {
        setState(() => _error = 'Устройство не удалось подтвердить. Выбери другой канал или повтори.');
        return;
      }
      if (enabled) {
        if (_primary != data.availablePrimary) changes['primary'] = _primary;
        if (_backup != data.availableBackup) changes['backup'] = _backup.isEmpty ? null : _backup;
        if (deviceChanged) changes['device_id'] = here?.thisDevice ?? _device;
        if (channelChanged || deviceChanged || changes['enabled'] == true || changes['trial'] == true) {
          changes['timezone'] = _localReminderZone();
        }
      }
      final retry = enabled && changes.isEmpty && !data.deliverable;
      final result = changes.isEmpty && !retry ? data : await widget.care.reminders(retry ? null : changes);
      if (!mounted || !widget.current()) return;
      if ((needsDelivery || retry) && result.selected.contains('enabled') && !result.deliverable) {
        setState(() {
          _showPreferences(result);
          _error = 'Настройки сохранены. Доставку пока не удалось подтвердить. Выбери другой канал или повтори.';
        });
        return;
      }
      final time = result.confirmedTime;
      showPokrovSnack(
          context,
          !result.selected.contains('enabled')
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

  Widget _toggle(String key, String title, {String? hint}) => SwitchListTile(
        value: _selected.contains(key),
        contentPadding: EdgeInsets.zero,
        title: Text(title),
        subtitle: hint == null ? null : Text(hint),
        onChanged: _busy
            ? null
            : (value) => setState(() {
                  _error = null;
                  if (value) {
                    _selected.add(key);
                  } else {
                    _selected.remove(key);
                  }
                }),
      );

  List<Widget> _regionalSettings(ClientReminders data) {
    final countries = data.countries;
    final visible = _regionalTopics.entries.where(
      (entry) => data.allows(entry.key, _country) || _selected.contains(entry.key),
    );
    if (countries.isEmpty && visible.isEmpty) return const [];
    return [
      const ui.SectionLabel('Предложения и опросы'),
      if (countries.isNotEmpty) ...[
        _choice('Страна проживания', _country, {
          '': 'Не указана',
          for (final code in {...countries, if (_country.isNotEmpty) _country})
            code: code == 'KZ' ? 'Казахстан' : _locationCountryDisplayName(code, code),
        }, (v) {
          _country = v;
          _error = null;
        }),
        if (_country.isEmpty) const Text('Выбери страну проживания, чтобы увидеть доступные темы.'),
        if (_country.isNotEmpty && !countries.contains(_country))
          const Text('Для выбранной страны сейчас нет доступных тем.'),
      ],
      if (visible.isNotEmpty)
        ui.PokrovCard(
            child: Column(children: [
          for (final entry in visible)
            _toggle(entry.key, entry.value,
                hint: data.allows(entry.key, _country) ? null : 'Можно только отключить.'),
        ])),
    ];
  }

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
                        ui.PokrovCard(
                            child: _toggle('enabled', 'Получать напоминания',
                                hint: !_selected.contains('enabled') && data.selected.contains('enabled')
                                    ? 'При сохранении отключим все темы во всех каналах.'
                                    : null)),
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
                          ..._regionalSettings(data),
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
