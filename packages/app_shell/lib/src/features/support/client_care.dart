part of '../../../app_first_runtime_bootstrap.dart';

class ClientReminders {
  ClientReminders.fromJson(Map<String, dynamic> data)
      : selected = {
          for (final name in const ['enabled', 'trial', 'renewal', 'checkout', 'offers', 'feedback', 'help'])
            if (_clientBool(data[name])) name,
        },
        channels = (data['channels'] as List? ?? const []).whereType<String>().toSet(),
        devices = {
          for (final device in (data['devices'] as List? ?? const []).whereType<Map>())
            _clientText(device['id']): _clientText(device['label']),
        },
        topicCountries = {
          for (final entry in _clientMap(data['topic_countries']).entries)
            if (const {'offers', 'feedback'}.contains(entry.key))
              entry.key: (entry.value as List? ?? const []).whereType<String>().toSet(),
        },
        country = _clientText(data['country']),
        thisDevice = _clientText(data['this_device_id']),
        primary = _clientText(data['primary']),
        backup = _clientText(data['backup']),
        device = _clientText(data['device_id']),
        checkoutPlan = _clientText(data['checkout_plan']),
        deliverable = _clientBool(data['deliverable']),
        trialReminder = DateTime.tryParse(_clientText(data['trial_reminder_at']))?.toLocal();

  final Set<String> selected;
  final Set<String> channels;
  String get availablePrimary => channels.contains(primary) ? primary : '';
  String get availableBackup => channels.contains(backup) ? backup : '';
  final Map<String, String> devices;
  final Map<String, Set<String>> topicCountries;
  Set<String> get countries => topicCountries.values.expand((codes) => codes).toSet();
  bool allows(String topic, String residence) =>
      residence.isNotEmpty && topicCountries[topic]?.contains(residence) == true;
  final String country;
  final String thisDevice;
  final String primary;
  final String backup;
  final String device;
  final String checkoutPlan;
  final bool deliverable;
  final DateTime? trialReminder;

  DateTime? get confirmedTime =>
      deliverable && selected.contains('enabled') && selected.contains('trial') ? trialReminder : null;
}

class ClientReturnOffer {
  ClientReturnOffer.fromJson(Map<String, dynamic> data)
      : available = _clientBool(data['available']),
        extra = _clientText(data['extra']),
        activated = DateTime.tryParse(_clientText(data['activated_at'])) != null,
        days = int.tryParse(_clientText(data['days'])) ?? 0,
        deadline = DateTime.tryParse(_clientText(data['deadline']))?.toLocal(),
        endsAt = DateTime.tryParse(_clientText(data['ends_at']))?.toLocal(),
        canAnswer = _clientBool(data['can_answer']),
        trialSurvey = _clientBool(data['trial_survey']),
        trialEnded = _clientBool(data['trial_ended']),
        bonusAvailable = _clientBool(data['bonus_available']),
        paymentPending = _clientBool(data['payment_pending']),
        supportPending = _clientBool(data['support_pending']),
        checkoutPlan = _clientText(data['checkout_plan']),
        help = _clientBool(data['help']);

  final bool available;
  final String extra;
  final bool activated;
  final int days;
  final DateTime? deadline;
  final DateTime? endsAt;
  final bool canAnswer;
  final bool trialSurvey;
  final bool trialEnded;
  final bool bonusAvailable;
  final bool paymentPending;
  final bool supportPending;
  final bool help;
  final String checkoutPlan;

  bool get showOffer => !paymentPending && !supportPending && (available || canAnswer || trialSurvey);
}

class ClientIncident {
  ClientIncident.fromJson(Map<String, dynamic> data)
      : id = _clientText(data['id']),
        title = _clientText(data['title']),
        summary = _clientText(data['reason'] ?? data['summary']),
        action = _clientText(data['action']),
        scope = _clientText(data['scope']),
        feature = _clientText(data['feature']),
        nodeCodes = (data['nodeCodes'] as List? ?? const []).whereType<String>().toList(),
        nextUpdate = DateTime.tryParse(_clientText(data['nextUpdateAt']))?.toLocal(),
        ended = DateTime.tryParse(_clientText(data['endedAt'] ?? data['resolvedAt'])) != null,
        days = int.tryParse(_clientText(data['days'])) ?? 0,
        expires = DateTime.tryParse(_clientText(data['expiresAt']))?.toLocal(),
        subscribed = _clientBool(data['subscribed']);

  final String id;
  final String title;
  final String summary;
  final String action;
  final String scope;
  final String feature;
  final List<String> nodeCodes;
  final DateTime? nextUpdate;
  final bool ended;
  final int days;
  final DateTime? expires;
  final bool subscribed;
}

class ClientCare {
  const ClientCare(this._app, this.platform);

  final AppFirstRuntimeBootstrapper _app;
  final HostPlatform platform;

  Future<Map<String, dynamic>> _request(String path, [Map<String, Object?>? body]) =>
      _app._requestClientJsonWithSession(
        hostPlatform: platform,
        method: body == null ? 'GET' : 'POST',
        path: '/api/client/$path',
        body: body,
        allowInitialTrial: false,
      );

  Future<ClientReminders> reminders([Map<String, Object?>? changes]) async =>
      ClientReminders.fromJson(await _request('notifications/preferences', changes));

  Future<String> discovery(String choice) async =>
      _clientText((await _request('discovery', {'choice': choice}))['state']);

  Future<ClientReturnOffer> offer({bool viewed = false}) async => ClientReturnOffer.fromJson(await _request(
        viewed ? 'notifications/return?viewed=true' : 'notifications/return',
      ));

  Future<ClientReturnOffer> activate({String? reason, String comment = ''}) async =>
      ClientReturnOffer.fromJson(await _request('notifications/return', {
        if (reason != null) 'reason': reason,
        if (comment.trim().isNotEmpty) 'comment': comment.trim(),
      }));

  Future<void> declineTrialSurvey() async {
    await _request('notifications/survey', {'skip': true});
  }

  Future<bool> answerTrial(String reason, String comment) async {
    final result = await _request('notifications/survey', {
      'reason': reason,
      if (comment.trim().isNotEmpty) 'comment': comment.trim(),
    });
    return _clientBool(result['help']);
  }

  Future<({List<ClientIncident> items, DateTime? checkedAt, bool stale})> incidents() async {
    const key = 'pokrov.incidents.v1';
    final storage = PokrovSecureStorage();
    final owner = await _app.notificationCacheOwner(hostPlatform: platform);
    List<ClientIncident> parse(Object? raw) => [
          for (final item in (raw as List).whereType<Map<String, dynamic>>()) ClientIncident.fromJson(item),
        ];
    try {
      final result = await _request('incidents');
      final rows = [
        ...result['incidents'] as List,
        ...?result['recovered'] as List?,
        ...?result['compensations'] as List?,
      ];
      final items = parse(rows);
      final now = DateTime.tryParse(_clientText(result['checkedAt']))?.toLocal() ?? DateTime.now();
      if (owner != null) {
        try {
          await storage.write(
              key: key,
              value: jsonEncode({
                'owner': owner,
                'at': now.toUtc().toIso8601String(),
                'items': rows,
              }));
        } catch (_) {
          // A storage error must not hide current service status.
        }
      }
      return (items: items, checkedAt: now, stale: false);
    } catch (_) {
      if (owner != null) {
        try {
          final cache = jsonDecode(await storage.read(key: key) ?? 'null');
          if (cache is Map && cache['owner'] == owner) {
            return (
              items: parse(cache['items']),
              checkedAt: DateTime.tryParse(_clientText(cache['at']))?.toLocal(),
              stale: true
            );
          }
        } catch (_) {
          // Local instructions remain available without a previous status check.
        }
      }
      return (items: <ClientIncident>[], checkedAt: null, stale: true);
    }
  }

  Future<bool> watch(ClientIncident incident, {String? nodeCode, String? countryCode}) async {
    final result = await _request('incidents/${Uri.encodeComponent(incident.id)}/watch', {
      if (incident.scope == 'location' && countryCode != null) 'country_code': countryCode,
      if (incident.scope == 'location' && countryCode == null) 'node_code': nodeCode,
    });
    return _clientBool(result['subscribed']);
  }
}
