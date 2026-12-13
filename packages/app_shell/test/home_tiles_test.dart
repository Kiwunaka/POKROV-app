import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';

void main() {
  Future<void> boot(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _Client(),
      firstLaunchStore: _CompletedFirstLaunch(),
      clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  testWidgets('route widget opens the route page for everyone and back returns home', (tester) async {
    await boot(tester);
    for (final title in ['Маршрут и приложения', 'Проверить соединение', 'Мои устройства']) {
      expect(find.text(title), findsOneWidget, reason: '$title is a default widget');
    }
    expect(find.byKey(const ValueKey('home-country-picker')), findsOneWidget);
    expect(find.text('Просто'), findsNothing);
    await tester.tap(find.text('Маршрут и приложения'));
    await settle(tester);
    expect(find.text('Что идёт через POKROV'), findsOneWidget);
    expect(find.text('Россия напрямую'), findsWidgets);
    expect(find.text('Приложения'), findsOneWidget);
    await tester.tap(find.text('Всё через POKROV'));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await settle(tester);
    expect(find.byTooltip('Изменить виджеты'), findsOneWidget);
    expect(find.text('Изменения не применены'), findsOneWidget);
    await tester.tap(find.text('Отменить изменения'));
    await settle(tester);
    expect(find.text('Изменения не применены'), findsNothing);
    expect(find.text('Россия напрямую'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('upgrades respect empty panels and a custom action order', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final saved in [<String>[], ['devices', 'country', 'warp']]) {
      await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
        key: ValueKey(saved),
        appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
        bootstrapper: _Client(), firstLaunchStore: _CompletedFirstLaunch(),
        clientExperienceStore: _MemoryExperience(), themeMode: ThemeMode.light,
        onThemeModeChanged: (_) {}, homeTilesStore: _MemoryTiles(saved),
      )));
      await settle(tester);
      expect(find.byKey(const ValueKey('home-tile-route')), findsNothing);
      expect(find.byKey(const ValueKey('home-edit-tiles')), findsOneWidget);
      final actions = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
          (w.key as ValueKey<String>).value.startsWith('home-tile-'));
      expect(tester.widgetList(actions).map((w) => (w.key as ValueKey<String>).value),
          saved.map((id) => 'home-tile-$id'));
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settings search reaches expert settings', (tester) async {
    await boot(tester);
    await tester.tap(find.text('Настройки').last);
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('settings-search')), 'wifi');
    await settle(tester);
    expect(find.text('Тема'), findsNothing);
    await tester.tap(find.text('Доверенный Wi-Fi'));
    await settle(tester);
    expect(find.byKey(const ValueKey('rules-trusted-wifi-detect')).hitTestable(), findsOneWidget,
      reason: 'A search result takes you to the actual control without scrolling through other settings.');
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await settle(tester);
    final search = find.byKey(const ValueKey('settings-search'));
    expect(tester.widget<TextField>(search).controller!.text, 'wifi');
    await tester.enterText(search, 'принтер');
    await settle(tester);
    await tester.tap(find.text('Локальная сеть'));
    await settle(tester);
    expect(find.byKey(const ValueKey('rules-lan-subnets')).hitTestable(), findsOneWidget);
    expect(find.byKey(const ValueKey('rules-dns-picker')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failed answer retries the same question and operator handoff keeps the draft', (tester) async {
    final client = _SupportBridge();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: client,
      supportTicketService: client,
      firstLaunchStore: _CompletedFirstLaunch(),
      clientExperienceStore: _MemoryExperience(),
    ));
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pump();
      await tester.tap(finder);
      await settle(tester);
      await settle(tester);
    }
    await settle(tester);
    await tap(find.text('Помощь').last);
    await tap(find.text('Не подключается').last);
    expect(find.text('Не удалось получить ответ'), findsOneWidget);
    await tap(find.text('Запросить ответ ещё раз'));
    expect(client.questions, ['Не подключается', 'Не подключается']);
    expect(find.text('Проверь, есть ли интернет на устройстве.'), findsOneWidget);
    expect(find.text('Не подключается'), findsNWidgets(2)); // one topic, one message
    final composer = find.byKey(const ValueKey('support-composer'));
    await tester.enterText(composer, 'Не подключается на телефоне');
    await tap(find.text('Как проверить доступ'));
    expect(client.questions.last, 'Как проверить доступ и подписку?');
    expect(tester.widget<TextField>(composer).controller!.text, 'Не подключается на телефоне');
    await tap(find.text('Позвать оператора'));
    expect(tester.widget<TextField>(composer).controller!.text, 'Не подключается на телефоне');
    await tester.enterText(composer, 'Не подключается');
    expect(tester.widget<TextField>(composer).controller!.text, 'Не подключается');
    expect(client.submissions, isEmpty);
    final send = find.byKey(const ValueKey('support-send-action'));
    await tap(send);
    expect(tester.widget<TextField>(composer).controller!.text, 'Не подключается');
    expect(client.operatorRequested, isTrue);
    expect(find.text('Отправить ещё раз'), findsOneWidget);
    await tap(send);
    expect(client.submissions, hasLength(2));
    expect(client.submissions.toSet(), hasLength(1));
    expect(client.body, 'Не подключается');
    expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a widget added in the picker appears on the main screen', (tester) async {
    await boot(tester);
    expect(find.byKey(const ValueKey('home-tile-help')), findsNothing);
    final edit = find.byKey(const ValueKey('home-edit-tiles'));
    await tester.ensureVisible(edit);
    await tester.pump();
    await tester.tap(edit);
    await settle(tester);
    final add = find.bySemanticsLabel('Добавить: Помощь');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await settle(tester);
    Navigator.of(tester.element(find.byKey(const ValueKey('home-tiles-sheet')))).pop();
    await settle(tester);
    final help = find.byKey(const ValueKey('home-tile-help'));
    expect(help, findsOneWidget);
    await tester.ensureVisible(help);
    await tester.pump();
    await tester.tap(help);
    await settle(tester);
    expect(find.text('Позвать оператора'), findsOneWidget, reason: 'the Help widget opens the Help tab');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _MemoryTiles extends PokrovFileHomeTilesStore {
  const _MemoryTiles(this.saved);
  final List<String> saved;
  @override
  Future<List<String>?> read() async => saved;
}

class _Client implements ManagedProfileBootstrapper, AppFirstClientDataService {
  @override
  Future<ClientNotificationInbox> fetchClientNotifications({required HostPlatform hostPlatform, String after = ''}) async =>
      const ClientNotificationInbox(items: [], nextCursor: '', unreadCount: 0);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _SupportBridge extends _Client implements SupportTicketService {
  final questions = <String>[];
  final submissions = <String>[];
  String body = '';
  bool operatorRequested = false;

  @override
  Future<ClientSupportAssistantReply> askSupportAssistant({
    required HostPlatform hostPlatform,
    required String message,
    int? ticketId,
    String? assistantSessionId,
    Map<String, Object?> safeDiagnostics = const {},
  }) async {
    questions.add(message);
    if (questions.length == 1) throw StateError('offline');
    return const ClientSupportAssistantReply(
      reply: 'Проверь, есть ли интернет на устройстве.',
      shouldEscalate: true,
      suggestedActions: [ClientSupportAssistantAction(key: 'open_subscription', label: 'Доступ')],
      source: ClientSupportAssistantSource.pokrovAssistant,
    );
  }

  @override
  Future<List<SupportTicketThread>> listTickets({required HostPlatform hostPlatform, int limit = 5}) async => const [];

  @override
  Future<SupportTicketReceipt> createTicket({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required String statusLabel,
    required String body,
    required String clientMessageId,
    bool requestOperator = false,
    String subject = '',
    Map<String, Object?> diagnostics = const {},
  }) async {
    expect(diagnostics, isEmpty);
    this.body = body;
    operatorRequested = requestOperator;
    submissions.add(clientMessageId);
    if (submissions.length == 1) throw StateError('lost response');
    return const SupportTicketReceipt(ticketId: 12, statusTitle: 'Открыто', messageCount: 1);
  }
}

class _CompletedFirstLaunch implements PokrovFirstLaunchStore {
  @override
  Future<bool> isCompleted() async => true;
  @override
  Future<void> markCompleted() async {}
}

class _MemoryExperience implements PokrovClientExperienceStore {
  @override
  Future<PokrovClientExperienceState> read() async => const PokrovClientExperienceState.empty();
  @override
  Future<void> write(PokrovClientExperienceState state) async {}
}
