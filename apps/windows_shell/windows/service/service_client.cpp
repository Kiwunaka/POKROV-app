#include "service_client.h"
#include "service_profile_identity.h"

#include <windows.h>

#include <bcrypt.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>
#include <thread>

#include "service_protocol.h"
#include "service_pipe_client.h"
#include "service_server.h"

namespace pokrov::service {
namespace {

constexpr wchar_t kProductionServiceName[] = L"POKROVService";
constexpr wchar_t kLocalSystemServiceAccount[] = L"LocalSystem";
constexpr DWORD kProductionPipeConnectTimeoutMs = 5000;
constexpr DWORD kStandardConnectIpcWaitMs = 90000;
// Bound control configures Core before its synchronous, bounded 3000 ms QA
// probe. Keep the existing 3000 ms setup allowance separate from that probe.
constexpr DWORD kBoundRuntimeControlIpcWaitMs = 6000;
// An owned-DNS health check can use 3s plus a 6s confirmation while holding
// the runtime. Allow the usual 3s control exchange after it finishes.
constexpr DWORD kRecoveryReadIpcWaitMs = 12000;
// The service rejects frame deadlines more than five minutes ahead.
constexpr std::uint64_t kMaximumBoundIpcWaitMs = 299000;

std::optional<DWORD> BoundIpcWaitMs(const std::string& body) {
  const auto target = DecodeBoundConnect(body);
  if (!target) return std::nullopt;
  using QueryTime = VOID(WINAPI*)(PULONGLONG);
  const auto query = reinterpret_cast<QueryTime>(::GetProcAddress(
      ::GetModuleHandleW(L"KernelBase.dll"), "QueryInterruptTimePrecise"));
  if (query == nullptr) return std::nullopt;
  ULONGLONG ticks = 0;
  query(&ticks);
  const auto elapsed_ms = ticks / 10000ULL;
  if (elapsed_ms < target->started_elapsed_ms ||
      elapsed_ms >= target->deadline_elapsed_ms) return std::nullopt;
  return static_cast<DWORD>((std::min)(target->deadline_elapsed_ms - elapsed_ms,
                                        kMaximumBoundIpcWaitMs));
}

std::uint64_t UnixTimeMilliseconds() {
  FILETIME file_time{};
  ::GetSystemTimeAsFileTime(&file_time);
  ULARGE_INTEGER ticks{};
  ticks.LowPart = file_time.dwLowDateTime;
  ticks.HighPart = file_time.dwHighDateTime;
  return (ticks.QuadPart - 116444736000000000ULL) / 10000ULL;
}

bool GenerateIdentifier(Identifier* output) {
  return output != nullptr &&
         ::BCryptGenRandom(nullptr, output->data(),
                           static_cast<ULONG>(output->size()),
                           BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0 &&
         !IsZeroIdentifier(*output);
}

bool TransferExact(HANDLE pipe, void* buffer, std::size_t size, bool write,
                   ULONGLONG deadline, ServiceCallControl* control) {
  auto* bytes = static_cast<std::uint8_t*>(buffer);
  std::size_t offset = 0;
  while (offset < size) {
    if (::GetTickCount64() >= deadline || (control && control->abandon_wait)) return false;
    OVERLAPPED overlapped{};
    overlapped.hEvent = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (overlapped.hEvent == nullptr) return false;
    DWORD transferred = 0;
    const DWORD chunk = static_cast<DWORD>(size - offset);
    bool success = (write
                             ? ::WriteFile(pipe, bytes + offset, chunk,
                                           &transferred, &overlapped)
                             : ::ReadFile(pipe, bytes + offset, chunk,
                                          &transferred, &overlapped)) != FALSE;
    if (!success && ::GetLastError() == ERROR_IO_PENDING) {
      while (::GetTickCount64() < deadline && !(control && control->abandon_wait)) {
        const auto wait = ::WaitForSingleObject(overlapped.hEvent, 25);
        if (wait == WAIT_OBJECT_0) {
          success = ::GetOverlappedResult(pipe, &overlapped, &transferred, FALSE) != FALSE;
          break;
        }
        if (wait != WAIT_TIMEOUT) break;
      }
      if (!success) {
        ::CancelIoEx(pipe, &overlapped);
        ::GetOverlappedResult(pipe, &overlapped, &transferred, TRUE);
      }
    }
    ::CloseHandle(overlapped.hEvent);
    if (!success || transferred == 0) {
      return false;
    }
    offset += transferred;
  }
  return true;
}

bool WriteFrame(HANDLE pipe, const Frame& frame, ULONGLONG deadline,
                ServiceCallControl* control) {
  auto bytes = Encode(frame);
  return !bytes.empty() &&
         TransferExact(pipe, bytes.data(), bytes.size(), true, deadline, control);
}

std::optional<Frame> ReadFrame(HANDLE pipe, ULONGLONG deadline, ServiceCallControl* control) {
  std::array<std::uint8_t, kFrameHeaderSize> header{};
  if (!TransferExact(pipe, header.data(), header.size(), false, deadline, control)) {
    return std::nullopt;
  }
  const auto expected = ExpectedFrameSize(header.data(), header.size());
  if (!expected.has_value()) {
    return std::nullopt;
  }
  std::vector<std::uint8_t> bytes(*expected);
  std::copy(header.begin(), header.end(), bytes.begin());
  if (bytes.size() > header.size() &&
      !TransferExact(pipe, bytes.data() + header.size(),
                     bytes.size() - header.size(), false, deadline, control)) {
    return std::nullopt;
  }
  return Decode(bytes.data(), bytes.size());
}

std::wstring CurrentExecutableDirectory() {
  std::wstring path(32768, L'\0');
  const DWORD length = ::GetModuleFileNameW(
      nullptr, path.data(), static_cast<DWORD>(path.size()));
  if (length == 0 || length >= path.size()) {
    return L"";
  }
  path.resize(length);
  const auto separator = path.find_last_of(L"\\/");
  return separator == std::wstring::npos ? L""
                                         : path.substr(0, separator + 1);
}

std::wstring ServiceBinaryPath(const wchar_t* configured_path) {
  if (configured_path == nullptr) {
    return L"";
  }
  std::wstring path(configured_path);
  if (path.size() >= 2 && path.front() == L'"' && path.back() == L'"') {
    path = path.substr(1, path.size() - 2);
  }
  return path;
}

bool IsExpectedRegisteredService(ULONG server_process_id,
                                 const std::wstring& expected_path) {
  // An ordinary UI cannot query the LocalSystem process token. Bind the pipe
  // PID to the protected SCM record instead of requiring process elevation.
  SC_HANDLE manager =
      ::OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
  if (manager == nullptr) {
    return false;
  }
  SC_HANDLE service = ::OpenServiceW(
      manager, kProductionServiceName,
      SERVICE_QUERY_STATUS | SERVICE_QUERY_CONFIG);
  if (service == nullptr) {
    ::CloseServiceHandle(manager);
    return false;
  }

  SERVICE_STATUS_PROCESS status{};
  DWORD bytes_needed = 0;
  const bool status_valid =
      ::QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO,
                             reinterpret_cast<BYTE*>(&status), sizeof(status),
                             &bytes_needed) != FALSE;

  bytes_needed = 0;
  ::QueryServiceConfigW(service, nullptr, 0, &bytes_needed);
  const bool config_size_valid =
      ::GetLastError() == ERROR_INSUFFICIENT_BUFFER &&
      bytes_needed >= sizeof(QUERY_SERVICE_CONFIGW);
  std::vector<std::uint8_t> config_bytes(
      config_size_valid ? bytes_needed : 0);
  auto* config = config_bytes.empty()
                     ? nullptr
                     : reinterpret_cast<QUERY_SERVICE_CONFIGW*>(
                           config_bytes.data());
  const bool config_valid =
      config != nullptr &&
      ::QueryServiceConfigW(service, config, bytes_needed, &bytes_needed) !=
          FALSE;

  const bool expected =
      status_valid && config_valid && status.dwCurrentState == SERVICE_RUNNING &&
      status.dwProcessId == static_cast<DWORD>(server_process_id) &&
      status.dwServiceType == SERVICE_WIN32_OWN_PROCESS &&
      config->dwServiceType == SERVICE_WIN32_OWN_PROCESS &&
      ::CompareStringOrdinal(ServiceBinaryPath(config->lpBinaryPathName).c_str(),
                             -1, expected_path.c_str(), -1, TRUE) ==
          CSTR_EQUAL &&
      config->lpServiceStartName != nullptr &&
      ::CompareStringOrdinal(config->lpServiceStartName, -1,
                             kLocalSystemServiceAccount, -1, TRUE) ==
          CSTR_EQUAL;
  ::CloseServiceHandle(service);
  ::CloseServiceHandle(manager);
  return expected;
}

bool IsExpectedServer(HANDLE pipe) {
  ULONG server_process_id = 0;
  if (!::GetNamedPipeServerProcessId(pipe, &server_process_id) ||
      server_process_id == 0) {
    return false;
  }
  const auto expected_path =
      CurrentExecutableDirectory() + L"pokrov_service.exe";
  return !expected_path.empty() &&
         IsExpectedRegisteredService(server_process_id, expected_path);
}

struct ExchangeResult {
  bool request_dispatched = false;
  ClientProbe probe;
  std::optional<Frame> response;
  // Kept only for semantic response rejection by InvokeService; never exposed
  // in a runtime snapshot. Bound requests may also retain it in their private
  // ServiceCallControl so the runner can cancel after receiving the response.
  std::string connect_cancellation_target;
};

ExchangeResult Exchange(Command command, const std::string& body,
                        ServiceCallControl* control = nullptr,
                        const wchar_t* pipe_name = kProductionPipeName,
                        bool verify_server = true) {
  ExchangeResult result;
  if (control && (control->abandon_wait ||
                  (IsConnectCommand(command) && control->cancel_requested))) {
    return result;
  }
  HANDLE pipe = OpenNamedPipeClient(pipe_name, kProductionPipeConnectTimeoutMs,
                                    FILE_FLAG_OVERLAPPED);
  if (pipe == INVALID_HANDLE_VALUE) {
    return result;
  }
  result.probe.available = true;
  if (verify_server && !IsExpectedServer(pipe)) {
    result.probe.state = ClientState::kServerUntrusted;
    ::CloseHandle(pipe);
    return result;
  }
  result.probe.trusted = true;

  Identifier correlation{};
  if (!GenerateIdentifier(&correlation)) {
    ::CloseHandle(pipe);
    return result;
  }
  const Frame hello{
      FrameKind::kHelloRequest,
      Command::kHello,
      Status::kNone,
      correlation,
      {},
      {},
      0,
      kCapabilityProtocolV1 | kCapabilityStatus | kCapabilityRuntimeControl |
          kCapabilityProfileIdentity | kCapabilityCancellation | kCapabilitySanitizedDiagnostic |
          kCapabilityRoutingCatalogWindow | kCapabilitySmartAccessLease | kCapabilityRoutingCatalogControl |
          kCapabilitySmartAccessPolicyControl | kCapabilityRoutingCatalogServiceControl | kCapabilitySmartAccessRenewal |
          kCapabilitySmartAccessRuntimeControl | kCapabilityBootClock | kCapabilityBoundConnect | kCapabilityConnectSettlement | kCapabilityBoundRuntimeControl | kCapabilityTransportNetworkContext | kCapabilityBoundProfileStage | kCapabilityTransportLeaseHandoff | kCapabilityCandidateProbe | kCapabilityProtectedHandoff | kCapabilityNetworkObservation | kCapabilityRecoveryProfiles | kCapabilityRecoveryAccess | kCapabilityExitContinuity | kCapabilityTemporaryCountry | kCapabilityRecoveryNodes,
      "",
  };
  if (!WriteFrame(pipe, hello, ::GetTickCount64() + 3000, control)) {
    ::CloseHandle(pipe);
    return result;
  }
  const auto hello_response = ReadFrame(pipe, ::GetTickCount64() + 3000, control);
  if (!hello_response.has_value() ||
      hello_response->kind != FrameKind::kResponse ||
      hello_response->command != Command::kHello ||
      hello_response->correlation_id != correlation ||
      hello_response->status != Status::kOk ||
      (hello_response->capabilities & kCapabilityProtocolV1) == 0 ||
      (hello_response->capabilities & kCapabilityStatus) == 0 ||
      (hello_response->capabilities & kCapabilityRuntimeControl) == 0 ||
      (hello_response->capabilities & kCapabilityProfileIdentity) == 0 ||
      (hello_response->capabilities & kCapabilityCancellation) == 0) {
    result.probe.state = ClientState::kProtocolIncompatible;
    ::CloseHandle(pipe);
    return result;
  }
  result.probe.compatible = true;
  if (command == Command::kReplaceManagedProfile &&
      (hello_response->capabilities & kCapabilityProtectedHandoff) == 0) {
    result.probe.compatible = false;
    result.probe.state = ClientState::kProtocolIncompatible;
    ::CloseHandle(pipe);
    return result;
  }
  if ((command == Command::kProbeCandidate || command == Command::kCancelCandidateProbe ||
       command == Command::kReadCandidateNetwork) &&
      (hello_response->capabilities & kCapabilityCandidateProbe) == 0) {
    result.probe.compatible = false;
    result.probe.state = ClientState::kProtocolIncompatible;
    ::CloseHandle(pipe);
    return result;
  }
  if ((command == Command::kConfigureRecoveryAccess &&
       (hello_response->capabilities & kCapabilityRecoveryAccess) == 0) ||
      (command == Command::kConfigureRecoveryProfiles &&
       (hello_response->capabilities & kCapabilityRecoveryProfiles) == 0) ||
      (command == Command::kObserveNetworkContext &&
       (hello_response->capabilities & kCapabilityNetworkObservation) == 0) ||
      (command == Command::kConfigureBoundSmartAccessRuntimeControl &&
       (hello_response->capabilities & (kCapabilityBoundRuntimeControl | kCapabilitySmartAccessRuntimeControl)) !=
           (kCapabilityBoundRuntimeControl | kCapabilitySmartAccessRuntimeControl)) ||
      (command == Command::kConnectWithIdentity &&
       (hello_response->capabilities & (kCapabilityBoundConnect | kCapabilityBootClock | kCapabilityConnectSettlement | kCapabilityTransportNetworkContext)) !=
           (kCapabilityBoundConnect | kCapabilityBootClock | kCapabilityConnectSettlement | kCapabilityTransportNetworkContext)) ||
      (command == Command::kStageBoundProfile &&
       (hello_response->capabilities & kCapabilityBoundProfileStage) == 0) ||
      (command == Command::kCancelConnectAndConfirm &&
       (hello_response->capabilities & kCapabilityConnectSettlement) == 0) ||
      (command == Command::kReadBootClock &&
       (hello_response->capabilities & kCapabilityBootClock) == 0) ||
      (command == Command::kReadTransportNetworkContext &&
       (hello_response->capabilities & kCapabilityTransportNetworkContext) == 0) ||
      ((command == Command::kPromoteTransportLease || command == Command::kRevokeTransportLease) &&
       (hello_response->capabilities & kCapabilityTransportLeaseHandoff) == 0) ||
      (command == Command::kRevokeSmartAccessLease &&
       (hello_response->capabilities & kCapabilitySmartAccessLease) == 0) ||
      (command == Command::kRevokeRoutingCatalog &&
       (hello_response->capabilities & kCapabilityRoutingCatalogControl) == 0) ||
      (command == Command::kRevokeSmartAccessPolicy &&
       (hello_response->capabilities & kCapabilitySmartAccessPolicyControl) == 0) ||
      (command == Command::kRevokeRoutingCatalogService &&
       (hello_response->capabilities & kCapabilityRoutingCatalogServiceControl) == 0) ||
      (command == Command::kRenewSmartAccessLease &&
       (hello_response->capabilities & kCapabilitySmartAccessRenewal) == 0) ||
      ((command == Command::kConfigureSmartAccessRuntimeControl || command == Command::kReadSmartAccessRestrictions ||
        command == Command::kAcknowledgeSmartAccessRestrictions || command == Command::kReadSmartAccessLeases ||
        command == Command::kConfigureSmartAccessRenewal) &&
       (hello_response->capabilities & kCapabilitySmartAccessRuntimeControl) == 0)) {
    result.probe.compatible = false;
    result.probe.state = ClientState::kProtocolIncompatible;
    ::CloseHandle(pipe);
    return result;
  }

  Identifier request_correlation{};
  Identifier operation_nonce{};
  if (!GenerateIdentifier(&request_correlation) ||
      !GenerateIdentifier(&operation_nonce)) {
    ::CloseHandle(pipe);
    return result;
  }
  const bool recovery_read = command == Command::kReadSmartAccessRestrictions ||
                             command == Command::kReadSmartAccessLeases;
  const bool short_control = recovery_read || command == Command::kCancel || command == Command::kCancelCandidateProbe ||
      command == Command::kReadCandidateNetwork || command == Command::kReadBootClock ||
      command == Command::kReadTransportNetworkContext ||
      command == Command::kReadTunnelTraffic || command == Command::kDiagnosticState ||
      command == Command::kRevokeSmartAccessLease ||
      command == Command::kRevokeRoutingCatalog || command == Command::kRevokeSmartAccessPolicy ||
      command == Command::kRevokeRoutingCatalogService || command == Command::kRenewSmartAccessLease ||
      command == Command::kConfigureSmartAccessRuntimeControl ||
      command == Command::kAcknowledgeSmartAccessRestrictions ||
      command == Command::kConfigureSmartAccessRenewal ||
      command == Command::kPromoteTransportLease || command == Command::kRevokeTransportLease;
  const auto bound_wait_ms = command == Command::kConnectWithIdentity
      ? BoundIpcWaitMs(body) : std::optional<DWORD>{};
  if (command == Command::kConnectWithIdentity && !bound_wait_ms) {
    ::CloseHandle(pipe);
    return result;
  }
  const DWORD ipc_wait_ms = command == Command::kConfigureBoundSmartAccessRuntimeControl ? kBoundRuntimeControlIpcWaitMs
      : recovery_read ? kRecoveryReadIpcWaitMs
      : command == Command::kCheckServices ? 30000
      : command == Command::kConnectionSpeedTest ? 75000
      : command == Command::kObserveNetworkContext ? 7000 : short_control ? 3000
      : (command == Command::kConnect || command == Command::kReplaceManagedProfile) ? kStandardConnectIpcWaitMs
      : bound_wait_ms.value_or(30000);
  const Frame request{
      FrameKind::kRequest,
      command,
      Status::kNone,
      request_correlation,
      hello_response->session_token,
      operation_nonce,
      UnixTimeMilliseconds() + ipc_wait_ms,
      0,
      command == Command::kConfigureRecoveryProfiles &&
          (hello_response->capabilities & kCapabilityRecoveryNodes) == 0 ? LegacyRecoveryProfiles(body) :
      command == Command::kConfigureRecoveryAccess &&
          (hello_response->capabilities & kCapabilityExitContinuity) == 0 &&
          std::count(body.begin(), body.end(), '\n') == 9 ? body.substr(0, body.rfind('\n')) : body,
  };
  const bool cancellable = IsConnectCommand(command) || command == Command::kProbeCandidate;
  const auto cancellation_command = command == Command::kProbeCandidate ? Command::kCancelCandidateProbe : Command::kCancel;
  const auto cancellation_target = cancellable
      ? EncodeCancellationTarget({request.session_token, request.operation_nonce})
      : std::string{};
  if (cancellable && control && control->cancel_requested) {
    ::CloseHandle(pipe);
    return result;
  }
  if (command == Command::kConnectWithIdentity && control != nullptr) {
    std::lock_guard<std::mutex> guard(control->cancellation_lock);
    // From this point a failed write is ambiguous and requires native proof.
    control->bound_cancellation_target = cancellation_target;
  }
  result.request_dispatched = true;
  if (!WriteFrame(pipe, request, ::GetTickCount64() + 3000, control)) {
    ::CloseHandle(pipe);
    if (cancellable) {
      // A failed overlapped write does not prove the server received no request.
      // Cancel only this authenticated request; never substitute Disconnect.
      Exchange(cancellation_command, cancellation_target, nullptr, pipe_name, verify_server);
    }
    return result;
  }
  std::atomic<bool> finished{false};
  std::thread cancellation;
  if (cancellable && control != nullptr) {
    const auto target = cancellation_target;
    cancellation = std::thread([&, target] {
      for (;;) {
        const bool done = finished.load();
        if (control->cancel_requested) {
          const auto cancelled = Exchange(cancellation_command, target, nullptr, pipe_name, verify_server);
          if ((cancelled.response && cancelled.response->status == Status::kOk) ||
              done || finished.load()) break;
        } else if (done) {
          break;
        }
        ::Sleep(25);
      }
    });
  }
  result.response = ReadFrame(pipe,
      ::GetTickCount64() + ipc_wait_ms + (short_control ? 0 : 3000), control);
  if (!result.response && cancellable && control) {
    // Publish cancellation before completion so the companion cannot exit on
    // the lost-response path without making its final bounded cancel attempt.
    control->cancel_requested = true;
  }
  finished = true;
  if (cancellation.joinable()) cancellation.join();
  ::CloseHandle(pipe);
  if (!result.response.has_value()) {
    if (cancellable && control == nullptr) {
      Exchange(cancellation_command, cancellation_target, nullptr, pipe_name, verify_server);
    }
    result.probe.state = ClientState::kUnavailable;
    return result;
  }
  if (result.response->kind != FrameKind::kResponse ||
      result.response->command != command ||
      result.response->correlation_id != request_correlation ||
      result.response->session_token != hello_response->session_token) {
    if (cancellable) {
      Exchange(cancellation_command, cancellation_target, nullptr, pipe_name, verify_server);
    }
    result.probe.state = ClientState::kProtocolIncompatible;
    result.probe.compatible = false;
    result.response.reset();
    return result;
  }
  result.connect_cancellation_target = cancellation_target;
  result.probe.state = ClientState::kBootstrap;
  return result;
}

bool ReadField(const std::string& body, std::size_t* offset,
               const char* key, std::string* value, bool last) {
  if (offset == nullptr || value == nullptr || key == nullptr) {
    return false;
  }
  const std::string prefix = std::string(key) + "=";
  if (body.compare(*offset, prefix.size(), prefix) != 0) {
    return false;
  }
  const auto start = *offset + prefix.size();
  const auto end = last ? body.size() : body.find(';', start);
  if (end == std::string::npos || end == start) {
    return false;
  }
  *value = body.substr(start, end - start);
  *offset = last ? body.size() : end + 1;
  return true;
}

bool ParseBool(const std::string& value, bool* output) {
  if (output == nullptr || (value != "0" && value != "1")) {
    return false;
  }
  *output = value == "1";
  return true;
}

bool IsCoreVersion(const std::string& value) {
  return !value.empty() && value.size() <= 32 && value.front() != '.' &&
         value.back() != '.' && value.find("..") == std::string::npos &&
         std::count(value.begin(), value.end(), '.') == 2 &&
         std::all_of(value.begin(), value.end(), [](unsigned char character) {
           return (character >= '0' && character <= '9') || character == '.';
         });
}

bool IsKnownPhase(const std::string& value) {
  return value == "artifact_missing" || value == "artifact_ready" ||
         value == "connecting" || value == "busy" ||
         value == "initialized" || value == "config_staged" ||
         value == "running" || value == "recovery_required";
}

bool IsKnownFailure(const std::string& value) {
  static constexpr std::array<const char*, 63> failures = {
      "none",
      "core_not_initialized",
      "core_missing",
      "runtime_directory_failed",
      "core_load_failed",
      "core_abi_incompatible",
      "core_capabilities_incompatible",
      "local_dpi_withdraw_failed",
      "local_dpi_catalog_expired",
      "local_dpi_owner_changed",
      "telegram_ws_withdraw_failed",
      "runtime_path_invalid",
      "core_setup_failed",
      "profile_request_invalid",
      "profile_payload_invalid",
      "profile_write_failed",
      "profile_security_failed",
      "runtime_running",
      "profile_not_staged",
      "profile_identity_failed",
      "profile_identity_mismatch",
      "core_identity_mismatch",
      "connect_deadline",
      "core_start_failed",
      "core_egress_probe_failed",
      "core_egress_probe_unavailable",
      "core_smart_access_lease_expired",
      "invalid_runtime_control",
      "invalid_smart_access_runtime_control",
      "bound_runtime_control_capability_required",
      "smart_access_runtime_control_unsupported",
      "smart_access_profile_changed",
      "smart_access_runtime_control_unconfirmed",
      "protected_handoff_unavailable",
      "transition_guard_failed",
      "transition_guard_active",
      "core_egress_dns_failed",
      "core_egress_connect_failed",
      "core_egress_tls_failed",
      "core_egress_tls_timeout",
      "core_egress_response_timeout",
      "core_egress_timeout",
      "deadline_exceeded",
      "operation_cancelled",
      "network_context_unavailable",
      "connect_owner_changed",
      "runtime_busy",
      "core_stop_failed",
      "recovery_unavailable",
      "recovery_journal_invalid",
      "recovery_required",
      "recovery_generation_failed",
      "recovery_stage_invalid",
      "recovery_write_failed",
      "recovery_core_stop_failed",
      "recovery_network_unavailable",
      "recovery_network_capture_failed",
      "recovery_network_snapshot_invalid",
      "recovery_network_snapshot_too_large",
      "recovery_network_owner_ambiguous",
      "recovery_network_owner_missing",
      "recovery_network_restore_failed",
      "runtime_failure",
  };
  return std::find_if(failures.begin(), failures.end(),
                      [&value](const char* candidate) {
                        return value == candidate;
                      }) != failures.end();
}

bool IsGuardCode(const std::string& code) {
  if (code.size() < 4 || code.size() > 14 || (code[0] != 'S' && code[0] != 'F')) return false;
  const auto end = code.data() + code.size();
  unsigned stage = 0;
  const auto parsed = std::from_chars(code.data() + 1, end, stage);
  if (parsed.ec != std::errc{} || parsed.ptr == end || *parsed.ptr != '-' ||
      stage > static_cast<unsigned>(TransitionGuardStage::kPriorityConflict)) return false;
  std::uint32_t error = 0;
  const auto number = std::from_chars(parsed.ptr + 1, end, error);
  return number.ec == std::errc{} && number.ptr == end;
}

bool ParseSnapshotBodyInternal(const std::string& body,
                               ServiceRuntimeSnapshot* output) {
  if (output == nullptr || body.size() > kMaxRuntimeSnapshotBodySize) {
    return false;
  }
  std::size_t offset = 0;
  std::string phase;
  std::string core_ready;
  std::string can_initialize;
  std::string can_connect;
  std::string running;
  std::string egress;
  std::string dns_ready;
  std::string staged_digest;
  std::string effective_digest;
  std::string failure;
  const bool has_catalog_window =
      body.find(";routing_catalog_window_version=") != std::string::npos;
  std::string catalog_window = "0";
  const bool has_smart_access =
      body.find(";smart_access_lease_version=") != std::string::npos;
  std::string smart_access = "0";
  const bool has_catalog_control = body.find(";routing_catalog_control_version=") != std::string::npos;
  std::string catalog_control = "0";
  const bool has_runtime_control = body.find(";smart_access_runtime_control_version=") != std::string::npos;
  std::string runtime_control = "0";
  const bool has_transport_capabilities = body.find(";transport_capabilities=") != std::string::npos;
  std::string transport_capabilities = "none";
  const bool has_module_digest = body.find(";core_module_sha256=") != std::string::npos;
  std::string module_digest = "none";
  const bool has_core_version = body.find(";core_version=") != std::string::npos;
  std::string core_version = "none";
  const bool has_slipstream_client = body.find(";slipstream_client_ready=") != std::string::npos;
  std::string slipstream_client = "0";
  const bool has_retained_protection = body.find(";protection_retained=") != std::string::npos;
  std::string protection_retained = "0";
  const bool has_guard_code = body.find(";guard_code=") != std::string::npos;
  std::string guard_code;
  const bool has_windows_dpi = body.find(";windows_local_dpi_admission_version=") != std::string::npos;
  std::string windows_dpi = "0";
  const bool has_proof_state = body.find(";transport_proof_pending=") != std::string::npos;
  std::string proof_pending = "0";
  const bool has_lease_state = body.find(";transport_lease_active=") != std::string::npos;
  std::string lease_active = "0";
  if (has_lease_state && !has_proof_state) return false;
  if (has_proof_state && !has_module_digest) return false;
  if (has_retained_protection && !has_module_digest) return false;
  if (has_core_version && !has_module_digest) return false;
  if (has_slipstream_client && !has_core_version) return false;
  if (has_module_digest && !has_transport_capabilities) return false;
  if (has_transport_capabilities && !has_runtime_control) return false;
  if (has_smart_access && !has_catalog_window) return false;
  if (has_catalog_control && (!has_catalog_window || !has_smart_access)) return false;
  if (has_runtime_control && !has_catalog_control) return false;
  if (!ReadField(body, &offset, "phase", &phase, false) ||
      !ReadField(body, &offset, "core_ready", &core_ready, false) ||
      !ReadField(body, &offset, "can_initialize", &can_initialize, false) ||
      !ReadField(body, &offset, "can_connect", &can_connect, false) ||
      !ReadField(body, &offset, "running", &running, false) ||
      !ReadField(body, &offset, "core_egress_validated", &egress, false) ||
      !ReadField(body, &offset, "dns_ready", &dns_ready, false) ||
      !ReadField(body, &offset, "staged_profile_digest", &staged_digest, false) ||
      !ReadField(body, &offset, "effective_profile_digest", &effective_digest,
                 false) ||
      !ReadField(body, &offset, "failure", &failure, !has_catalog_window) ||
      (has_guard_code && (!has_catalog_window || failure != "transition_guard_failed" ||
          !ReadField(body, &offset, "guard_code", &guard_code, false) || !IsGuardCode(guard_code))) ||
      (has_catalog_window && !ReadField(body, &offset,
          "routing_catalog_window_version", &catalog_window, !has_smart_access)) ||
      (has_smart_access && !ReadField(body, &offset,
          "smart_access_lease_version", &smart_access, !has_catalog_control)) ||
      (has_catalog_control && !ReadField(body, &offset,
          "routing_catalog_control_version", &catalog_control, !has_runtime_control)) ||
      (has_runtime_control && !ReadField(body, &offset,
          "smart_access_runtime_control_version", &runtime_control, !has_transport_capabilities)) ||
      (has_transport_capabilities && !ReadField(body, &offset,
          "transport_capabilities", &transport_capabilities, !has_module_digest)) ||
      (has_module_digest && !ReadField(body, &offset, "core_module_sha256", &module_digest, !has_core_version && !has_retained_protection && !has_proof_state)) ||
      (has_core_version && !ReadField(body, &offset, "core_version", &core_version, !has_slipstream_client && !has_retained_protection && !has_proof_state)) ||
      (has_slipstream_client && !ReadField(body, &offset, "slipstream_client_ready", &slipstream_client, !has_retained_protection && !has_proof_state)) ||
      (has_retained_protection && !ReadField(body, &offset, "protection_retained", &protection_retained, !has_proof_state && !has_windows_dpi)) ||
      (has_windows_dpi && (!has_retained_protection || !ReadField(body, &offset,
          "windows_local_dpi_admission_version", &windows_dpi, !has_proof_state))) ||
      (has_proof_state && !ReadField(body, &offset, "transport_proof_pending", &proof_pending, !has_lease_state)) ||
      (has_lease_state && !ReadField(body, &offset, "transport_lease_active", &lease_active, true)) ||
      (module_digest != "none" && !IsProfileDigest(module_digest)) ||
      (core_version != "none" && !IsCoreVersion(core_version)) ||
      transport_capabilities.size() > 4096 ||
      !std::all_of(transport_capabilities.begin(), transport_capabilities.end(), [](unsigned char character) {
        return character >= 32 && character <= 126 && character != ';';
      }) ||
      (runtime_control != "0" && runtime_control != "1") ||
      (windows_dpi != "0" && windows_dpi != "1") ||
      (runtime_control == "1" && catalog_control != "4") ||
      (catalog_window != "0" && catalog_window != "1") ||
      (smart_access != "0" && smart_access != "1") ||
      (smart_access == "1" && catalog_window != "1") ||
      (catalog_control != "0" && catalog_control != "1" && catalog_control != "2" && catalog_control != "3" && catalog_control != "4") ||
      (catalog_control != "0" && catalog_window != "1") ||
      ((catalog_control == "2" || catalog_control == "3" || catalog_control == "4") && smart_access != "1") ||
      offset != body.size() || !IsKnownPhase(phase) ||
      !IsKnownFailure(failure) ||
      !ParseBool(core_ready, &output->core_ready) ||
      !ParseBool(can_initialize, &output->can_initialize) ||
      !ParseBool(can_connect, &output->can_connect) ||
      !ParseBool(running, &output->running) ||
      !ParseBool(egress, &output->core_egress_validated) ||
      !ParseBool(protection_retained, &output->protection_retained) ||
      !ParseBool(dns_ready, &output->dns_ready) ||
      !ParseBool(slipstream_client, &output->slipstream_client_ready) ||
      !ParseBool(proof_pending, &output->transport_proof_pending) ||
      !ParseBool(lease_active, &output->transport_lease_active)) {
    return false;
  }
  if ((phase == "running") != output->running ||
      ((phase == "connecting" || phase == "busy") &&
       (output->can_initialize || output->can_connect || output->running)) ||
      output->dns_ready != output->core_egress_validated ||
      (output->core_egress_validated && !output->running) ||
      (output->core_egress_validated && output->protection_retained) ||
      (!has_proof_state && output->running && !output->core_egress_validated) ||
      (output->running && !output->core_ready) ||
      (output->can_connect && !output->core_ready)) {
    return false;
  }
  if ((staged_digest != "none" && !IsProfileDigest(staged_digest)) ||
      (effective_digest != "none" && !IsProfileDigest(effective_digest)) ||
      (output->can_connect && staged_digest == "none") ||
      (output->running &&
       (effective_digest == "none" || (staged_digest != "none" && effective_digest != staged_digest))) ||
      (!output->running && effective_digest != "none")) {
    return false;
  }
  output->staged_profile_digest = staged_digest == "none" ? "" : staged_digest;
  output->effective_profile_digest =
      effective_digest == "none" ? "" : effective_digest;
  output->phase = phase;
  output->failure = failure;
  output->guard_code = guard_code;
  output->routing_catalog_window_version =
      output->core_ready && catalog_window == "1" ? 1 : 0;
  output->smart_access_lease_version =
      output->core_ready && smart_access == "1" ? 1 : 0;
  output->routing_catalog_control_version =
      output->core_ready ? (catalog_control == "4" ? 4 : catalog_control == "3" ? 3 : catalog_control == "2" ? 2 : catalog_control == "1" ? 1 : 0) : 0;
  output->smart_access_runtime_control_version = output->core_ready && runtime_control == "1" ? 1 : 0;
  output->windows_local_dpi_admission_version = output->core_ready && windows_dpi == "1" ? 1 : 0;
  output->transport_capabilities_json = output->core_ready && transport_capabilities != "none"
      ? transport_capabilities : "";
  output->core_module_sha256 = output->core_ready && module_digest != "none" ? module_digest : "";
  output->core_version = output->core_ready && core_version != "none" ? core_version : "";
  output->slipstream_client_ready = output->core_ready && output->slipstream_client_ready;
  output->protection_retained_state_available = has_retained_protection;
  output->transport_proof_state_available = has_proof_state;
  output->transport_lease_state_available = has_lease_state;
  return true;
}

}  // namespace

bool ParseServiceRuntimeSnapshot(const std::string& body,
                                 ServiceRuntimeSnapshot* output) {
  if (output == nullptr) return false;
  auto parsed = *output;
  parsed.egress_failure_observation.reset();
  parsed.windows_local_dpi_runtime.reset();
  auto snapshot_body = body;
  parsed.temporary_country.clear();
  const std::string marker = ";temporary_country=";
  const auto country_start = snapshot_body.find(marker);
  if (country_start != std::string::npos) {
    const auto country = snapshot_body.substr(country_start + marker.size());
    if (country.size() != 2 || country == "ZZ" ||
        country.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZ") != std::string::npos) return false;
    parsed.temporary_country = country;
    snapshot_body.resize(country_start);
  }
  const auto observation_start = snapshot_body.find(";egress_probe_stage=");
  if (observation_start != std::string::npos) {
    // Dispatcher transport-state fields follow the RuntimeHost snapshot.
    const auto observation_end = snapshot_body.find(";transport_proof_pending=", observation_start);
    const auto observation_body = snapshot_body.substr(observation_start + 1,
        observation_end == std::string::npos ? observation_end : observation_end - observation_start - 1);
    std::size_t offset = 0;
    std::string stage, outcome, domain, error, elapsed, first_dns = "unknown";
    std::string target, owner_remaining, dns_accepted;
    std::string http_local = "unknown";
    const bool has_first_dns = observation_body.find(";first_owned_dns_state=") != std::string::npos;
    const bool has_target = observation_body.find(";egress_probe_target=") != std::string::npos;
    const bool has_http_local = observation_body.find(";egress_http_local_is_tun=") != std::string::npos;
    if (!ReadField(observation_body, &offset, "egress_probe_stage", &stage, false) ||
        !ReadField(observation_body, &offset, "egress_probe_outcome", &outcome, false) ||
        !ReadField(observation_body, &offset, "egress_error_domain", &domain, false) ||
        !ReadField(observation_body, &offset, "egress_error_code", &error, false) ||
        !ReadField(observation_body, &offset, "egress_elapsed_ms", &elapsed, !has_first_dns && !has_target && !has_http_local) ||
        (has_first_dns && !ReadField(observation_body, &offset, "first_owned_dns_state", &first_dns, !has_target && !has_http_local)) ||
        (has_target && (!ReadField(observation_body, &offset, "egress_probe_target", &target, false) ||
            !ReadField(observation_body, &offset, "egress_owner_remaining_ms_at_entry", &owner_remaining, false) ||
            !ReadField(observation_body, &offset, "egress_dns_a_accepted", &dns_accepted, !has_http_local))) ||
        (has_http_local && !ReadField(observation_body, &offset, "egress_http_local_is_tun", &http_local, true)) ||
        offset != observation_body.size()) return false;
    std::optional<EgressProbeStage> parsed_stage;
    std::optional<EgressProbeOutcome> parsed_outcome;
    std::optional<EgressErrorDomain> parsed_domain;
    std::optional<FirstOwnedDnsState> parsed_first_dns;
    for (int value = 0; value <= static_cast<int>(EgressProbeStage::kRetryWait); ++value) {
      const auto item = static_cast<EgressProbeStage>(value);
      if (stage == EgressProbeStageName(item)) parsed_stage = item;
    }
    for (int value = 0; value <= static_cast<int>(EgressProbeOutcome::kTimeout); ++value) {
      const auto item = static_cast<EgressProbeOutcome>(value);
      if (outcome == EgressProbeOutcomeName(item)) parsed_outcome = item;
    }
    for (int value = 0; value <= static_cast<int>(EgressErrorDomain::kHttpStatus); ++value) {
      const auto item = static_cast<EgressErrorDomain>(value);
      if (domain == EgressProbeErrorDomainName(item)) parsed_domain = item;
    }
    for (int value = 0; value <= static_cast<int>(FirstOwnedDnsState::kReplyWritten); ++value) {
      const auto item = static_cast<FirstOwnedDnsState>(value);
      if (first_dns == FirstOwnedDnsStateName(item)) parsed_first_dns = item;
    }
    std::uint32_t error_code = 0;
    std::uint64_t elapsed_ms = 0;
    const auto parsed_error = std::from_chars(error.data(), error.data() + error.size(), error_code);
    const auto parsed_elapsed = std::from_chars(elapsed.data(), elapsed.data() + elapsed.size(), elapsed_ms);
    if (!parsed_stage || !parsed_outcome || !parsed_domain || !parsed_first_dns ||
        parsed_error.ec != std::errc{} || parsed_error.ptr != error.data() + error.size() ||
        parsed_elapsed.ec != std::errc{} || parsed_elapsed.ptr != elapsed.data() + elapsed.size() ||
        elapsed_ms > 9223372036854775807ULL) return false;
    parsed.egress_failure_observation = EgressProbeObservation{
        *parsed_stage, *parsed_outcome, *parsed_domain, error_code, elapsed_ms, *parsed_first_dns};
    if (has_target) {
      auto& observation = *parsed.egress_failure_observation;
      if (target == "owned_api") observation.target = EgressProbeTarget::kOwnedApi;
      else if (target == "owned_reserve") observation.target = EgressProbeTarget::kOwnedReserve;
      else return false;
      if (owner_remaining != "unknown") {
        std::uint32_t remaining = 0;
        const auto number = std::from_chars(owner_remaining.data(),
            owner_remaining.data() + owner_remaining.size(), remaining);
        if (number.ec != std::errc{} || number.ptr != owner_remaining.data() + owner_remaining.size() ||
            remaining > 3000) return false;
        observation.owner_remaining_ms_at_entry = remaining;
      }
      if (dns_accepted == "1") observation.dns_a_accepted = true;
      else if (dns_accepted == "0") observation.dns_a_accepted = false;
      else if (dns_accepted != "unknown") return false;
    }
    if (http_local == "1") parsed.egress_failure_observation->http_local_is_tun = true;
    else if (http_local == "0") parsed.egress_failure_observation->http_local_is_tun = false;
    else if (http_local != "unknown") return false;
    snapshot_body.erase(observation_start,
        observation_end == std::string::npos ? observation_end : observation_end - observation_start);
  }
  const auto dpi_start = snapshot_body.find(";windows_local_dpi_services=");
  if (dpi_start != std::string::npos) {
    const auto dpi_end = snapshot_body.find(";transport_proof_pending=", dpi_start);
    const auto fields = snapshot_body.substr(dpi_start + 1,
        dpi_end == std::string::npos ? dpi_end : dpi_end - dpi_start - 1);
    const std::array<const char*, 6> names = {"windows_local_dpi_services", "windows_local_dpi_admitted",
        "windows_local_dpi_failed", "windows_local_dpi_withdraw_completed",
        "windows_local_dpi_local_handoffs", "windows_local_dpi_vpn_handoffs"};
    std::array<std::uint64_t, 6> values{};
    std::size_t offset = 0;
    for (std::size_t index = 0; index < names.size(); ++index) {
      std::string text;
      if (!ReadField(fields, &offset, names[index], &text, index + 1 == names.size())) return false;
      const auto number = std::from_chars(text.data(), text.data() + text.size(), values[index]);
      if (number.ec != std::errc{} || number.ptr != text.data() + text.size() ||
          values[index] > 9007199254740991ULL) return false;
    }
    if (offset != fields.size() || values[0] > 256 ||
        values[1] + values[2] + values[3] > values[0]) return false;
    parsed.windows_local_dpi_runtime = WindowsLocalDpiRuntimeObservation{
        values[0], values[1], values[2], values[3], values[4], values[5]};
    snapshot_body.erase(dpi_start,
        dpi_end == std::string::npos ? dpi_end : dpi_end - dpi_start);
  }
  if (!ParseSnapshotBodyInternal(snapshot_body, &parsed)) return false;
  if (!parsed.temporary_country.empty() && (!parsed.running || !parsed.core_egress_validated ||
      parsed.transport_proof_pending || parsed.effective_profile_digest.empty() ||
      parsed.effective_profile_digest != parsed.staged_profile_digest)) return false;
  if (parsed.windows_local_dpi_runtime && (!parsed.running || !parsed.core_ready ||
      parsed.windows_local_dpi_admission_version != 1 || parsed.transport_proof_pending)) {
    parsed.windows_local_dpi_runtime.reset();
  }
  if (parsed.egress_failure_observation && parsed.failure.rfind("core_egress_", 0) != 0) return false;
  *output = std::move(parsed);
  return true;
}

std::string ConfirmStagedProfile(const ServiceRuntimeSnapshot& stage,
                                 const std::string& proposed, std::string& expected) {
  // A refused stage describes the previous profile. Comparing it with the
  // proposal would mask the refusal and poison subsequent status reads.
  if (!stage.trusted || !stage.compatible) return "managed_profile_stage_failed";
  if (!stage.command_accepted) {
    return stage.failure != "none" && IsKnownFailure(stage.failure)
        ? stage.failure : "managed_profile_stage_failed";
  }
  if (stage.phase != "config_staged" || proposed.empty() || stage.staged_profile_digest != proposed) {
    return "profile_identity_mismatch";
  }
  expected = proposed;
  return {};
}

ServiceRuntimeSnapshot BindSnapshotToProfileIntent(
    ServiceRuntimeSnapshot snapshot, const std::string& expected_profile_digest) {
  const bool matches_running_without_reuse = snapshot.running && snapshot.staged_profile_digest.empty() &&
      snapshot.effective_profile_digest == expected_profile_digest;
  if (!expected_profile_digest.empty() &&
      snapshot.staged_profile_digest != expected_profile_digest && !matches_running_without_reuse) {
    snapshot.core_egress_validated = false;
    snapshot.windows_local_dpi_runtime.reset();
    snapshot.dns_ready = false;
    snapshot.can_connect = false;
    snapshot.failure = "profile_identity_mismatch";
  }
  return snapshot;
}

bool PreviousProfileSurvived(const ServiceRuntimeSnapshot& rejection,
                             const std::string& previous_profile_digest) {
  return rejection.trusted && rejection.compatible && !rejection.command_accepted &&
      rejection.status == Status::kNotReady && rejection.running && rejection.core_ready &&
      !rejection.protection_retained && !rejection.transport_proof_pending &&
      rejection.core_egress_validated && rejection.dns_ready &&
      IsProfileDigest(previous_profile_digest) &&
      rejection.effective_profile_digest == previous_profile_digest &&
      (rejection.staged_profile_digest.empty() || rejection.staged_profile_digest == previous_profile_digest);
}

bool ClearStoppedProfileIntent(const ServiceRuntimeSnapshot& snapshot,
                              std::string& expected_profile_digest) {
  if (snapshot.phase != "initialized" || snapshot.running || snapshot.can_connect ||
      snapshot.protection_retained || !snapshot.staged_profile_digest.empty() ||
      !snapshot.effective_profile_digest.empty() || snapshot.failure != "none") {
    return false;
  }
  expected_profile_digest.clear();
  return true;
}

bool ClearExplicitStopProfileIntent(const ServiceRuntimeSnapshot& snapshot,
                                    const std::string& captured_profile_digest,
                                    std::string& current_profile_digest) {
  if (!snapshot.command_accepted || !snapshot.trusted || !snapshot.compatible ||
      current_profile_digest != captured_profile_digest ||
      (snapshot.phase != "initialized" && snapshot.phase != "config_staged") ||
      snapshot.running || !snapshot.protection_retained_state_available ||
      snapshot.protection_retained || !snapshot.effective_profile_digest.empty() ||
      snapshot.failure != "none") {
    return false;
  }
  current_profile_digest.clear();
  return true;
}

ClientProbe ProbeInstalledService() {
  const auto snapshot = InvokeInstalledService(Command::kStatus, "");
  ClientProbe result;
  result.state = snapshot.client_state;
  result.available = snapshot.available;
  result.trusted = snapshot.trusted;
  result.compatible = snapshot.compatible;
  result.runtime_ready = snapshot.core_ready;
  return result;
}

ServiceRuntimeSnapshot InvokeService(Command command, const std::string& body,
                                     ServiceCallControl* control,
                                     const wchar_t* pipe_name, bool verify_server) {
  ServiceRuntimeSnapshot result;
  const auto bound = command == Command::kConnectWithIdentity ? DecodeBoundConnect(body) : std::nullopt;
  if (command == Command::kConnectWithIdentity && !bound) {
    result.failure = "core_identity_mismatch";
    return result;
  }
  const auto exchange = Exchange(command, body, control, pipe_name, verify_server);
  result.client_state = exchange.probe.state;
  result.available = exchange.probe.available;
  result.trusted = exchange.probe.trusted;
  result.compatible = exchange.probe.compatible;
  if (!exchange.response.has_value()) {
    if (command == Command::kAcknowledgeSmartAccessRestrictions &&
        (result.client_state == ClientState::kServerUntrusted ||
         result.client_state == ClientState::kProtocolIncompatible)) {
      result.failure = ClientStateName(result.client_state);
    }
    if (command == Command::kProbeCandidate && !exchange.request_dispatched &&
        control != nullptr && control->cancel_requested) {
      result.command_accepted = true;
      result.candidate_probe_json = "{\"success\":false,\"failure_kind\":\"cancelled_before_dispatch\",\"duration_ms\":0}";
    }
    return result;
  }
  result.status = exchange.response->status;
  result.command_accepted = result.status == Status::kOk;
  // Only a verified dispatcher refusal may be retried. Never send the
  // response body (which can include private profile data) to Flutter.
  if (result.status == Status::kNotReady &&
      (command == Command::kReadSmartAccessRestrictions ||
       command == Command::kReadSmartAccessLeases ||
       command == Command::kAcknowledgeSmartAccessRestrictions)) {
    ServiceRuntimeSnapshot state;
    const auto& response = exchange.response->body;
    if (response == "runtime_busy" ||
        (ParseServiceRuntimeSnapshot(response, &state) && state.failure == "runtime_busy")) {
      result.failure = "runtime_busy";
      return result;
    }
  }
  if (command == Command::kConfigureRecoveryProfiles || command == Command::kConfigureRecoveryAccess) {
    result.command_accepted = result.command_accepted && exchange.response->body == "accepted";
    return result;
  }
  if (command == Command::kReadTunnelTraffic) {
    const auto& text = exchange.response->body;
    if (!result.command_accepted || text.size() > 59) {
      result.command_accepted = false;
      return result;
    }
    const auto* cursor = text.data();
    const auto* end = cursor + text.size();
    for (auto* field : {&result.tunnel_up, &result.tunnel_down, &result.tunnel_started_ms}) {
      const auto parsed = std::from_chars(cursor, end, *field);
      const bool last = field == &result.tunnel_started_ms;
      if (parsed.ec != std::errc{} || *field < 0 ||
          (last ? (parsed.ptr != end || *field == 0) : (parsed.ptr == end || *parsed.ptr != ';'))) {
        result.command_accepted = false;
        return result;
      }
      if (!last) cursor = parsed.ptr + 1;
    }
    return result;
  }
  if (command == Command::kConnectionSpeedTest || command == Command::kCheckServices) {
    if (result.command_accepted && exchange.response->body.size() <= 256) {
      result.connection_speed_json = exchange.response->body;
    }
    return result;
  }
  if (command == Command::kProbeCandidate) {
    if (result.command_accepted && !exchange.response->body.empty() && exchange.response->body.size() <= kMaxCandidateProbeResultBodySize) {
      result.candidate_probe_json = exchange.response->body;
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kObserveNetworkContext) {
    const auto& value = exchange.response->body;
    const auto delimiter = value.find(';');
    const auto status = value.substr(0, delimiter);
    const auto network_class = delimiter == std::string::npos ? "" : value.substr(delimiter + 1);
    if (result.command_accepted &&
        (status == "acknowledged" || status == "denied" || status == "unavailable") &&
        (network_class == "wifi" || network_class == "ethernet" || network_class == "other" || network_class == "unknown")) {
      result.network_observation_status = status;
      result.candidate_network_class = network_class;
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kReadCandidateNetwork) {
    const auto& value = exchange.response->body;
    const auto delimiter = value.find(';');
    const auto class_delimiter = value.find(';', delimiter == std::string::npos ? 0 : delimiter + 1);
    const auto family_delimiter = value.find(';', class_delimiter == std::string::npos ? 0 : class_delimiter + 1);
    const auto network_class = class_delimiter == std::string::npos || family_delimiter == std::string::npos
        ? std::string{} : value.substr(class_delimiter + 1, family_delimiter - class_delimiter - 1);
    const auto ipv6 = family_delimiter == std::string::npos ? std::string{} : value.substr(family_delimiter + 1);
    if (result.command_accepted && value == "unavailable") return result;
    if (result.command_accepted && delimiter == 74 && value.compare(0, 10, "selection_") == 0 &&
        IsProfileDigest(value.substr(10, 64)) && class_delimiter != std::string::npos &&
        IsTransportNetworkContextRef(value.substr(delimiter + 1, class_delimiter - delimiter - 1)) &&
        (network_class == "wifi" || network_class == "ethernet" || network_class == "other") &&
        (ipv6 == "0" || ipv6 == "1" || ipv6 == "unknown")) {
      result.candidate_selection_key = value.substr(0, delimiter);
      result.transport_network_context_ref = value.substr(delimiter + 1, class_delimiter - delimiter - 1);
      result.candidate_network_class = network_class;
      if (ipv6 != "unknown") result.candidate_ipv6_available = ipv6 == "1";
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kCancelConnectAndConfirm) {
    if (result.command_accepted && (exchange.response->body == "settled=0" || exchange.response->body == "settled=1")) {
      result.connect_stopped = exchange.response->body == "settled=1";
    } else {
      result.command_accepted = false;
    }
    return result;
  }
  if (command == Command::kReadSmartAccessLeases) {
    if (result.command_accepted && !exchange.response->body.empty() && exchange.response->body.size() <= kMaxSmartAccessLeasesBodySize) {
      result.smart_access_lease_ids_json = exchange.response->body;
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kReadBootClock) {
    if (result.command_accepted && !exchange.response->body.empty() && exchange.response->body.size() <= 256) {
      result.boot_clock_json = exchange.response->body;
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kReadTransportNetworkContext) {
    if (result.command_accepted && IsTransportNetworkContextRef(exchange.response->body)) {
      result.transport_network_context_ref = exchange.response->body;
    } else {
      result.command_accepted = false;
    }
    return result;
  }
  if (command == Command::kReadSmartAccessRestrictions) {
    if (result.command_accepted && !exchange.response->body.empty() && exchange.response->body.size() <= kMaxRestrictionSnapshotBodySize) {
      result.smart_access_restriction_journal = exchange.response->body;
    } else { result.command_accepted = false; }
    return result;
  }
  if (command == Command::kAcknowledgeSmartAccessRestrictions) {
    const auto& response = exchange.response->body;
    if (!result.command_accepted) {
      if (response == "smart_access_restriction_ack_invalid" ||
          response == "smart_access_restriction_ack_unavailable" ||
          response == "smart_access_restriction_ack_unconfirmed") {
        result.failure = response;
      } else {
        result.failure = result.status == Status::kNotReady ? "not_ready" : "command_rejected";
      }
    } else if (response != "acknowledged=0" && response != "acknowledged=1") {
      result.compatible = false;
      result.command_accepted = false;
      result.failure = "protocol_incompatible";
    }
    result.smart_access_restrictions_acknowledged = result.command_accepted && response == "acknowledged=1";
    return result;
  }
  if (command == Command::kConfigureSmartAccessRuntimeControl || command == Command::kConfigureSmartAccessRenewal ||
      command == Command::kConfigureBoundSmartAccessRuntimeControl) {
    if (!result.command_accepted && exchange.response->body != "none" && IsKnownFailure(exchange.response->body)) {
      result.failure = exchange.response->body;
    }
    if (result.command_accepted && exchange.response->body != "configured=0" && exchange.response->body != "configured=1") {
      result.compatible = false;
      result.command_accepted = false;
    }
    result.smart_access_runtime_control_configured = result.command_accepted && exchange.response->body == "configured=1";
    return result;
  }
  if (command == Command::kRenewSmartAccessLease) {
    if (result.command_accepted && exchange.response->body != "renewed=0" && exchange.response->body != "renewed=1") {
      result.compatible = false;
      result.command_accepted = false;
    }
    result.smart_access_lease_renewed = result.command_accepted && exchange.response->body == "renewed=1";
    return result;
  }
  if (command == Command::kRevokeRoutingCatalog || command == Command::kRevokeRoutingCatalogService) {
    if (result.command_accepted && exchange.response->body != "catalog_revoked=0" &&
        exchange.response->body != "catalog_revoked=1") {
      result.compatible = false;
      result.command_accepted = false;
    }
    result.routing_catalog_found = result.command_accepted && exchange.response->body == "catalog_revoked=1";
    return result;
  }
  if (command == Command::kRevokeSmartAccessLease || command == Command::kRevokeSmartAccessPolicy) {
    if (result.command_accepted && exchange.response->body != "revoked=0" &&
        exchange.response->body != "revoked=1") {
      result.compatible = false;
      result.command_accepted = false;
    }
    result.smart_access_lease_found = result.command_accepted && exchange.response->body == "revoked=1";
    return result;
  }
  if (command == Command::kDiagnosticState) {
    if (result.command_accepted &&
        !windows_crash::DecodeWindowsCrashDiagnostics(exchange.response->body,
                                                      &result.crash_diagnostics)) {
      result.compatible = false;
      result.command_accepted = false;
    }
    return result;
  }
  if (bound && !result.command_accepted && IsKnownFailure(exchange.response->body)) {
    result.failure = exchange.response->body;
    return result;
  }
  if (!ParseServiceRuntimeSnapshot(exchange.response->body, &result)) {
    if (IsConnectCommand(command)) {
      Exchange(Command::kCancel, exchange.connect_cancellation_target, nullptr,
               pipe_name, verify_server);
    }
    result.client_state = ClientState::kProtocolIncompatible;
    result.compatible = false;
    result.command_accepted = false;
    return result;
  }
  if (result.command_accepted &&
      (((command == Command::kStageProfile || command == Command::kStageBoundProfile) &&
        result.staged_profile_digest != ProfileDigest(body)) ||
       (IsConnectCommand(command) &&
        (result.effective_profile_digest != (bound ? bound->profile_digest :
            command == Command::kReplaceManagedProfile ? ProfileDigest(body) : body) ||
         (bound && result.core_module_sha256 != bound->core_module_sha256))))) {
    if (IsConnectCommand(command)) {
      Exchange(Command::kCancel, exchange.connect_cancellation_target, nullptr,
               pipe_name, verify_server);
    }
    result.command_accepted = false;
    result.running = false;
    result.core_egress_validated = false;
    result.dns_ready = false;
    result.failure = bound ? "core_identity_mismatch" : "profile_identity_mismatch";
  }
  result.client_state = result.core_ready ? ClientState::kReady
                                          : ClientState::kBootstrap;
  return result;
}

bool CancelInstalledServiceConnect(ServiceCallControl* control) {
  if (control == nullptr) return false;
  control->cancel_requested = true;
  std::string target;
  {
    std::lock_guard<std::mutex> guard(control->cancellation_lock);
    target = control->bound_cancellation_target;
  }
  // A completed bound call with no published target never wrote its request.
  if (target.empty()) return control->completed.load();
  const auto result = Exchange(Command::kCancel, target);
  const bool accepted = result.response && (result.response->status == Status::kOk ||
      (result.response->status == Status::kNotReady && result.response->body == "operation_not_active"));
  // Retain the target until the exact settlement receipt. An admission ACK
  // can precede failed cleanup and must not remove the exact retry capability.
  return accepted;  // cancellation admission, not completed TUN restoration
}

static ServiceRuntimeSnapshot ConfirmStoppedConnect(ServiceCallControl* control,
                                                    const wchar_t* pipe_name,
                                                    bool verify_server) {
  ServiceRuntimeSnapshot receipt;
  control->cancel_requested = true;
  // The runner queues this after the original invocation on the same worker.
  if (!control->completed.load()) return receipt;
  std::string target;
  {
    std::lock_guard<std::mutex> guard(control->cancellation_lock);
    target = control->bound_cancellation_target;
  }
  if (target.empty()) {
    receipt.command_accepted = true;
    receipt.connect_stopped = true;  // no request could have been written
  } else {
    // The cancelled start's control must not interrupt its own cleanup IPC.
    receipt = InvokeService(Command::kCancelConnectAndConfirm, target, nullptr,
                            pipe_name, verify_server);
  }
  if (!receipt.command_accepted || !receipt.connect_stopped) return receipt;

  // Settlement is a receipt, not runtime state. Preserve it if Status cannot
  // be trusted, so a failed observation cannot undo confirmed cleanup.
  auto status = InvokeService(Command::kStatus, "", nullptr, pipe_name, verify_server);
  if (!status.command_accepted || !status.trusted || !status.compatible) return receipt;
  status.connect_stopped = true;
  return status;
}

ServiceRuntimeSnapshot InvokeInstalledService(Command command,
                                              const std::string& body,
                                              ServiceCallControl* control) {
  if (command == Command::kCancelConnectAndConfirm && body.empty() && control != nullptr) {
    return ConfirmStoppedConnect(control, kProductionPipeName, true);
  }
  if (command == Command::kCancel && body.empty() && control != nullptr) {
    ServiceRuntimeSnapshot result;
    result.command_accepted = CancelInstalledServiceConnect(control);
    result.failure = result.command_accepted ? "none" : "operation_cancel_unconfirmed";
    return result;
  }
  auto result = InvokeService(command, body, control, kProductionPipeName, true);
  if (command == Command::kDiagnosticState && result.command_accepted) {
    std::vector<windows_crash::WindowsCrashDiagnostic> ui_records;
    if (!windows_crash::ReadWindowsCrashDiagnostics(
            windows_crash::WindowsCrashProcess::kUi,
            windows_crash::ResolveWindowsUiStateRoot(), &ui_records)) {
      result.command_accepted = false;
      result.crash_diagnostics.clear();
    } else {
      result.crash_diagnostics.insert(result.crash_diagnostics.end(),
                                     ui_records.begin(), ui_records.end());
    }
  }
  return result;
}

#ifdef _DEBUG
ServiceRuntimeSnapshot InvokeServiceForTest(const std::wstring& pipe_name,
                                            Command command, const std::string& body,
                                            ServiceCallControl* control) {
  if (pipe_name.rfind(kTestPipePrefix, 0) != 0) return {};
  if (command == Command::kCancelConnectAndConfirm && body.empty() && control != nullptr) {
    return ConfirmStoppedConnect(control, pipe_name.c_str(), false);
  }
  return InvokeService(command, body, control, pipe_name.c_str(), false);
}
#endif

const char* ClientStateName(ClientState state) {
  switch (state) {
    case ClientState::kUnavailable:
      return "unavailable";
    case ClientState::kServerUntrusted:
      return "server_untrusted";
    case ClientState::kProtocolIncompatible:
      return "protocol_incompatible";
    case ClientState::kBootstrap:
      return "service_bootstrap";
    case ClientState::kReady:
      return "service_ready";
  }
  return "protocol_incompatible";
}

}  // namespace pokrov::service
