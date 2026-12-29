library pokrov_runtime_engine;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pokrov_core_domain/core_domain.dart';
export 'package:pokrov_core_domain/core_domain.dart' show RuntimeTransportFeature;

part 'src/linux_daemon_runtime.dart';
part 'src/transport_capabilities.dart';
part 'src/bound_connectivity_probe.dart';
part 'src/candidate_probe.dart';

enum RuntimeLane {
  desktopFfi,
  linuxDaemon,
  windowsService,
  mobileArtifact,
}

enum RuntimePhase {
  artifactMissing,
  artifactReady,
  initialized,
  configStaged,
  running,
}

enum RuntimeHostHealth {
  unknown,
  healthy,
  degraded,
}

enum RuntimeDiagnosticState {
  unknown,
  healthy,
  degraded,
}

enum RuntimeLifecycleEventType {
  initialization('initialization'),
  profile('profile'),
  coreStart('core_start'),
  tun('tun'),
  routes('routes'),
  dns('dns'),
  egress('egress'),
  recovery('recovery'),
  stop('stop');

  const RuntimeLifecycleEventType(this.wireName);

  final String wireName;
}

enum RuntimeLifecycleProbe {
  injected('injected'),
  mixedProxy('mixed_proxy'),
  windowsSystemProxy('windows_system_proxy'),
  windowsTun('windows_tun'),
  competingVpn('competing_vpn');

  const RuntimeLifecycleProbe(this.wireName);

  final String wireName;
}

enum RuntimeStopReason {
  requested('requested'),
  completed('completed'),
  coreRejected('core_rejected');

  const RuntimeStopReason(this.wireName);

  final String wireName;
}

enum RuntimeProfileSourceOrigin { managedManifest }

/// Upstream revision carried alongside its materialized local execution input.
/// This does not prove the server still desires this revision after the fetch.
class RuntimeProfileSource {
  const RuntimeProfileSource({required this.revision, required this.origin, this.protocol = "unknown"});

  final String revision;
  final RuntimeProfileSourceOrigin origin;
  final String protocol;
}

/// Counts for the Windows host's privately captured current Core session.
/// Handoffs count successful router-owned TCP dial and attach operations;
/// they do not prove TLS, bytes transferred or delivery.
final class WindowsLocalDpiRuntime {
  const WindowsLocalDpiRuntime._({
    required this.services,
    required this.admitted,
    required this.failed,
    required this.withdrawCompleted,
    required this.localHandoffs,
    required this.vpnHandoffs,
  });

  final int services;
  final int admitted;
  final int failed;
  final int withdrawCompleted;
  final int localHandoffs;
  final int vpnHandoffs;

  /// An absent or invalid observation stays unknown, never all-zero counts.
  static WindowsLocalDpiRuntime? fromWire(Object? input) {
    const fields = [
      'services',
      'admitted',
      'failed',
      'withdraw_completed',
      'local_handoffs',
      'vpn_handoffs',
    ];
    if (input is! Map || input.length != fields.length ||
        fields.any((key) => input[key] is! int || (input[key] as int) < 0)) {
      return null;
    }
    final services = input['services'] as int;
    final admitted = input['admitted'] as int;
    final failed = input['failed'] as int;
    final withdrawCompleted = input['withdraw_completed'] as int;
    if (services > 256 || admitted + failed + withdrawCompleted > services) {
      return null;
    }
    return WindowsLocalDpiRuntime._(
      services: services,
      admitted: admitted,
      failed: failed,
      withdrawCompleted: withdrawCompleted,
      localHandoffs: input['local_handoffs'] as int,
      vpnHandoffs: input['vpn_handoffs'] as int,
    );
  }

  Record get _stateValues =>
      (services, admitted, failed, withdrawCompleted, localHandoffs, vpnHandoffs);

  @override
  bool operator ==(Object other) =>
      other is WindowsLocalDpiRuntime && _stateValues == other._stateValues;

  @override
  int get hashCode => _stateValues.hashCode;
}

typedef RuntimeEgressProbeObservation = ({String stage, String outcome,
  String errorDomain, int errorCode, int elapsedMs, String? target,
  int? ownerRemainingMsAtEntry, bool? dnsAAccepted, bool? httpLocalIsTun});

RuntimeEgressProbeObservation? runtimeEgressProbeObservationFromWire(Object? value) {
  if (value is! Map) return null;
  final legacyFieldCount = value.length - (value.containsKey('http_local_is_tun') ? 1 : 0);
  if ((legacyFieldCount != 5 && legacyFieldCount != 8) ||
      (value['http_local_is_tun'] != null && value['http_local_is_tun'] is! bool) ||
      !const {'tun_dns', 'dns_setup', 'dns_send', 'dns_wait', 'dns_reply', 'http_setup',
        'connect', 'tls', 'sending', 'response', 'proof', 'retry_wait'}.contains(value['stage']) ||
      !const {'succeeded', 'failed', 'cancelled', 'deadline', 'timeout'}.contains(value['outcome']) ||
      !const {'none', 'win32', 'winsock', 'winhttp', 'dns', 'ntstatus', 'http_status'}.contains(value['error_domain']) ||
      value['error_code'] is! int || (value['error_code'] as int) < 0 || (value['error_code'] as int) > 0xffffffff ||
      value['elapsed_ms'] is! int || (value['elapsed_ms'] as int) < 0 || (value['elapsed_ms'] as int) > 86400000) return null;
  const contextKeys = {'target', 'owner_remaining_ms_at_entry', 'dns_a_accepted'};
  final hasContext = contextKeys.any(value.containsKey);
  if ((hasContext && (legacyFieldCount != 8 || !contextKeys.every(value.containsKey) ||
      !const {'owned_api', 'owned_reserve'}.contains(value['target']) ||
      (value['owner_remaining_ms_at_entry'] != null &&
        (value['owner_remaining_ms_at_entry'] is! int ||
         (value['owner_remaining_ms_at_entry'] as int) < 0 ||
         (value['owner_remaining_ms_at_entry'] as int) > 3000)) ||
      (value['dns_a_accepted'] != null && value['dns_a_accepted'] is! bool))) ||
      (!hasContext && legacyFieldCount != 5)) return null;
  return (stage: value['stage'] as String, outcome: value['outcome'] as String,
    errorDomain: value['error_domain'] as String, errorCode: value['error_code'] as int,
    elapsedMs: value['elapsed_ms'] as int, target: value['target'] as String?,
    ownerRemainingMsAtEntry: value['owner_remaining_ms_at_entry'] as int?,
    dnsAAccepted: value['dns_a_accepted'] as bool?,
    httpLocalIsTun: value['http_local_is_tun'] as bool?);
}

class RuntimeSnapshot {
  const RuntimeSnapshot({
    required this.hostPlatform,
    required this.lane,
    required this.phase,
    required this.artifactDirectory,
    required this.coreBinaryPath,
    required this.helperBinaryPath,
    required this.stagedConfigPath,
    required this.supportsLiveConnect,
    required this.canInitialize,
    required this.canConnect,
    required this.message,
    this.hostHealth = RuntimeHostHealth.unknown,
    this.dnsState = RuntimeDiagnosticState.unknown,
    this.uplinkState = RuntimeDiagnosticState.unknown,
    this.hostDiagnosticsSummary,
    this.defaultNetworkInterface,
    this.defaultNetworkIndex,
    this.dnsReady,
    this.coreEgressValidated,
    this.protectionRetained = false,
    this.coreEgressValidationRequired,
    this.stagedProfileDigest,
    this.effectiveProfileDigest,
    this.profileIdentityOrigin,
    this.activeDisplayNodeCode,
    this.temporaryCountry,
    this.fetchedProfileSource,
    this.stagedProfileSource,
    this.effectiveProfileSource,
    this.proofObservedAt,
    this.lastFailureKind,
    this.guardFailureCode,
    this.egressProbeObservation,
    this.lastStopReason,
    this.safeProtocolDiagnosticCode,
    this.safeProtocolDiagnosticOccurrence,
    this.ipv4RouteCount,
    this.ipv6RouteCount,
    this.includePackageCount,
    this.excludePackageCount,
    this.connectionPending = false,
    this.vpnPermissionPending = false,
    this.startAfterPermissionAgeMs,
    this.transportProofPending,
    this.transportLeaseActive,
    this.routingCatalogWindowVersion = 0,
    this.smartAccessLeaseVersion = 0,
    this.smartAccessRuntimeControlVersion = 0,
    this.routingCatalogControlVersion = 0,
    this.windowsLocalDpiAdmissionVersion = 0,
    this.windowsLocalDpiRuntime,
    this.transportCapabilities,
    this.slipstreamClientReady = false,
    this.coreModuleSha256,
    this.coreVersion,
  });

  final HostPlatform hostPlatform;
  final RuntimeLane lane;
  final RuntimePhase phase;
  final String? artifactDirectory;
  final String? coreBinaryPath;
  final String? helperBinaryPath;
  final String? stagedConfigPath;
  final bool supportsLiveConnect;
  final bool canInitialize;
  final bool canConnect;
  final String message;
  final RuntimeHostHealth hostHealth;
  final RuntimeDiagnosticState dnsState;
  final RuntimeDiagnosticState uplinkState;
  final String? hostDiagnosticsSummary;
  final String? defaultNetworkInterface;
  final int? defaultNetworkIndex;
  final bool? dnsReady;
  final bool? coreEgressValidated;
  /// Native protection remains active even when the tunnel is no longer running.
  final bool protectionRetained;
  final bool? coreEgressValidationRequired;

  /// Local service content identity; not a server assignment revision.
  final String? stagedProfileDigest;
  final String? effectiveProfileDigest;
  final String? profileIdentityOrigin;
  /// Public display metadata bound by the host to its healthy effective profile.
  /// This is not measured exit geography, candidate or transport-lease authority.
  final String? activeDisplayNodeCode;
  /// Display only. The service owns this session's temporary country pin.
  final String? temporaryCountry;
  final RuntimeProfileSource? fetchedProfileSource;
  final RuntimeProfileSource? stagedProfileSource;
  final RuntimeProfileSource? effectiveProfileSource;

  /// Native egress completion time on Android; elsewhere the first observed
  /// transition into this proof. Polling alone never renews this timestamp.
  final DateTime? proofObservedAt;
  final String? lastFailureKind;
  final String? guardFailureCode;
  final RuntimeEgressProbeObservation? egressProbeObservation;
  final String? lastStopReason;
  final String? safeProtocolDiagnosticCode;
  final int? safeProtocolDiagnosticOccurrence;
  final int? ipv4RouteCount;
  final int? ipv6RouteCount;
  final int? includePackageCount;
  final int? excludePackageCount;
  final bool connectionPending;
  final bool vpnPermissionPending;
  /// Native elapsed time since Android dispatched Start after VPN consent.
  final int? startAfterPermissionAgeMs;
  /// Native bound owner lacks ATS handoff, or this UI lost the accepted lease's
  /// exact request owner; null means unsupported. This is never positive proof.
  final bool? transportProofPending;
  /// Native owner has accepted a bound ATS lease. A recreated UI has no exact
  /// lease authority and must reconcile this state before claiming protection.
  final bool? transportLeaseActive;
  /// Reported by the loaded host Core; zero means unavailable or unnegotiated.
  final int routingCatalogWindowVersion;
  final int smartAccessLeaseVersion;
  final int smartAccessRuntimeControlVersion;
  final int routingCatalogControlVersion;
  /// Native Windows Core, compiled trust, approved assets and existing driver.
  /// This is readiness for opt-in preparation, never current TLS proof.
  final int windowsLocalDpiAdmissionVersion;
  /// Null when the current captured Core session cannot be observed.
  final WindowsLocalDpiRuntime? windowsLocalDpiRuntime;
  final RuntimeTransportCapabilities? transportCapabilities;
  /// The trusted host configured its installed bundled native Slipstream client.
  /// This does not replace compiled support, profile admission or connectivity proof.
  final bool slipstreamClientReady;

  /// Features eligible for selection on this host; the raw inventory stays intact for ATS.
  Set<RuntimeTransportFeature> get availableTransportFeatures {
    final features = transportCapabilities?.features ?? const <RuntimeTransportFeature>{};
    return slipstreamClientReady ? features : Set.unmodifiable(
      features.where((feature) => feature != RuntimeTransportFeature.slipstreamVless &&
          feature != RuntimeTransportFeature.roomHy2 && feature != RuntimeTransportFeature.roomVless &&
          feature != RuntimeTransportFeature.bitrixBoardHy2));
  }
  /// Native-observed executable/module digest. Never a profile/package hash.
  final String? coreModuleSha256;
  /// Version reported by the Core loaded by the native host.
  final String? coreVersion;

  bool get hasCoreEgressProbeFailure =>
      _coreEgressProbeFailureKinds.contains(lastFailureKind?.trim());

  /// Repeated host observations need not notify UI listeners when their values
  /// are unchanged. Profile sources are compared by value, not object identity.
  bool hasSameStateAs(RuntimeSnapshot other) => _stateValues == other._stateValues;

  Record get _stateValues => (
        hostPlatform,
        lane,
        phase,
        artifactDirectory,
        coreBinaryPath,
        helperBinaryPath,
        stagedConfigPath,
        supportsLiveConnect,
        canInitialize,
        canConnect,
        message,
        hostHealth,
        dnsState,
        uplinkState,
        hostDiagnosticsSummary,
        defaultNetworkInterface,
        defaultNetworkIndex,
        dnsReady,
        coreEgressValidated,
        protectionRetained,
        coreEgressValidationRequired,
        stagedProfileDigest,
        effectiveProfileDigest,
        profileIdentityOrigin,
        activeDisplayNodeCode,
        temporaryCountry,
        (fetchedProfileSource?.revision, fetchedProfileSource?.origin, fetchedProfileSource?.protocol),
        (stagedProfileSource?.revision, stagedProfileSource?.origin, stagedProfileSource?.protocol),
        (effectiveProfileSource?.revision, effectiveProfileSource?.origin, effectiveProfileSource?.protocol),
        proofObservedAt,
        lastFailureKind,
        guardFailureCode,
        egressProbeObservation,
        lastStopReason,
        safeProtocolDiagnosticCode,
        safeProtocolDiagnosticOccurrence,
        ipv4RouteCount,
        ipv6RouteCount,
        includePackageCount,
        excludePackageCount,
        connectionPending,
        vpnPermissionPending,
        transportProofPending,
        transportLeaseActive,
        routingCatalogWindowVersion,
        smartAccessLeaseVersion,
        smartAccessRuntimeControlVersion,
        routingCatalogControlVersion,
        windowsLocalDpiAdmissionVersion,
        windowsLocalDpiRuntime,
        transportCapabilities?.canonicalJson,
        slipstreamClientReady,
        coreModuleSha256,
        coreVersion,
      );

  /// The host may advertise whether a selected-outbound Core probe is an
  /// explicit lifecycle requirement. Consumer health is stricter: every
  /// release target must still provide current DNS and egress proof before it
  /// can be presented as cleanly connected.
  bool get requiresCoreEgressValidation =>
      coreEgressValidationRequired ?? hostPlatform == HostPlatform.android;

  bool get isCoreEgressValidationPending =>
      requiresCoreEgressValidation && coreEgressValidated == null;

  bool get hasCoreEgressValidationFailure =>
      requiresCoreEgressValidation && coreEgressValidated == false;

  // The Windows service keeps the transition guard until the new tunnel
  // proves egress. Its stage response can acknowledge the profile while
  // still reporting that guard. This is never proof of a connection.
  bool get isGuardedWindowsStage =>
      hostPlatform == HostPlatform.windows && phase == RuntimePhase.configStaged &&
      protectionRetained && lastFailureKind == 'transition_guard_active' &&
      supportsLiveConnect && canConnect && !connectionPending &&
      profileIdentityOrigin == 'windows_service_stage_request_sha256' &&
      stagedProfileDigest != null;

  bool get hasDegradedHostDiagnostics =>
      hostHealth == RuntimeHostHealth.degraded ||
      dnsState == RuntimeDiagnosticState.degraded ||
      uplinkState == RuntimeDiagnosticState.degraded ||
      hasCoreEgressValidationFailure;

  bool get isCleanlyHealthy =>
      phase == RuntimePhase.running &&
      !protectionRetained &&
      transportProofPending != true &&
      hostHealth == RuntimeHostHealth.healthy &&
      dnsState == RuntimeDiagnosticState.healthy &&
      uplinkState == RuntimeDiagnosticState.healthy &&
      dnsReady != false &&
      coreEgressValidated == true;

  String get laneLabel {
    switch (lane) {
      case RuntimeLane.desktopFfi:
        return 'Локальный модуль подключения';
      case RuntimeLane.linuxDaemon:
        return 'Системная служба Linux';
      case RuntimeLane.windowsService:
        return 'Системная служба Windows';
      case RuntimeLane.mobileArtifact:
        return 'Системный модуль подключения';
    }
  }

  String get phaseLabel {
    switch (phase) {
      case RuntimePhase.artifactMissing:
        return 'Нужна подготовка';
      case RuntimePhase.artifactReady:
        return 'Файлы готовы';
      case RuntimePhase.initialized:
        return 'Модуль подключения готов';
      case RuntimePhase.configStaged:
        return 'Настройки готовы';
      case RuntimePhase.running:
        if (isCleanlyHealthy) {
          return 'Подключено';
        }
        if (hasDegradedHostDiagnostics ||
            dnsReady == false ||
            coreEgressValidated == false) {
          return 'Подключено с предупреждением';
        }
        return 'Проверяем выход через VPN';
    }
  }

  String? get diagnosticsLabel {
    final summary = hostDiagnosticsSummary?.trim() ?? '';
    if (summary.isNotEmpty) {
      return summary;
    }
    final labels = <String>[
      if (dnsState != RuntimeDiagnosticState.unknown)
        'DNS ${_diagnosticStateLabel(dnsState)}',
      if (uplinkState != RuntimeDiagnosticState.unknown)
        'Сеть ${_diagnosticStateLabel(uplinkState)}',
    ];
    if (labels.isEmpty) {
      return null;
    }
    return labels.join(' | ');
  }

  static String _diagnosticStateLabel(RuntimeDiagnosticState state) {
    return switch (state) {
      RuntimeDiagnosticState.healthy => 'в порядке',
      RuntimeDiagnosticState.degraded => 'требует проверки',
      RuntimeDiagnosticState.unknown => 'проверяется',
    };
  }
}

enum RuntimeTrafficCounterState {
  unavailable,
  warming,
  available,
  reset,
  overflow;

  static RuntimeTrafficCounterState fromWire(Object? value) {
    final normalized = value?.toString().trim().toLowerCase();
    return RuntimeTrafficCounterState.values.firstWhere(
      (state) => state.name == normalized,
      orElse: () => RuntimeTrafficCounterState.unavailable,
    );
  }
}

class RuntimeConnectionSpeed {
  const RuntimeConnectionSpeed({
    required this.latencyMs,
    required this.downloadMbps,
    required this.uploadMbps,
  });

  final double latencyMs;
  final double downloadMbps;
  final double uploadMbps;
}

class RuntimeLiveStats {
  const RuntimeLiveStats({
    required this.available,
    this.counterOrigin,
    this.counterState = RuntimeTrafficCounterState.unavailable,
    this.uplinkBps,
    this.downlinkBps,
    this.uplinkTotalBytes,
    this.downlinkTotalBytes,
    this.latencyMs,
    this.since,
    this.serverCode = '',
    this.serverCountry = '',
    this.protocol = '',
  });

  const RuntimeLiveStats.unavailable()
      : available = false,
        counterOrigin = null,
        counterState = RuntimeTrafficCounterState.unavailable,
        uplinkBps = null,
        downlinkBps = null,
        uplinkTotalBytes = null,
        downlinkTotalBytes = null,
        latencyMs = null,
        since = null,
        serverCode = '',
        serverCountry = '',
        protocol = '';

  final bool available;
  final RuntimeTrafficCounterState counterState;
  final int? counterOrigin;
  final int? uplinkBps;
  final int? downlinkBps;
  final int? uplinkTotalBytes;
  final int? downlinkTotalBytes;
  final int? latencyMs;
  final DateTime? since;
  final String serverCode;
  final String serverCountry;
  final String protocol;

  static RuntimeLiveStats fromMap(Object? value) {
    final map = _runtimeObjectMap(value);
    if (map.isEmpty) {
      return const RuntimeLiveStats.unavailable();
    }
    return RuntimeLiveStats(
      available: _runtimeBool(map['available']),
      counterOrigin: _runtimeNullableInt(map['counterOrigin']),
      counterState: RuntimeTrafficCounterState.fromWire(
        map['counterState'] ?? map['counter_state'],
      ),
      uplinkBps: _runtimeNullableInt(map['uplinkBps'] ?? map['uplink_bps']),
      downlinkBps:
          _runtimeNullableInt(map['downlinkBps'] ?? map['downlink_bps']),
      uplinkTotalBytes: _runtimeNullableInt(
        map['uplinkTotalBytes'] ?? map['uplink_total_bytes'],
      ),
      downlinkTotalBytes: _runtimeNullableInt(
        map['downlinkTotalBytes'] ?? map['downlink_total_bytes'],
      ),
      latencyMs: _runtimeNullableInt(map['latencyMs'] ?? map['latency_ms']),
      since: switch (map['sinceMs']) {
        int ms when ms > 0 && ms <= 8640000000000000 =>
            DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
        _ => _runtimeDateTime(map['since']),
      },
      serverCode: _publicRuntimeNodeCode(
        map['serverCode'] ?? map['server_code'],
      ),
      serverCountry: _publicRuntimeCountryCode(
        map['serverCountry'] ?? map['server_country'],
      ),
      protocol: _publicRuntimeProtocol(map['protocol']),
    );
  }
}

class WarpApplyResult {
  const WarpApplyResult({
    required this.applied,
    required this.effectiveAt,
    required this.fallbackUsed,
    this.reason,
  });

  const WarpApplyResult.notApplied({
    required String this.reason,
    this.effectiveAt = 'none',
    this.fallbackUsed = false,
  }) : applied = false;

  final bool applied;
  final String effectiveAt;
  final bool fallbackUsed;
  final String? reason;

  static WarpApplyResult fromMap(Object? value) {
    final map = _runtimeObjectMap(value);
    if (map.isEmpty) {
      return const WarpApplyResult.notApplied(reason: 'empty_host_response');
    }
    return WarpApplyResult(
      applied: _runtimeBool(map['applied']),
      effectiveAt: _publicWarpEffectiveAt(
        map['effectiveAt'] ?? map['effective_at'],
      ),
      fallbackUsed: _runtimeBool(map['fallbackUsed'] ?? map['fallback_used']),
      reason: _publicWarpReason(map['reason']),
    );
  }
}

class RuntimePushToken {
  const RuntimePushToken({
    required this.token,
    required this.provider,
  });

  const RuntimePushToken.unavailable()
      : token = '',
        provider = 'poll';

  final String token;
  final String provider;

  bool get available => token.trim().isNotEmpty;

  static RuntimePushToken fromMap(Object? value) {
    final map = _runtimeObjectMap(value);
    if (map.isEmpty) {
      return const RuntimePushToken.unavailable();
    }
    return RuntimePushToken(
      token: _runtimeText(map['token']),
      provider: _runtimeText(map['provider'], fallback: 'poll'),
    );
  }
}

Map<String, Object?> _runtimeObjectMap(Object? value) {
  if (value is Map<String, Object?>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const <String, Object?>{};
}

String _runtimeText(Object? value, {String fallback = ''}) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? fallback : text;
}

String? _runtimeNullableText(Object? value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}

const _coreEgressProbeFailureKinds = <String>{
  'core_egress_probe_failed',
  'core_egress_dns_failed',
  'core_egress_connect_failed',
  'core_egress_tls_failed',
  'core_egress_tls_timeout',
  'core_egress_response_timeout',
  'core_egress_timeout',
  'core_smart_access_lease_expired',
};

const _publicRuntimeFailureKinds = <String>{
  'core_start_failed',
  'transition_guard_active', 'transition_guard_failed',
  'network_context_unavailable', 'deadline_exceeded',
  'local_dpi_withdraw_failed', 'local_dpi_catalog_expired', 'local_dpi_owner_changed',
  'recovery_unavailable', 'recovery_required', 'recovery_journal_invalid',
  'recovery_generation_failed', 'recovery_stage_invalid', 'recovery_write_failed',
  'recovery_core_stop_failed', 'recovery_network_capture_failed', 'recovery_network_restore_failed',
  'desktop_competing_vpn_active',
  'desktop_loopback_port_conflict',
  'desktop_tun_start_failed',
  'runtime_initialization_failed',
  'runtime_start_after_permission_failed',
  'runtime_start_failed',
  'runtime_service_start_failed',
  'foreground_start_failed',
  'runtime_stop_failed',
  'protected_handoff_failed',
  'connect_cancelled',
  ..._coreEgressProbeFailureKinds,
  'core_egress_probe_unavailable',
  'desktop_tun_egress_probe_failed',
  'profile_staging_failed',
  'profile_payload_invalid',
  'profile_identity_failed',
  'profile_identity_mismatch',
  'core_identity_mismatch',
  'connect_deadline',
  'config_apply_failed',
  'vpn_permission_denied',
  'notification_permission_denied',
  'resolver_response_error',
  'resolver_callback_error',
  'resolver_timeout',
  'default_network_unavailable',
  'default_network_interface_unresolved',
  'default_network_index_unresolved',
  'network_unavailable',
  'dns_failure',
  'endpoint_connect_failed',
  'endpoint_connect_refused',
  'transport_timeout',
  'tunnel_handshake_failed',
};

const _publicRuntimeStopReasons = <String>{
  'user_requested',
  'quick_settings',
  'service_destroyed',
  'vpn_permission_revoked',
  'command_server_requested',
  'core_egress_probe_failed',
  'core_egress_probe_unavailable',
  'desktop_tun_egress_probe_failed',
};

const _publicAwgSafeDiagnosticCodes = <String>{
  'receive_unknown_type',
  'receive_invalid_mac1',
  'receive_invalid_response',
  'receive_decode_response',
  'receive_handshake_response',
  'send_handshake_initiation',
  'handshake_give_up',
  'handshake_retry',
  'receive_error',
  'send_handshake_error',
  'upstream_error',
  'egress_probe_dns_lookup',
  'egress_probe_tls_certificate',
  'egress_probe_reality_handshake',
  'egress_probe_authentication_rejected',
  'egress_probe_http_rejected',
  'egress_probe_connection_refused',
  'egress_probe_connection_reset',
  'egress_probe_network_unreachable',
  'egress_probe_io_timeout',
  'egress_probe_udp_timeout',
  'egress_probe_tls_timeout',
  'egress_probe_response_timeout',
  'egress_probe_endpoint_initialization_udp_timeout',
  'egress_probe_endpoint_initialization_tls_timeout',
  'egress_probe_endpoint_initialization_response_timeout',
  'egress_probe_deadline_exceeded',
  'egress_probe_context_canceled',
  'egress_probe_transport_failure',
  'egress_probe_endpoint_initialization_dns_lookup',
  'egress_probe_endpoint_initialization_tls_certificate',
  'egress_probe_endpoint_initialization_reality_handshake',
  'egress_probe_endpoint_initialization_authentication_rejected',
  'egress_probe_endpoint_initialization_http_rejected',
  'egress_probe_endpoint_initialization_connection_refused',
  'egress_probe_endpoint_initialization_connection_reset',
  'egress_probe_endpoint_initialization_network_unreachable',
  'egress_probe_endpoint_initialization_io_timeout',
  'egress_probe_endpoint_initialization_deadline_exceeded',
  'egress_probe_endpoint_initialization_context_canceled',
  'egress_probe_endpoint_initialization_transport_failure',
  'egress_probe_endpoint_initialization_timeout',
};

String? _publicAwgSafeDiagnosticCode(Object? value) {
  final normalized = _runtimeNullableText(value)?.toLowerCase();
  return _publicAwgSafeDiagnosticCodes.contains(normalized) ? normalized : null;
}

String? _publicRuntimeFailureKind(Object? value) {
  final normalized = _runtimeNullableText(value)?.toLowerCase();
  if (normalized == null) {
    return null;
  }
  if (_publicRuntimeFailureKinds.contains(normalized)) {
    return normalized;
  }
  // Only closed producer categories establish an observation. A new or
  // unrecognized prefix cannot establish DNS failure, offline state or DPI.
  return switch (normalized) {
    'dns_connection_refused' ||
    'dns_timeout' ||
    'dns_lookup_failed' ||
    'dns_exchange_failed' ||
    'dns_runtime_error' ||
    'vless_dns_failed' =>
      'dns_failure',
    'dns_default_interface_missing' => 'default_network_interface_unresolved',
    'dns_network_unreachable' ||
    'vless_network_unreachable' ||
    'outbound_network_unreachable' ||
    'vless_outbound_connect_failed' =>
      'endpoint_connect_failed',
    'vless_connection_refused' => 'endpoint_connect_refused',
    'vless_timeout' ||
    'reality_timeout' ||
    'outbound_timeout' =>
      'transport_timeout',
    'tls_handshake_failed' ||
    'vless_tls_failed' ||
    'vless_handshake_failed' ||
    'reality_verification_failed' ||
    'reality_handshake_failed' =>
      'tunnel_handshake_failed',
    _ => 'runtime_failure',
  };
}

String? _publicRuntimeStopReason(Object? value) {
  final normalized = _runtimeNullableText(value)?.toLowerCase();
  if (normalized == null) {
    return null;
  }
  return _publicRuntimeStopReasons.contains(normalized)
      ? normalized
      : 'runtime_stopped';
}

String? _publicNetworkInterface(Object? value) {
  return _runtimeNullableText(value) == null ? null : 'network_available';
}

String _publicRuntimeNodeCode(Object? value) {
  final normalized = _runtimeNullableText(value)?.toLowerCase();
  if (normalized == null || normalized.length > 48) {
    return '';
  }
  return RegExp(r'^[a-z]{2,3}(?:-[a-z0-9]{2,16}){1,3}$').hasMatch(normalized)
      ? normalized
      : '';
}

String _publicRuntimeCountryCode(Object? value) {
  final normalized = _runtimeNullableText(value)?.toUpperCase();
  if (normalized == null || !RegExp(r'^[A-Z]{2}$').hasMatch(normalized)) {
    return '';
  }
  return normalized;
}

String _publicRuntimeProtocol(Object? value) {
  final normalized = _runtimeNullableText(value)?.toLowerCase();
  return switch (normalized) {
    'sing-box' ||
    'vless' ||
    'vmess' ||
    'trojan' ||
    'shadowsocks' ||
    'wireguard' ||
    'hysteria2' ||
    'naive' ||
    'tuic' =>
      normalized!,
    _ => '',
  };
}

String? _publicWarpReason(Object? value) {
  final reason = _runtimeNullableText(value);
  if (reason == null) {
    return null;
  }
  switch (reason) {
    case 'empty_host_response':
    case 'host_bridge_unavailable':
    case 'no_staged_profile':
      return reason;
    default:
      return 'runtime_failure';
  }
}

String _publicWarpEffectiveAt(Object? value) {
  return switch (_runtimeNullableText(value)?.toLowerCase()) {
    'now' => 'now',
    'next_connect' => 'next_connect',
    'none' => 'none',
    _ => 'none',
  };
}

String _publicRuntimeMessage({
  required RuntimePhase phase,
  String? failureKind,
  bool hostBridgeUnavailable = false,
}) {
  if (hostBridgeUnavailable) {
    return 'Не удалось связаться с системным модулем.';
  }
  final egressRuntimeState = phase == RuntimePhase.running
      ? 'VPN остаётся включённым. Работа через него не подтверждена.'
      : 'POKROV отключил VPN.';
  switch (failureKind) {
    case 'desktop_competing_vpn_active':
      return 'Другой VPN уже работает в Windows. Отключи его и попробуй подключиться снова.';
    case 'desktop_loopback_port_conflict':
      return 'Другая программа заняла сетевой порт POKROV. Попробуй подключиться снова.';
    case 'desktop_tun_start_failed':
      return 'Windows не запустила защищённое соединение. Закрой другие VPN, затем запусти POKROV от имени администратора.';
    case 'runtime_initialization_failed':
      return 'POKROV не смог подготовить устройство.';
    case 'core_start_failed':
      return 'Системный модуль POKROV не запустился. Попробуй подключиться снова.';
    case 'transition_guard_active':
      return 'POKROV удерживает защиту сети.';
    case 'transition_guard_failed':
      return 'POKROV не смог применить защиту сети Windows. Попробуй подключиться снова.';
    case 'runtime_start_after_permission_failed':
    case 'runtime_start_failed':
    case 'runtime_service_start_failed':
      return 'POKROV не смог подключиться на этом устройстве.';
    case 'foreground_start_failed':
      return 'POKROV не смог запустить системное подключение.';
    case 'runtime_stop_failed':
      return 'POKROV не смог корректно отключиться.';
    case 'protected_handoff_failed':
      return 'Не удалось восстановить подключение. Попробуй ещё раз или отключи POKROV.';
    case 'connect_cancelled':
      return 'Подключение отменено.';
    case 'core_egress_probe_failed':
      return phase == RuntimePhase.running
          ? 'POKROV не подтвердил защищенное подключение. $egressRuntimeState'
          : 'POKROV не подтвердил защищенное подключение и отключил системный VPN.';
    case 'core_egress_dns_failed':
      return 'Не удалось определить адрес сервера проверки через подключение. $egressRuntimeState';
    case 'core_egress_connect_failed':
      return 'Не удалось соединиться с сервером проверки через подключение. $egressRuntimeState';
    case 'core_egress_tls_failed':
      return 'Не удалось установить защищённое соединение с сервером проверки. $egressRuntimeState';
    case 'core_egress_tls_timeout':
      return 'Не удалось вовремя установить защищённое соединение с сервером проверки. $egressRuntimeState';
    case 'core_egress_response_timeout':
      return 'Сервер проверки не ответил вовремя после установки соединения. $egressRuntimeState';
    case 'core_egress_timeout':
      return 'Проверка подключения не завершилась вовремя. $egressRuntimeState';
    case 'core_smart_access_lease_expired':
      return 'Срок разрешения SmartDNS истёк. Подключение требует восстановления.';
    case 'core_egress_probe_unavailable':
      return phase == RuntimePhase.running
          ? 'POKROV не завершил проверку защищённого подключения. $egressRuntimeState Попробуй ещё раз.'
          : 'POKROV не завершил проверку защищённого подключения и отключил VPN. Попробуй ещё раз.';
    case 'desktop_tun_egress_probe_failed':
      return 'Соединение запущено, но Windows не пропускает через него данные. POKROV отключил его, чтобы сохранить доступ к сети.';
    case 'core_identity_mismatch':
      return 'Модуль подключения изменился. Обнови POKROV и попробуй подключиться снова.';
    case 'connect_deadline':
    case 'deadline_exceeded':
      return 'Подготовка подключения заняла слишком много времени. Попробуй подключиться снова.';
    case 'profile_identity_mismatch':
      return 'Новые настройки не применены. Подключись снова, чтобы их загрузить.';
    case 'profile_identity_failed':
    case 'profile_staging_failed':
      return 'POKROV не смог подготовить настройки подключения.';
    case 'profile_payload_invalid':
      return 'POKROV не смог применить настройки VPN. В разделе «Помощь» нажми «Проверить соединение».';
    case 'config_apply_failed':
      return 'POKROV не смог применить настройки подключения.';
    case 'vpn_permission_denied':
      return 'Нажми «Разрешить VPN» и подтверди запрос Android. Без разрешения VPN останется выключенным.';
    case 'notification_permission_denied':
      return 'Системное уведомление POKROV скрыто в настройках Android.';
    case 'resolver_response_error':
    case 'resolver_callback_error':
    case 'resolver_timeout':
    case 'dns_failure':
      return 'POKROV не смог проверить адреса сайтов на устройстве.';
    case 'default_network_unavailable':
    case 'network_unavailable':
      return 'Нет доступной сети. Проверь Wi-Fi или мобильный интернет.';
    case 'network_context_unavailable':
      return 'Сетевое подключение изменилось или ещё не готово. Проверь сеть и попробуй снова.';
    case 'default_network_interface_unresolved':
    case 'default_network_index_unresolved':
      return 'POKROV не смог определить сетевое подключение устройства.';
    case 'endpoint_connect_failed':
      return 'Не удалось установить соединение с точкой подключения.';
    case 'endpoint_connect_refused':
      return 'Точка подключения отклонила соединение.';
    case 'transport_timeout':
      return 'Точка подключения не ответила вовремя. Попробуй ещё раз.';
    case 'tunnel_handshake_failed':
      return 'Не удалось согласовать защищённое соединение с точкой подключения.';
    case 'runtime_failure':
      return 'POKROV не смог завершить действие на устройстве.';
  }
  return switch (phase) {
    RuntimePhase.artifactMissing =>
      'Модуль подключения не найден. Обнови приложение или напиши в поддержку.',
    RuntimePhase.artifactReady => 'Файлы подключения готовы.',
    RuntimePhase.initialized => 'Подготовка подключения завершена.',
    RuntimePhase.configStaged => 'Настройки POKROV готовы.',
    RuntimePhase.running => 'POKROV включен.',
  };
}

bool _runtimeBool(Object? value) {
  if (value is bool) {
    return value;
  }
  if (value is num) {
    return value != 0;
  }
  switch (value?.toString().trim().toLowerCase()) {
    case '1':
    case 'true':
    case 'yes':
    case 'ready':
      return true;
    default:
      return false;
  }
}

int? _runtimeNullableInt(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  return int.tryParse(value.toString().trim());
}

DateTime? _runtimeDateTime(Object? value) {
  final text = value?.toString().trim() ?? '';
  if (text.isEmpty) {
    return null;
  }
  return DateTime.tryParse(text);
}

enum WarpRuntimeTransport { wireguard, masqueH2, psiphon }

class WarpRuntimePolicy {
  const WarpRuntimePolicy({
    required this.enabled,
    required this.runtimeReady,
    required this.state,
    this.mode = 'proxy_over_warp',
    this.transport = WarpRuntimeTransport.wireguard,
    this.source = 'backend_managed',
    this.userConsented = false,
    this.id = '',
    this.licenseKey = '',
    this.wireguardConfigJson = '',
    this.accountId = '',
    this.accessToken = '',
    this.cleanIp = 'auto',
    this.cleanPort = 0,
    this.noise = '',
    this.noiseSize = '',
    this.noiseDelay = '',
    this.noiseMode = 'm4',
  });

  static const disabled = WarpRuntimePolicy(
    enabled: false,
    runtimeReady: false,
    state: 'disabled_until_runtime_proof',
  );

  static const clientLocalDefault = WarpRuntimePolicy(
    enabled: true,
    runtimeReady: true,
    state: 'ready_to_consent',
    mode: 'warp_over_proxy',
    source: 'client_local',
    id: 'p1',
    cleanIp: 'auto',
    cleanPort: 0,
    noise: '',
    noiseSize: '',
    noiseDelay: '',
    noiseMode: 'm4',
  );

  final bool enabled;
  final bool runtimeReady;
  final String state;
  final String mode;
  final WarpRuntimeTransport transport;
  final String source;
  final bool userConsented;
  final String id;
  final String licenseKey;
  final String wireguardConfigJson;
  final String accountId;
  final String accessToken;
  final String cleanIp;
  final int cleanPort;
  final String noise;
  final String noiseSize;
  final String noiseDelay;
  final String noiseMode;

  bool get canOfferRuntime => enabled && runtimeReady;

  bool get canEnableRuntime => canOfferRuntime && userConsented;

  bool get isClientLocal => source.trim() == 'client_local';

  bool get hasServerManagedMaterial =>
      wireguardConfigJson.trim().isNotEmpty ||
      accountId.trim().isNotEmpty ||
      accessToken.trim().isNotEmpty;

  WarpRuntimePolicy withClientLocalDefaults() {
    if (canOfferRuntime && id.trim().isNotEmpty) {
      return this;
    }
    final fallback = clientLocalDefault;
    final normalizedState = state.trim();
    final nextState = normalizedState.isEmpty ||
            normalizedState == 'disabled_until_runtime_proof' ||
            normalizedState == 'waiting_for_backend_provisioning' ||
            normalizedState == 'not_ready'
        ? fallback.state
        : normalizedState;
    return copyWith(
      enabled: true,
      runtimeReady: true,
      state: nextState,
      mode: hasServerManagedMaterial ? mode : fallback.mode,
      source: hasServerManagedMaterial ? source : fallback.source,
      id: id.trim().isNotEmpty ? id : fallback.id,
      cleanIp: cleanIp.trim().isNotEmpty ? cleanIp : fallback.cleanIp,
      cleanPort: cleanPort,
      noise: noise,
      noiseSize: noiseSize,
      noiseDelay: noiseDelay,
      noiseMode: noiseMode.trim().isNotEmpty ? noiseMode : fallback.noiseMode,
    );
  }

  WarpRuntimePolicy withUserConsent(bool value) => copyWith(
        userConsented: value,
      );

  WarpRuntimePolicy withTransport(WarpRuntimeTransport value) => copyWith(
    transport: value,
    mode: value == WarpRuntimeTransport.psiphon ? 'proxy_over_warp' : mode,
    wireguardConfigJson: value == WarpRuntimeTransport.wireguard ? wireguardConfigJson : '',
    accountId: value == WarpRuntimeTransport.wireguard ? accountId : '',
    accessToken: value == WarpRuntimeTransport.wireguard ? accessToken : '',
    cleanIp: value == WarpRuntimeTransport.wireguard ? cleanIp : 'auto',
    cleanPort: value == WarpRuntimeTransport.wireguard ? cleanPort : 0,
  );

  WarpRuntimePolicy copyWith({
    bool? enabled,
    bool? runtimeReady,
    String? state,
    String? mode,
    WarpRuntimeTransport? transport,
    String? source,
    bool? userConsented,
    String? id,
    String? licenseKey,
    String? wireguardConfigJson,
    String? accountId,
    String? accessToken,
    String? cleanIp,
    int? cleanPort,
    String? noise,
    String? noiseSize,
    String? noiseDelay,
    String? noiseMode,
  }) {
    return WarpRuntimePolicy(
      enabled: enabled ?? this.enabled,
      runtimeReady: runtimeReady ?? this.runtimeReady,
      state: state ?? this.state,
      mode: mode ?? this.mode,
      transport: transport ?? this.transport,
      source: source ?? this.source,
      userConsented: userConsented ?? this.userConsented,
      id: id ?? this.id,
      licenseKey: licenseKey ?? this.licenseKey,
      wireguardConfigJson: wireguardConfigJson ?? this.wireguardConfigJson,
      accountId: accountId ?? this.accountId,
      accessToken: accessToken ?? this.accessToken,
      cleanIp: cleanIp ?? this.cleanIp,
      cleanPort: cleanPort ?? this.cleanPort,
      noise: noise ?? this.noise,
      noiseSize: noiseSize ?? this.noiseSize,
      noiseDelay: noiseDelay ?? this.noiseDelay,
      noiseMode: noiseMode ?? this.noiseMode,
    );
  }

  Map<String, Object?>? get wireguardConfigObject {
    final text = wireguardConfigJson.trim();
    if (text.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  static WarpRuntimePolicy tryParse(Object? value) {
    final map = _readObjectMap(value);
    if (map.isEmpty) {
      return disabled;
    }
    final wireguardConfig = _readWireguardConfig(
      map['wireguard_config'] ??
          map['wireguardConfig'] ??
          map['wireguard-config'],
    );
    final account = _readObjectMap(map['account']);
    final enabled = _readBool(map['enabled']);
    final runtimeReady = _readBool(map['runtime_ready'] ?? map['runtimeReady']);
    return WarpRuntimePolicy(
      enabled: enabled,
      runtimeReady: runtimeReady,
      state: _readState(
        map['state'],
        enabled: enabled,
        runtimeReady: runtimeReady,
      ),
      mode: _readMode(map['mode']),
      transport: WarpRuntimeTransport.values.firstWhere(
        (value) => value.name == map['transport'],
        orElse: () => WarpRuntimeTransport.wireguard),
      source: _readText(map['source'], fallback: 'backend_managed'),
      userConsented: _readBool(map['user_consented'] ?? map['userConsented']),
      id: _readText(map['id']),
      licenseKey: _readText(
        map['license_key'] ?? map['license-key'] ?? map['licenseKey'],
      ),
      wireguardConfigJson: wireguardConfig,
      accountId: _readText(
        account['account-id'] ?? account['account_id'] ?? account['accountId'],
      ),
      accessToken: _readText(
        account['access-token'] ??
            account['access_token'] ??
            account['accessToken'],
      ),
      cleanIp: _readText(map['clean_ip'] ?? map['clean-ip'], fallback: 'auto'),
      cleanPort: _readInt(map['clean_port'] ?? map['clean-port']),
      noise: _readText(map['noise']),
      noiseSize: _readText(map['noise_size'] ?? map['noise-size']),
      noiseDelay: _readText(map['noise_delay'] ?? map['noise-delay']),
      noiseMode:
          _readText(map['noise_mode'] ?? map['noise-mode'], fallback: 'm4'),
    );
  }

  static String _readWireguardConfig(Object? value) {
    if (value is String) {
      return value.trim();
    }
    if (value is Map) {
      return jsonEncode(
        value.map((key, item) => MapEntry(key.toString(), item)),
      );
    }
    return '';
  }

  static Map<String, Object?> _readObjectMap(Object? value) {
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map) {
      return value.map((key, item) => MapEntry(key.toString(), item));
    }
    return const <String, Object?>{};
  }

  static String _readText(Object? value, {String fallback = ''}) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? fallback : text;
  }

  static String _readMode(Object? value) {
    final text = _readText(value, fallback: 'proxy_over_warp');
    return const {'proxy_over_warp', 'warp_over_proxy', 'warp_direct'}
            .contains(text)
        ? text
        : 'proxy_over_warp';
  }

  static String _readState(
    Object? value, {
    required bool enabled,
    required bool runtimeReady,
  }) {
    final text = _readText(value);
    if (runtimeReady) {
      return text.isEmpty ? 'ready' : text;
    }
    if (enabled) {
      return text.isEmpty || text == 'ready'
          ? 'waiting_for_backend_provisioning'
          : text;
    }
    return text.isEmpty || text == 'ready'
        ? 'disabled_until_runtime_proof'
        : text;
  }

  static bool _readBool(Object? value) {
    if (value is bool) {
      return value;
    }
    if (value is num) {
      return value != 0;
    }
    switch (value?.toString().trim().toLowerCase()) {
      case '1':
      case 'true':
      case 'yes':
      case 'ready':
        return true;
      default:
        return false;
    }
  }

  static int _readInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse(value?.toString().trim() ?? '') ?? 0;
  }
}

enum FreeProfileTransition {
  standard,
  softTransitionPending,
  softActive,
  resetPending,
  error,
  unknown,
}

/// Sanitized free-tier access facts returned alongside a managed profile.
///
/// This deliberately retains only stable state/capability fields.  The
/// backend's error code is available for fixed client-side recovery copy, but
/// must never be rendered directly to a consumer.
class FreeProfileAccess {
  const FreeProfileAccess({
    required this.accessState,
    required this.transition,
    required this.activeRole,
    required this.softModeActive,
    required this.provisioningJobId,
    required this.errorCode,
    required this.isConsistent,
  });

  final String accessState;
  final FreeProfileTransition transition;
  final String activeRole;
  final bool softModeActive;
  final int? provisioningJobId;
  final String? errorCode;
  final bool isConsistent;

  bool get isFreeAccess =>
      accessState == 'free_monthly' || accessState == 'free_soft_mode';
  bool get hasKnownAccessState => const <String>{
        'trial_premium',
        'bonus_premium',
        'free_monthly',
        'free_soft_mode',
        'paid_unlimited',
        'expired_or_blocked',
      }.contains(accessState);
  bool get isPending =>
      transition == FreeProfileTransition.softTransitionPending ||
      transition == FreeProfileTransition.resetPending;
  bool get hasRecoverableError =>
      isFreeAccess && transition == FreeProfileTransition.error;
  bool get isConfirmedSoftMode =>
      isConsistent &&
      accessState == 'free_soft_mode' &&
      transition == FreeProfileTransition.softActive &&
      activeRole == 'free_soft' &&
      softModeActive;
  bool get needsConservativePresentation =>
      !hasKnownAccessState ||
      (isFreeAccess &&
          (!isConsistent || transition == FreeProfileTransition.unknown));

  static FreeProfileAccess? tryParse({
    Object? access,
    Object? freeCaps,
  }) {
    final accessMap = _asMap(access);
    final capsMap = _asMap(freeCaps);
    if (accessMap.isEmpty && capsMap.isEmpty) {
      return null;
    }

    final accessState = _text(accessMap['access_state']);
    final accessTransition = _text(accessMap['free_profile_state']);
    final capsTransition = _text(capsMap['transition_state']);
    final accessRole = _text(accessMap['free_profile_active_role']);
    final capsRole = _text(capsMap['active_role']);
    final transitionText =
        capsTransition.isNotEmpty ? capsTransition : accessTransition;
    final activeRole = capsRole.isNotEmpty ? capsRole : accessRole;
    final consistent = (accessTransition.isEmpty ||
            capsTransition.isEmpty ||
            accessTransition == capsTransition) &&
        (accessRole.isEmpty || capsRole.isEmpty || accessRole == capsRole);

    return FreeProfileAccess(
      accessState: accessState,
      transition: _transition(transitionText),
      activeRole: activeRole,
      softModeActive: accessMap['soft_mode_active'] == true,
      provisioningJobId: _integer(
        capsMap['provisioning_job_id'] ?? accessMap['free_profile_job_id'],
      ),
      errorCode: _nullableText(
        capsMap['error_code'] ?? accessMap['free_profile_error_code'],
      ),
      isConsistent: consistent,
    );
  }

  static Map<String, Object?> _asMap(Object? value) {
    if (value is! Map) {
      return const <String, Object?>{};
    }
    return value.map((key, item) => MapEntry(key.toString(), item));
  }

  static String _text(Object? value) =>
      value?.toString().trim().toLowerCase() ?? '';

  static String? _nullableText(Object? value) {
    final text = _text(value);
    return text.isEmpty ? null : text;
  }

  static int? _integer(Object? value) {
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse(value?.toString().trim() ?? '');
  }

  static FreeProfileTransition _transition(String value) => switch (value) {
        'standard' => FreeProfileTransition.standard,
        'soft_transition_pending' =>
          FreeProfileTransition.softTransitionPending,
        'soft_active' => FreeProfileTransition.softActive,
        'reset_pending' => FreeProfileTransition.resetPending,
        'error' => FreeProfileTransition.error,
        _ => FreeProfileTransition.unknown,
      };
}

class ManagedProfilePayload {
  const ManagedProfilePayload({
    required this.profileName,
    required this.configPayload,
    this.source,
    this.tcpFallbackFromRevision = '',
    this.disableMemoryLimit = false,
    this.materializedForRuntime = false,
    this.quickSettingsEligible = false,
    this.lanScopeVersion = 0,
    this.lanSubnets = const [],
    this.killSwitch = true,
    this.coreEgressProbeRequired = true,
    this.routeMode = RouteMode.fullTunnel,
    this.smartConnect,
    this.transportCatalog,
    this.provenNetworkSelectionKey,
    this.resumeProven = false,
    this.outageProbeOnly = false,
    this.accessExpiresAt,
    this.recoveryUntil,
    this.accessNetworkAsn = '',
    this.resolvedNodeCode = '',
    this.warpPolicy = WarpRuntimePolicy.disabled,
    this.freeProfileAccess,
    this.cacheEntryId = '',
    this.catalogAppDigest = '',
    this.catalogAppExpiresAt = '',
    this.catalogAppSigners = const {},
    this.catalogAppLineages = const {},
    this.materialCandidateRef = '',
    this.youtubeBoostOutbounds = const [],
    Map<String, ManagedProfilePayload> candidateMaterials = const {},
  }) : _candidateMaterials = candidateMaterials;

  final String profileName;
  final RuntimeProfileSource? source;

  /// Current server-authorized lab revision eligible for ordinary TCP fallback.
  final String tcpFallbackFromRevision;
  final String configPayload;
  final bool disableMemoryLimit;
  final bool materializedForRuntime;

  /// Android only: set after Flutter confirms first-connect route scope for
  /// this newly resolved manifest. Hosts fail closed when it is omitted.
  final bool quickSettingsEligible;

  /// Set by the final preferences assembler after replacing blanket LAN bypass.
  final int lanScopeVersion;
  final List<String> lanSubnets;
  final bool killSwitch;

  /// Ordinary Android profiles prove their selected outbound after TUN start.
  /// A transport profile using bound proof disables only that live
  /// control-plane-dependent probe while retaining fail-closed routing.
  final bool coreEgressProbeRequired;
  final RouteMode routeMode;
  final SmartConnectProfile? smartConnect;
  final TransportCandidateCatalog? transportCatalog;
  /// Exact material ref from this authenticated response; catalog selection
  /// remains the server's original choice even when another material wins.
  final String materialCandidateRef;
  /// Service-only outbounds. Never eligible as a general transport or reserve.
  final List<Map<String, dynamic>> youtubeBoostOutbounds;
  final Map<String, ManagedProfilePayload> _candidateMaterials;
  Map<String, ManagedProfilePayload> get candidateMaterials =>
      Map.unmodifiable(_candidateMaterials);
  TransportCandidate? get materialCandidate {
    final catalog = transportCatalog;
    if (catalog == null) return null;
    final ref = materialCandidateRef.isEmpty ? catalog.selectedCandidateRef : materialCandidateRef;
    return catalog.candidates.firstWhere((candidate) => candidate.candidateRef == ref);
  }
  final String? provenNetworkSelectionKey;
  final bool resumeProven;
  /// The device must pass a live probe before a foreground start.
  final bool outageProbeOnly;
  final DateTime? accessExpiresAt;
  /// Upper bound for service-initiated activation of this cached material.
  final DateTime? recoveryUntil;
  /// Safe AS label observed while fetching this profile before the tunnel.
  final String accessNetworkAsn;

  /// Exact Smart Connect node materialized into the selector default.
  final String resolvedNodeCode;
  final WarpRuntimePolicy warpPolicy;
  final FreeProfileAccess? freeProfileAccess;

  /// App-local cache transaction identity; never a server revision or proof.
  final String cacheEntryId;

  /// Android catalog-backed app scope, re-observed before this exact stage.
  final String catalogAppDigest;
  final String catalogAppExpiresAt;
  final Map<String, List<String>> catalogAppSigners;
  /// Ordered OS-proven rotation history for those exact package names.
  final Map<String, List<String>> catalogAppLineages;

  ManagedProfilePayload copyWith({
    String? profileName,
    String? configPayload,
    bool? disableMemoryLimit,
    bool? materializedForRuntime,
    bool? quickSettingsEligible,
    int? lanScopeVersion,
    List<String>? lanSubnets,
    bool? killSwitch,
    bool? coreEgressProbeRequired,
    RouteMode? routeMode,
    SmartConnectProfile? smartConnect,
    String? resolvedNodeCode,
    WarpRuntimePolicy? warpPolicy,
    FreeProfileAccess? freeProfileAccess,
    String? catalogAppDigest,
    String? catalogAppExpiresAt,
    Map<String, List<String>>? catalogAppSigners,
    Map<String, List<String>>? catalogAppLineages,
    Map<String, ManagedProfilePayload>? candidateMaterials,
  }) {
    return ManagedProfilePayload(
      profileName: profileName ?? this.profileName,
      source: source,
      tcpFallbackFromRevision: tcpFallbackFromRevision,
      configPayload: configPayload ?? this.configPayload,
      disableMemoryLimit: disableMemoryLimit ?? this.disableMemoryLimit,
      materializedForRuntime:
          materializedForRuntime ?? this.materializedForRuntime,
      quickSettingsEligible:
          quickSettingsEligible ?? this.quickSettingsEligible,
      lanScopeVersion: lanScopeVersion ?? this.lanScopeVersion,
      lanSubnets: lanSubnets ?? this.lanSubnets,
      killSwitch: killSwitch ?? this.killSwitch,
      coreEgressProbeRequired:
          coreEgressProbeRequired ?? this.coreEgressProbeRequired,
      routeMode: routeMode ?? this.routeMode,
      smartConnect: smartConnect ?? this.smartConnect,
      transportCatalog: transportCatalog,
      provenNetworkSelectionKey: provenNetworkSelectionKey,
      resumeProven: resumeProven,
      outageProbeOnly: outageProbeOnly,
      accessExpiresAt: accessExpiresAt,
      recoveryUntil: recoveryUntil,
      accessNetworkAsn: accessNetworkAsn,
      resolvedNodeCode: resolvedNodeCode ?? this.resolvedNodeCode,
      warpPolicy: warpPolicy ?? this.warpPolicy,
      freeProfileAccess: freeProfileAccess ?? this.freeProfileAccess,
      cacheEntryId: cacheEntryId,
      catalogAppDigest: catalogAppDigest ?? this.catalogAppDigest,
      catalogAppExpiresAt: catalogAppExpiresAt ?? this.catalogAppExpiresAt,
      catalogAppSigners: catalogAppSigners ?? this.catalogAppSigners,
      catalogAppLineages: catalogAppLineages ?? this.catalogAppLineages,
      materialCandidateRef: materialCandidateRef,
      youtubeBoostOutbounds: youtubeBoostOutbounds,
      candidateMaterials: candidateMaterials == null
          ? _candidateMaterials : Map.unmodifiable(candidateMaterials),
    );
  }
}

/// In-memory permission for native recovery. It is never a login or a refresh session.
final class RuntimeProfileGrant {
  const RuntimeProfileGrant({required this.capability, required this.until, required this.accessState,
    required this.country, required this.node, required this.clientRelease, required this.coreRelease,
    required this.features});
  final String capability, accessState, country, node, clientRelease, coreRelease, features;
  final DateTime until;
}

/// In-memory alternatives bound to the exact profile running on this device.
abstract interface class RuntimeRecoveryProfiles {
  Future<void> configureRecoveryProfiles(String digest, List<ManagedProfilePayload> profiles, DateTime? primaryUntil);
}

/// Replaces an ordinary profile while the host retains TUN/firewall protection.
/// Failure keeps that protection until a successful retry or explicit disconnect.
abstract interface class RuntimeProtectedHandoff {
  Future<RuntimeSnapshot> replaceManagedProfile(ManagedProfilePayload payload, {
    required bool Function() operationIsCurrent,
    Future<String> Function(String identityInput, RuntimeSnapshot current)? persistRestrictions,
  });
}

abstract interface class RuntimeConnectCancellation {
  String? get activeConnectRequestId;
  String? connectRequestForSnapshot(RuntimeSnapshot snapshot);
  Future<void> cancelConnectRequest(String requestId);
}

/// Confirmation that this exact invocation and its native resources have ended.
/// false/throw retains ownership; a cancellation ACK or idle snapshot is not proof.
abstract interface class RuntimeConnectSettlement {
  String? get boundConnectRequestId;
  Future<bool> cancelAndConfirmConnectStopped(String requestId);
}

/// Reads progress for an admitted invocation that returned before native Start
/// completed. This is owner-bound lifecycle state, never a connectivity proof.
abstract interface class RuntimeConnectProgress {
  Future<RuntimeSnapshot> snapshotForConnectRequest(String requestId);
}

/// Closed negative acknowledgement captured before stopping the exact owner.
class RuntimeBoundConnectFailure implements Exception {
  const RuntimeBoundConnectFailure._(this.failureKind, this.nativePhase,
    this.moduleMatches, this.profileMatches, this.cleanupConfirmed, this.egressProbeObservation);
  final String failureKind;
  final String nativePhase;
  final bool moduleMatches;
  final bool profileMatches;
  final bool? cleanupConfirmed;
  final RuntimeEgressProbeObservation? egressProbeObservation;
  String get operation => 'core_connect';

  static RuntimeBoundConnectFailure? _fromAck(Object error, String requestId, bool current) {
    if (!current || error is! PlatformException || error.code != 'core_identity_connect_failed') return null;
    final details = error.details;
    if (details is! Map ||
        details.length != (details.containsKey('egressProbeObservation') ? 8 : 7) ||
        details['schema'] is! int || details['schema'] != 1 ||
        details['requestId'] != requestId || details['operation'] != 'core_connect' ||
        !const {'artifact_missing', 'artifact_ready', 'connecting', 'busy', 'initialized',
          'config_staged', 'running', 'recovery_required'}.contains(details['nativePhase']) ||
        details['moduleMatches'] is! bool || details['profileMatches'] is! bool ||
        !_nativeFailureKinds.contains(details['failureKind'])) return null;
    final moduleMatches = details['moduleMatches'] as bool;
    final profileMatches = details['profileMatches'] as bool;
    final observation = runtimeEgressProbeObservationFromWire(details['egressProbeObservation']);
    if (details.containsKey('egressProbeObservation') &&
        (observation == null || !moduleMatches || !profileMatches ||
         !(details['failureKind'] as String).startsWith('core_egress_'))) return null;
    return RuntimeBoundConnectFailure._(moduleMatches && profileMatches ? details['failureKind'] as String : 'runtime_failure',
      details['nativePhase'] as String, moduleMatches, profileMatches, null, observation);
  }

  // Existing Windows service_client IsKnownFailure categories; no upstream text.
  static const _nativeFailureKinds = {
    'core_not_initialized', 'core_missing', 'runtime_directory_failed', 'core_load_failed', 'core_abi_incompatible',
    'core_capabilities_incompatible', 'local_dpi_withdraw_failed', 'local_dpi_catalog_expired', 'local_dpi_owner_changed',
    'telegram_ws_withdraw_failed', 'runtime_path_invalid', 'core_setup_failed', 'profile_request_invalid',
    'profile_payload_invalid', 'profile_write_failed', 'profile_security_failed', 'runtime_running', 'profile_not_staged',
    'profile_identity_failed', 'profile_identity_mismatch', 'core_identity_mismatch', 'connect_deadline', 'core_start_failed',
    'core_egress_probe_failed', 'core_egress_probe_unavailable', 'core_smart_access_lease_expired',
    'protected_handoff_unavailable', 'transition_guard_failed', 'transition_guard_active', 'core_egress_dns_failed',
    'core_egress_connect_failed', 'core_egress_tls_failed', 'core_egress_tls_timeout', 'core_egress_response_timeout',
    'core_egress_timeout', 'deadline_exceeded', 'operation_cancelled', 'network_context_unavailable', 'connect_owner_changed', 'runtime_busy', 'core_stop_failed',
    'recovery_unavailable', 'recovery_journal_invalid', 'recovery_required', 'recovery_generation_failed',
    'recovery_stage_invalid', 'recovery_write_failed', 'recovery_core_stop_failed', 'recovery_network_unavailable',
    'recovery_network_capture_failed', 'recovery_network_snapshot_invalid', 'recovery_network_snapshot_too_large',
    'recovery_network_owner_ambiguous', 'recovery_network_owner_missing', 'recovery_network_restore_failed', 'runtime_failure',
  };

  RuntimeBoundConnectFailure _settled(bool confirmed) =>
    RuntimeBoundConnectFailure._(failureKind, nativePhase, moduleMatches, profileMatches, confirmed, egressProbeObservation);

  @override
  String toString() => '$operation: $failureKind; phase=$nativePhase; module=$moduleMatches; profile=$profileMatches'
    '${cleanupConfirmed == false ? '; cleanup=core_identity_connect_cancel_unconfirmed' : ''}';
}

/// Explicit native admission for the selector's exact Core and staged profile.
/// A returned snapshot acknowledges this request, not tunnel health or proof.
abstract interface class RuntimeCoreIdentityConnect {
  /// Publish the exact owner before any clock/channel/socket await or dispatch.
  /// If publication never occurs, this invocation acquired no native resources.
  Future<RuntimeSnapshot> connectWithCoreIdentity({
    required String expectedCoreModuleSha256,
    required String expectedProfileDigest,
    String? expectedNetworkContextRef,
    required RuntimeBootClockSnapshot budgetStartedAt,
    required Duration budget,
    required void Function(String requestId) onRequestCreated,
  });
}

/// Native transfer of one proven running request from the startup watchdog to
/// its already-loaded Core lease gate. The host checks exact request/profile/
/// lease ownership and returns a fresh snapshot with proof pending cleared.
/// A failed or uncertain receipt leaves startup ownership in force.
abstract interface class RuntimeTransportLeaseHandoff {
  Future<RuntimeSnapshot> promoteBoundTransportLease({
    required String requestId,
    required String profileDigest,
    required String endpointLeaseRef,
    required DateTime issuedAt,
    required DateTime newFlowsUntil,
    required DateTime activeFlowsUntil,
  });
}

/// Exact revocation of a previously promoted ordinary ATS endpoint lease.
/// An uncertain result must leave the caller in an unverified state.
abstract interface class RuntimeTransportLeaseRevocation {
  Future<RuntimeSnapshot> revokeBoundTransportLease({
    required String requestId,
    required String profileDigest,
    required String endpointLeaseRef,
    required bool terminateActive,
  });
}

String _transportLeaseUtc(DateTime value) {
  final utc = value.toUtc();
  String two(int part) => part.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}T'
      '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}Z';
}

/// Binds the final host input after Core materialization/rule-set bundling.
/// identityInput is private profile material and must never be logged or saved.
abstract interface class RuntimeCoreIdentityStage {
  Future<RuntimeSnapshot> stageWithCoreIdentity(ManagedProfilePayload payload, {
    required String expectedCoreModuleSha256,
    required Future<String> Function(String identityInput, RuntimeSnapshot current) bindIdentity,
    required bool Function() operationIsCurrent,
    Future<String> Function(String identityInput, RuntimeSnapshot current)? persistRestrictions,
  });
}

void _requireIdentityStageOwner(RuntimeSnapshot snapshot, String expectedCoreModuleSha256,
    bool Function() operationIsCurrent) {
  if (!operationIsCurrent()) throw StateError('core_identity_stage_superseded');
  if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedCoreModuleSha256) ||
      snapshot.coreModuleSha256 != expectedCoreModuleSha256) {
    throw StateError('core_identity_mismatch');
  }
  if (snapshot.connectionPending ||
      !const {RuntimePhase.initialized, RuntimePhase.configStaged}.contains(snapshot.phase)) {
    throw StateError('core_identity_stage_busy');
  }
}

/// Host elapsed time includes suspend and is bound to one OS boot. These local
/// identifiers must not enter diagnostics, telemetry or API requests.
class RuntimeBootClockSnapshot {
  const RuntimeBootClockSnapshot._(this.bootRef, this.elapsedMilliseconds);
  final String bootRef;
  final int elapsedMilliseconds;
  static const quantumMilliseconds = 1;

  factory RuntimeBootClockSnapshot.fromWire(Object? input, HostPlatform platform) {
    if (input is! Map || input.length != 4 || input['schema'] is! int || input['schema'] != 1 ||
        input['quantum_ms'] is! int || input['quantum_ms'] != quantumMilliseconds || input['elapsed_ms'] is! int ||
        (input['elapsed_ms'] as int) < 0 || (input['elapsed_ms'] as int) > 9007199254740991 ||
        input['boot_ref'] is! String) {
      throw StateError('runtime_clock_invalid');
    }
    final pattern = switch (platform) {
      HostPlatform.android => r'^android:[0-9]{1,10}$',
      HostPlatform.windows => r'^windows:[a-f0-9]{32}$',
      HostPlatform.linux => r'^linux:[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
      HostPlatform.ios => r'^ios:[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
      HostPlatform.macos => r'^macos:[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
    };
    if (!RegExp(pattern).hasMatch(input['boot_ref'] as String)) {
      throw StateError('runtime_clock_invalid');
    }
    return RuntimeBootClockSnapshot._(input['boot_ref'] as String, input['elapsed_ms'] as int);
  }
}

abstract interface class RuntimeBootClock {
  Future<RuntimeBootClockSnapshot> readBootClock();
}

/// Process-local opaque network identity. Never persist, log or send to an API.
abstract interface class RuntimeTransportNetworkContext {
  Future<String> readTransportNetworkContext();
}

abstract interface class RuntimeCatalogControl {
  Future<bool> revokeRoutingCatalog({required String profileDigest});
  Future<bool> revokeRoutingCatalogService({required String profileDigest, required String serviceId});
  Future<bool> revokeSmartAccessPolicy({required String profileDigest, required bool terminateActive});
}

abstract interface class RuntimeSmartAccessControl {
  /// Persist restriction identities before native stage can enable profile reuse.
  /// The callback receives the exact private identity input; never log/store it.
  Future<RuntimeSnapshot> stageSmartAccessProfile(ManagedProfilePayload payload, {
    required Future<String> Function(String identityInput, RuntimeSnapshot current) persistRestrictions,
    required bool Function() operationIsCurrent,
  });
  Future<bool> revokeSmartAccessLease({required String profileDigest,
    required String leaseId, required bool terminateActive});
}

class RuntimeSmartAccessReadinessStage {
  const RuntimeSmartAccessReadinessStage({required this.stage, required this.result,
    required this.observedAtMs, required this.durationMs, this.reason});
  final String stage;
  final String result;
  final int observedAtMs;
  final int durationMs;
  final String? reason;
}

class RuntimeSmartAccessReadiness {
  RuntimeSmartAccessReadiness({required this.probeId, required this.leaseId,
    required this.startedAtMs, required this.completedAtMs, required this.status,
    required List<RuntimeSmartAccessReadinessStage> stages, required this.fallbackGuardClosed})
      : stages = List.unmodifiable(stages);
  final int probeId;
  final String leaseId;
  final int startedAtMs;
  final int? completedAtMs;
  final String status;
  final List<RuntimeSmartAccessReadinessStage> stages;
  final bool fallbackGuardClosed;

  /// Three native observations from one completed probe. This does not verify
  /// the browser feature, QA permit, current profile or absence of fallback.
  bool get hasCompletedStagePasses => status == 'pass' && completedAtMs != null &&
      stages.length == 3 && stages[0].stage == 'resolver' && stages[1].stage == 'dns' &&
      stages[2].stage == 'tls' && stages.every((stage) => stage.result == 'pass');

  static RuntimeSmartAccessReadiness? fromWire(Object? value) {
    if (value == null) return null;
    Never invalid() => throw StateError('smart_access_lease_read_unconfirmed');
    const fields = {'probe_id', 'lease_id', 'started_at_ms', 'completed_at_ms',
      'status', 'stages', 'fallback_guard_closed'};
    if (value is! Map<String, dynamic> || value.length != fields.length ||
        value.keys.any((key) => !fields.contains(key)) ||
        value['probe_id'] is! int || (value['probe_id'] as int) < 1 ||
        value['lease_id'] is! String ||
        (value['lease_id'] != '' && !RegExp(r'^[a-f0-9]{32}$').hasMatch(value['lease_id'] as String)) ||
        value['started_at_ms'] is! int || (value['started_at_ms'] as int) < 0 ||
        !const {'pending', 'pass', 'failure'}.contains(value['status']) ||
        value['stages'] is! List || (value['stages'] as List).length > 3 ||
        value['fallback_guard_closed'] is! bool) invalid();
    final startedAt = value['started_at_ms'] as int;
    final completedAt = value['completed_at_ms'];
    final status = value['status'] as String;
    if (status == 'pending' ? completedAt != null :
        (completedAt is! int || completedAt < startedAt)) invalid();
    const stageNames = ['resolver', 'dns', 'tls'];
    const stageFields = {'stage', 'result', 'observed_at_ms', 'duration_ms', 'reason'};
    const reasons = {'dns_lookup', 'udp_timeout', 'tls_timeout', 'response_timeout',
      'doh_dial', 'doh_tls', 'doh_http_exchange', 'doh_http_status'};
    final stages = <RuntimeSmartAccessReadinessStage>[];
    var previousStage = -1;
    var previousObservedAt = startedAt;
    for (final row in value['stages'] as List) {
      if (row is! Map<String, dynamic> || (row.length != 4 && row.length != 5) ||
          row.keys.any((key) => !stageFields.contains(key)) || row['stage'] is! String ||
          !const {'pass', 'failure'}.contains(row['result']) ||
          row['observed_at_ms'] is! int || (row['observed_at_ms'] as int) < previousObservedAt ||
          (completedAt is int && (row['observed_at_ms'] as int) > completedAt) ||
          row['duration_ms'] is! int || (row['duration_ms'] as int) < 0 ||
          (row.containsKey('reason') && (!reasons.contains(row['reason']) || row['result'] == 'pass'))) invalid();
      final index = stageNames.indexOf(row['stage'] as String);
      if (index <= previousStage) invalid();
      previousStage = index;
      previousObservedAt = row['observed_at_ms'] as int;
      stages.add(RuntimeSmartAccessReadinessStage(stage: row['stage'] as String,
        result: row['result'] as String, observedAtMs: previousObservedAt,
        durationMs: row['duration_ms'] as int, reason: row['reason'] as String?));
    }
    final readiness = RuntimeSmartAccessReadiness(probeId: value['probe_id'] as int,
      leaseId: value['lease_id'] as String, startedAtMs: startedAt, completedAtMs: completedAt as int?,
      status: status, stages: stages, fallbackGuardClosed: value['fallback_guard_closed'] as bool);
    if ((status == 'pass' && (!readiness.hasCompletedStagePasses || readiness.leaseId.isEmpty ||
          readiness.fallbackGuardClosed)) ||
        (status == 'pending' && stages.any((stage) => stage.result == 'failure'))) invalid();
    return readiness;
  }
}

class RuntimeSmartAccessSelection {
  const RuntimeSmartAccessSelection({required this.leaseId, required this.selectionIndex,
    required this.state, required this.available, this.readiness});
  final String leaseId;
  final int selectionIndex;
  final String state;
  final bool available;
  final RuntimeSmartAccessReadiness? readiness;
}

class RuntimeSmartAccessLeaseState {
  const RuntimeSmartAccessLeaseState({required this.profileDigest, required this.leaseIds,
    required this.selections});
  final String profileDigest;
  final Set<String> leaseIds;
  final Map<String, RuntimeSmartAccessSelection> selections;
}

abstract interface class RuntimeBoundSmartAccessControl {
  /// Configures only the still-running invocation; an identical successor's
  /// profile digest is insufficient. An ambiguous IPC failure requires exact
  /// connection settlement before relinquishing its native owner.
  Future<bool> configureBoundSmartAccessRuntimeControl({required String requestId,
    required String profileDigest, required String configJson});
}

abstract interface class RuntimeSmartAccessBackgroundControl {
  /// Memory-only restriction capability. Hosts invalidate reusable profiles
  /// before enabling the worker; never log or persist the JSON command.
  Future<bool> configureSmartAccessRuntimeControl({required String profileDigest, required String configJson});
  Future<bool> configureSmartAccessRenewal({required String profileDigest, required String configJson});
  Future<String> readSmartAccessRestrictions();
  Future<RuntimeSmartAccessLeaseState> readSmartAccessLeases(String profileDigest);
  Future<bool> acknowledgeSmartAccessRestrictions(String snapshotSha256);
}

abstract interface class RuntimeSmartAccessRenewalControl {
  /// Caller verifies unchanged grant scope and retains both restriction
  /// identities before dispatch. The host fences the actual running profile.
  Future<bool> renewSmartAccessLease({required String profileDigest,
    required String expectedLeaseId, required String nextLeaseId,
    required String issuedAt, required String newFlowsUntil, required String activeFlowsUntil});
}

abstract interface class PokrovRuntimeEngine {
  Future<RuntimeSnapshot> snapshot();

  Future<RuntimeSnapshot> initialize();

  Future<RuntimeSnapshot> stageManagedProfile(
    ManagedProfilePayload payload,
  );

  /// Removes a reusable host profile after a user changes profile-owned
  /// preferences. It must not interrupt an already running tunnel.
  Future<RuntimeSnapshot> invalidateManagedProfile();

  Future<RuntimeSnapshot> connect();

  Future<RuntimeSnapshot> disconnect();

  Future<WarpApplyResult> applyWarp({required bool enabled});

  Future<RuntimeLiveStats> liveStats();

  Future<RuntimePushToken> pushToken();
}

PokrovRuntimeEngine createRuntimeEngine({
  required HostPlatform hostPlatform,
  String? assetRootOverride,
}) {
  switch (hostPlatform) {
    case HostPlatform.windows:
      return MobileArtifactRuntimeEngine(
        hostPlatform: hostPlatform,
        assetRootOverride: assetRootOverride,
        runtimeLane: RuntimeLane.windowsService,
      );
    case HostPlatform.macos:
      return DesktopRuntimeEngine(
        hostPlatform: hostPlatform,
        assetRootOverride: assetRootOverride,
      );
    case HostPlatform.linux:
      return LinuxDaemonRuntimeEngine();
    case HostPlatform.android:
    case HostPlatform.ios:
      return MobileArtifactRuntimeEngine(
        hostPlatform: hostPlatform,
        assetRootOverride: assetRootOverride,
      );
  }
}

class _DesktopProbeFailure {
  const _DesktopProbeFailure({
    required this.kind,
    required this.message,
  });

  final String kind;
  final String message;
}

class DesktopRuntimeEngine implements PokrovRuntimeEngine, RuntimeBootClock {
  DesktopRuntimeEngine({
    required this.hostPlatform,
    this.assetRootOverride,
    Future<String?> Function()? connectivityProbe,
    Future<String?> Function()? mixedProxyProbe,
    Future<String?> Function()? systemTunnelProbe,
    Future<bool> Function()? competingVpnProbe,
    DesktopRuntimeBindings Function(String libraryPath)? bindingsLoader,
  })  : _connectivityProbe = connectivityProbe,
        _mixedProxyProbe = mixedProxyProbe,
        _systemTunnelProbe = systemTunnelProbe,
        _competingVpnProbe = competingVpnProbe,
        _bindingsLoader = bindingsLoader ?? _PokrovCoreBindingsLoader.load;

  final HostPlatform hostPlatform;
  final String? assetRootOverride;
  final Future<String?> Function()? _connectivityProbe;
  final Future<String?> Function()? _mixedProxyProbe;
  final Future<String?> Function()? _systemTunnelProbe;
  final Future<bool> Function()? _competingVpnProbe;
  final DesktopRuntimeBindings Function(String libraryPath) _bindingsLoader;

  @override
  Future<RuntimeBootClockSnapshot> readBootClock() async {
    if (hostPlatform != HostPlatform.macos) {
      throw StateError('runtime_clock_unavailable');
    }
    final value = await const MethodChannel('space.pokrov/runtime_engine')
        .invokeMethod<Object?>('runtimeEngine.clockSnapshot');
    return RuntimeBootClockSnapshot.fromWire(value, hostPlatform);
  }

  _RuntimeDirectories? _directories;
  DesktopRuntimeBindings? _bindings;
  ReceivePort? _statusPort;
  _ResolvedArtifacts? _artifacts;
  ManagedProfilePayload? _stagedPayload;
  String? _stagedConfigPath;
  DateTime? _runningSince;
  String? _lastFailureKind;
  bool _desktopVerificationPassed = false;
  RuntimePhase _phase = RuntimePhase.artifactMissing;
  String _message = _missingArtifactMessage;
  static const _runtimeJournalFileName = 'pokrov-runtime-events.jsonl';
  static const _runtimeJournalMaxBytes = 128 * 1024;
  static const _runtimeJournalRetainedLines = 300;
  static const defaultCoreTag = 'v1.1.0';
  static const _missingArtifactMessage =
      'Модуль подключения не найден. Обнови приложение или напиши в поддержку.';

  @override
  Future<RuntimeSnapshot> snapshot() async {
    final artifacts = _artifacts ?? await _resolveArtifacts();
    _artifacts = artifacts;

    if (artifacts.coreBinary == null) {
      _phase = RuntimePhase.artifactMissing;
      _message = _missingArtifactMessage;
      return _buildSnapshot(
        artifacts: artifacts,
        phase: RuntimePhase.artifactMissing,
        canInitialize: false,
        canConnect: false,
      );
    }

    final phase = _phase == RuntimePhase.artifactMissing
        ? RuntimePhase.artifactReady
        : _phase;
    _phase = phase;
    if (_lastFailureKind == null) {
      _message = switch (phase) {
        RuntimePhase.artifactReady =>
          'Ядро готово. Подключение запустится, когда приложение запросит старт.',
        RuntimePhase.initialized =>
          'Подготовка завершена. Осталось получить профиль доступа.',
        RuntimePhase.configStaged =>
          'Профиль доступа готов. Можно подключаться.',
        RuntimePhase.running => 'POKROV подключен с текущим профилем доступа.',
        RuntimePhase.artifactMissing => _missingArtifactMessage,
      };
    }

    return _buildSnapshot(
      artifacts: artifacts,
      phase: phase,
      canInitialize: true,
      canConnect: phase.index >= RuntimePhase.configStaged.index,
    );
  }

  @override
  Future<RuntimeSnapshot> initialize() async {
    final artifacts = _artifacts ?? await _resolveArtifacts();
    _artifacts = artifacts;
    if (artifacts.coreBinary == null) {
      _phase = RuntimePhase.artifactMissing;
      _message = _missingArtifactMessage;
      return _buildSnapshot(
        artifacts: artifacts,
        phase: RuntimePhase.artifactMissing,
        canInitialize: false,
        canConnect: false,
      );
    }

    try {
      final directories = _directories ?? await _resolveDirectories();
      _directories = directories;
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.initialization,
        outcome: 'started',
      );
      _statusPort ??= ReceivePort('pokrov runtime status');
      _bindings ??= _bindingsLoader(artifacts.coreBinary!.path);
      final error = _bindings!.setup(
        baseDir: directories.baseDir.path,
        workingDir: directories.workingDir.path,
        tempDir: directories.tempDir.path,
        statusPort: _statusPort!.sendPort.nativePort,
        debug: false,
      );
      if (error.isNotEmpty) {
        _phase = RuntimePhase.artifactReady;
        _lastFailureKind = 'runtime_initialization_failed';
        _message = 'Не удалось подготовить подключение.';
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.initialization,
          outcome: 'failed',
          failureKind: _lastFailureKind,
        );
        return _snapshotPreservingCurrentMessage(
          phase: _phase,
          canInitialize: true,
          canConnect: false,
        );
      } else {
        _phase = RuntimePhase.initialized;
        _lastFailureKind = null;
        _message = 'Подготовка подключения завершена.';
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.initialization,
          outcome: 'ready',
        );
      }
    } catch (_) {
      _phase = RuntimePhase.artifactReady;
      _lastFailureKind = 'runtime_initialization_failed';
      _message = 'Не удалось загрузить модуль подключения.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.initialization,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: false,
      );
    }

    return snapshot();
  }

  @override
  Future<RuntimeSnapshot> stageManagedProfile(
    ManagedProfilePayload payload,
  ) async {
    _desktopVerificationPassed = false;
    final before = await initialize();
    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.profile,
      outcome: 'started',
    );
    if (!before.canInitialize || _bindings == null || _directories == null) {
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.profile,
        outcome: 'blocked',
        failureKind: _lastFailureKind,
      );
      return before;
    }

    if (!payload.materializedForRuntime) {
      _phase = RuntimePhase.initialized;
      _lastFailureKind = 'profile_staging_failed';
      _message =
          'Не удалось прочитать настройки подключения. Обнови приложение или профиль доступа.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.profile,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: false,
      );
    }

    final finalPath = p.join(
      _directories!.configDir.path,
      'managed-profile.json',
    );
    try {
      var configPayload = _materializePokrovCoreConfig(
        payload.configPayload,
        payload.warpPolicy,
        pinWindowsTun: hostPlatform == HostPlatform.windows,
      );
      configPayload = await _remapBusyDesktopLoopbackPorts(configPayload);
      await File(finalPath).writeAsString(configPayload, flush: true);
    } on Object catch (_) {
      _phase = RuntimePhase.initialized;
      _lastFailureKind = 'profile_staging_failed';
      _message = 'Профиль доступа не прошел проверку.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.profile,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: false,
      );
    }

    final secureError = _bindings!.secureFile(finalPath);
    if (secureError.isNotEmpty) {
      _phase = RuntimePhase.initialized;
      _lastFailureKind = 'profile_staging_failed';
      _message = 'POKROV не смог защитить файл профиля.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.profile,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: false,
      );
    }

    _stagedPayload = payload;
    _stagedConfigPath = finalPath;
    _phase = RuntimePhase.configStaged;
    _lastFailureKind = null;
    _message = 'Настройки POKROV готовы.';
    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.profile,
      outcome: 'ready',
    );
    return snapshot();
  }

  @override
  Future<RuntimeSnapshot> invalidateManagedProfile() => snapshot();

  @override
  Future<RuntimeSnapshot> connect() async {
    _desktopVerificationPassed = false;
    final before = await snapshot();
    if (!before.canConnect || _bindings == null || _stagedPayload == null) {
      _message = 'Подключение ещё не подготовлено. Попробуй ещё раз.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.tun,
        outcome: 'blocked',
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: before.canInitialize,
        canConnect: before.canConnect,
      );
    }

    if (!await _stagedUsesWindowsSystemProxy() &&
        await _hasCompetingWindowsVpn()) {
      _phase = RuntimePhase.configStaged;
      _lastFailureKind = 'desktop_competing_vpn_active';
      _message = _publicRuntimeMessage(
        phase: _phase,
        failureKind: _lastFailureKind,
      );
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.routes,
        outcome: 'blocked',
        failureKind: _lastFailureKind,
        probe: RuntimeLifecycleProbe.competingVpn,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: true,
      );
    }

    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.coreStart,
      outcome: 'started',
    );
    final error = _bindings!.start(
      configPath: _stagedConfigPath!,
      disableMemoryLimit: _stagedPayload!.disableMemoryLimit,
    );
    if (error.isNotEmpty) {
      _phase = RuntimePhase.configStaged;
      _lastFailureKind = _desktopStartFailureKind(error);
      _message = _publicRuntimeMessage(
        phase: _phase,
        failureKind: _lastFailureKind,
      );
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.coreStart,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: true,
      );
    }

    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.coreStart,
      outcome: 'ready',
    );
    final probeFailure = await _verifyStartedRuntime();
    if (probeFailure != null) {
      _bindings!.stop();
      _phase = RuntimePhase.configStaged;
      _lastFailureKind = probeFailure.kind;
      _message = probeFailure.message;
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.tun,
        outcome: 'failed',
        failureKind: _lastFailureKind,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: true,
        canConnect: true,
      );
    }

    _phase = RuntimePhase.running;
    _lastFailureKind = null;
    _desktopVerificationPassed = true;
    _runningSince ??= DateTime.now().toUtc();
    _message = 'POKROV включен.';
    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.tun,
      outcome: 'running',
    );
    return snapshot();
  }

  Future<_DesktopProbeFailure?> _verifyStartedRuntime() async {
    final injectedProbe = _connectivityProbe;
    if (injectedProbe != null) {
      final error = await injectedProbe();
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.egress,
        outcome: error == null ? 'passed' : 'failed',
        failureKind: error == null ? null : 'core_egress_probe_failed',
        attempt: 1,
        probe: RuntimeLifecycleProbe.injected,
      );
      if (error == null) {
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.dns,
          outcome: 'passed',
          attempt: 1,
          probe: RuntimeLifecycleProbe.injected,
        );
      }
      return error == null
          ? null
          : const _DesktopProbeFailure(
              kind: 'core_egress_probe_failed',
              message: 'POKROV запустил модуль, но трафик не проходит.',
            );
    }
    final mixedProxyPort = await _stagedMixedProxyPort();
    final attempts = hostPlatform == HostPlatform.windows ||
            _stagedPayload?.warpPolicy.canEnableRuntime == true
        ? 3
        : 1;
    String? lastError;
    if (mixedProxyPort != null || _mixedProxyProbe != null) {
      for (var attempt = 0; attempt < attempts; attempt += 1) {
        if (attempt > 0) {
          await _appendRuntimeEvent(
            event: RuntimeLifecycleEventType.recovery,
            outcome: 'retrying',
            attempt: attempt + 1,
            probe: RuntimeLifecycleProbe.mixedProxy,
          );
        }
        await Future<void>.delayed(
          Duration(milliseconds: attempt == 0 ? 900 : 1500),
        );
        lastError = await (_mixedProxyProbe?.call() ??
            _probeHttp(
              proxyPort: mixedProxyPort,
              timeout: const Duration(seconds: 6),
            ));
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.egress,
          outcome: lastError == null ? 'passed' : 'failed',
          failureKind: lastError == null ? null : 'core_egress_probe_failed',
          attempt: attempt + 1,
          probe: RuntimeLifecycleProbe.mixedProxy,
        );
        if (lastError == null) {
          await _appendRuntimeEvent(
            event: RuntimeLifecycleEventType.dns,
            outcome: 'passed',
            attempt: attempt + 1,
            probe: RuntimeLifecycleProbe.mixedProxy,
          );
          break;
        }
      }
      if (lastError != null) {
        return const _DesktopProbeFailure(
          kind: 'core_egress_probe_failed',
          message: 'POKROV запустил модуль, но трафик не проходит.',
        );
      }
    }

    if (hostPlatform != HostPlatform.windows) {
      return null;
    }
    if (await _stagedUsesWindowsSystemProxy()) {
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.routes,
        outcome: 'ready',
        probe: RuntimeLifecycleProbe.windowsSystemProxy,
      );
      return null;
    }
    for (var attempt = 0; attempt < attempts; attempt += 1) {
      if (attempt > 0) {
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.recovery,
          outcome: 'retrying',
          attempt: attempt + 1,
          probe: RuntimeLifecycleProbe.windowsTun,
        );
      }
      await Future<void>.delayed(
        Duration(milliseconds: attempt == 0 ? 750 : 1500),
      );
      lastError = await (_systemTunnelProbe?.call() ??
          _probeHttp(
            proxyPort: null,
            timeout: const Duration(seconds: 6),
            forceDirect: true,
          ));
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.egress,
        outcome: lastError == null ? 'passed' : 'failed',
        failureKind:
            lastError == null ? null : 'desktop_tun_egress_probe_failed',
        attempt: attempt + 1,
        probe: RuntimeLifecycleProbe.windowsTun,
      );
      if (lastError == null) {
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.routes,
          outcome: 'passed',
          attempt: attempt + 1,
          probe: RuntimeLifecycleProbe.windowsTun,
        );
        await _appendRuntimeEvent(
          event: RuntimeLifecycleEventType.dns,
          outcome: 'passed',
          attempt: attempt + 1,
          probe: RuntimeLifecycleProbe.windowsTun,
        );
        return null;
      }
    }
    return const _DesktopProbeFailure(
      kind: 'desktop_tun_egress_probe_failed',
      message:
          'Соединение запущено, но Windows не пропускает через него данные. POKROV отключил его, чтобы сохранить доступ к сети.',
    );
  }

  Future<bool> _hasCompetingWindowsVpn() async {
    if (hostPlatform != HostPlatform.windows) {
      return false;
    }
    final injected = _competingVpnProbe;
    if (injected == null) {
      return false;
    }
    return injected();
  }

  Future<String?> _probeHttp({
    required int? proxyPort,
    required Duration timeout,
    bool forceDirect = false,
  }) async {
    final client = HttpClient();
    client.connectionTimeout = timeout;
    if (proxyPort != null) {
      client.findProxy = (uri) => 'PROXY 127.0.0.1:$proxyPort';
    } else if (forceDirect) {
      client.findProxy = (uri) => 'DIRECT';
    }
    try {
      final request = await client
          .getUrl(Uri.parse(
            'https://api.pokrov.space/api/public/authenticated-egress-probe',
          ))
          .timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      await response.drain<void>().timeout(timeout);
      if (response.statusCode == HttpStatus.noContent &&
          response.headers.value('x-pokrov-egress-probe') ==
              'pokrov-authenticated-egress-v1') {
        return null;
      }
      return 'проверка соединения вернула HTTP ${response.statusCode}';
    } on Object catch (_) {
      return 'Проверка соединения не прошла.';
    } finally {
      client.close(force: true);
    }
  }

  Future<int?> _stagedMixedProxyPort() async {
    final configPath = _stagedConfigPath;
    if (configPath == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(await File(configPath).readAsString());
      if (decoded is! Map || decoded['inbounds'] is! List) {
        return null;
      }
      for (final inbound in decoded['inbounds'] as List<dynamic>) {
        if (inbound is! Map || inbound['type'] != 'mixed') {
          continue;
        }
        final listen = inbound['listen']?.toString().trim().toLowerCase();
        if (listen != '127.0.0.1' && listen != 'localhost' && listen != '::1') {
          continue;
        }
        final port = inbound['listen_port'];
        if (port is int && port > 0 && port <= 65535) {
          return port;
        }
      }
    } on Object {
      return null;
    }
    return null;
  }

  Future<bool> _stagedUsesWindowsSystemProxy() async {
    final configPath = _stagedConfigPath;
    if (configPath == null) {
      return false;
    }
    try {
      final decoded = jsonDecode(await File(configPath).readAsString());
      if (decoded is! Map || decoded['inbounds'] is! List) {
        return false;
      }
      var hasTun = false;
      var hasOwnedSystemProxy = false;
      for (final inbound in decoded['inbounds'] as List<dynamic>) {
        if (inbound is! Map) {
          continue;
        }
        final type = inbound['type']?.toString().trim().toLowerCase();
        if (type == 'tun') {
          hasTun = true;
          continue;
        }
        if (type != 'mixed' || inbound['set_system_proxy'] != true) {
          continue;
        }
        final listen = inbound['listen']?.toString().trim().toLowerCase();
        if (listen == '127.0.0.1' || listen == 'localhost' || listen == '::1') {
          hasOwnedSystemProxy = true;
        }
      }
      return !hasTun && hasOwnedSystemProxy;
    } on Object {
      return false;
    }
  }

  Future<void> _appendRuntimeEvent({
    required RuntimeLifecycleEventType event,
    required String outcome,
    String? failureKind,
    int? attempt,
    RuntimeLifecycleProbe? probe,
    RuntimeStopReason? stopReason,
  }) async {
    final directories = _directories;
    if (directories == null) {
      return;
    }
    try {
      final file = File(
        p.join(directories.workingDir.path, _runtimeJournalFileName),
      );
      final entry = <String, Object?>{
        'at': DateTime.now().toUtc().toIso8601String(),
        'platform': hostPlatform.name,
        'event': event.wireName,
        'outcome': outcome,
        'phase': _phase.name,
        if (probe != null) 'probe': probe.wireName,
        if (attempt != null) 'attempt': attempt,
        if (failureKind != null && failureKind.isNotEmpty)
          'failure_kind': failureKind,
        if (stopReason != null) 'stop_reason': stopReason.wireName,
      };
      await file.writeAsString(
        '${jsonEncode(entry)}\n',
        mode: FileMode.append,
        flush: true,
      );
      if (await file.length() <= _runtimeJournalMaxBytes) {
        return;
      }
      final lines = await file.readAsLines();
      final retained = lines.length <= _runtimeJournalRetainedLines
          ? lines
          : lines.sublist(lines.length - _runtimeJournalRetainedLines);
      await file.writeAsString(
        '${retained.join('\n')}\n',
        flush: true,
      );
    } on Object {
      // Diagnostics are best-effort and must never block a connection.
    }
  }

  @override
  Future<RuntimeSnapshot> disconnect() async {
    final artifacts = _artifacts ?? await _resolveArtifacts();
    _artifacts = artifacts;
    if (_bindings == null) {
      return snapshot();
    }

    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.stop,
      outcome: 'started',
      stopReason: RuntimeStopReason.requested,
    );
    final error = _bindings!.stop();
    if (error.isNotEmpty) {
      _lastFailureKind = 'runtime_stop_failed';
      _message = 'POKROV не смог отключиться.';
      await _appendRuntimeEvent(
        event: RuntimeLifecycleEventType.stop,
        outcome: 'failed',
        failureKind: _lastFailureKind,
        stopReason: RuntimeStopReason.coreRejected,
      );
      return _snapshotPreservingCurrentMessage(
        phase: _phase,
        canInitialize: artifacts.coreBinary != null,
        canConnect: _phase.index >= RuntimePhase.configStaged.index,
      );
    }

    _phase = _stagedConfigPath == null
        ? RuntimePhase.initialized
        : RuntimePhase.configStaged;
    _runningSince = null;
    _lastFailureKind = null;
    _desktopVerificationPassed = false;
    _message = 'POKROV отключен.';
    await _appendRuntimeEvent(
      event: RuntimeLifecycleEventType.stop,
      outcome: 'stopped',
      stopReason: RuntimeStopReason.completed,
    );
    return _snapshotPreservingCurrentMessage(
      phase: _phase,
      canInitialize: artifacts.coreBinary != null,
      canConnect: _stagedConfigPath != null,
    );
  }

  @override
  Future<WarpApplyResult> applyWarp({required bool enabled}) async {
    final staged = _stagedPayload;
    if (staged == null || _bindings == null) {
      return const WarpApplyResult.notApplied(reason: 'no_staged_profile');
    }
    final basePolicy = staged.warpPolicy.canOfferRuntime
        ? staged.warpPolicy
        : WarpRuntimePolicy.clientLocalDefault;
    final nextPolicy = basePolicy
        .withClientLocalDefaults()
        .withUserConsent(enabled)
        .copyWith(state: enabled ? 'consented' : 'revoked');
    final nextPayload = staged.copyWith(warpPolicy: nextPolicy);
    final configPath = _stagedConfigPath;
    if (configPath == null) {
      return const WarpApplyResult.notApplied(reason: 'no_staged_profile');
    }
    try {
      final config = _materializePokrovCoreConfig(
        staged.configPayload,
        nextPolicy,
        pinWindowsTun: hostPlatform == HostPlatform.windows,
      );
      await File(configPath).writeAsString(config, flush: true);
      final secureError = _bindings!.secureFile(configPath);
      if (secureError.isNotEmpty) {
        return const WarpApplyResult.notApplied(reason: 'runtime_failure');
      }
    } on Object catch (_) {
      return const WarpApplyResult.notApplied(reason: 'runtime_failure');
    }
    _stagedPayload = nextPayload;
    return const WarpApplyResult(
      applied: true,
      effectiveAt: 'next_connect',
      fallbackUsed: false,
    );
  }

  @override
  Future<RuntimeLiveStats> liveStats() async {
    final running = _phase == RuntimePhase.running;
    final shortlist = _stagedPayload?.smartConnect?.shortlist;
    final smartNode =
        shortlist != null && shortlist.isNotEmpty ? shortlist.first : null;
    return RuntimeLiveStats(
      available: running,
      since: running ? _runningSince : null,
      serverCode: smartNode?.code ?? '',
      serverCountry: smartNode?.country ?? '',
      protocol: _stagedPayload == null ? '' : 'sing-box',
    );
  }

  @override
  Future<RuntimePushToken> pushToken() async {
    return const RuntimePushToken.unavailable();
  }

  Future<RuntimeSnapshot> _snapshotPreservingCurrentMessage({
    required RuntimePhase phase,
    required bool canInitialize,
    required bool canConnect,
  }) async {
    final artifacts = _artifacts ?? await _resolveArtifacts();
    _artifacts = artifacts;
    return _buildSnapshot(
      artifacts: artifacts,
      phase: phase,
      canInitialize: canInitialize,
      canConnect: canConnect,
    );
  }

  Future<_ResolvedArtifacts> _resolveArtifacts() async {
    final executableDirectory = File(Platform.resolvedExecutable).parent;
    final candidateDirectories = <Directory>{
      if (assetRootOverride != null) Directory(assetRootOverride!),
      if (Platform.environment.containsKey('POKROV_CORE_ROOT'))
        Directory(Platform.environment['POKROV_CORE_ROOT']!),
      executableDirectory,
      Directory(p.join(executableDirectory.path, 'runtime')),
      Directory(p.join(executableDirectory.path, 'resources', 'runtime')),
      Directory.current,
    };

    for (final base in candidateDirectories.toList()) {
      candidateDirectories.addAll(
        _expandVersionedDirectories(base, hostPlatform),
      );
    }

    final coreFileNames = switch (hostPlatform) {
      HostPlatform.windows => const ['pokrov-core.dll'],
      HostPlatform.macos => const ['pokrov-core.dylib'],
      HostPlatform.android ||
      HostPlatform.ios ||
      HostPlatform.linux =>
        const <String>[],
    };

    for (final directory in candidateDirectories) {
      for (final coreFileName in coreFileNames) {
        final coreBinary = File(p.join(directory.path, coreFileName));
        if (!coreBinary.existsSync()) {
          continue;
        }

        return _ResolvedArtifacts(
          artifactDirectory: directory,
          coreBinary: coreBinary,
          helperBinary: null,
        );
      }
    }

    return const _ResolvedArtifacts(
      artifactDirectory: null,
      coreBinary: null,
      helperBinary: null,
    );
  }

  Iterable<Directory> _expandVersionedDirectories(
    Directory base,
    HostPlatform platform,
  ) sync* {
    final platformSegment = switch (platform) {
      HostPlatform.windows => 'windows',
      HostPlatform.linux => 'linux',
      HostPlatform.macos => 'macos',
      HostPlatform.android => 'android',
      HostPlatform.ios => 'ios',
    };

    for (final candidate in [
      p.join(base.path, platformSegment),
      p.join(base.path, 'pokrov-core', platformSegment),
      p.join(base.path, 'artifacts', 'pokrov-core', platformSegment),
      p.join(base.path, 'artifacts', 'pokrov-core', defaultCoreTag,
          platformSegment),
      if (platform == HostPlatform.macos) p.join(base.path, '..', 'Frameworks'),
      if (platform == HostPlatform.macos)
        p.join(base.path, '..', 'Frameworks', 'Runtime'),
      if (platform == HostPlatform.macos)
        p.join(base.path, '..', 'Resources', 'runtime'),
    ]) {
      yield Directory(candidate);
    }
  }

  Future<_RuntimeDirectories> _resolveDirectories() async {
    final supportDirectory = await _supportDirectory();
    final baseDir = Directory(p.join(supportDirectory.path, 'pokrov-runtime'));
    final workingDir = Directory(p.join(baseDir.path, 'working'));
    final tempDir = Directory(p.join(baseDir.path, 'temp'));
    final configDir = Directory(p.join(workingDir.path, 'configs'));
    final baseDataDir = Directory(p.join(baseDir.path, 'data'));
    final workingDataDir = Directory(p.join(workingDir.path, 'data'));

    for (final directory in [
      baseDir,
      workingDir,
      tempDir,
      configDir,
      baseDataDir,
      workingDataDir,
    ]) {
      if (!await directory.exists()) {
        await directory.create(recursive: true);
      }
    }

    return (
      baseDir: baseDir,
      workingDir: workingDir,
      tempDir: tempDir,
      configDir: configDir,
    );
  }

  Future<Directory> _supportDirectory() async {
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      return Directory(p.join(Directory.systemTemp.path, 'pokrov-next-client'));
    }
  }

  RuntimeSnapshot _buildSnapshot({
    required _ResolvedArtifacts artifacts,
    required RuntimePhase phase,
    required bool canInitialize,
    required bool canConnect,
  }) {
    final verifiedRunning = phase == RuntimePhase.running &&
        _desktopVerificationPassed &&
        _lastFailureKind == null;
    final binding = _bindings;
    return RuntimeSnapshot(
      hostPlatform: hostPlatform,
      lane: RuntimeLane.desktopFfi,
      transportCapabilities: binding is RuntimeTransportCapabilitySource &&
              const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase)
          ? (binding as RuntimeTransportCapabilitySource).transportCapabilities : null,
      slipstreamClientReady: binding is RuntimeTransportCapabilitySource &&
              const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase) &&
          (binding as RuntimeTransportCapabilitySource).slipstreamClientReady,
      phase: phase,
      artifactDirectory: artifacts.artifactDirectory?.path,
      coreBinaryPath: artifacts.coreBinary?.path,
      helperBinaryPath: artifacts.helperBinary?.path,
      stagedConfigPath: _stagedConfigPath,
      supportsLiveConnect: true,
      canInitialize: canInitialize,
      canConnect: canConnect,
      message: _message,
      hostHealth: verifiedRunning
          ? RuntimeHostHealth.healthy
          : RuntimeHostHealth.unknown,
      dnsState: verifiedRunning
          ? RuntimeDiagnosticState.healthy
          : RuntimeDiagnosticState.unknown,
      uplinkState: verifiedRunning
          ? RuntimeDiagnosticState.healthy
          : RuntimeDiagnosticState.unknown,
      dnsReady: verifiedRunning ? true : null,
      coreEgressValidated: verifiedRunning ? true : null,
      coreEgressValidationRequired: false,
      lastFailureKind: _lastFailureKind,
    );
  }
}

String _desktopStartFailureKind(String error) {
  final normalized = error.toLowerCase();
  if ((normalized.contains('bind') || normalized.contains('listen')) &&
      (normalized.contains('address') || normalized.contains('network'))) {
    return 'desktop_loopback_port_conflict';
  }
  if (normalized.contains('permission') ||
      normalized.contains('access') ||
      normalized.contains('administrator')) {
    return 'runtime_start_after_permission_failed';
  }
  if (normalized.contains('wintun') ||
      normalized.contains('tun interface') ||
      normalized.contains('inbound/tun') ||
      normalized.contains('inbound tun')) {
    return 'desktop_tun_start_failed';
  }
  return 'runtime_start_failed';
}

Future<String> _remapBusyDesktopLoopbackPorts(String configPayload) async {
  final decoded = jsonDecode(configPayload);
  if (decoded is! Map) {
    return configPayload;
  }
  final config = decoded.map<String, Object?>(
    (key, value) => MapEntry(key.toString(), value),
  );
  final inbounds = _runtimeMapList(config['inbounds']);
  if (inbounds.isEmpty) {
    return configPayload;
  }

  var changed = false;
  final plannedPorts = <int>{};
  for (final inbound in inbounds) {
    final listen = _runtimeText(inbound['listen']).toLowerCase();
    final port = _runtimeNullableInt(inbound['listen_port']);
    if (!const {'127.0.0.1', 'localhost', '::1'}.contains(listen) ||
        port == null ||
        port <= 0 ||
        port > 65535) {
      continue;
    }
    final duplicate = plannedPorts.contains(port);
    final available = !duplicate && await _desktopLoopbackPortAvailable(port);
    if (available) {
      plannedPorts.add(port);
      continue;
    }
    final replacement = await _findDesktopLoopbackPort(plannedPorts);
    if (replacement == null) {
      throw const SocketException('No local runtime port is available');
    }
    inbound['listen_port'] = replacement;
    plannedPorts.add(replacement);
    changed = true;
  }
  if (!changed) {
    return configPayload;
  }
  config['inbounds'] = inbounds;
  return const JsonEncoder.withIndent('  ').convert(config);
}

Future<int?> _findDesktopLoopbackPort(Set<int> excluded) async {
  for (var attempt = 0; attempt < 16; attempt += 1) {
    ServerSocket? tcp;
    RawDatagramSocket? udp;
    try {
      tcp = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: false,
      );
      final candidate = tcp.port;
      if (excluded.contains(candidate)) {
        continue;
      }
      udp = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        candidate,
        reuseAddress: false,
        reusePort: false,
      );
      return candidate;
    } on SocketException {
      // A concurrent local process won this candidate. Ask the OS again.
    } finally {
      udp?.close();
      await tcp?.close();
    }
  }
  return null;
}

Future<bool> _desktopLoopbackPortAvailable(int port) async {
  ServerSocket? tcp;
  RawDatagramSocket? udp;
  try {
    tcp = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
      shared: false,
    );
    udp = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
      reuseAddress: false,
      reusePort: false,
    );
    return true;
  } on SocketException {
    return false;
  } finally {
    udp?.close();
    await tcp?.close();
  }
}

const _pokrovWarpEndpointTag = 'pokrov-warp';
const _pokrovHelperBootstrapDnsTag = 'pokrov-helper-bootstrap';
const _pokrovAwg2ContractId = 'pokrov.awg2.endpoint.v1';
const _pokrovAwg2ContractSha256 =
    'c473c411025825bfef5a76c64990c5c921e9658b3581210d3a86d72e454fdea8';
const _pokrovAwg31ContractId = 'pokrov.awg31.endpoint.v1';
const _pokrovAwg31ContractSha256 =
    '1bb49b61549ba7c4a3c2d56df445e919ebb1ed12d42e04b0cb3c915d23240818';
const _pokrovHy2ContractId = 'pokrov.hy2.outbound.v1';
const _pokrovHy2ContractSha256 =
    'c96b38e58ea33f838f23b80a65f3a9a264e932b7248f206798df9a0b8fa0fb98';
final _pokrovAwgGenerationPattern =
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
final _pokrovHy2HostPattern =
    RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$');

String _materializePokrovCoreConfig(
  String configPayload,
  WarpRuntimePolicy policy, {
  bool killSwitch = true,
  List<String> lanSubnets = const [],
  bool preserveAndroidHostMetadata = false,
  bool preserveWindowsLocalDpiMetadata = false,
  bool pinWindowsTun = false,
}) {
  final decoded = jsonDecode(configPayload);
  if (decoded is! Map) {
    throw const FormatException('sing-box config must be a JSON object');
  }
  final config = decoded.map<String, Object?>(
    (key, value) => MapEntry(key.toString(), value),
  );
  _validateManagedTransportContract(config);
  if (pinWindowsTun) {
    // The service network observer excludes only this owned TUN alias.
    // Materialize it before bundling and binding the effective profile digest.
    for (final inbound in config['inbounds'] as List? ?? const []) {
      if (inbound is Map && inbound['type'] == 'tun') {
        inbound['interface_name'] = 'POKROV';
      }
    }
  }
  final runtimeVariantProbe = preserveAndroidHostMetadata
      ? Map<String, Object?>.from(
          _runtimeObjectMap(
            _runtimeObjectMap(config['_meta'])['runtime_variant_probe'],
          ),
        )
      : const <String, Object?>{};
  final localDpi = preserveAndroidHostMetadata || preserveWindowsLocalDpiMetadata
      ? Map<String, Object?>.from(_runtimeObjectMap(_runtimeObjectMap(config['_meta'])['local_dpi']))
      : const <String, Object?>{};
  final telegramWs = preserveWindowsLocalDpiMetadata
      ? Map<String, Object?>.from(_runtimeObjectMap(_runtimeObjectMap(config['_meta'])['telegram_ws']))
      : const <String, Object?>{};
  // Host-only metadata is consumed by Android VpnService or the Windows
  // native owner; both remove it from the runtime copy before Core starts.
  config.remove('_meta');
  final allowDirectOnFailure = !killSwitch && (preserveAndroidHostMetadata || preserveWindowsLocalDpiMetadata);
  final allowLan = preserveWindowsLocalDpiMetadata && lanSubnets.isNotEmpty;
  if (allowLan || allowDirectOnFailure || runtimeVariantProbe.isNotEmpty || localDpi.isNotEmpty || telegramWs.isNotEmpty) {
    config['_meta'] = <String, Object?>{
      if (allowLan) 'lan_subnets': lanSubnets,
      if (allowDirectOnFailure) 'kill_switch': false,
      if (runtimeVariantProbe.isNotEmpty) 'runtime_variant_probe': runtimeVariantProbe,
      if (localDpi.isNotEmpty) 'local_dpi': localDpi,
      if (telegramWs.isNotEmpty) 'telegram_ws': telegramWs,
    };
  }
  _pinDnsHijackBeforeBypasses(config, androidTun: preserveAndroidHostMetadata);
  if (!policy.canEnableRuntime) {
    final experimental =
        Map<String, Object?>.from(_runtimeObjectMap(config['experimental']));
    experimental.remove('cache_file');
    if (experimental.isEmpty) {
      config.remove('experimental');
    } else {
      config['experimental'] = experimental;
    }
    return const JsonEncoder.withIndent('  ').convert(config);
  }

  final outbounds = _runtimeMapList(config['outbounds']);
  final route = Map<String, Object?>.from(_runtimeObjectMap(config['route']));
  if (outbounds.isEmpty || route.isEmpty) {
    throw const FormatException(
      'WARP requires a materialized sing-box route and outbounds',
    );
  }

  final directTag = _firstOutboundTagByType(outbounds, const {'direct'});
  final proxyTag = _primaryProxyTag(outbounds, route);
  final warpOverProxy = policy.mode == 'warp_over_proxy';
  final warpDirect = policy.mode == 'warp_direct';
  final psiphon = policy.transport == WarpRuntimeTransport.psiphon;
  if (psiphon && policy.mode != 'proxy_over_warp') {
    throw const FormatException('Psiphon is a TCP route before the main server');
  }
  final endpointDirectTag = (warpDirect || policy.transport != WarpRuntimeTransport.wireguard) &&
          directTag != null &&
          outbounds
              .firstWhere((outbound) => _runtimeText(outbound['tag']) == directTag)
              .keys
              .every((key) => key == 'type' || key == 'tag')
      ? null
      : directTag;
  final profileDirectTag = policy.transport == WarpRuntimeTransport.wireguard
      ? directTag : endpointDirectTag;
  final helperDomainResolver =
      policy.transport != WarpRuntimeTransport.wireguard && !warpOverProxy
          ? const {'server': _pokrovHelperBootstrapDnsTag, 'strategy': 'ipv4_only'}
          : null;
  if (helperDomainResolver != null) {
    // Provider bootstrap must not resolve through the proxy it is starting.
    // HTTPS also avoids Windows' strict-route block on external plain DNS.
    final dns = Map<String, Object?>.from(_runtimeObjectMap(config['dns']));
    dns['servers'] = _runtimeMapList(dns['servers'])
      ..removeWhere((server) => server['tag'] == _pokrovHelperBootstrapDnsTag)
      ..add({
        'type': 'https', 'tag': _pokrovHelperBootstrapDnsTag,
        'server': '1.1.1.1', 'path': '/dns-query',
        if (endpointDirectTag != null) 'detour': endpointDirectTag,
      });
    config['dns'] = dns;
  }
  if (warpDirect &&
      (!policy.isClientLocal ||
          !policy.id.startsWith('warp-direct:') ||
          policy.id.substring('warp-direct:'.length).trim().isEmpty ||
          policy.hasServerManagedMaterial ||
          policy.licenseKey.trim().isNotEmpty)) {
    throw const FormatException(
      'Direct WARP requires an installation identity and local registration',
    );
  }
  if (warpOverProxy && proxyTag == null) {
    throw const FormatException('WARP-over-proxy requires a proxy outbound');
  }
  if (warpDirect && proxyTag == null) {
    throw const FormatException('Direct WARP requires a protected route');
  }

  final profile = <String, Object?>{
    if (policy.accountId.trim().isNotEmpty &&
        policy.accessToken.trim().isNotEmpty) ...{
      'id': policy.accountId.trim(),
      'auth_token': policy.accessToken.trim(),
    },
    if (policy.licenseKey.trim().isNotEmpty)
      'license': policy.licenseKey.trim(),
    if (warpOverProxy && proxyTag != null)
      'detour': proxyTag
    else if (profileDirectTag != null)
      'detour': profileDirectTag,
  };
  final wireguardConfig = policy.wireguardConfigObject;
  final legacyPrivateKey = _runtimeText(
    wireguardConfig?['private_key'] ?? wireguardConfig?['private-key'],
  );
  if (legacyPrivateKey.isNotEmpty) {
    profile['private_key'] = legacyPrivateKey;
  }

  final endpoint = <String, Object?>{
    'type': 'warp',
    'tag': _pokrovWarpEndpointTag,
    if (policy.transport == WarpRuntimeTransport.masqueH2) 'mode': 'masque_h2',
    'unique_identifier': policy.id.trim().isEmpty ? 'p1' : policy.id.trim(),
    'profile': profile,
    if (!warpDirect || policy.transport != WarpRuntimeTransport.wireguard) 'mtu': 1280,
    if (helperDomainResolver != null) 'domain_resolver': helperDomainResolver,
    if (warpOverProxy && proxyTag != null)
      'detour': proxyTag
    else if (endpointDirectTag != null)
      'detour': endpointDirectTag,
  };
  if (policy.transport == WarpRuntimeTransport.wireguard) {
    _mergeNativeWarpConfig(endpoint, wireguardConfig);
  } else if (policy.hasServerManagedMaterial) {
    throw const FormatException('This connection helper requires local registration');
  }

  final cleanIp = policy.cleanIp.trim();
  if (cleanIp.isNotEmpty &&
      !const {'auto', 'auto4', 'auto6', 'default', 'random'}
          .contains(cleanIp.toLowerCase())) {
    endpoint['server'] = cleanIp;
  }
  if (policy.cleanPort > 0 && policy.cleanPort <= 65535) {
    endpoint['server_port'] = policy.cleanPort;
  }
  final noiseCount = policy.noise.trim().isEmpty && warpDirect
      ? '1-3'
      : policy.noise.trim();
  if (noiseCount.isNotEmpty) {
    endpoint['noise'] = <String, Object?>{
      'fake_packet': <String, Object?>{
        'enabled': true,
        'count': noiseCount,
        'size':
            policy.noiseSize.trim().isEmpty ? '10-30' : policy.noiseSize.trim(),
        'delay': policy.noiseDelay.trim().isEmpty
            ? '10-30'
            : policy.noiseDelay.trim(),
        'mode':
            policy.noiseMode.trim().isEmpty ? 'm4' : policy.noiseMode.trim(),
      },
    };
  }

  final endpoints = _runtimeMapList(config['endpoints'])
    ..removeWhere(
      (item) => _runtimeText(item['tag']) == _pokrovWarpEndpointTag,
    )
    ..add(endpoint);
  if (psiphon) {
    endpoints.removeWhere((value) => value['tag'] == _pokrovWarpEndpointTag);
    final proxies = outbounds.where(_isProxyTransportForWarp).toList();
    if (proxies.isEmpty || proxies.any((value) => const {'hysteria', 'hysteria2', 'tuic', 'wireguard', 'awg'}.contains(value['type']))) {
      throw const FormatException('Psiphon requires a TCP server connection');
    }
    outbounds.add(<String, Object?>{
      'type': 'psiphon', 'tag': _pokrovWarpEndpointTag,
      'network_id': policy.id.trim().isEmpty ? 'pokrov' : policy.id.trim(),
      'client_platform': 'POKROV',
      'data_directory': 'pokrov-psiphon-https',
      'establish_tunnel_timeout': '45s',
      if (helperDomainResolver != null) 'domain_resolver': helperDomainResolver,
      if (endpointDirectTag != null) 'detour': endpointDirectTag,
    });
  }
  config['endpoints'] = endpoints;

  if (warpOverProxy || warpDirect) {
    _replaceOutboundReference(route, proxyTag!, _pokrovWarpEndpointTag);
    final dns = Map<String, Object?>.from(_runtimeObjectMap(config['dns']));
    _replaceDetourReference(dns, proxyTag, _pokrovWarpEndpointTag);
    if (dns.isNotEmpty) {
      config['dns'] = dns;
    }
  } else {
    for (final outbound in outbounds) {
      if (_isProxyTransportForWarp(outbound)) {
        if (outbound['tag'] == _pokrovWarpEndpointTag) continue;
        // A service group is not a dialer. Only the outermost VLESS hop
        // should be wrapped when its exit already uses a bridge.
        if (outbound['type'] == 'pokrov-youtube' ||
            (outbound['tag'] == 'pokrov-youtube-boost' && outbound['detour'] != null)) continue;
        outbound['detour'] = _pokrovWarpEndpointTag;
      }
    }
  }
  config['outbounds'] = outbounds;
  config['route'] = route;

  final experimental =
      Map<String, Object?>.from(_runtimeObjectMap(config['experimental']));
  final cacheFile =
      Map<String, Object?>.from(_runtimeObjectMap(experimental['cache_file']));
  cacheFile
    ..['enabled'] = true
    ..['store_warp_config'] = true;
  cacheFile['path'] = 'pokrov-cache.db';
  experimental['cache_file'] = cacheFile;
  config['experimental'] = experimental;

  return const JsonEncoder.withIndent('  ').convert(config);
}

void _validateManagedTransportContract(Map<String, Object?> config) {
  _validateAwgTransportContract(config);
  _validateHy2TransportContract(config);
}

void _validateAwgTransportContract(Map<String, Object?> config) {
  final awgEndpoints = _runtimeMapList(config['endpoints'])
      .where(
          (endpoint) => _runtimeText(endpoint['type']).toLowerCase() == 'awg')
      .toList(growable: false);
  if (awgEndpoints.isEmpty) {
    return;
  }

  final contract = _runtimeObjectMap(
    _runtimeObjectMap(config['_meta'])['transport_contract'],
  );
  final generation = _runtimeText(contract['generation']);
  final contractId = _runtimeText(contract['id']);
  final expectedContract = switch (contractId) {
    _pokrovAwg2ContractId => (
        sha256: _pokrovAwg2ContractSha256,
        profile: 'awg2_lab',
        endpointContractRequired: false,
      ),
    _pokrovAwg31ContractId => (
        sha256: _pokrovAwg31ContractSha256,
        profile: 'awg31_lab',
        endpointContractRequired: true,
      ),
    _ => null,
  };
  final endpoint = awgEndpoints.length == 1 ? awgEndpoints.single : null;
  final endpointContractId = _runtimeText(endpoint?['contract_id']);
  final contractIsCurrent = endpoint != null &&
      expectedContract != null &&
      _runtimeText(contract['sha256']).toLowerCase() ==
          expectedContract.sha256 &&
      _runtimeText(contract['profile']) == expectedContract.profile &&
      _runtimeText(contract['state']) == 'enabled' &&
      _pokrovAwgGenerationPattern.hasMatch(generation) &&
      endpoint['useIntegratedTun'] == false &&
      (expectedContract.endpointContractRequired
          ? endpointContractId == contractId
          : endpointContractId.isEmpty || endpointContractId == contractId);
  if (!contractIsCurrent) {
    throw const FormatException('AWG transport contract is invalid');
  }
}

void _validateHy2TransportContract(Map<String, Object?> config) {
  final hy2Outbounds = _runtimeMapList(config['outbounds'])
      .where(
        (outbound) =>
            _runtimeText(outbound['type']).toLowerCase() == 'hysteria2',
      )
      .toList(growable: false);
  if (hy2Outbounds.isEmpty) {
    return;
  }

  final contract = _runtimeObjectMap(
    _runtimeObjectMap(config['_meta'])['transport_contract'],
  );
  final outbound = hy2Outbounds.length == 1 ? hy2Outbounds.single : null;
  final tag = _runtimeText(outbound?['tag']);
  final server = _runtimeText(outbound?['server']);
  final password = _runtimeText(outbound?['password']);
  final upMbps = _runtimeNullableInt(outbound?['up_mbps']);
  final downMbps = _runtimeNullableInt(outbound?['down_mbps']);
  final serverPort = _runtimeNullableInt(outbound?['server_port']);
  final tls = _runtimeObjectMap(outbound?['tls']);
  final tlsFields = tls.keys.toSet();
  final alpn = tls['alpn'];
  final alpnIsH3 = alpn is List &&
      alpn.length == 1 &&
      _runtimeText(alpn.single).toLowerCase() == 'h3';
  final obfsValue = outbound?['obfs'];
  final obfs = _runtimeObjectMap(obfsValue);
  final obfsValid = obfsValue == null ||
      (obfs.keys.toSet().difference(const {'type', 'password'}).isEmpty &&
          _runtimeText(obfs['type']).toLowerCase() == 'salamander' &&
          _runtimeText(obfs['password']).length >= 16 &&
          _runtimeText(obfs['password']).length <= 128);
  final route = _runtimeObjectMap(config['route']);
  final domainResolver = outbound?['domain_resolver'];
  final disablePathMtuDiscovery = outbound?['disable_path_mtu_discovery'];
  final domainResolverValid = domainResolver == null ||
      (domainResolver is String && domainResolver.isNotEmpty &&
          _runtimeMapList(_runtimeObjectMap(config['dns'])['servers']).any(
            (server) => _runtimeText(server['tag']) == domainResolver,
          ));
  final allowedOutboundFields = <String>{
    'type',
    'tag',
    'server',
    'server_port',
    'password',
    'up_mbps',
    'down_mbps',
    'obfs',
    'tls',
    'domain_resolver',
    'disable_path_mtu_discovery',
    if (outbound != null && validPairedRoom(outbound)) 'pokrov_room',
  };
  final contractIsCurrent = outbound != null &&
      _runtimeText(contract['id']) == _pokrovHy2ContractId &&
      _runtimeText(contract['sha256']).toLowerCase() ==
          _pokrovHy2ContractSha256 &&
      _runtimeText(contract['profile']) == 'hy2_lab' &&
      _runtimeText(contract['state']) == 'enabled' &&
      _pokrovAwgGenerationPattern.hasMatch(
        _runtimeText(contract['generation']),
      ) &&
      outbound.keys.toSet().difference(allowedOutboundFields).isEmpty &&
      (server != 'room.invalid' || outbound.containsKey('pokrov_room')) &&
      domainResolverValid &&
      (disablePathMtuDiscovery == null || disablePathMtuDiscovery is bool) &&
      tag.isNotEmpty &&
      (route['final'] == tag || _runtimeMapList(route['rules']).any(
        (rule) => _runtimeText(rule['outbound']) == tag,
      )) &&
      server.isNotEmpty &&
      server.length <= 253 &&
      _pokrovHy2HostPattern.hasMatch(server) &&
      serverPort != null &&
      serverPort >= 1 &&
      serverPort <= 65535 &&
      password.length >= 16 &&
      password.length <= 128 &&
      upMbps != null &&
      upMbps >= 1 &&
      upMbps <= 1000 &&
      downMbps != null &&
      downMbps >= 1 &&
      downMbps <= 1000 &&
      obfsValid &&
      tlsFields.difference(
          const {'enabled', 'server_name', 'insecure', 'alpn'}).isEmpty &&
      tls['enabled'] == true &&
      tls['insecure'] == false &&
      _runtimeText(tls['server_name']).isNotEmpty &&
      _runtimeText(tls['server_name']).length <= 253 &&
      _pokrovHy2HostPattern.hasMatch(_runtimeText(tls['server_name'])) &&
      alpnIsH3;
  if (!contractIsCurrent) {
    throw const FormatException('Hysteria2 transport contract is invalid');
  }
}

void _pinDnsHijackBeforeBypasses(
  Map<String, Object?> config, {
  required bool androidTun,
}) {
  final route = Map<String, Object?>.from(_runtimeObjectMap(config['route']));
  final rules = _runtimeMapList(route['rules']);
  final hijackRules = rules.where(_isRuntimeDnsHijackRule).toList();
  if (hijackRules.isEmpty) {
    return;
  }
  rules.removeWhere(_isRuntimeDnsHijackRule);
  final hijack = hijackRules.first;
  // Android's TUN receives DNS before the router has sniffed its protocol.
  // Match the ordinary DNS port while retaining explicitly scoped rules.
  if (androidTun && hijack.length == 2) {
    hijack
      ..remove('protocol')
      ..['port'] = 53;
  }
  rules.insert(0, hijack);
  route['rules'] = rules;
  config['route'] = route;
}

bool _isRuntimeDnsHijackRule(Map<String, Object?> rule) =>
    _runtimeText(rule['protocol']).toLowerCase() == 'dns' &&
    _runtimeText(rule['action']).toLowerCase() == 'hijack-dns';

List<Map<String, Object?>> _runtimeMapList(Object? value) {
  if (value is! List) {
    return <Map<String, Object?>>[];
  }
  return value
      .whereType<Map>()
      .map(
        (item) => item.map<String, Object?>(
          (key, entryValue) => MapEntry(key.toString(), entryValue),
        ),
      )
      .toList(growable: true);
}

String? _firstOutboundTagByType(
  List<Map<String, Object?>> outbounds,
  Set<String> types,
) {
  for (final outbound in outbounds) {
    if (types.contains(_runtimeText(outbound['type']).toLowerCase())) {
      final tag = _runtimeText(outbound['tag']);
      if (tag.isNotEmpty) {
        return tag;
      }
    }
  }
  return null;
}

String? _primaryProxyTag(
  List<Map<String, Object?>> outbounds,
  Map<String, Object?> route,
) {
  final byTag = <String, Map<String, Object?>>{
    for (final outbound in outbounds)
      if (_runtimeText(outbound['tag']).isNotEmpty)
        _runtimeText(outbound['tag']): outbound,
  };
  final routeFinal = _runtimeText(route['final']);
  final finalOutbound = byTag[routeFinal];
  if (finalOutbound != null && !_isAuxiliaryOutboundForWarp(finalOutbound)) {
    return routeFinal;
  }
  final groupTag = _firstOutboundTagByType(
    outbounds,
    const {'selector', 'urltest', 'url-test', 'balancer'},
  );
  if (groupTag != null) {
    return groupTag;
  }
  for (final outbound in outbounds) {
    if (_isProxyTransportForWarp(outbound)) {
      final tag = _runtimeText(outbound['tag']);
      if (tag.isNotEmpty) {
        return tag;
      }
    }
  }
  return null;
}

bool _isAuxiliaryOutboundForWarp(Map<String, Object?> outbound) {
  final type = _runtimeText(outbound['type']).toLowerCase();
  return const {'direct', 'block', 'dns', 'warp'}.contains(type);
}

bool _isProxyTransportForWarp(Map<String, Object?> outbound) {
  final type = _runtimeText(outbound['type']).toLowerCase();
  return !const {
    'direct',
    'block',
    'dns',
    'selector',
    'urltest',
    'url-test',
    'balancer',
    'warp',
  }.contains(type);
}

void _replaceOutboundReference(
  Object? value,
  String from,
  String to,
) {
  if (value is Map) {
    for (final key in value.keys.toList(growable: false)) {
      final referenceKey = key.toString();
      if ((referenceKey == 'outbound' || referenceKey == 'final') &&
          value[key] == from) {
        value[key] = to;
      } else {
        _replaceOutboundReference(value[key], from, to);
      }
    }
  } else if (value is List) {
    for (final item in value) {
      _replaceOutboundReference(item, from, to);
    }
  }
}

void _replaceDetourReference(Object? value, String from, String to) {
  if (value is Map) {
    for (final key in value.keys.toList(growable: false)) {
      if (key.toString() == 'detour' && value[key] == from) {
        value[key] = to;
      } else {
        _replaceDetourReference(value[key], from, to);
      }
    }
  } else if (value is List) {
    for (final item in value) {
      _replaceDetourReference(item, from, to);
    }
  }
}

void _mergeNativeWarpConfig(
  Map<String, Object?> endpoint,
  Map<String, Object?>? rawConfig,
) {
  if (rawConfig == null || rawConfig.isEmpty) {
    return;
  }
  final nested = _runtimeObjectMap(rawConfig['config']);
  final config = nested.isEmpty ? rawConfig : nested;
  final privateKey = _runtimeText(config['private_key']);
  final interface = _runtimeObjectMap(config['interface']);
  final peers = config['peers'];
  if (privateKey.isEmpty ||
      interface.isEmpty ||
      peers is! List ||
      peers.isEmpty) {
    return;
  }
  endpoint
    ..['private_key'] = privateKey
    ..['interface'] = interface
    ..['peers'] = peers;
}

class MobileArtifactRuntimeEngine with _CandidateProbeChannel implements PokrovRuntimeEngine, RuntimeRecoveryProfiles, RuntimeProtectedHandoff, RuntimeConnectCancellation, RuntimeConnectSettlement, RuntimeConnectProgress, RuntimeCoreIdentityConnect, RuntimeCoreIdentityStage, RuntimeTransportLeaseHandoff, RuntimeTransportLeaseRevocation, RuntimeSmartAccessControl, RuntimeCatalogControl, RuntimeSmartAccessRenewalControl, RuntimeSmartAccessBackgroundControl, RuntimeBoundSmartAccessControl, RuntimeBootClock, RuntimeTransportNetworkContext {
  MobileArtifactRuntimeEngine({
    required this.hostPlatform,
    this.assetRootOverride,
    this.runtimeLane = RuntimeLane.mobileArtifact,
  });

  final HostPlatform hostPlatform;
  final String? assetRootOverride;
  final RuntimeLane runtimeLane;
  ManagedProfilePayload? _stagedPayload;
  RuntimeProfileSource? _fetchedSource;
  bool _stagedRequiresBoundConnect = false;
  bool? _previousFullProof;
  DateTime? _proofObservedAt;
  String? _lastProofDigest;
  String? _acknowledgedProfileDigest;
  String? _activeConnectRequestId;
  String? _boundConnectRequestId;
  Completer<void>? _boundConnectCancellation;
  bool _boundConnectDispatched = false;
  Future<void>? _boundConnectOperationSettled;
  String? _stoppedConnectRequestId;
  final _connectSnapshots = Expando<String>('runtime-connect-request');

  @override
  Future<String> readTransportNetworkContext() async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw StateError('network_context_unavailable');
    }
    final value = await _runtimeChannel.invokeMethod<Object?>('runtimeEngine.transportNetworkContext');
    if (value is! Map || value.length != 2 || value['schema'] is! int || value['schema'] != 1 ||
        value['network_context_ref'] is! String ||
        !RegExp(r'^network_[a-f0-9]{32}$').hasMatch(value['network_context_ref'] as String)) {
      throw StateError('network_context_unavailable');
    }
    return value['network_context_ref'] as String;
  }

  @override
  Future<RuntimeBootClockSnapshot> readBootClock() async {
    if (!const {HostPlatform.android, HostPlatform.windows, HostPlatform.ios}.contains(hostPlatform)) {
      throw StateError('runtime_clock_unavailable');
    }
    final response = await _runtimeChannel.invokeMethod<Object?>('runtimeEngine.clockSnapshot');
    final value = response is String ? jsonDecode(response) : response;
    return RuntimeBootClockSnapshot.fromWire(value, hostPlatform);
  }

  @override
  Future<bool> revokeRoutingCatalog({required String profileDigest}) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest)) {
      throw StateError('invalid_catalog_revocation');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.revokeRoutingCatalog', {'profileDigest': profileDigest});
    if (response == null || response.length != 3 || response['schema'] != 1 ||
        response['profileDigest'] != profileDigest || response['revoked'] is! bool) {
      throw StateError('catalog_revoke_unconfirmed');
    }
    return response['revoked']! as bool;
  }

  @override
  Future<bool> revokeRoutingCatalogService({required String profileDigest, required String serviceId}) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) ||
        !RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(serviceId)) throw StateError('invalid_catalog_revocation');
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.revokeRoutingCatalogService', {'profileDigest': profileDigest, 'serviceId': serviceId});
    if (response == null || response.length != 4 || response['schema'] != 1 ||
        response['profileDigest'] != profileDigest || response['serviceId'] != serviceId || response['revoked'] is! bool) {
      throw StateError('catalog_revoke_unconfirmed');
    }
    return response['revoked']! as bool;
  }

  @override
  Future<bool> revokeSmartAccessPolicy({required String profileDigest, required bool terminateActive}) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest)) {
      throw StateError('invalid_smart_access_revocation');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.revokeSmartAccessPolicy', {'profileDigest': profileDigest, 'terminateActive': terminateActive});
    if (response == null || response.length != 4 || response['schema'] != 1 ||
        response['profileDigest'] != profileDigest || response['terminateActive'] != terminateActive ||
        response['revoked'] is! bool) throw StateError('smart_access_revoke_unconfirmed');
    return response['revoked']! as bool;
  }

  @override
  Future<bool> renewSmartAccessLease({required String profileDigest,
    required String expectedLeaseId, required String nextLeaseId,
    required String issuedAt, required String newFlowsUntil, required String activeFlowsUntil}) async {
    final id = RegExp(r'^[a-f0-9]{32}$');
    final utc = RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$');
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) || !id.hasMatch(expectedLeaseId) || !id.hasMatch(nextLeaseId) ||
        !utc.hasMatch(issuedAt) || !utc.hasMatch(newFlowsUntil) || !utc.hasMatch(activeFlowsUntil)) {
      throw StateError('invalid_smart_access_renewal');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.renewSmartAccessLease', {'profileDigest': profileDigest, 'expectedLeaseId': expectedLeaseId,
        'nextLeaseId': nextLeaseId, 'issuedAt': issuedAt, 'newFlowsUntil': newFlowsUntil, 'activeFlowsUntil': activeFlowsUntil});
    if (response == null || response.length != 5 || response['schema'] != 1 ||
        response['profileDigest'] != profileDigest || response['expectedLeaseId'] != expectedLeaseId ||
        response['nextLeaseId'] != nextLeaseId || response['renewed'] is! bool) {
      throw StateError('smart_access_renewal_unconfirmed');
    }
    return response['renewed']! as bool;
  }

  @override
  Future<bool> configureSmartAccessRuntimeControl({required String profileDigest, required String configJson}) =>
      _configureSmartAccessWorker('runtimeEngine.configureSmartAccessRuntimeControl', profileDigest, configJson);

  @override
  Future<bool> configureBoundSmartAccessRuntimeControl({required String requestId,
      required String profileDigest, required String configJson}) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId) || activeConnectRequestId != requestId) {
      throw StateError('smart_access_connect_owner_changed');
    }
    return _configureSmartAccessWorker('runtimeEngine.configureBoundSmartAccessRuntimeControl',
      profileDigest, configJson, requestId: requestId);
  }

  @override
  Future<bool> configureSmartAccessRenewal({required String profileDigest, required String configJson}) =>
      _configureSmartAccessWorker('runtimeEngine.configureSmartAccessRenewal', profileDigest, configJson);

  Future<bool> _configureSmartAccessWorker(String method, String profileDigest, String configJson, {String? requestId}) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) || utf8.encode(configJson).length > 16384) {
      throw StateError('invalid_smart_access_runtime_control');
    }
    if (_acknowledgedProfileDigest == profileDigest) {
      _stagedPayload = null;
      _acknowledgedProfileDigest = null;
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      method, {'profileDigest': profileDigest, 'configJson': configJson,
        if (requestId != null) 'requestId': requestId});
    if (response == null || response.length != (requestId == null ? 3 : 4) || response['schema'] != 1 ||
        (requestId != null && (response['requestId'] != requestId || activeConnectRequestId != requestId)) ||
        response['profileDigest'] != profileDigest || response['configured'] is! bool) {
      throw StateError('smart_access_runtime_control_unconfirmed');
    }
    return response['configured']! as bool;
  }

  @override
  Future<String> readSmartAccessRestrictions() async {
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>('runtimeEngine.readSmartAccessRestrictions');
    final journal = response?['journalJson'];
    if (response == null || response.length != 2 || response['schema'] != 1 ||
        journal is! String || utf8.encode(journal).length > 1024 * 1024) {
      throw StateError('smart_access_restriction_read_unconfirmed');
    }
    return journal;
  }

  @override
  Future<RuntimeSmartAccessLeaseState> readSmartAccessLeases(String profileDigest) async {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest)) throw StateError('smart_access_lease_read_invalid');
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.readSmartAccessLeases', {'profileDigest': profileDigest});
    final encoded = response?['leaseIdsJson'];
    if (response == null || response.length != 3 || response['schema'] != 1 || response['profileDigest'] != profileDigest ||
        encoded is! String || utf8.encode(encoded).length > 65536) throw StateError('smart_access_lease_read_unconfirmed');
    Object? decoded;
    try { decoded = jsonDecode(encoded); }
    on FormatException { throw StateError('smart_access_lease_read_unconfirmed'); }
    if (decoded is! Map<String, dynamic> || decoded.length != 3 || decoded['schema'] != 1 ||
        decoded['selections'] is! List) throw StateError('smart_access_lease_read_unconfirmed');
    final ids = decoded['lease_ids'];
    if (ids is! List || ids.length > 256 || ids.any((id) => id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) ||
        ids.toSet().length != ids.length) throw StateError('smart_access_lease_read_unconfirmed');
    final leaseIds = Set<String>.unmodifiable(ids.cast<String>());
    final rows = decoded['selections'] as List;
    if (rows.length > 256) throw StateError('smart_access_lease_read_unconfirmed');
    final selections = <String, RuntimeSmartAccessSelection>{};
    for (final row in rows) {
      if (row is! Map<String, dynamic> ||
          (row.length != 5 && !(row.length == 6 && row.containsKey('readiness'))) ||
          row['service_id'] is! String ||
          !RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(row['service_id'] as String) ||
          row['lease_id'] is! String || row['selection_index'] is! int || row['available'] is! bool ||
          !const {'pending', 'gateway', 'unavailable'}.contains(row['state']) ||
          selections.containsKey(row['service_id'])) throw StateError('smart_access_lease_read_unconfirmed');
      final index = row['selection_index'] as int;
      final id = row['lease_id'] as String;
      if (row['state'] == 'unavailable' ? (index != -1 || id.isNotEmpty || row['available'] != false) :
          (index < 0 || index >= 16 || !leaseIds.contains(id))) throw StateError('smart_access_lease_read_unconfirmed');
      selections[row['service_id'] as String] = RuntimeSmartAccessSelection(leaseId: id,
        selectionIndex: index, state: row['state'] as String, available: row['available'] as bool,
        readiness: RuntimeSmartAccessReadiness.fromWire(row['readiness']));
    }
    return RuntimeSmartAccessLeaseState(profileDigest: profileDigest, leaseIds: leaseIds,
      selections: Map.unmodifiable(selections));
  }

  @override
  Future<bool> acknowledgeSmartAccessRestrictions(String snapshotSha256) async {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(snapshotSha256)) throw StateError('smart_access_restriction_ack_invalid');
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.acknowledgeSmartAccessRestrictions', {'snapshotSha256': snapshotSha256});
    if (response == null || response.length != 3 || response['schema'] != 1 ||
        response['snapshotSha256'] != snapshotSha256 || response['acknowledged'] is! bool) {
      throw StateError('smart_access_restriction_ack_unconfirmed');
    }
    return response['acknowledged']! as bool;
  }

  @override
  Future<bool> revokeSmartAccessLease({required String profileDigest,
    required String leaseId, required bool terminateActive}) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(leaseId)) {
      throw StateError('invalid_smart_access_revocation');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.revokeSmartAccessLease', {'profileDigest': profileDigest,
        'leaseId': leaseId, 'terminateActive': terminateActive});
    if (response == null || response.length != 4 || response['schema'] != 1 ||
        response['profileDigest'] != profileDigest || response['leaseId'] != leaseId || response['revoked'] is! bool) {
      throw StateError('smart_access_revoke_unconfirmed');
    }
    return response['revoked']! as bool;
  }

  @override
  String? get activeConnectRequestId => _activeConnectRequestId;

  @override
  String? get boundConnectRequestId => _boundConnectRequestId;

  @override
  String? connectRequestForSnapshot(RuntimeSnapshot snapshot) => _connectSnapshots[snapshot];

  @override
  Future<RuntimeSnapshot> snapshotForConnectRequest(String requestId) async {
    // Windows bound Start already joins its native startup. Only Android's
    // permission/service dispatch returns a pending admission receipt today.
    if (hostPlatform != HostPlatform.android) throw UnsupportedError('connect_progress_unavailable');
    bool current() => _boundConnectRequestId == requestId && _activeConnectRequestId == requestId &&
      _boundConnectCancellation?.isCompleted == false;
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(requestId) || !current()) {
      throw StateError('connect_progress_superseded');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.snapshotForConnectRequest', {'requestId': requestId});
    if (!current() || response == null || response.length != 3 || response['schema'] is! int ||
        response['schema'] != 1 || response['requestId'] != requestId || response['snapshot'] is! Map) {
      throw StateError('connect_progress_unconfirmed');
    }
    final value = _snapshotFromHostMap(Map<String, Object?>.from(response['snapshot'] as Map));
    _connectSnapshots[value] = requestId;
    return value;
  }

  @override
  Future<RuntimeSnapshot> promoteBoundTransportLease({
    required String requestId,
    required String profileDigest,
    required String endpointLeaseRef,
    required DateTime issuedAt,
    required DateTime newFlowsUntil,
    required DateTime activeFlowsUntil,
  }) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        _boundConnectRequestId != requestId ||
        _activeConnectRequestId != requestId || _boundConnectCancellation?.isCompleted != false ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) ||
        !RegExp(r'^lease_[a-f0-9]{32}$').hasMatch(endpointLeaseRef)) {
      throw StateError('transport_lease_handoff_unavailable');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.promoteBoundTransportLease', {
        'requestId': requestId, 'profileDigest': profileDigest, 'endpointLeaseRef': endpointLeaseRef,
        'issuedAt': _transportLeaseUtc(issuedAt),
        'newFlowsUntil': _transportLeaseUtc(newFlowsUntil),
        'activeFlowsUntil': _transportLeaseUtc(activeFlowsUntil),
      });
    if (_boundConnectRequestId != requestId || _activeConnectRequestId != requestId ||
        _boundConnectCancellation?.isCompleted != false || response == null || response.length != 3 ||
        response['schema'] != 1 || response['requestId'] != requestId || response['snapshot'] is! Map) {
      throw StateError('transport_lease_handoff_unconfirmed');
    }
    final native = _snapshotFromHostMap(Map<String, Object?>.from(response['snapshot'] as Map));
    if (native.phase != RuntimePhase.running || native.transportProofPending != false ||
        native.transportLeaseActive != true ||
        native.effectiveProfileDigest != profileDigest) {
      throw StateError('transport_lease_handoff_unconfirmed');
    }
    _connectSnapshots[native] = requestId;
    return native;
  }

  @override
  Future<RuntimeSnapshot> revokeBoundTransportLease({
    required String requestId,
    required String profileDigest,
    required String endpointLeaseRef,
    required bool terminateActive,
  }) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) ||
        _boundConnectRequestId != requestId || _activeConnectRequestId != requestId ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profileDigest) ||
        !RegExp(r'^lease_[a-f0-9]{32}$').hasMatch(endpointLeaseRef)) {
      throw StateError('transport_lease_revocation_unavailable');
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.revokeBoundTransportLease', {
        'requestId': requestId, 'profileDigest': profileDigest,
        'endpointLeaseRef': endpointLeaseRef, 'terminateActive': terminateActive,
      });
    if (_boundConnectRequestId != requestId || _activeConnectRequestId != requestId ||
        response == null || response.length != 3 || response['schema'] != 1 ||
        response['requestId'] != requestId || response['snapshot'] is! Map) {
      throw StateError('transport_lease_revocation_unconfirmed');
    }
    final native = _snapshotFromHostMap(Map<String, Object?>.from(response['snapshot'] as Map));
    if (native.phase != RuntimePhase.running || native.coreEgressValidated != false ||
        native.effectiveProfileDigest != profileDigest) {
      throw StateError('transport_lease_revocation_unconfirmed');
    }
    _connectSnapshots[native] = requestId;
    return native;
  }

  @override
  Future<void> cancelConnectRequest(String requestId) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) return;
    final bound = _boundConnectRequestId == requestId;
    if (bound) {
      if (!await cancelAndConfirmConnectStopped(requestId)) throw StateError('connect_cancel_unconfirmed');
      return;
    }
    final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
      'runtimeEngine.cancelConnectRequest', {'requestId': requestId},
    ).timeout(const Duration(seconds: 60));
    if (response == null || response.length != 3 || response['schema'] != 1 ||
        response['requestId'] != requestId || response['cancelled'] is! bool) {
      throw StateError('connect_cancel_unconfirmed');
    }
    if (_activeConnectRequestId == requestId) _activeConnectRequestId = null;
  }

  @override
  Future<bool> cancelAndConfirmConnectStopped(String requestId) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw UnsupportedError('connect_settlement_unavailable');
    }
    if (_boundConnectRequestId != requestId) return _stoppedConnectRequestId == requestId;
    final operationSettled = _boundConnectOperationSettled;
    final cancellation = _boundConnectCancellation!;
    if (!cancellation.isCompleted) cancellation.complete();
    // Dispatch now: waiting for Start first would prevent cooperative cancellation.
    final confirmed = !_boundConnectDispatched || await _requestConnectStopped(requestId);
    await operationSettled;
    if (_boundConnectRequestId != requestId) return _stoppedConnectRequestId == requestId;
    if (!confirmed) return false;
    _releaseBoundConnectRequest(requestId);
    return true;
  }

  bool _connectStoppedReceipt(Object? value, String requestId) => value is Map && value.length == 3 &&
      value['schema'] is int && value['schema'] == 1 && value['requestId'] == requestId && value['settled'] == true;

  Future<bool> _requestConnectStopped(String requestId) async {
    try {
      final receipt = await _runtimeChannel.invokeMapMethod<String, Object?>(
        'runtimeEngine.cancelAndConfirmConnectStopped', {'requestId': requestId});
      return _connectStoppedReceipt(receipt, requestId);
    } on Object {
      return false;
    }
  }

  void _releaseBoundConnectRequest(String requestId) {
    if (_boundConnectRequestId != requestId) return;
    _stoppedConnectRequestId = requestId;
    _boundConnectRequestId = null;
    _boundConnectCancellation = null;
    _boundConnectDispatched = false;
    _boundConnectOperationSettled = null;
    if (_activeConnectRequestId == requestId) _activeConnectRequestId = null;
  }

  static const defaultCoreTag = DesktopRuntimeEngine.defaultCoreTag;
  static const _runtimeChannel = MethodChannel('space.pokrov/runtime_engine');

  @override
  Future<RuntimeSnapshot> snapshot() async {
    final hostSnapshot = await _invokeHostSnapshot('runtimeEngine.snapshot');
    if (hostSnapshot != null) {
      return hostSnapshot;
    }

    if (hostPlatform == HostPlatform.windows) {
      return RuntimeSnapshot(
        hostPlatform: hostPlatform,
        lane: runtimeLane,
        phase: RuntimePhase.artifactMissing,
        artifactDirectory: null,
        coreBinaryPath: null,
        helperBinaryPath: null,
        stagedConfigPath: null,
        supportsLiveConnect: false,
        canInitialize: false,
        canConnect: false,
        message: _publicRuntimeMessage(
          phase: RuntimePhase.artifactMissing,
          hostBridgeUnavailable: true,
        ),
      );
    }

    final artifacts = await _resolveArtifacts();
    return RuntimeSnapshot(
      hostPlatform: hostPlatform,
      lane: runtimeLane,
      phase: artifacts.coreArtifact != null
          ? RuntimePhase.artifactReady
          : RuntimePhase.artifactMissing,
      artifactDirectory: artifacts.artifactDirectory?.path,
      coreBinaryPath: artifacts.coreArtifact?.path,
      helperBinaryPath: null,
      stagedConfigPath: null,
      supportsLiveConnect: false,
      canInitialize: false,
      canConnect: false,
      message: artifacts.coreArtifact != null
          ? 'Для подключения открой POKROV на устройстве.'
          : 'Не найден модуль подключения. Обнови POKROV и попробуй ещё раз.',
    );
  }

  @override
  Future<RuntimeSnapshot> initialize() async {
    final hostSnapshot = await _invokeHostSnapshot('runtimeEngine.initialize');
    return hostSnapshot ?? await snapshot();
  }

  @override
  Future<RuntimeSnapshot> stageManagedProfile(
    ManagedProfilePayload payload,
  ) => _stageManagedProfile(payload);

  @override
  Future<RuntimeSnapshot> stageSmartAccessProfile(ManagedProfilePayload payload, {
    required Future<String> Function(String identityInput, RuntimeSnapshot current) persistRestrictions,
    required bool Function() operationIsCurrent,
  }) {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw StateError('smart_access_stage_unsupported');
    }
    return _stageManagedProfile(payload, persistRestrictions: persistRestrictions,
      operationIsCurrent: operationIsCurrent);
  }

  @override
  Future<RuntimeSnapshot> stageWithCoreIdentity(ManagedProfilePayload payload, {
    required String expectedCoreModuleSha256,
    required Future<String> Function(String identityInput, RuntimeSnapshot current) bindIdentity,
    required bool Function() operationIsCurrent,
    Future<String> Function(String identityInput, RuntimeSnapshot current)? persistRestrictions,
  }) {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw StateError('core_identity_stage_unsupported');
    }
    return _stageManagedProfile(payload, persistRestrictions: persistRestrictions,
      operationIsCurrent: operationIsCurrent, bindIdentity: bindIdentity,
      expectedCoreModuleSha256: expectedCoreModuleSha256);
  }

  @override
  Future<RuntimeSnapshot> replaceManagedProfile(ManagedProfilePayload payload, {
    required bool Function() operationIsCurrent,
    Future<String> Function(String identityInput, RuntimeSnapshot current)? persistRestrictions,
  }) {
    if (_boundConnectRequestId != null || !operationIsCurrent()) throw StateError('runtime_busy');
    final random = math.Random.secure();
    final requestId = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    _activeConnectRequestId = requestId;
    return _stageManagedProfile(payload, operationIsCurrent: operationIsCurrent,
        persistRestrictions: persistRestrictions, replacementRequestId: requestId);
  }

  @override
  Future<void> configureRecoveryProfiles(String digest, List<ManagedProfilePayload> profiles,
      DateTime? primaryUntil) async {
    final staged = _stagedPayload;
    final windows = hostPlatform == HostPlatform.windows;
    if ((!windows && hostPlatform != HostPlatform.android) || staged == null || _stagedRequiresBoundConnect ||
        digest != _acknowledgedProfileDigest || !staged.coreEgressProbeRequired ||
        staged.catalogAppSigners.isNotEmpty || _profileRequiresRestrictions(jsonDecode(staged.configPayload) as Map)) {
      return;
    }
    final rows = <Map<String, Object>>[];
    final bundle = StringBuffer(digest);
    var size = digest.length;
    if (primaryUntil != null) {
      for (final profile in [if (windows) staged, ...profiles]) {
        final until = identical(profile, staged) ? primaryUntil : profile.recoveryUntil;
        if (until == null || !profile.materializedForRuntime || profile.routeMode != staged.routeMode ||
            profile.lanScopeVersion != staged.lanScopeVersion || profile.killSwitch != staged.killSwitch ||
            !profile.coreEgressProbeRequired ||
            profile.catalogAppSigners.isNotEmpty || profile.warpPolicy.canEnableRuntime) continue;
        final config = _materializePokrovCoreConfig(profile.configPayload, profile.warpPolicy,
            lanSubnets: profile.lanSubnets, killSwitch: profile.killSwitch, preserveAndroidHostMetadata: !windows, preserveWindowsLocalDpiMetadata: windows, pinWindowsTun: windows);
        if (_profileRequiresRestrictions(jsonDecode(config) as Map)) continue;
        if (windows) {
          final body = '${profile.disableMemoryLimit ? 1 : 0}\n${await _buildWindowsServiceProfileBundle(config) ?? config}';
          final length = utf8.encode(body).length;
          final node = profile.resolvedNodeCode.trim().toLowerCase();
          final source = RegExp(r'^[a-z0-9][a-z0-9_-]{0,19}$').hasMatch(node) ? '@$node\n' : '';
          final header = '\n$source${until.millisecondsSinceEpoch}\n$length\n';
          if (length > _windowsServiceMaximumStageBodyBytes || size + header.length + length > 1024 * 1024) continue;
          bundle..write(header)..write(body);
          size += header.length + length;
        } else {
          rows.add({'config': config, 'node': profile.resolvedNodeCode,
            'until': until.millisecondsSinceEpoch});
        }
      }
    }
    if (digest != _acknowledgedProfileDigest || !identical(staged, _stagedPayload)) return;
    await _runtimeChannel.invokeMethod<bool>('runtimeEngine.configureRecoveryProfiles', windows
        ? {'bundle': bundle.toString()}
        : {'digest': digest, 'until': primaryUntil?.millisecondsSinceEpoch, 'profiles': rows});
  }

  Future<void> configureRecoveryAccess(String digest, RuntimeProfileGrant grant) async {
    if (_stagedRequiresBoundConnect || digest != _acknowledgedProfileDigest ||
        !grant.until.isAfter(DateTime.now().toUtc())) return;
    if (hostPlatform == HostPlatform.windows) {
      final exit = _stagedPayload?.resolvedNodeCode.trim().toLowerCase() ?? '';
      final fields = [digest, grant.capability, grant.until.millisecondsSinceEpoch.toString(),
          grant.accessState, grant.country, grant.node, grant.clientRelease, grant.coreRelease, grant.features,
          if (RegExp(r'^[a-z0-9][a-z0-9_-]{0,19}$').hasMatch(exit)) exit];
      if (fields.any((field) => field.contains('\n'))) return;
      await _runtimeChannel.invokeMethod<bool>('runtimeEngine.configureRecoveryAccess', {'grant': fields.join('\n')});
      return;
    }
    if (hostPlatform != HostPlatform.android) return;
    await _runtimeChannel.invokeMethod<bool>('runtimeEngine.configureRecoveryAccess', {
      'digest': digest, 'capability': grant.capability, 'until': grant.until.millisecondsSinceEpoch,
      'accessState': grant.accessState, 'country': grant.country, 'node': grant.node,
      'clientRelease': grant.clientRelease, 'coreRelease': grant.coreRelease, 'features': grant.features,
    });
  }

  Future<RuntimeSnapshot> _stageManagedProfile(ManagedProfilePayload payload, {
    Future<String> Function(String identityInput, RuntimeSnapshot current)? persistRestrictions,
    bool Function()? operationIsCurrent,
    Future<String> Function(String identityInput, RuntimeSnapshot current)? bindIdentity,
    String? expectedCoreModuleSha256,
    String? replacementRequestId,
  }) async {
    if (!payload.materializedForRuntime) {
      throw PlatformException(code: 'managed_profile_stage_failed');
    }
    if (bindIdentity != null && operationIsCurrent?.call() != true) {
      throw PlatformException(code: 'core_identity_stage_superseded');
    }
    _fetchedSource = payload.source;
    final configPayload = _materializePokrovCoreConfig(
      payload.configPayload,
      payload.warpPolicy,
      lanSubnets: payload.lanSubnets,
      killSwitch: payload.killSwitch,
      preserveAndroidHostMetadata: hostPlatform == HostPlatform.android,
      preserveWindowsLocalDpiMetadata: hostPlatform == HostPlatform.windows,
      pinWindowsTun: hostPlatform == HostPlatform.windows,
    );
    final config = jsonDecode(configPayload) as Map;
    if (persistRestrictions == null && _profileRequiresRestrictions(config)) {
      throw StateError('smart_access_restrictions_required');
    }
    final serviceProfileBundle = hostPlatform == HostPlatform.windows
        ? await _buildWindowsServiceProfileBundle(configPayload)
        : null;
    final resolvedCode = payload.resolvedNodeCode.trim().toLowerCase();
    SmartConnectNode? displayNode;
    for (final node
        in payload.smartConnect?.shortlist ?? const <SmartConnectNode>[]) {
      if (displayNode == null ||
          (resolvedCode.isNotEmpty &&
              node.code.trim().toLowerCase() == resolvedCode)) {
        displayNode = node;
      }
      if (resolvedCode.isNotEmpty &&
          node.code.trim().toLowerCase() == resolvedCode) {
        break;
      }
    }
    String? expectedProfileDigest;
    if (persistRestrictions != null || bindIdentity != null) {
      final current = await snapshot();
      if (operationIsCurrent?.call() != true) throw PlatformException(code: 'smart_access_stage_superseded');
      if (bindIdentity != null) _requireIdentityStageOwner(current, expectedCoreModuleSha256!, operationIsCurrent!);
      if (persistRestrictions != null && current.routingCatalogControlVersion != 4) {
        throw PlatformException(code: 'catalog_native_control_unsupported');
      }
      // These are the existing host digest inputs, after materialization and
      // Windows rule-set bundling. The signed grant's base digest is separate.
      final serviceRouteMode = switch (payload.routeMode) {
        RouteMode.selectedApps => 'selected_apps',
        RouteMode.excludedApps => 'excluded_apps',
        _ => 'device',
      };
      final identityInput = hostPlatform == HostPlatform.windows
          ? '${payload.disableMemoryLimit ? 1 : 0}\n${serviceProfileBundle ?? configPayload}'
          : '${payload.coreEgressProbeRequired ? 1 : 0}\n$serviceRouteMode\n$configPayload';
      if (bindIdentity != null) expectedProfileDigest = await bindIdentity(identityInput, current);
      if (operationIsCurrent?.call() != true) throw PlatformException(code: 'core_identity_stage_superseded');
      if (persistRestrictions != null) {
        final retained = await persistRestrictions(identityInput, current);
        if (expectedProfileDigest != null && retained != expectedProfileDigest) {
          throw PlatformException(code: 'core_identity_stage_binding_mismatch');
        }
        expectedProfileDigest = retained;
      }
      if (operationIsCurrent?.call() != true) throw PlatformException(code: 'smart_access_stage_superseded');
      if (expectedProfileDigest == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedProfileDigest)) {
        throw PlatformException(code: 'smart_access_stage_identity_invalid');
      }
    }
    if (replacementRequestId != null && operationIsCurrent?.call() != true) throw StateError('managed_profile_superseded');
    final hostSnapshot = await _invokeHostSnapshot(
      replacementRequestId == null ? 'runtimeEngine.stageManagedProfile' : 'runtimeEngine.replaceManagedProfile',
      stagedPayload: payload,
      arguments: <String, Object?>{
        if (replacementRequestId != null) 'requestId': replacementRequestId,
        'profileName': payload.profileName,
        'configPayload': configPayload,
        if (expectedProfileDigest != null) 'expectedProfileDigest': expectedProfileDigest,
        if (serviceProfileBundle != null)
          'serviceProfileBundle': serviceProfileBundle,
        'disableMemoryLimit': payload.disableMemoryLimit,
        'materializedForRuntime': true,
        'quickSettingsEligible': payload.quickSettingsEligible,
        if (payload.accessExpiresAt != null)
          'accessExpiresAt': payload.accessExpiresAt!.millisecondsSinceEpoch,
        if (const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform))
          'requiresBoundConnect': bindIdentity != null,
        'lanScopeVersion': payload.lanScopeVersion,
        'coreEgressProbeRequired': payload.coreEgressProbeRequired,
        'routeMode': payload.routeMode.name,
        if (hostPlatform == HostPlatform.android && payload.catalogAppSigners.isNotEmpty) ...{
          'catalogAppDigest': payload.catalogAppDigest,
          'catalogAppExpiresAt': payload.catalogAppExpiresAt,
          'catalogAppSigners': payload.catalogAppSigners,
          'catalogAppLineages': payload.catalogAppLineages,
        },
        'displayCountry': displayNode?.country.trim() ?? '',
        'displayNodeCode': payload.resolvedNodeCode.trim(),
        'displayRouteMode': payload.routeMode.name,
      },
    );
    if (bindIdentity != null) {
      if (hostSnapshot == null) throw StateError('core_identity_stage_unconfirmed');
      _requireIdentityStageOwner(hostSnapshot, expectedCoreModuleSha256!, operationIsCurrent!);
    }
    if (replacementRequestId != null) {
      if (hostSnapshot == null) throw StateError('protected_handoff_unconfirmed');
      _connectSnapshots[hostSnapshot] = replacementRequestId;
      if (hostSnapshot.phase == RuntimePhase.running && hostSnapshot.lastFailureKind == null) {
        _stagedPayload = payload;
        _stagedRequiresBoundConnect = false;
        _acknowledgedProfileDigest = hostSnapshot.stagedProfileDigest;
      }
      return hostSnapshot;
    }
    if (hostSnapshot == null ||
        hostSnapshot.phase != RuntimePhase.configStaged ||
        (expectedProfileDigest != null && hostSnapshot.stagedProfileDigest != expectedProfileDigest) ||
        (hostSnapshot.stagedConfigPath ?? '').isEmpty ||
        ((hostSnapshot.lastFailureKind?.isNotEmpty ?? false) &&
            hostSnapshot.lastFailureKind != 'notification_permission_denied' &&
            !hostSnapshot.isGuardedWindowsStage)) {
      throw PlatformException(code: 'managed_profile_stage_failed');
    }
    _stagedPayload = payload;
    _stagedRequiresBoundConnect = bindIdentity != null;
    _acknowledgedProfileDigest = hostSnapshot.stagedProfileDigest;
    return hostSnapshot;
  }

  @override
  Future<RuntimeSnapshot> invalidateManagedProfile() async {
    _stagedPayload = null;
    _stagedRequiresBoundConnect = false;
    _acknowledgedProfileDigest = null;
    final hostSnapshot = await _invokeHostSnapshot(
      'runtimeEngine.invalidateManagedProfile',
    );
    return hostSnapshot ?? await snapshot();
  }

  @override
  Future<RuntimeSnapshot> connectWithCoreIdentity({
    required String expectedCoreModuleSha256,
    required String expectedProfileDigest,
    String? expectedNetworkContextRef,
    required RuntimeBootClockSnapshot budgetStartedAt,
    required Duration budget,
    required void Function(String requestId) onRequestCreated,
  }) async {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw PlatformException(code: 'core_identity_connect_unavailable');
    }
    if (expectedNetworkContextRef == null || !RegExp(r'^network_[a-f0-9]{32}$').hasMatch(expectedNetworkContextRef)) {
      throw PlatformException(code: 'network_context_unavailable');
    }
    if (_boundConnectRequestId != null) {
      throw PlatformException(code: 'runtime_busy');
    }
    if (_coreModuleDigestFromWire(expectedCoreModuleSha256) == null ||
        _coreModuleDigestFromWire(expectedProfileDigest) == null) {
      throw PlatformException(code: 'invalid_connect_identity');
    }
    final budgetMs = budget.inMilliseconds;
    final deadlineMs = budgetStartedAt.elapsedMilliseconds + budgetMs;
    if (budgetMs <= 0 || budgetMs > 86400000 || deadlineMs > 9007199254740991) {
      throw PlatformException(code: 'invalid_connect_deadline');
    }
    void requireCurrentClock(RuntimeBootClockSnapshot now) {
      if (now.bootRef != budgetStartedAt.bootRef || now.elapsedMilliseconds < budgetStartedAt.elapsedMilliseconds ||
          now.elapsedMilliseconds >= deadlineMs) throw PlatformException(code: 'connect_deadline');
    }
    final random = math.Random.secure();
    final requestId = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    _activeConnectRequestId = requestId;
    final cancellation = Completer<void>();
    final operationSettled = Completer<void>();
    final pending = <Future<void>>[];
    _boundConnectRequestId = requestId;
    _boundConnectCancellation = cancellation;
    _boundConnectDispatched = false;
    _boundConnectOperationSettled = operationSettled.future;
    var deadlineElapsed = false;
    final outerDeadline = Timer(budget, () {
      deadlineElapsed = true;
      if (!cancellation.isCompleted) cancellation.complete();
    });
    Timer? nativeDeadline;
    Future<T> awaitAttempt<T>(Future<T> operation) {
      pending.add(operation.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
      return Future.any<T>([
        operation,
        cancellation.future.then<T>((_) => throw PlatformException(code:
          deadlineElapsed ? 'connect_deadline' : 'operation_cancelled')),
      ]);
    }
    try {
      onRequestCreated(requestId);
      final before = await awaitAttempt(readBootClock());
      requireCurrentClock(before);
      if (_activeConnectRequestId != requestId || cancellation.isCompleted) throw PlatformException(code: 'core_identity_connect_superseded');
      nativeDeadline = Timer(Duration(milliseconds: deadlineMs - before.elapsedMilliseconds), () {
        deadlineElapsed = true;
        if (!cancellation.isCompleted) cancellation.complete();
      });
      // Do not use _invokeHostSnapshot: an ordinary snapshot after a platform
      // error cannot acknowledge identity-bound admission of this invocation.
      _boundConnectDispatched = true;
      final response = await awaitAttempt(_runtimeChannel.invokeMapMethod<String, Object?>(
        'runtimeEngine.connectWithCoreIdentity', {
          'requestId': requestId,
          'expectedCoreModuleSha256': expectedCoreModuleSha256,
          'expectedProfileDigest': expectedProfileDigest,
          'expectedNetworkContextRef': expectedNetworkContextRef,
          'bootRef': budgetStartedAt.bootRef,
          'startedElapsedMs': budgetStartedAt.elapsedMilliseconds,
          'deadlineElapsedMs': deadlineMs,
        },
      ).catchError((Object error) {
        if (error is PlatformException &&
            error.code == 'core_identity_connect_not_dispatched' &&
            _boundConnectRequestId == requestId && _connectStoppedReceipt(error.details, requestId)) {
          _boundConnectDispatched = false;
        }
        throw error;
      }));
      if (response == null || response.length != 3 || response['schema'] is! int ||
          response['schema'] != 1 || response['requestId'] != requestId || response['snapshot'] is! Map) {
        throw PlatformException(code: 'core_identity_connect_unacknowledged');
      }
      final result = _snapshotFromHostMap(Map<String, Object?>.from(response['snapshot'] as Map));
      requireCurrentClock(await awaitAttempt(readBootClock()));
      if (_activeConnectRequestId != requestId || cancellation.isCompleted || result.coreModuleSha256 != expectedCoreModuleSha256 ||
          result.stagedProfileDigest != expectedProfileDigest ||
          (hostPlatform == HostPlatform.windows && (result.phase != RuntimePhase.running ||
            result.effectiveProfileDigest != expectedProfileDigest))) {
        throw PlatformException(code: 'core_identity_connect_mismatch');
      }
      _connectSnapshots[result] = requestId;
      return result;
    } catch (error) {
      final primary = RuntimeBoundConnectFailure._fromAck(error, requestId,
        _activeConnectRequestId == requestId && _boundConnectRequestId == requestId && !cancellation.isCompleted);
      if (!cancellation.isCompleted) cancellation.complete();
      final stop = _boundConnectDispatched ? _requestConnectStopped(requestId) : Future.value(true);
      await Future.wait(pending);
      final confirmed = await stop;
      if (_boundConnectDispatched && !confirmed) {
        if (primary != null) throw primary._settled(false);
        throw PlatformException(code: 'core_identity_connect_cancel_unconfirmed');
      }
      _releaseBoundConnectRequest(requestId);
      if (primary != null) throw primary._settled(true);
      rethrow;
    } finally {
      outerDeadline.cancel();
      nativeDeadline?.cancel();
      await Future.wait(pending);
      operationSettled.complete();
    }
  }

  @override
  Future<RuntimeSnapshot> connect() async {
    if (_boundConnectRequestId != null) {
      throw StateError('runtime_busy');
    }
    String? requestId;
    if (const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      final random = math.Random.secure();
      requestId = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      _activeConnectRequestId = requestId;
    }
    final hostSnapshot = await _invokeHostSnapshot('runtimeEngine.connect',
      arguments: requestId == null ? null : {'requestId': requestId});
    final result = hostSnapshot ?? await snapshot();
    if (requestId != null) _connectSnapshots[result] = requestId;
    return result;
  }

  @override
  Future<RuntimeSnapshot> disconnect() async {
    final boundRequestId = _boundConnectRequestId;
    if (boundRequestId != null) {
      if (!await cancelAndConfirmConnectStopped(boundRequestId)) throw StateError('connect_cancel_unconfirmed');
      final settled = await snapshot();
      // Windows exact cancellation can leave the fail-closed network guard.
      if (hostPlatform != HostPlatform.windows || !settled.protectionRetained ||
          settled.phase == RuntimePhase.running || settled.connectionPending ||
          _activeConnectRequestId != null) return settled;
    }
    final hostSnapshot = await _invokeHostSnapshot('runtimeEngine.disconnect');
    return hostSnapshot ?? await snapshot();
  }

  @override
  Future<WarpApplyResult> applyWarp({required bool enabled}) async {
    final staged = _stagedPayload;
    if (staged == null) {
      return const WarpApplyResult.notApplied(reason: 'no_staged_profile');
    }
    if (_stagedRequiresBoundConnect) {
      return const WarpApplyResult.notApplied(reason: 'core_identity_restage_required');
    }
    final basePolicy = staged.warpPolicy.canOfferRuntime
        ? staged.warpPolicy
        : WarpRuntimePolicy.clientLocalDefault;
    final nextPolicy = basePolicy
        .withClientLocalDefaults()
        .withUserConsent(enabled)
        .copyWith(state: enabled ? 'consented' : 'revoked');
    final nextPayload = staged.copyWith(warpPolicy: nextPolicy);
    final configPayload = _materializePokrovCoreConfig(
      staged.configPayload,
      nextPolicy,
      lanSubnets: nextPayload.lanSubnets,
      killSwitch: nextPayload.killSwitch,
      preserveAndroidHostMetadata: hostPlatform == HostPlatform.android,
      preserveWindowsLocalDpiMetadata: hostPlatform == HostPlatform.windows,
      pinWindowsTun: hostPlatform == HostPlatform.windows,
    );
    final config = jsonDecode(configPayload) as Map;
    if (_profileRequiresRestrictions(config)) {
      // Changing a leased profile needs fresh preparation and its durable
      // restriction binding; the ordinary WARP rewrite cannot preserve either.
      return const WarpApplyResult.notApplied(reason: 'smart_access_restage_required');
    }
    final serviceProfileBundle = hostPlatform == HostPlatform.windows
        ? await _buildWindowsServiceProfileBundle(configPayload)
        : null;
    final response = await _invokeHostMap(
      'runtimeEngine.applyWarp',
      arguments: <String, Object?>{
        'enabled': enabled,
        'configPayload': configPayload,
        if (serviceProfileBundle != null)
          'serviceProfileBundle': serviceProfileBundle,
      },
    );
    final result = response == null
        ? const WarpApplyResult.notApplied(reason: 'host_bridge_unavailable')
        : WarpApplyResult.fromMap(response);
    if (result.applied) {
      _stagedPayload = nextPayload;
    }
    return result;
  }

  @override
  Future<RuntimeLiveStats> liveStats() async {
    final response = await _invokeHostMap('runtimeEngine.liveStats');
    return response == null
        ? const RuntimeLiveStats.unavailable()
        : RuntimeLiveStats.fromMap(response);
  }

  Future<Map<String, int>?> checkServices(String profileDigest) async {
    if (hostPlatform != HostPlatform.android && hostPlatform != HostPlatform.windows) return null;
    try {
      final raw = await _runtimeChannel.invokeMethod<String>(
        'runtimeEngine.checkServices', {'profileDigest': profileDigest},
      );
      if (raw == null || raw.isEmpty) return null;
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic> || data.isEmpty ||
          !data.values.every((v) => v is int && (v == 0 || v >= 100 && v <= 599))) return null;
      return Map<String, int>.from(data);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<RuntimeConnectionSpeed?> measureConnectionSpeed(String profileDigest) async {
    if (hostPlatform != HostPlatform.android && hostPlatform != HostPlatform.windows) return null;
    try {
      final response = await _runtimeChannel.invokeMethod<String>(
        'runtimeEngine.connectionSpeedTest',
        {'profileDigest': profileDigest},
      );
      if (response == null || response.isEmpty) return null;
      final result = jsonDecode(response);
      if (result case {
        'latency_ms': final num latency,
        'download_mbps': final num download,
        'upload_mbps': final num upload,
      }) {
        if ([latency, download, upload].every((value) => value.isFinite && value > 0)) {
          return RuntimeConnectionSpeed(latencyMs: latency.toDouble(),
              downloadMbps: download.toDouble(), uploadMbps: upload.toDouble());
        }
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<RuntimePushToken> pushToken() async {
    final response = await _invokeHostMap('runtimeEngine.pushToken');
    return response == null
        ? const RuntimePushToken.unavailable()
        : RuntimePushToken.fromMap(response);
  }

  Future<Map<String, Object?>?> _invokeHostMap(
    String method, {
    Map<String, Object?>? arguments,
  }) async {
    if (!hostPlatform.isRuntimeBridgeTarget) {
      return null;
    }

    try {
      return await _runtimeChannel.invokeMapMethod<String, Object?>(
        method,
        arguments,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<RuntimeSnapshot?> _invokeHostSnapshot(
    String method, {
    Map<String, Object?>? arguments,
    ManagedProfilePayload? stagedPayload,
  }) async {
    if (!hostPlatform.isRuntimeBridgeTarget) {
      return null;
    }

    try {
      final response = await _runtimeChannel.invokeMapMethod<String, Object?>(
        method,
        arguments,
      );
      if (response == null) {
        return null;
      }

      return _snapshotFromHostMap(response, stagedPayload: stagedPayload);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      // An older snapshot cannot acknowledge a failed profile mutation.
      if (method == 'runtimeEngine.stageManagedProfile') {
        if (hostPlatform == HostPlatform.windows &&
            RuntimeBoundConnectFailure._nativeFailureKinds.contains(error.code)) {
          throw PlatformException(code: error.code);
        }
        return null;
      }
      if (method != 'runtimeEngine.snapshot') {
        final fallback = await _trySnapshotAfterPlatformError();
        if (fallback != null) {
          return fallback;
        }
      }
      return RuntimeSnapshot(
        hostPlatform: hostPlatform,
        lane: runtimeLane,
        phase: RuntimePhase.artifactMissing,
        artifactDirectory: null,
        coreBinaryPath: null,
        helperBinaryPath: null,
        stagedConfigPath: null,
        supportsLiveConnect: true,
        canInitialize: true,
        canConnect: false,
        message: _publicRuntimeMessage(
          phase: RuntimePhase.artifactMissing,
          hostBridgeUnavailable: true,
        ),
      );
    }
  }

  Future<RuntimeSnapshot?> _trySnapshotAfterPlatformError() async {
    try {
      final fallback = await _runtimeChannel.invokeMapMethod<String, Object?>(
        'runtimeEngine.snapshot',
      );
      if (fallback == null) {
        return null;
      }
      return _snapshotFromHostMap(fallback);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  RuntimeSnapshot _snapshotFromHostMap(
    Map<String, Object?> response, {
    ManagedProfilePayload? stagedPayload,
  }) {
    final hostDiagnostics = _readObjectMap(response['hostDiagnostics']);
    final phase = _runtimePhaseFromWireValue(response['phase']);
    final defaultNetworkInterface = _publicNetworkInterface(
      _firstNonEmptyString(
        response,
        hostDiagnostics,
        const [
          'defaultNetworkInterface',
          'default_network_interface',
          'defaultInterface',
          'default_interface',
        ],
      ),
    );
    final defaultNetworkIndex = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'defaultNetworkIndex',
        'default_network_index',
      ],
    );
    final dnsReady = _firstBoolValue(
      response,
      hostDiagnostics,
      const [
        'dnsReady',
        'dns_ready',
      ],
    );
    final coreEgressValidated = _firstBoolValue(
      response,
      hostDiagnostics,
      const [
        'coreEgressValidated',
        'core_egress_validated',
      ],
    );
    final coreEgressValidationRequired = _firstBoolValue(
      response,
      hostDiagnostics,
      const [
        'coreEgressValidationRequired',
        'core_egress_validation_required',
      ],
    );
    final lastFailureKind = _publicRuntimeFailureKind(
      _firstNonEmptyString(
        response,
        hostDiagnostics,
        const [
          'lastFailureKind',
          'last_failure_kind',
          'failureKind',
          'failure_kind',
        ],
      ),
    );
    final guardCode = response['guardFailureCode'];
    final lastStopReason = _publicRuntimeStopReason(
      _firstNonEmptyString(
        response,
        hostDiagnostics,
        const [
          'lastStopReason',
          'last_stop_reason',
          'stopReason',
          'stop_reason',
        ],
      ),
    );
    final rawSafeProtocolDiagnosticOccurrence = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'safeProtocolDiagnosticOccurrence',
        'safe_protocol_diagnostic_occurrence',
      ],
    );
    final safeProtocolDiagnosticOccurrence =
        rawSafeProtocolDiagnosticOccurrence != null &&
                rawSafeProtocolDiagnosticOccurrence >= 1 &&
                rawSafeProtocolDiagnosticOccurrence <= 4
            ? rawSafeProtocolDiagnosticOccurrence
            : null;
    final safeProtocolDiagnosticCode = safeProtocolDiagnosticOccurrence == null
        ? null
        : _publicAwgSafeDiagnosticCode(
            _firstNonEmptyString(
              response,
              hostDiagnostics,
              const [
                'safeProtocolDiagnosticCode',
                'safe_protocol_diagnostic_code',
              ],
            ),
          );
    final ipv4RouteCount = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'ipv4RouteCount',
        'ipv4_route_count',
      ],
    );
    final ipv6RouteCount = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'ipv6RouteCount',
        'ipv6_route_count',
      ],
    );
    final includePackageCount = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'includePackageCount',
        'include_package_count',
      ],
    );
    final excludePackageCount = _firstIntValue(
      response,
      hostDiagnostics,
      const [
        'excludePackageCount',
        'exclude_package_count',
      ],
    );
    final connectionPending = _firstBoolValue(
          response,
          hostDiagnostics,
          const ['connectionPending', 'connection_pending'],
        ) ??
        false;
    final hostHealth = _runtimeHostHealthFromWireValue(
      _firstDefinedValue(
        response,
        hostDiagnostics,
        const ['hostHealth', 'host_health', 'health'],
      ),
    );
    final dnsState = _runtimeDiagnosticStateFromWireValue(
      _firstDefinedValue(
        response,
        hostDiagnostics,
        const ['dnsState', 'dns_state', 'dnsStatus', 'dns_status', 'dns'],
      ),
    );
    final uplinkState = _runtimeDiagnosticStateFromWireValue(
      _firstDefinedValue(
        response,
        hostDiagnostics,
        const [
          'uplinkState',
          'uplink_state',
          'uplinkStatus',
          'uplink_status',
          'uplink',
        ],
      ),
    );
    final resolvedDnsState = dnsState == RuntimeDiagnosticState.unknown
        ? _deriveDnsState(
            phase: phase,
            dnsReady: dnsReady,
            lastFailureKind: lastFailureKind,
          )
        : dnsState;
    final resolvedUplinkState = uplinkState == RuntimeDiagnosticState.unknown
        ? _deriveUplinkState(
            phase: phase,
            defaultNetworkInterface: defaultNetworkInterface,
            defaultNetworkIndex: defaultNetworkIndex,
            lastFailureKind: lastFailureKind,
          )
        : uplinkState;
    final resolvedHostHealth = hostHealth == RuntimeHostHealth.unknown
        ? _deriveHostHealth(
            phase: phase,
            dnsState: resolvedDnsState,
            uplinkState: resolvedUplinkState,
            lastFailureKind: lastFailureKind,
          )
        : hostHealth;
    final derivedDiagnosticsSummary = _deriveDiagnosticsSummary(
      phase: phase,
      hostHealth: resolvedHostHealth,
      dnsState: resolvedDnsState,
      uplinkState: resolvedUplinkState,
      defaultNetworkInterface: defaultNetworkInterface,
      dnsReady: dnsReady,
      lastFailureKind: lastFailureKind,
      ipv4RouteCount: ipv4RouteCount,
      ipv6RouteCount: ipv6RouteCount,
      includePackageCount: includePackageCount,
      excludePackageCount: excludePackageCount,
    );
    final localDpiSummary = hostPlatform == HostPlatform.android && phase == RuntimePhase.running
        ? _androidLocalDpiAggregate(response['hostDiagnosticsSummary']) : null;
    final hostDiagnosticsSummary = localDpiSummary == null ? derivedDiagnosticsSummary
        : '${derivedDiagnosticsSummary == null ? '' : '$derivedDiagnosticsSummary | '}$localDpiSummary';
    final stagedDigest =
        _profileDigestFromWire(response['stagedProfileDigest']);
    final effectiveDigest =
        _profileDigestFromWire(response['effectiveProfileDigest']);
    final stagedSource = stagedPayload != null
        ? (phase == RuntimePhase.configStaged && stagedDigest != null
            ? stagedPayload.source
            : null)
        : (stagedDigest != null && stagedDigest == _acknowledgedProfileDigest
            ? _stagedPayload?.source
            : null);
    final effectiveSource = phase == RuntimePhase.running &&
            coreEgressValidated == true &&
            effectiveDigest != null &&
            effectiveDigest == _acknowledgedProfileDigest &&
            stagedDigest == effectiveDigest
        ? _stagedPayload?.source
        : null;
    final transportLeaseActive = response['transportLeaseActive'] is bool
        ? response['transportLeaseActive'] as bool : null;
    final transportProofPending = response.containsKey('transportProofPending')
        ? response['transportProofPending'] != false ||
            (transportLeaseActive == true && _boundConnectRequestId == null)
        : null;
    final fullProof = phase == RuntimePhase.running && transportProofPending != true &&
        resolvedHostHealth == RuntimeHostHealth.healthy &&
        resolvedDnsState == RuntimeDiagnosticState.healthy &&
        resolvedUplinkState == RuntimeDiagnosticState.healthy &&
        dnsReady != false && coreEgressValidated == true;
    if (hostPlatform == HostPlatform.android) {
      final wireTime = response['coreEgressValidatedAt'];
      final nativeTime = wireTime is String ? DateTime.tryParse(wireTime) : null;
      _proofObservedAt = fullProof && effectiveDigest != null &&
              nativeTime != null && nativeTime.isUtc &&
              !nativeTime.isAfter(DateTime.now().toUtc())
          ? nativeTime : null;
    } else {
      if (!fullProof || _lastProofDigest != effectiveDigest) {
        _proofObservedAt = null;
      }
      if (fullProof && _previousFullProof == false) {
        _proofObservedAt = DateTime.now().toUtc();
      }
    }
    _previousFullProof = fullProof;
    _lastProofDigest = effectiveDigest;
    return RuntimeSnapshot(
      hostPlatform: hostPlatform,
      lane: runtimeLane,
      phase: phase,
      artifactDirectory: response['artifactDirectory'] as String?,
      coreBinaryPath: response['coreBinaryPath'] as String?,
      helperBinaryPath: response['helperBinaryPath'] as String?,
      stagedConfigPath: response['stagedConfigPath'] as String?,
      stagedProfileDigest: stagedDigest,
      effectiveProfileDigest: effectiveDigest,
      temporaryCountry: hostPlatform == HostPlatform.windows && fullProof &&
              response['protectionRetained'] != true && effectiveDigest != null && effectiveDigest == stagedDigest &&
              response['profileIdentityOrigin'] == 'windows_service_stage_request_sha256' &&
              response['temporaryCountry'] is String && response['temporaryCountry'] != 'ZZ' &&
              RegExp(r'^[A-Z]{2}$').hasMatch(response['temporaryCountry'] as String)
          ? response['temporaryCountry'] as String : null,
      activeDisplayNodeCode: hostPlatform == HostPlatform.android && fullProof &&
              response['protectionRetained'] != true && effectiveDigest != null &&
              effectiveDigest == stagedDigest &&
              response['profileIdentityOrigin'] == 'android_private_stage_request_sha256' &&
              response['activeDisplayNodeCode'] is String &&
              RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(response['activeDisplayNodeCode'] as String)
          ? response['activeDisplayNodeCode'] as String : null,
      fetchedProfileSource: _fetchedSource,
      stagedProfileSource: stagedSource,
      effectiveProfileSource: effectiveSource,
      proofObservedAt: _proofObservedAt,
      profileIdentityOrigin: const {
        'windows_service_stage_request_sha256',
        'android_private_stage_request_sha256',
      }.contains(response['profileIdentityOrigin'])
          ? response['profileIdentityOrigin'] as String
          : null,
      supportsLiveConnect: response['supportsLiveConnect'] as bool? ?? false,
      canInitialize: response['canInitialize'] as bool? ?? false,
      canConnect: response['canConnect'] as bool? ?? false,
      message: _publicRuntimeMessage(
        phase: phase,
        failureKind: lastFailureKind,
      ),
      hostHealth: resolvedHostHealth,
      dnsState: resolvedDnsState,
      uplinkState: resolvedUplinkState,
      hostDiagnosticsSummary: hostDiagnosticsSummary,
      defaultNetworkInterface: defaultNetworkInterface,
      defaultNetworkIndex: null,
      dnsReady: dnsReady,
      coreEgressValidated: coreEgressValidated,
      protectionRetained: response['protectionRetained'] == true,
      coreEgressValidationRequired: coreEgressValidationRequired,
      lastFailureKind: lastFailureKind,
      lastStopReason: lastStopReason,
      guardFailureCode: hostPlatform == HostPlatform.windows && lastFailureKind == 'transition_guard_failed' &&
          guardCode is String && RegExp(r'^[SF](?:[0-9]|1[0-2])-[0-9]{1,10}$').hasMatch(guardCode)
          ? guardCode : null,
      egressProbeObservation: hostPlatform == HostPlatform.windows &&
          (lastFailureKind?.startsWith('core_egress_') ?? false)
          ? runtimeEgressProbeObservationFromWire(response['egressProbeObservation']) : null,
      safeProtocolDiagnosticCode: safeProtocolDiagnosticCode,
      safeProtocolDiagnosticOccurrence: safeProtocolDiagnosticCode == null
          ? null
          : safeProtocolDiagnosticOccurrence,
      ipv4RouteCount: ipv4RouteCount,
      ipv6RouteCount: ipv6RouteCount,
      includePackageCount: includePackageCount,
      excludePackageCount: excludePackageCount,
      connectionPending: connectionPending,
      vpnPermissionPending: response['vpnPermissionPending'] == true,
      startAfterPermissionAgeMs: _coerceInt(response['startAfterPermissionAgeMs']),
      transportProofPending: transportProofPending,
      transportLeaseActive: transportLeaseActive,
      transportCapabilities: const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase)
          ? RuntimeTransportCapabilities.fromWire(response['transportCapabilitiesJson']) : null,
      slipstreamClientReady: const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase) &&
          response['slipstreamClientReady'] == true,
      coreModuleSha256: const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase)
          ? _coreModuleDigestFromWire(response['coreModuleSha256']) : null,
      coreVersion: const {RuntimePhase.initialized, RuntimePhase.configStaged, RuntimePhase.running}.contains(phase) &&
              response['coreVersion'] is String &&
              RegExp(r'^\d+\.\d+\.\d+$').hasMatch(response['coreVersion'] as String)
          ? response['coreVersion'] as String : null,
      routingCatalogWindowVersion:
          response['routingCatalogWindowVersion'] is int &&
                  response['routingCatalogWindowVersion'] == 1 ? 1 : 0,
      smartAccessLeaseVersion:
          response['smartAccessLeaseVersion'] is int &&
                  response['smartAccessLeaseVersion'] == 1 ? 1 : 0,
      smartAccessRuntimeControlVersion: response['smartAccessRuntimeControlVersion'] == 1 &&
              const {2, 3, 4}.contains(response['routingCatalogControlVersion']) ? 1 : 0,
      windowsLocalDpiAdmissionVersion: hostPlatform == HostPlatform.windows &&
          response['windowsLocalDpiAdmissionVersion'] == 1 ? 1 : 0,
      windowsLocalDpiRuntime: hostPlatform == HostPlatform.windows &&
              !connectionPending && transportProofPending != true
          ? WindowsLocalDpiRuntime.fromWire(response['windowsLocalDpiRuntime'])
          : null,
      routingCatalogControlVersion:
          response['routingCatalogControlVersion'] is int &&
                  const {1, 2, 3, 4}.contains(response['routingCatalogControlVersion']) &&
                  response['routingCatalogWindowVersion'] == 1 &&
                  (response['routingCatalogControlVersion'] == 1 || response['smartAccessLeaseVersion'] == 1)
              ? response['routingCatalogControlVersion']! as int : 0,
    );
  }

  String? _profileDigestFromWire(Object? value) =>
      value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value)
          ? value
          : null;

  RuntimePhase _runtimePhaseFromWireValue(Object? value) {
    switch (value) {
      case 'artifactReady':
        return RuntimePhase.artifactReady;
      case 'initialized':
        return RuntimePhase.initialized;
      case 'configStaged':
        return RuntimePhase.configStaged;
      case 'running':
        return RuntimePhase.running;
      case 'artifactMissing':
      default:
        return RuntimePhase.artifactMissing;
    }
  }

  RuntimeHostHealth _runtimeHostHealthFromWireValue(Object? value) {
    switch (value) {
      case 'healthy':
      case 'ok':
      case 'clean':
        return RuntimeHostHealth.healthy;
      case 'degraded':
      case 'warning':
      case 'warnings':
        return RuntimeHostHealth.degraded;
      default:
        return RuntimeHostHealth.unknown;
    }
  }

  RuntimeDiagnosticState _runtimeDiagnosticStateFromWireValue(Object? value) {
    switch (value) {
      case 'healthy':
      case 'ok':
      case 'clean':
        return RuntimeDiagnosticState.healthy;
      case 'degraded':
      case 'warning':
      case 'warnings':
        return RuntimeDiagnosticState.degraded;
      default:
        return RuntimeDiagnosticState.unknown;
    }
  }

  Map<String, Object?> _readObjectMap(Object? value) {
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map) {
      return value.map(
        (key, item) => MapEntry(key.toString(), item),
      );
    }
    return const <String, Object?>{};
  }

  Object? _firstDefinedValue(
    Map<String, Object?> topLevel,
    Map<String, Object?> nested,
    List<String> keys,
  ) {
    for (final key in keys) {
      if (topLevel.containsKey(key) && topLevel[key] != null) {
        return topLevel[key];
      }
      if (nested.containsKey(key) && nested[key] != null) {
        return nested[key];
      }
    }
    return null;
  }

  String? _firstNonEmptyString(
    Map<String, Object?> topLevel,
    Map<String, Object?> nested,
    List<String> keys,
  ) {
    for (final key in keys) {
      final topValue = topLevel[key]?.toString().trim() ?? '';
      if (topValue.isNotEmpty) {
        return topValue;
      }
      final nestedValue = nested[key]?.toString().trim() ?? '';
      if (nestedValue.isNotEmpty) {
        return nestedValue;
      }
    }
    return null;
  }

  int? _firstIntValue(
    Map<String, Object?> topLevel,
    Map<String, Object?> nested,
    List<String> keys,
  ) {
    for (final key in keys) {
      final topValue = _coerceInt(topLevel[key]);
      if (topValue != null) {
        return topValue;
      }
      final nestedValue = _coerceInt(nested[key]);
      if (nestedValue != null) {
        return nestedValue;
      }
    }
    return null;
  }

  bool? _firstBoolValue(
    Map<String, Object?> topLevel,
    Map<String, Object?> nested,
    List<String> keys,
  ) {
    for (final key in keys) {
      final topValue = _coerceBool(topLevel[key]);
      if (topValue != null) {
        return topValue;
      }
      final nestedValue = _coerceBool(nested[key]);
      if (nestedValue != null) {
        return nestedValue;
      }
    }
    return null;
  }

  int? _coerceInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse(value?.toString() ?? '');
  }

  bool? _coerceBool(Object? value) {
    if (value is bool) {
      return value;
    }
    switch (value?.toString().trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
      case 'ready':
      case 'healthy':
        return true;
      case 'false':
      case '0':
      case 'no':
      case 'waiting':
      case 'degraded':
        return false;
      default:
        return null;
    }
  }

  RuntimeHostHealth _deriveHostHealth({
    required RuntimePhase phase,
    required RuntimeDiagnosticState dnsState,
    required RuntimeDiagnosticState uplinkState,
    required String? lastFailureKind,
  }) {
    if (phase != RuntimePhase.running) {
      return RuntimeHostHealth.unknown;
    }
    if (dnsState == RuntimeDiagnosticState.degraded ||
        uplinkState == RuntimeDiagnosticState.degraded ||
        (lastFailureKind?.trim().isNotEmpty ?? false)) {
      return RuntimeHostHealth.degraded;
    }
    if (dnsState == RuntimeDiagnosticState.healthy &&
        uplinkState == RuntimeDiagnosticState.healthy) {
      return RuntimeHostHealth.healthy;
    }
    return RuntimeHostHealth.unknown;
  }

  RuntimeDiagnosticState _deriveDnsState({
    required RuntimePhase phase,
    required bool? dnsReady,
    required String? lastFailureKind,
  }) {
    if (phase != RuntimePhase.running) {
      return RuntimeDiagnosticState.unknown;
    }
    if (_isDnsFailureKind(lastFailureKind)) {
      return RuntimeDiagnosticState.degraded;
    }
    if (dnsReady == true) {
      return RuntimeDiagnosticState.healthy;
    }
    if (dnsReady == false) {
      return RuntimeDiagnosticState.degraded;
    }
    return RuntimeDiagnosticState.unknown;
  }

  RuntimeDiagnosticState _deriveUplinkState({
    required RuntimePhase phase,
    required String? defaultNetworkInterface,
    required int? defaultNetworkIndex,
    required String? lastFailureKind,
  }) {
    if (phase != RuntimePhase.running) {
      return RuntimeDiagnosticState.unknown;
    }
    if (_isUplinkFailureKind(lastFailureKind)) {
      return RuntimeDiagnosticState.degraded;
    }
    if ((defaultNetworkInterface?.trim().isNotEmpty ?? false) &&
        defaultNetworkIndex != null &&
        defaultNetworkIndex >= 0) {
      return RuntimeDiagnosticState.healthy;
    }
    if ((defaultNetworkInterface?.trim().isNotEmpty ?? false) ||
        defaultNetworkIndex != null) {
      return RuntimeDiagnosticState.degraded;
    }
    return RuntimeDiagnosticState.degraded;
  }

  bool _isDnsFailureKind(String? value) {
    final normalized = value?.trim().toLowerCase() ?? '';
    return normalized.startsWith('resolver_') ||
        normalized.startsWith('dns_') ||
        normalized.startsWith('default_network_');
  }

  bool _isUplinkFailureKind(String? value) {
    final normalized = value?.trim().toLowerCase() ?? '';
    return normalized.startsWith('default_network_');
  }

  String? _androidLocalDpiAggregate(Object? value) {
    if (value is! String) return null;
    final parts = value.split(' | ').where((part) => part.startsWith('Локальный DPI:')).toList();
    if (parts.length != 1 || parts.single.length > 512) return null;
    final summary = parts.single;
    if (summary == 'Локальный DPI: наблюдение недоступно') return summary;
    if (summary == 'Локальный DPI: naive_fallback_vpn') {
      return 'Локальный DPI: для выбранных сервисов используется VPN. Для прямого доступа выбери VLESS Reality.';
    }
    const reason = r'(?:connect_timeout_ipv4|connect_timeout_ipv6|connect_error_ipv4|connect_error_ipv6|early_read|early_write)';
    const earlyReadCause = r'(?:timeout|remote_closed|reset|other)';
    final shape = RegExp(r'^Локальный DPI: готово \d{1,20}, ожидание \d{1,20}, сбой \d{1,20}, отключено \d{1,20}; '
        r'TCP напрямую \d{1,20}, через VPN \d{1,20}; отклонено соединений QUIC \d{1,20}'
        '(?:; причина $reason(?:, $reason)*)?'
        '(?: · early_read_cause=$earlyReadCause(?:, $earlyReadCause)*)?\$');
    return shape.hasMatch(summary) ? summary : null;
  }

  String? _deriveDiagnosticsSummary({
    required RuntimePhase phase,
    required RuntimeHostHealth hostHealth,
    required RuntimeDiagnosticState dnsState,
    required RuntimeDiagnosticState uplinkState,
    required String? defaultNetworkInterface,
    required bool? dnsReady,
    required String? lastFailureKind,
    required int? ipv4RouteCount,
    required int? ipv6RouteCount,
    required int? includePackageCount,
    required int? excludePackageCount,
  }) {
    if (phase != RuntimePhase.running) {
      return null;
    }

    final details = <String>[
      if ((defaultNetworkInterface?.trim().isNotEmpty ?? false))
        'Сеть доступна'
      else if (uplinkState == RuntimeDiagnosticState.degraded)
        'Сеть не определена',
      if (dnsReady != null)
        'DNS ${dnsReady ? 'готов' : 'ждет'}'
      else if (dnsState != RuntimeDiagnosticState.unknown)
        'DNS ${RuntimeSnapshot._diagnosticStateLabel(dnsState)}',
      if (ipv4RouteCount != null || ipv6RouteCount != null)
        'Правила v4=${ipv4RouteCount ?? 0} v6=${ipv6RouteCount ?? 0}',
      if ((includePackageCount ?? 0) > 0 || (excludePackageCount ?? 0) > 0)
        'Приложения include=${includePackageCount ?? 0} exclude=${excludePackageCount ?? 0}',
      if ((lastFailureKind?.trim().isNotEmpty ?? false))
        'Последняя ошибка $lastFailureKind',
    ];

    if (details.isEmpty) {
      return switch (hostHealth) {
        RuntimeHostHealth.healthy => 'Диагностика Android без замечаний.',
        RuntimeHostHealth.degraded =>
          'Диагностика Android сообщает предупреждение.',
        RuntimeHostHealth.unknown => null,
      };
    }
    return details.join(' | ');
  }

  Future<_ResolvedMobileArtifacts> _resolveArtifacts() async {
    final platformSegment = switch (hostPlatform) {
      HostPlatform.android => 'android',
      HostPlatform.ios => 'ios',
      HostPlatform.windows || HostPlatform.linux || HostPlatform.macos => '',
    };
    final artifactName = switch (hostPlatform) {
      HostPlatform.android => 'pokrov-core.aar',
      HostPlatform.ios => 'PokrovCore.xcframework',
      HostPlatform.windows || HostPlatform.linux || HostPlatform.macos => '',
    };

    final candidateDirectories = <Directory>{
      if (assetRootOverride != null) Directory(assetRootOverride!),
      if (Platform.environment.containsKey('POKROV_CORE_ROOT'))
        Directory(Platform.environment['POKROV_CORE_ROOT']!),
      Directory.current,
    };

    for (final base in candidateDirectories.toList()) {
      candidateDirectories.addAll([
        Directory(p.join(base.path, platformSegment)),
        Directory(p.join(base.path, 'pokrov-core', platformSegment)),
        Directory(
            p.join(base.path, 'artifacts', 'pokrov-core', platformSegment)),
        Directory(
          p.join(base.path, 'artifacts', 'pokrov-core', defaultCoreTag,
              platformSegment),
        ),
      ]);
    }

    for (final directory in candidateDirectories) {
      final fileSystemEntity = FileSystemEntity.typeSync(
        p.join(directory.path, artifactName),
      );
      if (fileSystemEntity == FileSystemEntityType.notFound) {
        continue;
      }

      return _ResolvedMobileArtifacts(
        artifactDirectory: directory,
        coreArtifact: FileSystemEntity.isDirectorySync(
          p.join(directory.path, artifactName),
        )
            ? Directory(p.join(directory.path, artifactName))
            : File(p.join(directory.path, artifactName)),
      );
    }

    return const _ResolvedMobileArtifacts(
      artifactDirectory: null,
      coreArtifact: null,
    );
  }
}

bool _profileRequiresRestrictions(Map config) {
  if ((config['outbounds'] as List? ?? const []).any(
      (value) => value is Map && value['type'] == 'pokrov-smart-access')) return true;
  for (final section in const ['route', 'dns']) {
    final rules = _runtimeObjectMap(config[section])['rules'];
    if (rules is List && rules.any((rule) => rule is Map && rule.containsKey('pokrov_catalog_window'))) return true;
  }
  return false;
}

const _windowsServiceProfileBundleHeader = 'POKROV_PROFILE_BUNDLE_V1';
const _windowsServiceProfileJsonMarker = 'POKROV_PROFILE_JSON';
const _windowsServiceRuleSetSlotMarker = '__POKROV_RULE_SET_SLOT__';
const _windowsServiceMaximumRuleSets = 8;
const _windowsServiceMaximumRuleSetBytes = 128 * 1024;
const _windowsServiceMaximumRuleSetTotalBytes = 160 * 1024;
const _windowsServiceMaximumStageBodyBytes = 256 * 1024;

Future<String?> _buildWindowsServiceProfileBundle(
  String configPayload,
) async {
  final decoded = jsonDecode(configPayload);
  if (decoded is! Map) {
    throw const FormatException('Windows managed profile must be an object.');
  }
  final config = decoded.map<String, Object?>(
    (key, value) => MapEntry(key.toString(), value),
  );
  final route = Map<String, Object?>.from(
    _runtimeObjectMap(config['route']),
  );
  final rawDefinitions = route['rule_set'];
  if (rawDefinitions is! List) {
    return null;
  }

  final definitions = <Object?>[];
  final assets = <({String name, List<int> bytes})>[];
  var totalBytes = 0;
  for (final rawDefinition in rawDefinitions) {
    final definition = Map<String, Object?>.from(
      _runtimeObjectMap(rawDefinition),
    );
    final isLocal = _runtimeText(definition['type']).toLowerCase() == 'local';
    if (!isLocal) {
      definitions.add(rawDefinition);
      continue;
    }
    if (_runtimeText(definition['format']).toLowerCase() != 'binary' ||
        _runtimeText(definition['path']).isEmpty ||
        assets.length >= _windowsServiceMaximumRuleSets) {
      throw const FormatException(
        'Windows local rule-set bundle is invalid.',
      );
    }
    final bytes = await File(_runtimeText(definition['path'])).readAsBytes();
    if (bytes.isEmpty || bytes.length > _windowsServiceMaximumRuleSetBytes) {
      throw const FormatException(
        'Windows local rule-set asset is outside the bounded size.',
      );
    }
    totalBytes += bytes.length;
    if (totalBytes > _windowsServiceMaximumRuleSetTotalBytes) {
      throw const FormatException(
        'Windows local rule-set bundle is outside the bounded size.',
      );
    }
    final name = 'ruleset-${assets.length}.srs';
    definition['path'] =
        'data/rule-set/$_windowsServiceRuleSetSlotMarker/$name';
    definitions.add(definition);
    assets.add((name: name, bytes: bytes));
  }
  if (assets.isEmpty) {
    return null;
  }

  route['rule_set'] = definitions;
  config['route'] = route;
  final buffer = StringBuffer()
    ..writeln(_windowsServiceProfileBundleHeader)
    ..writeln(assets.length);
  for (final asset in assets) {
    buffer
      ..writeln(asset.name)
      ..writeln(base64Encode(asset.bytes));
  }
  buffer
    ..writeln(_windowsServiceProfileJsonMarker)
    ..write(jsonEncode(config));
  final bundle = buffer.toString();
  if (utf8.encode(bundle).length > _windowsServiceMaximumStageBodyBytes - 2) {
    throw const FormatException(
      'Windows managed profile bundle is outside the IPC bound.',
    );
  }
  return bundle;
}

extension on HostPlatform {
  bool get isRuntimeBridgeTarget =>
      this == HostPlatform.windows ||
      this == HostPlatform.android ||
      this == HostPlatform.ios;
}

typedef _RuntimeDirectories = ({
  Directory baseDir,
  Directory workingDir,
  Directory tempDir,
  Directory configDir,
});

class _ResolvedArtifacts {
  const _ResolvedArtifacts({
    required this.artifactDirectory,
    required this.coreBinary,
    required this.helperBinary,
  });

  final Directory? artifactDirectory;
  final File? coreBinary;
  final File? helperBinary;
}

class _ResolvedMobileArtifacts {
  const _ResolvedMobileArtifacts({
    required this.artifactDirectory,
    required this.coreArtifact,
  });

  final Directory? artifactDirectory;
  final FileSystemEntity? coreArtifact;
}

abstract interface class DesktopRuntimeBindings {
  String secureFile(String path);

  String setup({
    required String baseDir,
    required String workingDir,
    required String tempDir,
    required int statusPort,
    required bool debug,
  });

  String start({
    required String configPath,
    required bool disableMemoryLimit,
  });

  String stop();
}

enum CoreRuntimeCompatibilityMode { legacyAbi2, negotiated }

class CoreRuntimeCapabilityContract {
  const CoreRuntimeCapabilityContract({
    required this.schemaVersion,
    required this.desktopAbi,
    required this.eventAbi,
    required this.capabilities,
    required this.lifecycleEvents,
    this.routingCatalogWindowVersion = 0,
    this.smartAccessLeaseVersion = 0,
    this.smartAccessRuntimeControlVersion = 0,
    this.routingCatalogControlVersion = 0,
  });

  factory CoreRuntimeCapabilityContract.parse(String encoded) {
    final decoded = jsonDecode(encoded);
    if (decoded is! Map) {
      throw const FormatException(
          'Core capability descriptor must be an object.');
    }
    final json = Map<String, dynamic>.from(decoded);
    return CoreRuntimeCapabilityContract(
      schemaVersion: _requiredInt(json, 'schema_version'),
      desktopAbi: _requiredInt(json, 'desktop_abi'),
      eventAbi: _requiredInt(json, 'event_abi'),
      capabilities: _requiredStringSet(json, 'capabilities'),
      lifecycleEvents: _requiredStringSet(json, 'lifecycle_events'),
      routingCatalogWindowVersion: json.containsKey('routing_catalog_window_version')
          ? _requiredInt(json, 'routing_catalog_window_version') : 0,
      smartAccessLeaseVersion: json.containsKey('smart_access_lease_version')
          ? _requiredInt(json, 'smart_access_lease_version') : 0,
      smartAccessRuntimeControlVersion: json.containsKey('smart_access_runtime_control_version')
          ? _requiredInt(json, 'smart_access_runtime_control_version') : 0,
      routingCatalogControlVersion: json.containsKey('routing_catalog_control_version')
          ? _requiredInt(json, 'routing_catalog_control_version') : 0,
    );
  }

  final int schemaVersion;
  final int desktopAbi;
  final int eventAbi;
  final Set<String> capabilities;
  final Set<String> lifecycleEvents;
  final int routingCatalogWindowVersion;
  final int smartAccessLeaseVersion;
  final int smartAccessRuntimeControlVersion;
  final int routingCatalogControlVersion;

  static int _requiredInt(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! int) {
      throw FormatException('Core capability field $key must be an integer.');
    }
    return value;
  }

  static Set<String> _requiredStringSet(
    Map<String, dynamic> json,
    String key,
  ) {
    final value = json[key];
    if (value is! List || value.any((item) => item is! String)) {
      throw FormatException(
          'Core capability field $key must be a string list.');
    }
    final values = value.cast<String>().toSet();
    if (values.length != value.length) {
      throw FormatException('Core capability field $key contains duplicates.');
    }
    return Set<String>.unmodifiable(values);
  }
}

class CoreRuntimeCompatibilityDecision {
  const CoreRuntimeCompatibilityDecision({
    required this.mode,
    this.contract,
  });

  final CoreRuntimeCompatibilityMode mode;
  final CoreRuntimeCapabilityContract? contract;
}

class CoreRuntimeCompatibility {
  const CoreRuntimeCompatibility._();

  static const supportedDesktopAbi = 2;
  static const supportedCapabilitySchema = 1;
  static const supportedEventAbi = 1;
  static const supportedCapabilities = <String>{
    'bounded_stop_reason',
    'core_start_stop',
    'materialized_profile',
    'secure_profile_file',
    'structured_operational_events',
    'typed_lifecycle_events',
  };
  static const legacyCapabilities = <String>{
    'bounded_stop_reason',
    'core_start_stop',
    'materialized_profile',
    'secure_profile_file',
    'typed_lifecycle_events',
  };
  static const supportedLifecycleEvents = <String>{
    'initialization',
    'profile',
    'core_start',
    'tun',
    'routes',
    'dns',
    'egress',
    'recovery',
    'stop',
  };

  static CoreRuntimeCompatibilityDecision negotiate({
    required int desktopAbi,
    String? descriptorJson,
  }) {
    if (desktopAbi != supportedDesktopAbi) {
      throw UnsupportedError(
          'Unsupported POKROV Core desktop ABI: $desktopAbi');
    }
    if (descriptorJson == null) {
      return const CoreRuntimeCompatibilityDecision(
        mode: CoreRuntimeCompatibilityMode.legacyAbi2,
      );
    }

    final contract = CoreRuntimeCapabilityContract.parse(descriptorJson);
    if (contract.schemaVersion != supportedCapabilitySchema ||
        contract.desktopAbi != desktopAbi ||
        contract.eventAbi != supportedEventAbi ||
        !const {0, 1}.contains(contract.routingCatalogWindowVersion) ||
        !const {0, 1}.contains(contract.smartAccessLeaseVersion) ||
        (contract.smartAccessLeaseVersion == 1 && contract.routingCatalogWindowVersion != 1) ||
        !const {0, 1, 2, 3, 4}.contains(contract.routingCatalogControlVersion) ||
        (contract.routingCatalogControlVersion != 0 && contract.routingCatalogWindowVersion != 1) ||
        (contract.routingCatalogControlVersion >= 2 && contract.smartAccessLeaseVersion != 1) ||
        !const {0, 1}.contains(contract.smartAccessRuntimeControlVersion) ||
        (contract.smartAccessRuntimeControlVersion == 1 && contract.routingCatalogControlVersion != 4) ||
        !(_sameSet(contract.capabilities, supportedCapabilities) ||
            _sameSet(contract.capabilities, legacyCapabilities)) ||
        !_sameSet(contract.lifecycleEvents, supportedLifecycleEvents)) {
      throw UnsupportedError(
        'Unsupported POKROV Core capability or lifecycle event contract.',
      );
    }
    return CoreRuntimeCompatibilityDecision(
      mode: CoreRuntimeCompatibilityMode.negotiated,
      contract: contract,
    );
  }

  static bool _sameSet(Set<String> left, Set<String> right) =>
      left.length == right.length && left.containsAll(right);
}

class _PokrovCoreBindingsLoader {
  static DesktopRuntimeBindings load(String libraryPath) {
    final dynamicLibrary = DynamicLibrary.open(libraryPath);
    final pokrovCoreAbi = _pokrovCoreAbiVersion(dynamicLibrary);
    if (pokrovCoreAbi == null) {
      throw UnsupportedError(
        'Unrecognized runtime binary. '
        'The POKROV Core ABI marker is missing.',
      );
    }
    final descriptorJson = _pokrovCoreCapabilitiesJson(dynamicLibrary);
    try {
      CoreRuntimeCompatibility.negotiate(
        desktopAbi: pokrovCoreAbi,
        descriptorJson: descriptorJson,
      );
    } on FormatException {
      throw UnsupportedError(
        'The POKROV Core capability descriptor is malformed.',
      );
    }
    return _PokrovCoreBindings.load(dynamicLibrary, libraryPath);
  }

  static int? _pokrovCoreAbiVersion(DynamicLibrary dynamicLibrary) {
    try {
      final version =
          dynamicLibrary.lookupFunction<Int32 Function(), int Function()>(
              'pokrovCoreAbiVersion');
      return version();
    } on ArgumentError {
      return null;
    }
  }

  static String? _pokrovCoreCapabilitiesJson(
    DynamicLibrary dynamicLibrary,
  ) {
    late final Pointer<Char> Function() capabilities;
    try {
      capabilities = dynamicLibrary.lookupFunction<Pointer<Char> Function(),
          Pointer<Char> Function()>('pokrovCoreCapabilities');
    } on ArgumentError {
      return null;
    }

    late final void Function(Pointer<Char>) freeString;
    try {
      freeString = dynamicLibrary.lookupFunction<Void Function(Pointer<Char>),
          void Function(Pointer<Char>)>('freeString');
    } on ArgumentError {
      throw UnsupportedError(
        'The POKROV Core descriptor has no compatible string release symbol.',
      );
    }

    final pointer = capabilities();
    if (pointer == nullptr) {
      throw UnsupportedError('The POKROV Core capability descriptor is empty.');
    }
    try {
      return pointer.cast<Utf8>().toDartString();
    } finally {
      freeString(pointer);
    }
  }
}

class _PokrovCoreBindings implements DesktopRuntimeBindings, RuntimeTransportCapabilitySource {
  _PokrovCoreBindings._({
    required Pointer<Char> Function(
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      Pointer<Char>,
      int,
      bool,
    ) setup,
    required Pointer<Char> Function(Pointer<Char>, bool) start,
    required Pointer<Char> Function() stop,
    required Pointer<Char> Function(Pointer<Char>) secureFile,
    required void Function(Pointer<Char>) freeString,
    required this.transportCapabilities,
    required Pointer<Char> Function(Pointer<Char>)? setSlipstreamClientPath,
    required String? slipstreamClientPath,
  })  : _setup = setup,
        _start = start,
        _stop = stop,
        _secureFile = secureFile,
        _freeString = freeString,
        _setSlipstreamClientPath = setSlipstreamClientPath,
        _slipstreamClientPath = slipstreamClientPath;

  final Pointer<Char> Function(
    Pointer<Char>,
    Pointer<Char>,
    Pointer<Char>,
    int,
    Pointer<Char>,
    Pointer<Char>,
    int,
    bool,
  ) _setup;
  final Pointer<Char> Function(Pointer<Char>, bool) _start;
  final Pointer<Char> Function() _stop;
  final Pointer<Char> Function(Pointer<Char>) _secureFile;
  final void Function(Pointer<Char>) _freeString;
  final Pointer<Char> Function(Pointer<Char>)? _setSlipstreamClientPath;
  final String? _slipstreamClientPath;
  bool _slipstreamClientReady = false;
  @override
  bool get slipstreamClientReady => _slipstreamClientReady;
  @override
  final RuntimeTransportCapabilities? transportCapabilities;

  static DesktopRuntimeBindings load(DynamicLibrary dynamicLibrary, String libraryPath) {
    final setup = dynamicLibrary.lookupFunction<
        Pointer<Char> Function(
          Pointer<Char>,
          Pointer<Char>,
          Pointer<Char>,
          Int32,
          Pointer<Char>,
          Pointer<Char>,
          Int64,
          Bool,
        ),
        Pointer<Char> Function(
          Pointer<Char>,
          Pointer<Char>,
          Pointer<Char>,
          int,
          Pointer<Char>,
          Pointer<Char>,
          int,
          bool,
        )>('setup');
    final start = dynamicLibrary.lookupFunction<
        Pointer<Char> Function(Pointer<Char>, Bool),
        Pointer<Char> Function(Pointer<Char>, bool)>('start');
    final stop = dynamicLibrary.lookupFunction<Pointer<Char> Function(),
        Pointer<Char> Function()>('stop');
    final freeString = dynamicLibrary.lookupFunction<
        Void Function(Pointer<Char>),
        void Function(Pointer<Char>)>('freeString');
    final secureFile = dynamicLibrary.lookupFunction<
        Pointer<Char> Function(Pointer<Char>),
        Pointer<Char> Function(Pointer<Char>)>('pokrovSecureFile');
    final transportCapabilities = _readCoreTransportCapabilities(dynamicLibrary);
    Pointer<Char> Function(Pointer<Char>)? setSlipstreamClientPath;
    if (transportCapabilities?.features.contains(RuntimeTransportFeature.slipstreamVless) == true) {
      try {
        setSlipstreamClientPath = dynamicLibrary.lookupFunction<
            Pointer<Char> Function(Pointer<Char>),
            Pointer<Char> Function(Pointer<Char>)>('pokrovCoreSetSlipstreamClientPath');
      } on ArgumentError {
        // Older ABI 2 libraries remain usable for their other transports.
      }
    }

    return _PokrovCoreBindings._(
      setup: setup,
      start: start,
      stop: stop,
      secureFile: secureFile,
      freeString: freeString,
      transportCapabilities: transportCapabilities,
      setSlipstreamClientPath: setSlipstreamClientPath,
      slipstreamClientPath: Platform.isWindows
          ? File(p.join(p.dirname(libraryPath), 'slipstream-client.exe')).absolute.path : null,
    );
  }

  @override
  String setup({
    required String baseDir,
    required String workingDir,
    required String tempDir,
    required int statusPort,
    required bool debug,
  }) {
    final base = baseDir.toNativeUtf8();
    final working = workingDir.toNativeUtf8();
    final temp = tempDir.toNativeUtf8();
    final listen = ''.toNativeUtf8();
    final secret = ''.toNativeUtf8();
    try {
      final result = _stringResult(
        _setup(
          base.cast<Char>(),
          working.cast<Char>(),
          temp.cast<Char>(),
          0,
          listen.cast<Char>(),
          secret.cast<Char>(),
          statusPort,
          debug,
        ),
      );
      _slipstreamClientReady = false;
      final configureClient = _setSlipstreamClientPath;
      final bundledClientPath = _slipstreamClientPath;
      if (result.isEmpty && configureClient != null &&
          bundledClientPath != null && File(bundledClientPath).existsSync()) {
        final clientPath = bundledClientPath.toNativeUtf8();
        try {
          final configured = configureClient(clientPath.cast<Char>());
          _slipstreamClientReady = configured != nullptr && _stringResult(configured).isEmpty;
        } finally {
          calloc.free(clientPath);
        }
      }
      return result;
    } finally {
      calloc.free(base);
      calloc.free(working);
      calloc.free(temp);
      calloc.free(listen);
      calloc.free(secret);
    }
  }

  @override
  String secureFile(String path) {
    final nativePath = path.toNativeUtf8();
    try {
      return _stringResult(_secureFile(nativePath.cast<Char>()));
    } finally {
      calloc.free(nativePath);
    }
  }

  @override
  String start({
    required String configPath,
    required bool disableMemoryLimit,
  }) {
    final config = configPath.toNativeUtf8();
    try {
      return _stringResult(
        _start(config.cast<Char>(), disableMemoryLimit),
      );
    } finally {
      calloc.free(config);
    }
  }

  @override
  String stop() => _stringResult(_stop());

  String _stringResult(Pointer<Char> pointer) {
    if (pointer.address == 0) {
      return '';
    }
    try {
      return pointer.cast<Utf8>().toDartString();
    } finally {
      _freeString(pointer);
    }
  }
}
