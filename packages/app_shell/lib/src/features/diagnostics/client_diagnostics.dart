import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pokrov_app_ui/pokrov_app_ui.dart' as ui;
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_diagnostics_collectors/diagnostics_collectors.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart';
import 'package:pokrov_observability_runtime/observability_runtime.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';
import 'package:pokrov_support_bundle/support_bundle.dart';

import '../../../app_first_runtime_bootstrap.dart'
    show BootstrapFailure, SupportBundleTransferFailure, RuntimeStatsDeliveryReceipt, portalFailureUserMessage;
import '../../observability/release_health_baseline.dart';
import 'support_mode.dart';

enum PokrovFirstProviderQaAvailabilityReason {
  ready, pendingAbsent, unsupportedPlatform, managedWindowsDns, unsupportedBootstrapper, unconfigured,
  disposed, runtimeBusy, protectionRetained, vpnRunning, connectionPending,
  appScope, explicitRouting, localDpiEnabled, warpEnabled, attemptConsumed,
}

String _firstProviderQaAvailabilityLabel(PokrovFirstProviderQaAvailabilityReason reason) => switch (reason) {
  PokrovFirstProviderQaAvailabilityReason.ready => 'Можно начать проверку',
  PokrovFirstProviderQaAvailabilityReason.pendingAbsent => 'Нет приглашения на проверку',
  PokrovFirstProviderQaAvailabilityReason.unsupportedPlatform => 'Проверка доступна в Windows и Android',
  PokrovFirstProviderQaAvailabilityReason.managedWindowsDns => 'В Windows используется DNS от POKROV. Проверка SmartDNS недоступна',
  PokrovFirstProviderQaAvailabilityReason.unsupportedBootstrapper => 'Этот источник профиля не поддерживает проверку',
  PokrovFirstProviderQaAvailabilityReason.unconfigured => 'Ключи проверки или каталог не настроены',
  PokrovFirstProviderQaAvailabilityReason.disposed => 'Текущий экран подключения закрыт',
  PokrovFirstProviderQaAvailabilityReason.runtimeBusy => 'Дождись завершения текущего действия',
  PokrovFirstProviderQaAvailabilityReason.protectionRetained => 'Предыдущее подключение требует внимания',
  PokrovFirstProviderQaAvailabilityReason.vpnRunning => 'VPN уже включён',
  PokrovFirstProviderQaAvailabilityReason.connectionPending => 'Подключение ещё выполняется',
  PokrovFirstProviderQaAvailabilityReason.appScope => 'Выбран режим отдельных приложений',
  PokrovFirstProviderQaAvailabilityReason.explicitRouting => 'Выбраны отдельные правила маршрутизации',
  PokrovFirstProviderQaAvailabilityReason.localDpiEnabled => 'Включён прямой доступ к сервисам',
  PokrovFirstProviderQaAvailabilityReason.warpEnabled => 'Включён WARP',
  PokrovFirstProviderQaAvailabilityReason.attemptConsumed => 'Проверка по этому приглашению уже запущена',
};

bool pokrovWindowsCrashCollectionAllowed({
  required HostPlatform hostPlatform,
  required VerifiedSupportCollectionPolicy? policy,
  required DateTime now,
}) =>
    hostPlatform == HostPlatform.windows &&
    policy != null &&
    !now.isBefore(policy.issuedAt) &&
    now.isBefore(policy.expiresAt) &&
    policy.allowedCategories.contains(DiagnosticCategory.crashes) &&
    policy.allowedCollectors.contains('crash_index');

Future<List<DiagnosticCrashRecord>> collectPokrovWindowsCrashDiagnostics({
  required HostPlatform hostPlatform,
  required VerifiedSupportCollectionPolicy? policy,
  required DateTime now,
}) async {
  if (!pokrovWindowsCrashCollectionAllowed(
    hostPlatform: hostPlatform, policy: policy, now: now,
  )) return const [];
  final result = await const MethodChannel('space.pokrov/runtime_engine')
      .invokeMethod<Object?>('runtimeEngine.crashDiagnostics')
      .timeout(const Duration(seconds: 12));
  if (result is! List || result.length > 4) {
    throw const FormatException('Invalid native crash diagnostics');
  }
  return [
    for (final record in result) _nativeCrashRecord(record),
  ];
}

DiagnosticCrashRecord _nativeCrashRecord(Object? value) {
  if (value is! Map || value.length != 3 ||
      value['occurred_at_unix_ms'] is! int ||
      value['error_code'] is! String || value['signature'] is! String) {
    throw const FormatException('Invalid native crash record');
  }
  final milliseconds = value['occurred_at_unix_ms'] as int;
  if (milliseconds < 0 || milliseconds > 253402300799999) {
    throw const FormatException('Invalid native crash timestamp');
  }
  return DiagnosticCrashRecord(
    occurredAt: DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true),
    errorCode: value['error_code'] as String,
    signature: value['signature'] as String,
  );
}

bool pokrovAndroidCandidateCollectionAllowed({
  required HostPlatform hostPlatform,
  required VerifiedSupportCollectionPolicy? policy,
  required DateTime now,
}) =>
    hostPlatform == HostPlatform.android &&
    policy != null &&
    !now.isBefore(policy.issuedAt) &&
    now.isBefore(policy.expiresAt) &&
    policy.allowedCategories.contains(DiagnosticCategory.events) &&
    policy.allowedCollectors.contains('operational_events');

Future<List<DiagnosticEventRecord>> collectPokrovAndroidCandidateDiagnostics({
  required HostPlatform hostPlatform,
  required VerifiedSupportCollectionPolicy? policy,
  required DateTime now,
}) async {
  if (!pokrovAndroidCandidateCollectionAllowed(
    hostPlatform: hostPlatform, policy: policy, now: now,
  )) return const [];
  final result = await const MethodChannel('space.pokrov/runtime_engine')
      .invokeMethod<Object?>('runtimeEngine.candidateDiagnostics')
      .timeout(const Duration(seconds: 12));
  if (result is! List || result.length > 256) {
    throw const FormatException('Invalid native candidate diagnostics');
  }
  return [for (final record in result) _nativeCandidateRecord(record)];
}

DiagnosticEventRecord _nativeCandidateRecord(Object? value) {
  const phases = {
    'parse_profile', 'create_instance', 'start_instance', 'select_outbound',
    'proxy_dial', 'egress_check', 'tls_handshake', 'tls_read', 'tls_write',
    'tls_processing', 'tls_certificate_verified', 'tls_complete', 'http_204',
    'http_64k',
  };
  const requiredFields = {'occurred_at', 'subsystem', 'stage', 'outcome', 'duration_ms'};
  const timingFields = {'phase_started_ms', 'parse_duration_ms', 'create_duration_ms', 'certificate_duration_ms'};
  if (value is! Map || !value.keys.toSet().containsAll(requiredFields) ||
      value.keys.any((key) => !requiredFields.contains(key) && !timingFields.contains(key)) ||
      value['occurred_at'] is! String || value['subsystem'] != 'candidate_probe' ||
      !phases.contains(value['stage']) ||
      !const {'failed', 'succeeded'}.contains(value['outcome']) ||
      value['duration_ms'] is! int ||
      timingFields.any((field) => value.containsKey(field) && value[field] is! int)) {
    throw const FormatException('Invalid native candidate record');
  }
  final occurredAt = DateTime.tryParse(value['occurred_at'] as String);
  if (occurredAt == null || !occurredAt.isUtc) {
    throw const FormatException('Invalid native candidate timestamp');
  }
  return DiagnosticEventRecord(
    occurredAt: occurredAt,
    subsystem: 'candidate_probe',
    stage: value['stage'] as String,
    outcome: value['outcome'] as String,
    durationMs: value['duration_ms'] as int,
    phaseStartedMs: value['phase_started_ms'] as int?,
    parseDurationMs: value['parse_duration_ms'] as int?,
    createDurationMs: value['create_duration_ms'] as int?,
    certificateDurationMs: value['certificate_duration_ms'] as int?,
  );
}

enum PokrovDiagnosticMessageKey {
  verified('diagnostics.summary.verified'),
  checking('diagnostics.summary.checking'),
  attention('diagnostics.summary.attention'),
  disconnected('diagnostics.summary.disconnected'),
  blocked('diagnostics.summary.blocked'),
  proofsComplete('diagnostics.causal.proofs_complete'),
  evidenceGap('diagnostics.causal.evidence_gap'),
  awaitingEvidence('diagnostics.causal.awaiting_evidence'),
  noActiveAttempt('diagnostics.causal.no_active_attempt');

  const PokrovDiagnosticMessageKey(this.wireKey);

  final String wireKey;
}

enum CandidateRankerDiagnosticState { unavailable, loading, ready, compared, loadFailed, inferenceFailed }

enum PokrovDiagnosticEvidenceState { confirmed, pending, attention, unknown }

enum PokrovDiagnosticTimelineState { active, confirmed, attention, ended }

final class PokrovDiagnosticTimelineEntry {
  const PokrovDiagnosticTimelineEntry({
    required this.phaseKey,
    required this.label,
    required this.occurredAtUtc,
    required this.state,
    this.errorCode,
    this.prepareReason,
    this.errorOrigin,
  });

  final String phaseKey;
  final String label;
  final DateTime occurredAtUtc;
  final PokrovDiagnosticTimelineState state;
  final String? errorCode;
  final String? prepareReason;
  final ObservabilityErrorOrigin? errorOrigin;
}

final class PokrovDiagnosticTimelineAttempt {
  PokrovDiagnosticTimelineAttempt({
    required this.generation,
    required this.isReconnect,
    required List<PokrovDiagnosticTimelineEntry> entries,
    this.probeStage,
    this.probeFailureKind,
    this.http64kFailure,
    this.http64kObservation,
    this.probeError,
    this.failureKind,
    this.failureOperation,
    this.failureReason,
  }) : entries = List<PokrovDiagnosticTimelineEntry>.unmodifiable(entries);

  final int generation;
  final String? probeStage;
  final String? probeFailureKind;
  final String? http64kFailure;
  final Map<String, Object>? http64kObservation;
  final Map<String, Object>? probeError;
  final String? failureKind;
  final String? failureOperation;
  final PortalFailureReason? failureReason;
  final bool isReconnect;
  final List<PokrovDiagnosticTimelineEntry> entries;
}

abstract final class PokrovDiagnosticMessages {
  static String resolve(
    PokrovDiagnosticMessageKey key, {
    required String languageCode,
  }) {
    final english = languageCode.toLowerCase().startsWith('en');
    return english ? _english(key) : _russian(key);
  }

  static String _russian(PokrovDiagnosticMessageKey key) => switch (key) {
        PokrovDiagnosticMessageKey.verified => 'Защита подтверждена',
        PokrovDiagnosticMessageKey.checking => 'Проверка продолжается',
        PokrovDiagnosticMessageKey.attention =>
          'Есть неподтвержденная проверка',
        PokrovDiagnosticMessageKey.disconnected => 'Активного подключения нет',
        PokrovDiagnosticMessageKey.blocked => 'Подключение не завершено',
        PokrovDiagnosticMessageKey.proofsComplete =>
          'Соединение, правила, адреса сайтов и выход через VPN проверены.',
        PokrovDiagnosticMessageKey.evidenceGap =>
          'Одна или несколько обязательных проверок не подтверждены.',
        PokrovDiagnosticMessageKey.awaitingEvidence =>
          'POKROV ожидает результаты обязательных проверок.',
        PokrovDiagnosticMessageKey.noActiveAttempt =>
          'Нет активной попытки подключения для причинной сводки.',
      };

  static String _english(PokrovDiagnosticMessageKey key) => switch (key) {
        PokrovDiagnosticMessageKey.verified => 'Protection verified',
        PokrovDiagnosticMessageKey.checking => 'Verification in progress',
        PokrovDiagnosticMessageKey.attention =>
          'A required check is not verified',
        PokrovDiagnosticMessageKey.disconnected => 'No active connection',
        PokrovDiagnosticMessageKey.blocked => 'Connection did not finish',
        PokrovDiagnosticMessageKey.proofsComplete =>
          'Tunnel, routes, DNS, and VPN egress are verified.',
        PokrovDiagnosticMessageKey.evidenceGap =>
          'One or more required checks are not verified.',
        PokrovDiagnosticMessageKey.awaitingEvidence =>
          'POKROV is waiting for required verification results.',
        PokrovDiagnosticMessageKey.noActiveAttempt =>
          'There is no active connection attempt to summarize.',
      };
}

final class PokrovDiagnosticEvidence {
  const PokrovDiagnosticEvidence({
    required this.key,
    required this.label,
    required this.state,
  });

  final String key;
  final String label;
  final PokrovDiagnosticEvidenceState state;
}

final class PokrovAuthRequestDiagnostic {
  const PokrovAuthRequestDiagnostic.started()
      : outcome = ObservabilityOutcome.started,
        errorCode = null,
        apiFailureKind = null,
        httpStatus = null,
        osErrorCode = null,
        failureReason = null,
        requestId = null;

  const PokrovAuthRequestDiagnostic._({
    required this.outcome,
    this.errorCode,
    this.apiFailureKind,
    this.httpStatus,
    this.osErrorCode,
    this.failureReason,
    this.requestId,
  });

  factory PokrovAuthRequestDiagnostic.finished({
    String? errorCode,
    BootstrapFailure? failure,
  }) {
    final attributes = OperationalAttributePolicy.prepareFailureAttributes(
      apiFailureKind: failure?.apiFailureKind,
      httpStatus: failure?.httpStatusForDiagnostics,
      osErrorCode: failure?.osErrorCode,
    );
    return PokrovAuthRequestDiagnostic._(
      outcome: errorCode == null
          ? ObservabilityOutcome.succeeded : ObservabilityOutcome.failed,
      errorCode: errorCode != null && KnownOperationalErrorCodes.contains(errorCode)
          ? errorCode : null,
      apiFailureKind: attributes['api_failure_kind'] as String?,
      httpStatus: attributes['http_status'] as int?,
      osErrorCode: attributes['os_error_code'] as int?,
      failureReason: failure?.reason,
      requestId: PortalCorrelationScope.isValid(failure?.requestId) ? failure?.requestId : null,
    );
  }

  final ObservabilityOutcome outcome;
  final String? errorCode;
  final String? apiFailureKind;
  final int? httpStatus;
  final int? osErrorCode;
  final PortalFailureReason? failureReason;
  final String? requestId;
}

String _authRequestSummary(PokrovAuthRequestDiagnostic? request) {
  final state = switch (request?.outcome) {
    null => 'не наблюдался в этом запуске',
    ObservabilityOutcome.started => 'начат, завершение не наблюдалось',
    ObservabilityOutcome.succeeded => 'завершён успешно',
    _ => 'завершён с ошибкой',
  };
  final details = <String>[
    if (request?.errorCode case final code?) code,
    if (request?.apiFailureKind case final kind?) kind,
    if (request?.httpStatus case final status?) 'HTTP $status',
    if (request?.osErrorCode case final code?) 'IO $code',
    if (portalFailureUserMessage(request?.failureReason) case final message?) message,
    if (request?.requestId case final requestId?) 'Код обращения: $requestId',
  ];
  return 'Запрос доступа: $state.${details.isEmpty ? '' : ' ${details.join(' · ')}'}';
}

enum PokrovConnectionFailureSource { nativeAcknowledgement, platformException, runtimeRecovery }

final class PokrovConnectionFailureDiagnostic {
  const PokrovConnectionFailureDiagnostic._(this.source, this.nativeFailure,
      {this.recoveryFailureKind});

  static PokrovConnectionFailureDiagnostic? fromError(Object error) {
    if (error is RuntimeBoundConnectFailure) {
      return PokrovConnectionFailureDiagnostic._(
        PokrovConnectionFailureSource.nativeAcknowledgement, error);
    }
    if (error is PlatformException) {
      return const PokrovConnectionFailureDiagnostic._(
        PokrovConnectionFailureSource.platformException, null);
    }
    return null;
  }

  static PokrovConnectionFailureDiagnostic? fromRecovery(RuntimeSnapshot? snapshot) {
    final kind = snapshot?.lastFailureKind;
    if (!DiagnosticEventRecord.runtimeFailureKinds.contains(kind)) return null;
    return PokrovConnectionFailureDiagnostic._(
      PokrovConnectionFailureSource.runtimeRecovery, null, recoveryFailureKind: kind);
  }

  final PokrovConnectionFailureSource source;
  final RuntimeBoundConnectFailure? nativeFailure;
  final String? recoveryFailureKind;
}

final class PokrovDiagnosticsReport {
  PokrovDiagnosticsReport({
    required this.statusLabel,
    required this.summaryKey,
    required this.causalKey,
    required this.checkedAtUtc,
    required List<PokrovDiagnosticEvidence> evidence,
    required this.preparedBundle,
    required this.supportCode,
    this.coreVersion,
    this.appCrashDiagnosticsAvailable = false,
    this.previousAppCrash,
    this.currentAppCrash,
    this.authRequest,
    this.connectionFailure,
    this.candidateRankerState,
    this.showWindowsLocalDpiRuntime = false,
    this.windowsLocalDpiRuntime,
    this.androidLocalDpiSummary,
    required this.encryptedDeliveryAvailable,
    this.crashDiagnosticsReady = true,
    this.candidateDiagnosticsReady = true,
    required List<String> safeActionKeys,
    required List<PokrovDiagnosticTimelineAttempt> timelineAttempts,
    this.releaseHealthBaseline =
        const ClientReleaseHealthBaseline.unavailable(),
    this.problemBookId,
    this.errorCode,
    this.runtimeStatsDelivery,
    this.egressProbeObservation,
  })  : evidence = List<PokrovDiagnosticEvidence>.unmodifiable(evidence),
        safeActionKeys = List<String>.unmodifiable(safeActionKeys),
        timelineAttempts = List<PokrovDiagnosticTimelineAttempt>.unmodifiable(
          timelineAttempts,
        );

  final String statusLabel;
  final PokrovDiagnosticMessageKey summaryKey;
  final PokrovDiagnosticMessageKey causalKey;
  final DateTime? checkedAtUtc;
  final List<PokrovDiagnosticEvidence> evidence;
  final PreparedSupportBundle preparedBundle;
  final String supportCode;
  final String? coreVersion;
  final bool appCrashDiagnosticsAvailable;
  final DiagnosticCrashRecord? previousAppCrash;
  final DiagnosticCrashRecord? currentAppCrash;
  final PokrovAuthRequestDiagnostic? authRequest;
  final PokrovConnectionFailureDiagnostic? connectionFailure;
  final CandidateRankerDiagnosticState? candidateRankerState;
  final bool showWindowsLocalDpiRuntime;
  final WindowsLocalDpiRuntime? windowsLocalDpiRuntime;
  final String? androidLocalDpiSummary;
  final bool encryptedDeliveryAvailable;
  final bool crashDiagnosticsReady;
  final bool candidateDiagnosticsReady;
  bool get nativeDiagnosticsReady => crashDiagnosticsReady && candidateDiagnosticsReady;
  final List<String> safeActionKeys;
  final List<PokrovDiagnosticTimelineAttempt> timelineAttempts;
  final ClientReleaseHealthBaseline releaseHealthBaseline;
  final String? problemBookId;
  final String? errorCode;
  final RuntimeStatsDeliveryReceipt? runtimeStatsDelivery;
  final RuntimeEgressProbeObservation? egressProbeObservation;

  Map<String, Object?> supportDiagnosticFields() {
    final attempt = timelineAttempts.lastOrNull;
    final receipt = runtimeStatsDelivery;
    final native = connectionFailure?.nativeFailure;
    final probe = RuntimeCandidateProbeResult.probeErrorFromWire(attempt?.probeError);
    return {
      if (receipt?.reportRunId != null) 'report_run_id': receipt!.reportRunId,
      if (receipt != null) 'report_sequence': receipt.reportSequence,
      if (attempt != null) 'attempt_number': attempt.generation
      else if (receipt?.attemptNumber != null) 'attempt_number': receipt!.attemptNumber,
      if (receipt?.runtimePhase != null) 'runtime_phase': receipt!.runtimePhase,
      if (errorCode != null) 'error_code': errorCode,
      if (attempt?.failureKind ?? native?.failureKind ?? connectionFailure?.recoveryFailureKind ?? attempt?.probeFailureKind case final kind?)
        'failure_kind': kind,
      if (attempt?.failureOperation != null) 'failure_operation': attempt!.failureOperation,
      if (native != null) 'native_phase': native.nativePhase,
      if (egressProbeObservation case final observation?) ...{
        'egress_stage': observation.stage, 'egress_outcome': observation.outcome,
        'egress_error_domain': observation.errorDomain, 'egress_error_code': observation.errorCode,
        'egress_elapsed_ms': observation.elapsedMs,
        'egress_http_local_is_tun': observation.httpLocalIsTun,
        if (observation.target != null) ...{
          'egress_target': observation.target,
          'egress_owner_remaining_ms_at_entry': observation.ownerRemainingMsAtEntry,
          'egress_dns_a_accepted': observation.dnsAAccepted,
        },
      },
      if (attempt?.probeStage != null) 'probe_stage': attempt!.probeStage,
      if (probe != null)
        for (final key in const ['operation', 'cause', 'target', 'request', 'os_error_code', 'status'])
          if (probe[key] != null) 'probe_$key': probe[key],
    };
  }

  PokrovDiagnosticsReport copyWith({
    DateTime? checkedAtUtc,
    ClientReleaseHealthBaseline? releaseHealthBaseline,
  }) =>
      PokrovDiagnosticsReport(
        statusLabel: statusLabel,
        summaryKey: summaryKey,
        causalKey: causalKey,
        checkedAtUtc: checkedAtUtc ?? this.checkedAtUtc,
        evidence: evidence,
        preparedBundle: preparedBundle,
        supportCode: supportCode,
        coreVersion: coreVersion,
        appCrashDiagnosticsAvailable: appCrashDiagnosticsAvailable,
        previousAppCrash: previousAppCrash,
        currentAppCrash: currentAppCrash,
        authRequest: authRequest,
        connectionFailure: connectionFailure,
        candidateRankerState: candidateRankerState,
        showWindowsLocalDpiRuntime: showWindowsLocalDpiRuntime,
        windowsLocalDpiRuntime: windowsLocalDpiRuntime,
        androidLocalDpiSummary: androidLocalDpiSummary,
        encryptedDeliveryAvailable: encryptedDeliveryAvailable,
        crashDiagnosticsReady: crashDiagnosticsReady,
        candidateDiagnosticsReady: candidateDiagnosticsReady,
        safeActionKeys: safeActionKeys,
        timelineAttempts: timelineAttempts,
        releaseHealthBaseline:
            releaseHealthBaseline ?? this.releaseHealthBaseline,
        problemBookId: problemBookId,
        errorCode: errorCode,
        runtimeStatsDelivery: runtimeStatsDelivery,
        egressProbeObservation: egressProbeObservation,
      );
}

abstract final class PokrovDiagnosticsPresenter {
  static PokrovDiagnosticsReport fromRuntime({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required RuntimeSnapshot? snapshot,
    required String statusLabel,
    required String warpState,
    required DateTime now,
    required String appVersion,
    required String buildNumber,
    required String releaseChannel,
    required String candidateLabel,
    required bool encryptedDeliveryAvailable,
    bool crashDiagnosticsReady = true,
    bool candidateDiagnosticsReady = true,
    RuntimeStatsDeliveryReceipt? runtimeStatsDelivery,
    VerifiedSupportCollectionPolicy? supportModePolicy,
    DiagnosticSystemSummary? systemSummary,
    List<OperationalBreadcrumb> timelineBreadcrumbs = const [],
    List<DiagnosticCrashRecord> crashes = const [],
    bool appCrashDiagnosticsAvailable = false,
    DiagnosticCrashRecord? previousAppCrash,
    DiagnosticCrashRecord? currentAppCrash,
    PokrovAuthRequestDiagnostic? authRequest,
    PokrovConnectionFailureDiagnostic? connectionFailure,
    CandidateRankerDiagnosticState? candidateRankerState,
    ({String transport, bool? throughBridge})? confirmedConnection,
    String attemptedTransport = '',
    List<DiagnosticEventRecord> candidateProbeEvents = const [],
    DateTime? checkedAtUtc,
    ClientReleaseHealthBaseline releaseHealthBaseline =
        const ClientReleaseHealthBaseline.unavailable(),
  }) {
    final windows = snapshot?.lane == RuntimeLane.windowsService;
    final failedCheck = windows ? _windowsFailure(snapshot!) : null;
    final summaryKey = _summaryKey(snapshot, failedCheck);
    PokrovDiagnosticEvidenceState check(String key, PokrovDiagnosticEvidenceState state) {
      if (!windows) return state;
      if (key == failedCheck) return PokrovDiagnosticEvidenceState.attention;
      if (state == PokrovDiagnosticEvidenceState.confirmed) return state;
      if (summaryKey == PokrovDiagnosticMessageKey.checking) {
        return PokrovDiagnosticEvidenceState.pending;
      }
      return PokrovDiagnosticEvidenceState.unknown;
    }

    final evidence = <PokrovDiagnosticEvidence>[
      PokrovDiagnosticEvidence(
        key: 'tunnel',
        label: 'Соединение',
        state: check('tunnel', _tunnelState(snapshot)),
      ),
      PokrovDiagnosticEvidence(
        key: 'routes',
        label: 'Маршруты и сеть',
        state: check('routes', _runtimeState(
          snapshot?.uplinkState,
          active: snapshot?.phase == RuntimePhase.running,
        )),
      ),
      PokrovDiagnosticEvidence(
        key: 'dns',
        label: 'DNS',
        state: check('dns', _dnsState(snapshot)),
      ),
      PokrovDiagnosticEvidence(
        key: 'egress',
        label: 'Выход через VPN',
        state: check('egress', _egressState(snapshot)),
      ),
    ];
    final transportLabel = switch (confirmedConnection?.transport) {
      'vless_reality' => 'VLESS REALITY',
      'vless_grpc_tls' => 'VLESS gRPC / TLS',
      'xhttp_reality' => 'XHTTP REALITY',
      'xhttp_tls' => 'XHTTP TLS',
      'vless_mts_noise' => 'МТС Доски',
      'vless_vk_reality' => 'VK Звонки',
      'vless_avito_openflux' => 'Авито Код',
      'bitrix_hy2' => 'Звонки Битрикс',
      'vk_teams_hy2' => 'VK Teams',
      'yandex_board_hy2' => 'Яндекс Доска',
      'bitrix_board_hy2' => 'Битрикс24 Доски',
      'mtslink_vless' => 'МТС Линк',
      'ktalk_vless' => 'Контур.Толк',
      'vless_dnstt_noise' => 'VLESS / DNS / Noise',
      'vless_slipstream_tls' => 'DNS-туннель (Slipstream)',
      'naive' => 'Naive HTTPS / H2',
      'hysteria2' => 'Hysteria2',
      'awg31' => 'AWG3.1',
      _ => null,
    };
    if (snapshot?.isCleanlyHealthy == true && transportLabel != null) {
      evidence.addAll([
        PokrovDiagnosticEvidence(key: 'active-transport', label: 'Протокол: $transportLabel',
            state: PokrovDiagnosticEvidenceState.confirmed),
        PokrovDiagnosticEvidence(key: 'active-path',
            label: 'Подключение: ${switch (confirmedConnection!.throughBridge) {
              true => 'Через мост', false => 'Напрямую', null => 'Не подтверждено'}}',
            state: confirmedConnection.throughBridge == null
                ? PokrovDiagnosticEvidenceState.unknown : PokrovDiagnosticEvidenceState.confirmed),
      ]);
    }
    final protocolDiagnosticCode = snapshot?.safeProtocolDiagnosticCode ?? '';
    final protocolDiagnosticOccurrence =
        snapshot?.safeProtocolDiagnosticOccurrence;
    if (protocolDiagnosticCode.isNotEmpty &&
        protocolDiagnosticOccurrence != null) {
      evidence.add(
        PokrovDiagnosticEvidence(
          key: 'protocol',
          label:
              'AWG · $protocolDiagnosticCode · #$protocolDiagnosticOccurrence',
          state: PokrovDiagnosticEvidenceState.pending,
        ),
      );
    }
    final causalKey = switch (summaryKey) {
      PokrovDiagnosticMessageKey.verified =>
        PokrovDiagnosticMessageKey.proofsComplete,
      PokrovDiagnosticMessageKey.attention ||
      PokrovDiagnosticMessageKey.blocked =>
        PokrovDiagnosticMessageKey.evidenceGap,
      PokrovDiagnosticMessageKey.checking =>
        PokrovDiagnosticMessageKey.awaitingEvidence,
      _ => PokrovDiagnosticMessageKey.noActiveAttempt,
    };
    final timelineAttempts = _timelineAttempts(timelineBreadcrumbs);
    final lastAttempt = timelineAttempts.lastOrNull;
    // Proof and result are timeline markers, not phases in the support contract.
    final lastAttemptPhase = lastAttempt?.entries.reversed
        .where((entry) => entry.phaseKey != 'proof' && entry.phaseKey != 'result')
        .firstOrNull;
    final profileFailed = lastAttemptPhase?.phaseKey == 'profile' &&
        lastAttemptPhase?.state == PokrovDiagnosticTimelineState.attention;
    final errorCode = profileFailed ? lastAttemptPhase?.errorCode : _errorCode(snapshot, failedCheck);
    final problemBook = _problemBookFor(errorCode);
    final nativeFailure = profileFailed ? null : connectionFailure?.nativeFailure;
    final egressObservation = profileFailed ? null : nativeFailure?.egressProbeObservation ?? snapshot?.egressProbeObservation;
    final failureKind = profileFailed ? lastAttemptPhase?.prepareReason
        : nativeFailure?.failureKind ?? connectionFailure?.recoveryFailureKind ?? snapshot?.lastFailureKind;
    final connectionDiagnostic = <String, Object>{
      if (snapshot?.coreVersion case final version?)
        if (RegExp(r'^\d{1,3}\.\d{1,3}\.\d{1,3}$').hasMatch(version)) 'core_version': version,
      if (errorCode != null) 'error_code': errorCode,
      if (DiagnosticEventRecord.runtimeFailureKinds.contains(failureKind) ||
          managedProfileFailureKinds.contains(failureKind) || localPreparationFailures.containsKey(failureKind))
        'failure_kind': failureKind!,
      if (lastAttempt?.failureOperation ?? nativeFailure?.operation case final operation?)
        'failure_operation': operation,
      if (attemptedTransport.isNotEmpty) 'attempted_transport': attemptedTransport,
      if (lastAttemptPhase != null) 'latest_attempt_phase': lastAttemptPhase.phaseKey,
      if (nativeFailure != null) ...{
        'native_phase': nativeFailure.nativePhase,
        'module_matches': nativeFailure.moduleMatches,
        'profile_matches': nativeFailure.profileMatches,
        if (nativeFailure.cleanupConfirmed != null) 'cleanup_confirmed': nativeFailure.cleanupConfirmed!,
      },
      if (snapshot?.dnsReady != null) 'dns_ready': snapshot!.dnsReady!,
      if (snapshot?.ipv4RouteCount != null) 'ipv4_route_count': snapshot!.ipv4RouteCount!,
      if (snapshot?.ipv6RouteCount != null) 'ipv6_route_count': snapshot!.ipv6RouteCount!,
      if (egressObservation case final observation?) ...{
        'egress_stage': observation.stage,
        'egress_outcome': observation.outcome,
        'egress_error_domain': observation.errorDomain,
        'egress_error_code': observation.errorCode,
        'egress_elapsed_ms': observation.elapsedMs,
        if (observation.target != null) 'egress_target': observation.target!,
        if (observation.ownerRemainingMsAtEntry != null)
          'egress_owner_remaining_ms_at_entry': observation.ownerRemainingMsAtEntry!,
        if (observation.dnsAAccepted != null) 'egress_dns_a_accepted': observation.dnsAAccepted!,
        if (observation.httpLocalIsTun != null) 'egress_http_local_is_tun': observation.httpLocalIsTun!,
      },
    };
    final events = <DiagnosticEventRecord>[
      if (supportModePolicy != null) ...[
        for (final breadcrumb in timelineBreadcrumbs)
          if (_timelinePhase(breadcrumb.name) case final phase?)
            if (breadcrumb.outcome != ObservabilityOutcome.notApplicable)
              DiagnosticEventRecord(
                occurredAt: breadcrumb.occurredAtUtc,
                subsystem: 'connection',
                stage: phase.$1,
                outcome: switch (breadcrumb.outcome) {
                  ObservabilityOutcome.blocked || ObservabilityOutcome.degraded => 'failed',
                  _ => breadcrumb.outcome.wireValue,
                },
                errorCode: breadcrumb.errorCode,
              ),
        ...candidateProbeEvents,
        // Android already supplies its bounded native candidate records.
        if (hostPlatform == HostPlatform.windows)
          for (final attempt in timelineAttempts)
            if (_candidateProbeForGeneration(timelineBreadcrumbs, attempt.generation) case final probe?)
              DiagnosticEventRecord(
                occurredAt: probe.occurredAtUtc,
                subsystem: 'candidate_probe',
                stage: OperationalAttributePolicy.candidateProbeStages.contains(probe.probeStage)
                    ? probe.probeStage! : 'probe',
                outcome: probe.outcome == ObservabilityOutcome.succeeded ? 'succeeded' : 'failed',
                durationMs: probe.durationMs,
                candidateFailureKind: DiagnosticEventRecord.candidateFailureKinds.contains(probe.failureKind)
                    ? probe.failureKind : null,
              ),
        // This is the time of the ordinary runtime read, not a past native event.
        if (snapshot != null && checkedAtUtc != null)
          DiagnosticEventRecord(
            occurredAt: checkedAtUtc.toUtc(),
            subsystem: 'runtime',
            stage: 'snapshot',
            outcome: 'observed',
            runtimePhase: switch (snapshot.phase) {
              RuntimePhase.artifactMissing => 'artifact_missing',
              RuntimePhase.artifactReady => 'artifact_ready',
              RuntimePhase.initialized => 'initialized',
              RuntimePhase.configStaged => 'config_staged',
              RuntimePhase.running => 'running',
            },
            failureKind: DiagnosticEventRecord.runtimeFailureKinds.contains(snapshot.lastFailureKind)
                ? snapshot.lastFailureKind : null,
            stopReason: DiagnosticEventRecord.runtimeStopReasons.contains(snapshot.lastStopReason)
                ? snapshot.lastStopReason : null,
          ),
      ],
    ]..sort((left, right) => left.occurredAt.compareTo(right.occurredAt));
    final prepared = preparePokrovClientSupportBundle(
      hostPlatform: hostPlatform,
      routeMode: routeMode,
      snapshot: snapshot,
      warpState: warpState,
      now: now,
      appVersion: appVersion,
      buildNumber: buildNumber,
      releaseChannel: releaseChannel,
      candidateLabel: candidateLabel,
      supportModePolicy: supportModePolicy,
      systemSummary: systemSummary,
      crashes: crashes,
      events: events,
      connectionDiagnostic: connectionDiagnostic,
    );
    final supportCode = pokrovSupportDiagnosticCode(
      prepared: prepared,
      hostPlatform: hostPlatform,
      routeMode: routeMode,
      snapshot: snapshot,
      appVersion: appVersion,
      buildNumber: buildNumber,
      generatedAt: now,
    );
    final localDpiMode = const {RouteMode.fullTunnel, RouteMode.allExceptRu, RouteMode.selectiveServices}.contains(routeMode);
    return PokrovDiagnosticsReport(
      statusLabel: statusLabel,
      summaryKey: summaryKey,
      causalKey: causalKey,
      checkedAtUtc: checkedAtUtc,
      evidence: evidence,
      preparedBundle: prepared,
      supportCode: supportCode,
      coreVersion: snapshot?.coreVersion,
      appCrashDiagnosticsAvailable: appCrashDiagnosticsAvailable,
      previousAppCrash: previousAppCrash,
      currentAppCrash: currentAppCrash,
      authRequest: authRequest,
      connectionFailure: connectionFailure,
      candidateRankerState: candidateRankerState,
      showWindowsLocalDpiRuntime: hostPlatform == HostPlatform.windows && localDpiMode,
      windowsLocalDpiRuntime: snapshot?.windowsLocalDpiRuntime,
      androidLocalDpiSummary: hostPlatform == HostPlatform.android && localDpiMode
          ? snapshot?.hostDiagnosticsSummary?.split(' | ')
                  .where((part) => part.startsWith('Локальный DPI:')).singleOrNull ??
              'Локальный DPI: текущие данные не получены.'
          : null,
      encryptedDeliveryAvailable: encryptedDeliveryAvailable,
      crashDiagnosticsReady: crashDiagnosticsReady,
      candidateDiagnosticsReady: candidateDiagnosticsReady,
      runtimeStatsDelivery: runtimeStatsDelivery,
      egressProbeObservation: egressObservation,
      safeActionKeys: problemBook?.safeActions ?? const <String>[],
      timelineAttempts: timelineAttempts,
      releaseHealthBaseline: releaseHealthBaseline,
      problemBookId: problemBook?.id,
      errorCode: errorCode,
    );
  }

  static List<PokrovDiagnosticTimelineAttempt> _timelineAttempts(
    List<OperationalBreadcrumb> breadcrumbs,
  ) {
    final grouped = <int, List<OperationalBreadcrumb>>{};
    for (final breadcrumb in breadcrumbs) {
      if (!breadcrumb.name.startsWith('app.connection.') ||
          _timelinePhase(breadcrumb.name) == null) {
        continue;
      }
      grouped.putIfAbsent(breadcrumb.generation, () => []).add(breadcrumb);
    }
    final generations = grouped.keys.toList()..sort();
    final attempts = <PokrovDiagnosticTimelineAttempt>[];
    for (final generation in generations) {
      final source = grouped[generation]!;
      source.sort((left, right) => left.sequence.compareTo(right.sequence));
      final latestByPhase = <String, OperationalBreadcrumb>{};
      final phaseOrder = <String>[];
      for (final breadcrumb in source) {
        final phase = _timelinePhase(breadcrumb.name)!;
        if (!latestByPhase.containsKey(phase.$1)) {
          phaseOrder.add(phase.$1);
        }
        latestByPhase[phase.$1] = breadcrumb;
      }
      final entries = <PokrovDiagnosticTimelineEntry>[
        for (final phaseKey in phaseOrder)
          _timelineEntry(phaseKey, latestByPhase[phaseKey]!),
      ];
      if (entries.length > 16) {
        entries.removeRange(0, entries.length - 16);
      }
      final currentProbe = _candidateProbeForGeneration(breadcrumbs, generation);
      final terminal = source.where((item) => item.name == 'app.connection.attempt.finished').lastOrNull;
      attempts.add(
        PokrovDiagnosticTimelineAttempt(
          generation: generation,
          isReconnect: source.any(
            (item) => item.name == 'app.connection.rollback.started',
          ),
          entries: entries,
          probeStage: OperationalAttributePolicy.candidateProbeStages.contains(currentProbe?.probeStage)
              ? currentProbe?.probeStage : null,
          probeFailureKind: OperationalAttributePolicy.candidateProbeFailureKinds.contains(currentProbe?.failureKind)
              ? currentProbe?.failureKind : null,
          http64kFailure: currentProbe?.http64kFailure,
          http64kObservation: currentProbe?.http64kObservation,
          probeError: currentProbe?.probeError,
          failureKind: connectionClosedGuardCodes.contains(terminal?.failureKind) ? terminal?.failureKind
              : entries.where((entry) => entry.phaseKey == 'profile' &&
                  entry.state == PokrovDiagnosticTimelineState.attention &&
                  (managedProfileFailureKinds.contains(entry.prepareReason) ||
                   localPreparationFailures.containsKey(entry.prepareReason))).lastOrNull?.prepareReason,
          failureOperation: terminal?.failureOperation,
          failureReason: terminal?.failureReason,
        ),
      );
    }
    return attempts.length <= 4
        ? attempts
        : attempts.sublist(attempts.length - 4);
  }

  static OperationalBreadcrumb? _candidateProbeForGeneration(
      List<OperationalBreadcrumb> breadcrumbs, int generation) {
    OperationalBreadcrumb? latest;
    for (final breadcrumb in breadcrumbs) {
      if (breadcrumb.generation == generation &&
          breadcrumb.name == 'app.connection.candidate_probe.finished' &&
          (latest == null || breadcrumb.sequence > latest.sequence)) {
        latest = breadcrumb;
      }
    }
    return latest;
  }

  static PokrovDiagnosticTimelineEntry _timelineEntry(
    String phaseKey,
    OperationalBreadcrumb breadcrumb,
  ) {
    final phase = _timelinePhase(breadcrumb.name)!;
    return PokrovDiagnosticTimelineEntry(
      phaseKey: phaseKey,
      label: phase.$2,
      occurredAtUtc: breadcrumb.occurredAtUtc.toUtc(),
      state: switch (breadcrumb.outcome) {
        ObservabilityOutcome.started => PokrovDiagnosticTimelineState.active,
        ObservabilityOutcome.succeeded ||
        ObservabilityOutcome.observed =>
          PokrovDiagnosticTimelineState.confirmed,
        ObservabilityOutcome.failed ||
        ObservabilityOutcome.blocked ||
        ObservabilityOutcome.degraded =>
          PokrovDiagnosticTimelineState.attention,
        _ => PokrovDiagnosticTimelineState.ended,
      },
      errorCode: breadcrumb.errorCode,
      prepareReason: phaseKey == 'profile' ? breadcrumb.prepareReason : null,
      errorOrigin: phaseKey == 'profile' ? breadcrumb.errorOrigin : null,
    );
  }

  static (String, String)? _timelinePhase(String name) => switch (name) {
        'app.connection.intent.received' => ('intent', 'Запрос'),
        'app.connection.profile.started' ||
        'app.connection.profile.finished' =>
          ('profile', 'Профиль'),
        'app.connection.core.started' || 'app.connection.core.finished' => (
            'core',
            'Ядро'
          ),
        'app.connection.tun.started' || 'app.connection.tun.finished' => (
            'tun',
            'Соединение'
          ),
        'app.connection.routes.started' || 'app.connection.routes.finished' => (
            'routes',
            'Маршруты'
          ),
        'app.connection.dns.started' || 'app.connection.dns.finished' => (
            'dns',
            'DNS'
          ),
        'app.connection.egress.started' || 'app.connection.egress.finished' => (
            'egress',
            'Выход через VPN'
          ),
        'app.connection.verified.started' ||
        'app.connection.verified.finished' =>
          ('verified', 'Проверка завершена'),
        'app.connection.rollback.started' ||
        'app.connection.rollback.finished' =>
          ('rollback', 'Восстановление'),
        'app.connection.stopped.started' ||
        'app.connection.stopped.finished' =>
          ('stopped', 'Остановка'),
        'app.connection.proof.observed' => ('proof', 'Доказательства'),
        'app.connection.attempt.finished' => ('result', 'Итог'),
        _ => null,
      };

  // Windows derives both readiness flags from the same protected response.
  // A missing response alone cannot identify a DNS or tunnel failure.
  static String? _windowsFailure(RuntimeSnapshot snapshot) {
    if (snapshot.isCleanlyHealthy || snapshot.connectionPending ||
        snapshot.transportProofPending == true || snapshot.isGuardedWindowsStage) {
      return null;
    }
    final failure = snapshot.lastFailureKind?.trim() ?? '';
    if (snapshot.uplinkState == RuntimeDiagnosticState.degraded ||
        failure == 'network_unavailable' || failure == 'default_network_unavailable') {
      return 'routes';
    }
    if (_dnsFailed(snapshot)) return 'dns';
    if (failure.startsWith('core_egress_')) return 'egress';
    if (failure.isNotEmpty && failure != 'notification_permission_denied') return 'tunnel';
    if (snapshot.phase == RuntimePhase.running && snapshot.coreEgressValidated == false) {
      return 'egress';
    }
    return null;
  }

  static PokrovDiagnosticMessageKey _summaryKey(RuntimeSnapshot? snapshot, String? failedCheck) {
    if (snapshot?.isCleanlyHealthy == true) {
      return PokrovDiagnosticMessageKey.verified;
    }
    if (snapshot?.lane == RuntimeLane.windowsService && failedCheck == null) {
      return snapshot!.connectionPending || snapshot.transportProofPending == true ||
              snapshot.phase == RuntimePhase.running || snapshot.isGuardedWindowsStage
          ? PokrovDiagnosticMessageKey.checking
          : PokrovDiagnosticMessageKey.disconnected;
    }
    if (snapshot?.hasDegradedHostDiagnostics == true ||
        _dnsFailed(snapshot) ||
        snapshot?.coreEgressValidated == false) {
      return PokrovDiagnosticMessageKey.attention;
    }
    if ((snapshot?.lastFailureKind ?? '').trim().isNotEmpty) {
      return PokrovDiagnosticMessageKey.blocked;
    }
    if (snapshot?.connectionPending == true ||
        snapshot?.phase == RuntimePhase.running) {
      return PokrovDiagnosticMessageKey.checking;
    }
    return PokrovDiagnosticMessageKey.disconnected;
  }

  static PokrovDiagnosticEvidenceState _tunnelState(
    RuntimeSnapshot? snapshot,
  ) {
    if (snapshot?.phase == RuntimePhase.running) {
      return PokrovDiagnosticEvidenceState.confirmed;
    }
    if (snapshot?.connectionPending == true) {
      return PokrovDiagnosticEvidenceState.pending;
    }
    if ((snapshot?.lastFailureKind ?? '').trim().isNotEmpty) {
      return PokrovDiagnosticEvidenceState.attention;
    }
    return PokrovDiagnosticEvidenceState.unknown;
  }

  static PokrovDiagnosticEvidenceState _runtimeState(
    RuntimeDiagnosticState? state, {
    required bool active,
  }) =>
      switch (state) {
        RuntimeDiagnosticState.healthy =>
          PokrovDiagnosticEvidenceState.confirmed,
        RuntimeDiagnosticState.degraded =>
          PokrovDiagnosticEvidenceState.attention,
        RuntimeDiagnosticState.unknown when active =>
          PokrovDiagnosticEvidenceState.pending,
        _ => PokrovDiagnosticEvidenceState.unknown,
      };

  static bool _dnsFailed(RuntimeSnapshot? snapshot) {
    if (snapshot == null || snapshot.connectionPending || snapshot.transportProofPending == true) return false;
    final failure = snapshot.lastFailureKind?.trim() ?? '';
    if (failure.isNotEmpty && failure != 'notification_permission_denied') {
      return OperationalFailureMapper.connection(failure) == 'DNS-002';
    }
    // Profile selection can clear readiness before the first DNS probe.
    return snapshot.phase == RuntimePhase.running &&
        snapshot.uplinkState != RuntimeDiagnosticState.degraded &&
        snapshot.dnsState == RuntimeDiagnosticState.degraded;
  }

  static PokrovDiagnosticEvidenceState _dnsState(RuntimeSnapshot? snapshot) {
    if (_dnsFailed(snapshot)) {
      return PokrovDiagnosticEvidenceState.attention;
    }
    if (snapshot?.dnsReady == true &&
        snapshot?.dnsState == RuntimeDiagnosticState.healthy) {
      return PokrovDiagnosticEvidenceState.confirmed;
    }
    if (snapshot?.phase == RuntimePhase.running) {
      return PokrovDiagnosticEvidenceState.pending;
    }
    return PokrovDiagnosticEvidenceState.unknown;
  }

  static PokrovDiagnosticEvidenceState _egressState(
    RuntimeSnapshot? snapshot,
  ) =>
      switch (snapshot?.coreEgressValidated) {
        true => PokrovDiagnosticEvidenceState.confirmed,
        false => PokrovDiagnosticEvidenceState.attention,
        null when snapshot?.phase == RuntimePhase.running =>
          PokrovDiagnosticEvidenceState.pending,
        _ => PokrovDiagnosticEvidenceState.unknown,
      };

  static String? _errorCode(RuntimeSnapshot? snapshot, String? failedCheck) {
    final failure = snapshot?.lastFailureKind?.trim() ?? '';
    if (snapshot?.lane == RuntimeLane.windowsService) {
      if (failedCheck == null) return null;
      if (failedCheck == 'routes') return 'ROUTE-003';
      if (failedCheck == 'dns') return 'DNS-002';
      if (failure.isEmpty || failure == 'notification_permission_denied') return 'EGRESS-001';
    }
    if (failure.isNotEmpty && failure != 'notification_permission_denied') {
      return OperationalFailureMapper.connection(failure);
    }
    if (_dnsFailed(snapshot)) {
      return 'DNS-002';
    }
    if (snapshot?.coreEgressValidated == false) {
      return 'EGRESS-001';
    }
    if (snapshot?.uplinkState == RuntimeDiagnosticState.degraded) {
      return 'ROUTE-003';
    }
    return failure.isEmpty
        ? null
        : OperationalFailureMapper.connection(failure);
  }

  static OperationalProblemBookEntry? _problemBookFor(String? errorCode) {
    if (errorCode == null) {
      return null;
    }
    for (final entry in OperationalProblemBook.entries) {
      if (entry.availability == ProblemBookAvailability.supported &&
          entry.errorCodes.contains(errorCode)) {
        return entry;
      }
    }
    return null;
  }
}

PreparedSupportBundle preparePokrovClientSupportBundle({
  required HostPlatform hostPlatform,
  required RouteMode routeMode,
  required RuntimeSnapshot? snapshot,
  required String warpState,
  required DateTime now,
  required String appVersion,
  required String buildNumber,
  required String releaseChannel,
  required String candidateLabel,
  VerifiedSupportCollectionPolicy? supportModePolicy,
  DiagnosticSystemSummary? systemSummary,
  List<DiagnosticEventRecord> events = const [],
  List<DiagnosticCrashRecord> crashes = const [],
  Map<String, Object> connectionDiagnostic = const {},
}) {
  final platform = hostPlatform == HostPlatform.android ? 'android' : 'windows';
  final channel = hostPlatform == HostPlatform.android &&
          releaseChannel.toLowerCase() == 'store'
      ? 'store'
      : hostPlatform == HostPlatform.android
          ? 'direct'
          : 'stable';
  final connectionState = pokrovDiagnosticConnectionState(snapshot);
  final windows = snapshot?.lane == RuntimeLane.windowsService;
  final failedCheck = windows ? PokrovDiagnosticsPresenter._windowsFailure(snapshot!) : null;
  return const SupportBundleBuilder().prepare(
    snapshot: DiagnosticSnapshot(
      system: systemSummary,
      events: events,
      crashes: crashes,
      build: DiagnosticBuildSummary(
        platform: platform,
        appVersion: appVersion,
        buildId: buildNumber,
        channel: channel,
      ),
      network: DiagnosticNetworkSummary(
        routeMode: pokrovDiagnosticRouteMode(routeMode),
        connectionState: connectionState,
        hostHealth: switch (snapshot?.hostHealth) {
          RuntimeHostHealth.healthy => 'healthy',
          RuntimeHostHealth.degraded => 'failed',
          _ => 'unknown',
        },
        dnsState: (windows ? failedCheck == 'dns' : PokrovDiagnosticsPresenter._dnsFailed(snapshot))
            ? 'failed' : snapshot?.dnsState == RuntimeDiagnosticState.healthy ? 'healthy' : 'unknown',
        egressState: switch ((
          snapshot?.coreEgressValidated,
          snapshot?.uplinkState,
        )) {
          _ when failedCheck == 'egress' && snapshot?.lastFailureKind == 'core_egress_probe_unavailable' => 'unavailable',
          _ when failedCheck == 'egress' => 'failed',
          (false, _) when windows => connectionState == 'connecting' ? 'pending' : 'unknown',
          (false, _) || (_, RuntimeDiagnosticState.degraded) => 'failed',
          (true, RuntimeDiagnosticState.healthy) => 'healthy',
          (null, _) when snapshot?.phase == RuntimePhase.running => 'pending',
          _ => 'unknown',
        },
        warpState: warpState,
        connectionDiagnostic: connectionDiagnostic,
      ),
    ),
    profile: supportModePolicy == null
        ? SupportDiagnosticProfile.summary
        : SupportDiagnosticProfile.extended,
    now: now,
    extendedPolicy: supportModePolicy,
    excludedOptionalCategories: {
      if (supportModePolicy != null)
        for (final category in const [
          DiagnosticCategory.system,
          DiagnosticCategory.events,
          DiagnosticCategory.crashes,
        ])
          if (!supportModePolicy.allowedCategories.contains(category)) category,
    },
  );
}

String pokrovDiagnosticConnectionState(RuntimeSnapshot? snapshot) =>
    switch (snapshot) {
      RuntimeSnapshot(connectionPending: true) => 'connecting',
      RuntimeSnapshot(lane: RuntimeLane.windowsService, transportProofPending: true) => 'connecting',
      RuntimeSnapshot(isGuardedWindowsStage: true) => 'connecting',
      RuntimeSnapshot(isCleanlyHealthy: true) => 'verified',
      RuntimeSnapshot(
        phase: RuntimePhase.running,
        hasDegradedHostDiagnostics: true,
      ) =>
        'degraded',
      RuntimeSnapshot(phase: RuntimePhase.running) => 'connecting',
      RuntimeSnapshot(lastFailureKind: final failure?)
          when failure.trim().isNotEmpty =>
        'blocked',
      _ => 'disconnected',
    };

String pokrovDiagnosticRouteMode(RouteMode routeMode) => switch (routeMode) {
      RouteMode.allExceptRu => 'all_except_ru',
      RouteMode.excludedApps => 'excluded_apps',
      RouteMode.fullTunnel => 'full_tunnel',
      RouteMode.selectiveServices => 'selective_services',
      RouteMode.selectedApps => 'selected_apps',
    };

String pokrovSupportDiagnosticCode({
  required PreparedSupportBundle prepared,
  required HostPlatform hostPlatform,
  required RouteMode routeMode,
  required RuntimeSnapshot? snapshot,
  required String appVersion,
  required String buildNumber,
  required DateTime generatedAt,
}) {
  final numericBuild = int.tryParse(buildNumber) ?? 0;
  final baseVersion = appVersion.split('+').first;
  return SupportDiagnosticCode.encode(
    diagnosticId: prepared.preview.diagnosticId,
    platform: hostPlatform == HostPlatform.android ? 'android' : 'windows',
    routeMode: pokrovDiagnosticRouteMode(routeMode),
    connectionState: pokrovDiagnosticConnectionState(snapshot),
    appVersion: '$baseVersion+$numericBuild',
    generatedAt: generatedAt,
  );
}

String _maskedSupportCode(String code) {
  if (code.isEmpty) return '';
  final prefix = RegExp(r'^PSD[123]-').firstMatch(code)?.group(0) ?? '';
  return prefix + '••••-••••';
}

class PokrovDiagnosticsScreen extends StatefulWidget {
  const PokrovDiagnosticsScreen({
    required this.initialReport,
    this.startupNotice,
    required this.onRefresh,
    required this.onOpenProtection,
    required this.onOpenSupport,
    this.onReleaseHealthRefresh,
    this.onCreateCaseWithBundle,
    this.onLoadPendingBundles,
    this.onRetryPendingBundle,
    this.onExportBundle,
    this.initialSupportMode = const PokrovSupportModeView.inactive(),
    this.onActivateSupportMode,
    this.onDisableSupportMode,
    this.onStartFirstProviderQa,
    this.onReadFirstProviderQaContext,
    this.onReadFirstProviderQaAvailability,
    super.key,
  });

  final PokrovDiagnosticsReport initialReport;
  final Widget? startupNotice;
  final Future<PokrovDiagnosticsReport> Function() onRefresh;
  final Future<ClientReleaseHealthBaseline> Function()? onReleaseHealthRefresh;
  final VoidCallback onOpenProtection;
  final VoidCallback onOpenSupport;
  final Future<SupportBundleDeliveryResult> Function(PreparedSupportBundle)?
      onCreateCaseWithBundle;
  final Future<List<String>> Function()? onLoadPendingBundles;
  final Future<SupportBundleDeliveryResult> Function(String)? onRetryPendingBundle;
  final Future<SupportBundleExportResult> Function(PreparedSupportBundle)?
      onExportBundle;
  final PokrovSupportModeView initialSupportMode;
  final Future<PokrovSupportModeView> Function()? onActivateSupportMode;
  final Future<void> Function()? onDisableSupportMode;
  final Future<void> Function()? onStartFirstProviderQa;
  final Future<Map<String, Object?>?> Function()? onReadFirstProviderQaContext;
  final ({bool pendingPresent, PokrovFirstProviderQaAvailabilityReason reason}) Function()? onReadFirstProviderQaAvailability;

  @override
  State<PokrovDiagnosticsScreen> createState() =>
      _PokrovDiagnosticsScreenState();
}

class _PokrovDiagnosticsScreenState extends State<PokrovDiagnosticsScreen> {
  late PokrovDiagnosticsReport _report;
  bool _technicalDetails = false;
  bool _refreshing = false;
  bool _qaStarted = false;
  bool _qaStarting = false;
  String? _qaStartError;
  Map<String, Object?>? _qaContext;
  bool _sending = false;
  String? _refreshError;
  SupportBundleDeliveryResult? _delivery;
  String? _deliveryError;
  List<String> _pendingBundleIds = const [];
  String? _pendingBundlesError;
  bool _exporting = false;
  SupportBundleExportResult? _export;
  String? _exportError;
  late PokrovSupportModeView _supportMode;
  bool _supportModeBusy = false;
  String? _supportModeError;

  @override
  void initState() {
    super.initState();
    _report = widget.initialReport;
    _supportMode = widget.initialSupportMode;
    unawaited(_refresh(includeReleaseHealth: false));
  }

  @override
  void didUpdateWidget(covariant PokrovDiagnosticsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _supportMode = widget.initialSupportMode;
    if (oldWidget.initialSupportMode.active != _supportMode.active ||
        oldWidget.initialSupportMode.expiresAt != _supportMode.expiresAt) {
      _report = widget.initialReport;
      unawaited(_refresh(includeReleaseHealth: false));
    }
  }

  Future<void> _activateSupportMode() async {
    final action = widget.onActivateSupportMode;
    if (action == null || _supportModeBusy) {
      return;
    }
    setState(() {
      _supportModeBusy = true;
      _supportModeError = null;
    });
    try {
      final view = await action();
      if (!mounted) {
        return;
      }
      setState(() {
        _supportMode = view;
      });
      await _refresh();
    } on Object {
      if (mounted) {
        setState(() {
          _supportModeError =
              'Режим поддержки не включен. Проверь код и параметры сборки.';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _supportModeBusy = false;
        });
      }
    }
  }

  Future<void> _disableSupportMode() async {
    final action = widget.onDisableSupportMode;
    if (action == null || _supportModeBusy) {
      return;
    }
    setState(() {
      _supportModeBusy = true;
      _supportModeError = null;
    });
    try {
      await action();
      if (!mounted) return;
      setState(() {
        _supportMode = const PokrovSupportModeView.inactive();
      });
      await _refresh();
    } on Object {
      if (mounted) {
        setState(() {
          _supportModeError = 'Не удалось сохранить отключение. Повтори.';
        });
      }
    } finally {
      if (mounted) setState(() => _supportModeBusy = false);
    }
  }

  Future<void> _startFirstProviderQa() async {
    final action = widget.onStartFirstProviderQa;
    if (action == null || _qaStarted) return;
    setState(() {
      _qaStarted = true;
      _qaStarting = true;
    });
    try {
      await action();
      if (mounted) await _refresh();
    } on Object {
      if (mounted) {
        setState(() => _qaStartError = 'Проверка сейчас недоступна. Обнови сведения для поддержки.');
        await _refresh(includeReleaseHealth: false);
      }
    } finally {
      if (mounted) setState(() => _qaStarting = false);
    }
  }

  Future<void> _refresh({bool includeReleaseHealth = true}) async {
    if (_refreshing) {
      return;
    }
    setState(() {
      _refreshing = true;
      _refreshError = null;
    });
    var refreshFailed = false;
    try {
      var next = await widget.onRefresh();
      final releaseHealthRefresh = widget.onReleaseHealthRefresh;
      if (includeReleaseHealth && releaseHealthRefresh != null) {
        next = next.copyWith(
          releaseHealthBaseline: await releaseHealthRefresh(),
        );
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _report = next;
      });
    } on Object {
      refreshFailed = true;
    }
    try {
      // A failed runtime refresh must not hide the retained QA rejection.
      final qaContext = await widget.onReadFirstProviderQaContext?.call();
      if (mounted) setState(() => _qaContext = qaContext);
    } on Object {
      refreshFailed = true;
    } finally {
      if (mounted && refreshFailed) {
        setState(() {
          _refreshError =
              'Не удалось обновить проверку. Показана последняя безопасная сводка.';
        });
      }
      await _loadPendingBundles();
      if (mounted) {
        setState(() {
          _refreshing = false;
        });
      }
    }
  }

  Future<void> _loadPendingBundles() async {
    final load = widget.onLoadPendingBundles;
    if (load == null || !mounted) {
      return;
    }
    try {
      final ids = await load();
      if (mounted) {
        setState(() {
          _pendingBundleIds = ids;
          _pendingBundlesError = null;
        });
      }
    } on Object {
      if (mounted) {
        setState(() {
          _pendingBundlesError =
              'Не удалось прочитать сохранённые отчёты. Обнови проверку.';
        });
      }
    }
  }

  Future<void> _createCase({String? savedDiagnosticId}) async {
    final action = widget.onCreateCaseWithBundle;
    if (_sending ||
        (savedDiagnosticId == null &&
            (!_report.nativeDiagnosticsReady || _refreshing || _supportModeBusy)) ||
        (savedDiagnosticId == null
            ? action == null
            : widget.onRetryPendingBundle == null)) {
      return;
    }
    setState(() {
      _sending = true;
      _delivery = null;
      _deliveryError = null;
    });
    try {
      final result = savedDiagnosticId == null
          ? await action!(_report.preparedBundle)
          : await widget.onRetryPendingBundle!(savedDiagnosticId);
      if (!mounted) {
        return;
      }
      setState(() {
        _delivery = result;
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _deliveryError = _bundleErrorMessage(
            error,
            'Не удалось передать зашифрованную диагностику. Повтори отправку сохранённого отчёта.',
          );
        });
      }
    } finally {
      await _loadPendingBundles();
      if (mounted) {
        setState(() {
          _sending = false;
        });
      }
    }
  }

  Future<void> _exportBundle() async {
    final action = widget.onExportBundle;
    if (action == null || _exporting || !_report.nativeDiagnosticsReady ||
        _refreshing || _supportModeBusy) {
      return;
    }
    setState(() {
      _exporting = true;
      _export = null;
      _exportError = null;
    });
    try {
      final result = await action(_report.preparedBundle);
      if (!mounted) {
        return;
      }
      setState(() {
        _export = result;
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _exportError = _bundleErrorMessage(
            error,
            'Не удалось экспортировать зашифрованный пакет. Исходная диагностика на диск не записана.',
          );
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _exporting = false;
        });
      }
    }
  }

  String _bundleErrorMessage(Object error, String fallback) {
    final code = switch (error) {
      SupportBundleFailure failure => failure.code,
      SupportBundleTransferFailure failure => failure.code,
      _ => null,
    };
    return switch (code) {
      'support_key_set_expired' || 'support_recipient_expired' =>
        'Срок ключа шифрования поддержки истёк. Оператору нужно обновить ключ на сервере. Диагностика не отправлена и не экспортирована. Код: $code.',
      'support_signing_key_unknown' || 'support_signature_invalid' ||
      'support_key_set_time_invalid' || 'support_key_invalid' =>
        'Ключ шифрования поддержки не прошёл проверку. Диагностика не отправлена и не экспортирована. Код: $code.',
      'support_recipient_unavailable' =>
        'Не удалось получить проверенный ключ шифрования поддержки. Код: support_recipient_unavailable.',
      'support_mode_volume_exhausted' =>
        'Лимит режима поддержки исчерпан. Для нового расширенного отчёта нужен новый код от оператора. Сохранённые отчёты можно отправить повторно.',
      'support_mode_inactive' =>
        'Режим поддержки завершён. Обнови проверку или введи новый код от оператора.',
      'support_saved_bundle_missing' =>
        'Сохранённый отчёт больше не ожидает отправки. Обнови проверку.',
      'outbox_full' =>
        'Хранилище диагностики заполнено. Повтори отправку сохранённых отчётов.',
      'outbox_content_invalid' =>
        'Сохранённый отчёт повреждён. Он не отправлен и остаётся на устройстве.',
      _ => fallback,
    };
  }

  @override
  Widget build(BuildContext context) {
    if (_technicalDetails) return _buildTechnicalDetails(context);
    final healthy = _report.summaryKey == PokrovDiagnosticMessageKey.verified;
    final failedCheck = _report.evidence
        .where((item) => item.state == PokrovDiagnosticEvidenceState.attention)
        .firstOrNull?.key;
    final (headline, body) = switch (failedCheck) {
      'routes' => ('Не удалось проверить сеть', 'Проверь подключение к интернету и повтори проверку.'),
      'dns' => ('Не удалось определить адрес сайта', 'Сайты могут не открываться. Повтори проверку.'),
      'egress' => ('Не удалось проверить защиту', 'Повтори проверку. Если ошибка останется, обратись в поддержку.'),
      'tunnel' => ('VPN не подключился', 'Попробуй подключиться ещё раз. Если ошибка останется, обратись в поддержку.'),
      _ when healthy => ('Всё работает', 'Соединение подтверждено на этом устройстве.'),
      _ => ('Проверим подключение', 'Здесь можно обновить проверку и отправить отчёт в поддержку.'),
    };
    // A support code is copied only on explicit request; the presentation model
    // never receives the full identifier, including in its technical branch.
    final maskedCode = _maskedSupportCode(_report.supportCode);
    return ui.DiagnosticsScreen(
      key: const ValueKey('diagnostics-screen'),
      startupNotice: widget.startupNotice,
      data: ui.DiagnosticsViewData(
        headline: headline,
        body: _deliveryError ?? _refreshError ?? (_sending ? 'Отправляем отчёт…'
            : _delivery != null ? 'Отчёт передан в обработку. Подробности — ниже.'
            : body),
        healthy: healthy,
        rows: [for (final item in _report.evidence.where((item) =>
            const {'tunnel', 'routes', 'dns', 'egress'}.contains(item.key)))
          ui.DiagnosticRow(
            title: switch (item.key) {
              'tunnel' => 'Соединение', 'routes' => 'Сеть',
              'dns' => 'Адреса сайтов', _ => 'Защита',
            },
            value: switch(item.state) {
              PokrovDiagnosticEvidenceState.confirmed => 'Работает',
              PokrovDiagnosticEvidenceState.attention => 'Нужно внимание',
              _ => 'Не проверено',
            },
            tone: switch(item.state) {
              PokrovDiagnosticEvidenceState.confirmed => ui.DiagnosticTone.ok,
              PokrovDiagnosticEvidenceState.attention => ui.DiagnosticTone.attention,
              _ => ui.DiagnosticTone.pending,
            },
          ),
        ],
        supportCode: maskedCode,
      ),
      onBack: () => Navigator.of(context).maybePop(),
      onRefresh: _refreshing ? null : () => unawaited(_refresh()),
      onTechnical: () => setState(() => _technicalDetails = true),
      onCopyCode: _report.supportCode.isEmpty ? null
          : () => unawaited(Clipboard.setData(ClipboardData(text: _report.supportCode))),
      onSend: !_report.encryptedDeliveryAvailable || widget.onCreateCaseWithBundle == null || !_report.nativeDiagnosticsReady ||
          _sending || _refreshing || _supportModeBusy ? null : () => unawaited(_createCase()),
    );
  }

  Widget _buildTechnicalDetails(BuildContext context) {
    final theme = Theme.of(context);
    final qaAvailability = widget.onReadFirstProviderQaAvailability?.call();
    final colors = theme.colorScheme;
    final preview = _report.preparedBundle.preview;
    final safeActions = _report.safeActionKeys
        .map(_safeActionRu)
        .whereType<String>()
        .toList(growable: false);
    return Scaffold(
      key: const ValueKey('diagnostics-screen'),
      backgroundColor: theme.canvasColor,
      appBar: AppBar(
        title: const Text('Технические детали'),
        leading: IconButton(icon: const Icon(Icons.arrow_back_rounded), onPressed: () => setState(() => _technicalDetails = false)),
        actions: [
          IconButton(
            key: const ValueKey('diagnostics-refresh-action'),
            tooltip: 'Обновить проверку',
            onPressed: _refreshing ? null : () => unawaited(_refresh()),
            icon: _refreshing
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          key: const ValueKey('diagnostics-scroll'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
          children: [
            _DiagnosticsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        _summaryIcon(_report.summaryKey),
                        color: _summaryColor(colors, _report.summaryKey),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              PokrovDiagnosticMessages.resolve(
                                _report.summaryKey,
                                languageCode: 'ru',
                              ),
                              key: const ValueKey('diagnostics-summary'),
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _report.statusLabel,
                              style: theme.textTheme.bodyMedium,
                            ),
                            Text(
                              'Ядро: ${_report.coreVersion ?? 'версия недоступна'}',
                              key: const ValueKey('diagnostics-core-version'),
                              style: theme.textTheme.bodySmall,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _freshnessLabel(_report.checkedAtUtc),
                              key: const ValueKey('diagnostics-freshness'),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _report.appCrashDiagnosticsAvailable
                                  ? _appCrashSummary('Текущий запуск', _report.currentAppCrash)
                                  : 'Сведения об ошибках приложения недоступны.',
                              key: const ValueKey('diagnostics-current-app-crash'),
                              style: theme.textTheme.bodySmall,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _authRequestSummary(_report.authRequest),
                              key: const ValueKey('diagnostics-auth-request'),
                              style: theme.textTheme.bodySmall,
                            ),
                            if (_report.candidateRankerState case final state?) ...[
                              const SizedBox(height: 6),
                              Text(
                                switch (state) {
                                  CandidateRankerDiagnosticState.unavailable => 'Теневой ML: состояние недоступно.',
                                  CandidateRankerDiagnosticState.loading => 'Теневой ML: модель загружается.',
                                  CandidateRankerDiagnosticState.ready => 'Теневой ML: модель загружена, сравнение не подтверждено.',
                                  CandidateRankerDiagnosticState.compared => 'Теневой ML: сравнение выполнено; на порядок Auto не влияет.',
                                  CandidateRankerDiagnosticState.loadFailed => 'Теневой ML: модель не загрузилась.',
                                  CandidateRankerDiagnosticState.inferenceFailed => 'Теневой ML: последнее вычисление завершилось ошибкой.',
                                },
                                key: const ValueKey('diagnostics-shadow-ranker'),
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                            if (_report.previousAppCrash != null) ...[
                              const SizedBox(height: 6),
                              Text(
                                _appCrashSummary('Предыдущий запуск', _report.previousAppCrash),
                                key: const ValueKey('diagnostics-previous-app-crash'),
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (_refreshError case final error?) ...[
                    const SizedBox(height: 10),
                    Text(error, style: TextStyle(color: colors.error)),
                  ],
                ],
              ),
            ),
            if (widget.onStartFirstProviderQa != null || _qaContext != null || _qaStartError != null) ...[
              const SizedBox(height: 12),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-first-provider-qa'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Разрешённая проверка SmartDNS', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    const Text('Одна попытка для этого устройства. Ответы сервиса проверяются отдельно.'),
                    const SizedBox(height: 8),
                    if (widget.onStartFirstProviderQa != null) FilledButton(
                      key: const ValueKey('diagnostics-first-provider-qa-start'),
                      onPressed: _qaStarted ? null : () => unawaited(_startFirstProviderQa()),
                      child: Text(_qaStarting ? 'Проверка выполняется…' : 'Начать проверку SmartDNS'),
                    ),
                    if (_qaContext case final context?) ...[
                      const SizedBox(height: 8),
                      SelectableText(const JsonEncoder.withIndent('  ').convert(context),
                        key: const ValueKey('diagnostics-first-provider-qa-context'),
                        style: theme.textTheme.bodySmall),
                    ],
                    if (_qaStartError case final error?) ...[
                      const SizedBox(height: 8),
                      Text(error, style: TextStyle(color: colors.error)),
                    ],
                  ],
                ),
              ),
            ],
            if (_report.releaseHealthBaseline.state !=
                ClientReleaseHealthBaselineState.unavailable) ...[
              const SizedBox(height: 12),
              Text('Как у этой же сборки', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-release-health-baseline'),
                child: Text(
                  _releaseHealthBaselineRu(_report),
                  key: const ValueKey(
                    'diagnostics-release-health-baseline-summary',
                  ),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text('Доказательства', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            _DiagnosticsCard(
              child: Column(
                children: [
                  for (final item in _report.evidence) _EvidenceRow(item: item),
                ],
              ),
            ),
            if (_report.showWindowsLocalDpiRuntime) ...[
              const SizedBox(height: 12),
              Text('Пути сервисов', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              _DiagnosticsCard(
                child: Text(
                  _windowsLocalDpiRuntimeRu(_report.windowsLocalDpiRuntime),
                  key: const ValueKey('diagnostics-windows-local-dpi-runtime'),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
            if (_report.androidLocalDpiSummary != null) ...[
              const SizedBox(height: 12),
              Text('Пути сервисов', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              _DiagnosticsCard(
                child: Text(
                  _report.androidLocalDpiSummary!,
                  key: const ValueKey('diagnostics-android-local-dpi-runtime'),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text('Что видит POKROV', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            _DiagnosticsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(
                    _maskedSupportCode(_report.supportCode),
                    key: const ValueKey('diagnostics-support-code'),
                    style: theme.textTheme.titleSmall,
                  ),
                  if (qaAvailability != null) ExpansionTile(
                    key: const ValueKey('diagnostics-first-provider-qa-details'),
                    title: const Text('Технические сведения'),
                    children: [
                      Text('Допуск в приложении: ${qaAvailability.pendingPresent ? 'да' : 'нет'}',
                        key: const ValueKey('diagnostics-first-provider-qa-pending')),
                      Text('Проверка SmartDNS: ${_firstProviderQaAvailabilityLabel(qaAvailability.reason)} (${qaAvailability.reason.name})',
                        key: const ValueKey('diagnostics-first-provider-qa-reason')),
                    ],
                  ),
                  const SizedBox(height: 6),
                  OutlinedButton.icon(
                    key: const ValueKey('diagnostics-copy-support-code'),
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: _report.supportCode),
                      );
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Код поддержки скопирован. Файл для него не загружается.',
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded),
                    label: const Text('Скопировать короткий код'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    preview.profile == SupportDiagnosticProfile.extended
                        ? 'Профиль: временный расширенный режим'
                        : 'Профиль: краткий',
                    key: const ValueKey('diagnostics-bundle-profile'),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    PokrovDiagnosticMessages.resolve(
                      _report.causalKey,
                      languageCode: 'ru',
                    ),
                    key: const ValueKey('diagnostics-causal-summary'),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Сводка перечисляет только наблюдаемое и отсутствующее доказательство. Она не называет причину без подтверждения.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  if (_report.problemBookId case final problemId?) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Правило $problemId · ${_report.errorCode}',
                      key: const ValueKey('diagnostics-problem-book'),
                      style: theme.textTheme.labelMedium,
                    ),
                  ],
                  if (safeActions.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Безопасные действия: ${safeActions.join('; ')}.',
                      key: const ValueKey('diagnostics-safe-actions'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            _DiagnosticsCard(child: Text(
              _runtimeStatsDeliveryRu(_report.runtimeStatsDelivery),
              key: const ValueKey('diagnostics-runtime-stats-delivery'),
              style: theme.textTheme.bodySmall,
            )),
            if (_report.connectionFailure case final failure?) ...[
              const SizedBox(height: 12),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-connect-failure'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(switch (failure.source) {
                      PokrovConnectionFailureSource.nativeAcknowledgement =>
                        'Источник отказа: подтверждённый ответ нативного сервиса',
                      PokrovConnectionFailureSource.platformException =>
                        'Источник отказа: PlatformException; нативное подтверждение не получено',
                      PokrovConnectionFailureSource.runtimeRecovery =>
                        'Причина последнего восстановления: ${failure.recoveryFailureKind}',
                    }),
                    if (failure.nativeFailure case final native?) ...[
                      Text('Нативное состояние: ${native.nativePhase}'),
                      Text('Совпадение модуля: ${native.moduleMatches}; профиля: ${native.profileMatches}'),
                      Text('Очистка подтверждена: ${native.cleanupConfirmed?.toString() ?? 'неизвестно'}'),
                    ],
                  ],
                ),
              ),
            ],
            if (_report.egressProbeObservation case final observation?) ...[
              const SizedBox(height: 12),
              Text('Нативная проверка выхода: ${observation.stage} · ${observation.outcome} · '
                '${observation.errorDomain} ${observation.errorCode} · ${observation.elapsedMs} мс · '
                'цель: ${observation.target ?? 'неизвестно'} · '
                'остаток при входе: ${observation.ownerRemainingMsAtEntry?.toString() ?? 'неизвестно'} мс · '
                'DNS A принят: ${observation.dnsAAccepted?.toString() ?? 'неизвестно'} · '
                'локальный адрес HTTPS — TUN: ${observation.httpLocalIsTun?.toString() ?? 'неизвестно'}',
                key: const ValueKey('diagnostics-native-egress')),
            ],
            if (_report.timelineAttempts.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Ход подключения', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-timeline'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var attemptIndex = 0;
                        attemptIndex < _report.timelineAttempts.length;
                        attemptIndex++) ...[
                      if (attemptIndex > 0) const SizedBox(height: 16),
                      _TimelineAttemptView(
                        attempt: _report.timelineAttempts[attemptIndex],
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text('Временный режим поддержки',
                style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            _DiagnosticsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _supportMode.disablePending
                        ? 'Отключение не сохранено'
                        : _supportMode.active
                        ? 'Включен до ${_supportMode.expiresAt?.toLocal().toString().substring(11, 16) ?? '—'}'
                        : 'Выключен',
                    key: const ValueKey('diagnostics-support-mode-status'),
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _supportMode.disablePending
                        ? 'Сбор остановлен. Повтори отключение, чтобы сохранить его на устройстве.'
                        : _supportMode.active
                        ? 'Категории: ${_supportMode.allowedCategories.map(_categoryRu).join(', ')}. Использовано ${_supportMode.consumedBytes} из ${_supportMode.maximumTotalBytes} байт и ${_supportMode.consumedBundles} из ${_supportMode.maximumBundles} пакетов.'
                        : 'Код выдаёт оператор для конкретного обращения, платформы и сборки. Режим всегда виден, не выполняет команды и отключится автоматически не позднее чем через 30 минут.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  if (_supportModeError case final error?) ...[
                    const SizedBox(height: 8),
                    Text(error, style: TextStyle(color: colors.error)),
                  ],
                  const SizedBox(height: 10),
                  if (_supportMode.active &&
                      widget.onDisableSupportMode != null)
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics-disable-support-mode'),
                      onPressed: _supportModeBusy ? null : _disableSupportMode,
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: Text(_supportMode.disablePending
                          ? 'Повторить отключение'
                          : 'Выключить режим'),
                    )
                  else if (!_supportMode.active &&
                      widget.onActivateSupportMode != null)
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics-activate-support-mode'),
                      onPressed: _supportModeBusy ? null : _activateSupportMode,
                      icon: _supportModeBusy
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.support_agent_rounded),
                      label: const Text('Ввести одноразовый код'),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text('Пакет поддержки', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            _DiagnosticsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Категории: ${preview.categories.map(_categoryRu).join(', ')}',
                    key: const ValueKey('diagnostics-bundle-categories'),
                  ),
                  const SizedBox(height: 6),
                  Text(
                      'Файлов: ${preview.files.length} · ${preview.totalPlaintextBytes} байт'),
                  const SizedBox(height: 6),
                  Text(
                    'Удалено полей: ${preview.removedFieldCount}',
                    key: const ValueKey('diagnostics-redaction-count'),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _report.encryptedDeliveryAvailable
                        ? 'Перед отправкой пакет шифруется на проверенный подписанный ключ. В локальном outbox хранится только .pokrov-support.'
                        : 'Подписанный ключ поддержки недоступен. Пакет не будет отправлен; можно открыть обычную поддержку.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (_pendingBundleIds.isNotEmpty) ...[
              const SizedBox(height: 12),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-pending-bundles'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Ожидают отправки', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 6),
                    const Text(
                      'Эти отчёты уже зашифрованы. Повтор отправляет сохранённый файл без нового сбора диагностики.',
                    ),
                    for (final id in _pendingBundleIds) ...[
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        key: ValueKey('diagnostics-retry-$id'),
                        onPressed: _sending || widget.onRetryPendingBundle == null
                            ? null
                            : () => _createCase(savedDiagnosticId: id),
                        icon: const Icon(Icons.upload_rounded),
                        label: Text('Повторить отправку · ${id.substring(5, 13)}'),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (_pendingBundlesError case final error?) ...[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: colors.error)),
            ],
            if (_delivery case final delivery?) ...[
              const SizedBox(height: 12),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-delivery-result'),
                child: Text(
                  delivery.state == SupportBundleDeliveryState.queued
                      ? 'Обращение #${delivery.ticketId ?? '—'} создано. Зашифрованный пакет поставлен в очередь.'
                      : '${delivery.ticketId == null ? 'Отправка не завершена.' : 'Обращение #${delivery.ticketId} создано.'} Зашифрованный отчёт сохранён. Его можно отправить повторно.',
                ),
              ),
            ],
            if (_deliveryError case final error?) ...[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: colors.error)),
            ],
            if (_export case final result?) ...[
              const SizedBox(height: 12),
              _DiagnosticsCard(
                key: const ValueKey('diagnostics-export-result'),
                child: Text(
                  result.state == SupportBundleExportState.exported
                      ? 'Зашифрованный пакет сохранен: ${result.fileName}'
                      : 'Экспорт отменен. Файл не создан.',
                ),
              ),
            ],
            if (_exportError case final error?) ...[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: colors.error)),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('diagnostics-open-protection'),
              onPressed: widget.onOpenProtection,
              icon: const Icon(Icons.health_and_safety_outlined),
              label: const Text('Проверить и восстановить'),
            ),
            const SizedBox(height: 8),
            if (!_report.crashDiagnosticsReady) ...[
              const Text(
                'Сведения об авариях Windows ещё не прочитаны. Обнови проверку '
                'или выключи режим поддержки, чтобы отправить обычную сводку.',
                key: ValueKey('diagnostics-crashes-unavailable'),
              ),
              const SizedBox(height: 8),
            ],
            if (!_report.candidateDiagnosticsReady) ...[
              const Text(
                'Этапы проверки подключения Android ещё не прочитаны. Обнови проверку '
                'или выключи режим поддержки, чтобы отправить обычную сводку.',
                key: ValueKey('diagnostics-candidates-unavailable'),
              ),
              const SizedBox(height: 8),
            ],
            if (_report.encryptedDeliveryAvailable &&
                widget.onCreateCaseWithBundle != null)
              OutlinedButton.icon(
                key: const ValueKey('diagnostics-create-case-bundle'),
                onPressed: _sending || _refreshing || _supportModeBusy ||
                        !_report.nativeDiagnosticsReady ? null : _createCase,
                icon: _sending
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.lock_outline_rounded),
                label: const Text('Создать обращение с пакетом'),
              ),
            if (_report.encryptedDeliveryAvailable &&
                widget.onExportBundle != null) ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('diagnostics-export-bundle'),
                onPressed: _exporting || _refreshing || _supportModeBusy ||
                        !_report.nativeDiagnosticsReady ? null : _exportBundle,
                icon: _exporting
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_alt_rounded),
                label: const Text('Экспортировать .pokrov-support'),
              ),
            ],
            const SizedBox(height: 8),
            TextButton.icon(
              key: const ValueKey('diagnostics-open-support'),
              onPressed: widget.onOpenSupport,
              icon: const Icon(Icons.support_agent_rounded),
              label: const Text('Открыть поддержку'),
            ),
          ],
        ),
      ),
    );
  }
}

String _appCrashSummary(String run, DiagnosticCrashRecord? crash) {
  if (crash == null) return '$run: ошибка приложения не зафиксирована.';
  final code = const {'CRASH-001', 'CRASH-002', 'CRASH-003'}.contains(crash.errorCode)
      ? crash.errorCode : 'код неизвестен';
  final signature = RegExp(r'^c1(0[0-5])(0[0-9])([0-9a-f]{8})00$')
      .firstMatch(crash.signature);
  if (signature == null) return '$run: $code. Подпись не подтверждена.';
  final line = int.parse(signature[3]!, radix: 16);
  if (line > 9999999) return '$run: $code. Подпись не подтверждена.';
  final kind = int.parse(signature[1]!, radix: 16);
  final source = int.parse(signature[2]!, radix: 16);
  return '$run, последняя запись: $code · тип $kind · участок $source · '
      'строка $line · подпись ${signature[0]}.';
}

String _windowsLocalDpiRuntimeRu(WindowsLocalDpiRuntime? observation) {
  if (observation == null) {
    return 'Сведения о путях выбранных сервисов текущей сессии недоступны. '
        'Готовность прямого пути не подтверждает его работу.';
  }
  final status = observation.vpnHandoffs > 0
      ? 'Наблюдались передачи TCP выбранных сервисов в VPN-путь.'
      : observation.services > 0 &&
              observation.withdrawCompleted == observation.services
          ? 'Прямой путь снят, новый VPN-путь ещё не наблюдался'
          : observation.services == 0
              ? 'В текущей сессии нет выбранных сервисов.'
              : 'Новый VPN-путь выбранных сервисов ещё не наблюдался.';
  return 'Сервисы текущей сессии: ${observation.services} · '
      'допущено: ${observation.admitted} · '
      'ошибка: ${observation.failed} · '
      'снято: ${observation.withdrawCompleted}.\n'
      'Передачи TCP: прямой путь — ${observation.localHandoffs} · '
      'VPN-путь — ${observation.vpnHandoffs}.\n'
      '$status\n'
      'Счётчики отражают передачу TCP-соединения в выбранный путь; '
      'TLS и доставка данных ими не подтверждаются.';
}

String _runtimeStatsDeliveryRu(RuntimeStatsDeliveryReceipt? receipt) {
  if (receipt == null) return 'Доставка текущего отчёта диагностики неизвестна: '
      'результат отправки ещё не наблюдался.';
  final state = receipt.acknowledged == true
      ? 'Сервер подтвердил этот отчёт.'
      : receipt.enqueued == true
          ? 'Отчёт сохранён, подтверждение сервера ${receipt.acknowledged == false ? 'не получено' : 'неизвестно'}.'
          : receipt.enqueued == null
              ? 'Сохранение и отправка этого отчёта не наблюдались.'
              : 'Сохранение этого отчёта не подтверждено.';
  return 'Доставка диагностики: $state\n'
      'Сборка ${receipt.appVersion}+${receipt.buildNumber} · '
      'попытка ${receipt.attemptNumber ?? '—'} · отчёт ${receipt.reportSequence} · '
      'этап ${receipt.runtimePhase ?? 'unknown'}.\n'
      'HTTP: ${receipt.httpStatus ?? '—'} · причина: ${receipt.failureKind ?? '—'} · '
      'наблюдение UTC: ${receipt.capturedAt.toIso8601String()}.\n'
      'Подтверждение доставки относится к этому отчёту; работу VPN оно не доказывает.';
}

class _DiagnosticsCard extends StatelessWidget {
  const _DiagnosticsCard({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: child,
    );
  }
}

class _TimelineAttemptView extends StatelessWidget {
  const _TimelineAttemptView({required this.attempt});

  final PokrovDiagnosticTimelineAttempt attempt;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      key: ValueKey('diagnostics-timeline-attempt-${attempt.generation}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          attempt.isReconnect
              ? 'Переподключение #${attempt.generation}'
              : 'Попытка #${attempt.generation}',
          style: theme.textTheme.labelLarge,
        ),
        if (attempt.failureOperation != null)
          Text('Операция отказа: ${attempt.failureOperation}', style: theme.textTheme.bodySmall),
        if (attempt.failureKind != null)
          Text('Код отказа: ${attempt.failureKind}', style: theme.textTheme.bodySmall),
        if (portalFailureUserMessage(attempt.failureReason) case final message?)
          Text('Причина отказа: $message', style: theme.textTheme.bodySmall),
        if (attempt.probeStage != null)
          Text(
            'Этап проверки кандидата: ${attempt.probeStage}',
            key: ValueKey('diagnostics-probe-stage-${attempt.generation}'),
            style: theme.textTheme.bodySmall,
          ),
        if (attempt.probeFailureKind != null && attempt.probeFailureKind != 'none')
          Text(
            'Причина проверки кандидата: ${attempt.probeFailureKind}',
            style: theme.textTheme.bodySmall,
          ),
        if (attempt.http64kFailure != null)
          Text(
            'Проверка 64 КиБ: ${const <String, String>{
              'write_error': 'не удалось отправить запрос',
              'header_error': 'не удалось прочитать заголовки ответа',
              'body_short': 'ответ короче 64 КиБ',
              'body_read_error': 'не удалось прочитать тело ответа',
            }[attempt.http64kFailure]!}',
            style: theme.textTheme.bodySmall,
          ),
        if (attempt.http64kObservation case final observation?)
          Text(
            'Ответ: ${observation['received_bytes']}/${observation['expected_bytes']} байт · '
            '${observation['target'] == 'owned_api' ? 'основная цель' : 'резервная цель'} · HTTP ${observation['status']}',
            key: ValueKey('diagnostics-http64k-observation-${attempt.generation}'),
            style: theme.textTheme.bodySmall,
          ),
        if (attempt.probeError case final detail?)
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Проверка соединения: ${const {
              'dial': 'не удалось открыть соединение', 'tls': 'не удалось завершить защищённое соединение',
              'write': 'не удалось отправить запрос', 'read_headers': 'не удалось получить ответ сервера',
              'read_body': 'не удалось дочитать ответ сервера', 'validate_response': 'сервер вернул неожиданный ответ',
            }[(detail['primary_error'] as Map? ?? detail)['operation']]}. Подключись снова или выбери другой сервер.', style: theme.textTheme.bodySmall),
            ExpansionTile(
              title: const Text('Подробности проверки'), tilePadding: EdgeInsets.zero,
              children: [for (final error in [if (detail['primary_error'] case final Map primary) primary, detail])
                Text('${error['target'] == 'owned_api' ? 'Основная' : 'Резервная'} проверка · '
                '${error['request']} · ${error['operation']} · ${error['cause']}\n'
                'Отмена: ${error['cancel_state']} · HTTP: ${error['status'] ?? 'нет ответа'} · '
                'Ошибка ОС: ${error['os_error_code'] ?? 'не получена'}\n'
                'Начало этапа: ${error['stage_started_ms']} мс · операция: ${error['elapsed_ms']} мс · '
                'время завершения: ${error['duration_ms']} мс',
                key: ValueKey('diagnostics-probe-error-${attempt.generation}-${error['target']}'), style: theme.textTheme.bodySmall)],
            ),
          ]),
        const SizedBox(height: 10),
        for (var index = 0; index < attempt.entries.length; index++)
          _TimelineEntryRow(
            entry: attempt.entries[index],
            generation: attempt.generation,
            isLast: index == attempt.entries.length - 1,
          ),
      ],
    );
  }
}

class _TimelineEntryRow extends StatelessWidget {
  const _TimelineEntryRow({
    required this.entry,
    required this.generation,
    required this.isLast,
  });

  final PokrovDiagnosticTimelineEntry entry;
  final int generation;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tone = switch (entry.state) {
      PokrovDiagnosticTimelineState.active => colors.primary,
      PokrovDiagnosticTimelineState.confirmed => colors.tertiary,
      PokrovDiagnosticTimelineState.attention => colors.error,
      PokrovDiagnosticTimelineState.ended => colors.onSurfaceVariant,
    };
    final occurredAt = entry.occurredAtUtc.toLocal();
    final time = <int>[
      occurredAt.hour,
      occurredAt.minute,
      occurredAt.second,
    ].map((part) => part.toString().padLeft(2, '0')).join(':');
    final status = switch (entry.state) {
      PokrovDiagnosticTimelineState.active => 'выполняется',
      PokrovDiagnosticTimelineState.confirmed => 'готово',
      PokrovDiagnosticTimelineState.attention => 'нужно внимание',
      PokrovDiagnosticTimelineState.ended => 'завершено',
    };
    return Row(
      key: ValueKey(
        'diagnostics-timeline-$generation-${entry.phaseKey}',
      ),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 18,
          child: Column(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(color: tone, shape: BoxShape.circle),
              ),
              if (!isLast)
                Container(
                  width: 2,
                  height: 28,
                  color: colors.outlineVariant,
                ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(bottom: isLast ? 0 : 8),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: entry.label,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  TextSpan(
                    text: ' · $status · $time',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  if (entry.errorCode case final code?)
                    TextSpan(
                      text: ' · $code',
                      style: theme.textTheme.bodySmall?.copyWith(color: tone),
                    ),
                  if (entry.prepareReason case final reason?)
                    TextSpan(text: '\nПричина подготовки: $reason', style: theme.textTheme.bodySmall),
                  if (entry.errorOrigin case final origin?)
                    TextSpan(text: '\nИсточник ошибки: ${origin.name}', style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _EvidenceRow extends StatelessWidget {
  const _EvidenceRow({required this.item});

  final PokrovDiagnosticEvidence item;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (icon, label, color) = switch (item.state) {
      PokrovDiagnosticEvidenceState.confirmed => (
          Icons.check_circle_outline_rounded,
          'Подтверждено',
          colors.primary
        ),
      PokrovDiagnosticEvidenceState.pending => (
          Icons.schedule_rounded,
          'Проверяется',
          colors.tertiary
        ),
      PokrovDiagnosticEvidenceState.attention => (
          Icons.error_outline_rounded,
          'Требует внимания',
          colors.error
        ),
      PokrovDiagnosticEvidenceState.unknown => (
          Icons.remove_circle_outline_rounded,
          'Нет данных',
          colors.onSurfaceVariant
        ),
    };
    return Padding(
      key: ValueKey('diagnostics-evidence-${item.key}'),
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(child: Text(item.label)),
          const SizedBox(width: 10),
          Text(label,
              style: TextStyle(color: color, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

String _freshnessLabel(DateTime? checkedAtUtc) {
  if (checkedAtUtc == null) {
    return 'Свежесть: проверка еще не выполнена';
  }
  final local = checkedAtUtc.toLocal();
  final time =
      '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  return 'Свежесть: проверено в $time';
}

String _releaseHealthBaselineRu(PokrovDiagnosticsReport report) {
  final baseline = report.releaseHealthBaseline;
  if (!baseline.canCompare) {
    return 'Сравнение появится, когда накопится достаточная анонимная выборка этой же сборки.';
  }
  final local = report.summaryKey == PokrovDiagnosticMessageKey.verified
      ? 'На этом устройстве обязательные проверки пройдены.'
      : 'На этом устройстве одна или несколько проверок требуют внимания.';
  final metric = baseline.data!.connect.isAvailable
      ? baseline.data!.connect
      : baseline.data!.overall;
  final cohort = switch (metric.failureRateBand!) {
    ClientReleaseHealthFailureRateBand.noneObserved ||
    ClientReleaseHealthFailureRateBand.belowOnePercent =>
      'У большинства устройств этой же сборки подключения проходят стабильно.',
    ClientReleaseHealthFailureRateBand.oneToBelowFivePercent =>
      'У этой же сборки встречаются редкие сбои подключения.',
    ClientReleaseHealthFailureRateBand.fiveToBelowTwentyPercent =>
      'У части устройств этой же сборки встречаются сбои подключения.',
    ClientReleaseHealthFailureRateBand.twentyPercentOrMore =>
      'У этой же сборки заметно больше сбоев подключения.',
  };
  return '$local $cohort Точные проценты и число устройств не показываются.';
}

IconData _summaryIcon(PokrovDiagnosticMessageKey key) => switch (key) {
      PokrovDiagnosticMessageKey.verified => Icons.verified_user_outlined,
      PokrovDiagnosticMessageKey.attention ||
      PokrovDiagnosticMessageKey.blocked =>
        Icons.warning_amber_rounded,
      _ => Icons.shield_outlined,
    };

Color _summaryColor(ColorScheme colors, PokrovDiagnosticMessageKey key) =>
    switch (key) {
      PokrovDiagnosticMessageKey.verified => colors.primary,
      PokrovDiagnosticMessageKey.attention ||
      PokrovDiagnosticMessageKey.blocked =>
        colors.error,
      _ => colors.onSurfaceVariant,
    };

String _categoryRu(DiagnosticCategory category) => switch (category) {
      DiagnosticCategory.build => 'сборка',
      DiagnosticCategory.system => 'система',
      DiagnosticCategory.network => 'сеть',
      DiagnosticCategory.events => 'события',
      DiagnosticCategory.crashes => 'сбои',
      DiagnosticCategory.redaction => 'очистка',
    };

String? _safeActionRu(String key) => switch (key) {
      'retry_verification' => 'повторить проверку',
      'rotate_node' => 'сменить локацию',
      'send_bundle' => 'передать пакет диагностики',
      'run_visible_route_test' => 'проверить маршрут',
      'change_route_mode' => 'сменить режим маршрутизации',
      'send_summary' => 'передать безопасную сводку',
      'stop_connection' => 'остановить подключение',
      'repair_dns' => 'восстановить DNS',
      'open_android_guidance' => 'открыть подсказки Android',
      'retry_connect' => 'повторить подключение',
      'retry_update' => 'повторить обновление',
      'use_official_channel' => 'использовать официальный канал',
      'contact_support' => 'обратиться в поддержку',
      _ => null,
    };
