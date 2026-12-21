#include "service_dispatcher.h"
#include "service_boot_clock.h"
#include "service_profile_identity.h"
#include "service_local_dpi_json.h"
#include "service_local_dpi_probe.h"
#include <wrl/wrappers/corewrappers.h>
#include <chrono>
#include <utility>
#include <algorithm>

namespace pokrov::service {
namespace {
constexpr ULONGLONG kEgressRetryIntervalMs = 2000;
bool SameTarget(const CancellationTarget& left, const CancellationTarget& right) {
  return left.session_token == right.session_token && left.operation_nonce == right.operation_nonce;
}

RuntimeResult WithFailure(RuntimeResult result, Status status, const char* code) {
  result.status = status;
  const auto field = result.body.rfind(";failure=");
  if (field != std::string::npos) {
    auto end = result.body.find(';', field + 1);
    // A cancellation or deadline supersedes the guard failure and its detail.
    if (end != std::string::npos && result.body.compare(end, 12, ";guard_code=") == 0)
      end = result.body.find(';', end + 1);
    result.body.replace(field, end == std::string::npos ? end : end - field,
                        std::string(";failure=") + code);
    const auto observation = result.body.find(";egress_probe_stage=");
    if (observation != std::string::npos) {
      const auto transport = result.body.find(";transport_proof_pending=", observation);
      result.body.erase(observation,
          transport == std::string::npos ? transport : transport - observation);
    }
  } else {
    result.body = code;
  }
  return result;
}

RuntimeResult WithTransportState(RuntimeResult result, bool pending, bool active) {
  // Only runtime snapshots carry these fields, never control/settlement receipts.
  if (result.body.rfind("phase=", 0) == 0) {
    if (pending) {
      const std::string healthy = ";core_egress_validated=1;dns_ready=1";
      const auto offset = result.body.find(healthy);
      if (offset != std::string::npos) {
        result.body.replace(offset, healthy.size(), ";core_egress_validated=0;dns_ready=0");
      }
    }
    result.body += std::string(";transport_proof_pending=") + (pending ? "1" : "0");
    result.body += std::string(";transport_lease_active=") +
        (active && result.body.rfind("phase=running;", 0) == 0 ? "1" : "0");
  }
  return result;
}
}

bool EgressCheckSchedule::IsDue(ULONGLONG now, std::uint64_t network_revision) {
  if (next_check_ == 0) {
    Checked(now, true);
  } else if (network_revision_ != network_revision) {
    next_check_ = (std::min)(next_check_, now + (std::min)(interval_ms_, kEgressRetryIntervalMs));
  }
  network_revision_ = network_revision;
  return now >= next_check_;
}

void EgressCheckSchedule::Checked(ULONGLONG now, bool healthy) {
  const auto interval = healthy ? interval_ms_ : (std::min)(interval_ms_, kEgressRetryIntervalMs);
  next_check_ = now + interval + now % (interval / 10 + 1);
}

RuntimeDispatcher::RuntimeDispatcher(RuntimeHost* runtime,
    std::function<std::optional<CandidateNetworkContext>()> candidate_network,
    std::function<bool(std::uint64_t)> candidate_current,
    ULONGLONG egress_interval_ms)
    : runtime_(runtime),
      candidate_network_(candidate_network ? std::move(candidate_network) : [this] { return network_.ReadCandidateContext(); }),
      candidate_current_(candidate_current ? std::move(candidate_current) : [this](std::uint64_t revision) { return network_.IsCurrent(revision); }),
      snapshot_(runtime->Snapshot()),
      egress_schedule_(egress_interval_ms),
      watcher_([this] { WatchBoundConnect(); }) {}

RuntimeDispatcher::~RuntimeDispatcher() {
  {
    std::lock_guard<std::mutex> state(state_lock_);
    closing_ = true;
    if (egress_check_cancelled_) *egress_check_cancelled_ = true;
  }
  watch_changed_.notify_all();
  watcher_.join();
}

void RuntimeDispatcher::RefreshBoundNetwork(const std::shared_ptr<ActiveConnect>& operation) {
  if (!operation) return;
  if (operation->telegram_ws_owner &&
      (operation->client_process == nullptr || ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT ||
       !operation->telegram_ws_network_revision || !candidate_current_(*operation->telegram_ws_network_revision))) {
    operation->telegram_ws_cancelled = true;
  }
  // TG owner loss withdraws its latch only; it cannot cancel the VPN owner.
  if ((!operation->bound && !operation->local_dpi_owner) || operation->cancelled) return;
  if (operation->local_dpi_owner && (operation->client_process == nullptr ||
      ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT)) {
    operation->local_dpi_cancelled = true;
  }
  if ((operation->promoted_until_elapsed_ms.load() == 0 || operation->transport_terminated.load()) &&
      (operation->client_process == nullptr ||
       ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT)) {
    operation->Interrupt(ActiveConnect::Interruption::kOwnerChanged);
    watch_changed_.notify_all();
    return;
  }
  const auto current = operation->local_dpi_owner ? operation->network_revision : network_.Sample();
  if (!current || current != operation->network_revision ||
      !(operation->local_dpi_owner ? candidate_current_(*current) : network_.IsCurrent(*current))) {
    operation->Interrupt(ActiveConnect::Interruption::kNetworkChanged);
    watch_changed_.notify_all();
  }
}

RuntimeResult RuntimeDispatcher::ProjectBoundState(RuntimeResult result) {
  const auto& operation = active_connect_;
  const bool bound = operation && operation->bound.has_value();
  if (bound) {
    const auto promoted = operation->promoted_until_elapsed_ms.load();
    if ((promoted == 0 || operation->transport_terminated.load()) && (operation->client_process == nullptr ||
        ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT)) {
      operation->Interrupt(ActiveConnect::Interruption::kOwnerChanged);
    }
    if (!operation->network_revision || !network_.IsCurrent(*operation->network_revision)) {
      operation->Interrupt(ActiveConnect::Interruption::kNetworkChanged);
    }
    if (!operation->ordinary_control_handoff &&
        (promoted ? !IsActiveTransportLeaseCurrent(*operation->bound, promoted)
                  : !IsConnectDeadlineCurrent(*operation->bound))) operation->Interrupt(ActiveConnect::Interruption::kDeadline);
    if (operation->cancelled || operation->deadline_expired) {
      watch_changed_.notify_all();
      // Status cannot read RuntimeHost while Start/Stop holds the execution
      // lock. Use the pre-captured busy frame until cleanup publishes state.
      // Preserve a recorded recovery failure rather than masking it as busy.
      if (result.body.rfind("phase=", 0) == 0 && result.body.rfind("phase=recovery_required;", 0) != 0) {
        result = WithFailure(operation->stopping_snapshot,
            operation->FailureStatus(), operation->FailureCode());
      }
    }
  }
  const bool transport_bound = bound && operation->requires_transport_lease;
  return WithTransportState(std::move(result),
      transport_bound && (operation->promoted_until_elapsed_ms.load() == 0 || operation->transport_terminated.load()),
      transport_bound && operation->promoted_until_elapsed_ms.load() != 0 && !operation->transport_terminated.load());
}

void RuntimeDispatcher::WatchBoundConnect() {
  // Keep the WinRT apartment alive across overlapping probes. Otherwise the
  // last worker can tear down the JSON factory while its peers are cancelling.
  Microsoft::WRL::Wrappers::RoInitializeWrapper apartment(RO_INIT_MULTITHREADED);
  for (;;) {
    std::shared_ptr<ActiveConnect> operation;
    bool watch_bound = false;
    bool watch_dpi = false;
    bool watch_telegram = false;
    {
      std::unique_lock<std::mutex> state(state_lock_);
      watch_changed_.wait_for(state, std::chrono::milliseconds(100), [this] {
        return closing_ || (active_connect_ && active_connect_->bound &&
            active_connect_->cancelled && !active_connect_->cleanup_attempted);
      });
      if (closing_) return;
      operation = active_connect_;
      watch_bound = operation && operation->bound && !operation->cleanup_attempted;
      watch_dpi = operation && operation->local_dpi_owner && !operation->cleanup_attempted;
      watch_telegram = operation && operation->telegram_ws_owner && !operation->cleanup_attempted;
    }
    if (watch_dpi || watch_telegram) {
        RefreshBoundNetwork(operation);
        std::unique_lock<std::mutex> execution(execution_lock_, std::defer_lock);
        {
          std::lock_guard<std::mutex> state(state_lock_);
          if (active_connect_ != operation || closing_ || !execution.try_lock()) continue;
          operation->maintenance_active = true;
        }
        const bool had_dpi = runtime_->HasWindowsLocalDpi();
        if (watch_telegram) runtime_->MaintainTelegramWS([operation] {
          return operation->cancelled || operation->telegram_ws_cancelled
              ? OperationInterruption::kCancelled : OperationInterruption::kNone;
        });
        runtime_->MaintainWindowsLocalDpi([this, operation] {
          RefreshBoundNetwork(operation);
          {
            std::lock_guard<std::mutex> state(state_lock_);
            if (active_connect_ != operation || closing_) operation->local_dpi_cancelled = true;
          }
          const auto promoted = operation->promoted_until_elapsed_ms.load();
          if (operation->bound && !operation->ordinary_control_handoff &&
              (promoted ? !IsActiveTransportLeaseCurrent(*operation->bound, promoted)
                        : !IsConnectDeadlineCurrent(*operation->bound))) {
            operation->Interrupt(ActiveConnect::Interruption::kDeadline);
          }
          return operation->cancelled || operation->local_dpi_cancelled
              ? OperationInterruption::kCancelled : OperationInterruption::kNone;
        });
        std::lock_guard<std::mutex> state(state_lock_);
        operation->maintenance_active = false;
        snapshot_ = runtime_->Snapshot();
        if (active_connect_ == operation && snapshot_.body.rfind("phase=recovery_required;", 0) == 0) {
          operation->cleanup_attempted = true;
          watch_bound = false;
        } else if (active_connect_ == operation && !runtime_->HasWindowsLocalDpi() &&
            !runtime_->HasTelegramWS() &&
            snapshot_.body.rfind("phase=recovery_required;", 0) != 0 &&
            (!operation->bound || (had_dpi && snapshot_.body.rfind("phase=running;", 0) != 0))) {
          // Protected DPI expiry stopped Core and retained the transition
          // guard. Retire the ATS owner before its old deadline can issue a
          // second explicit Disconnect and remove that protection.
          RetireConnect();
          watch_bound = false;
        }
        execution.unlock();
        watch_changed_.notify_all();
    }
    if (!watch_bound) {
      CheckRunningEgress();
      continue;
    }
    RefreshBoundNetwork(operation);
    const auto promoted = operation->promoted_until_elapsed_ms.load();
    if (!operation->ordinary_control_handoff &&
        (promoted ? !IsActiveTransportLeaseCurrent(*operation->bound, promoted)
                  : !IsConnectDeadlineCurrent(*operation->bound))) operation->Interrupt(ActiveConnect::Interruption::kDeadline);
    if (!operation->cancelled && !operation->deadline_expired) {
      if (operation->ordinary_control_handoff) CheckRunningEgress();
      continue;
    }
    // Core lifecycle remains serial. The flag reaches cooperative startup
    // checks now; Stop waits for any in-progress native Start to return.
    std::unique_lock<std::mutex> execution(execution_lock_);
    {
      std::lock_guard<std::mutex> state(state_lock_);
      if (closing_) return;
      if (active_connect_ != operation || operation->cleanup_attempted) continue;
      operation->cleanup_attempted = true;
    }
    const auto stopped = runtime_->Disconnect(false);
    std::lock_guard<std::mutex> state(state_lock_);
    snapshot_ = runtime_->Snapshot();
    if (stopped.status == Status::kOk) {
      snapshot_ = WithFailure(snapshot_, operation->FailureStatus(), operation->FailureCode());
      RetireConnect();
    }
    // Failed restoration retains the exact owner. An explicit cancel retries;
    // timer polling must not repeatedly mutate a failed recovery transaction.
  }
}

namespace {
HANDLE OpenRecoveryClient(HANDLE pipe, DWORD* client_pid) {
  DWORD pid = 0;
  if (!pipe || !::GetNamedPipeClientProcessId(pipe, &pid) || !pid) return nullptr;
  *client_pid = pid;
  const auto process = ::OpenProcess(SYNCHRONIZE, FALSE, pid);
  if (!process || ::WaitForSingleObject(process, 0) == WAIT_TIMEOUT) return process;
  ::CloseHandle(process);
  return nullptr;
}

std::uint64_t WallMilliseconds() {
  return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::system_clock::now().time_since_epoch()).count());
}
}

RuntimeResult RuntimeDispatcher::ConfigureRecovery(const Frame& request, HANDLE client_pipe) {
  auto profiles = DecodeRecoveryProfiles(request.body);
  if (!profiles) return {Status::kInvalid, "invalid_recovery_profiles"};
  if (profiles->routes.empty()) {
    if (exits_ && exits_->profiles.digest == profiles->digest) exits_.reset();
    return {Status::kOk, "accepted"};
  }
  if (!runtime_->OwnsRecoveryProfile(profiles->digest) ||
      !runtime_->VerifiedEgress()) {
    return {Status::kNotReady, "recovery_owner_changed"};
  }
  auto next = std::make_unique<ExitRecovery>();
  next->client = OpenRecoveryClient(client_pipe, &next->client_pid);
  if (!next->client)
    return {Status::kNotReady, "recovery_owner_unavailable"};
  next->profiles = std::move(*profiles);
  next->owner_until = next->profiles.routes.front().until_ms;
  next->installed_ms = WallMilliseconds();
  next->installed_tick = ::GetTickCount64();
  exits_ = std::move(next);
  return {Status::kOk, "accepted"};
}

// Only the periodic check owns execution here. An explicit lifecycle command
// signals its cancellation before joining, including during an isolated probe.
bool RuntimeDispatcher::RecoverExit(const CheckInterruption& interrupted, bool review) {
  if (!exits_ || (!review && !runtime_->TransitionGuardArmed() && !runtime_->ReleasedForRecovery()) ||
      exits_->profiles.routes.empty() ||
      ::WaitForSingleObject(exits_->client, 0) != WAIT_OBJECT_0) return review;
  auto& session = *exits_;
  if (review && (!session.access || session.active_node.empty() ||
                 ::GetTickCount64() < session.next_review)) return true;
  if (!session.retry && !runtime_->OwnsRecoveryProfile(session.profiles.digest)) return review;
  const auto network = candidate_network_();
  if (!network) return review;
  const auto valid = [&](std::uint64_t until) {
    const auto now = WallMilliseconds();
    return now >= session.installed_ms && now < until &&
        ::GetTickCount64() - session.installed_tick < until - session.installed_ms;
  };
  const auto current = [&] {
    return interrupted() == OperationInterruption::kNone && candidate_current_(network->network.revision);
  };
  auto& rows = session.profiles.routes;
  std::string failed_digest;
  const auto try_routes = [&](std::vector<RecoveryProfile>& choices) -> std::optional<bool> {
    if (!valid(session.owner_until)) return std::nullopt;
    for (auto it = choices.begin(); it != choices.end(); ++it) {
      const auto& route = *it;
      const auto digest = ProfileDigest(route.body);
      // An immediate API refresh can repeat the failed handoff. Retry that
      // exact profile only on the next health cycle, even if its rank changed.
      if (digest.empty() || digest == failed_digest || (!session.retry && digest == session.profiles.digest) ||
          !valid(route.until_ms)) continue;
      const CheckInterruption check = [&] {
        if (!current()) return OperationInterruption::kCancelled;
        return valid(route.until_ms) && valid(session.owner_until)
            ? OperationInterruption::kNone : OperationInterruption::kDeadlineExceeded;
      };
      if (check() != OperationInterruption::kNone) return false;
      if (review && it != choices.begin()) return std::nullopt;
      if (!review && !runtime_->ProbeRecoveryProfile(route.body, *network, check)) continue;
      {
        std::lock_guard<std::mutex> state(state_lock_);
        if (closing_ || check() != OperationInterruption::kNone) return false;
        snapshot_ = runtime_->PendingSnapshot(Command::kReplaceManagedProfile);
      }
      // With Kill Switch off the old tunnel was fully stopped. Use a fresh
      // start only in that confirmed state. A retained guard always uses handoff.
      const auto result = [&] {
        if (!runtime_->ReleasedForRecovery()) return runtime_->ReplaceManagedProfile(route.body, check);
        const auto staged = runtime_->StageProfile(route.body);
        return staged.status == Status::kOk ? runtime_->Connect(digest, check) : staged;
      }();
      if (result.status == Status::kOk) {
        session.profiles.digest = digest;
        session.active_node = route.node;
        session.base = route.body;
        session.next_review = ::GetTickCount64() + 300000;
        session.owner_until = route.until_ms;
        session.retry = false;
        return true;
      }
      session.retry = !runtime_->CanRecheckEgress() &&
          (runtime_->TransitionGuardArmed() || runtime_->ReleasedForRecovery());
      if (session.retry) {
        failed_digest = digest;
        std::rotate(choices.begin(), it + 1, choices.end());
      }
      return false;
    }
    return std::nullopt;
  };
  if (!review) {
    if (session.prepared && valid(session.prepared->until_ms)) {
      if (!valid(session.owner_until)) rows.clear();
      rows.insert(rows.begin(), std::move(*session.prepared));
      session.owner_until = rows.front().until_ms;
      session.prepared.reset();
    }
    if (auto result = try_routes(rows); result && (*result || !session.retry)) return *result;
  }
  if (!session.access || ::GetTickCount64() < session.next_read) return review;
  const auto access = [&] {
    auto copy = *session.access;
    if (review) {
      copy.review_source = session.active_node;
      if (copy.country == "XB") copy.country = "DE";
      if (copy.country.empty() && !copy.node.empty()) {
        copy.country = RecoveryCountry(copy.node);
      }
      copy.node.clear();
    }
    return copy;
  }();
  if (review && !session.access->node.empty() && access.country.empty()) return true;
  const CheckInterruption check_access = [&] {
    return current() && valid(access.until_ms)
        ? OperationInterruption::kNone : OperationInterruption::kCancelled;
  };
  auto fetch = [&] {
    return RefreshRecoveryRoutes(access, session.base, WallMilliseconds(), check_access,
        [&](bool backup) { return fetch_recovery_(access, backup, network->bind_interface, check_access); });
  };
  auto update = fetch();
  if (check_access() != OperationInterruption::kNone) return review;
  if (review && !update.denied) {
    // A scheduled move always needs a new affirmative decision after the probe.
    // The timer only decides when to ask again.
    const auto schedule = [&](const RecoveryUpdate& status) {
      const auto delay = status.switch_after
          ? std::clamp(*status.switch_after, 15U, 300U)
          : (std::max)(30U, status.retry_seconds);
      const auto now = ::GetTickCount64();
      session.next_review = now + delay * 1000ULL;
      // Continuity and recovery share the device's profile-read limit.
      if (status.rate_limited) session.next_read = now + status.retry_seconds * 1000ULL;
      if (status.stable || status.reboot) session.prepared.reset();
    };
    schedule(update);
    if (!update.switch_after) return true;
    const auto verified = std::find_if(update.routes.begin(), update.routes.end(), [&](const auto& route) {
      return check_access() == OperationInterruption::kNone && valid(route.until_ms) &&
          runtime_->ProbeRecoveryProfile(route.body, *network, check_access);
    });
    if (verified == update.routes.end() || check_access() != OperationInterruption::kNone) return true;
    if (*update.switch_after != 0) {
      if (!update.reboot) session.prepared = *verified;
      return true;
    }
    auto latest = fetch();
    if (check_access() != OperationInterruption::kNone) return true;
    schedule(latest);
    if (!latest.denied) {
      if (!latest.switch_after || *latest.switch_after != 0 || latest.reboot != update.reboot) return true;
      const auto found = std::find_if(latest.routes.begin(), latest.routes.end(), [&](const auto& route) {
        return route.node == verified->node && route.body == verified->body && valid(route.until_ms);
      });
      if (found == latest.routes.end()) return true;
      std::rotate(latest.routes.begin(), found, found + 1);
    }
    update = std::move(latest);
  }
  if (update.denied) {
    // A rejected read grant cannot be reused. A healthy tunnel still has its
    // own enforced expiry, and a failed one retains the transition guard.
    exits_.reset();
    if (review) return true;
    if (runtime_->ReleasedForRecovery() || runtime_->CancelProtectedHandoff().status == Status::kOk)
      runtime_->InvalidateProfile();
    return false;
  }
  session.next_read = ::GetTickCount64() + (update.retry_seconds ? update.retry_seconds : 5U) * 1000ULL;
  if (update.routes.empty()) return review;
  session.prepared.reset();
  if (update.reboot) {
    // A failed handoff must not authorize foreign exits on the next ordinary retry.
    const auto target = RecoveryCountry(update.routes.front().node);
    const auto previous = session.owner_until;
    session.owner_until = update.routes.front().until_ms;
    if (!try_routes(update.routes).value_or(false)) {
      session.owner_until = previous;
      return false;
    }
    session.access->node.clear();
    session.access->country = target;
    session.access->temporary = true;
    rows = std::move(update.routes);
    rows.erase(std::remove_if(rows.begin(), rows.end(), [&](const auto& route) {
      return RecoveryCountry(route.node) != target;
    }), rows.end());
    std::lock_guard<std::mutex> state(state_lock_);
    temporary_country_ = target;
    return true;
  }
  rows = std::move(update.routes);
  session.owner_until = rows.front().until_ms;
  return try_routes(rows).value_or(review);
}

void RuntimeDispatcher::CheckRunningEgress() {
  std::unique_lock<std::mutex> state(state_lock_);
  if (closing_) return;
  std::unique_lock<std::mutex> execution(execution_lock_, std::try_to_lock);
  if (!execution.owns_lock()) return;
  const bool running = runtime_->CanRecheckEgress();
  if (!running && !(exits_ && exits_->retry &&
                    (runtime_->TransitionGuardArmed() || runtime_->ReleasedForRecovery()))) {
    egress_schedule_.Reset();
    return;
  }
  const auto now = ::GetTickCount64();
  if (!egress_schedule_.IsDue(now, network_.Revision())) return;
  auto cancelled = std::make_shared<std::atomic<bool>>(false);
  egress_check_cancelled_ = cancelled;
  egress_traffic_ = runtime_->RunningTrafficCore();
  state.unlock();
  const CheckInterruption interrupted = [cancelled] {
    return cancelled->load() ? OperationInterruption::kCancelled : OperationInterruption::kNone;
  };
  bool healthy = running && runtime_->RecheckEgress(interrupted,
      now + runtime_->EgressCheckBudgetMs()).status == Status::kOk;
  state.lock();
  egress_traffic_ = nullptr;
  if (!closing_ && !cancelled->load() && !active_connect_ && exits_ &&
      (!healthy || (exits_->access && !exits_->active_node.empty() && now >= exits_->next_review))) {
    if (runtime_->ReleasedForRecovery()) exits_->retry = true;
    snapshot_ = runtime_->Snapshot();
    state.unlock();
    healthy = RecoverExit(interrupted, healthy);
    state.lock();
  }
  if (!closing_) {
    if (!cancelled->load()) egress_schedule_.Checked(::GetTickCount64(), healthy);
    snapshot_ = runtime_->Snapshot();
  }
  egress_check_cancelled_.reset();
  watch_changed_.notify_all();
}

// The helper's regular health check can stop an expired tunnel. Join that
// check for at most part of a sample period, then read the current Core.
// Never queue behind a user connection change or cancel maintenance.
void RuntimeDispatcher::WaitForMaintenance(std::unique_lock<std::mutex>& state,
                                            std::unique_lock<std::mutex>& execution, ULONGLONG deadline) {
  if (execution.owns_lock()) return;
  const auto owner = active_connect_;
  const auto now = ::GetTickCount64();
  if (!owner || !owner->maintenance_active || closing_ || now >= deadline) return;
  const auto budget = (std::min)(deadline - now, ULONGLONG{650});
  watch_changed_.wait_for(state, std::chrono::milliseconds(budget), [&] {
    return closing_ || owner != active_connect_ || !owner->maintenance_active;
  });
  if (!closing_ && active_connect_ == owner && !owner->maintenance_active &&
      ::GetTickCount64() < deadline) {
    (void)execution.try_lock();
  }
}

// Readers that require the final verified state may join a periodic check.
// Never interrupt it or wait for a competing connection change.
void RuntimeDispatcher::WaitForEgressRead(std::unique_lock<std::mutex>& execution, ULONGLONG deadline) {
  if (execution.owns_lock()) return;
  std::unique_lock<std::mutex> state(state_lock_);
  const auto check = egress_check_cancelled_;
  const auto now = ::GetTickCount64();
  if (check && now < deadline) {
    watch_changed_.wait_for(state, std::chrono::milliseconds(deadline - now), [&] {
      return closing_ || egress_check_cancelled_ != check;
    });
  }
  if (!closing_ && (!check || !check->load()) && !egress_check_cancelled_ && ::GetTickCount64() < deadline) {
    (void)execution.try_lock();
  }
}

RuntimeResult RuntimeDispatcher::Cancel(const std::string& body) {
  const auto target = DecodeCancellationTarget(body);
  if (!target) return {Status::kInvalid, "invalid_cancellation_target"};
  std::lock_guard<std::mutex> state(state_lock_);
  if (!active_connect_ ||
      active_connect_->target.session_token != target->session_token ||
      active_connect_->target.operation_nonce != target->operation_nonce) {
    return {Status::kNotReady, "operation_not_active"};
  }
  active_connect_->Interrupt(ActiveConnect::Interruption::kCancelled);
  active_connect_->cleanup_attempted = false;
  watch_changed_.notify_all();
  return {Status::kOk, "cancellation_requested"};
}

void RuntimeDispatcher::RetireConnect() {
  if (active_connect_ && active_connect_->bound) stopped_connect_ = active_connect_->target;
  active_connect_.reset();
}

RuntimeResult RuntimeDispatcher::CancelAndConfirm(const std::string& body) {
  const auto target = DecodeCancellationTarget(body);
  if (!target) return {Status::kInvalid, "invalid_cancellation_target"};
  std::shared_ptr<ActiveConnect> operation;
  {
    std::lock_guard<std::mutex> state(state_lock_);
    if (stopped_connect_ && SameTarget(*stopped_connect_, *target)) return {Status::kOk, "settled=1"};
    operation = active_connect_;
    if (!operation || !operation->bound || !SameTarget(operation->target, *target)) {
      return {Status::kOk, "settled=0"};
    }
    operation->Interrupt(ActiveConnect::Interruption::kCancelled);
  }
  // Signal first, then join the serial runtime owner. A queued/native Start
  // must return before Stop can confirm restoration of this exact invocation.
  std::unique_lock<std::mutex> execution(execution_lock_);
  {
    std::lock_guard<std::mutex> state(state_lock_);
    if (stopped_connect_ && SameTarget(*stopped_connect_, *target)) return {Status::kOk, "settled=1"};
    if (active_connect_ != operation) return {Status::kOk, "settled=0"};
    operation->cleanup_attempted = true;
  }
  const auto result = runtime_->Disconnect(false);
  std::lock_guard<std::mutex> state(state_lock_);
  snapshot_ = runtime_->Snapshot();
  if (result.status != Status::kOk) return {Status::kOk, "settled=0"};
  RetireConnect();
  return {Status::kOk, "settled=1"};
}

RuntimeResult RuntimeDispatcher::Execute(const Frame& request, HANDLE stop_event,
                                         ULONGLONG deadline, HANDLE client_pipe) {
  if (request.command == Command::kReadTunnelTraffic) {
    // Pin the live Core only for the local counter read. Release execution
    // before state so a concurrent Stop cannot mistake this sample for Start.
    std::unique_lock<std::mutex> state(state_lock_);
    std::unique_lock<std::mutex> execution(execution_lock_, std::try_to_lock);
    WaitForMaintenance(state, execution, deadline);
    CoreRuntime* core = nullptr;
    if (execution.owns_lock()) {
      core = runtime_->RunningTrafficCore();
    } else {
      // CheckRunningEgress holds execution throughout. Pin its read-only
      // counter source until the call returns, without reading host state.
      if (!closing_ && egress_check_cancelled_ && !egress_check_cancelled_->load()) core = egress_traffic_;
    }
    if (!core) return {Status::kNotReady, {}};
    auto totals = core->ReadTunnelTraffic();
    return {totals.empty() ? Status::kNotReady : Status::kOk, std::move(totals)};
  }
  if (request.command == Command::kConnectionSpeedTest || request.command == Command::kCheckServices) {
    const bool services = request.command == Command::kCheckServices;
    std::unique_lock<std::mutex> speed_test(speed_test_lock_, std::try_to_lock);
    if (!speed_test.owns_lock()) return {Status::kNotReady, "speed_test_busy"};
    ConnectionSpeedTest test;
    {
      std::unique_lock<std::mutex> execution(execution_lock_, std::try_to_lock);
      WaitForEgressRead(execution, deadline);
      if (execution.owns_lock()) test = runtime_->PrepareRouteCheck(request.body, services);
    }
    if (!test) return {Status::kNotReady, "speed_test_unavailable"};
    const auto network = candidate_network_();
    const CheckInterruption interrupted = [&] {
      DWORD available = 0;
      if (::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0 ||
          (network && !candidate_current_(network->network.revision)) ||
          (client_pipe != nullptr && !::PeekNamedPipe(client_pipe, nullptr, 0, nullptr, &available, nullptr))) {
        return OperationInterruption::kCancelled;
      }
      return ::GetTickCount64() >= deadline ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kNone;
    };
    auto result = test(interrupted);
    std::unique_lock<std::mutex> execution(execution_lock_, std::try_to_lock);
    if (!result.empty()) WaitForEgressRead(execution, deadline);
    if (result.empty() || !execution.owns_lock() || interrupted() != OperationInterruption::kNone ||
        !runtime_->PrepareRouteCheck(request.body, services)) return {Status::kNotReady, "speed_test_incomplete"};
    return {Status::kOk, std::move(result)};
  }
  if (request.command == Command::kProbeCandidate) return ProbeCandidate(request, stop_event, deadline, client_pipe);
  if (request.command == Command::kCancelCandidateProbe) return CancelCandidateProbe(request.body);
  if (request.command == Command::kObserveNetworkContext) {
    const auto observation = DecodeNetworkObservation(request.body);
    if (!observation) return {Status::kInvalid, "invalid_network_observation"};
    const auto context = candidate_network_();
    if (!context) return {Status::kOk, "unavailable;unknown"};
    const CheckInterruption interrupted = [&, revision = context->network.revision] {
      DWORD available = 0;
      if (::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0 || !candidate_current_(revision) ||
          (client_pipe != nullptr && !::PeekNamedPipe(client_pipe, nullptr, 0, nullptr, &available, nullptr))) {
        return OperationInterruption::kCancelled;
      }
      return ::GetTickCount64() >= deadline ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kNone;
    };
    const auto status = ObserveWindowsNetworkContext(*observation, context->network_class,
                                                     context->bind_interface, interrupted);
    if (interrupted() != OperationInterruption::kNone) return {Status::kOk, "unavailable;unknown"};
    return {Status::kOk, status + ";" + context->network_class};
  }
  if (request.command == Command::kReadCandidateNetwork) {
    if (!request.body.empty()) return {Status::kInvalid, "invalid_network_context_request"};
    const auto context = candidate_network_();
    return {Status::kOk, context ? context->selection_key + ";" +
        context->network.reference + ";" + context->network_class + ";" +
        (context->ipv6_available.has_value() ? (*context->ipv6_available ? "1" : "0") : "unknown") : "unavailable"};
  }
  if (request.command == Command::kCancel) return Cancel(request.body);
  if (request.command == Command::kCancelConnectAndConfirm) return CancelAndConfirm(request.body);
  if (request.command == Command::kReadBootClock) {
    if (!request.body.empty()) return {Status::kInvalid, "runtime_clock_invalid_request"};
    const auto clock = ReadBootClockJson();
    return clock ? RuntimeResult{Status::kOk, *clock}
                 : RuntimeResult{Status::kNotReady, "runtime_clock_unavailable"};
  }
  if (request.command == Command::kReadTransportNetworkContext) {
    if (!request.body.empty()) return {Status::kInvalid, "invalid_network_context_request"};
    const auto context = network_.ReadContext();
    return context ? RuntimeResult{Status::kOk, context->reference}
                   : RuntimeResult{Status::kNotReady, "network_context_unavailable"};
  }
  if (request.command == Command::kDiagnosticState) {
    if (!request.body.empty()) return {Status::kInvalid, "invalid_diagnostic_request"};
    return runtime_->CrashDiagnostics();
  }
  if (request.command == Command::kStatus) {
    std::shared_ptr<ActiveConnect> operation;
    {
      std::lock_guard<std::mutex> state(state_lock_);
      operation = active_connect_;
    }
    RefreshBoundNetwork(operation);
    std::lock_guard<std::mutex> state(state_lock_);
    auto result = ProjectBoundState(snapshot_);
    if (!temporary_country_.empty() && result.body.rfind("phase=running;", 0) == 0 &&
        result.body.find(";core_egress_validated=1;dns_ready=1;") != std::string::npos)
      result.body += ";temporary_country=" + temporary_country_;
    return result;
  }
  std::optional<BoundConnectTarget> bound;
  if (request.command == Command::kConnectWithIdentity) {
    bound = DecodeBoundConnect(request.body);
    if (!bound) return {Status::kInvalid, "invalid_connect_identity"};
    if (!IsConnectDeadlineCurrent(*bound)) {
      std::lock_guard<std::mutex> state(state_lock_);
      stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
      return {Status::kDeadlineExceeded, "connect_deadline"};
    }
  }
  const bool control_read = request.command == Command::kConfigureRecoveryAccess ||
                            request.command == Command::kConfigureRecoveryProfiles ||
                            request.command == Command::kReadSmartAccessRestrictions ||
                            request.command == Command::kReadSmartAccessLeases;
  std::unique_lock<std::mutex> execution(execution_lock_, std::defer_lock);
  bool join_check = false;
  {
    std::unique_lock<std::mutex> state(state_lock_);
    (void)execution.try_lock();
    if (control_read || request.command == Command::kAcknowledgeSmartAccessRestrictions ||
        request.command == Command::kReplaceManagedProfile) {
      WaitForMaintenance(state, execution, deadline);
    }
    if (!execution.owns_lock() && !control_read) {
      if (egress_check_cancelled_) {
        *egress_check_cancelled_ = true;
        join_check = true;
      }
      if (request.command == Command::kDisconnect && active_connect_ &&
          active_connect_->maintenance_active) {
        active_connect_->local_dpi_cancelled = true;
        active_connect_->telegram_ws_cancelled = true;
        join_check = true;
      }
    }
  }
  // Join a known background check outside state_lock_. A competing user
  // command still gets runtime_busy instead of acting on a later connection.
  if (join_check) execution.lock();
  if (!execution.owns_lock() && control_read) WaitForEgressRead(execution, deadline);
  if (!execution.owns_lock()) {
    std::lock_guard<std::mutex> state(state_lock_);
    if (bound) stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
    return ProjectBoundState(WithFailure(snapshot_, Status::kNotReady, "runtime_busy"));
  }
  if (request.command == Command::kConfigureRecoveryAccess) {
    auto access = DecodeRecoveryAccess(request.body);
    DWORD pid = 0;
    if (!access || !exits_ || !client_pipe || !::GetNamedPipeClientProcessId(client_pipe, &pid) ||
        pid != exits_->client_pid || ::WaitForSingleObject(exits_->client, 0) != WAIT_TIMEOUT ||
        access->digest != exits_->profiles.digest || !runtime_->OwnsRecoveryProfile(access->digest) ||
        !runtime_->VerifiedEgress() || access->until_ms <= WallMilliseconds())
      return {Status::kNotReady, "recovery_owner_changed"};
    const auto& routes = exits_->profiles.routes;
    const auto owner = std::find_if(routes.begin(), routes.end(),
        [&](const auto& route) { return ProfileDigest(route.body) == access->digest; });
    if (owner == routes.end()) return {Status::kNotReady, "recovery_owner_changed"};
    exits_->base = owner->body;
    exits_->active_node = std::move(access->review_source);
    access->review_source.clear();
    exits_->access = std::move(access);
    return {Status::kOk, "accepted"};
  }
  if (request.command == Command::kConfigureRecoveryProfiles) return ConfigureRecovery(request, client_pipe);
  if (!control_read) egress_schedule_.Reset();
  if (request.command == Command::kInitialize && exits_) {
    DWORD pid = 0;
    if (auto client = OpenRecoveryClient(client_pipe, &pid)) {
      ::CloseHandle(exits_->client);
      exits_->client_pid = pid;
      exits_->client = client;
    }
  }
  if (request.command == Command::kDisconnect || request.command == Command::kInvalidateProfile ||
      request.command == Command::kStageProfile || request.command == Command::kStageBoundProfile ||
      IsConnectCommand(request.command)) {
    exits_.reset();
    std::lock_guard<std::mutex> state(state_lock_);
    temporary_country_.clear();
  }
  std::optional<std::uint64_t> network_revision;
  std::optional<CandidateNetworkContext> local_dpi_network;
  const bool requests_dpi = IsConnectCommand(request.command) &&
      (request.command == Command::kReplaceManagedProfile
          ? runtime_->ReplacementRequestsWindowsLocalDpi(request.body) : runtime_->RequestsWindowsLocalDpi());
  const bool requests_telegram = IsConnectCommand(request.command) &&
      (request.command == Command::kReplaceManagedProfile
          ? runtime_->ReplacementRequestsTelegramWS(request.body) : runtime_->RequestsTelegramWS());
  if (bound || request.command == Command::kReplaceManagedProfile) {
    const auto context = network_.ReadContext();
    if (!context || (bound && context->reference != bound->network_context_ref) || !network_.IsCurrent(context->revision)) {
      std::lock_guard<std::mutex> state(state_lock_);
      stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
      return ProjectBoundState(WithFailure(snapshot_, Status::kNotReady, "network_context_unavailable"));
    }
    network_revision = context->revision;
  }
  if (requests_dpi || requests_telegram) {
    const auto context = candidate_network_();
    if (context && candidate_current_(context->network.revision) &&
        (!bound || context->network.reference == bound->network_context_ref)) {
      local_dpi_network = context;
      if (requests_dpi) network_revision = context->network.revision;
    }
  }
  if (request.command == Command::kPromoteTransportLease) {
    const auto promotion = DecodeTransportLeasePromotion(request.body);
    const auto active_until = promotion ? ActiveTransportLeaseDeadline(*promotion) : std::nullopt;
    if (!promotion || !active_until) return {Status::kInvalid, "transport_lease_handoff_invalid"};
    std::shared_ptr<ActiveConnect> owner;
    const auto current = [&] {
      return owner && owner == active_connect_ && owner->bound &&
          SameTarget(owner->target, promotion->target) &&
          owner->bound->profile_digest == promotion->profile_digest &&
          !owner->cancelled && !owner->deadline_expired && !owner->cleanup_attempted &&
          owner->promoted_until_elapsed_ms.load() == 0 &&
          owner->network_revision && network_.IsCurrent(*owner->network_revision) &&
          IsConnectDeadlineCurrent(*owner->bound) &&
          ::WaitForSingleObject(owner->client_process, 0) == WAIT_TIMEOUT &&
          ::GetTickCount64() < deadline && ::WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0;
    };
    {
      std::lock_guard<std::mutex> state(state_lock_);
      owner = active_connect_;
      if (!current()) return {Status::kNotReady, "connect_owner_changed"};
    }
    RefreshBoundNetwork(owner);
    if (owner->cancelled) return {Status::kNotReady, "connect_owner_changed"};
    const auto result = runtime_->PromoteTransportLease(*promotion);
    RefreshBoundNetwork(owner);
    {
      std::lock_guard<std::mutex> state(state_lock_);
      if (result.status == Status::kOk && current() &&
          IsActiveTransportLeaseCurrent(*owner->bound, *active_until)) {
        owner->promoted_until_elapsed_ms = *active_until;
        owner->promoted_lease_ref = promotion->endpoint_lease_ref;
        snapshot_ = runtime_->Snapshot();
        watch_changed_.notify_all();
        return ProjectBoundState(snapshot_);
      }
    }
    // The Core may have accepted a promotion before the owner or ACK changed.
    const auto stopped = runtime_->Disconnect(false);
    {
      std::lock_guard<std::mutex> state(state_lock_);
      snapshot_ = runtime_->Snapshot();
      if (stopped.status == Status::kOk && active_connect_ == owner) RetireConnect();
      else if (active_connect_ == owner) owner->cleanup_attempted = true;
    }
    return {Status::kNotReady, "transport_lease_handoff_unconfirmed"};
  }
  if (request.command == Command::kRevokeTransportLease) {
    const auto revocation = DecodeTransportLeaseRevocation(request.body);
    if (!revocation) return {Status::kInvalid, "transport_lease_revocation_invalid"};
    std::shared_ptr<ActiveConnect> owner;
    {
      std::lock_guard<std::mutex> state(state_lock_);
      owner = active_connect_;
      if (!owner || !owner->bound || !SameTarget(owner->target, revocation->target) ||
          owner->bound->profile_digest != revocation->profile_digest ||
          owner->promoted_lease_ref != revocation->endpoint_lease_ref ||
          owner->promoted_until_elapsed_ms.load() == 0 || owner->transport_terminated.load() || owner->cancelled ||
          owner->deadline_expired || owner->cleanup_attempted ||
          ::WaitForSingleObject(owner->client_process, 0) != WAIT_TIMEOUT ||
          ::GetTickCount64() >= deadline || ::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0) {
        return {Status::kNotReady, "connect_owner_changed"};
      }
    }
    RefreshBoundNetwork(owner);
    if (owner->cancelled) return {Status::kNotReady, "connect_owner_changed"};
    if (revocation->terminate_active) {
      // Status does not hold the execution lock. Once a terminal revoke is
      // admitted, never project the old lease as active while Core settles it.
      std::lock_guard<std::mutex> state(state_lock_);
      if (active_connect_ != owner || owner->cancelled || owner->deadline_expired) {
        return {Status::kNotReady, "connect_owner_changed"};
      }
      owner->transport_terminated = true;
    }
    const auto result = runtime_->RevokeTransportLease(*revocation);
    RefreshBoundNetwork(owner);
    {
      std::lock_guard<std::mutex> state(state_lock_);
      if (result.status == Status::kOk && active_connect_ == owner && !owner->cancelled &&
          !owner->deadline_expired && owner->promoted_lease_ref == revocation->endpoint_lease_ref) {
        snapshot_ = runtime_->Snapshot();
        return ProjectBoundState(snapshot_);
      }
    }
    const auto stopped = runtime_->Disconnect(false);
    {
      std::lock_guard<std::mutex> state(state_lock_);
      snapshot_ = runtime_->Snapshot();
      if (stopped.status == Status::kOk && active_connect_ == owner) RetireConnect();
      else if (active_connect_ == owner) owner->cleanup_attempted = true;
    }
    return {Status::kNotReady, "transport_lease_revocation_unconfirmed"};
  }
  if (request.command == Command::kConfigureBoundSmartAccessRuntimeControl) {
    if (!IsBoundSmartAccessRuntimeControl(request.body)) return {Status::kInvalid, "invalid_runtime_control"};
    const auto target = DecodeCancellationTarget(request.body.substr(0, 64));
    const auto body = request.body.substr(65);
    std::shared_ptr<ActiveConnect> owner;
    const auto current = [&] {
      return owner && owner == active_connect_ && owner->bound &&
          SameTarget(owner->target, *target) && !owner->cancelled && !owner->deadline_expired && !owner->cleanup_attempted &&
          owner->network_revision && network_.IsCurrent(*owner->network_revision) &&
          owner->bound->profile_digest == body.substr(0, 64) &&
          (owner->ordinary_control_handoff || IsConnectDeadlineCurrent(*owner->bound)) &&
          ::GetTickCount64() < deadline && ::WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0;
    };
    {
      std::lock_guard<std::mutex> state(state_lock_);
      owner = active_connect_;
      if (!current()) return {Status::kNotReady, "connect_owner_changed"};
    }
    RefreshBoundNetwork(owner);
    if (owner->cancelled) return {Status::kNotReady, "connect_owner_changed"};
    // The execution lock excludes Stop and replacement for the whole native
    // mutation. Cancellation may signal concurrently; it suppresses receipt
    // publication and its serial cleanup follows this command.
    const auto result = runtime_->ConfigureSmartAccessRuntimeControl(body, false, [&] {
      std::lock_guard<std::mutex> state(state_lock_);
      if (current()) return OperationInterruption::kNone;
      return owner && owner->bound &&
          (owner->deadline_expired || (!owner->ordinary_control_handoff && !IsConnectDeadlineCurrent(*owner->bound)) ||
            ::GetTickCount64() >= deadline)
          ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kCancelled;
    });
    RefreshBoundNetwork(owner);
    std::lock_guard<std::mutex> state(state_lock_);
    snapshot_ = runtime_->Snapshot();
    if (current() && !owner->requires_transport_lease && result.status == Status::kOk &&
        result.body == "configured=1" && IsWindowsFirstProviderQaRuntimeControl(body.substr(65))) {
      // Core accepted the QA worker and the same owner's one Smart probe.
      // Only startup ends here; request/network/app-death/Stop fences remain.
      owner->ordinary_control_handoff = true;
      watch_changed_.notify_all();
    }
    return current() ? result : RuntimeResult{Status::kNotReady, "connect_owner_changed"};
  }
  const auto operation = IsConnectCommand(request.command)
                             ? std::make_shared<ActiveConnect>() : nullptr;
  if (bound || local_dpi_network) {
    DWORD client_pid = 0;
    if (::GetNamedPipeClientProcessId(client_pipe, &client_pid) == FALSE || client_pid == 0) {
      std::lock_guard<std::mutex> state(state_lock_);
      stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
      if (bound) return {Status::kNotReady, "connect_owner_unavailable"};
      local_dpi_network.reset();
    } else {
      operation->client_process = ::OpenProcess(SYNCHRONIZE, FALSE, client_pid);
    }
    if (operation->client_process == nullptr ||
        ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT) {
      std::lock_guard<std::mutex> state(state_lock_);
      stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
      if (bound) return {Status::kNotReady, "connect_owner_unavailable"};
      local_dpi_network.reset();
    }
  }
  {
    std::lock_guard<std::mutex> state(state_lock_);
    if (active_connect_ && active_connect_->bound &&
        (operation || request.command == Command::kInitialize || request.command == Command::kStageProfile ||
         request.command == Command::kStageBoundProfile ||
         request.command == Command::kInvalidateProfile)) {
      if (bound) stopped_connect_ = CancellationTarget{request.session_token, request.operation_nonce};
      return ProjectBoundState(WithFailure(snapshot_, Status::kNotReady, "runtime_busy"));
    }
    if (operation) {
      operation->target = {request.session_token, request.operation_nonce};
      operation->bound = bound;
      operation->requires_transport_lease = bound && runtime_->RequiresBoundConnect();
      operation->network_revision = network_revision;
      operation->local_dpi_owner = requests_dpi && local_dpi_network.has_value();
      operation->telegram_ws_owner = requests_telegram && local_dpi_network.has_value();
      if (operation->telegram_ws_owner) operation->telegram_ws_network_revision = local_dpi_network->network.revision;
      operation->protected_handoff = request.command == Command::kReplaceManagedProfile || runtime_->TransitionGuardArmed();
      if (bound) operation->stopping_snapshot = runtime_->PendingSnapshot(Command::kDisconnect);
      active_connect_ = operation;
    }
    snapshot_ = (request.command == Command::kRevokeSmartAccessLease || request.command == Command::kRevokeRoutingCatalog ||
        request.command == Command::kRevokeSmartAccessPolicy || request.command == Command::kRevokeRoutingCatalogService ||
        request.command == Command::kRenewSmartAccessLease || request.command == Command::kConfigureSmartAccessRuntimeControl ||
        request.command == Command::kReadSmartAccessRestrictions || request.command == Command::kAcknowledgeSmartAccessRestrictions ||
        request.command == Command::kReadSmartAccessLeases || request.command == Command::kConfigureSmartAccessRenewal)
        ? runtime_->Snapshot() : runtime_->PendingSnapshot(request.command);
  }
  const bool had_local_dpi = runtime_->HasWindowsLocalDpi();
  RuntimeResult result;
  switch (request.command) {
    case Command::kInitialize: result = runtime_->Initialize(); break;
    case Command::kStageProfile: result = runtime_->StageProfile(request.body); break;
    case Command::kStageBoundProfile: result = runtime_->StageProfile(request.body, true); break;
    case Command::kInvalidateProfile: result = runtime_->InvalidateProfile(); break;
    case Command::kConnect:
    case Command::kConnectWithIdentity:
    case Command::kReplaceManagedProfile: {
      const CheckInterruption interrupted = [this, operation, stop_event, deadline] {
        if (operation->interruption == ActiveConnect::Interruption::kNone &&
            ::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0) {
          operation->Interrupt(ActiveConnect::Interruption::kCancelled);
        }
        if ((operation->bound || operation->local_dpi_owner) && (operation->client_process == nullptr ||
            ::WaitForSingleObject(operation->client_process, 0) != WAIT_TIMEOUT)) operation->Interrupt(ActiveConnect::Interruption::kOwnerChanged);
        if (operation->network_revision &&
            !(operation->local_dpi_owner ? candidate_current_(*operation->network_revision)
                                        : network_.IsCurrent(*operation->network_revision))) operation->Interrupt(ActiveConnect::Interruption::kNetworkChanged);
        if (operation->local_dpi_owner) {
          std::lock_guard<std::mutex> state(state_lock_);
          if (active_connect_ != operation) operation->Interrupt(ActiveConnect::Interruption::kOwnerChanged);
        }
        if (operation->interruption != ActiveConnect::Interruption::kNone) {
          return operation->FailureStatus() == Status::kDeadlineExceeded
              ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kCancelled;
        }
        if (operation->bound && (operation->deadline_expired || !IsConnectDeadlineCurrent(*operation->bound))) {
          operation->Interrupt(ActiveConnect::Interruption::kDeadline);
          return OperationInterruption::kDeadlineExceeded;
        }
        if (::GetTickCount64() >= deadline) {
          operation->Interrupt(ActiveConnect::Interruption::kDeadline);
          return OperationInterruption::kDeadlineExceeded;
        }
        return OperationInterruption::kNone;
      };
      const CheckInterruption telegram_interrupted = [this, operation, &interrupted] {
        const auto global = interrupted();
        if (global != OperationInterruption::kNone) return global;
        RefreshBoundNetwork(operation);
        {
          std::lock_guard<std::mutex> state(state_lock_);
          if (active_connect_ != operation) operation->telegram_ws_cancelled = true;
        }
        return operation->telegram_ws_cancelled ? OperationInterruption::kCancelled : OperationInterruption::kNone;
      };
      result = request.command == Command::kReplaceManagedProfile
          ? runtime_->ReplaceManagedProfile(request.body, interrupted, local_dpi_network, telegram_interrupted)
          : bound ? runtime_->ConnectWithIdentity(*bound, interrupted, local_dpi_network, telegram_interrupted)
                  : runtime_->Connect(request.body, interrupted, local_dpi_network, telegram_interrupted);
      break;
    }
    case Command::kDisconnect: result = runtime_->Disconnect(); break;
    case Command::kRevokeSmartAccessLease: result = runtime_->RevokeSmartAccessLease(request.body); break;
    case Command::kRevokeRoutingCatalog: result = runtime_->RevokeRoutingCatalog(request.body); break;
    case Command::kRevokeSmartAccessPolicy: result = runtime_->RevokeSmartAccessPolicy(request.body); break;
    case Command::kRevokeRoutingCatalogService: result = runtime_->RevokeRoutingCatalogService(request.body); break;
    case Command::kRenewSmartAccessLease: result = runtime_->RenewSmartAccessLease(request.body); break;
    case Command::kConfigureSmartAccessRuntimeControl: result = runtime_->ConfigureSmartAccessRuntimeControl(request.body); break;
    case Command::kConfigureSmartAccessRenewal: result = runtime_->ConfigureSmartAccessRuntimeControl(request.body, true); break;
    case Command::kReadSmartAccessRestrictions: result = runtime_->ReadSmartAccessRestrictions(); break;
    case Command::kReadSmartAccessLeases: result = runtime_->ReadSmartAccessLeases(request.body); break;
    case Command::kAcknowledgeSmartAccessRestrictions: result = runtime_->AcknowledgeSmartAccessRestrictions(request.body); break;
    default: result = {Status::kNotReady, "runtime_not_owned"}; break;
  }
  // Capture the cooperative failure before rollback/network observations can
  // describe a different interruption. Preserve recovery and other errors.
  if (operation && (result.body == "operation_cancelled" ||
      result.body.find(";failure=operation_cancelled") != std::string::npos)) {
    operation->Interrupt(ActiveConnect::Interruption::kCancelled);
    result = WithFailure(std::move(result), operation->FailureStatus(), operation->FailureCode());
  } else if (operation && (result.body == "connect_deadline" || result.body == "deadline_exceeded" ||
      result.body.find(";failure=connect_deadline") != std::string::npos ||
      result.body.find(";failure=deadline_exceeded") != std::string::npos)) {
    operation->Interrupt(ActiveConnect::Interruption::kDeadline);
    result = WithFailure(std::move(result), operation->FailureStatus(), operation->FailureCode());
  }
  bool cancel_after_commit = false;
  RefreshBoundNetwork(operation);
  if (operation && operation->network_revision &&
      !(operation->local_dpi_owner ? candidate_current_(*operation->network_revision)
                                  : network_.IsCurrent(*operation->network_revision))) operation->Interrupt(ActiveConnect::Interruption::kNetworkChanged);
  {
    std::lock_guard<std::mutex> state(state_lock_);
    // Bound owners survive successful start. Retire other owners under the
    // cancellation-matching lock so late cancellation cannot reach a successor.
    if (operation && bound && !IsConnectDeadlineCurrent(*bound)) {
      operation->Interrupt(ActiveConnect::Interruption::kDeadline);
    }
    cancel_after_commit = operation && (operation->cancelled || operation->deadline_expired) && result.status == Status::kOk;
    if (!cancel_after_commit) {
      snapshot_ = runtime_->Snapshot();
      if (operation) {
        const bool recovery = snapshot_.body.rfind("phase=recovery_required;", 0) == 0;
        if ((!bound && !runtime_->HasWindowsLocalDpi() && !runtime_->HasTelegramWS()) ||
            (result.status != Status::kOk && !recovery)) RetireConnect();
        else if (result.status != Status::kOk) operation->cleanup_attempted = true;
      } else if (request.command == Command::kDisconnect && result.status == Status::kOk) {
        RetireConnect();
      } else if (had_local_dpi && active_connect_ && active_connect_->local_dpi_owner &&
                 snapshot_.body.rfind("phase=recovery_required;", 0) == 0) {
        active_connect_->cleanup_attempted = true;
      } else if (active_connect_ && active_connect_->local_dpi_owner &&
                 !runtime_->HasWindowsLocalDpi() && !runtime_->HasTelegramWS() &&
                 snapshot_.body.rfind("phase=recovery_required;", 0) != 0 &&
                 (!active_connect_->bound || (had_local_dpi && snapshot_.body.rfind("phase=running;", 0) != 0))) {
        RetireConnect();
      }
    }
  }
  if (cancel_after_commit) {
    result = operation->protected_handoff
        ? runtime_->CancelProtectedHandoff() : runtime_->Disconnect(false);
    if (result.status == Status::kOk) {
      result = WithFailure(std::move(result), operation->FailureStatus(), operation->FailureCode());
    }
    std::lock_guard<std::mutex> state(state_lock_);
    snapshot_ = runtime_->Snapshot();
    if (bound && snapshot_.body.rfind("phase=recovery_required;", 0) == 0) {
      operation->cleanup_attempted = true;
    } else {
      RetireConnect();
    }
  }
  watch_changed_.notify_all();
  std::lock_guard<std::mutex> state(state_lock_);
  return ProjectBoundState(std::move(result));
}

RuntimeResult RuntimeDispatcher::CancelCandidateProbe(const std::string& body) {
  const auto target = DecodeCancellationTarget(body);
  if (!target) return {Status::kInvalid, "invalid_cancel_target"};
  std::lock_guard<std::mutex> lock(probes_lock_);
  for (const auto& probe : probes_) {
    if (SameTarget(probe->target, *target)) {
      probe->cancelled = true;
      return {Status::kOk, "cancel_requested"};
    }
  }
  // The request may still be entering the dispatcher. The client retries until
  // the original response; only that response proves Close/join completed.
  return {Status::kNotReady, "operation_not_active"};
}

RuntimeResult RuntimeDispatcher::ProbeCandidate(const Frame& frame, HANDLE stop_event,
                                                ULONGLONG deadline, HANDLE client_pipe) {
  const auto request = DecodeCandidateProbe(frame.body);
  if (!request) return {Status::kInvalid, "invalid_probe_request"};
  const auto failed = [](const char* kind) {
    return RuntimeResult{Status::kOk, std::string("{\"success\":false,\"failure_kind\":\"") + kind + "\",\"duration_ms\":0}"};
  };
  auto operation = std::make_shared<ActiveProbe>();
  operation->target = {frame.session_token, frame.operation_nonce};
  operation->id = request->probe_id;
  {
    std::lock_guard<std::mutex> lock(probes_lock_);
    if (probes_.size() >= 4 || std::any_of(probes_.begin(), probes_.end(), [&](const auto& row) {
          return row->id == request->probe_id;
        })) return failed("unavailable");
    probes_.push_back(operation);
  }
  // Retire after the blocking Core call has closed its isolated instance.
  struct Retire {
    RuntimeDispatcher* owner;
    std::shared_ptr<ActiveProbe> operation;
    ~Retire() {
      std::lock_guard<std::mutex> lock(owner->probes_lock_);
      auto& rows = owner->probes_;
      rows.erase(std::remove(rows.begin(), rows.end(), operation), rows.end());
    }
  } retire{this, operation};
  auto* core = runtime_->CandidateProbeCore();
  if (core == nullptr) return failed("unavailable");
  const auto network = candidate_network_();
  if (!network || network->network.reference != request->network_context_ref) return failed("network_changed");
  const CheckInterruption interrupted = [&, revision = network->network.revision] {
    DWORD available = 0;
    if (operation->cancelled || ::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0 ||
        !candidate_current_(revision) ||
        (client_pipe != nullptr && !::PeekNamedPipe(client_pipe, nullptr, 0, nullptr, &available, nullptr))) {
      return OperationInterruption::kCancelled;
    }
    return ::GetTickCount64() >= deadline ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kNone;
  };
  const auto result = core->ProbeCandidate(*request, network->bind_interface, interrupted);
  const bool network_changed = !candidate_current_(network->network.revision);
  if (result.empty() || result.size() > kMaxCandidateProbeResultBodySize ||
      std::any_of(result.begin(), result.end(), [](unsigned char c) { return c < 32 || c > 126; })) {
    return failed(network_changed ? "network_changed" : operation->cancelled ? "cancelled" : "unavailable");
  }
  if (network_changed || operation->cancelled) {
    // Core has joined its IO. Retain its stage/cause/timing while rejecting
    // late success under the current host cancellation or network ownership.
    const auto cancelled = CancelWindowsCandidateProbeResult(result, network_changed);
    return cancelled.empty() ? failed(network_changed ? "network_changed" : "cancelled")
                             : RuntimeResult{Status::kOk, cancelled};
  }
  return {Status::kOk, result};
}

}  // namespace pokrov::service
