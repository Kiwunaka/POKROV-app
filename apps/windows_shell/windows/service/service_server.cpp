#include "service_server.h"

#include <bcrypt.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <memory>
#include <utility>
#include <vector>
#include <atomic>
#include <thread>

#include "service_protocol.h"
#include "service_events.h"
#include "service_runtime.h"
#include "service_security.h"
#include "service_dispatcher.h"
#include "windows_crash_profile.h"

namespace pokrov::service {
namespace {

constexpr std::uint64_t kServiceCapabilities =
    kCapabilityProtocolV1 | kCapabilityStatus | kCapabilityRuntimeControl |
    kCapabilityProfileIdentity | kCapabilityCancellation | kCapabilitySanitizedDiagnostic |
    kCapabilityRoutingCatalogWindow | kCapabilitySmartAccessLease | kCapabilityRoutingCatalogControl |
    kCapabilitySmartAccessPolicyControl | kCapabilityRoutingCatalogServiceControl | kCapabilitySmartAccessRenewal |
    kCapabilitySmartAccessRuntimeControl | kCapabilityBootClock | kCapabilityBoundConnect | kCapabilityConnectSettlement | kCapabilityBoundRuntimeControl | kCapabilityTransportNetworkContext | kCapabilityBoundProfileStage | kCapabilityTransportLeaseHandoff | kCapabilityCandidateProbe | kCapabilityProtectedHandoff | kCapabilityNetworkObservation | kCapabilityRecoveryProfiles | kCapabilityRecoveryAccess | kCapabilityExitContinuity | kCapabilityTemporaryCountry | kCapabilityRecoveryNodes;
constexpr std::uint64_t kMaximumDeadlineLeadMs = 5 * 60 * 1000;
// Release a stalled session before the normal client's five-second pipe
// acquisition budget expires. Header and body share one transfer deadline.
constexpr ULONGLONG kFrameTransferTimeoutMs = 3000;

std::uint64_t UnixTimeMilliseconds() {
  FILETIME file_time{};
  ::GetSystemTimeAsFileTime(&file_time);
  ULARGE_INTEGER ticks{};
  ticks.LowPart = file_time.dwLowDateTime;
  ticks.HighPart = file_time.dwHighDateTime;
  constexpr std::uint64_t kWindowsToUnixEpochTicks =
      116444736000000000ULL;
  return (ticks.QuadPart - kWindowsToUnixEpochTicks) / 10000ULL;
}

bool GenerateIdentifier(Identifier* output) {
  return output != nullptr &&
         ::BCryptGenRandom(nullptr, output->data(),
                           static_cast<ULONG>(output->size()),
                           BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0 &&
         !IsZeroIdentifier(*output);
}

bool WaitForIo(HANDLE pipe, HANDLE stop_event, OVERLAPPED* overlapped,
               DWORD* transferred, DWORD timeout_ms = INFINITE) {
  const HANDLE waits[] = {stop_event, overlapped->hEvent};
  const DWORD wait = ::WaitForMultipleObjects(2, waits, FALSE, timeout_ms);
  if (wait != WAIT_OBJECT_0 + 1) {
    ::CancelIoEx(pipe, overlapped);
    ::GetOverlappedResult(pipe, overlapped, transferred, TRUE);
    return false;
  }
  return wait == WAIT_OBJECT_0 + 1 &&
         ::GetOverlappedResult(pipe, overlapped, transferred, FALSE) != FALSE;
}

bool TransferExact(HANDLE pipe, HANDLE stop_event, void* buffer,
                   std::size_t size, bool write, ULONGLONG deadline) {
  auto* bytes = static_cast<std::uint8_t*>(buffer);
  std::size_t offset = 0;
  while (offset < size) {
    const auto now = ::GetTickCount64();
    if (now >= deadline) {
      return false;
    }
    OVERLAPPED overlapped{};
    overlapped.hEvent = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (overlapped.hEvent == nullptr) {
      return false;
    }
    DWORD transferred = 0;
    const DWORD chunk = static_cast<DWORD>(size - offset);
    const BOOL completed =
        write ? ::WriteFile(pipe, bytes + offset, chunk, &transferred,
                            &overlapped)
              : ::ReadFile(pipe, bytes + offset, chunk, &transferred,
                           &overlapped);
    bool success = completed != FALSE;
    if (!success && ::GetLastError() == ERROR_IO_PENDING) {
      success = WaitForIo(pipe, stop_event, &overlapped, &transferred,
                           static_cast<DWORD>(deadline - now));
    }
    ::CloseHandle(overlapped.hEvent);
    if (!success || transferred == 0) {
      return false;
    }
    offset += transferred;
  }
  return true;
}

std::optional<Frame> ReadFrame(HANDLE pipe, HANDLE stop_event) {
  const auto deadline = ::GetTickCount64() + kFrameTransferTimeoutMs;
  std::array<std::uint8_t, kFrameHeaderSize> header{};
  if (!TransferExact(pipe, stop_event, header.data(), header.size(), false,
                      deadline)) {
    return std::nullopt;
  }
  const auto expected = ExpectedFrameSize(header.data(), header.size());
  if (!expected.has_value()) {
    return std::nullopt;
  }
  std::vector<std::uint8_t> bytes(*expected);
  std::copy(header.begin(), header.end(), bytes.begin());
  if (bytes.size() > header.size() &&
      !TransferExact(pipe, stop_event, bytes.data() + header.size(),
                     bytes.size() - header.size(), false, deadline)) {
    return std::nullopt;
  }
  return Decode(bytes.data(), bytes.size());
}

bool WriteFrame(HANDLE pipe, HANDLE stop_event, const Frame& frame) {
  auto bytes = Encode(frame);
  return !bytes.empty() &&
         TransferExact(pipe, stop_event, bytes.data(), bytes.size(), true,
                         ::GetTickCount64() + kFrameTransferTimeoutMs);
}

bool ConnectClient(HANDLE pipe, HANDLE stop_event) {
  OVERLAPPED overlapped{};
  overlapped.hEvent = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (overlapped.hEvent == nullptr) {
    return false;
  }
  BOOL connected = ::ConnectNamedPipe(pipe, &overlapped);
  DWORD error = connected ? ERROR_SUCCESS : ::GetLastError();
  bool success = connected != FALSE || error == ERROR_PIPE_CONNECTED;
  if (error == ERROR_IO_PENDING) {
    DWORD transferred = 0;
    success = WaitForIo(pipe, stop_event, &overlapped, &transferred);
  }
  ::CloseHandle(overlapped.hEvent);
  return success;
}

Frame ResponseFor(const Frame& request, Status status,
                  const Identifier& session_token, std::string body = "") {
  return Frame{
      FrameKind::kResponse,
      request.command,
      status,
      request.correlation_id,
      session_token,
      {},
      0,
      request.command == Command::kHello ? kServiceCapabilities : 0,
      std::move(body),
  };
}

bool ProcessClient(HANDLE pipe, HANDLE stop_event,
                   const std::wstring& owner_sid, RuntimeDispatcher* dispatcher,
                   bool* authorized, ServiceEventSink* events) {
  const auto hello = ReadFrame(pipe, stop_event);
  *authorized = AuthorizeNamedPipeCaller(pipe, owner_sid);
  if (!*authorized) {
    if (events != nullptr) {
      events->Record(ServiceEvent::kIpcSessionRejected,
                     ServiceEventOutcome::kRejected);
    }
    return false;
  }
  if (!hello.has_value() || hello->kind != FrameKind::kHelloRequest ||
      hello->command != Command::kHello) {
    if (events != nullptr) {
      events->Record(ServiceEvent::kIpcSessionRejected,
                     ServiceEventOutcome::kRejected);
    }
    return false;
  }
  if (events != nullptr) {
    events->Record(ServiceEvent::kIpcSessionAccepted,
                   ServiceEventOutcome::kAccepted);
    events->RecordIpcRequest(hello->command, hello->correlation_id);
  }

  Identifier session_token{};
  if (!GenerateIdentifier(&session_token)) {
    return false;
  }
  const bool compatible =
      (hello->capabilities & kCapabilityProtocolV1) != 0 &&
      (hello->capabilities & kCapabilityStatus) != 0 &&
      (hello->capabilities & kCapabilityProfileIdentity) != 0 &&
      (hello->capabilities & kCapabilityCancellation) != 0;
  const auto negotiated_capabilities =
      hello->capabilities & kServiceCapabilities;
  const auto hello_response = ResponseFor(
      *hello, compatible ? Status::kOk : Status::kUnsupported, session_token,
      compatible ? "service_protocol_v1" : "unsupported_capabilities");
  if (events != nullptr) {
    events->RecordIpcResponse(hello->command, hello_response.status,
                              hello->correlation_id);
  }
  if (!WriteFrame(pipe, stop_event, hello_response)) {
    return false;
  }
  if (!compatible) {
    // Let the peer consume the rejection and close, within the same bounded
    // idle-read policy. No follow-up command from this session is executed.
    ReadFrame(pipe, stop_event);
    return false;
  }

  std::vector<Identifier> used_nonces;
  used_nonces.reserve(256);
  while (::WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0) {
    const auto request = ReadFrame(pipe, stop_event);
    if (!request.has_value()) {
      return true;
    }
    if (request->kind != FrameKind::kRequest) {
      if (events != nullptr) {
        events->Record(ServiceEvent::kIpcSessionRejected,
                       ServiceEventOutcome::kRejected);
      }
      return false;
    }
    if (events != nullptr) {
      events->RecordIpcRequest(request->command, request->correlation_id);
    }

    Status status = Status::kOk;
    std::string body;
    const auto monotonic_now = ::GetTickCount64();
    const auto now = UnixTimeMilliseconds();
    if (request->session_token != session_token) {
      status = Status::kUnauthorized;
      body = "session_mismatch";
    } else if (request->deadline_unix_ms < now) {
      status = Status::kDeadlineExceeded;
      body = "deadline_exceeded";
    } else if (request->deadline_unix_ms - now > kMaximumDeadlineLeadMs) {
      status = Status::kInvalid;
      body = "deadline_too_far";
    } else if (std::find(used_nonces.begin(), used_nonces.end(),
                         request->operation_nonce) != used_nonces.end()) {
      status = Status::kReplay;
      body = "operation_replay";
    } else if (used_nonces.size() == used_nonces.capacity()) {
      status = Status::kNotReady;
      body = "session_nonce_capacity";
    } else {
      used_nonces.push_back(request->operation_nonce);
      const bool runtime_command =
          request->command == Command::kInitialize ||
          request->command == Command::kConfigureRecoveryAccess ||
          request->command == Command::kConfigureRecoveryProfiles ||
          request->command == Command::kStageProfile ||
          request->command == Command::kStageBoundProfile ||
          request->command == Command::kInvalidateProfile ||
          IsConnectCommand(request->command) ||
          request->command == Command::kCancel ||
          request->command == Command::kCancelConnectAndConfirm ||
          request->command == Command::kDisconnect ||
          request->command == Command::kRevokeSmartAccessLease ||
          request->command == Command::kRevokeRoutingCatalog ||
          request->command == Command::kRevokeSmartAccessPolicy ||
          request->command == Command::kRevokeRoutingCatalogService ||
          request->command == Command::kRenewSmartAccessLease || request->command == Command::kConfigureSmartAccessRuntimeControl ||
          request->command == Command::kReadSmartAccessRestrictions || request->command == Command::kAcknowledgeSmartAccessRestrictions ||
          request->command == Command::kReadSmartAccessLeases || request->command == Command::kConfigureSmartAccessRenewal ||
          request->command == Command::kConfigureBoundSmartAccessRuntimeControl ||
          request->command == Command::kPromoteTransportLease ||
          request->command == Command::kRevokeTransportLease;
      if (dispatcher == nullptr) {
        status = Status::kNotReady;
        body = "runtime_not_owned";
      } else if (runtime_command &&
                 (negotiated_capabilities & kCapabilityRuntimeControl) == 0) {
        status = Status::kUnsupported;
        body = "runtime_capability_required";
      } else if (request->command == Command::kConfigureRecoveryAccess &&
                 ((negotiated_capabilities & kCapabilityRecoveryAccess) == 0 ||
                  ((negotiated_capabilities & kCapabilityExitContinuity) == 0 &&
                   std::count(request->body.begin(), request->body.end(), '\n') == 9))) {
        status = Status::kUnsupported;
        body = "recovery_access_capability_required";
      } else if (request->command == Command::kConfigureRecoveryProfiles &&
                 (negotiated_capabilities & kCapabilityRecoveryProfiles) == 0) {
        status = Status::kUnsupported;
        body = "recovery_profiles_capability_required";
      } else if (request->command == Command::kObserveNetworkContext &&
                 (negotiated_capabilities & kCapabilityNetworkObservation) == 0) {
        status = Status::kUnsupported;
        body = "network_observation_capability_required";
      } else if (request->command == Command::kReplaceManagedProfile &&
                 (negotiated_capabilities & kCapabilityProtectedHandoff) == 0) {
        status = Status::kUnsupported;
        body = "protected_handoff_capability_required";
      } else if ((request->command == Command::kProbeCandidate ||
                  request->command == Command::kCancelCandidateProbe ||
                  request->command == Command::kReadCandidateNetwork) &&
                 (negotiated_capabilities & kCapabilityCandidateProbe) == 0) {
        status = Status::kUnsupported;
        body = "candidate_probe_capability_required";
      } else if (request->command == Command::kConfigureBoundSmartAccessRuntimeControl &&
                 (negotiated_capabilities & (kCapabilityBoundRuntimeControl | kCapabilitySmartAccessRuntimeControl)) !=
                     (kCapabilityBoundRuntimeControl | kCapabilitySmartAccessRuntimeControl)) {
        status = Status::kUnsupported;
        body = "bound_runtime_control_capability_required";
      } else if (request->command == Command::kConnectWithIdentity &&
                 (negotiated_capabilities & (kCapabilityBoundConnect | kCapabilityBootClock | kCapabilityProfileIdentity | kCapabilityConnectSettlement | kCapabilityTransportNetworkContext)) !=
                     (kCapabilityBoundConnect | kCapabilityBootClock | kCapabilityProfileIdentity | kCapabilityConnectSettlement | kCapabilityTransportNetworkContext)) {
        status = Status::kUnsupported;
        body = "bound_connect_capability_required";
      } else if ((request->command == Command::kPromoteTransportLease ||
                  request->command == Command::kRevokeTransportLease) &&
                 (negotiated_capabilities & kCapabilityTransportLeaseHandoff) == 0) {
        status = Status::kUnsupported;
        body = "transport_lease_handoff_capability_required";
      } else if (request->command == Command::kStageBoundProfile &&
                 (negotiated_capabilities & kCapabilityBoundProfileStage) == 0) {
        status = Status::kUnsupported;
        body = "bound_profile_stage_capability_required";
      } else if (request->command == Command::kCancelConnectAndConfirm &&
                 (negotiated_capabilities & kCapabilityConnectSettlement) == 0) {
        status = Status::kUnsupported;
        body = "connect_settlement_capability_required";
      } else if (request->command == Command::kReadTransportNetworkContext &&
                 (negotiated_capabilities & kCapabilityTransportNetworkContext) == 0) {
        status = Status::kUnsupported;
        body = "network_context_capability_required";
      } else if (request->command == Command::kReadBootClock &&
                 (negotiated_capabilities & kCapabilityBootClock) == 0) {
        status = Status::kUnsupported;
        body = "runtime_clock_capability_required";
      } else if (request->command == Command::kCancel &&
                 (negotiated_capabilities & kCapabilityCancellation) == 0) {
        status = Status::kUnsupported;
        body = "cancellation_capability_required";
      } else if ((request->command == Command::kConfigureSmartAccessRuntimeControl ||
                  request->command == Command::kReadSmartAccessRestrictions || request->command == Command::kAcknowledgeSmartAccessRestrictions ||
                  request->command == Command::kReadSmartAccessLeases || request->command == Command::kConfigureSmartAccessRenewal) &&
                 (negotiated_capabilities & kCapabilitySmartAccessRuntimeControl) == 0) {
        status = Status::kUnsupported;
        body = "smart_access_runtime_control_capability_required";
      } else if (request->command == Command::kRenewSmartAccessLease &&
                 (negotiated_capabilities & kCapabilitySmartAccessRenewal) == 0) {
        status = Status::kUnsupported;
        body = "smart_access_renewal_capability_required";
      } else if (request->command == Command::kRevokeRoutingCatalogService &&
                 (negotiated_capabilities & kCapabilityRoutingCatalogServiceControl) == 0) {
        status = Status::kUnsupported;
        body = "catalog_service_capability_required";
      } else if (request->command == Command::kRevokeSmartAccessPolicy &&
                 (negotiated_capabilities & kCapabilitySmartAccessPolicyControl) == 0) {
        status = Status::kUnsupported;
        body = "smart_access_policy_capability_required";
      } else if (request->command == Command::kRevokeRoutingCatalog &&
                 (negotiated_capabilities & kCapabilityRoutingCatalogControl) == 0) {
        status = Status::kUnsupported;
        body = "catalog_control_capability_required";
      } else if (request->command == Command::kRevokeSmartAccessLease &&
                 (negotiated_capabilities & kCapabilitySmartAccessLease) == 0) {
        status = Status::kUnsupported;
        body = "smart_access_capability_required";
      } else if (request->command == Command::kDiagnosticState &&
                 (negotiated_capabilities & kCapabilitySanitizedDiagnostic) == 0) {
        status = Status::kUnsupported;
        body = "diagnostic_capability_required";
      } else {
        auto result = dispatcher->Execute(*request, stop_event,
            monotonic_now + request->deadline_unix_ms - now, pipe);
        status = result.status;
        body = std::move(result.body);
      }
    }
    // Retained clients parse the snapshot exactly. Send the extension only to
    // peers that negotiated it; the runtime owner still stores one snapshot.
    if ((negotiated_capabilities & kCapabilityTemporaryCountry) == 0 && request->command == Command::kStatus) {
      const auto extension = body.find(";temporary_country=");
      if (extension != std::string::npos) body.resize(extension);
    }
    if ((negotiated_capabilities & kCapabilitySmartAccessRuntimeControl) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const auto extension = body.find(";smart_access_runtime_control_version=");
      if (extension != std::string::npos) body.resize(extension);
    }
    if ((negotiated_capabilities & kCapabilitySmartAccessRenewal) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const std::string extension = ";routing_catalog_control_version=4";
      const auto position = body.find(extension);
      if (position != std::string::npos) body[position + extension.size() - 1] = '3';
    }
    if ((negotiated_capabilities & kCapabilityRoutingCatalogServiceControl) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const std::string extension = ";routing_catalog_control_version=3";
      const auto position = body.find(extension);
      if (position != std::string::npos) body[position + extension.size() - 1] = '2';
    }
    if ((negotiated_capabilities & kCapabilitySmartAccessPolicyControl) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const std::string extension = ";routing_catalog_control_version=2";
      const auto position = body.find(extension);
      if (position != std::string::npos) body[position + extension.size() - 1] = '1';
    }
    if ((negotiated_capabilities & kCapabilityRoutingCatalogControl) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const auto extension = body.find(";routing_catalog_control_version=");
      if (extension != std::string::npos) body.resize(extension);
    }
    if ((negotiated_capabilities & kCapabilitySmartAccessLease) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const auto extension = body.find(";smart_access_lease_version=");
      if (extension != std::string::npos) body.resize(extension);
    }
    if ((negotiated_capabilities & kCapabilityRoutingCatalogWindow) == 0 &&
        body.rfind("phase=", 0) == 0) {
      const auto extension = body.find(";routing_catalog_window_version=");
      if (extension != std::string::npos) body.resize(extension);
    }
    const auto response =
        ResponseFor(*request, status, session_token, std::move(body));
    if (events != nullptr) {
      events->RecordIpcResponse(request->command, status,
                                request->correlation_id);
    }
    if (!WriteFrame(pipe, stop_event, response)) {
      return false;
    }
  }
  return true;
}

DWORD ServeClients(const std::wstring& pipe_name, const std::wstring& owner_sid,
                   HANDLE stop_event, std::size_t test_client_limit,
                   ServiceEventSink* events, RuntimeHost* runtime) {
  PipeSecurity security;
  if (!security.Initialize(owner_sid)) return ERROR_INVALID_SECURITY_DESCR;
  RuntimeDispatcher dispatcher(runtime);
  struct ClientThread {
    std::thread thread;
    std::atomic<bool> done{false};
    DWORD result = ERROR_SUCCESS;
    std::size_t index = 0;
  };
  constexpr std::size_t kMaximumClients = 8;
  std::vector<std::unique_ptr<ClientThread>> clients;
  std::size_t accepted = 0;
  DWORD server_result = ERROR_SUCCESS;
  DWORD last_client_result = ERROR_SUCCESS;
  std::size_t last_client_index = 0;
  const auto join = [&](ClientThread& client) {
    client.thread.join();
    if (client.index >= last_client_index) {
      last_client_index = client.index;
      last_client_result = client.result;
    }
  };
  while (::WaitForSingleObject(stop_event, 0) != WAIT_OBJECT_0 &&
         (test_client_limit == 0 || accepted < test_client_limit)) {
    for (auto iterator = clients.begin(); iterator != clients.end();) {
      if ((*iterator)->done) {
        join(**iterator);
        iterator = clients.erase(iterator);
      } else {
        ++iterator;
      }
    }
    if (clients.size() == kMaximumClients) {
      ::WaitForSingleObject(stop_event, 25);
      continue;
    }
    const HANDLE pipe = ::CreateNamedPipeW(
        pipe_name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        static_cast<DWORD>(kMaximumClients), static_cast<DWORD>(kMaxFrameSize),
        static_cast<DWORD>(kMaxFrameSize), 0, security.attributes());
    if (pipe == INVALID_HANDLE_VALUE) {
      server_result = ::GetLastError();
      ::SetEvent(stop_event);
      break;
    }
    if (!ConnectClient(pipe, stop_event)) {
      server_result = ::WaitForSingleObject(stop_event, 0) == WAIT_OBJECT_0
                          ? ERROR_SUCCESS : ::GetLastError();
      ::CloseHandle(pipe);
      ::SetEvent(stop_event);
      break;
    }
    auto client = std::make_unique<ClientThread>();
    client->index = ++accepted;
    auto* state = client.get();
    try {
      state->thread = std::thread([&, pipe, state] {
        bool authorized = false;
        const bool processed = ProcessClient(pipe, stop_event, owner_sid,
                                             &dispatcher, &authorized, events);
        ::DisconnectNamedPipe(pipe);
        ::CloseHandle(pipe);
        if (authorized && events != nullptr) {
          events->Record(ServiceEvent::kIpcSessionClosed, ServiceEventOutcome::kSucceeded);
        }
        state->result = !authorized ? ERROR_ACCESS_DENIED
                         : !processed ? ERROR_INVALID_DATA : ERROR_SUCCESS;
        state->done = true;
      });
    } catch (const std::system_error&) {
      ::DisconnectNamedPipe(pipe);
      ::CloseHandle(pipe);
      server_result = ERROR_NOT_ENOUGH_MEMORY;
      ::SetEvent(stop_event);
      break;
    }
    clients.push_back(std::move(client));
  }
  for (auto& client : clients) join(*client);
  return server_result != ERROR_SUCCESS ? server_result
         : test_client_limit != 0 ? last_client_result : ERROR_SUCCESS;
}

}  // namespace

#ifdef _DEBUG
DWORD RunPipeServerForTest(const std::wstring& pipe_name,
                          const std::wstring& owner_sid, HANDLE stop_event,
                          RuntimeHost* runtime) {
  if (pipe_name.rfind(kTestPipePrefix, 0) != 0 || owner_sid.empty() ||
      stop_event == nullptr || runtime == nullptr) return ERROR_INVALID_PARAMETER;
  return ServeClients(pipe_name, owner_sid, stop_event, 0, nullptr, runtime);
}
#endif

DWORD RunPipeServer(const std::wstring& pipe_name,
                    const std::wstring& owner_sid, HANDLE stop_event,
                    std::size_t test_client_limit, ServiceEventSink* events) {
  if (pipe_name.rfind(L"\\\\.\\pipe\\POKROV.Service.", 0) != 0 ||
      owner_sid.empty() || stop_event == nullptr) {
    return ERROR_INVALID_PARAMETER;
  }

  PipeSecurity security;
  if (!security.Initialize(owner_sid)) {
    return ERROR_INVALID_SECURITY_DESCR;
  }

  // Bounded debug IPC fixtures must not open the installed recovery journal.
  const auto runtime_root = test_client_limit == 0
                                ? ResolveServiceRuntimeRoot()
                                : std::wstring{};
  auto core = CreateInstalledCoreRuntime();
  pokrov::windows_crash::RefreshWindowsCrashProfileModules();
  RuntimeHost runtime(std::move(core),
                      CreateAuthenticatedEgressProbe(events),
                      test_client_limit == 0
                          ? CreateRuntimeRecovery(runtime_root) : nullptr,
                      runtime_root, true,
                      events, test_client_limit == 0 ? CreateWindowsTransitionGuard(events) : nullptr);
  runtime.RecoverOnStartup();
  const DWORD result = ServeClients(pipe_name, owner_sid, stop_event,
                                    test_client_limit, events, &runtime);
  runtime.Shutdown();
  return result;
}

}  // namespace pokrov::service
