import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_observability_runtime/observability_runtime.dart';

import '../../../app_first_runtime_bootstrap.dart';
import 'support_polling.dart';

/// Owns the ticket conversation, read/send lifecycle and polling eligibility.
/// The view retains composer, scrolling, dialogs and diagnostic consent.
class SupportConversationController extends ChangeNotifier {
  SupportConversationController({
    required SupportTicketService service,
    required HostPlatform hostPlatform,
    int? initialTicketId,
    bool startWithHuman = false,
    String? incidentId,
    bool foreground = true,
    VoidCallback? onMessagesChanged,
    void Function(String)? onMessageAccepted,
    SupportPollingTimerFactory? timerFactory,
    SupportPollingJitterSource? jitterSource,
    SupportPollingClock? clock,
  })  : _service = service,
        _hostPlatform = hostPlatform,
        _ticketId = initialTicketId,
        _incidentId = incidentId,
        _assistantOnly = !startWithHuman,
        _supportPollingForeground = foreground,
        _onMessagesChanged = onMessagesChanged,
        _onMessageAccepted = onMessageAccepted {
    if (service is AppFirstSupportTicketService) {
      _outbox = service.outbox;
      _deliveries = service.outbox.events.listen(_onDelivery);
    }
    _threadPolling = SupportPollingCoordinator(
      onPoll: () => _refreshActiveThread(pollingOwned: true),
      timerFactory: timerFactory,
      jitterSource: jitterSource,
      clock: clock,
    );
  }

  final SupportTicketService _service;
  final HostPlatform _hostPlatform;
  final String? _incidentId;
  SupportOutbox? _outbox;
  StreamSubscription<SupportDelivery>? _deliveries;
  PendingSupportMessage? _pending;
  bool _assistantOnly;
  SupportTicketThread? _thread;
  SupportVerification? _verification;
  final VoidCallback? _onMessagesChanged;
  final void Function(String)? _onMessageAccepted;
  late final SupportPollingCoordinator _threadPolling;
  bool _active = true;
  bool _supportPollingForeground;
  bool _sending = false;
  bool _loadingThread = true;
  bool _refreshingThread = false;
  bool _threadRefreshFailed = false;
  bool _threadClosed = false;
  bool _hasOperatorReply = false;
  int? _ticketId;
  String _threadVersion = '';
  String? _threadError;
  String? _sendError;
  ({String text, bool attached, String id, bool human, int? version})? _pendingDraft;
  ({String subject, String text, bool attached, String id})? _pendingFeedback;
  late List<SupportChatMessage> _messages = _supportGreetingMessages(_assistantOnly);

  bool get assistantOnly => _assistantOnly;
  bool get closed => _threadClosed;
  bool get sending => _sending;
  bool get canSubmit => !_sending && !_loadingThread && !_threadClosed && _pending == null && _verification == null;
  String get statusTitle => _thread?.statusTitle ?? '';
  String get waitingOn => _thread?.waitingOn ?? '';
  SupportProposedAction? get proposedAction => _thread?.proposedAction;
  SupportVerification? get verification => _verification;
  PendingSupportMessage? get pending => _pending;
  int? get version => _thread?.version;
  bool get loadingThread => _loadingThread;
  int? get ticketId => _ticketId;
  String? get sendError => _sendError;
  bool canResend(String text, bool attached) => _sendError != null &&
      _pendingDraft?.text == text.trim() && _pendingDraft?.attached == attached;
  List<SupportChatMessage> get messages => List.unmodifiable(_messages);

  void editDraft(String value) {
    if (_sendError != null && _pendingDraft?.text != value.trim()) {
      _change(() => _sendError = null);
    }
  }

  void setForeground(bool foreground) {
    _supportPollingForeground = foreground;
    _syncThreadPolling();
  }

  void _change(VoidCallback update) {
    update();
    notifyListeners();
  }

  @override
  void dispose() {
    _active = false;
    _deliveries?.cancel();
    _threadPolling.dispose();
    super.dispose();
  }

  Future<void> loadInitialThread() async {
    _change(() {
      _loadingThread = true;
      _threadError = null;
    });

    try {
      final selectedTicketId = _ticketId;
      if (selectedTicketId == null) {
        if (!_active) {
          return;
        }
        _change(() {
          _ticketId = null;
          _threadClosed = false;
          _threadRefreshFailed = false;
          _hasOperatorReply = false;
          _loadingThread = false;
          _messages = _supportGreetingMessages(_assistantOnly);
        });
        _syncThreadPolling();
        return;
      }

      final thread = await _service.getTicket(
        hostPlatform: _hostPlatform,
        ticketId: selectedTicketId,
      );
      if (!_active) {
        return;
      }
      _change(() {
        _loadingThread = false;
        _applyThread(thread);
      });
      _onMessagesChanged?.call();
      _syncThreadPolling();
    } on SupportTicketFailure catch (error) {
      if (!_active) {
        return;
      }
      _change(() {
        _loadingThread = false;
        _threadClosed = false;
        _threadRefreshFailed = false;
        _hasOperatorReply = false;
        _threadError = error.message;
      });
      _syncThreadPolling();
    } catch (_) {
      if (!_active) {
        return;
      }
      _change(() {
        _loadingThread = false;
        _threadError = 'Не удалось загрузить историю поддержки.';
      });
    }
  }

  bool _applyThread(SupportTicketThread thread) {
    final nextVersion = _supportThreadVersion(thread);
    final changed = _threadVersion.isNotEmpty && _threadVersion != nextVersion;
    _threadVersion = nextVersion;
    _ticketId = thread.id;
    _threadClosed = thread.isClosed;
    if (thread.proposedAction?.id != _thread?.proposedAction?.id || thread.isClosed) _verification = null;
    _thread = thread;
    _assistantOnly = thread.assistantOnly;
    final nextMessages = _messagesFromThread(thread);
    _messages =
        nextMessages.isEmpty ? _supportGreetingMessages(_assistantOnly) : nextMessages;
    _hasOperatorReply = nextMessages.any(
      (message) => message.role == SupportChatRole.operator,
    );
    _threadRefreshFailed = false;
    return changed;
  }

  void _syncThreadPolling() {
    _threadPolling.configure(
      eligible: _active &&
          _ticketId != null &&
          !_loadingThread &&
          !_sending &&
          !_refreshingThread &&
          _threadError == null,
      foreground: _supportPollingForeground,
    );
  }

  Future<SupportPollingResult> _refreshActiveThread({
    bool pollingOwned = false,
  }) async {
    final activeTicketId = _ticketId;
    if (activeTicketId == null ||
        _loadingThread ||
        _sending ||
        _refreshingThread) {
      return SupportPollingResult.unchanged;
    }
    final requestedVersion = _threadVersion;
    bool resultIsCurrent() => !_sending &&
        _ticketId == activeTicketId && _threadVersion == requestedVersion;
    _change(() {
      _refreshingThread = true;
    });
    _syncThreadPolling();
    try {
      final thread = await _service.getTicket(
        hostPlatform: _hostPlatform,
        ticketId: activeTicketId,
      );
      if (!_active) {
        return SupportPollingResult.failed;
      }
      if (!resultIsCurrent()) {
        _change(() => _refreshingThread = false);
        _syncThreadPolling();
        return SupportPollingResult.unchanged;
      }
      var changed = false;
      _change(() {
        _refreshingThread = false;
        _threadError = null;
        changed = _applyThread(thread);
      });
      if (changed) {
        _onMessagesChanged?.call();
      }
      _syncThreadPolling();
      final result = changed
          ? SupportPollingResult.changed
          : SupportPollingResult.unchanged;
      if (!pollingOwned) {
        _threadPolling.recordExternalResult(result: result);
      }
      return result;
    } catch (_) {
      if (!_active) {
        return SupportPollingResult.failed;
      }
      if (!resultIsCurrent()) {
        _change(() => _refreshingThread = false);
        _syncThreadPolling();
        return SupportPollingResult.unchanged;
      }
      _change(() {
        _refreshingThread = false;
        _threadRefreshFailed = true;
      });
      _syncThreadPolling();
      if (!pollingOwned) {
        _threadPolling.recordExternalResult(
          result: SupportPollingResult.failed,
        );
      }
      return SupportPollingResult.failed;
    }
  }

  SupportConversationLifecycle get lifecycle {
    if (_loadingThread) {
      return SupportConversationLifecycle.loading;
    }
    if (_threadError != null || _threadRefreshFailed) {
      return SupportConversationLifecycle.offline;
    }
    if (_refreshingThread) {
      return SupportConversationLifecycle.refreshing;
    }
    if (_threadClosed) {
      return SupportConversationLifecycle.closed;
    }
    if (_hasOperatorReply) {
      return SupportConversationLifecycle.operator;
    }
    if (_ticketId != null) {
      return SupportConversationLifecycle.tracking;
    }
    return SupportConversationLifecycle.ready;
  }

  void _onDelivery(SupportDelivery event) {
    final message = _pending;
    if (!_active || message == null || message.id != event.id) return;
    if (event.rejected) {
      _change(() {
        message.rejected = true;
        _sendError = 'Обнови переписку и проверь сообщение перед повторной отправкой.';
      });
      return;
    }
    _change(() {
      _pending = null;
      _sendError = null;
      if (event.ticketId != null) _ticketId = event.ticketId;
    });
    if (event.ticketId != null) {
      _onMessageAccepted?.call(message.text);
      unawaited(loadInitialThread());
    }
  }

  Future<void> cancelPending() async {
    final item = _pending;
    if (item == null) return;
    try {
      await _outbox?.cancel(item);
    } catch (_) {
      if (_active) _change(() => _sendError = 'Сейчас проверяем доставку. Повтори через несколько секунд.');
    }
  }

  Future<({String summary, int version})> summary() => _service.prepareHandoff(_hostPlatform, _ticketId!);

  Future<void> changeStatus({bool? close, String? actionId, bool confirm = false, String? code}) async {
    final id = _ticketId;
    if (id == null || _sending || _loadingThread || _pending != null) return;
    _change(() { _sending = true; _sendError = null; });
    _syncThreadPolling();
    try {
      final result = close == null
          ? await _service.decideTicketAction(_hostPlatform, id, actionId!, confirm,
              confirmationId: confirm ? _verification?.id : null, code: code)
          : (ticket: await _service.setTicketClosed(_hostPlatform, id, close), verification: null);
      if (!_active) return;
      _change(() {
        _applyThread(result.ticket);
        _verification = result.verification;
      });
      _onMessagesChanged?.call();
    } catch (_) {
      if (_active) _change(() => _sendError = code == null
          ? 'Не удалось подтвердить действие. Обнови переписку.'
          : 'Код не удалось подтвердить. Проверь код и соединение.');
    } finally {
      if (_active) {
        _change(() => _sending = false);
        _syncThreadPolling();
      }
    }
  }

  void retry() {
    if (_pending != null) {
      unawaited(_outbox?.flush(_hostPlatform));
      return;
    }
    if (_ticketId == null) {
      unawaited(loadInitialThread());
      return;
    }
    _change(() {
      _threadRefreshFailed = false;
    });
    unawaited(_refreshActiveThread());
  }

  Future<void> send({
    required String text,
    required RouteMode routeMode,
    required bool attachDiagnostics,
    required String statusLabel,
    required Map<String, Object?> diagnostics,
    bool handoff = false,
    int? expectedVersion,
  }) async {
    text = text.trim();
    final human = !_assistantOnly || handoff;
    if (text.isEmpty || !canSubmit) {
      return;
    }
    if (text.length > 2000) {
      _change(() => _sendError = 'Сократи сообщение до 2 000 символов или отправь его по частям.');
      _onMessagesChanged?.call();
      return;
    }
    final previous = _pendingDraft;
    final clientId = previous != null && previous.text == text && previous.attached == attachDiagnostics &&
        previous.human == human && previous.version == expectedVersion
        ? previous.id : OperationalIdFactory().uuidV4();
    _pendingDraft = (text: text, attached: attachDiagnostics, id: clientId, human: human, version: expectedVersion);
    final pendingMessage = SupportChatMessage(
      role: SupportChatRole.user,
      body: text,
    );
    _change(() {
      _sendError = null;
      _messages.add(pendingMessage);
      _sending = true;
    });
    _syncThreadPolling();
    _onMessagesChanged?.call();

    try {
      final activeTicketId = _ticketId;
      if (activeTicketId != null) {
        final thread = await _service.sendMessage(
          hostPlatform: _hostPlatform,
          ticketId: activeTicketId,
          body: text,
          clientMessageId: clientId,
          requestOperator: handoff,
          expectedVersion: expectedVersion,
          routeMode: attachDiagnostics ? routeMode : null,
          statusLabel: attachDiagnostics ? statusLabel : '',
          diagnostics: attachDiagnostics ? diagnostics : const {},
        );
        if (!_active) {
          return;
        }
        _pendingDraft = null;
        _onMessageAccepted?.call(text);
        _change(() {
          _sending = false;
          _threadError = null;
          _applyThread(thread);
        });
        _onMessagesChanged?.call();
        _syncThreadPolling();
        return;
      }

      final receipt = await _service.createTicket(
        hostPlatform: _hostPlatform,
        routeMode: routeMode,
        statusLabel: attachDiagnostics ? statusLabel : '',
        subject: text.split('\n').first,
        body: text,
        clientMessageId: clientId,
        requestOperator: human,
        incidentId: _incidentId,
        diagnostics: attachDiagnostics ? diagnostics : const {},
      );
      _ticketId = receipt.ticketId;
      _assistantOnly = !human;
      if (!_active) {
        return;
      }
      _pendingDraft = null;
      _onMessageAccepted?.call(text);
      _change(() {
        _sending = false;
        _threadError = null;
        _threadRefreshFailed = false;
        _messages.add(
          SupportChatMessage(
            role: SupportChatRole.assistant,
            label: 'Поддержка',
            body:
                'Обращение №${receipt.ticketId} принято. Ответ появится здесь.',
          ),
        );
      });
      _onMessagesChanged?.call();
      _syncThreadPolling();
      final requestedVersion = _threadVersion;
      try {
        final thread = await _service.getTicket(
          hostPlatform: _hostPlatform,
          ticketId: receipt.ticketId,
        );
        if (!_active ||
            _sending ||
            _ticketId != receipt.ticketId ||
            _threadVersion != requestedVersion ||
            thread.messages.isEmpty) {
          return;
        }
        _change(() {
          _applyThread(thread);
        });
        _onMessagesChanged?.call();
        _syncThreadPolling();
      } catch (_) {
        // Keep the local confirmation when the immediate refresh is unavailable.
      }
    } catch (error) {
      if (!_active) return;
      _change(() {
        _sending = false;
        _messages.remove(pendingMessage);
        if (error is SupportPendingFailure) {
          _pending = error.messageToSend;
          _sendError = null;
        } else {
          _sendError = error is SupportTicketFailure ? error.message :
              'Отправка не подтверждена. Текст сохранён.';
        }
      });
      if (error is SupportTicketFailure && error.statusCode == 409) {
        unawaited(_refreshActiveThread());
      }
      _onMessagesChanged?.call();
      _syncThreadPolling();
    }
  }

  List<SupportChatMessage> _messagesFromThread(SupportTicketThread thread) {
    final messages = <SupportChatMessage>[];
    for (final message in thread.messages) {
      final body = message.body.trim();
      if (body.isEmpty) {
        continue;
      }
      final role = _supportRoleFromSender(message.senderRole);
      messages.add(
        SupportChatMessage(
          role: role,
          label: _supportLabelForRole(role),
          body: body,
        ),
      );
    }
    return messages;
  }

  String _supportThreadVersion(SupportTicketThread thread) {
    final buffer = StringBuffer();

    void writeField(Object value) {
      final text = value.toString();
      buffer
        ..write(text.length)
        ..write(':')
        ..write(text);
    }

    writeField(thread.id);
    writeField(thread.version);
    writeField(thread.assistantOnly);
    writeField(thread.status);
    writeField(thread.statusTitle);
    writeField(thread.updatedAt);
    writeField(thread.closedAt);
    writeField(thread.lastMessagePreview);
    for (final message in thread.messages) {
      writeField(message.id);
      writeField(message.senderRole);
      writeField(message.body);
      writeField(message.mediaType);
      writeField(message.createdAt);
    }
    return buffer.toString();
  }

  SupportChatRole _supportRoleFromSender(String senderRole) {
    final role = senderRole.toLowerCase();
    if (role == 'user') {
      return SupportChatRole.user;
    }
    if (role == 'admin' || role == 'operator' || role == 'support') {
      return SupportChatRole.operator;
    }
    return SupportChatRole.assistant;
  }

  String _supportLabelForRole(SupportChatRole role) {
    return switch (role) {
      SupportChatRole.user => '',
      SupportChatRole.operator => 'Поддержка',
      SupportChatRole.assistant => 'ИИ-помощник',
    };
  }

  Future<String?> submitFeedback({
    required RouteMode routeMode,
    required String statusLabel,
    required String subject,
    required String body,
    required Map<String, Object?> diagnostics,
  }) async {
    if (_sending) {
      return 'Дождись отправки текущего сообщения.';
    }
    final previous = _pendingFeedback;
    final clientId = previous != null && previous.text == body &&
            previous.subject == subject && previous.attached == diagnostics.isNotEmpty
        ? previous.id : OperationalIdFactory().uuidV4();
    _pendingFeedback = (subject: subject, text: body, attached: diagnostics.isNotEmpty, id: clientId);
    try {
      final receipt = await _service.createTicket(
        hostPlatform: _hostPlatform,
        routeMode: routeMode,
        statusLabel: statusLabel,
        subject: subject,
        requestOperator: true,
        body: body,
        clientMessageId: clientId,
        diagnostics: diagnostics,
      );
      _pendingFeedback = null;
      if (!_active) return null;
      _change(() => _messages.add(SupportChatMessage(
        role: SupportChatRole.assistant, label: 'Поддержка',
        body: 'Спасибо! Отзыв №${receipt.ticketId} появится в «Моих обращениях».',
      )));
      _onMessagesChanged?.call();
      return null;
    } on SupportPendingFailure {
      _pendingFeedback = null;
      if (_active) _change(() => _sendError = 'Отзыв сохранён. Доставку можно проверить в «Моих обращениях».');
      return null;
    } catch (_) {
      return 'Не удалось отправить отзыв. Проверь интернет и повтори.';
    }
  }
}

enum SupportChatRole { user, assistant, operator }

class SupportChatMessage {
  const SupportChatMessage({
    required this.role,
    required this.body,
    this.label = '',
  });

  final SupportChatRole role;
  final String body;
  final String label;
}

List<SupportChatMessage> _supportGreetingMessages(bool assistant) {
  return <SupportChatMessage>[
    SupportChatMessage(
      role: SupportChatRole.assistant,
      label: assistant ? 'ИИ-помощник' : 'Поддержка',
      body: assistant ? 'Опиши, что случилось. Можешь спросить о подписке или оплате без диагностики.'
          : 'Проверь текст перед отправкой. Специалист ответит здесь. Не присылай пароли и коды входа.',
    ),
  ];
}

enum SupportConversationLifecycle {
  loading,
  ready,
  tracking,
  refreshing,
  operator,
  closed,
  offline,
}
