#ifndef POKROV_SERVICE_SERVICE_TRANSITION_GUARD_H_
#define POKROV_SERVICE_SERVICE_TRANSITION_GUARD_H_

#include <memory>
#include <cstdint>
#include <string>
#include <vector>

#include "service_events.h"

#ifdef _DEBUG
#include <functional>
struct FWPM_FILTER0_;
struct FWPM_SUBLAYER0_;
struct FWPM_SESSION0_;
#endif

namespace pokrov::service {

class RuntimeTransitionGuard {
 public:
  virtual ~RuntimeTransitionGuard() = default;
  // Start blocks traffic before Core changes. Finish permits traffic on the TUN
  // for this service session. The underlying block survives service exit.
  virtual std::string Start() = 0;
  virtual std::string Finish(const std::vector<std::string>& lan_subnets = {}) = 0;
  virtual std::string SetLlmnrBlock(bool enabled) = 0;
  // Also usable by the service's explicit repair/uninstall command while the
  // service is stopped. Removes only this guard's fixed WFP object keys.
  virtual std::string ExplicitOff() = 0;
  // Includes incomplete/unknown persisted state: the UI must require action.
  virtual bool IsArmed() const = 0;
  virtual std::string FailureCode() const { return {}; }
};

std::unique_ptr<RuntimeTransitionGuard> CreateWindowsTransitionGuard(
    ServiceEventSink* events = nullptr);

#ifdef _DEBUG
struct WindowsLocalDpiControlPermitTestOps {
  std::function<std::uint32_t(const FWPM_SESSION0_&, void**)> open;
  std::function<std::uint32_t(void*, const FWPM_SUBLAYER0_&)> add_sublayer;
  std::function<std::uint32_t(void*, const FWPM_FILTER0_&)> add_filter;
  std::function<void(void*)> close;
};
#endif

// WinDivert's injected control packets lose the service executable identity.
// Keep the exclusively bound socket alive longer than this exact-tuple exception.
// The dynamic session removes the permit on scope exit or service termination;
// the persisted transition block is never released here.
class WindowsLocalDpiControlPermit final {
 public:
  WindowsLocalDpiControlPermit() = default;
#ifdef _DEBUG
  explicit WindowsLocalDpiControlPermit(const WindowsLocalDpiControlPermitTestOps* ops) : test_ops_(ops) {}
#endif
  ~WindowsLocalDpiControlPermit();
  WindowsLocalDpiControlPermit(const WindowsLocalDpiControlPermit&) = delete;
  WindowsLocalDpiControlPermit& operator=(const WindowsLocalDpiControlPermit&) = delete;
  bool OpenBoundSocket(std::uintptr_t bound_socket, std::uint32_t remote_ipv4_network_order,
                       std::uint32_t physical_interface_index, bool standalone = false);

 private:
  void* engine_ = nullptr;
#ifdef _DEBUG
  const WindowsLocalDpiControlPermitTestOps* test_ops_ = nullptr;
#endif
};

enum class TransitionGuardState { kOff, kArmed, kIncomplete };

struct TransitionGuardFailure {
  TransitionGuardStage stage = TransitionGuardStage::kReadVerify;
  std::uint32_t wfp_error = 0;
};

// Same boundary as RuntimeRecovery's backend: tests never change host policy.
class TransitionGuardBackend {
 public:
  virtual ~TransitionGuardBackend() = default;
  virtual std::string Read(TransitionGuardState* state) = 0;
  virtual std::string Install() = 0;
  virtual std::string PermitTunnel(const std::vector<std::string>& lan_subnets) = 0;
  virtual std::string BlockTunnel() = 0;
  virtual std::string SetLlmnrBlock(bool enabled) = 0;
  virtual std::string Remove() = 0;
  virtual TransitionGuardFailure LastFailure() const { return {}; }
};

std::unique_ptr<RuntimeTransitionGuard> CreateTransitionGuardForTesting(
    std::unique_ptr<TransitionGuardBackend> backend,
    ServiceEventSink* events = nullptr);

#ifdef _DEBUG
// Builds the actual filter definitions without opening the engine or adding or
// deleting any WFP objects. The visitor's pointers are valid only in the call.
bool VisitLanPermitForTesting(const std::string& cidr,
    const std::function<void(const FWPM_FILTER0_&)>& visitor);
std::string VisitTransitionGuardFiltersForTesting(
    const std::function<void(const FWPM_FILTER0_&)>& visitor);
void VisitLlmnrFiltersForTesting(
    const std::function<void(const FWPM_FILTER0_&)>& visitor);
bool TransitionGuardFilterMatchesForTesting(
    const FWPM_FILTER0_& actual, const FWPM_FILTER0_& expected);
bool TransitionGuardSubLayerMatchesForTesting(const FWPM_SUBLAYER0_& actual);
bool TransitionGuardFilterCanOverrideForTesting(const FWPM_FILTER0_& filter,
    std::uint16_t sublayer_weight, std::uint16_t guard_weight);
bool VisitLocalDpiControlPermitForTesting(std::uintptr_t bound_socket,
    std::uint32_t remote_ipv4_network_order,
    const std::function<void(const FWPM_FILTER0_&)>& visitor);
#endif

}  // namespace pokrov::service

#endif  // POKROV_SERVICE_SERVICE_TRANSITION_GUARD_H_
