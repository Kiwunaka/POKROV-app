import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_app_ui/pokrov_app_ui.dart' as ui;
import 'package:pokrov_core_domain/core_domain.dart';

class _Preferences implements ClientCare {
  _Preferences(this.options);
  final Map<String, Object?> options;
  final updates = <Map<String, Object?>>[];
  int permissionRequests = 0;
  final choices = <String>[];

  @override
  Future<String> discovery(String choice) async {
    choices.add(choice);
    if (choice == 'claim') return choices.length == 1 ? 'show' : 'closed';
    if (choices.length == 2) throw StateError('offline');
    return 'closed';
  }

  @override
  HostPlatform get platform => HostPlatform.android;

  @override
  Future<ClientReminders> reminders([Map<String, Object?>? changes]) async {
    if (changes != null) updates.add(changes);
    return ClientReminders.fromJson({
      'enabled': true,
      'trial': true,
      'primary': 'app',
      'channels': ['app'],
      'devices': [
        {'id': 'phone', 'label': 'Телефон'}
      ],
      'device_id': 'phone',
      'this_device_id': 'phone',
      'deliverable': true,
      ...options,
      ...?changes,
    });
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
      'a late trial reminder keeps the discovery claim and skip can be retried',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final service = _Preferences({});
    const heading = 'Откуда вы узнали о POKROV?';
    Future<void> draw(Widget? reminder) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
        body: DiscoveryQuestion(care: service, trialReminder: reminder),
      )));
    }

    await draw(null);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text(heading), findsOneWidget);
    await draw(const Text('Напомнить за сутки'));
    expect(find.text('Напомнить за сутки'), findsOneWidget);
    await draw(null);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text(heading), findsOneWidget);
    expect(service.choices, ['claim']);
    await tester.tap(find.text('Пропустить'));
    await tester.pump();
    expect(find.textContaining('Не удалось сохранить пропуск'), findsOneWidget);
    await tester.tap(find.text('Пропустить'));
    await tester.pump();
    expect(find.text(heading), findsNothing);
    expect(service.choices, ['claim', 'skip', 'skip']);
  });

  const offers = 'Бонусные предложения';
  const survey = 'Опросы о POKROV';

  Future<void> open(WidgetTester tester, _Preferences account) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: ui.pokrovUiTheme(), home: const Scaffold()));
    Navigator.of(tester.element(find.byType(Scaffold))).push(MaterialPageRoute<bool>(
      builder: (context) => ReminderPreferencesPage(
        care: account,
        trial: false,
        current: () => true,
        prepareDevice: () async {
          account.permissionRequests++;
          return true;
        },
      ),
    ));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -1800));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final text = find.text(label).last;
    await tester.ensureVisible(text);
    await tester.pumpAndSettle();
    await tester.tap(text);
    await tester.pumpAndSettle();
  }

  testWidgets('residence is explicit and each topic has its own countries', (tester) async {
    final client = _Preferences({
      'countries': ['RU', 'KZ'],
      'topic_countries': {
        'offers': ['RU'],
        'feedback': ['KZ']
      },
    });
    await open(tester, client);
    expect(find.text(offers), findsNothing);
    expect(find.text(survey), findsNothing);
    await tap(tester, 'Не указана');
    await tap(tester, 'Россия');
    expect(find.text(offers), findsOneWidget);
    expect(find.text(survey), findsNothing);
    await tap(tester, 'Россия');
    await tap(tester, 'Казахстан');
    expect(find.text(offers), findsNothing);
    await tap(tester, survey);
    await tap(tester, 'Сохранить');
    expect(client.updates, [
      {'country': 'KZ', 'feedback': true}
    ]);
    expect(client.permissionRequests, 0);
  });

  testWidgets('unavailable consents remain until explicitly switched off', (tester) async {
    final client = _Preferences({
      'offers': true,
      'country': 'RU',
      'countries': [],
      'topic_countries': {'offers': [], 'feedback': []},
    });
    await open(tester, client);
    expect(find.text(survey), findsNothing);
    expect(find.text('Страна проживания'), findsNothing);
    await tap(tester, 'Пора продлить подписку');
    await tap(tester, 'Сохранить');
    expect(client.updates.single, {'renewal': true});
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await open(tester, client);
    await tap(tester, offers);
    expect(find.text(offers), findsNothing);
    await tap(tester, 'Сохранить');
    expect(client.updates.last, {'offers': false});
    expect(client.permissionRequests, 0);
  });

  testWidgets('an unconfirmed channel does not prevent revoking saved consent', (tester) async {
    final client = _Preferences({'enabled': false, 'trial': false, 'deliverable': false});
    await open(tester, client);
    await tap(tester, 'Получать напоминания');
    await tester.drag(find.byType(ListView), const Offset(0, -1800));
    await tester.pumpAndSettle();
    await tap(tester, 'Пора продлить подписку');
    await tap(tester, 'Сохранить');
    expect(client.updates.single['enabled'], isTrue);
    expect(client.updates.single['renewal'], isTrue);
    client.options.addAll(client.updates.single);
    await tap(tester, 'Сохранить');
    expect(find.textContaining('Доставку пока не удалось подтвердить'), findsOneWidget);
    expect(client.updates, hasLength(1));
    await tester.drag(find.byType(ListView), const Offset(0, 1800));
    await tester.pumpAndSettle();
    await tap(tester, 'Получать напоминания');
    await tap(tester, 'Сохранить');
    expect(client.updates.last, {'enabled': false});
  });
}
