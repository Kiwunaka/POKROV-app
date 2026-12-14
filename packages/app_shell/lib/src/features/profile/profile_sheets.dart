part of pokrov_app_shell;

Future<void> _showRedeemSheet(
  BuildContext context, {
  required String hintCode,
  required ValueChanged<String> onRedeem,
  VoidCallback? onTelegramCode,
  VoidCallback? onEmailRecovery,
  VoidCallback? onBackupLogin,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        // Keeps the code field and submit action above the open keyboard.
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('profile-redeem-sheet'),
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Код входа или активации',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text(
                'Введи одноразовый код устройства из основного бота или кабинета. Код активации из Telegram или письма тоже подойдет.',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: PokrovPalette.of(context).muted,
                      height: 1.35,
                    ),
              ),
              const SizedBox(height: 14),
              _RedeemFields(
                hintCode: hintCode,
                onRedeem: (code) {
                  Navigator.of(context).pop();
                  onRedeem(code);
                },
              ),
              if (onTelegramCode != null) ...[
                TextButton.icon(
                  onPressed: onTelegramCode,
                  icon: const Icon(Icons.telegram_rounded),
                  label: const Text('Код из Telegram'),
                ),
                Text(
                  'Код Telegram занимает новый слот устройства.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: PokrovPalette.of(context).muted,
                  ),
                ),
              ],
              if (onEmailRecovery != null) TextButton.icon(
                onPressed: () {
                  Navigator.of(context).pop();
                  onEmailRecovery();
                },
                icon: const Icon(Icons.alternate_email_rounded),
                label: const Text('Восстановить по почте'),
              ),
              if (onBackupLogin != null) TextButton.icon(
                onPressed: () {
                  Navigator.of(context).pop();
                  onBackupLogin();
                },
                icon: const Icon(Icons.lock_open_rounded),
                label: const Text('Войти по резервному коду'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Future<bool?> _showEmailSessionRecoverySheet(BuildContext context, {
  required HostPlatform hostPlatform,
  required Future<void> Function(String) onRequestCode,
  required Future<void> Function(String, String) onRecover,
}) => showModalBottomSheet<bool>(
  context: context, isScrollControlled: true,
  isDismissible: false, enableDrag: false,
  showDragHandle: true, sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
  builder: (_) => _EmailSessionRecoverySheet(hostPlatform: hostPlatform, onRequestCode: onRequestCode, onRecover: onRecover),
);

String? _loginSupportCode(HostPlatform platform, SupportLoginStage stage, Object failure) {
  if (!AppFirstConnectionDiagnostics.supports(platform)) return null;
  final reason = switch (failure) {
    BootstrapFailure(code: 'email_otp_expired') => SupportLoginFailure.expired,
    BootstrapFailure(statusCode: final status?) when status >= 500 => SupportLoginFailure.server,
    BootstrapFailure(statusCode: final status?) when status >= 400 => SupportLoginFailure.rejected,
    BootstrapFailure(apiFailureKind: 'request_socket' || 'request_tls' || 'request_timeout') ||
        TimeoutException() || SocketException() => SupportLoginFailure.network,
    _ => SupportLoginFailure.unknown,
  };
  try {
    final id = OperationalIdFactory().uuidV4().replaceAll('-', '').substring(0, 24);
    return SupportDiagnosticCode.encode(diagnosticId: 'diag-$id', platform: platform.name,
        routeMode: 'full_tunnel', connectionState: 'disconnected',
        appVersion: '${pokrovClientVersion.split('+').first}+$pokrovClientBuildNumber',
        generatedAt: DateTime.now().toUtc(), loginStage: stage, loginFailure: reason);
  } on SupportBundleFailure {
    return null;
  }
}

class _EmailSessionRecoverySheet extends StatefulWidget {
  const _EmailSessionRecoverySheet({required this.hostPlatform, required this.onRequestCode, required this.onRecover});
  final HostPlatform hostPlatform;
  final Future<void> Function(String) onRequestCode;
  final Future<void> Function(String, String) onRecover;

  @override
  State<_EmailSessionRecoverySheet> createState() => _EmailSessionRecoverySheetState();
}

class _EmailSessionRecoverySheetState extends State<_EmailSessionRecoverySheet> {
  final _email = TextEditingController();
  final _code = TextEditingController();
  bool _requested = false;
  bool _busy = false;
  String? _error;
  String? _supportCode;

  @override
  void dispose() {
    _email.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_email.text.trim().isEmpty || (_requested && _code.text.trim().length != 6)) {
      setState(() {
        _error = _requested ? 'Введи 6 цифр из письма.' : 'Введи почту аккаунта.';
        _supportCode = null;
      });
      return;
    }
    setState(() { _busy = true; _error = null; _supportCode = null; });
    try {
      if (_requested) {
        await widget.onRecover(_email.text.trim(), _code.text.trim());
        if (mounted) Navigator.of(context).pop(true);
      } else {
        await widget.onRequestCode(_email.text.trim());
        if (mounted) setState(() => _requested = true);
      }
    } on Object catch (error) {
      if (mounted) setState(() {
        _error = error is BootstrapFailure ? error.message : 'Не удалось восстановить вход. Попробуй ещё раз.';
        _supportCode = _loginSupportCode(widget.hostPlatform,
            _requested ? SupportLoginStage.emailCodeVerify : SupportLoginStage.emailCodeRequest, error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: SafeArea(top: false, child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 12, 20, 24 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Восстановить доступ', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        Text(_requested
            ? 'Если почта привязана к аккаунту, на неё отправлен одноразовый код. Введи его ниже.'
            : 'Введи почту, уже привязанную к аккаунту. Пришлём одноразовый код для входа на этом устройстве.'),
        const SizedBox(height: 16),
        TextField(key: const ValueKey('email-recovery-address'), controller: _email,
          enabled: !_busy && !_requested, keyboardType: TextInputType.emailAddress,
          autocorrect: false, textInputAction: TextInputAction.done,
          onSubmitted: (_) => unawaited(_submit()),
          decoration: const InputDecoration(labelText: 'Почта аккаунта')),
        if (_requested) ...[
          const SizedBox(height: 12),
          TextField(key: const ValueKey('email-recovery-code'), controller: _code,
            enabled: !_busy, keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly], maxLength: 6,
            textInputAction: TextInputAction.done, onSubmitted: (_) => unawaited(_submit()),
            decoration: const InputDecoration(labelText: 'Код из письма')),
        ],
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 12),
          child: Text(_error!, key: const ValueKey('email-recovery-error'),
            style: TextStyle(color: Theme.of(context).colorScheme.error))),
        if (_supportCode case final code?) TextButton.icon(
          onPressed: () {
            unawaited(Clipboard.setData(ClipboardData(text: code)));
            showPokrovSnack(context, 'Код скопирован.');
          },
          icon: const Icon(Icons.copy_rounded),
          label: const Text('Код для поддержки'),
        ),
        const SizedBox(height: 16),
        FilledButton(key: const ValueKey('email-recovery-submit'),
          onPressed: _busy ? null : () => unawaited(_submit()),
          child: Text(_busy ? 'Подожди…' : _requested ? 'Восстановить доступ' : 'Отправить код')),
        if (_requested) TextButton(onPressed: _busy ? null : () => setState(() {
          _requested = false; _code.clear(); _error = null; _supportCode = null;
        }), child: const Text('Получить новый код')),
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('Отмена')),
      ]),
    )),
  );
}

class _RedeemFields extends StatefulWidget {
  const _RedeemFields({
    required this.hintCode,
    required this.onRedeem,
  });

  final String hintCode;
  final ValueChanged<String> onRedeem;

  @override
  State<_RedeemFields> createState() => _RedeemFieldsState();
}

class _RedeemFieldsState extends State<_RedeemFields> {
  late final TextEditingController _controller;
  String? _emptyCodeNotice;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.hintCode);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Validates before the sheet closes: an empty code keeps the sheet open
  /// and shows an inline notice instead of popping into a dead-end snack.
  void _submit() {
    final code = _controller.text.trim();
    if (code.isEmpty) {
      setState(() {
        _emptyCodeNotice = 'Введи код активации.';
      });
      return;
    }
    widget.onRedeem(code);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: const ValueKey('profile-redeem-code-field'),
          controller: _controller,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submit(),
          onChanged: (value) {
            if (_emptyCodeNotice != null && value.trim().isNotEmpty) {
              setState(() {
                _emptyCodeNotice = null;
              });
            }
          },
          decoration: InputDecoration(
            labelText: 'Код входа или активации',
            hintText: 'ABCD-EFGH или POKROV-…',
            errorText: _emptyCodeNotice,
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey('profile-redeem-submit'),
          onPressed: _submit,
          icon: const Icon(Icons.verified_outlined),
          label: const Text('Ввести код'),
        ),
      ],
    );
  }
}

typedef _RemoveDevice = Future<ClientDeviceConfirmation?> Function(
  ClientDeviceInfo device, {String? confirmationId, String? code}
);

Future<void> _showDevicesSheet(
  BuildContext context, {
  VoidCallback? onTransfer,
  VoidCallback? onInviteFamily,
  required VoidCallback onSupport,
  required Future<ClientDeviceList> Function() onFetchDevices,
  required _RemoveDevice onRevokeDevice,
  required Future<ClientDevicePairingCode> Function() onIssuePairingCode,
  required Future<bool> Function(String pairingId) onCancelPairingCode,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (context) => _DevicesSheet(
      onTransfer: onTransfer,
      onInviteFamily: onInviteFamily,
      onSupport: onSupport,
      onFetchDevices: onFetchDevices,
      onRevokeDevice: onRevokeDevice,
      onIssuePairingCode: onIssuePairingCode,
      onCancelPairingCode: onCancelPairingCode,
    ),
  );
}

class _DevicesSheet extends StatefulWidget {
  const _DevicesSheet({
    super.key,
    this.onTransfer,
    this.onInviteFamily,
    this.embedded = false,
    required this.onSupport,
    required this.onFetchDevices,
    required this.onRevokeDevice,
    required this.onIssuePairingCode,
    required this.onCancelPairingCode,
  });

  final Future<ClientDeviceList> Function() onFetchDevices;
  final VoidCallback? onTransfer;
  final VoidCallback? onInviteFamily;
  final bool embedded;
  final _RemoveDevice onRevokeDevice;
  final VoidCallback onSupport;
  final Future<ClientDevicePairingCode> Function() onIssuePairingCode;
  final Future<bool> Function(String pairingId) onCancelPairingCode;

  @override
  State<_DevicesSheet> createState() => _DevicesSheetState();
}

class _DevicesSheetState extends State<_DevicesSheet> {
  late Future<ClientDeviceList> _future;
  ClientDevicePairingCode? _pairingCode;
  bool _pairingBusy = false;
  String? _pairingError;

  @override
  void initState() {
    super.initState();
    _future = widget.onFetchDevices();
  }

  void _reload() {
    setState(() {
      _future = widget.onFetchDevices();
    });
  }

  Future<void> _issuePairingCode() async {
    if (_pairingBusy) {
      return;
    }
    setState(() {
      _pairingBusy = true;
      _pairingError = null;
    });
    try {
      final code = await widget.onIssuePairingCode();
      if (!mounted) {
        return;
      }
      setState(() {
        _pairingCode = code;
      });
    } on BootstrapFailure catch (error) {
      if (mounted) {
        setState(() {
          _pairingError = error.message;
        });
      }
    } on Object {
      if (mounted) {
        setState(() {
          _pairingError = 'Не удалось создать код устройства.';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _pairingBusy = false;
        });
      }
    }
  }

  Future<void> _cancelPairingCode() async {
    final pairing = _pairingCode;
    if (pairing == null || _pairingBusy) {
      return;
    }
    setState(() {
      _pairingBusy = true;
      _pairingError = null;
    });
    try {
      final ok = await widget.onCancelPairingCode(pairing.id);
      if (!mounted) {
        return;
      }
      setState(() {
        if (ok) {
          _pairingCode = null;
        } else {
          _pairingError = 'Не удалось отменить код устройства.';
        }
      });
    } on Object {
      if (mounted) {
        setState(() {
          _pairingError = 'Не удалось отменить код устройства.';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _pairingBusy = false;
        });
      }
    }
  }

  void _support() {
    if (!widget.embedded) Navigator.of(context).pop();
    widget.onSupport();
  }

  Future<void> _revoke(ClientDeviceInfo device, ClientDeviceList list) async {
    if (device.current) return;
    final outcome = await showDialog<_DeviceOutcome>(
      context: context,
      builder: (context) => _RemoveDeviceDialog(
        device: device,
        onRemove: widget.onRevokeDevice,
        onCheck: () async {
          final updated = await widget.onFetchDevices();
          if (mounted) {
            setState(() {
              _future = Future.value(updated);
            });
          }
          if (updated.accountId != list.accountId) {
            throw const BootstrapFailure('Аккаунт изменился.', code: 'account_changed');
          }
          return !updated.items.any((item) => item.id == device.id ||
              (device.registryId.isNotEmpty && item.registryId == device.registryId));
        },
      ),
    );
    if (!mounted) return;
    if (outcome == _DeviceOutcome.support) {
      _support();
    } else if (outcome == _DeviceOutcome.removed) {
      showPokrovSnack(context, 'Устройство отвязано.', tone: PokrovSnackTone.success);
    }
  }
  @override
  Widget build(BuildContext context) {
    final tokens = PokrovPalette.of(context);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: widget.embedded ? double.infinity : MediaQuery.sizeOf(context).height * 0.8,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('profile-devices-sheet'),
          primary: false,
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Мои устройства', style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
              if (widget.onTransfer != null) ...[
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const ValueKey('phone-transfer-out'),
                  onPressed: widget.onTransfer,
                  icon: const Icon(Icons.phonelink_setup_rounded),
                  label: const Text('Перенести на новый телефон'),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                'Здесь видны устройства, на которых ты вошёл в POKROV.',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: tokens.muted,
                      height: 1.35,
                    ),
              ),
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: tokens.surfaceMuted.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: tokens.line),
                ),
                child: _pairingCode == null
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.onInviteFamily == null ? 'Вход по коду' : 'Добавить своё устройство',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Введи код на новом устройстве в течение 10 минут.',
                            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: tokens.ink, height: 1.35, fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            key: const ValueKey(
                              'profile-device-pairing-issue',
                            ),
                            onPressed: _pairingBusy
                                ? null
                                : () => unawaited(_issuePairingCode()),
                            icon: _pairingBusy
                                ? const SizedBox.square(
                                    dimension: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.add_link_rounded),
                            label: const Text('Получить код для входа'),
                          ),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _pairingCode!.code,
                            key: const ValueKey(
                              'profile-device-pairing-code',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .headlineSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 2.2,
                                ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Введи в POKROV на новом устройстве. После первого использования код закроется.',
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: tokens.muted,
                                      height: 1.35,
                                    ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                key: const ValueKey(
                                  'profile-device-pairing-copy',
                                ),
                                onPressed: () {
                                  Clipboard.setData(
                                    ClipboardData(text: _pairingCode!.code),
                                  );
                                  showPokrovSnack(
                                    context,
                                    'Код скопирован.',
                                    tone: PokrovSnackTone.success,
                                  );
                                },
                                icon: const Icon(Icons.copy_rounded),
                                label: const Text('Скопировать'),
                              ),
                              TextButton(
                                key: const ValueKey(
                                  'profile-device-pairing-cancel',
                                ),
                                onPressed: _pairingBusy
                                    ? null
                                    : () => unawaited(_cancelPairingCode()),
                                child: const Text('Отменить'),
                              ),
                            ],
                          ),
                        ],
                      ),
              ),
              if ((_pairingError ?? '').isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  _pairingError!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: tokens.danger,
                      ),
                ),
              ],
              const SizedBox(height: 14),
              if (widget.onInviteFamily != null) ...[
                ui.PokrovEntryRow(
                  icon: Icons.group_add_outlined, title: 'Пригласить близкого',
                  hint: 'У близкого будет отдельный аккаунт. Код для входа передавать не нужно.',
                  onTap: () {
                    Navigator.of(context).pop();
                    widget.onInviteFamily!();
                  },
                ),
                const SizedBox(height: 12),
              ],
              FutureBuilder<ClientDeviceList>(
                future: _future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const _MotionSkeletonList(rows: 3);
                  }
                  if (snapshot.hasError) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Не удалось загрузить устройства.'),
                        TextButton(
                          key: const ValueKey('profile-devices-retry'),
                          onPressed: _reload,
                          child: const Text('Загрузить устройства'),
                        ),
                      ],
                    );
                  }
                  final list = snapshot.requireData;
                  final items = list.items;
                  if (items.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        'Пока нет устройств.',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: tokens.ink,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text('Занято мест · ${list.usage}', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                          IconButton(onPressed: _reload, icon: const Icon(Icons.refresh_rounded), tooltip: 'Обновить список'),
                        ],
                      ),
                      if (list.limit != null && list.limit! > 0) ...[
                        LinearProgressIndicator(
                          value: (list.occupied / list.limit!).clamp(0, 1),
                          borderRadius: BorderRadius.circular(4),
                          backgroundColor: tokens.line,
                          color: tokens.accent,
                          semanticsLabel: 'Занято мест',
                          semanticsValue: list.usage,
                        ),
                        const SizedBox(height: 10),
                      ],
                      if (list.full) Text(
                        items.length == 1 && items.first.current
                            ? 'При входе на новом устройстве подтверди замену. До завершения входа доступ здесь сохранится.'
                            : 'Все места заняты. При входе на новом устройстве выбери, какое из старых заменить.',
                        style: TextStyle(color: tokens.ink, fontWeight: FontWeight.w500),
                      ),
                      for (final device in items)
                        _DeviceRow(
                          key: ValueKey('profile-device-${device.id}'),
                          device: device,
                          onRevoke: device.current
                              ? null
                              : () => unawaited(_revoke(device, list)),
                        ),
                    ],
                  );
                },
              ),
              TextButton.icon(
                onPressed: _support,
                icon: const Icon(Icons.support_agent_rounded),
                label: const Text('Написать в поддержку'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _DeviceOutcome { removed, support }

class _RemoveDeviceDialog extends StatefulWidget {
  const _RemoveDeviceDialog({
    required this.device,
    required this.onRemove,
    required this.onCheck,
  });
  final ClientDeviceInfo device;
  final _RemoveDevice onRemove;
  final Future<bool> Function() onCheck;

  @override
  State<_RemoveDeviceDialog> createState() => _RemoveDeviceDialogState();
}

class _RemoveDeviceDialogState extends State<_RemoveDeviceDialog> {
  final _input = TextEditingController();
  ClientDeviceConfirmation? _confirmation;
  bool _busy = false;
  bool _checking = false;
  bool _changed = false;
  bool _expired = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _checkResult() async {
    _checking = true;
    final removed = await widget.onCheck();
    if (!mounted) return;
    if (removed) {
      Navigator.pop(context, _DeviceOutcome.removed);
    } else {
      _checking = false;
      _error = 'Не удалось отвязать устройство. Попробуй ещё раз.';
    }
  }

  Future<void> _submit({bool resend = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!_checking) {
        try {
          final proof = resend ? null : _confirmation;
          final reply = await widget.onRemove(
            widget.device,
            confirmationId: proof?.id,
            code: proof == null ? null : _input.text,
          );
          if (!mounted) return;
          if (reply != null) {
            _confirmation = reply;
            _expired = false;
            _input.clear();
            return;
          }
        } on BootstrapFailure catch (failure) {
          if (!mounted) return;
          _input.clear();
          _expired = failure.code == 'confirmation_expired';
          if (_expired) _confirmation = null;
          _changed = const {'session_changed', 'account_changed', 'device_changed',
              'device_not_found', 'cannot_revoke_current_device'}.contains(failure.code);
          _error = switch (failure.code) {
            'confirmation_expired' => 'Код больше не действует. Запроси новый.',
            'confirmation_invalid' => 'Код не подошёл. Проверь шесть цифр из последнего сообщения.',
            'confirmation_unavailable' => 'Не нашли подтверждённую почту или Telegram. Напиши в поддержку.',
            'confirmation_delivery_failed' => 'Не удалось отправить код. Попробуй ещё раз.',
            _ when _changed => 'Данные изменились. Закрой окно и обнови список устройств.',
            _ when failure.statusCode == 429 => 'Слишком много попыток. Попробуй позже.',
            _ => null,
          };
          if (_error != null) return;
        } on Object {
          // The server might already have removed this device.
        }
      }
      if (mounted) await _checkResult();
    } on BootstrapFailure catch (failure) {
      _changed = failure.code == 'account_changed' || failure.code == 'session_changed';
      _error = _changed ? 'Аккаунт изменился. Открой список заново.' : 'Не удалось обновить список. Проверь соединение.';
    } on Object {
      _error = 'Не удалось обновить список. Проверь соединение.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = PokrovPalette.of(context);
    final device = widget.device;
    final name = device.label.trim().isEmpty ? device.platform : device.label;
    final proof = _confirmation;
    final needsCode = proof != null && !_checking && !_changed;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        key: const ValueKey('profile-device-revoke-confirm'),
        backgroundColor: tokens.surface,
        contentTextStyle: Theme.of(context).textTheme.bodyMedium?.copyWith(
          color: tokens.ink, fontWeight: FontWeight.w500,
        ),
        scrollable: true,
        title: Text(_checking ? 'Проверь результат' : needsCode ? 'Подтверди отвязку' : 'Отвязать «$name»?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (needsCode) ...[
              Text('Введи 6 цифр из ${proof.via == "telegram" ? "сообщения в Telegram" : "письма на твоей почте"}, чтобы отвязать «$name».'),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('profile-device-confirmation-code'),
                autofocus: true,
                controller: _input,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                autofillHints: const [AutofillHints.oneTimeCode],
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                decoration: const InputDecoration(labelText: 'Код подтверждения'),
                onChanged: (_) => setState(() => _error = null),
                onSubmitted: (value) { if (value.length == 6) unawaited(_submit()); },
              ),
              TextButton(onPressed: _busy ? null : () => unawaited(_submit(resend: true)),
                  child: const Text('Получить новый код')),
            ] else if (!_checking && !_changed)
              const Text('На этом устройстве придётся войти заново. Остальные устройства сохранят доступ.'),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Semantics(liveRegion: true, child: Text(_error!, style: TextStyle(color: tokens.danger))),
            ],
            TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context, _DeviceOutcome.support),
              child: const Text('Написать в поддержку'),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('profile-device-revoke-cancel'),
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(_changed ? 'Закрыть' : 'Отмена'),
          ),
          if (!_changed)
            TextButton(
              key: const ValueKey('profile-device-revoke-approve'),
              onPressed: _busy || (needsCode && _input.text.length != 6) ? null : () => unawaited(_submit()),
              style: TextButton.styleFrom(foregroundColor: tokens.danger),
              child: Text(_busy ? 'Проверяем…' : _checking ? 'Обновить список' : _expired ? 'Получить новый код' : 'Отвязать'),
            ),
        ],
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({super.key, required this.device, required this.onRevoke});

  final ClientDeviceInfo device;
  final VoidCallback? onRevoke;

  @override
  Widget build(BuildContext context) {
    final tokens = PokrovPalette.of(context);
    final (platform, icon) = switch (device.platform.toLowerCase()) {
      'windows' => ('Windows', Icons.desktop_windows_outlined),
      'android' => ('Android', Icons.phone_android_rounded),
      'androidtv' || 'android tv' || 'android_tv' => ('Android TV', Icons.tv_rounded),
      'googletv' || 'google tv' || 'google_tv' => ('Google TV', Icons.tv_rounded),
      'ios' => ('iPhone', Icons.phone_iphone_rounded),
      'macos' => ('macOS', Icons.laptop_mac_rounded),
      _ => ('Устройство', Icons.devices_other_rounded),
    };
    final lastSeen = _formatClientDate(device.lastSeen);
    final name = device.label.trim();
    final title = name.isEmpty || name == 'Current device' ? platform : name;
    final subtitle = [
      if (title != platform) platform,
      if (lastSeen.isNotEmpty) 'Последняя активность · $lastSeen',
    ].join(' · ');
    final action = device.current ? null : TextButton(
      key: ValueKey('profile-device-revoke-${device.id}'),
      onPressed: onRevoke,
      style: TextButton.styleFrom(foregroundColor: tokens.danger, minimumSize: const Size(48, 48)),
      child: Text('Отвязать', semanticsLabel: 'Отвязать «$title»'),
    );
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < 360 || MediaQuery.textScalerOf(context).scale(14) > 18;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: tokens.accent.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(12)),
            child: Icon(icon, size: 19, color: tokens.accent),
          ),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(color: tokens.ink, fontWeight: FontWeight.w600)),
            if (device.current) Text('Это устройство', style: TextStyle(color: tokens.accent, fontWeight: FontWeight.w600)),
            if (subtitle.isNotEmpty) Text(subtitle, style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: tokens.muted, height: 1.35, fontWeight: FontWeight.w500,
            )),
            if (narrow && action != null) action,
          ])),
          if (!narrow && action != null) action,
        ]),
      );
    });
  }
}
Future<void> _showNotificationsSheet(
  BuildContext context, {
  required List<ClientNotificationItem> notifications,
  required bool usingCache,
  required String cachedAt,
  required Future<void> Function() onRefresh,
  required Future<bool> Function(List<String> ids) onDismiss,
  required void Function(String label, String value) onOpenHandoff,
  ValueChanged<String>? onOpenAction,
  VoidCallback? onEnablePush,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (context) => _NotificationsSheet(
      notifications: notifications,
      usingCache: usingCache,
      cachedAt: cachedAt,
      onRefresh: onRefresh,
      onDismiss: onDismiss,
      onOpenHandoff: onOpenHandoff,
      onOpenAction: onOpenAction,
      onEnablePush: onEnablePush,
    ),
  );
}

class _NotificationsSheet extends StatelessWidget {
  const _NotificationsSheet({
    required this.notifications,
    required this.usingCache,
    required this.cachedAt,
    required this.onRefresh,
    required this.onDismiss,
    required this.onOpenHandoff,
    required this.onOpenAction,
    required this.onEnablePush,
  });

  final List<ClientNotificationItem> notifications;
  final bool usingCache;
  final String cachedAt;
  final Future<void> Function() onRefresh;
  final Future<bool> Function(List<String> ids) onDismiss;
  final void Function(String label, String value) onOpenHandoff;
  final ValueChanged<String>? onOpenAction;
  final VoidCallback? onEnablePush;

  @override
  Widget build(BuildContext context) {
    final tokens = PokrovPalette.of(context);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.8,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('profile-notifications-sheet'),
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Уведомления',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  if (notifications.isNotEmpty)
                    TextButton(
                      key: const ValueKey('profile-notifications-clear'),
                      onPressed: () async {
                        final ids = notifications
                            .map((item) => item.id)
                            .where((id) => id.trim().isNotEmpty)
                            .toList(growable: false);
                        final ok = await onDismiss(ids);
                        if (ok && context.mounted) {
                          Navigator.of(context).pop();
                        } else if (context.mounted) {
                          showPokrovSnack(context,
                            'Не удалось очистить уведомления. Попробуй ещё раз.',
                            tone: PokrovSnackTone.danger);
                        }
                      },
                      child: const Text('Очистить'),
                    ),
                  IconButton(
                    key: const ValueKey('profile-notifications-refresh'),
                    tooltip: 'Обновить',
                    onPressed: () async {
                      await onRefresh();
                      if (context.mounted) {
                        Navigator.of(context).pop();
                      }
                    },
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ],
              ),
              if (usingCache) ...[
                const SizedBox(height: 6),
                Container(
                  key: const ValueKey('profile-notifications-cache-notice'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: tokens.muted.withValues(alpha: 0.08),
                    borderRadius: PokrovRadii.cardSm,
                    border: Border.all(color: tokens.line),
                  ),
                  child: Text(
                    notifications.isEmpty
                        ? 'Не удалось загрузить уведомления.'
                        : 'Нет свежих данных. Показываем сохранённые уведомления. ${_locationCacheLabel(cachedAt)}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: tokens.muted,
                          height: 1.35,
                        ),
                  ),
                ),
              ],
              if (onEnablePush != null)
                TextButton.icon(
                  onPressed: onEnablePush,
                  icon: const Icon(Icons.notifications_active_outlined),
                  label: const Text('Включить системные уведомления'),
                ),
              const SizedBox(height: 12),
              if (notifications.isEmpty && !usingCache)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Text(
                    'Пока нет уведомлений.',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: tokens.muted,
                        ),
                  ),
                )
              else
                for (final item in notifications)
                  _NotificationRow(
                    key: ValueKey('profile-notification-${item.id}'),
                    item: item,
                    onOpenHandoff: onOpenHandoff,
                    onOpenAction: onOpenAction,
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NotificationRow extends StatelessWidget {
  const _NotificationRow({
    super.key,
    required this.item,
    required this.onOpenHandoff,
    required this.onOpenAction,
  });

  final ClientNotificationItem item;
  final void Function(String label, String value) onOpenHandoff;
  final ValueChanged<String>? onOpenAction;

  IconData get _kindIcon {
    switch (item.kind.toLowerCase()) {
      case 'access':
        return Icons.verified_user_outlined;
      case 'payment':
        return Icons.credit_card_rounded;
      case 'update':
        return Icons.system_update_alt_rounded;
      case 'promo':
        return Icons.card_giftcard_outlined;
      default:
        return Icons.notifications_none_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = PokrovPalette.of(context);
    final created = _formatClientDate(item.createdAt);
    final href = item.ctaHref;
    final openAction = onOpenAction;
    final internalAction = openAction != null &&
        !(item.kind == 'support' && href != null) &&
        const {'renew', 'servers', 'update', 'support', 'return', 'survey', 'checkout', 'requests', 'bonus', 'programs'}.contains(item.action);
    final showCta = (href != null || internalAction) && item.ctaLabel.trim().isNotEmpty;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color:
            item.read ? tokens.surface : tokens.accent.withValues(alpha: 0.06),
        borderRadius: PokrovRadii.card,
        border: Border.all(
          color: item.read ? tokens.line : tokens.accent.withValues(alpha: 0.2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(_kindIcon, size: 18, color: tokens.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  item.title.trim().isEmpty ? 'POKROV' : item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: tokens.ink,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              if (created.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(
                  created,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: tokens.muted,
                      ),
                ),
              ],
            ],
          ),
          if (item.body.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              item.body,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: tokens.muted,
                    height: 1.32,
                  ),
            ),
          ],
          if (showCta) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: ValueKey('profile-notification-cta-${item.id}'),
                onPressed: () async {
                  final navigator = Navigator.of(context);
                  if (!await navigator.maybePop() || !navigator.mounted) return;
                  if (internalAction) {
                    openAction(item.action);
                    return;
                  }
                  onOpenHandoff(
                    item.kind == 'support' ? 'support-reply' : 'notification',
                    href.toString(),
                  );
                },
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 44),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(item.ctaLabel),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
