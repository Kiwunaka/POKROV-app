import 'package:flutter/widgets.dart';

/// Plain view data for the screens. The runtime maps its own state onto
/// these classes; the widgets never read app state directly.

enum ConnectionPhase { off, connecting, on, error }

enum PokrovTab { protection, access, help, settings }

/// One widget on the main screen. The person chooses which widgets are
/// shown and in what order; a widget with [toggled] acts as a switch.
class HomeTile {
  const HomeTile({required this.id, required this.title, required this.value, required this.icon, this.onTap, this.toggled});

  final String id;
  final String title;
  final String value;
  final IconData icon;
  final VoidCallback? onTap;

  /// Non-null for switch widgets such as WARP; [onTap] flips it.
  final bool? toggled;
}

class NextStepTip {
  const NextStepTip({required this.title, required this.text, required this.icon});

  final String title;
  final String text;
  final IconData icon;
}

class HomeViewData {
  const HomeViewData({
    required this.phase,
    this.accessBadge = 'Доступ',
    this.connectedCountry = '',
    this.tiles = const <HomeTile>[],
    this.tip,
    this.showAdSlot = false,
    this.notificationsUnread = 0,
    this.statusLabel,
    this.actionLabel,
    this.autoWhitelistEnabled,
    this.errorTitle = 'Не получилось подключиться',
    this.errorMessage,
  });

  final ConnectionPhase phase;
  final String accessBadge;
  final String connectedCountry;
  final List<HomeTile> tiles;
  final NextStepTip? tip;
  final bool showAdSlot;
  final int notificationsUnread;
  final String? statusLabel;
  final String? actionLabel;
  final bool? autoWhitelistEnabled;
  final String errorTitle;
  final String? errorMessage;
}

class StatusRow {
  const StatusRow({required this.title, required this.detail, required this.ok});

  final String title;
  final String detail;
  final bool ok;
}

class StatusViewData {
  const StatusViewData({required this.phase, required this.title, required this.subtitle, required this.rows});

  final ConnectionPhase phase;
  final String title;
  final String subtitle;
  final List<StatusRow> rows;
}

class CountryOption {
  const CountryOption({
    required this.code, required this.name, this.pingMs, this.available = true, this.servers = const [],
  });

  final String code;
  final String name;
  final int? pingMs;
  final bool available;
  final List<LocationServerOption> servers;

  bool get connected => servers.any((server) => server.connected);

  String? get selectionNote {
    if (connected) return available ? 'Сейчас подключено' : 'Сейчас подключено · Выбрать вручную нельзя';
    return available ? null : 'Сейчас недоступна';
  }
}

enum LocationServerState { operational, unavailable, degraded, maintenance, unknown }

class LocationServerOption {
  const LocationServerOption({
    required this.code,
    required this.name,
    required this.state,
    this.detail,
    this.selected = false,
    this.connected = false,
    this.pingMs,
    this.onTap,
  });

  final String code;
  final String name;
  final LocationServerState state;
  final String? detail;
  final bool selected;
  final bool connected;
  final int? pingMs;
  final VoidCallback? onTap;

  // The catalog controls new selections. Only the live tunnel tells us
  // which server is connected, even if it is no longer offered.
  String get description => [
    if (connected) 'Подключён' else if (selected) 'Выбран',
    if (state == LocationServerState.maintenance) 'Техработы'
    else if (state == LocationServerState.unavailable && !connected) 'Недоступен'
    else ...[
      if (state == LocationServerState.degraded) 'Есть сбои'
      else if (!connected && state == LocationServerState.operational && onTap != null) 'Работает'
      else if (!connected && state == LocationServerState.unknown) 'Статус неизвестен',
      if (onTap == null) 'Выбрать вручную нельзя',
    ],
    if (detail != null) detail!,
    if (pingMs != null) '$pingMs мс',
  ].join(' · ');
}

class LocationsViewData {
  const LocationsViewData({
    required this.countries,
    this.selectedCode,
    this.notice,
    this.favoriteCountries = const [],
    this.favoriteNodes = const [],
    this.onFavoriteCountry,
    this.onFavoriteNode,
    this.onUnavailable,
  });

  final List<CountryOption> countries;
  final List<String> favoriteCountries;
  final List<String> favoriteNodes;
  final ValueChanged<String>? onFavoriteCountry;
  final ValueChanged<String>? onFavoriteNode;
  final void Function(CountryOption, LocationServerOption?)? onUnavailable;

  /// null means «Авто».
  final String? selectedCode;
  final String? notice;
}

class RouteModeOption {
  const RouteModeOption({required this.id, required this.title, required this.description, this.recommended = false});

  final String id;
  final String title;
  final String description;
  final bool recommended;
}

class RulesViewData {
  const RulesViewData({
    required this.modes,
    required this.selectedId,
    required this.appliedId,
    this.appsSummary = 'не выбраны',
    this.presetsSummary = 'видео, ИИ, соцсети',
    this.expertSummary = 'DNS, сеть',
    this.warning,
  });

  final List<RouteModeOption> modes;
  final String selectedId;
  final String appliedId;
  final String appsSummary;
  final String presetsSummary;
  final String expertSummary;

  /// One-line soft warning, e.g. «Список приложений не обновился».
  final String? warning;

  bool get hasPendingChange => selectedId != appliedId;
}

class AccessViewData {
  const AccessViewData({
    this.accessBadge = 'Доступ',
    this.accessTitle = 'Нет сведений о доступе',
    this.accessDetail = '',
    this.accessProgress,
    this.accountLinked = '',
    this.bonuses = '',
  });

  final String accessBadge;
  final String accessTitle;
  final String accessDetail;
  final double? accessProgress;
  final String accountLinked;
  final String bonuses;
}

/// One entry of the Settings list; the same entries feed the search.
class SettingsEntry {
  const SettingsEntry({required this.group, required this.title, this.hint = '', this.value, this.keywords = '', required this.icon, this.onTap, this.toggled});

  final String group;
  final String title;
  final String hint;
  final String? value;
  final String keywords;
  final IconData icon;
  final VoidCallback? onTap;

  /// Non-null for an inline switch; [onTap] flips it.
  final bool? toggled;
}

class PlanOption {
  const PlanOption({required this.id, required this.short, required this.title, required this.price, required this.perMonth, required this.saving,
    this.originalPrice = '', this.comparison = ''});

  final String id;
  final String short;
  final String title;
  final String price;
  final String perMonth;
  final String saving;
  final String originalPrice;
  final String comparison;
}

class RenewViewData {
  const RenewViewData({required this.current, required this.plans, required this.selectedId, required this.introOffer});

  final String current;
  final List<PlanOption> plans;
  final String selectedId;
  final String introOffer;

  PlanOption? get selected => plans.where((p) => p.id == selectedId).firstOrNull;
}

class ChatMessage {
  const ChatMessage.user(this.text)
      : fromUser = true,
        short = null,
        steps = const <String>[],
        author = '', actions = const [];

  const ChatMessage.assistant({required String this.short, required this.steps, this.author = 'ИИ-помощник', this.actions = const []})
      : fromUser = false,
        text = '';

  final bool fromUser;
  final String text;
  final String? short;
  final List<String> steps;
  final String author;
  final List<({String id, String label})> actions;
}

class SupportViewData {
  const SupportViewData({required this.topics, required this.messages, this.busy = false, this.busyLabel = 'Готовим ответ…', this.notice, this.subtitle = 'Напиши вопрос в чат'});

  final List<String> topics;
  final List<ChatMessage> messages;
  final bool busy;
  final String busyLabel;
  final String? notice;
  final String subtitle;
}

enum BonusState { done, locked, available }

class BonusItem {
  const BonusItem({required this.title, required this.subtitle, required this.state, this.id = '', this.actionable = true});

  final String title;
  final String subtitle;
  final BonusState state;
  final String id;
  final bool actionable;
}

class Achievement {
  const Achievement(this.label, {required this.earned, this.description = ''});

  final String label;
  final bool earned;
  final String description;
}

class BonusesViewData {
  const BonusesViewData({required this.total, required this.totalCaption, required this.breakdown, required this.items, required this.achievements, this.notice});

  final String total;
  final String totalCaption;
  final String breakdown;
  final List<BonusItem> items;
  final List<Achievement> achievements;
  final String? notice;
}

enum DiagnosticTone { pending, attention, ok }

class DiagnosticRow {
  const DiagnosticRow({required this.title, required this.value, required this.tone});

  final String title;
  final String value;
  final DiagnosticTone tone;
}

class DiagnosticsViewData {
  const DiagnosticsViewData({required this.headline, required this.body, required this.rows, required this.supportCode, this.healthy = false});

  final String headline;
  final String body;
  final List<DiagnosticRow> rows;

  /// Already masked for display, e.g. «PSD2-••••-••••».
  final String supportCode;
  final bool healthy;
}
