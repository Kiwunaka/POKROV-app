import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path/path.dart' as p;
import 'package:pokrov_app_shell/acquisition_links.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'window_activity.dart';
import 'windows_secure_storage.dart';

/// Tray-first desktop sizing: the 700 px minimum keeps the canonical compact
/// drawer lane reachable; the window opens centered because geometry is not
/// persisted yet.
const Size _pokrovWindowSize = Size(1280, 720);
const Size pokrovWindowsMinimumSize = Size(700, 640);

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterSecureStoragePlatform.instance = WindowsSecureStorage();
  await windowManager.ensureInitialized();
  final startHidden = pokrovWindowsShouldStartHidden(arguments);
  final shellController = PokrovShellController();
  final acquisitionLinks = PokrovAcquisitionLinks();
  final initialAcquisitionUri = await acquisitionLinks.start();
  final bootstrapper = AppFirstRuntimeBootstrapper();
  final observability = await PokrovClientObservability.start(
    hostPlatform: HostPlatform.windows,
    releaseHealthService: bootstrapper,
  );
  installPokrovCrashHandlers(observability);
  await _PokrovWindowsTray.install(shellController,
      markCleanExit: observability.markCleanExit);
  if (Platform.isWindows) {
    // The title-bar close follows the saved tray preference. Only an
    // explicit disconnect command asks the installed service to stop.
    await windowManager.setPreventClose(true);
    const options = WindowOptions(
      size: _pokrovWindowSize,
      minimumSize: pokrovWindowsMinimumSize,
      center: true,
    );
    // The runner shows the first rendered frame. Showing it here too can
    // restore a maximized launch while Flutter is drawing at the larger size.
    await windowManager.waitUntilReadyToShow(options);
    if (startHidden) await windowManager.hide();
  }
  runApp(
    PokrovWindowsActivityGate(
      child: PokrovSeedApp(
        appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
        bootstrapper: bootstrapper,
        observability: observability,
        shellController: shellController,
        initialAcquisitionUri: initialAcquisitionUri,
        acquisitionUriStream: acquisitionLinks.stream,
        windowsShellPreferencesReader: () =>
            readPokrovWindowsShellPreferences(HostPlatform.windows),
        windowsShellPreferencesUpdater: (preferences) =>
            updatePokrovWindowsShellPreferences(
          HostPlatform.windows,
          preferences,
        ),
      ),
    ),
  );
}

@visibleForTesting
bool pokrovWindowsShouldStartHidden(Iterable<String> arguments) {
  var startup = false;
  var acquisition = false;
  for (final argument in arguments) {
    final normalized = argument.trim();
    startup = startup || normalized == '--startup';
    acquisition = acquisition || normalized == 'pokrov://open/' ||
        PokrovAcquisitionLinks.tryParse(normalized)?.scheme == 'pokrov';
  }
  return startup && !acquisition;
}

@visibleForTesting
String pokrovWindowsTrayIconPath({String? executablePath}) {
  final executable = executablePath ?? Platform.resolvedExecutable;
  return p.windows.join(p.windows.dirname(executable), 'pokrov_tray.ico');
}

@visibleForTesting
Future<void> pokrovWindowsShowWindow({
  required Future<bool> Function() isMinimized,
  required Future<void> Function() restore,
  required Future<void> Function() show,
  required Future<void> Function() focus,
}) async {
  if (await isMinimized()) {
    await restore();
  }
  await show();
  await focus();
}

/// Close button semantics follow the user's Windows preference: keep the VPN
/// in the tray or perform an explicit application exit.
@visibleForTesting
Future<void> pokrovWindowsHandleClose({
  required Future<bool> Function() isPreventClose,
  required Future<bool> Function() closeToTray,
  required Future<void> Function() hide,
  required Future<PokrovWindowsExitChoice?> Function() chooseExit,
  required Future<void> Function(PokrovWindowsExitChoice) exit,
}) async {
  if (!await isPreventClose()) {
    return;
  }
  if (await closeToTray()) {
    await hide();
    return;
  }
  final choice = await chooseExit();
  if (choice != null) await exit(choice);
}

/// Persist the local exit marker and dispose tray state before native teardown.
/// Runtime and proxy restoration remains an exact-artifact Windows release check.
@visibleForTesting
Future<void> pokrovWindowsExit({
  required Future<void> Function() markCleanExit,
  required Future<void> Function() destroyTray,
  required Future<void> Function() destroyWindow,
  Future<bool> Function()? disconnectForExit,
  Future<bool> Function()? retryOnFailure,
}) async {
  while (disconnectForExit != null) {
    var stopped = false;
    try {
      stopped = await disconnectForExit();
    } on Object {
      // A broken service channel gives no permission to tear down the UI.
    }
    if (stopped) break;
    if (await retryOnFailure?.call() != true) return;
  }
  try {
    await markCleanExit();
    await destroyTray();
  } finally {
    await destroyWindow();
  }
}

@visibleForTesting
String pokrovWindowsTrayConnectionLabel({
  required bool attached,
  required bool connected,
  required bool busy,
}) {
  if (!attached) {
    return 'Подключение загружается';
  }
  if (busy) {
    return connected ? 'Отключение…' : 'Подключение…';
  }
  return connected ? 'Отключить VPN' : 'Подключить VPN';
}

@visibleForTesting
MenuItem pokrovWindowsTrayConnectionItem({
  required bool attached,
  required bool connected,
  required bool busy,
  required bool canToggle,
}) => MenuItem(
  key: connected ? 'disconnect_connection' : 'toggle_connection',
  label: pokrovWindowsTrayConnectionLabel(attached: attached, connected: connected, busy: busy),
  disabled: !canToggle,
);

@visibleForTesting
Future<void> pokrovWindowsTrayConnectionAction(
    MenuItem item, PokrovShellController? controller) async {
  if (item.key == 'disconnect_connection') {
    await controller?.disconnectConnection();
  } else if (item.key == 'retry_connection') {
    if (controller != null && controller.needsRecovery) await controller.retryConnection();
  } else if (item.key == 'toggle_connection' && controller?.hasSession != true) {
    await controller?.toggleConnection();
  }
}

final class _PokrovWindowsTray with TrayListener, WindowListener {
  _PokrovWindowsTray._();

  static final _PokrovWindowsTray _instance = _PokrovWindowsTray._();
  PokrovShellController? _shellController;
  late Future<void> Function() _markCleanExit;
  Future<void> _menuUpdate = Future<void>.value();
  bool _exiting = false;

  static Future<void> install(PokrovShellController shellController, {
    required Future<void> Function() markCleanExit,
  }) async {
    if (!Platform.isWindows) {
      return;
    }
    _instance._shellController = shellController;
    _instance._markCleanExit = markCleanExit;
    shellController.addListener(_instance._scheduleMenuUpdate);
    trayManager.addListener(_instance);
    windowManager.addListener(_instance);
    await trayManager.setIcon(pokrovWindowsTrayIconPath());
    await _instance._applyControllerState();
  }

  void _scheduleMenuUpdate() {
    _menuUpdate = _menuUpdate.then((_) => _applyControllerState()).catchError(
      (_) {
        // A transient native tray failure must not break later state updates.
      },
    );
  }

  Future<void> _applyControllerState() async {
    final controller = _shellController;
    final attached = controller?.attached ?? false;
    final connected = controller?.isConnected ?? false;
    final session = controller?.hasSession ?? false;
    final status = controller?.recoveryStatus;
    final recovery = status != null;
    final busy = controller?.isBusy ?? false;
    await trayManager.setToolTip(
      recovery ? 'POKROV · $status' :
          connected ? 'POKROV подключён' :
          session || busy ? 'POKROV · Проверяем подключение' : 'POKROV отключён',
    );
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show_window', label: 'Открыть POKROV'),
          if (recovery)
            MenuItem(key: 'retry_connection', label: 'Повторить сейчас', disabled: controller?.canToggle != true),
          pokrovWindowsTrayConnectionItem(
            attached: attached,
            connected: session,
            busy: busy && !recovery,
            canToggle: recovery ? attached : controller?.canToggle == true,
          ),
          MenuItem.separator(),
          MenuItem(key: 'exit_app', label: session || busy
              ? 'Закрыть приложение, оставив VPN' : 'Закрыть приложение'),
          MenuItem(key: 'disconnect_and_exit', label: 'Отключить VPN и выйти',
              disabled: !attached),
        ],
      ),
    );
  }

  Future<void> _toggleConnection(MenuItem item) async {
    await pokrovWindowsTrayConnectionAction(item, _shellController);
    await _applyControllerState();
  }

  Future<void> _finishExit(PokrovWindowsExitChoice choice) => pokrovWindowsExit(
    markCleanExit: _markCleanExit,
    destroyTray: _destroyTray,
    destroyWindow: windowManager.destroy,
    disconnectForExit: choice == PokrovWindowsExitChoice.disconnect
        ? () async => await _shellController?.disconnectForExit() ?? false : null,
    retryOnFailure: () async {
      await _showWindow();
      return await _shellController?.chooseWindowsExit(retry: true) == PokrovWindowsExitChoice.disconnect;
    },
  );

  Future<void> _exit([PokrovWindowsExitChoice? choice]) async {
    if (_exiting) return;
    _exiting = true;
    try {
      if (choice != null) {
        await _finishExit(choice);
        return;
      }
      await pokrovWindowsHandleClose(
        isPreventClose: windowManager.isPreventClose,
        closeToTray: () async => (await readPokrovWindowsShellPreferences(HostPlatform.windows)).closeToTray,
        hide: windowManager.hide,
        chooseExit: () async => await _shellController?.chooseWindowsExit(),
        exit: _finishExit,
      );
    } finally {
      _exiting = false;
      if (_shellController != null) _scheduleMenuUpdate();
    }
  }

  Future<void> _destroyTray() async {
    _shellController?.removeListener(_scheduleMenuUpdate);
    _shellController = null;
    trayManager.removeListener(this);
    windowManager.removeListener(this);
    await trayManager.destroy();
  }

  Future<void> _showWindow() async {
    await pokrovWindowsShowWindow(
      isMinimized: windowManager.isMinimized,
      restore: windowManager.restore,
      show: () => windowManager.show(),
      focus: windowManager.focus,
    );
  }

  @override
  void onWindowClose() => unawaited(_exit());

  @override
  void onTrayIconMouseDown() {
    unawaited(_showWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    if (_exiting) return;
    switch (menuItem.key) {
      case 'show_window':
        unawaited(_showWindow());
        break;
      case 'toggle_connection':
      case 'retry_connection':
      case 'disconnect_connection':
        unawaited(_toggleConnection(menuItem));
        break;
      case 'exit_app':
        unawaited(_exit(PokrovWindowsExitChoice.keepVpn));
        break;
      case 'disconnect_and_exit':
        unawaited(_exit(PokrovWindowsExitChoice.disconnect));
        break;
    }
  }
}
