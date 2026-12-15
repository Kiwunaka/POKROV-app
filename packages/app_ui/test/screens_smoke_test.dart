import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_ui/pokrov_app_ui.dart';
import '../example/lib/sample_data.dart';

/// Loads the real Onest and Unbounded so layout checks match the device.
Future<void> _loadFonts() async {
  final loader = FontLoader(pokrovFontFamily);
  for (final weight in ['Regular', 'Medium', 'SemiBold', 'Bold', 'ExtraBold']) {
    loader.addFont(rootBundle.load('assets/fonts/Onest-$weight.ttf'));
  }
  await loader.load();
  final display = FontLoader(pokrovDisplayFontFamily);
  for (final weight in ['SemiBold', 'Bold', 'ExtraBold']) {
    display.addFont(rootBundle.load('assets/fonts/Unbounded-$weight.ttf'));
  }
  await display.load();
}

Future<void> _pump(WidgetTester tester, Widget child, {double textScale = 1}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: pokrovUiTheme(), home: MediaQuery(data: MediaQueryData(textScaler: TextScaler.linear(textScale)), child: Scaffold(body: child))));
  await tester.pump(const Duration(seconds: 1));
}

void _noop() {}

List<HomeTile> _tiles({bool warp = false, VoidCallback? onWarp}) => [
  HomeTile(id: 'country', title: 'Страна', value: 'Авто', icon: Icons.public_rounded, onTap: _noop),
  HomeTile(id: 'route', title: 'Маршрут', value: 'Россия напрямую', icon: Icons.alt_route_rounded, onTap: _noop),
  HomeTile(id: 'bypass', title: 'Обход блокировок', value: 'Включён', icon: Icons.turn_right_rounded, onTap: _noop),
  HomeTile(id: 'warp', title: 'WARP', value: 'Если сайты не открываются', icon: Icons.cloud_outlined, toggled: warp, onTap: onWarp ?? _noop),
];

void main() {
  setUpAll(_loadFonts);

  for (final phase in ConnectionPhase.values) {
    testWidgets('home ${phase.name} shows the chosen widgets', (tester) async {
      await _pump(
        tester,
        HomeScreen(
          data: PokrovSampleData.home(phase: phase, tiles: _tiles()),
          onToggle: _noop,
          onOpenStatus: _noop,
          onOpenAccess: _noop,
          onEditTiles: _noop,
        ),
      );
      expect(find.text('POKROV VPN'), findsOneWidget);
      expect(find.text('Маршрут'), findsOneWidget);
      expect(find.byTooltip('Изменить виджеты'), findsOneWidget);
      expect(find.text('Не получилось подключиться'), phase == ConnectionPhase.error ? findsOneWidget : findsNothing);
      expect(find.text('VPN подключён'), phase == ConnectionPhase.on ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('home updates the connection status while tickers are muted', (tester) async {
    final phase = ValueNotifier(ConnectionPhase.connecting);
    addTearDown(phase.dispose);
    await _pump(
      tester,
      TickerMode(
        enabled: false,
        child: ValueListenableBuilder<ConnectionPhase>(
          valueListenable: phase,
          builder: (context, value, child) => HomeScreen(
            data: HomeViewData(phase: value),
            onToggle: _noop,
            onOpenStatus: _noop,
            onOpenAccess: _noop,
          ),
        ),
      ),
    );
    expect(find.descendant(of: find.byKey(const ValueKey('home-status')), matching: find.text('Подключаемся…')), findsOneWidget);

    phase.value = ConnectionPhase.off;
    await tester.pump();

    expect(find.text('Подключить'), findsOneWidget);
    expect(find.text('VPN выключен'), findsOneWidget);
    expect(find.text('Подключаемся…'), findsNothing);
  });

  testWidgets('connected button stops requesting frames after its pulses', (tester) async {
    await _pump(tester, const PokrovConnectButton(phase: ConnectionPhase.on, onPressed: _noop));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pump(const Duration(seconds: 7));
    expect(tester.binding.transientCallbackCount, 0);
    expect(find.text('Отключить'), findsOneWidget);
  });

  for (final desktop in [false, true]) {
    testWidgets('temporary country action on the home screen desktop=$desktop', (tester) async {
      tester.view.physicalSize = desktop ? const Size(1120, 790) : const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const label = 'Подключиться через Нидерланды';
      var accepted = 0;
      final home = HomeScreen(
        desktop: desktop,
        data: HomeViewData(phase: ConnectionPhase.error, tiles: _tiles(),
          errorTitle: 'Подключение не установлено',
          errorMessage: 'Не удалось подключиться через Испанию. Можно сменить страну до отключения VPN.'),
        routeAlternative: (label: label, onTap: () => accepted++),
        onToggle: _noop, onOpenStatus: _noop, onOpenAccess: _noop, onRepair: _noop, onHelp: _noop,
      );
      await tester.pumpWidget(MaterialApp(theme: pokrovUiTheme(), home: Scaffold(body: home)));
      await tester.pump(const Duration(seconds: 1));
      await tester.ensureVisible(find.text(label));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text(label));
      expect(accepted, 1);
    });
  }

  testWidgets('home shows the observed failure and the available action', (tester) async {
    var actions = 0;
    await _pump(tester, HomeScreen(
      data: const HomeViewData(phase: ConnectionPhase.error,
        errorTitle: 'Трафик заблокирован',
        errorMessage: 'Сервер ещё не подготовил подключение.', actionLabel: 'Отключить'),
      onToggle: () => actions++, onOpenStatus: _noop, onOpenAccess: _noop,
    ));
    expect(find.text('Сервер ещё не подготовил подключение.'), findsOneWidget);
    expect(find.text('Отключить'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('connect-action')));
    expect(actions, 1);
  });

  testWidgets('a switch widget flips from a tap and announces its state', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      var flips = 0;
      await _pump(tester, HomeScreen(
        data: PokrovSampleData.home(phase: ConnectionPhase.off, tiles: _tiles(warp: true, onWarp: () => flips++)),
        onToggle: _noop, onOpenStatus: _noop, onOpenAccess: _noop,
      ));
      await tester.ensureVisible(find.text('WARP'));
      await tester.pump();
      await tester.tap(find.text('WARP'));
      expect(flips, 1);
      final node = tester.getSemantics(find.byKey(const ValueKey('home-tile-warp')));
      expect(node.getSemanticsData().flagsCollection.isToggled, Tristate.isTrue);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('home stays readable at 200% text', (tester) async {
    PokrovTab? destination;
    await _pump(tester, Column(children: [
      Expanded(child: HomeScreen(
        data: HomeViewData(phase: ConnectionPhase.off, tiles: _tiles(), autoWhitelistEnabled: true),
        onToggle: _noop, onOpenStatus: _noop, onOpenAccess: _noop, onEditTiles: _noop,
        onAutoWhitelistChanged: (_) {},
      )),
      PokrovTabBar(current: PokrovTab.protection, onSelect: (tab) => destination = tab),
    ]), textScale: 2);
    expect(tester.takeException(), isNull);
    final label = find.descendant(of: find.byType(PokrovConnectButton), matching: find.text('Подключить'));
    expect(tester.renderObject<RenderParagraph>(label).didExceedMaxLines, isFalse,
      reason: 'the connect label must stay one word at 200% text');
    await tester.scrollUntilVisible(find.text('Автоматический обход'), 230,
        scrollable: find.descendant(of: find.byType(HomeScreen), matching: find.byType(Scrollable)).first);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.text('Автоматический обход')).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.byType(PokrovTabBar)).dy));
    final checkbox = tester.renderObject<RenderParagraph>(find.text('Автоматический обход'));
    expect(checkbox.didExceedMaxLines, isFalse);
    for (final tab in ['Защита', 'Доступ', 'Помощь', 'Настройки']) {
      final tabLabel = find.descendant(of: find.byType(PokrovTabBar), matching: find.text(tab));
      expect(tester.renderObject<RenderParagraph>(tabLabel).didExceedMaxLines, isFalse, reason: '$tab must not be clipped');
    }
    final help = tester.getSemantics(find.byKey(const ValueKey('nav-help')));
    tester.binding.platformDispatcher.onSemanticsActionEvent!(SemanticsActionEvent(
      type: SemanticsAction.tap, nodeId: help.id, viewId: tester.view.viewId,
    ));
    expect(destination, PokrovTab.help);
  });

  testWidgets('large-text traffic samples keep both controls in place', (tester) async {
    final start = DateTime.now();
    const speed = ValueKey('speed');
    const next = ValueKey('below');
    Future<void> sample(int rate) => _pump(tester, SingleChildScrollView(child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(children: [
        SessionStatistics(started: start, compact: true, connected: true, missing: false,
          bytes: rate, rates: [(time: start, up: rate, down: rate)],
          speedTest: FilledButton(key: speed, onPressed: _noop, child: const Text('Измерить скорость'))),
        TextButton(key: next, onPressed: _noop, child: const Text('Маршрут и приложения')),
      ]),
    )), textScale: 2);
    await sample(0);
    final shortcut = tester.getTopLeft(find.byKey(next)).dy;
    await sample(119321981);
    expect(tester.getTopLeft(find.byKey(next)).dy, shortcut);
    await tester.tap(find.byKey(const ValueKey('toggle-session-stats')));
    await tester.pumpAndSettle();
    final button = tester.getTopLeft(find.byKey(speed)).dy;
    await sample(0);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.byKey(speed)).dy, button);
  });

  testWidgets('status sheet on and off', (tester) async {
    for (final phase in [ConnectionPhase.on, ConnectionPhase.off]) {
      await _pump(tester, StatusSheet(data: PokrovSampleData.status(phase: phase), onPrimary: _noop, onDetails: _noop));
      expect(find.text(phase == ConnectionPhase.on ? 'Всё работает' : 'Защита выключена'), findsOneWidget);
      expect(find.text('Туннель'), findsNothing);
    }
  });

  testWidgets('home connect and status expose working accessibility actions', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      var connects = 0;
      var statuses = 0;
      await _pump(tester, HomeScreen(
        data: PokrovSampleData.home(phase: ConnectionPhase.off),
        onToggle: () => connects++, onOpenStatus: () => statuses++, onOpenAccess: _noop,
      ));
      final connect = tester.getSemantics(find.bySemanticsLabel('Включить защиту'));
      final status = tester.getSemantics(find.bySemanticsLabel(RegExp('^Состояние защиты:')));
      expect(connect.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(status.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      tester.binding.platformDispatcher.onSemanticsActionEvent!(SemanticsActionEvent(
        type: SemanticsAction.tap, nodeId: connect.id, viewId: tester.view.viewId,
      ));
      tester.binding.platformDispatcher.onSemanticsActionEvent!(SemanticsActionEvent(
        type: SemanticsAction.tap, nodeId: status.id, viewId: tester.view.viewId,
      ));
      expect(connects, 1);
      expect(statuses, 1);
      expect(tester.getSize(find.bySemanticsLabel(RegExp('^Состояние защиты:'))).height, greaterThanOrEqualTo(48));

      await _pump(tester, HomeScreen(
        data: PokrovSampleData.home(phase: ConnectionPhase.off),
        onToggle: null, onOpenStatus: _noop, onOpenAccess: _noop,
      ));
      final disabled = tester.getSemantics(find.bySemanticsLabel('Включить защиту'));
      expect(disabled.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
      await _pump(tester, PokrovConnectButton(phase: ConnectionPhase.error,
        label: 'Отключить', onPressed: () => connects++));
      final disconnect = tester.getSemantics(find.bySemanticsLabel('Отключить'));
      expect(find.bySemanticsLabel('Повторить подключение'), findsNothing);
      tester.binding.platformDispatcher.onSemanticsActionEvent!(SemanticsActionEvent(
        type: SemanticsAction.tap, nodeId: disconnect.id, viewId: tester.view.viewId,
      ));
      expect(connects, 2);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('segmented choices can be reached and activated by keyboard', (tester) async {
    final selected = <int>[];
    await _pump(tester, Center(child: SizedBox(width: 214, child: PokrovSegmented(
      labels: const ['Светлая', 'Тёмная'], index: 0, onChanged: selected.add,
    ))));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, [0]);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, [0, 1]);
  });

  testWidgets('first connect sheet', (tester) async {
    await _pump(tester, FirstConnectSheet(choice: FirstRouteChoice.wholePhone, onChanged: (_) {}, onContinue: _noop));
    expect(find.text('Продолжить и подключить'), findsOneWidget);
  });

  testWidgets('start, country and route pages with a way back', (tester) async {
    await _pump(tester, StartScreen(onStart: _noop, onHaveCode: _noop));
    expect(find.text('Подключиться бесплатно'), findsOneWidget);
    var back = 0;
    var manual = 0;
    var bridge = 0;
    await _pump(tester, LocationsScreen(data: const LocationsViewData(countries: PokrovSampleData.countries, selectedCode: 'DE'),
      onAuto: _noop, onSelect: (_) {}, onBack: () => back++, onSelectConnection: () => manual++,
      onMtsBridge: () => bridge++));
    expect(find.text('Германия'), findsOneWidget);
    expect(find.text('Выбрано · 38 мс'), findsOneWidget,
        reason: 'a selected country keeps its measured delay and does not claim a live connection');
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    final protocol = find.byKey(const ValueKey('locations-select-connection'));
    final country = find.byKey(const ValueKey('locations-country-DE'));
    expect(tester.getTopLeft(protocol).dy, tester.getBottomLeft(country).dy);
    await tester.tap(protocol);
    await tester.ensureVisible(find.byKey(const ValueKey('locations-mts-bridge')));
    await tester.tap(find.byKey(const ValueKey('locations-mts-bridge')));
    expect((back, manual, bridge), (1, 1, 1));
    await _pump(tester, RulesScreen(data: PokrovSampleData.rules(selected: 'all'), onSelect: (_) {}, onApply: _noop, onBack: () => back++));
    expect(find.text('Что идёт через POKROV'), findsOneWidget);
    expect(find.text('Сохранить настройки'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    expect(back, 2);
  });

  testWidgets('server list shows maintenance while a working server can be selected', (tester) async {
    var selected = false;
    await _pump(tester, LocationsScreen(
      data: LocationsViewData(countries: [
        CountryOption(code: 'DE', name: 'Германия', servers: [
          LocationServerOption(
            code: 'de1', name: 'Германия 1', state: LocationServerState.operational, onTap: () => selected = true,
          ),
          const LocationServerOption(
            code: 'de2', name: 'Германия 2', state: LocationServerState.maintenance, detail: 'до 18:00',
          ),
          const LocationServerOption(code: 'de3', name: 'Германия 3', state: LocationServerState.unavailable),
        ]),
      ]),
      onAuto: _noop, onSelect: (_) {}, onBack: _noop,
    ));
    expect(find.text('Работает'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('expand-servers-DE')));
    await tester.pump();
    expect(selected, isFalse);
    expect(find.text('Работает'), findsOneWidget);
    expect(find.text('Техработы · до 18:00'), findsOneWidget);
    expect(find.text('Недоступен'), findsOneWidget);
    await tester.tap(find.text('Германия 1'));
    expect(selected, isTrue);
  });

  testWidgets('a connected server can be missing from the list for new selections', (tester) async {
    const data = LocationsViewData(selectedCode: 'DE', countries: [
      CountryOption(code: 'DE', name: 'Германия', available: false, servers: [
        LocationServerOption(code: 'de3', name: 'Германия 3', connected: true, state: LocationServerState.operational),
      ]),
    ]);
    void choose(String _) => fail('the working route is not open for manual selection');
    await _pump(tester, QuickCountries(data: data, recent: const {}, onAuto: _noop,
      onOpen: _noop, onSelect: choose, connected: true));
    expect(find.text('Германия'), findsOneWidget);
    await tester.tap(find.text('Германия'));
    await _pump(tester, LocationsScreen(data: data, onAuto: _noop, onSelect: choose));
    expect(find.text('Сейчас подключено · Выбрать вручную нельзя'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('expand-servers-DE')));
    await tester.pump();
    expect(find.text('Подключён · Выбрать вручную нельзя'), findsOneWidget);
    await tester.tap(find.text('Германия 3'));
  });

  testWidgets('access tab keeps every account action and stays usable at 200%', (tester) async {
    final opened = <String>[];
    Widget screen() => AccessScreen(
      data: PokrovSampleData.access, onRenew: () => opened.add('renew'),
      steps: PokrovSampleData.accessSteps, onStep: (i) => opened.add('step$i'),
      onDevices: () => opened.add('devices'), onAddDevice: () => opened.add('add'),
      onActivate: () => opened.add('code'), onAccount: () => opened.add('account'),
      onBonuses: () => opened.add('bonuses'), onTelegramProxy: () => opened.add('proxy'),
      onShare: () => opened.add('share'),
    );
    await _pump(tester, screen());
    for (final title in ['Продлить', 'Подпишись на канал', 'Устройства', 'Добавить устройство', 'Ввести код', 'Telegram и почта', 'Бонусы и друзья', 'Telegram-прокси', 'Поделиться приложением']) {
      final target = find.text(title);
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
    }
    expect(opened, ['renew', 'step0', 'devices', 'add', 'code', 'account', 'bonuses', 'proxy', 'share']);
    await _pump(tester, screen(), textScale: 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('help tab leads to the check, the helper, a person and the report', (tester) async {
    final opened = <String>[];
    await _pump(tester, HelpScreen(
      phase: ConnectionPhase.error, onCheck: () => opened.add('check'), onTopic: opened.add,
      onAssistant: () => opened.add('assistant'), onHuman: () => opened.add('human'),
      onReport: () => opened.add('report'), onHistory: () => opened.add('history'), onFeedback: () => opened.add('idea'),
    ));
    for (final title in ['Проверить соединение', 'Медленно', 'Спросить помощника', 'Позвать оператора', 'Открыть диагностику', 'История и скорость', 'Предложить идею']) {
      final target = find.text(title);
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
    }
    expect(opened, ['check', 'Медленно', 'assistant', 'human', 'report', 'history', 'idea']);
  });

  testWidgets('settings search finds expert entries and switches flip in place', (tester) async {
    final opened = <String>[];
    await _pump(tester, SettingsScreen(entries: [
      SettingsEntry(group: 'Подключение', title: 'WARP', hint: 'Запасной путь', icon: Icons.cloud_outlined, toggled: false, onTap: () => opened.add('warp')),
      SettingsEntry(group: 'Приложение', title: 'Тема', icon: Icons.palette_outlined, onTap: () => opened.add('theme')),
      SettingsEntry(group: pokrovExpertGroup, title: 'Доверенный Wi-Fi', hint: 'Пауза дома', keywords: 'wifi сеть', icon: Icons.wifi_rounded, onTap: () => opened.add('wifi')),
    ]));
    expect(find.textContaining('Оставь текущие настройки'), findsOneWidget);
    await tester.tap(find.text('WARP'));
    await tester.enterText(find.byKey(const ValueKey('settings-search')), 'wifi');
    await tester.pump();
    expect(find.text('Тема'), findsNothing);
    await tester.tap(find.text('Доверенный Wi-Fi'));
    await tester.enterText(find.byKey(const ValueKey('settings-search')), 'нет такого');
    await tester.pump();
    expect(find.textContaining('Ничего не нашли'), findsOneWidget);
    expect(opened, ['warp', 'wifi']);
  });

  testWidgets('display titles stay whole words at 200% text', (tester) async {
    await _pump(tester, SettingsScreen(entries: const []), textScale: 2);
    final title = tester.renderObject<RenderParagraph>(find.text('Настройки'));
    final lastLetter = title.getOffsetForCaret(const TextPosition(offset: 8), Rect.zero);
    expect(lastLetter.dy, lessThan(4), reason: 'Unbounded must not split «Настройки» across lines');
  });

  testWidgets('home widgets can be added, moved up, removed and reset', (tester) async {
    final changes = <List<String>>[];
    await _pump(tester, HomeTilesSheet(options: PokrovSampleData.tileOptions, selected: PokrovSampleData.defaultTiles,
      defaults: PokrovSampleData.defaultTiles, onChanged: changes.add));
    final add = find.bySemanticsLabel('Добавить: Устройства');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pump();
    expect(changes.last, [...PokrovSampleData.defaultTiles, 'devices']);
    await tester.tap(find.bySemanticsLabel('Выше: Устройства'));
    await tester.pump();
    expect(changes.last, ['country', 'route', 'bypass', 'devices', 'warp']);
    await tester.tap(find.bySemanticsLabel('Убрать: Страна'));
    await tester.pump();
    expect(changes.last.first, 'route');
    final reset = find.text('Вернуть как было');
    await tester.ensureVisible(reset);
    await tester.tap(reset);
    expect(changes.last, PokrovSampleData.defaultTiles);
  });

  testWidgets('renew, support, bonuses, diagnostics', (tester) async {
    await _pump(tester, RenewScreen(data: PokrovSampleData.renew(), onSelect: (_) {}, onPay: _noop, onBack: _noop));
    expect(find.text('Перейти к оплате · 2 000 ₽'), findsOneWidget);
    final catalog = RenewViewData(current: 'Доступ активен', selectedId: 'intro', introOffer: '', plans: [
      const PlanOption(id: 'intro', short: '30 дней · 1 устройство', title: 'Первый месяц', price: '100 ₽', perMonth: '+2 дня за стаж', saving: ''),
      for (final plan in PokrovSampleData.plans) PlanOption(id: plan.id, short: plan.short,
        title: plan.title, price: plan.price, perMonth: '', saving: ''),
    ]);
    for (final scale in [1.0, 2.0]) {
      await _pump(tester, RenewScreen(key: ValueKey(scale), data: catalog, onSelect: (_) {}, onPay: _noop, onBack: _noop), textScale: scale);
      expect(find.text('Перейти к оплате · 100 ₽'), findsOneWidget);
      expect(find.text('+2 дня за стаж'), findsOneWidget);
      expect(find.text(catalog.plans.last.title), findsNothing);
      await tester.ensureVisible(find.text('Все сроки'));
      await tester.tap(find.text('Все сроки'));
      await tester.pumpAndSettle();
      for (final plan in catalog.plans) {
        final label = find.text(plan.title);
        expect(tester.renderObject<RenderParagraph>(label).didExceedMaxLines, isFalse,
          reason: 'the full platform plan title must remain readable at $scale text scale');
      }
    }
    await _pump(tester, SupportScreen(data: PokrovSampleData.support, onSend: (_) {}, onBack: _noop, onHuman: _noop));
    expect(find.text('Позвать человека'), findsOneWidget);
    await _pump(tester, BonusesScreen(data: PokrovSampleData.bonuses, onBack: _noop));
    expect(find.text('3 месяца'), findsOneWidget);
    for (final on in [true, false]) {
      await _pump(tester, DiagnosticsScreen(data: PokrovSampleData.diagnostics(on: on), onBack: _noop, onSend: _noop));
      expect(find.text('Отправить отчёт в поддержку'), findsOneWidget);
    }
  });

  testWidgets('tab bar always shows the four tabs', (tester) async {
    PokrovTab? picked;
    await _pump(tester, PokrovTabBar(current: PokrovTab.protection, onSelect: (tab) => picked = tab));
    for (final tab in ['Защита', 'Доступ', 'Помощь', 'Настройки']) {
      expect(find.text(tab), findsOneWidget);
    }
    await tester.tap(find.text('Помощь'));
    expect(picked, PokrovTab.help);
    expect(tester.getSize(find.byType(PokrovTabBar)).height, lessThan(140), reason: 'the bar must not cover the screen');
  });

  testWidgets('support keeps an externally owned draft until accepted and exposes the human action', (tester) async {
    final composer = TextEditingController();
    final sent = <String>[];
    var human = false;
    await _pump(tester, SupportScreen(
      data: const SupportViewData(topics: [], messages: []),
      composer: composer, onSend: sent.add, onBack: _noop,
      onHuman: () => human = true,
    ));
    await tester.enterText(find.byKey(const ValueKey('support-composer')), 'Не открывается сайт');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('support-send-action')));
    await tester.pump();
    expect(sent, ['Не открывается сайт']);
    expect(composer.text, 'Не открывается сайт', reason: 'only the real send controller may clear an accepted draft');
    await tester.tap(find.text('Позвать человека'));
    expect(human, isTrue);
    expect(find.text('Переподключить'), findsNothing, reason: 'no fabricated assistant action without a callback');
    await tester.pumpWidget(const SizedBox.shrink());
    composer.dispose();
  });
}
