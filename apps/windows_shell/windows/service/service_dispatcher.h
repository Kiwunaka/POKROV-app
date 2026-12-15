#ifndef POKROV_SERVICE_SERVICE_DISPATCHER_H_
#define POKROV_SERVICE_SERVICE_DISPATCHER_H_

#include <windows.h>

#include <atomic>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

#include "service_runtime.h"
#include "service_network_observer.h"
#include "service_local_dpi_probe.h"

namespace pokrov::service {

class EgressCheckSchedule {
 public:
  // A steady check fetches a 204 marker. Leave time to recover after it fails.
  static constexpr ULONGLONG kHealthyIntervalMs = 6000;

  explicit EgressCheckSchedule(ULONGLONG interval_ms = kHealthyIntervalMs)
      : interval_ms_(interval_ms) {}
  bool IsDue(ULONGLONG now, std::uint64_t network_revision);
  void Checked(ULONGLONG now, bool healthy);
  void Reset() { next_check_ = 0; }

 private:
  const ULONGLONG interval_ms_;
  ULONGLONG next_check_ = 0;
  std::uint64_t network_revision_ = 0;
};

// Session threads may serve status/cancel concurrently. All RuntimeHost access
// and network mutations remain serialized, including cancellation rollback.
class RuntimeDispatcher {
 public:
  explicit RuntimeDispatcher(RuntimeHost* runtime,
      std::function<std::optional<CandidateNetworkContext>()> candidate_network = {},
      std::function<bool(std::uint64_t)> candidate_current = {},
      ULONGLONG egress_interval_ms = EgressCheckSchedule::kHealthyIntervalMs);
  ~RuntimeDispatcher();
  RuntimeResult Execute(const Frame& request, HANDLE stop_event,
                        ULONGLONG monotonic_deadline, HANDLE client_pipe);

 private:
  friend class RuntimeDispatcherRetryTestAccess;
  struct ActiveConnect {
    enum class Interruption { kNone, kCancelled, kOwnerChanged, kNetworkChanged, kDeadline };
    void Interrupt(Interruption cause) {
      auto first = Interruption::kNone;
      interruption.compare_exchange_strong(first, cause);
      if (cause == Interruption::kDeadline) deadline_expired = true;
      else cancelled = true;
    }
    const char* FailureCode() const {
      switch (interruption.load()) {
        case Interruption::kOwnerChanged: return "connect_owner_changed";
        case Interruption::kNetworkChanged: return "network_context_unavailable";
        case Interruption::kDeadline: return bound ? "connect_deadline" : "deadline_exceeded";
        default: return "operation_cancelled";
      }
    }
    Status FailureStatus() const {
      return interruption == Interruption::kDeadline ? Status::kDeadlineExceeded : Status::kNotReady;
    }
    ~ActiveConnect() { if (client_process != nullptr) ::CloseHandle(client_process); }
    CancellationTarget target;
    std::atomic<Interruption> interruption{Interruption::kNone};
    std::atomic<bool> cancelled{false};
    std::atomic<bool> deadline_expired{false};
    std::optional<BoundConnectTarget> bound;
    bool requires_transport_lease = false;  // Captured stage fact, not a QA/ATS inference.
    std::atomic<bool> ordinary_control_handoff{false};
    std::atomic<std::uint64_t> promoted_until_elapsed_ms{0};
    std::atomic<bool> transport_terminated{false};
    std::string promoted_lease_ref;
    std::optional<std::uint64_t> network_revision;
    HANDLE client_process = nullptr;  // duplicated from the kernel-owned pipe peer PID
    RuntimeResult stopping_snapshot;
    bool cleanup_attempted = false;  // protected by state_lock_
    bool protected_handoff = false;
    bool local_dpi_owner = false;  // Private captured physical-network owner.
    std::atomic<bool> local_dpi_cancelled{false};
    bool maintenance_active = false;  // protected by state_lock_
    bool telegram_ws_owner = false;
    std::optional<std::uint64_t> telegram_ws_network_revision;
    std::atomic<bool> telegram_ws_cancelled{false};
  };
  RuntimeResult Cancel(const std::string& body);
  RuntimeResult CancelAndConfirm(const std::string& body);
  struct ActiveProbe {
    CancellationTarget target;
    std::string id;
    std::atomic<bool> cancelled{false};
  };
  RuntimeResult ProbeCandidate(const Frame& request, HANDLE stop_event,
                               ULONGLONG deadline, HANDLE client_pipe);
  RuntimeResult CancelCandidateProbe(const std::string& body);
  void RetireConnect();  // caller holds state_lock_; native cleanup has ended
  void WatchBoundConnect();
  void CheckRunningEgress();
  RuntimeResult ConfigureRecovery(const Frame& request, HANDLE client_pipe);
  bool RecoverExit(const CheckInterruption& interrupted, bool review);
  struct ExitRecovery {
    ~ExitRecovery() { if (client != nullptr) ::CloseHandle(client); }
    HANDLE client = nullptr;
    DWORD client_pid = 0;
    RecoveryProfiles profiles;
    std::optional<RecoveryAccess> access;
    std::optional<RecoveryProfile> prepared;
    std::string active_node;
    ULONGLONG next_review = 0;
    std::string base;
    std::uint64_t owner_until = 0;
    ULONGLONG next_read = 0;
    std::uint64_t installed_ms = 0;
    ULONGLONG installed_tick = 0;
    bool retry = false;
  };
  std::function<decltype(FetchRecoveryProfile)> fetch_recovery_ = FetchRecoveryProfile;
  std::unique_ptr<ExitRecovery> exits_;  // execution_lock_ held
  void WaitForEgressRead(std::unique_lock<std::mutex>& execution, ULONGLONG deadline);
  void WaitForMaintenance(std::unique_lock<std::mutex>& state,
                          std::unique_lock<std::mutex>& execution, ULONGLONG deadline);
  void RefreshBoundNetwork(const std::shared_ptr<ActiveConnect>& operation);
  RuntimeResult ProjectBoundState(RuntimeResult result);  // state_lock_ held
  RuntimeHost* runtime_;
  ServiceNetworkObserver network_;
  std::function<std::optional<CandidateNetworkContext>()> candidate_network_;
  std::function<bool(std::uint64_t)> candidate_current_;
  std::mutex execution_lock_;
  std::mutex speed_test_lock_;
  std::mutex state_lock_;
  RuntimeResult snapshot_;
  std::string temporary_country_;  // state_lock_, reported only after verified egress.
  std::shared_ptr<ActiveConnect> active_connect_;
  std::optional<CancellationTarget> stopped_connect_;
  std::condition_variable watch_changed_;
  bool closing_ = false;
  EgressCheckSchedule egress_schedule_;  // execution_lock_ held
  std::shared_ptr<std::atomic<bool>> egress_check_cancelled_;  // state_lock_ held
  CoreRuntime* egress_traffic_ = nullptr;  // state_lock_ held, only while the health check owns execution
  std::thread watcher_;
  std::mutex probes_lock_;
  std::vector<std::shared_ptr<ActiveProbe>> probes_;
};

}  // namespace pokrov::service
#endif
