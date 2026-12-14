part of '../../../app_first_runtime_bootstrap.dart';

class PendingSupportMessage {
  PendingSupportMessage(this.owner, this.ticketId, this.payload,
      {this.checking = true, this.rejected = false});

  final String owner;
  final int? ticketId;
  final Map<String, Object?> payload;
  bool checking;
  bool rejected;
  String get id => payload['client_message_id'] as String;
  String get text => payload['body'] as String;
  String get status => rejected
      ? 'Нужно проверить сообщение'
      : checking
          ? 'Проверяем доставку'
          : 'Ждём подключения';

  Map<String, Object?> toJson() => {
        'owner': owner,
        'ticket': ticketId,
        'payload': payload,
        'checking': checking,
        'rejected': rejected,
      };

  factory PendingSupportMessage.fromJson(Map<String, dynamic> row) => PendingSupportMessage(
        row['owner'] as String,
        row['ticket'] as int?,
        row['payload'] as Map<String, dynamic>,
        checking: row['checking'] == true,
        rejected: row['rejected'] == true,
      );
}

class SupportPendingFailure extends SupportTicketFailure {
  SupportPendingFailure(this.messageToSend) : super(messageToSend.status);
  final PendingSupportMessage messageToSend;
}

typedef SupportDelivery = ({String id, int? ticketId, bool rejected});

/// Only submitted messages enter secure storage. Account and installation are
/// checked again inside each network attempt, including a session refresh.
class SupportOutbox {
  SupportOutbox(this._app, {PokrovSecureStorage? storage}) : _storage = storage ?? PokrovSecureStorage();
  final AppFirstRuntimeBootstrapper _app;
  final PokrovSecureStorage _storage;
  final _events = StreamController<SupportDelivery>.broadcast();
  Stream<SupportDelivery> get events => _events.stream;
  static const _key = 'pokrov.support.pending.v1';
  final _inFlight = <String>{};
  Future<void> _writes = Future.value();
  Future<void>? _flushing;
  Timer? _retry;
  bool _active = false;

  void setActive(HostPlatform host, bool value) {
    _active = value;
    _retry?.cancel();
    _retry = null;
    if (value) unawaited(flush(host));
  }

  void _scheduleRetry(HostPlatform host) {
    if (!_active || _retry != null) return;
    _retry = Timer(const Duration(seconds: 30), () {
      _retry = null;
      if (_active) unawaited(flush(host));
    });
  }

  Future<List<PendingSupportMessage>> _read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return [];
    return [
      for (final row in jsonDecode(raw) as List) PendingSupportMessage.fromJson(row as Map<String, dynamic>)
    ];
  }

  Future<void> _edit(void Function(List<PendingSupportMessage>) edit) {
    final task = _writes.then((_) async {
      final rows = await _read();
      edit(rows);
      if (rows.isEmpty) {
        await _storage.delete(key: _key);
      } else {
        await _storage.write(key: _key, value: jsonEncode(rows));
      }
    });
    _writes = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  Future<List<PendingSupportMessage>> pending(HostPlatform host) async {
    await _writes;
    final rows = await _read();
    if (rows.isEmpty) return [];
    final owner = await _app.notificationCacheOwner(hostPlatform: host);
    return rows.where((message) => message.owner == owner).toList();
  }

  Future<void> cancel(PendingSupportMessage message) async {
    if (_inFlight.contains(message.id)) throw const SupportTicketFailure('Уже проверяем доставку.');
    await _edit((list) => list.removeWhere((item) => item.id == message.id && item.owner == message.owner));
    _events.add((id: message.id, ticketId: null, rejected: false));
  }

  Future<Map<String, dynamic>> submit(HostPlatform host, int? ticketId, Map<String, Object?> payload) async {
    final owner = await _app.notificationCacheOwner(hostPlatform: host);
    if (owner == null) throw const SupportTicketFailure('Войди в аккаунт и повтори отправку.');
    final message = PendingSupportMessage(owner, ticketId, payload);
    if (!_inFlight.add(message.id)) throw SupportPendingFailure(message);
    try {
      try {
        await _edit((list) {
          list.removeWhere((item) => item.id == message.id && item.owner == message.owner);
          list.add(message);
        });
      } catch (_) {
        throw const SupportTicketFailure(
            'Не удалось сохранить сообщение на устройстве. Текст остался в чате.');
      }
      return await _deliver(host, message, retry: false);
    } finally {
      _inFlight.remove(message.id);
    }
  }

  Future<void> flush(HostPlatform host) => _flushing ??= _drain(host).whenComplete(() => _flushing = null);

  Future<void> _drain(HostPlatform host) async {
    try {
      final rows = await pending(host);
      for (final item in rows) {
        if (item.rejected || !_inFlight.add(item.id)) continue;
        try {
          await _writes;
          if (!(await _read()).any((row) => row.id == item.id && row.owner == item.owner)) continue;
          await _deliver(host, item, retry: true);
        } on SupportPendingFailure {
          return;
        } on SupportTicketFailure {
          // Other conversations can still be delivered.
        } finally {
          _inFlight.remove(item.id);
        }
      }
    } catch (_) {
      // Storage may be locked until the next foreground or network event.
    }
  }

  Future<Map<String, dynamic>> _deliver(HostPlatform host, PendingSupportMessage item,
      {required bool retry}) async {
    final binding = jsonDecode(item.owner) as List;
    final id = item.ticketId;
    Map<String, dynamic> result;
    int? confirmed;
    try {
      result = await _app._requestClientJsonWithSession(
        hostPlatform: host,
        method: 'POST',
        path: id == null ? '/api/tickets' : '/api/tickets/$id/messages',
        body: item.payload,
        requiredBinding: _RuntimeStatsBinding(binding[0] as String, binding[1] as String),
        allowInitialTrial: false,
        requestTimeoutOverride: _app.supportAssistantRequestTimeout,
      );
      confirmed = int.tryParse(_clientText(_app._readMap(result['ticket'])['id']));
      if (confirmed == null || confirmed <= 0 || id != null && id != confirmed) {
        throw const SupportTicketFailure('Нет подтверждения доставки.');
      }
    } catch (error) {
      final failure = error is BootstrapFailure ? error : null;
      final status = failure?.statusCode;
      final refused =
          status != null && status >= 400 && status < 500 && !const {401, 408, 429}.contains(status);
      item.rejected = refused;
      if (!retry &&
          (error is SocketException ||
              const {'request_socket', 'request_tls'}.contains(failure?.apiFailureKind)))
        item.checking = false;
      await _edit((rows) {
        final index = rows.indexWhere((row) => row.id == item.id && row.owner == item.owner);
        if (index < 0) return;
        if (refused && !retry) {
          rows.removeAt(index);
        } else {
          rows[index] = item;
        }
      });
      if (refused) {
        if (retry) _events.add((id: item.id, ticketId: null, rejected: true));
        throw SupportTicketFailure(
            status == 409
                ? 'Переписка изменилась. Проверь её перед отправкой.'
                : 'Сообщение отклонено. Проверь текст и попробуй снова.',
            statusCode: status);
      }
      _scheduleRetry(host);
      throw SupportPendingFailure(item);
    }
    try {
      await _edit((rows) => rows.removeWhere((row) => row.id == item.id && row.owner == item.owner));
    } catch (_) {
      // A repeated delivery carries the original idempotency key.
    }
    _events.add((id: item.id, ticketId: confirmed, rejected: false));
    return result;
  }
}
