#ifndef POKROV_SERVICE_LOCAL_DPI_JSON_H_
#define POKROV_SERVICE_LOCAL_DPI_JSON_H_

#include "service_local_dpi.h"
#include "service_protocol.h"
#include <cstdint>
#include <optional>
#include <utility>

namespace pokrov::service {
enum class EgressProbeReserve;
struct WindowsLocalDpiPreparation {
  std::string profile;
  std::vector<WindowsLocalDpiService> services;
  std::vector<std::string> vpn_peers;
  std::uint64_t expires_utc_ticks = 0;
  std::uint64_t expires_elapsed_ms = 0;
};

struct WindowsTelegramWSPreparation {
  std::string profile;
  std::vector<std::pair<std::string, std::string>> services;
  std::uint64_t expires_utc_ticks = 0;
  std::uint64_t expires_elapsed_ms = 0;
};

// Original signed bytes stay in the host. Only the runtime copy loses _meta.
bool StripWindowsLocalDpiMetadata(const std::string& original,
                                 std::string* runtime_copy, bool* requested,
                                 bool* telegram_requested = nullptr, bool* kill_switch = nullptr,
                                 std::vector<std::string>* lan_subnets = nullptr);
std::optional<WindowsLocalDpiPreparation> ReadWindowsLocalDpiPreparation(
    const std::string& encoded);
bool WindowsLocalDpiPreparationCurrent(const WindowsLocalDpiPreparation& value);
struct WindowsLocalDpiHolderObservation {
  std::string state;
  std::string failure_reason;  // Empty means the older Core did not report it.
  bool withdraw_completed = false;
  std::uint64_t local_handoffs = 0;
  std::uint64_t vpn_handoffs = 0;
  std::uint64_t quic_rejected = 0;
};
std::optional<WindowsLocalDpiHolderObservation> ReadWindowsLocalDpiHolderObservation(
    const std::string& encoded);
bool WindowsLocalDpiRetryableRuntime(const WindowsLocalDpiHolderObservation& observation);
void InvalidateWindowsLocalDpiStrategyHint(
    WindowsLocalDpiStrategyHints& hints, const std::string& network,
    const std::string& service, WindowsLocalDpiStrategy strategy,
    const WindowsLocalDpiHolderObservation& observation);
std::optional<WindowsTelegramWSPreparation> ReadWindowsTelegramWSPreparation(
    const std::string& encoded);
bool WindowsTelegramWSPreparationCurrent(const WindowsTelegramWSPreparation& value);
// No value means the ordinary VPN verifier. An empty target is a local
// SmartAccess intent without a valid bound anchor and must fail closed.
// First-provider QA selects the service only behind a valid owned VPN boundary.
// Optional reserve selection follows the same native profile: Full VPN keeps
// the static target, exact API pairs use app, and API-only scopes use no reserve.
// An explicit Direct override of a probe host also requires the VPN final's
// selected leaf to pass its own liveness check after the ordinary TUN proof.
std::optional<std::string> ReadWindowsSmartAccessProbeTarget(const std::string& profile,
    bool first_provider_qa = false, EgressProbeReserve* egress_reserve = nullptr,
    std::string* selected_vpn_tag = nullptr, bool use_api_reserve = false);
std::uint64_t WindowsConnectionHelperStartupBudgetMs(const std::string& profile);
std::uint32_t WindowsConnectionHelperIoTimeoutMs(const std::string& profile);
bool UsesWindowsOwnedDns(const std::string& profile);
// Purpose check only; Core validates the complete worker config before admission.
bool IsWindowsFirstProviderQaRuntimeControl(const std::string& config);
// Override only cancellation status; retain the trusted Core's completed stages.
// Invalid JSON has no diagnostic to preserve.
struct RecoveryUpdate {
  std::vector<RecoveryProfile> routes;
  unsigned retry_seconds = 0;
  bool denied = false;
  std::optional<unsigned> switch_after;
  bool stable = false;
  bool reboot = false;
  bool rate_limited = false;
};
RecoveryUpdate ReadRecoveryUpdate(const RecoveryAccess& grant, const std::string& base,
                                  const std::string& response, std::uint64_t now);
bool SuccessfulWindowsCandidateProbe(const std::string& encoded);
std::string CancelWindowsCandidateProbeResult(const std::string& encoded,
    bool network_changed);
}  // namespace pokrov::service
#endif
