#ifndef POKROV_SERVICE_SERVICE_EVENTS_H_
#define POKROV_SERVICE_SERVICE_EVENTS_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#include "service_protocol.h"

namespace pokrov::service {

constexpr wchar_t kServiceEventJournalName[] = L"service-events.v1.log";
constexpr wchar_t kPreviousServiceEventJournalName[] =
    L"service-events.v1.previous.log";
constexpr std::size_t kMaximumServiceEventJournalSize = 256 * 1024;
constexpr std::size_t kMaximumPendingServiceEvents = 4096;

enum class ServiceEvent {
  kServiceStartPending,
  kServiceBootObserved,
  kServiceRunning,
  kServiceStopRequested,
  kServiceShutdownRequested,
  kServicePreShutdownRequested,
  kServicePowerSuspend,
  kServicePowerResume,
  kServiceStopped,
  kIpcSessionAccepted,
  kIpcSessionRejected,
  kIpcSessionClosed,
  kRuntimeInitialize,
  kRuntimeProfileStage,
  kRuntimeNetworkSnapshot,
  kRuntimeCoreStart,
  kRuntimeWintunStart,
  kRuntimeAdapterApply,
  kRuntimeRouteApply,
  kRuntimeDnsApply,
  kRuntimeEgressVerify,
  kRuntimeCandidateProbe,
  kRuntimeCommit,
  kRuntimeRollbackBegin,
  kRuntimeCoreStop,
  kRuntimeNetworkRestore,
  kRuntimeRollbackComplete,
  kRuntimeRecoveryRequired,
};

enum class ServiceEventOutcome {
  kAttempted,
  kSucceeded,
  kFailed,
  kAccepted,
  kRejected,
};

enum class EgressProbeStage {
  kTunDns,
  kDnsSetup,
  kDnsSend,
  kDnsWait,
  kDnsReply,
  kHttpSetup,
  kConnect,
  kTls,
  kSending,
  kResponse,
  kProof,
  kRetryWait,
};

enum class EgressProbeOutcome {
  kSucceeded, kFailed, kCancelled, kDeadline, kTimeout,
};
enum class EgressErrorDomain {
  kNone, kWin32, kWinsock, kWinHttp, kDns, kNtStatus, kHttpStatus,
};

enum class FirstOwnedDnsState {
  kUnknown, kReceived, kExchangeFailed, kReplyFailed, kReplyWritten,
};

enum class EgressProbeTarget { kOwnedApi, kOwnedReserve };

enum class LocalDpiStage { kStart, kProof, kAdmit, kRuntime };

struct EgressProbeObservation {
  EgressProbeStage stage;
  EgressProbeOutcome outcome;
  EgressErrorDomain error_domain;
  std::uint32_t error_code;
  std::uint64_t elapsed_ms;
  FirstOwnedDnsState first_owned_dns_state = FirstOwnedDnsState::kUnknown;
  std::optional<EgressProbeTarget> target;
  std::optional<std::uint32_t> owner_remaining_ms_at_entry;
  std::optional<bool> dns_a_accepted;
  std::optional<bool> http_local_is_tun;
};

const char* EgressProbeStageName(EgressProbeStage stage);
const char* EgressProbeOutcomeName(EgressProbeOutcome outcome);
const char* EgressProbeErrorDomainName(EgressErrorDomain domain);
const char* FirstOwnedDnsStateName(FirstOwnedDnsState state);
const char* EgressProbeTargetName(EgressProbeTarget target);
std::string EncodeEgressProbeObservation(const EgressProbeObservation& observation);

enum class TransitionGuardOperation { kStart, kFinish };
// The ordinal is part of the local Windows support code. Append new stages.
enum class TransitionGuardStage {
  kEngineOpen,
  kIdentity,
  kReadBegin,
  kReadQuery,
  kReadVerify,
  kInstallBegin,
  kInstallApply,
  kInstallCommit,
  kRemoveBegin,
  kRemoveApply,
  kRemoveCommit,
  kRemoveVerify,
  kPriorityConflict,
};

struct CoreOperationalEventRecord {
  int schema_version = 0;
  int event_abi = 0;
  std::string occurred_at_utc;
  std::string run_id;
  std::string attempt_id;
  std::int64_t generation = 0;
  std::int64_t sequence = 0;
  std::string name;
  std::string subsystem;
  std::string stage;
  std::string severity;
  std::string outcome;
  std::string error_code;
  std::string phase;
};

class ServiceEventSink {
 public:
  virtual ~ServiceEventSink() = default;

  virtual bool Record(ServiceEvent event, ServiceEventOutcome outcome) = 0;
  virtual bool RecordSystemBoot(std::uint64_t boot_epoch_filetime_ticks) = 0;
  virtual bool RecordIpcRequest(Command command,
                                const Identifier& correlation_id) = 0;
  virtual bool RecordIpcResponse(Command command, Status status,
                                 const Identifier& correlation_id) = 0;
  virtual bool RecordTransitionGuardFailure(
      TransitionGuardOperation operation, TransitionGuardStage stage,
      std::uint32_t wfp_error) {
    return false;
  }
  virtual bool RecordCoreOperationalEvent(
      const CoreOperationalEventRecord& event) {
    return false;
  }
  virtual bool RecordEgressProbeObservation(
      EgressProbeStage stage, EgressProbeOutcome outcome, EgressErrorDomain domain,
      std::uint32_t error, std::uint64_t elapsed_ms) {
    return false;
  }
  virtual bool RecordLocalDpiObservation(LocalDpiStage stage, int strategy,
      const std::string& failure, bool child_alive) {
    return false;
  }
};

std::unique_ptr<ServiceEventSink> CreateServiceEventJournal(
    const std::wstring& runtime_root);

}  // namespace pokrov::service

#endif  // POKROV_SERVICE_SERVICE_EVENTS_H_
