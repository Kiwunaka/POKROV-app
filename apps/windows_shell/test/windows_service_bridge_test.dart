import 'dart:async';

import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_windows_shell/main.dart' as windows;

class _TrayController extends PokrovShellController {
  bool connected = true;
  int connects = 0;
  int disconnects = 0;
  int retries = 0;
  bool recovering = false;

  @override
  bool get isConnected => connected;
  @override
  bool get needsRecovery => recovering;
  @override
  Future<void> retryConnection() async => retries++;

  @override
  Future<void> toggleConnection() async {
    if (connected) {
      disconnects++;
    } else {
      connects++;
    }
  }

  @override
  Future<void> disconnectConnection() async => disconnects++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('explicit Windows exit waits for the local clean marker before native teardown', () async {
    final markerWrite = Completer<void>();
    final calls = <String>[];
    final closing = windows.pokrovWindowsExit(
      markCleanExit: () async {
        calls.add('marker_started');
        await markerWrite.future;
        calls.add('marker_clean');
      },
      destroyTray: () async => calls.add('tray_destroyed'),
      destroyWindow: () async => calls.add('window_destroyed'),
    );
    await pumpEventQueue();
    expect(calls, ['marker_started'], reason: 'native quit cannot cut off a pending marker write');
    markerWrite.complete();
    await closing;
    expect(calls, ['marker_started', 'marker_clean', 'tray_destroyed', 'window_destroyed']);
  });

  test('disconnect and exit keeps controls until the service confirms a retry', () async {
    final calls = <String>[];
    final result = Completer<bool>();
    Future<void> exit(Future<bool> Function() stop) => windows.pokrovWindowsExit(
      disconnectForExit: stop,
      retryOnFailure: () async {
        calls.add('show');
        return calls.length == 2;
      },
      markCleanExit: () async => calls.add('clean'),
      destroyTray: () async => calls.add('tray'),
      destroyWindow: () async => calls.add('window'),
    );
    final waiting = exit(() => result.future);
    await Future<void>.delayed(Duration.zero);
    expect(calls, isEmpty);
    result.complete(false);
    await waiting;
    expect(calls, ['show']);
    var checks = 0;
    await exit(() async {
      if (++checks == 1) throw TimeoutException('status');
      return true;
    });
    expect(checks, 2);
    expect(calls, ['show', 'show', 'clean', 'tray', 'window']);
  });

  test('Windows close keeps the tray run active and marks only an explicit exit clean', () async {
    final calls = <String>[];
    var closeToTray = true;
    PokrovWindowsExitChoice? choice;
    Future<void> close() => windows.pokrovWindowsHandleClose(
      isPreventClose: () async => true,
      closeToTray: () async => closeToTray,
      hide: () async => calls.add('hidden'),
      chooseExit: () async {
        calls.add('prompt');
        return choice;
      },
      exit: (selected) async => calls.add(selected.name),
    );
    await close();
    expect(calls, ['hidden']);
    calls.clear();
    closeToTray = false;
    await close();
    expect(calls, ['prompt']);
    for (choice in PokrovWindowsExitChoice.values) {
      calls.clear();
      await close();
      expect(calls, ['prompt', choice.name]);
    }
  });

  test('Windows links show the app even if launched at login', () {
    expect(windows.pokrovWindowsShouldStartHidden(['--startup']), isTrue);
    expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://open/']), isFalse);
    expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://open/?session=untrusted']), isTrue);
    expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://renew?code=abcdefghijklmnopqrstuv']), isFalse);
    for (final path in ['', '/']) {
      expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://pair$path?code=ABCD-2345']), isFalse);
    }
    expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://pair/another?code=ABCD-2345']), isTrue);
    expect(windows.pokrovWindowsShouldStartHidden(['--startup', 'pokrov://pair//?code=ABCD-2345']), isTrue);
  });

  test('rendered tray disconnect never connects after runtime becomes idle', () async {
    final controller = _TrayController();
    addTearDown(controller.dispose);
    final item = windows.pokrovWindowsTrayConnectionItem(
      attached: true, connected: controller.connected, busy: false, canToggle: true,
    );
    expect(item.label, 'Отключить VPN');
    controller.connected = false;
    await windows.pokrovWindowsTrayConnectionAction(item, controller);
    expect(controller.disconnects, 1);
    expect(controller.connects, 0);
  });

  test('tray actions keep their intent if the service recovers while the menu is open', () async {
    final controller = _TrayController();
    addTearDown(controller.dispose);
    final connect = windows.pokrovWindowsTrayConnectionItem(
      attached: true, connected: false, busy: false, canToggle: true,
    );
    final retry = MenuItem(key: 'retry_connection', label: 'Повторить сейчас');
    await windows.pokrovWindowsTrayConnectionAction(connect, controller);
    await windows.pokrovWindowsTrayConnectionAction(retry, controller);
    expect([controller.connects, controller.disconnects, controller.retries], [0, 0, 0]);
    controller..connected = false..recovering = true;
    await windows.pokrovWindowsTrayConnectionAction(retry, controller);
    expect(controller.retries, 1);
  });

  test('windows tunnel authorization accepts the authenticated service',
      () async {
    const channel = MethodChannel('space.pokrov/windows-shell');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return <String, Object?>{
        'state': 'service_bootstrap',
        'available': true,
        'trusted': true,
        'compatible': true,
        'runtimeReady': false,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(
      await requestPokrovWindowsTunnelAuthorization(HostPlatform.windows),
      PokrovWindowsTunnelAuthorization.allowed,
    );
    expect(calls, ['readServiceStatus']);
  });

  test('windows tunnel authorization rejects an untrusted service', () async {
    const channel = MethodChannel('space.pokrov/windows-shell');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return <String, Object?>{
        'state': 'server_untrusted',
        'available': true,
        'trusted': false,
        'compatible': false,
        'runtimeReady': false,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(
      await requestPokrovWindowsTunnelAuthorization(HostPlatform.windows),
      PokrovWindowsTunnelAuthorization.denied,
    );
    expect(calls, ['readServiceStatus']);
  });

  test('windows service status accepts a consistent authenticated probe',
      () async {
    const channel = MethodChannel('space.pokrov/windows-shell');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return <String, Object?>{
        'state': 'service_ready',
        'available': true,
        'trusted': true,
        'compatible': true,
        'runtimeReady': true,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final status = await readPokrovWindowsServiceStatus(HostPlatform.windows);

    expect(status.state, PokrovWindowsServiceState.serviceReady);
    expect(status.available, isTrue);
    expect(status.trusted, isTrue);
    expect(status.compatible, isTrue);
    expect(status.runtimeReady, isTrue);
    expect(calls, ['readServiceStatus']);
  });

  test('windows service status rejects inconsistent or unsupported input',
      () async {
    final malformed = PokrovWindowsServiceStatus.fromMap(
      const <String, Object?>{
        'state': 'service_ready',
        'available': true,
        'trusted': false,
        'compatible': true,
        'runtimeReady': true,
      },
    );
    expect(malformed.state, PokrovWindowsServiceState.unavailable);
    expect(malformed.available, isFalse);
    expect(
      (await readPokrovWindowsServiceStatus(HostPlatform.android)).state,
      PokrovWindowsServiceState.unavailable,
    );
  });

}
