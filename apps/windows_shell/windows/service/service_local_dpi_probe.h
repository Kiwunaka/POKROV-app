#ifndef POKROV_SERVICE_LOCAL_DPI_PROBE_H_
#define POKROV_SERVICE_LOCAL_DPI_PROBE_H_
#include "service_runtime.h"

namespace pokrov::service {
struct RecoveryResponse {
  int status = 0;
  unsigned retry_seconds = 5;
  bool denied = false;
  std::string body;
};
struct RecoveryUpdate;
RecoveryUpdate RefreshRecoveryRoutes(const RecoveryAccess& access, const std::string& base,
    std::uint64_t now, const CheckInterruption& interrupted,
    const std::function<RecoveryResponse(bool)>& fetch);
int ParseRecoveryResponse(const std::string& response, RecoveryResponse* reply);
RecoveryResponse FetchRecoveryProfile(const RecoveryAccess& access, bool backup,
                                      const std::string& bind_interface, const CheckInterruption& interrupted);

// One bounded TCP/443 Schannel + HEAD/2xx exchange on the captured physical
// adapter. No redirects, payload body, credentials or certificate exceptions.
std::string VerifyWindowsLocalDpiControlHost(const std::string& control_host,
                                           const std::string& bind_interface,
                                           const CheckInterruption& interrupted,
                                           bool standalone_permit,
                                           std::uint64_t timeout_ms);
// Fixed owned network-context endpoint only; no response body or address leaves this call.
std::string ObserveWindowsNetworkContext(const NetworkObservationRequest& request,
                                        const std::string& network_class,
                                        const std::string& bind_interface,
                                        const CheckInterruption& interrupted);
}
#endif
