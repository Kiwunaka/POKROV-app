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
