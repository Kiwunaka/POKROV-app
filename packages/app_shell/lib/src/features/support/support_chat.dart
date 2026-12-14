part of pokrov_app_shell;

class _SupportChatScreen extends StatefulWidget {
  const _SupportChatScreen({
    required this.appContext,
    required this.selectedRouteMode,
    required this.statusLabel,
    required this.runtimeSnapshot,
    required this.extraDiagnostics,
    required this.supportTicketService,
    required this.observability,
    required this.showDiagnostics,
    required this.onHistory,
    required this.onNewQuestion,
    required this.onOpenHandoff,
    required this.promoSlot,
    required this.onPromoEvent,
    this.initialTicketId,
    this.incidentId,
    this.diagnosticsReport,
    this.initialQuestion,
    this.startWithHuman = false,
    this.openFeedback = false,
  });

  final SeedAppContext appContext;
  final RouteMode selectedRouteMode;
  final String statusLabel;
  final RuntimeSnapshot? runtimeSnapshot;
  final Map<String, Object?> extraDiagnostics;
  final SupportTicketService supportTicketService;
  final int? initialTicketId;
  final String? incidentId;
  final PokrovDiagnosticsReport? diagnosticsReport;

  /// A prefilled draft. Opening a topic never submits it.
  final String? initialQuestion;
  final bool startWithHuman;
  final bool openFeedback;
  final PokrovClientObservability? observability;

  final bool showDiagnostics;
  final VoidCallback onHistory;
  final VoidCallback onNewQuestion;
  final void Function(String label, String value) onOpenHandoff;
  final AppFirstPromoSlot? promoSlot;
  final void Function(AppFirstPromoSlot slot, String eventName) onPromoEvent;

  @override
  State<_SupportChatScreen> createState() => _SupportChatScreenState();
}

class _SupportChatScreenState extends State<_SupportChatScreen>
    with WidgetsBindingObserver {
  late final TextEditingController _composer;
  late final FocusNode _composerFocusNode;
  late final ScrollController _messageListController;
  late final SupportConversationController _conversation;
  bool _attachDiagnosticsToNextMessage = false;
  bool _sendingBundle = false;
  bool _reviewing = false;
  String? _handoffDraft;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    _conversation = SupportConversationController(
      service: widget.supportTicketService,
      hostPlatform: widget.appContext.hostPlatform,
      initialTicketId: widget.initialTicketId,
      incidentId: widget.incidentId,
      startWithHuman: widget.startWithHuman,
      foreground:
          lifecycleState == null || lifecycleState == AppLifecycleState.resumed,
      onMessagesChanged: _scrollToLatestMessage,
      onMessageAccepted: (text) {
        _clearComposerAfterSend(text);
        _attachDiagnosticsToNextMessage = false;
      },
    )..addListener(_onConversationChanged);
    _composer = TextEditingController(text: widget.initialQuestion);
    _composerFocusNode = FocusNode(debugLabel: 'support-composer');
    _messageListController = ScrollController(
      debugLabel: 'support-message-list',
    );
    unawaited(_conversation.loadInitialThread());
    if (widget.showDiagnostics) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showDiagnosticsPreview();
      });
    }
    if (widget.openFeedback) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openFeedbackForm());
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _conversation.dispose();
    _composerFocusNode.dispose();
    _messageListController.dispose();
    _composer.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _conversation.setForeground(state == AppLifecycleState.resumed);
  }

  /// Keeps the freshly appended message visible: after the frame with the
  /// new bubble is laid out, the list settles to its end. Respects reduced
  /// motion by jumping instead of animating.
  void _scrollToLatestMessage() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_messageListController.hasClients) {
        return;
      }
      final target = _messageListController.position.maxScrollExtent;
      if (PokrovMotionScope.of(context).disableAnimations) {
        _messageListController.jumpTo(target);
        return;
      }
      unawaited(
        _messageListController.animateTo(
          target,
          duration: _MotionTokens.standard,
          curve: _MotionTokens.ease,
        ),
      );
    });
  }

  void _onConversationChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _sendMessage() => _conversation.send(
        text: _composer.text,
        routeMode: widget.selectedRouteMode,
        attachDiagnostics: _attachDiagnosticsToNextMessage,
        statusLabel: widget.statusLabel,
        diagnostics: _attachDiagnosticsToNextMessage
            ? _supportDiagnostics()
            : const <String, Object?>{},
      );

  /// The draft is cleared only after the backend accepted the message, so a
  /// failed send never loses the typed text. If the user already typed a new
  /// draft while the send was in flight, that draft is preserved too.
  void _clearComposerAfterSend(String sentText) {
    if (_composer.text.trim() == sentText) {
      _composer.clear();
    }
  }

  Map<String, Object?> _supportDiagnostics() {
    return <String, Object?>{
      'app_version': pokrovClientVersion,
      'build_number': pokrovClientBuildNumber,
      ...?widget.diagnosticsReport?.supportDiagnosticFields(),
      'platform': widget.appContext.hostPlatform.name,
      'route_mode': widget.selectedRouteMode.name,
      'connection_status': widget.statusLabel,
      'warp_status': _safeWarpSummary(),
    };
  }

  PreparedSupportBundle _prepareSupportBundlePreview() {
    return preparePokrovClientSupportBundle(
      hostPlatform: widget.appContext.hostPlatform,
      routeMode: widget.selectedRouteMode,
      snapshot: widget.runtimeSnapshot,
      warpState: _supportBundleWarpState(),
      now: DateTime.now().toUtc(),
      appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber,
      releaseChannel: pokrovClientReleaseChannel,
      candidateLabel: pokrovClientCandidateLabel,
    );
  }

  String _supportBundleWarpState() {
    if (widget.extraDiagnostics['enhanced_protection_consent'] == true) {
      final state = widget.extraDiagnostics['enhanced_protection_state'];
      return state == 'fallback' ? 'fallback' : 'enabled';
    }
    if (widget.extraDiagnostics['enhanced_protection_available'] == true) {
      return 'disabled';
    }
    return 'unavailable';
  }

  String _safeWarpSummary() {
    final consented = widget.extraDiagnostics['enhanced_protection_consent'];
    final available = widget.extraDiagnostics['enhanced_protection_available'];
    final state = (widget.extraDiagnostics['enhanced_protection_state'] ?? '')
        .toString()
        .trim();
    if (consented == true) {
      return 'Включен';
    }
    if (available == true) {
      return 'Можно включить';
    }
    if (state.isNotEmpty && state != 'hidden') {
      return 'Проверяется';
    }
    return 'Не включен';
  }

  Future<void> _reviewAssistantDiagnostics() async {
    final report = widget.diagnosticsReport;
    final checks = [
      for (final item in report?.evidence ?? const <PokrovDiagnosticEvidence>[])
        if (const {'tunnel', 'routes', 'dns', 'egress'}.contains(item.key)) item,
    ];
    final state = switch (report?.summaryKey) {
      PokrovDiagnosticMessageKey.verified => 'connected',
      PokrovDiagnosticMessageKey.checking => 'connecting',
      PokrovDiagnosticMessageKey.attention || PokrovDiagnosticMessageKey.blocked => 'failed',
      _ => 'disconnected',
    };
    final question = _composer.text.trim();
    final body = question.isEmpty ? 'Что проверить по результатам диагностики?' : question;
    final send = await showModalBottomSheet<bool>(
      context: context, showDragHandle: true, isScrollControlled: true, useSafeArea: true,
      builder: (context) => SafeArea(child: SingleChildScrollView(
        key: const ValueKey('assistant-diagnostics-preview'),
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Что увидит помощник', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
          const SizedBox(height: 12),
          Text(body),
          const SizedBox(height: 12),
          ui.PokrovCard(padding: const EdgeInsets.all(14), child: Column(children: [
            _KeyValueLine(label: 'Система', value: widget.appContext.hostPlatform.label),
            _KeyValueLine(label: 'Версия', value: '$pokrovClientVersion ($pokrovClientBuildNumber)'),
            _KeyValueLine(label: 'Маршрут', value: _routeModeShortLabel(widget.selectedRouteMode)),
            _KeyValueLine(label: 'Статус VPN', value: switch (state) {
              'connected' => 'Подключён', 'connecting' => 'Проверяем',
              'failed' => 'Ошибка', _ => 'Отключён',
            }),
            for (final item in checks) _KeyValueLine(
              label: item.key == 'dns' ? 'Адреса сайтов' : item.label, value: switch (item.state) {
                PokrovDiagnosticEvidenceState.confirmed => 'Работает',
                PokrovDiagnosticEvidenceState.attention => 'Нужна проверка',
                PokrovDiagnosticEvidenceState.pending => 'Проверяем',
                PokrovDiagnosticEvidenceState.unknown => 'Не проверено',
              }),
            if (report?.errorCode case final code?) _KeyValueLine(label: 'Код ошибки', value: code),
          ])),
          const SizedBox(height: 12),
          const Text('В сводке нет истории посещений, содержимого трафика и ключей доступа. Специалисту она не передаётся.'),
          const SizedBox(height: 12),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Отправить помощнику')),
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Продолжить без диагностики')),
        ]))),
    );
    if (send != true || !mounted || !_conversation.assistantOnly) return;
    await _conversation.send(text: body, routeMode: widget.selectedRouteMode, statusLabel: state,
      attachDiagnostics: true, diagnostics: {
        if (report?.errorCode case final code?) 'error_code': code,
        for (final item in checks) '${item.key == 'routes' ? 'uplink' : item.key}_health': item.state.name,
      });
  }

  Future<void> _reviewHandoff() async {
    if (_reviewing || !_conversation.canSubmit) return;
    _reviewing = true;
    try {
      final summary = _conversation.ticketId == null ? null : await _conversation.summary();
      if (!mounted) return;
      final original = _composer.text;
      final draft = _handoffDraft ?? [
        if (summary != null) summary.summary,
        if (_composer.text.trim().isNotEmpty) _composer.text.trim(),
      ].join('\n');
      final text = await showModalBottomSheet<String>(
        context: context, showDragHandle: true, isScrollControlled: true, useSafeArea: true,
        builder: (context) => _HandoffReview(initial: draft),
      );
      if (!mounted || text == null) return;
      _handoffDraft = text;
      await _conversation.send(text: text, routeMode: widget.selectedRouteMode, handoff: true,
        expectedVersion: summary?.version, attachDiagnostics: false, diagnostics: const {}, statusLabel: '');
      if (mounted && _conversation.sendError == null) {
        _handoffDraft = null;
        if (_composer.text == original && _conversation.pending == null) _composer.clear();
      }
    } catch (_) {
      if (mounted) showPokrovSnack(context, 'Не удалось подготовить сводку. Проверь связь и повтори.');
    } finally {
      _reviewing = false;
    }
  }

  Future<void> _openFeedbackForm() async {
    PokrovHaptics.tap();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      builder: (context) => _SupportFeedbackSheet(
        onSubmit: _submitFeedback,
      ),
    );
  }

  Future<String?> _submitFeedback(_SupportFeedbackDraft draft) =>
      _conversation.submitFeedback(
        routeMode: widget.selectedRouteMode,
        statusLabel: draft.attachDiagnostics ? widget.statusLabel : '',
        subject: 'Обратная связь POKROV — ${draft.category.subject}',
        body: draft.message,
        diagnostics: draft.attachDiagnostics
            ? _supportDiagnostics()
            : const <String, Object?>{},
      );

  void _showDiagnosticsPreview() {
    if (!_conversation.canSubmit) return;
    if (_conversation.assistantOnly) {
      unawaited(_reviewAssistantDiagnostics());
      return;
    }
    late final PreparedSupportBundle prepared;
    try {
      prepared = _prepareSupportBundlePreview();
    } on Object {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Не удалось безопасно подготовить предпросмотр.'),
        ),
      );
      return;
    }
    final preview = prepared.preview;
    final supportCode = pokrovSupportDiagnosticCode(
      prepared: prepared,
      hostPlatform: widget.appContext.hostPlatform,
      routeMode: widget.selectedRouteMode,
      snapshot: widget.runtimeSnapshot,
      appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber,
      generatedAt: DateTime.now().toUtc(),
    );
    final ticketService = widget.supportTicketService;
    final SupportBundleTransferService? bundleService =
        ticketService is SupportBundleTransferService
            ? ticketService as SupportBundleTransferService
            : null;
    final encryptedDeliveryAvailable =
        bundleService?.supportBundleEncryptionConfigured ?? false;
    FocusScope.of(context).unfocus();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
      builder: (context) {
        final body = ui.pokrovTextStyle(context, ui.PokrovText.body);
        final caption = ui.pokrovTextStyle(context, ui.PokrovText.caption);
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            key: const ValueKey('support-diagnostics-preview'),
            padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Expanded(child: Text('Диагностика',
                  style: ui.pokrovTextStyle(context, ui.PokrovText.heading),
                  textScaler: ui.pokrovTitleScaler(context))),
                IconButton(
                  key: const ValueKey('support-diagnostics-close'),
                  tooltip: 'Закрыть диагностику', onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ]),
              const SizedBox(height: 8),
              Text('Краткая сводка останется в черновике, пока ты не отправишь сообщение.', style: body),
              const SizedBox(height: 14),
              ui.PokrovCard(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Column(children: [
                  _KeyValueLine(label: 'Устройство', value: widget.appContext.hostPlatform.label),
                  _KeyValueLine(label: 'Маршрут', value: _routeModeShortLabel(widget.selectedRouteMode)),
                  _KeyValueLine(label: 'Статус VPN', value: widget.statusLabel),
                  _KeyValueLine(label: 'Версия', value: '$pokrovClientVersion ($pokrovClientBuildNumber)'),
                  _KeyValueLine(label: 'WARP', value: _safeWarpSummary()),
                  if (widget.diagnosticsReport?.errorCode case final code?)
                    _KeyValueLine(label: 'Код ошибки', value: code),
                ]),
              ),
              if (widget.diagnosticsReport != null) ...[
                const SizedBox(height: 8),
                Text('В сводку также войдут результаты проверок и сведения о последней попытке подключения.', style: caption),
              ],
              const SizedBox(height: 14),
              ui.PrimaryButton(
                key: const ValueKey('support-diagnostics-attach-next'),
                icon: Icons.attach_file_rounded, label: 'Добавить краткую сводку',
                onPressed: () {
                  setState(() => _attachDiagnosticsToNextMessage = true);
                  Navigator.of(context).pop();
                  _composerFocusNode.requestFocus();
                },
              ),
              const SizedBox(height: 10),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('Код поддержки и детали отчёта'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _KeyValueLine(label: 'Код поддержки', value: '••••-••••'),
                  OutlinedButton.icon(
                    key: const ValueKey('support-diagnostics-copy-code'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: supportCode));
                      if (context.mounted) showPokrovSnack(context, 'Код поддержки скопирован.', tone: PokrovSnackTone.success);
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18), label: const Text('Скопировать код'),
                  ),
                  const SizedBox(height: 6),
                  Text('Можешь передать код оператору без отправки отчёта.', style: caption),
                  const SizedBox(height: 14),
                  const _KeyValueLine(label: 'Профиль', value: 'Краткий'),
                  _KeyValueLine(label: 'Категории', value: preview.categories.map(_diagnosticCategoryLabel).join(', ')),
                  _KeyValueLine(label: 'Размер', value: '${preview.totalPlaintextBytes} байт'),
                  _KeyValueLine(label: 'Удалено полей', value: '${preview.removedFieldCount}'),
                  const SizedBox(height: 8),
                  Text('Файлы отчёта', style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle)),
                  const SizedBox(height: 6),
                  for (final file in preview.files) _KeyValueLine(label: file.path, value: '${file.size} байт'),
                  Text('В этот отчёт не входят системные данные, журнал событий и сведения о сбоях.', style: caption),
                  const SizedBox(height: 12),
                ],
              ),
              const SizedBox(height: 10),
              Text(encryptedDeliveryAvailable
                ? 'Полный отчёт отправится оператору отдельно, в зашифрованном виде.'
                : 'Сейчас можно отправить только краткую сводку с сообщением.', style: caption),
              if (encryptedDeliveryAvailable) ...[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const ValueKey('support-diagnostics-send-encrypted'),
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: _sendingBundle ? null : () {
                    Navigator.of(context).pop();
                    unawaited(_sendEncryptedSupportBundle(prepared, bundleService!));
                  },
                  icon: const Icon(Icons.lock_outline_rounded, size: 18),
                  label: Text(_sendingBundle ? 'Отправляем отчёт…' : 'Отправить полный отчёт'),
                ),
              ],
            ]),
          ),
        );
      },
    );
  }
  Future<void> _sendEncryptedSupportBundle(
    PreparedSupportBundle prepared,
    SupportBundleTransferService service,
  ) async {
    if (_sendingBundle) {
      return;
    }
    setState(() {
      _sendingBundle = true;
    });
    widget.observability?.recordSupportBundleStarted();
    try {
      final result = await service.deliverSupportBundle(
        hostPlatform: widget.appContext.hostPlatform,
        prepared: prepared,
        caseSummary:
            'Версия $pokrovClientVersion; ${widget.appContext.hostPlatform.name}; режим ${widget.selectedRouteMode.name}; диагностика приложения.',
        ticketId: _conversation.ticketId,
      );
      widget.observability?.recordSupportBundleFinished(prepared: prepared);
      if (!mounted) {
        return;
      }
      final message = result.state == SupportBundleDeliveryState.queued
          ? 'Зашифрованная диагностика поставлена в очередь поддержки.'
          : 'Не удалось завершить отправку диагностики. Зашифрованный файл сохранён на устройстве. Его можно отправить повторно.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } on SupportBundleTransferFailure catch (error) {
      widget.observability?.recordSupportBundleFinished(
        prepared: prepared,
        errorCode: _supportBundleOperationalErrorCode(error),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message)),
        );
      }
    } on Object catch (error) {
      widget.observability?.recordSupportBundleFinished(
        prepared: prepared,
        errorCode: _supportBundleOperationalErrorCode(error),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Не удалось подготовить зашифрованную диагностику.'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sendingBundle = false;
        });
      }
    }
  }

  Future<void> _changeStatus() async {
    if (_conversation.closed) {
      await _conversation.changeStatus(close: false);
      return;
    }
    final confirm = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text('Закрыть обращение №${_conversation.ticketId}?'),
      content: const Text('Переписка останется в «Моих обращениях». Если у вопроса есть тема в Telegram, она будет удалена вместе с сообщениями.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Закрыть обращение')),
      ],
    ));
    if (confirm == true && mounted) await _conversation.changeStatus(close: true);
  }

  String get _subtitle {
    final id = _conversation.ticketId;
    if (id == null) return _conversation.assistantOnly ? 'Отвечает ИИ POKROV' : 'Здесь ответит специалист';
    final title = _conversation.statusTitle;
    return '№$id · ${title.isNotEmpty ? title : _conversation.assistantOnly ? 'Отвечает ИИ' : 'Ответ придёт сюда'}';
  }

  Widget _threadActions() {
    final action = _conversation.proposedAction;
    final pending = _conversation.pending;
    final busy = _conversation.sending || _conversation.loadingThread;
    if (pending != null) {
      return ui.PokrovCard(padding: const EdgeInsets.all(14), child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(pending.status, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
          Text(pending.text),
          if (!pending.rejected) const Text('Сообщение сохранено на устройстве. Повторим отправку, когда появится связь.'),
          if (!pending.rejected) TextButton(onPressed: _conversation.retry, child: const Text('Проверить сейчас')),
          OutlinedButton(onPressed: _conversation.cancelPending, child: const Text('Отменить отправку')),
        ]));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (action != null && !_conversation.closed)
        ui.PokrovCard(padding: const EdgeInsets.all(14), child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(action.label, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
            Text(action.detail),
            const SizedBox(height: 10),
            if (_conversation.verification case final verification?)
              _ActionVerification(key: ValueKey(verification.id), verification: verification, busy: busy,
                  onConfirm: (code) => _conversation.changeStatus(actionId: action.id, confirm: true, code: code))
            else
              FilledButton(onPressed: busy ? null : () => _conversation.changeStatus(actionId: action.id, confirm: true),
                  child: Text(action.confirmLabel)),
            TextButton(onPressed: busy ? null : () => _conversation.changeStatus(actionId: action.id),
                child: const Text('Отмена')),
          ])),
      if (_conversation.waitingOn == 'operator') const Text('Специалист ответит здесь. Можно закрыть чат.'),
      if (_conversation.assistantOnly && !_conversation.closed && _conversation.verification == null)
        TextButton.icon(icon: const Icon(Icons.monitor_heart_outlined), label: const Text('Показать сводку диагностики'),
          onPressed: busy ? null : _showDiagnosticsPreview),
      if (_conversation.ticketId != null && _conversation.verification == null)
        TextButton(onPressed: busy ? null : _changeStatus,
          child: Text(_conversation.closed ? 'Возобновить' : 'Закрыть обращение')),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.keyK, control: true): _FocusSupportComposerIntent(),
        SingleActivator(LogicalKeyboardKey.enter, control: true): _SendSupportMessageIntent(),
      },
      child: Actions(actions: <Type, Action<Intent>>{
        _FocusSupportComposerIntent: CallbackAction<_FocusSupportComposerIntent>(onInvoke: (_) { _composerFocusNode.requestFocus(); return null; }),
        _SendSupportMessageIntent: CallbackAction<_SendSupportMessageIntent>(onInvoke: (_) { if (!_conversation.sending && !_conversation.loadingThread) unawaited(_sendMessage()); return null; }),
      }, child: ui.SupportScreen(
        key: const ValueKey('support-chat-screen'),
        data: ui.SupportViewData(
          subtitle: _subtitle,
          topics: const ['Сколько дней осталось?', 'Какие есть бонусы?', 'Статус оплаты', 'Сколько мест для устройств?'],
          messages: [for (final message in _conversation.messages)
            message.role == SupportChatRole.user
                ? ui.ChatMessage.user(message.body)
                : ui.ChatMessage.assistant(short: message.body, steps: const [],
                    author: message.role == SupportChatRole.operator ? 'Поддержка' : message.label),
          ],
          busy: _conversation.sending || _conversation.loadingThread,
          busyLabel: _conversation.loadingThread ? 'Загружаем переписку…' : 'Отправляем…',
          notice: _conversation.sendError ?? switch (_conversation.lifecycle) {
            SupportConversationLifecycle.offline => 'Не удалось обновить переписку. Проверь соединение.',
            SupportConversationLifecycle.closed => 'Обращение закрыто. История сохранена.',
            _ => null,
          },
        ),
        composer: _composer, composerFocus: _composerFocusNode, scrollController: _messageListController,
        adSlot: widget.promoSlot == null ? null : _HomeAdminPromoCard(
          slot: widget.promoSlot!, compact: true, keyPrefix: 'support-promo',
          onOpenHandoff: widget.onOpenHandoff, onPromoEvent: widget.onPromoEvent),

        onSend: (_) => unawaited(_sendMessage()),
        onRemoveReport: _attachDiagnosticsToNextMessage
            ? () => setState(() => _attachDiagnosticsToNextMessage = false) : null,
        sendLabel: _conversation.canResend(_composer.text, _attachDiagnosticsToNextMessage)
            ? 'Отправить ещё раз' : 'Отправить',
        onDraftChanged: _conversation.editDraft,
        onRetry: _conversation.sendError == null && _conversation.lifecycle == SupportConversationLifecycle.offline
            ? _conversation.retry : null,
        threadActions: _threadActions(),
        onTopic: _conversation.assistantOnly && widget.initialQuestion == null && _conversation.ticketId == null && _conversation.pending == null
            ? (topic) {
                _composer.text = topic;
                unawaited(_sendMessage());
              } : null,
        onTickets: widget.onHistory,
        onNewQuestion: widget.onNewQuestion,
        hideComposer: _conversation.closed || _conversation.pending != null || _conversation.verification != null,
        onHuman: _conversation.assistantOnly && _conversation.canSubmit ? _reviewHandoff : null,
        onReport: _conversation.canSubmit ? _showDiagnosticsPreview : null,
        onFeedback: () => unawaited(_openFeedbackForm()),
        onBack: () => Navigator.of(context).maybePop(),
      )),
    );
  }
}

class _SupportFeedbackCategory {
  const _SupportFeedbackCategory({
    required this.id,
    required this.label,
    required this.subject,
  });

  final String id;
  final String label;
  final String subject;
}

const _supportFeedbackCategories = <_SupportFeedbackCategory>[
  _SupportFeedbackCategory(id: 'idea', label: 'Идея', subject: 'идея'),
  _SupportFeedbackCategory(id: 'bug', label: 'Ошибка', subject: 'ошибка'),
  _SupportFeedbackCategory(id: 'other', label: 'Другое', subject: 'другое'),
];

class _SupportFeedbackDraft {
  const _SupportFeedbackDraft({
    required this.category,
    required this.message,
    required this.attachDiagnostics,
  });

  final _SupportFeedbackCategory category;
  final String message;
  final bool attachDiagnostics;
}

class _SupportFeedbackSheet extends StatefulWidget {
  const _SupportFeedbackSheet({required this.onSubmit});

  final Future<String?> Function(_SupportFeedbackDraft draft) onSubmit;

  @override
  State<_SupportFeedbackSheet> createState() => _SupportFeedbackSheetState();
}

class _SupportFeedbackSheetState extends State<_SupportFeedbackSheet> {
  late final TextEditingController _messageController;
  _SupportFeedbackCategory _category = _supportFeedbackCategories.first;
  bool _attachDiagnostics = false;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _messageController = TextEditingController();
  }

  @override
  void dispose() {
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final message = _messageController.text.trim();
    if (_submitting || message.length < 3) {
      setState(() {
        _error = 'Напиши хотя бы несколько слов.';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final error = await widget.onSubmit(
      _SupportFeedbackDraft(
        category: _category,
        message: message,
        attachDiagnostics: _attachDiagnostics,
      ),
    );
    if (!mounted) {
      return;
    }
    if (error == null) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() {
      _submitting = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    return SafeArea(
      top: false,
      child: AnimatedPadding(
        duration: _MotionTokens.short,
        curve: _MotionTokens.ease,
        padding: EdgeInsets.only(bottom: viewInsets.bottom),
        child: LayoutBuilder(
          builder: (context, constraints) {
            return ConstrainedBox(
              constraints: BoxConstraints(maxHeight: constraints.maxHeight),
              child: SingleChildScrollView(
                key: const ValueKey('support-feedback-form'),
                padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 620),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Обратная связь',
                          style:
                              Theme.of(context).textTheme.titleLarge?.copyWith(
                                    color: p.ink,
                                    fontWeight: FontWeight.w700,
                                  ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Идеи и замечания попадут команде POKROV прямо из приложения.',
                          style:
                              Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    color: p.muted,
                                    height: 1.35,
                                  ),
                        ),
                        const SizedBox(height: 16),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final category in _supportFeedbackCategories)
                              ChoiceChip(
                                key: ValueKey(
                                  'support-feedback-category-${category.id}',
                                ),
                                label: Text(category.label),
                                selected: category.id == _category.id,
                                onSelected: _submitting
                                    ? null
                                    : (_) => setState(() {
                                          _category = category;
                                          _error = null;
                                        }),
                              ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        TextField(
                          key: const ValueKey('support-feedback-message'),
                          controller: _messageController,
                          autofocus: true,
                          enabled: !_submitting,
                          minLines: 4,
                          maxLines: 7,
                          maxLength: 1500,
                          textCapitalization: TextCapitalization.sentences,
                          decoration: const InputDecoration(
                            labelText: 'Что улучшить?',
                            hintText: 'Опиши идею или проблему',
                            alignLabelWithHint: true,
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) {
                            if (_error != null) {
                              setState(() => _error = null);
                            }
                          },
                        ),
                        CheckboxListTile(
                          key: const ValueKey(
                            'support-feedback-attach-diagnostics',
                          ),
                          value: _attachDiagnostics,
                          enabled: !_submitting,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: const Text('Приложить безопасную диагностику'),
                          subtitle: const Text(
                            'Версия, устройство, режим, статус VPN и WARP — без ключей и адресов серверов.',
                          ),
                          onChanged: (value) => setState(() {
                            _attachDiagnostics = value ?? false;
                          }),
                        ),
                        if (_error case final error?) ...[
                          const SizedBox(height: 8),
                          Text(
                            error,
                            key: const ValueKey('support-feedback-error'),
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                          ),
                        ],
                        const SizedBox(height: 14),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            key: const ValueKey('support-feedback-submit'),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(48),
                            ),
                            onPressed: _submitting ? null : _submit,
                            icon: _submitting
                                ? const SizedBox.square(
                                    dimension: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.send_rounded, size: 19),
                            label: Text(
                              _submitting ? 'Отправляем…' : 'Отправить',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Honest AI mini chat over the POKROV knowledge base. The header names the
/// automation, the escape row to a human stays pinned below the composer,
/// and a missing answer is admitted instead of improvised.
String _diagnosticCategoryLabel(DiagnosticCategory category) =>
    switch (category) {
      DiagnosticCategory.build => 'сборка',
      DiagnosticCategory.system => 'система',
      DiagnosticCategory.network => 'сеть',
      DiagnosticCategory.events => 'события',
      DiagnosticCategory.crashes => 'сбои',
      DiagnosticCategory.redaction => 'очистка',
    };

class _HandoffReview extends StatefulWidget {
  const _HandoffReview({required this.initial});
  final String initial;
  @override
  State<_HandoffReview> createState() => _HandoffReviewState();
}

class _HandoffReviewState extends State<_HandoffReview> {
  late final _draft = TextEditingController(text: widget.initial);
  @override
  void dispose() { _draft.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => SafeArea(child: SingleChildScrollView(
    padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('Позвать человека', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
      const SizedBox(height: 8),
      const Text('Проверь описание и добавь детали. Специалист получит только этот текст. Диагностика останется у помощника.'),
      const SizedBox(height: 12),
      TextField(controller: _draft, minLines: 3, maxLines: 8, maxLength: 2000,
        decoration: const InputDecoration(labelText: 'Описание проблемы', border: OutlineInputBorder())),
      ValueListenableBuilder(valueListenable: _draft, builder: (context, value, _) =>
        FilledButton(onPressed: value.text.trim().isEmpty || value.text.length > 2000 ? null
            : () => Navigator.pop(context, value.text.trim()), child: const Text('Отправить специалисту'))),
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
    ])));
}

class _ActionVerification extends StatefulWidget {
  const _ActionVerification({
    super.key, required this.verification, required this.busy, required this.onConfirm,
  });
  final SupportVerification verification;
  final bool busy;
  final ValueChanged<String> onConfirm;

  @override
  State<_ActionVerification> createState() => _ActionVerificationState();
}

class _ActionVerificationState extends State<_ActionVerification> {
  final _code = TextEditingController();

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    Text(widget.verification.via == 'telegram' ? 'Код отправлен в Telegram.' : 'Код отправлен на почту.'),
    const Text('Введи его здесь. В переписку код не попадёт.'),
    const SizedBox(height: 12),
    TextField(
      key: const ValueKey('support-action-verification'),
      controller: _code, enabled: !widget.busy, maxLength: 6,
      keyboardType: TextInputType.number, obscureText: true,
      enableSuggestions: false, autocorrect: false,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: const InputDecoration(labelText: 'Код из 6 цифр', border: OutlineInputBorder()),
    ),
    ValueListenableBuilder(valueListenable: _code, builder: (context, value, _) => FilledButton(
      onPressed: widget.busy || value.text.length != 6 ? null : () {
        widget.onConfirm(value.text);
        _code.clear();
      },
      child: const Text('Подтвердить код'),
    )),
  ]);
}
