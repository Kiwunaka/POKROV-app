part of pokrov_app_shell;

extension _RecoveryCodeActions on _PokrovSeedShellState {
  Future<void> _openGuestRecovery() async {
    try {
      if (await _launchExternalHandoff(Uri.parse('https://pokrov.space/support/chat/?topic=recovery'))) return;
    } on Object {
      // The public support page can also be opened manually.
    }
    if (mounted) showPokrovSnack(context, 'Не удалось открыть браузер. Открой pokrov.space/support/chat/ вручную.');
  }

  Future<void> _openRecoveryCode({bool signIn = false, String initialCode = ''}) async {
    final links = _deviceLinks;
    if (links == null || _accountSessionChanging || _firstSessionCoordinator.busy) return;
    var owner = _accountUiRevision;
    final restored = await showModalBottomSheet<bool>(
      context: context, isScrollControlled: true, useSafeArea: true,
      enableDrag: false, isDismissible: false,
      builder: (context) => _RecoveryCodeSheet(
        signIn: signIn, initialCode: initialCode,
        replacing: _firstSessionCoordinator.isReady && !_accountSessionCoordinator.loginRecoveryRequired,
        onSubmit: (code) async {
          if (!mounted || _accountSessionChanging || owner != _accountUiRevision) {
            throw const BootstrapFailure('Аккаунт изменился. Открой этот экран заново.');
          }
          if (!signIn) {
            final issued = await links.rotateRecoveryCode();
            if (!mounted || owner != _accountUiRevision) {
              throw const BootstrapFailure('Аккаунт изменился. Открой этот экран заново.');
            }
            return issued;
          }
          _accountSessionChanging = true;
          owner = ++_accountUiRevision;
          try {
            await _verifiedDeviceLogin(code: code);
            await _connectionManager.invalidateAccountSession();
            return null;
          } finally {
            _accountSessionChanging = false;
            if (owner == _accountUiRevision) owner = ++_accountUiRevision;
          }
        },
      ),
    );
    if (mounted && restored == true) await _finishSessionRecovery();
  }
}

class _RecoveryCodeSheet extends StatefulWidget {
  const _RecoveryCodeSheet({
    required this.signIn, required this.replacing, required this.initialCode, required this.onSubmit,
  });

  final bool signIn;
  final bool replacing;
  final String initialCode;
  final Future<String?> Function(String) onSubmit;

  @override
  State<_RecoveryCodeSheet> createState() => _RecoveryCodeSheetState();
}

class _RecoveryCodeSheetState extends State<_RecoveryCodeSheet> {
  late final _input = TextEditingController(text: widget.initialCode);
  String? _issued;
  String? _error;
  bool _busy = false;
  bool _visible = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final code = _input.text.trim().toUpperCase();
    if (widget.signIn && !DeviceLinkClient.validRecoveryCode(code)) {
      setState(() => _error = 'Введи код целиком, включая PKR и дефисы.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      final issued = await widget.onSubmit(code);
      if (!mounted) return;
      if (widget.signIn) {
        _input.clear();
        Navigator.of(context).pop(true);
      } else {
        setState(() => _issued = issued);
      }
    } on Object catch (error) {
      if (!mounted) return;
      final reason = error is BootstrapFailure ? error.code : null;
      setState(() {
        _error = switch (reason) {
          'login_invalid' || 'recovery_code_invalid' => 'Код не подошёл или уже использован. Проверь код или выбери другой способ входа.',
          'device_replacement_cancelled' => 'Замена отменена. Доступ и резервный код сохранены.',
          'session_changed' => 'Аккаунт изменился. Открой этот экран заново.',
          'device_limit_reached' => 'Все места заняты. Выбери устройство для замены или обратись в поддержку.',
          _ => widget.signIn
              ? 'Не удалось восстановить вход. Проверь интернет и повтори попытку.'
              : 'Не удалось получить код. Проверь интернет и запроси новый.',
        };
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: SafeArea(child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Резервный код', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
        const SizedBox(height: 10),
        if (_issued case final code?) ...[
          const Text('Сохрани код отдельно от этого устройства. Он открывает доступ к аккаунту. Никому его не отправляй.'),
          const SizedBox(height: 16),
          SelectableText(code, textAlign: TextAlign.center, style: const TextStyle(
              fontSize: 20, fontWeight: FontWeight.w700, fontFamily: 'monospace')),
          const SizedBox(height: 12),
          const Text('После закрытия код больше не показывается. Его можно использовать один раз.'),
        ] else if (widget.signIn) ...[
          Text(widget.replacing
              ? 'Вход заменит текущий аккаунт на этом устройстве и отключит VPN. Код действует один раз.'
              : 'Введи сохранённый код. После входа он перестанет действовать.'),
          const SizedBox(height: 14),
          TextField(
            key: const ValueKey('recovery-code-input'), controller: _input, enabled: !_busy, autofocus: true,
            obscureText: !_visible, autocorrect: false, enableSuggestions: false,
            enableIMEPersonalizedLearning: false, textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              labelText: 'Код восстановления', hintText: 'PKR-••••-••••-••••',
              suffixIcon: IconButton(
                onPressed: () => setState(() => _visible = !_visible),
                tooltip: _visible ? 'Скрыть код' : 'Показать код',
                icon: Icon(_visible ? Icons.visibility_off_outlined : Icons.visibility_outlined),
              ),
            ),
          ),
        ] else
          const Text('Код поможет войти без почты и Telegram. Если у тебя уже был резервный код, после выпуска нового старый перестанет действовать.'),
        if (_error case final error?) Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Semantics(liveRegion: true, child: Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error))),
        ),
        const SizedBox(height: 18),
        if (_issued == null) FilledButton(
          key: const ValueKey('recovery-code-submit'), onPressed: _busy ? null : _submit,
          child: Text(_busy ? 'Проверяем…' : widget.signIn ? 'Восстановить вход' : 'Выпустить код'),
        ),
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context, false),
            child: Text(_issued == null ? 'Отмена' : 'Готово')),
      ]),
    )),
  );
}
