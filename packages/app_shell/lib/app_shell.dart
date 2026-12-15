library pokrov_app_shell;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pokrov_app_ui/pokrov_app_ui.dart' as ui;
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_core_domain/core_domain.dart' as domain show TransportCandidate, pairedRoomProviders;
import 'package:pokrov_diagnostics_collectors/diagnostics_collectors.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart';
import 'package:pokrov_observability_runtime/observability_runtime.dart';
import 'package:pokrov_platform_contracts/platform_contracts.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';
import 'package:pokrov_support_context/support_context.dart';
import 'package:pokrov_support_bundle/support_bundle.dart';
import 'package:qr/qr.dart' as qr;
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import 'app_first_runtime_bootstrap.dart';
import 'client_routing_preferences.dart';
import 'routing_catalog_contract.dart';
import 'routing_catalog_policy.dart';
import 'catalog_runtime_identity.dart';
import 'routing_catalog_android_discovery.dart';
import 'smart_access_profile.dart';
import 'src/features/rules/smart_access_runtime_store.dart';
import 'src/features/rules/ru_app_catalog.dart';
import 'src/features/rules/transport_manifest_time.dart';
import 'src/features/rules/transport_manifest_store.dart';
import 'src/design_system/design_system.dart';
import 'src/features/diagnostics/client_diagnostics.dart';
import 'src/features/diagnostics/support_mode.dart';
import 'src/features/home/tunnel_session.dart';
import 'src/features/profile/account_session_coordinator.dart';
import 'src/features/season/season_calendar.dart';
import 'src/features/support/support_conversation_controller.dart';
import 'src/features/update/client_update.dart';
import 'src/features/update/app_file_sharing.dart';
import 'src/observability/release_health_baseline.dart';
import 'src/seed/platform_product_facts.g.dart';
import 'src/shell/cached_profile_fallback_gate.dart';
import 'src/shell/managed_profile_lifecycle.dart';
import 'src/shell/mts_bridge_material.dart';
import 'src/shared/pokrov_haptics.dart';
import 'src/shared/ru_plural.dart';
import 'src/warp/pokrov_warp_lifecycle.dart';
import 'whitelist_preference.dart';
export 'app_first_runtime_bootstrap.dart';
export 'client_routing_preferences.dart';
export 'src/features/diagnostics/client_diagnostics.dart';
export 'src/features/rules/ru_app_catalog.dart';
export 'src/features/diagnostics/support_mode.dart';
export 'src/features/profile/account_session_coordinator.dart';
export 'src/features/season/season_calendar.dart';
export 'src/features/support/support_conversation_controller.dart';
export 'src/features/support/support_polling.dart';
export 'src/features/update/client_update.dart';
export 'src/observability/release_health_baseline.dart';
export 'src/shared/pokrov_haptics.dart';
export 'src/shared/ru_plural.dart';
part 'app_shell_ui_helpers.dart';

part 'src/seed/seed_context.dart';
part 'src/shell/seed_shell.dart';
part 'src/shell/television_shell.dart';
part 'src/connection/connection_manager.dart';
part 'src/connection/route_alternative.dart';
part 'src/connection/udp_upgrade.dart';
part 'src/connection/exit_continuity.dart';
part 'src/connection/resume_reserve.dart';
part 'src/shell/navigation_shell.dart';
part 'src/shared/info_sheet.dart';
part 'src/features/support/help_surface.dart';
part 'src/features/support/reminders.dart';
part 'src/features/support/return_offer.dart';
part 'src/features/support/discovery_question.dart';
part 'src/features/support/incidents.dart';
part 'src/features/support/support_chat.dart';
part 'src/features/support/ticket_history.dart';
part 'src/shared/shell_widgets.dart';
part 'src/shared/platform_product_copy.dart';
part 'src/shared/pokrov_snack.dart';
part 'src/shared/client_experience_store.dart';
part 'src/shared/system_network_controls.dart';

part 'src/features/onboarding/onboarding_flow.dart';
part 'src/features/onboarding/device_link_screens.dart';
part 'src/features/onboarding/phone_transfer.dart';
part 'src/features/onboarding/recovery_code.dart';
part 'src/observability/client_observability.dart';
part 'src/features/home/connection_experience.dart';
part 'src/features/home/connection_path.dart';
part 'src/features/home/connection_speed.dart';
part 'src/features/home/traffic_panel.dart';
part 'src/features/home/transport_selection.dart';
part 'src/features/home/transport_proof.dart';
part 'src/features/home/transport_runtime_control.dart';
part 'src/features/home/transport_shell.dart';
part 'src/features/home/smart_access_runtime.dart';
part 'src/features/home/home_surface.dart';
part 'src/features/home/home_tiles.dart';
part 'src/features/home/protection_center.dart';
part 'src/features/locations/locations_surface.dart';
part 'src/features/locations/location_labels.dart';
part 'src/features/locations/whitelist_connections.dart';
part 'src/features/profile/profile_surface.dart';
part 'src/features/profile/checkout_screen.dart';
part 'src/features/profile/profile_sheets.dart';
part 'src/features/profile/access_labels.dart';
part 'src/features/rewards/rewards_hub.dart';
part 'src/features/rewards/rewards_loyalty.dart';
part 'src/features/rewards/rewards_wheel.dart';
part 'src/features/rules/rules_surface.dart';
part 'src/features/rules/connection_changes.dart';
part 'src/features/rules/routing_catalog_preview.dart';
part 'src/features/rules/catalog_service_selection.dart';
part 'src/features/rules/routing_controls.dart';
part 'src/features/rules/route_labels.dart';
part 'src/features/warp/warp_sheet.dart';

const pokrovPrivateClient = bool.fromEnvironment('POKROV_PRIVATE_CLIENT');
const pokrovPrivateTools = pokrovPrivateClient &&
    bool.fromEnvironment('POKROV_PRIVATE_TOOLS');

/// The first four are the tab bar; locations and rules open as pages over
/// the tab they were opened from.
enum SeedTab {
  protection,
  access,
  help,
  settings,
  locations,
  rules,
}

class _SelectSeedTabIntent extends Intent {
  const _SelectSeedTabIntent(this.tab);

  final SeedTab tab;
}

class _FocusSupportComposerIntent extends Intent {
  const _FocusSupportComposerIntent();
}

class _SendSupportMessageIntent extends Intent {
  const _SendSupportMessageIntent();
}

enum _SectionTone {
  accent,
  muted,
  neutral,
  reward,
}

enum _FirstLaunchStep {
  choice,
  restore,
  ready,
}

typedef ExternalHandoffLauncher = Future<bool> Function(Uri uri);

abstract class PokrovFirstLaunchStore {
  Future<bool> isCompleted();
  Future<void> markCompleted();
}

class PokrovFileFirstLaunchStore implements PokrovFirstLaunchStore {
  const PokrovFileFirstLaunchStore();

  static const _fileName = 'pokrov-first-launch-state.txt';
  static const _completedMarker = 'completed';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  @override
  Future<bool> isCompleted() async {
    final file = await _stateFile();
    if (!await file.exists()) {
      return false;
    }
    return (await file.readAsString()).trim() == _completedMarker;
  }

  @override
  Future<void> markCompleted() async {
    final file = await _stateFile();
    await file.writeAsString(_completedMarker, flush: true);
  }
}

/// Persists the explicit theme choice in app support (pokrov-clear wave 3).
/// Best-effort by design: storage failures never break the shell, and the
/// default stays [ThemeMode.system].
class PokrovFileThemeModeStore {
  const PokrovFileThemeModeStore();

  static const _fileName = 'pokrov-theme-mode.txt';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  Future<ThemeMode> read() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) {
        return ThemeMode.system;
      }
      return switch ((await file.readAsString()).trim()) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    } catch (_) {
      return ThemeMode.system;
    }
  }

  Future<void> write(ThemeMode mode) async {
    try {
      final file = await _stateFile();
      await file.writeAsString(mode.name, flush: true);
    } catch (_) {
      // Best-effort persistence only.
    }
  }
}

/// Persists the «Праздничное оформление» switch. On by default; storage
/// failures keep it on and never break the shell.
class PokrovFileSeasonalThemeStore {
  const PokrovFileSeasonalThemeStore();

  static const _fileName = 'pokrov-seasonal-theme.txt';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  Future<bool> read() async {
    try {
      final file = await _stateFile();
      return !await file.exists() || (await file.readAsString()).trim() != 'off';
    } catch (_) {
      return true;
    }
  }

  Future<void> write(bool enabled) async {
    try {
      final file = await _stateFile();
      await file.writeAsString(enabled ? 'on' : 'off', flush: true);
    } catch (_) {
      // Best-effort persistence only.
    }
  }
}

/// Persists which widgets the main screen shows and in what order.
class PokrovFileHomeTilesStore {
  const PokrovFileHomeTilesStore();

  static const _fileName = 'pokrov-home-tiles.txt';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  /// `null` until the person changes the set; the shell then shows defaults.
  Future<List<String>?> read() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) return null;
      final text = (await file.readAsString()).trim();
      return text.isEmpty ? const <String>[] : text.split(',');
    } catch (_) {
      return null;
    }
  }

  Future<void> write(List<String> tiles) async {
    try {
      final file = await _stateFile();
      await file.writeAsString(tiles.join(','), flush: true);
    } catch (_) {
      // Best-effort persistence only.
    }
  }
}

/// Persists the one-time "first connection" hint dismissal on the home disc.
/// Best-effort by design: storage failures never break the shell — the hint
/// simply shows again until the done marker can be written.
class PokrovFileConnectHintStore {
  const PokrovFileConnectHintStore();

  static const _fileName = 'pokrov-connect-hint-state.txt';
  static const _doneMarker = 'done';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  Future<bool> isCompleted() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) {
        return false;
      }
      return (await file.readAsString()).trim() == _doneMarker;
    } catch (_) {
      return false;
    }
  }

  Future<void> markCompleted() async {
    try {
      final file = await _stateFile();
      await file.writeAsString(_doneMarker, flush: true);
    } catch (_) {
      // Best-effort persistence only.
    }
  }
}

/// Remembers dismissed remote campaigns by slot, content and schedule. A new
/// content ID or schedule is a new campaign and may appear again. Persistence
/// is best-effort and never blocks the shell.
class PokrovFilePromoDismissStore {
  const PokrovFilePromoDismissStore();

  static const _fileName = 'pokrov-dismissed-promos.json';

  Future<File> _stateFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  Future<Set<String>> _read() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) {
        return <String>{};
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) {
        return <String>{};
      }
      return decoded
          .whereType<String>()
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty && value.length <= 512)
          .take(64)
          .toSet();
    } catch (_) {
      return <String>{};
    }
  }

  Future<bool> isDismissed(String campaignKey) async {
    final key = campaignKey.trim();
    return key.isNotEmpty && (await _read()).contains(key);
  }

  Future<void> dismiss(String campaignKey) async {
    final key = campaignKey.trim();
    if (key.isEmpty || key.length > 512) {
      return;
    }
    try {
      final values = await _read();
      values.add(key);
      final retained = values.toList(growable: false)
        ..sort((left, right) => left.compareTo(right));
      final file = await _stateFile();
      await file.writeAsString(
        jsonEncode(retained.length <= 64
            ? retained
            : retained.sublist(retained.length - 64)),
        flush: true,
      );
    } catch (_) {
      // Best-effort persistence only.
    }
  }
}

const _pokrovBrandMarkAsset = PokrovBrandAssets.mark;
const _selectedAppsEnforcementReady = true;
const _seedRulesetVersion = '2026-04-13';
const _seedPackageCatalogVersion = '2026-04-13';

abstract final class _MotionTokens {
  static const short = PokrovMotionTokens.short;
  static const standard = PokrovMotionTokens.standard;
  static const sheet = PokrovMotionTokens.sheet;
  static const ease = PokrovMotionTokens.ease;
  static const emphasized = PokrovMotionTokens.emphasized;
}

// Class alias, not a subclass: `dependOnInheritedWidgetOfExactType` matches
// the widget's exact runtime type, so a private subclass would make
// `PokrovMotionScope.of` fall back to "animations enabled" and silently
// ignore the platform reduced-motion setting.
typedef _MotionScope = PokrovMotionScope;
