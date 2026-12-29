#include "service_runtime.h"
#include "service_profile_identity.h"
#include "service_network_observer.h"
#include "service_local_dpi.h"
#include "service_local_dpi_json.h"

#include <windows.h>
#define SECURITY_WIN32
#include <security.h>
#include <schannel.h>

#include <iostream>
#include <memory>
#include <string>
#include <vector>

namespace pokrov::service {
bool CoreDescriptorHasRuntimeControl(const std::string& descriptor);
bool CoreDescriptorHasWindowsLocalDpi(const std::string& descriptor);
bool CoreDescriptorHasTelegramWS(const std::string& descriptor);
bool CoreDescriptorHasSmartAccessProbe(const std::string& descriptor);
bool StopWindowsLocalDpiChild(HANDLE& job, HANDLE& process);
bool CloseWindowsLocalDpiDriver(HANDLE& guard, BOOL (__cdecl* close)(HANDLE));
DWORD WaitWindowsLocalDpiSignal(HANDLE child, HANDLE signal,
                               const std::function<bool()>& current, ULONGLONG deadline);
bool ConsumeWindowsLocalDpiTlsRecord(SECURITY_STATUS status, DWORD protocol,
    const SecBuffer (&buffers)[4], std::vector<char>* pending, std::string* response);
}

namespace {

int failures = 0;

void Expect(bool condition, const char* message) {
  if (!condition) {
    std::cerr << message << '\n';
    ++failures;
  }
}

void TestReleasedCoreDescriptorCompatibility() {
  // Native query of the retained released 1.2.2 DLL; no setup/start calls.
  const std::string core122 =
      R"({"schema_version":1,"desktop_abi":2,"event_abi":1,"routing_catalog_window_version":1,"smart_access_lease_version":1,"smart_access_runtime_control_version":1,"routing_catalog_control_version":4,"local_dpi_admission_version":1,"capabilities":["bounded_stop_reason","core_start_stop","materialized_profile","secure_profile_file","structured_operational_events","typed_lifecycle_events"],"lifecycle_events":["initialization","profile","core_start","tun","routes","dns","egress","recovery","stop"],"operational_events":{"contract":"config/core-event-abi.json","schema_version":1,"event_abi":1,"callback_symbol":"pokrovCoreSetEventCallback","context_symbol":"pokrovCoreSetEventContext","maximum_pending_events":128}})";
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(core122),
         "released Core 1.2.2 ordinary runtime descriptor was rejected");
  std::string core112(core122);
  const std::string admission = "\"local_dpi_admission_version\":1,";
  core112.erase(core112.find(admission), admission.size());
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(core112),
         "released Core 1.1.2 runtime descriptor was rejected");
  Expect(!pokrov::service::CoreDescriptorHasWindowsLocalDpi(core122) &&
         !pokrov::service::CoreDescriptorHasWindowsLocalDpi(core112),
         "released Core descriptor acquired a Windows local-DPI API");
  std::string windows_next(core122);
  const std::string windows_admission = "\"windows_local_dpi_admission_version\":1,";
  windows_next.insert(windows_next.find("\"capabilities\""), windows_admission);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(windows_next) &&
         pokrov::service::CoreDescriptorHasWindowsLocalDpi(windows_next),
         "exact additive Windows Core descriptor was rejected");
  Expect(!pokrov::service::CoreDescriptorHasTelegramWS(windows_next) &&
         !pokrov::service::CoreDescriptorHasTelegramWS(core122),
         "old Core descriptor acquired Telegram WS admission");
  auto windows_observation = windows_next;
  const std::string observation_version = "\"windows_local_dpi_observation_version\":1,";
  windows_observation.insert(windows_observation.find("\"capabilities\""), observation_version);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(windows_observation) &&
         pokrov::service::CoreDescriptorHasWindowsLocalDpi(windows_observation),
         "ordinary Windows observation descriptor was rejected");
  auto windows_retry = windows_observation;
  const std::string retry_version = "\"windows_local_dpi_runtime_retry_version\":1,";
  windows_retry.insert(windows_retry.find("\"capabilities\""), retry_version);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(windows_retry) &&
         pokrov::service::CoreDescriptorHasWindowsLocalDpi(windows_retry),
         "additive Windows runtime retry descriptor was rejected");
  auto retry_without_observation = windows_next;
  retry_without_observation.insert(retry_without_observation.find("\"capabilities\""), retry_version);
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(retry_without_observation),
         "runtime retry metadata bypassed holder observation");
  auto observation_without_owner = core122;
  observation_without_owner.insert(observation_without_owner.find("\"capabilities\""), observation_version);
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(observation_without_owner),
         "observation metadata bypassed the Windows admission descriptor");
  std::string telegram_next(windows_next);
  const std::string telegram_admission = "\"telegram_ws_admission_version\":1,";
  auto retry_with_telegram = windows_retry;
  retry_with_telegram.insert(retry_with_telegram.find("\"local_dpi_admission_version\""),
                             "\"smart_access_probe_version\":1,");
  retry_with_telegram.insert(retry_with_telegram.find("\"capabilities\""), telegram_admission);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(retry_with_telegram) &&
         pokrov::service::CoreDescriptorHasWindowsLocalDpi(retry_with_telegram) &&
         pokrov::service::CoreDescriptorHasTelegramWS(retry_with_telegram),
         "combined Windows retry, probe and Telegram descriptor was rejected");
  telegram_next.insert(telegram_next.find("\"capabilities\""), telegram_admission);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(telegram_next) &&
         pokrov::service::CoreDescriptorHasTelegramWS(telegram_next),
         "exact Telegram WS descriptor was rejected");
  telegram_next.replace(telegram_next.find(telegram_admission), telegram_admission.size(),
      "\"telegram_ws_admission_version\":2,");
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(telegram_next),
         "unknown Telegram WS admission version bypassed the closed descriptor");
  windows_next.replace(windows_next.find(windows_admission), windows_admission.size(),
      "\"windows_local_dpi_admission_version\":2,");
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(windows_next),
         "unknown Windows local-DPI ABI bypassed the closed descriptor");
  std::string unknown(core122);
  unknown.replace(unknown.find("bounded_stop_reason"),
      std::string("bounded_stop_reason").size(), "unknown_capability");
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(unknown),
         "unknown Core capability bypassed the closed runtime descriptor");
  unknown = core122;
  unknown.replace(unknown.find(admission), admission.size(),
      "\"local_dpi_admission_version\":2,");
  Expect(!pokrov::service::CoreDescriptorHasRuntimeControl(unknown),
         "unknown admission version bypassed the closed runtime descriptor");
  const std::string probe_field = "\"smart_access_probe_version\":1,";
  auto smart_next(core122);
  smart_next.insert(smart_next.find("\"local_dpi_admission_version\""), probe_field);
  Expect(pokrov::service::CoreDescriptorHasRuntimeControl(smart_next) &&
         pokrov::service::CoreDescriptorHasSmartAccessProbe(smart_next) &&
         !pokrov::service::CoreDescriptorHasSmartAccessProbe(core122),
         "optional Smart probe metadata changed ordinary Core compatibility");
}

void TestWindowsTelegramMetadataComposition() {
  using namespace pokrov::service;
  const std::string prepared = R"({"outbounds":[{"type":"pokrov_telegram_ws","tag":"tg"}],"_meta":{"telegram_ws":{"platform":"windows","mode":"selective"},"local_dpi":{"platform":"windows","mode":"selective"}}})";
  std::string runtime_copy;
  bool dpi = false, telegram = false;
  Expect(StripWindowsLocalDpiMetadata(prepared, &runtime_copy, &dpi, &telegram) && dpi && telegram,
         "composed Telegram/DPI intent did not reach the native owner");
  Expect(runtime_copy.find("_meta") == std::string::npos &&
         runtime_copy.find("pokrov_telegram_ws") != std::string::npos,
         "final metadata strip lost the prepared Telegram outbound");
  const std::string smart_safe = R"({"route":{"final":"vpn"},"_meta":{"local_dpi":{"platform":"windows","mode":"smart_safe","services":{"youtube":"www.youtube.com"}}}})";
  Expect(StripWindowsLocalDpiMetadata(smart_safe, &runtime_copy, &dpi) && dpi &&
         runtime_copy.find("_meta") == std::string::npos,
         "Smart Safe YouTube intent did not reach Core admission");
  auto full = smart_safe;
  full.replace(full.find("smart_safe"), std::string("smart_safe").size(), "full");
  Expect(StripWindowsLocalDpiMetadata(full, &runtime_copy, &dpi) && dpi,
         "Full did not dispatch the signed local service rule to Core");
  const auto receipt = ReadWindowsTelegramWSPreparation(
      "{\"schema_version\":1,\"profile\":" + prepared +
      R"(,"issued_at":"2020-01-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","services":[{"service_id":"telegram","outbound_tag":"tg"}]})");
  Expect(receipt && receipt->services.size() == 1 && receipt->services.front().second == "tg" &&
         WindowsTelegramWSPreparationCurrent(*receipt), "private Telegram receipt was not consumed");
  if (receipt) {
    auto expired = *receipt;
    expired.expires_elapsed_ms = ::GetTickCount64();
    Expect(!WindowsTelegramWSPreparationCurrent(expired), "Telegram monotonic expiry did not retire admission");
  }
}

void TestWindowsLocalDpiTls13PostHandshake() {
  using pokrov::service::ConsumeWindowsLocalDpiTlsRecord;
  std::vector<char> pending{'t', 'i', 'c', 'k', 'e', 't', 'n', 'e', 'x', 't'};
  std::string response;
  char prefix[] = "HTTP/1.1 2";
  SecBuffer buffers[4]{{0, SECBUFFER_EMPTY, nullptr},
      {sizeof(prefix) - 1, SECBUFFER_DATA, prefix}, {0, SECBUFFER_EMPTY, nullptr},
      {4, SECBUFFER_EXTRA, pending.data() + 6}};
  Expect(!ConsumeWindowsLocalDpiTlsRecord(SEC_I_RENEGOTIATE, SP_PROT_TLS1_2_CLIENT,
             buffers, &pending, &response) && pending.size() == 10 && response.empty(),
         "TLS 1.2 renegotiation was enabled by the TLS 1.3 continuation path");
  Expect(ConsumeWindowsLocalDpiTlsRecord(SEC_I_RENEGOTIATE, SP_PROT_TLS1_3_CLIENT,
             buffers, &pending, &response) && response == "HTTP/1.1 2" &&
             std::string(pending.begin(), pending.end()) == "next",
         "TLS 1.3 post-handshake control lost HTTP data or the remaining token");
  char suffix[] = "00 OK\r\n\r\n";
  buffers[1] = {sizeof(suffix) - 1, SECBUFFER_DATA, suffix};
  buffers[3] = {0, SECBUFFER_EMPTY, nullptr};
  Expect(ConsumeWindowsLocalDpiTlsRecord(SEC_E_OK, SP_PROT_TLS1_3_CLIENT,
             buffers, &pending, &response) && response == "HTTP/1.1 200 OK\r\n\r\n" && pending.empty(),
         "HTTP headers could not continue after TLS 1.3 post-handshake control");
}

void TestWindowsLocalDpiFilterReadiness() {
  using pokrov::service::WaitWindowsLocalDpiSignal;
  HANDLE child = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  HANDLE ready = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  Expect(child != nullptr && ready != nullptr, "readiness fixture handles unavailable");
  if (child && ready) {
    unsigned checks = 0;
    const auto result = WaitWindowsLocalDpiSignal(child, ready, [&] {
      if (++checks == 2) ::SetEvent(ready);  // A live child alone is not ready.
      return true;
    }, ::GetTickCount64() + 1000);
    Expect(result == WAIT_OBJECT_0 + 1 && checks == 2,
           "probe started before the delayed filter-ready signal");
    Expect(WaitWindowsLocalDpiSignal(child, ready, [] { return false; },
               ::GetTickCount64() + 1000) == WAIT_FAILED,
           "cancelled owner was admitted by a ready filter");
    Expect(WaitWindowsLocalDpiSignal(child, ready, [] { return true; },
               ::GetTickCount64()) == WAIT_TIMEOUT,
           "expired readiness window accepted a late filter");
    ::SetEvent(child);
    Expect(WaitWindowsLocalDpiSignal(child, ready, [] { return true; },
               ::GetTickCount64() + 1000) == WAIT_OBJECT_0,
           "dead child was accepted because its old ready signal survived");
  }
  if (ready) ::CloseHandle(ready);
  if (child) ::CloseHandle(child);
}

void TestWindowsLocalDpiScopePreparation() {
  using pokrov::service::WindowsLocalDpiService;
  using pokrov::service::WindowsLocalDpiHostList;
  using pokrov::service::ReadWindowsLocalDpiHolderObservation;
  const WindowsLocalDpiService service{"media", "pokrov-local-dpi-media", "control.example.com",
      {{"control.example.com", true}, {"media.example.com", false}}};
  Expect(WindowsLocalDpiHostList({service}) == "^control.example.com,media.example.com",
         "signed exact/suffix domain semantics changed in winws hostlist");
  Expect(WindowsLocalDpiHostList({}).empty(), "empty plan became unrestricted winws scope");
  auto invalid = service;
  invalid.domains[0].shared = true;
  Expect(WindowsLocalDpiHostList({invalid}).empty(), "shared provider scope reached winws");
  invalid = service;
  invalid.control_host = "foreign.example.com";
  Expect(WindowsLocalDpiHostList({invalid}).empty(), "proof host escaped exact signed scope");
  invalid = service;
  invalid.domains[1].name = "media.example.com,foreign.example.com";
  Expect(WindowsLocalDpiHostList({invalid}).empty(), "hostlist delimiter expanded winws scope");
  const std::string legacy_observation =
      R"({"state":"failed","withdraw_completed":false,"local_handoffs":15,"vpn_handoffs":7})";
  const auto legacy = ReadWindowsLocalDpiHolderObservation(legacy_observation);
  Expect(legacy && legacy->failure_reason.empty() && legacy->local_handoffs == 15,
         "old Core observation must remain readable with unknown cause");
  const auto reason_observation = [&](const std::string& reason) {
    auto encoded = legacy_observation;
    encoded.insert(encoded.size() - 1, ",\"failure_reason\":\"" + reason + "\"");
    return encoded;
  };
  const auto observed = ReadWindowsLocalDpiHolderObservation(reason_observation("early_read"));
  Expect(observed && observed->failure_reason == "early_read" && observed->vpn_handoffs == 7,
         "closed first failure did not survive native observation parsing");
  Expect(!ReadWindowsLocalDpiHolderObservation(reason_observation("none")) &&
         !ReadWindowsLocalDpiHolderObservation(reason_observation("private upstream error")),
         "failed observation accepted missing cause or raw error text");
  auto withdrawn_observation = reason_observation("connect_timeout_ipv4");
  withdrawn_observation.replace(withdrawn_observation.find("failed"), 6, "withdrawn");
  Expect(ReadWindowsLocalDpiHolderObservation(withdrawn_observation).has_value(),
         "withdrawal discarded a retained first failure");
  auto ready_observation = reason_observation("early_write");
  ready_observation.replace(ready_observation.find("failed"), 6, "ready");
  Expect(!ReadWindowsLocalDpiHolderObservation(ready_observation),
         "ready holder accepted an inconsistent failure cause");
  ready_observation.replace(ready_observation.find("early_write"), 11, "none");
  Expect(ReadWindowsLocalDpiHolderObservation(ready_observation).has_value(),
         "current Core ready observation lost its explicit no-failure state");
  ready_observation.insert(ready_observation.size() - 1, ",\"quic_rejected\":3");
  const auto quic_observation = ReadWindowsLocalDpiHolderObservation(ready_observation);
  Expect(quic_observation && quic_observation->quic_rejected == 3 && quic_observation->local_handoffs == 15,
         "QUIC attempts changed TCP handoffs or made current Core unreadable");
}

void TestWindowsLocalDpiStrategyArguments() {
  using namespace pokrov::service;
  const auto order = WindowsLocalDpiStrategyOrder();
  Expect(order[0] == WindowsLocalDpiStrategy::kMultidisorderMidsld &&
         order[1] == WindowsLocalDpiStrategy::kFakeMultisplitAlt4 &&
         static_cast<int>(order[0]) == 101,
         "verified CDN strategy must lead the bounded pair under a distinct journal ID");
  const WindowsLocalDpiService youtube{"youtube", "pokrov-local-dpi-youtube", "www.youtube.com", {}};
  const WindowsLocalDpiService discord{"discord", "pokrov-local-dpi-discord", "discord.com", {}};
  WindowsLocalDpiStrategyHints hints;
  hints.RecordSuccess("network-a", {youtube}, WindowsLocalDpiStrategy::kMultidisorderMidsld);
  hints.RecordSuccess("network-a", {discord}, WindowsLocalDpiStrategy::kFakeMultisplitAlt4);
  hints.RecordSuccess("network-b", {youtube}, WindowsLocalDpiStrategy::kFakeMultisplitAlt4);
  Expect(hints.Preferred("network-a", {youtube}) == WindowsLocalDpiStrategy::kMultidisorderMidsld &&
         hints.Preferred("network-a", {discord}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4 &&
         hints.Preferred("network-b", {youtube}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4 &&
         hints.Preferred("network-b", {discord}) == WindowsLocalDpiStrategy::kMultidisorderMidsld,
         "strategy history leaked across networks or services");
  InvalidateWindowsLocalDpiStrategyHint(hints, "network-a", "youtube",
      WindowsLocalDpiStrategy::kMultidisorderMidsld, {"ready", "none"});
  InvalidateWindowsLocalDpiStrategyHint(hints, "network-a", "youtube",
      WindowsLocalDpiStrategy::kMultidisorderMidsld, {"withdrawn", "none", true});
  Expect(hints.Preferred("network-a", {youtube}) == WindowsLocalDpiStrategy::kMultidisorderMidsld,
         "healthy proof followed by normal Stop lost the service strategy hint");
  InvalidateWindowsLocalDpiStrategyHint(hints, "network-a", "youtube",
      WindowsLocalDpiStrategy::kMultidisorderMidsld, {"failed", "early_read"});
  Expect(hints.Preferred("network-a", {youtube}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4 &&
         hints.Preferred("network-a", {discord}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4 &&
         hints.Preferred("network-b", {youtube}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4,
         "runtime failure did not prefer the alternate only for its own service and network");
  hints.RecordSuccess("network-a", {youtube}, WindowsLocalDpiStrategy::kMultidisorderMidsld);
  Expect(hints.Preferred("network-a", {youtube, discord}) == WindowsLocalDpiStrategy::kMultidisorderMidsld,
         "conflicting service successes did not use the default strategy");
  hints.RecordFailure("network-a", "youtube", WindowsLocalDpiStrategy::kMultidisorderMidsld);
  Expect(hints.Preferred("network-a", {youtube, discord}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4,
         "a known failed strategy was retried first for a selected service");
  hints.RecordSuccess("network-a", {youtube, discord}, WindowsLocalDpiStrategy::kFakeMultisplitAlt4);
  Expect(hints.Preferred("network-a", {youtube, discord}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4,
         "proof for all selected services was not remembered");
  hints.RecordFailure("network-a", "discord", WindowsLocalDpiStrategy::kFakeMultisplitAlt4);
  Expect(hints.Preferred("network-a", {youtube, discord}) == WindowsLocalDpiStrategy::kFakeMultisplitAlt4,
         "one service failure overrode a successful shared strategy");
  for (const char* failure : {"local_dpi_control_connect_failed", "local_dpi_control_tls_failed",
                             "local_dpi_control_http_failed"}) {
    Expect(WindowsLocalDpiRetryableProof(failure), "transport failure lost its bounded strategy retry");
  }
  for (const char* failure : {"", "local_dpi_control_dns_failed", "local_dpi_physical_unavailable",
                             "local_dpi_physical_changed", "local_dpi_control_permit_failed",
                             "local_dpi_control_invalid", "local_dpi_owner_changed",
                             "local_dpi_child_failed", "unknown_failure"}) {
    Expect(!WindowsLocalDpiRetryableProof(failure), "non-transport failure retried another strategy");
  }
  for (const char* failure : {"early_read", "early_write", "connect_timeout_ipv4", "connect_error_ipv4"}) {
    Expect(WindowsLocalDpiRetryableRuntime({"failed", failure}),
           "runtime transport failure did not allow the remaining strategy");
  }
  for (const WindowsLocalDpiHolderObservation& value : {
           WindowsLocalDpiHolderObservation{"withdrawn", "early_read", true},
           WindowsLocalDpiHolderObservation{"ready", "none"},
           WindowsLocalDpiHolderObservation{"failed", ""},
           WindowsLocalDpiHolderObservation{"failed", "connect_timeout_ipv6"}}) {
    Expect(!WindowsLocalDpiRetryableRuntime(value),
           "terminal withdrawal or unsupported failure scheduled a strategy retry");
  }
  const auto prepared = pokrov::service::ReadWindowsLocalDpiPreparation(R"({
    "profile":{"outbounds":[
      {"type":"vless","server":"203.0.113.8","server_port":443},
      {"type":"vless","server":"203.0.113.8","server_port":443},
      {"type":"vless","server":"203.0.113.9","server_port":8443}
    ],"endpoints":[{"type":"warp","server":"2001:db8::8","server_port":443}]},
    "expires_at":"2099-01-01T00:00:00Z",
    "services":[{"service_id":"youtube","outbound_tag":"pokrov-local-dpi-youtube",
      "control_host":"www.youtube.com","domains":[{"name":"www.youtube.com","match":"exact","shared":false}]}]
  })");
  Expect(prepared.has_value(), "valid LocalDPI plan was rejected");
  if (!prepared) return;
  const std::wstring directory = L"C:\\Program Files\\POKROV\\local-dpi\\";
  const std::wstring scope = L"\"C:\\Program Files\\POKROV\\local-dpi\\winws2.exe\" --wf-iface=12"
      L" --wf-tcp-out=443 --wf-raw-filter=\""
      L"(!ip or (ip.SrcAddr != 203.0.113.8 and ip.DstAddr != 203.0.113.8)) and "
      L"(!ipv6 or (ipv6.SrcAddr != 2001:db8::8 and ipv6.DstAddr != 2001:db8::8))\""
      L" --lua-init=@\"C:\\Program Files\\POKROV\\local-dpi\\zapret-lib.lua\""
      L" --lua-init=@\"C:\\Program Files\\POKROV\\local-dpi\\zapret-antidpi.lua\""
      L" --filter-tcp=443 --filter-l7=tls --hostlist-domains=^www.youtube.com"
      L" --out-range=-d10 --payload=tls_client_hello";
  const std::wstring pattern = L"\"C:\\Program Files\\POKROV\\local-dpi\\tls_clienthello_www_google_com.bin\"";
  Expect(WindowsLocalDpiCommand(directory, "^www.youtube.com", 12, order[0], prepared->vpn_peers) == scope +
      L" --lua-desync=multidisorder:pos=1,midsld:ip_id=zero",
      "Zapret2 CDN strategy changed the verified exact-host/interface scope or Lua pipeline");
  Expect(WindowsLocalDpiCommand(directory, "^www.youtube.com", 12, order[1], prepared->vpn_peers) == scope +
      L" --blob=tls_google:@" + pattern +
      L" --lua-desync=fake:blob=tls_google:tcp_seq=1000:tcp_ack=-66000:repeats=6:ip_id=zero"
      L" --lua-desync=multisplit:pos=2:ip_id=zero",
      "Zapret2 retry changed the verified exact-host/interface scope or Lua pipeline");
  Expect(WindowsLocalDpiCommand(directory, "^www.youtube.com", 12, order[0], {"unresolved.example"}).empty(),
      "unresolved tunnel peer must not start a broad filter");
}

BOOL __cdecl RefuseDriverClose(HANDLE) { return FALSE; }
BOOL __cdecl CloseTestDriverGuard(HANDLE handle) { return ::CloseHandle(handle); }

// Exercise winws2 v1.0.6's token/sandbox Job sequence in a disposable child.
// No packet filter, driver, Cygwin or upstream executable is loaded here.
bool EnterZapret2TestSandbox(HANDLE ready) {
  HANDLE token = nullptr;
  if (!::OpenProcessToken(::GetCurrentProcess(), TOKEN_QUERY | TOKEN_ADJUST_PRIVILEGES |
      TOKEN_ADJUST_DEFAULT, &token)) return false;
  DWORD size = 0;
  ::GetTokenInformation(token, TokenPrivileges, nullptr, 0, &size);
  std::vector<unsigned char> storage(size);
  auto* privileges = reinterpret_cast<TOKEN_PRIVILEGES*>(storage.data());
  LUID traverse{};
  bool restricted = ::LookupPrivilegeValueW(nullptr, SE_CHANGE_NOTIFY_NAME, &traverse) &&
      ::GetTokenInformation(token, TokenPrivileges, privileges, size, &size);
  for (DWORD i = 0; restricted && i < privileges->PrivilegeCount; ++i) {
    const auto& luid = privileges->Privileges[i].Luid;
    if (luid.HighPart != traverse.HighPart || luid.LowPart != traverse.LowPart) {
      privileges->Privileges[i].Attributes = SE_PRIVILEGE_REMOVED;
    }
  }
  restricted = restricted && ::AdjustTokenPrivileges(token, FALSE, privileges, 0, nullptr, nullptr);
  SID_IDENTIFIER_AUTHORITY authority = SECURITY_MANDATORY_LABEL_AUTHORITY;
  PSID sid = nullptr;
  restricted = restricted && ::AllocateAndInitializeSid(&authority, 1, SECURITY_MANDATORY_LOW_RID,
      0, 0, 0, 0, 0, 0, 0, &sid);
  if (sid != nullptr) {
    TOKEN_MANDATORY_LABEL label{{sid, SE_GROUP_INTEGRITY}};
    restricted = restricted && ::SetTokenInformation(token, TokenIntegrityLevel, &label,
        static_cast<DWORD>(sizeof(label) + ::GetLengthSid(sid)));
    ::FreeSid(sid);
  }
  ::CloseHandle(token);
  if (!restricted) return false;
  HANDLE sandbox = ::CreateJobObjectW(nullptr, nullptr);
  JOBOBJECT_BASIC_LIMIT_INFORMATION limits{};
  limits.LimitFlags = JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
  limits.ActiveProcessLimit = 1;
  JOBOBJECT_BASIC_UI_RESTRICTIONS ui{};
  ui.UIRestrictionsClass = JOB_OBJECT_UILIMIT_DESKTOP | JOB_OBJECT_UILIMIT_DISPLAYSETTINGS |
      JOB_OBJECT_UILIMIT_EXITWINDOWS | JOB_OBJECT_UILIMIT_GLOBALATOMS | JOB_OBJECT_UILIMIT_HANDLES |
      JOB_OBJECT_UILIMIT_READCLIPBOARD | JOB_OBJECT_UILIMIT_SYSTEMPARAMETERS | JOB_OBJECT_UILIMIT_WRITECLIPBOARD;
  const bool configured = sandbox != nullptr &&
      ::SetInformationJobObject(sandbox, JobObjectBasicLimitInformation, &limits, sizeof(limits)) &&
      ::SetInformationJobObject(sandbox, JobObjectBasicUIRestrictions, &ui, sizeof(ui)) &&
      ::AssignProcessToJobObject(sandbox, ::GetCurrentProcess());
  if (sandbox != nullptr) ::CloseHandle(sandbox);
  return configured && ::SetEvent(ready);
}

void TestWindowsLocalDpiOwnedCleanup() {
  using pokrov::service::StopWindowsLocalDpiChild;
  using pokrov::service::CloseWindowsLocalDpiDriver;
  std::vector<wchar_t> path(32768);
  const auto size = ::GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
  Expect(size > 0 && size < path.size(), "local DPI child executable was unavailable");
  if (size == 0 || size >= path.size()) return;
  for (const bool kill_on_close : {true, false}) {
    HANDLE job = ::CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = kill_on_close ? JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE : 0;
    const bool configured = job != nullptr && ::SetInformationJobObject(job,
        JobObjectExtendedLimitInformation, &limits, sizeof(limits));
    Expect(configured, "local DPI test Job was not configured");
    if (!configured) { if (job != nullptr) ::CloseHandle(job); return; }
    SECURITY_ATTRIBUTES security{sizeof(security), nullptr, TRUE};
    HANDLE ready = ::CreateEventW(&security, TRUE, FALSE, nullptr);
    Expect(ready != nullptr, "Zapret2 sandbox test event was unavailable");
    if (ready == nullptr) { ::CloseHandle(job); return; }
    std::wstring command = L"\"" + std::wstring(path.data(), size) +
        (kill_on_close ? L"\" --local-dpi-zapret2-test-child " +
            std::to_wstring(reinterpret_cast<std::uintptr_t>(ready)) : L"\" --local-dpi-test-child");
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION child{};
    const bool created = ::CreateProcessW(path.data(), command.data(), nullptr, nullptr, TRUE,
        CREATE_SUSPENDED | CREATE_NO_WINDOW, nullptr, nullptr, &startup, &child) != FALSE;
    Expect(created, "local DPI test child was not created");
    if (!created) { ::CloseHandle(ready); ::CloseHandle(job); return; }
    const bool assigned = ::AssignProcessToJobObject(job, child.hProcess) != FALSE;
    Expect(assigned, "local DPI test child was not assigned to its Job");
    if (!assigned) {
      ::TerminateProcess(child.hProcess, 1);
      ::CloseHandle(child.hThread);
      ::CloseHandle(child.hProcess);
      ::CloseHandle(ready);
      ::CloseHandle(job);
      return;
    }
    const auto resumed = ::ResumeThread(child.hThread);
    ::CloseHandle(child.hThread);
    Expect(resumed != static_cast<DWORD>(-1), "local DPI test child was not resumed");
    if (kill_on_close) {
      const auto signal = pokrov::service::WaitWindowsLocalDpiSignal(child.hProcess, ready,
          [] { return true; }, ::GetTickCount64() + 3000);
      Expect(signal == WAIT_OBJECT_0 + 1,
          "Zapret2 token drop and nested sandbox Job failed under the owned cleanup Job");
    }
    ::CloseHandle(ready);
    HANDLE witness = nullptr;
    const bool duplicated = ::DuplicateHandle(::GetCurrentProcess(), child.hProcess,
        ::GetCurrentProcess(), &witness, SYNCHRONIZE, FALSE, 0) != FALSE;
    Expect(duplicated, "local DPI test child exit witness was unavailable");
    HANDLE process = child.hProcess;
    const bool stopped = StopWindowsLocalDpiChild(job, process);
    Expect(job == nullptr && stopped == kill_on_close,
           "local DPI cleanup did not confirm the owned Job exit");
    if (kill_on_close) {
      Expect(process == nullptr && witness != nullptr && ::WaitForSingleObject(witness, 0) == WAIT_OBJECT_0,
             "local DPI cleanup reported success before its child exited");
    } else {
      Expect(process == child.hProcess && ::WaitForSingleObject(process, 0) == WAIT_TIMEOUT,
             "unconfirmed child cleanup forgot its retry handle");
    }
    if (process != nullptr) {
      ::TerminateProcess(process, 1);  // Only this test's child.
      ::WaitForSingleObject(process, 2000);
      Expect(StopWindowsLocalDpiChild(job, process) && process == nullptr,
             "local DPI cleanup could not retry its retained child");
    }
    if (witness != nullptr) ::CloseHandle(witness);
  }
  HANDLE guard = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  Expect(guard != nullptr, "local DPI cleanup test guard was unavailable");
  if (guard == nullptr) return;
  const auto captured_guard = guard;
  Expect(!CloseWindowsLocalDpiDriver(guard, RefuseDriverClose) && guard == captured_guard,
         "failed driver close forgot its captured guard");
  Expect(CloseWindowsLocalDpiDriver(guard, CloseTestDriverGuard) && guard == INVALID_HANDLE_VALUE,
         "driver close could not retry its retained guard");
}

bool Contains(const pokrov::service::RuntimeResult& result,
              const char* value) {
  return result.body.find(value) != std::string::npos;
}

class FakeCoreRuntime final : public pokrov::service::CoreRuntime {
 public:
  std::string Initialize(
      const pokrov::service::RuntimeDirectories& directories) override {
    ++initialize_calls;
    if (on_initialize) on_initialize();
    last_directories = directories;
    return initialize_error;
  }

  std::string SecureFile(const std::wstring& path) override {
    ++secure_calls;
    last_profile_path = path;
    return secure_error;
  }

  std::string Start(const std::wstring& config_path,
                    bool disable_memory_limit) override {
    ++start_calls;
    last_profile_path = config_path;
    last_disable_memory_limit = disable_memory_limit;
    if (on_start) on_start();
    return start_error;
  }

  std::string Stop() override {
    ++stop_calls;
    if (on_stop) on_stop();
    return stop_error;
  }

  pokrov::service::FirstOwnedDnsState FirstOwnedDnsObservation() const override {
    return first_owned_dns_state;
  }

  int SmartAccessProbeVersion() const override { return smart_probe_version; }
  std::string ProbeSmartAccess(const std::string& tag, bool periodic,
      const pokrov::service::CheckInterruption& interrupted) override {
    ++smart_probe_calls;
    smart_probe_tag = tag;
    smart_probe_periodic = periodic;
    if (interrupted && interrupted() != pokrov::service::OperationInterruption::kNone) return "core_egress_probe_unavailable";
    if (on_smart_probe) on_smart_probe();
    return smart_probe_error;
  }
  int SmartAccessRuntimeControlVersion() const override { return smart_control_version; }
  int WindowsLocalDpiRuntimeRetryVersion() const override { return retry_version; }
  std::string ReadLocalDpiAdmissionID(const std::string& tag) override {
    const auto found = retry_ids.find(tag);
    return found == retry_ids.end() ? "" : found->second;
  }
  std::string PrepareWindowsLocalDpiRetry(const std::string& ids) override {
    ++retry_calls;
    retry_request = ids;
    if (on_retry) on_retry();
    return retry_response;
  }
  int ConfigureSmartAccessRuntimeControl(const std::string&, const std::string&) override {
    ++smart_control_calls;
    return smart_control_result;
  }

  int initialize_calls = 0;
  int secure_calls = 0;
  int start_calls = 0;
  int stop_calls = 0;
  bool last_disable_memory_limit = false;
  pokrov::service::RuntimeDirectories last_directories;
  std::wstring last_profile_path;
  std::string initialize_error;
  std::string secure_error;
  std::string start_error;
  std::string stop_error;
  std::function<void()> on_initialize;
  std::function<void()> on_start;
  std::function<void()> on_stop;
  pokrov::service::FirstOwnedDnsState first_owned_dns_state =
      pokrov::service::FirstOwnedDnsState::kUnknown;
  int smart_probe_version = 0;
  int smart_probe_calls = 0;
  std::string smart_probe_tag;
  bool smart_probe_periodic = false;
  std::string smart_probe_error;
  std::function<void()> on_smart_probe;
  int smart_control_version = 0;
  int smart_control_result = 1;
  int smart_control_calls = 0;
  int retry_version = 1;
  int retry_calls = 0;
  std::map<std::string, std::string> retry_ids;
  std::string retry_request;
  std::string retry_response;
  std::function<void()> on_retry;
};

void TestWindowsLocalDpiRetryIDs() {
  using pokrov::service::RefreshWindowsLocalDpiRetryIDs;
  FakeCoreRuntime core;
  const std::string old_a(32, 'a'), old_b(32, 'b'), new_a(32, 'c'), new_b(32, 'd');
  core.retry_ids = {{"youtube", old_a}, {"discord", old_b}};
  std::vector<std::pair<std::string, std::string>> holders = {{"youtube", old_a}, {"discord", old_b}};
  core.retry_response = new_a + "," + new_b;
  core.on_retry = [&] { core.retry_ids = {{"youtube", new_a}, {"discord", new_b}}; };
  Expect(RefreshWindowsLocalDpiRetryIDs(core, holders, true, false) &&
         holders[0].second == new_a && holders[1].second == new_b &&
         core.retry_request == old_a + "," + old_b && core.retry_calls == 1 &&
         core.start_calls == 0 && core.stop_calls == 0,
         "runtime retry did not replace the exact holder batch without restarting Core");
  auto stale = std::vector<std::pair<std::string, std::string>>{{"youtube", old_a}, {"discord", old_b}};
  Expect(!RefreshWindowsLocalDpiRetryIDs(core, stale, true, false) && core.retry_calls == 1,
         "stale owner prepared a successor's holders");
  Expect(!RefreshWindowsLocalDpiRetryIDs(core, holders, true, true) && core.retry_calls == 1,
         "exhausted strategy pair attempted another Core retry");
}

class FakeEgressProbe final : public pokrov::service::RuntimeEgressProbe {
 public:
  std::string Verify(const pokrov::service::CheckInterruption& = {}, bool periodic = false,
                     std::uint64_t deadline_tick = 0,
                     pokrov::service::EgressProbeReserve reserve = pokrov::service::EgressProbeReserve::kStatic,
                     std::uint32_t io_timeout_ms = 3000) override {
    last_periodic = periodic;
    last_deadline_tick = deadline_tick;
    last_reserve = reserve;
    last_io_timeout_ms = io_timeout_ms;
    ++verify_calls;
    if (on_verify) on_verify();
    return verify_error;
  }
  std::optional<pokrov::service::EgressProbeObservation> LastObservation() const override {
    return observation;
  }

  int verify_calls = 0;
  std::string verify_error;
  std::function<void()> on_verify;
  std::optional<pokrov::service::EgressProbeObservation> observation;
  bool last_periodic = false;
  std::uint64_t last_deadline_tick = 0;
  std::uint32_t last_io_timeout_ms = 0;
  pokrov::service::EgressProbeReserve last_reserve = pokrov::service::EgressProbeReserve::kStatic;
};

class FakeTransitionGuard final : public pokrov::service::RuntimeTransitionGuard {
 public:
  std::string Start() override { armed = true; ++starts; return ""; }
  std::string Finish(const std::vector<std::string>&) override { armed = false; ++finishes; return ""; }
  std::string SetLlmnrBlock(bool enabled) override { llmnr_blocked = enabled; return ""; }
  std::string ExplicitOff() override { armed = false; llmnr_blocked = false; ++offs; return ""; }
  bool IsArmed() const override { return armed; }
  bool armed = false;
  bool llmnr_blocked = false;
  int starts = 0, finishes = 0, offs = 0;
};

class FakeRecovery final : public pokrov::service::RuntimeRecovery {
 public:
  bool RequiresRecovery() const override { return requires_recovery; }
  const char* StageName() const override { return "fake"; }

  std::string Begin() override {
    ++begin_calls;
    if (begin_error.empty()) {
      requires_recovery = true;
    }
    return begin_error;
  }

  std::string Record(pokrov::service::RecoveryStage stage) override {
    recorded.push_back(stage);
    if (on_record) on_record(stage);
    return fail_record && stage == fail_stage ? record_error : "";
  }

  std::string BeginRollback() override {
    ++begin_rollback_calls;
    return rollback_error;
  }

  std::string RestoreNetworkState() override {
    ++restore_network_calls;
    return restore_error;
  }

  std::string CompleteRollback() override {
    ++complete_rollback_calls;
    if (complete_error.empty()) {
      requires_recovery = false;
    }
    return complete_error;
  }

  bool requires_recovery = false;
  int begin_calls = 0;
  int begin_rollback_calls = 0;
  int restore_network_calls = 0;
  int complete_rollback_calls = 0;
  std::vector<pokrov::service::RecoveryStage> recorded;
  bool fail_record = false;
  pokrov::service::RecoveryStage fail_stage =
      pokrov::service::RecoveryStage::kCoreStarted;
  std::string begin_error;
  std::string record_error;
  std::string rollback_error;
  std::string restore_error;
  std::string complete_error;
  std::function<void(pokrov::service::RecoveryStage)> on_record;
};

class FakeServiceEvents final : public pokrov::service::ServiceEventSink {
 public:
  bool Record(pokrov::service::ServiceEvent event,
              pokrov::service::ServiceEventOutcome outcome) override {
    events.push_back({event, outcome});
    return true;
  }

  bool RecordSystemBoot(std::uint64_t) override { return true; }

  bool RecordIpcRequest(
      pokrov::service::Command,
      const pokrov::service::Identifier&) override {
    return true;
  }

  bool RecordIpcResponse(
      pokrov::service::Command, pokrov::service::Status,
      const pokrov::service::Identifier&) override {
    return true;
  }

  bool Has(pokrov::service::ServiceEvent event,
           pokrov::service::ServiceEventOutcome outcome) const {
    for (const auto& recorded : events) {
      if (recorded.event == event && recorded.outcome == outcome) {
        return true;
      }
    }
    return false;
  }

  struct RecordedEvent {
    pokrov::service::ServiceEvent event;
    pokrov::service::ServiceEventOutcome outcome;
  };
  std::vector<RecordedEvent> events;
};

class FakeNetworkState final : public pokrov::service::NetworkStateBackend {
 public:
  std::string Capture(std::string* snapshot) override {
    ++capture_calls;
    if (!capture_error.empty()) {
      return capture_error;
    }
    if (snapshot != nullptr) {
      *snapshot = captured_snapshot;
    }
    return "";
  }

  std::string Restore(const std::string& snapshot) override {
    ++restore_calls;
    restored_snapshot = snapshot;
    return restore_error;
  }

  int capture_calls = 0;
  int restore_calls = 0;
  std::string captured_snapshot = "POKROV_NETWORK_TEST_V1\nadapter=absent\n";
  std::string restored_snapshot;
  std::string capture_error;
  std::string restore_error;
};

std::wstring CreateTestRoot() {
  wchar_t temporary[MAX_PATH]{};
  wchar_t candidate[MAX_PATH]{};
  if (::GetTempPathW(MAX_PATH, temporary) == 0 ||
      ::GetTempFileNameW(temporary, L"pks", 0, candidate) == 0) {
    return L"";
  }
  ::DeleteFileW(candidate);
  return ::CreateDirectoryW(candidate, nullptr) ? candidate : L"";
}

void RemoveTestRoot(const std::wstring& root) {
  const auto path = [&root](const wchar_t* suffix) {
    return root + L"\\" + suffix;
  };
  ::DeleteFileW(path(L"working\\configs\\managed-profile.json").c_str());
  ::DeleteFileW(path(L"working\\configs\\managed-profile.pending").c_str());
  ::DeleteFileW(path(L"recovery-journal.v1").c_str());
  ::DeleteFileW(path(L"recovery-journal.pending").c_str());
  for (const wchar_t* slot : {L"profile-a", L"profile-b"}) {
    for (int index = 0; index < 8; ++index) {
      const auto asset = path(
          (std::wstring(L"working\\data\\rule-set\\") + slot +
           L"\\ruleset-" + std::to_wstring(index) + L".srs")
              .c_str());
      ::DeleteFileW((asset + L".pending").c_str());
      ::DeleteFileW(asset.c_str());
    }
    ::RemoveDirectoryW(
        path((std::wstring(L"working\\data\\rule-set\\") + slot).c_str())
            .c_str());
  }
  ::RemoveDirectoryW(path(L"working\\data\\rule-set").c_str());
  ::RemoveDirectoryW(path(L"working\\configs").c_str());
  ::RemoveDirectoryW(path(L"working\\data").c_str());
  ::RemoveDirectoryW(path(L"working").c_str());
  ::RemoveDirectoryW(path(L"temp").c_str());
  ::RemoveDirectoryW(path(L"data").c_str());
  ::RemoveDirectoryW(root.c_str());
}

std::string ReadTextFile(const std::wstring& path);

std::string StagedDigest(const pokrov::service::RuntimeHost& host) {
  const auto body = host.Snapshot().body;
  const std::string key = ";staged_profile_digest=";
  const auto start = body.find(key);
  if (start == std::string::npos) return std::string(64, 'a');
  const auto value = start + key.size();
  return body.substr(value, body.find(';', value) - value);
}

void TestBundledRuleSetsAreStagedInsideProtectedWorkingDirectory() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  Expect(!root.empty(), "bundle test runtime root was not created");
  if (root.empty()) {
    return;
  }

  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                   std::make_unique<FakeRecovery>(), root, false);
  Expect(host.Initialize().status == Status::kOk,
         "bundle test runtime initialization failed");
  const std::string profile =
      "{\"route\":{\"rule_set\":[{\"type\":\"local\","
      "\"format\":\"binary\",\"path\":\"data/rule-set/"
      "__POKROV_RULE_SET_SLOT__/ruleset-0.srs\"}]}}";
  const std::string first_bundle =
      "0\nPOKROV_PROFILE_BUNDLE_V1\n1\nruleset-0.srs\nAQID\n"
      "POKROV_PROFILE_JSON\n" +
      profile;
  const auto first = host.StageProfile(first_bundle);
  Expect(first.status == Status::kOk,
         "bounded rule-set bundle was rejected");
  const auto first_asset =
      root + L"\\working\\data\\rule-set\\profile-a\\ruleset-0.srs";
  const auto staged_profile =
      root + L"\\working\\configs\\managed-profile.json";
  Expect(ReadTextFile(first_asset) == std::string("\x01\x02\x03", 3),
         "bundled rule-set bytes were not written exactly");
  Expect(ReadTextFile(staged_profile).find("profile-a/ruleset-0.srs") !=
             std::string::npos &&
             ReadTextFile(staged_profile).find(
                 "__POKROV_RULE_SET_SLOT__") == std::string::npos,
         "staged profile did not bind the service-owned rule-set slot");
  Expect(core->secure_calls == 2,
         "bundle asset and profile were not both secured");

  const std::string second_bundle =
      "0\nPOKROV_PROFILE_BUNDLE_V1\n1\nruleset-0.srs\nBAUG\n"
      "POKROV_PROFILE_JSON\n" +
      profile;
  const auto second = host.StageProfile(second_bundle);
  const auto second_asset =
      root + L"\\working\\data\\rule-set\\profile-b\\ruleset-0.srs";
  Expect(second.status == Status::kOk &&
             ReadTextFile(second_asset) == std::string("\x04\x05\x06", 3),
         "second rule-set generation was not staged independently");
  Expect(::GetFileAttributesW(first_asset.c_str()) == INVALID_FILE_ATTRIBUTES,
         "superseded rule-set generation was retained");

  const auto before_rejection = ReadTextFile(staged_profile);
  const auto malformed = host.StageProfile(
      "0\nPOKROV_PROFILE_BUNDLE_V1\n1\nruleset-0.srs\nnot-base64\n"
      "POKROV_PROFILE_JSON\n{}");
  Expect(malformed.status == Status::kInvalid &&
             ReadTextFile(staged_profile) == before_rejection,
         "malformed bundle changed the active staged profile");

  Expect(host.InvalidateProfile().status == Status::kOk,
         "bundled profile invalidation failed");
  Expect(::GetFileAttributesW(second_asset.c_str()) == INVALID_FILE_ATTRIBUTES,
         "profile invalidation retained bundled rule-set bytes");
  RemoveTestRoot(root);
}

bool WriteTextFile(const std::wstring& path, const std::string& content) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                              CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return false;
  }
  DWORD written = 0;
  const bool success =
      ::WriteFile(file, content.data(), static_cast<DWORD>(content.size()),
                  &written, nullptr) != FALSE &&
      written == content.size() && ::FlushFileBuffers(file) != FALSE;
  ::CloseHandle(file);
  return success;
}

std::string ReadTextFile(const std::wstring& path) {
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
                              nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL,
                              nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return "";
  }
  LARGE_INTEGER size{};
  if (::GetFileSizeEx(file, &size) == FALSE || size.QuadPart <= 0 ||
      size.QuadPart > 4096) {
    ::CloseHandle(file);
    return "";
  }
  std::string content(static_cast<std::size_t>(size.QuadPart), '\0');
  DWORD read = 0;
  const bool success =
      ::ReadFile(file, content.data(), static_cast<DWORD>(content.size()),
                 &read, nullptr) != FALSE &&
      read == content.size();
  ::CloseHandle(file);
  return success ? content : "";
}

void TestFailedProfileSecurityPreservesPreviouslyStagedBytes() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "profile security test root was not created");
    return;
  }
  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  {
    RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                     std::make_unique<FakeRecovery>(), root, false);
    const std::string previous = "{\"route\":{\"final\":\"old-proxy\"}}";
    Expect(host.StageProfile("0\n" + previous).status == Status::kOk,
           "previous profile fixture was not staged");
    const auto path = root + L"\\working\\configs\\managed-profile.json";
    core->secure_error = "synthetic security failure";
    const auto failed = host.StageProfile("0\n{\"route\":{\"final\":\"new-proxy\"}}");
    Expect(failed.status == Status::kNotReady &&
               Contains(failed, "failure=profile_security_failed"),
           "profile security failure was not reported");
    Expect(ReadTextFile(path) == previous,
           "failed stage destroyed the previously staged profile");
    Expect(StagedDigest(host) == ProfileDigest("0\n" + previous),
           "failed stage changed acknowledged profile identity");
    Expect(core->start_calls == 0,
           "failed staging started a runtime");
  }
  RemoveTestRoot(root);
}

void TestProfileIdentityFollowsCommittedRuntime() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  Expect(!root.empty(), "identity test root was not created");
  if (root.empty()) return;
  {
    RuntimeHost host(std::make_unique<FakeCoreRuntime>(),
                     std::make_unique<FakeEgressProbe>(),
                     std::make_unique<FakeRecovery>(), root, false);
    const auto staged = host.StageProfile("0\n{}");
    const auto digest = ProfileDigest("0\n{}");
    Expect(staged.body.find(";staged_profile_digest=" + digest + ";") != std::string::npos,
           "staged snapshot has wrong profile identity");
    Expect(host.Connect(std::string(64, '0')).status == Status::kNotReady,
           "connect accepted another profile identity");
    const auto connected = host.Connect(StagedDigest(host));
    Expect(connected.body.find(";effective_profile_digest=" + digest + ";") != std::string::npos,
           "running proof has wrong effective profile identity");
    const auto stopped = host.Disconnect();
    Expect(Contains(stopped, ";effective_profile_digest=none;"),
           "stopped snapshot retains effective profile identity");
    Expect(host.StageProfile("1\n{}").status == Status::kOk,
           "replacement profile did not stage");
    const auto mismatch = host.Connect(digest);
    Expect(mismatch.status == Status::kNotReady &&
               Contains(mismatch, "failure=profile_identity_mismatch") &&
               Contains(mismatch, ";effective_profile_digest=none;"),
           "stale intent connected a replacement profile");
    Expect(host.Connect(ProfileDigest("1\n{}")).status == Status::kOk,
           "matching replacement identity failed to connect");
    host.Disconnect();
    host.InvalidateProfile();
    Expect(StagedDigest(host) == "none", "invalidation retained staged identity");
  }
  RemoveTestRoot(root);
}

void TestRuntimeLifecycle() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  Expect(!root.empty(), "test runtime root was not created");
  if (root.empty()) {
    return;
  }

  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  auto probe = std::make_unique<FakeEgressProbe>();
  auto* egress = probe.get();
  auto recovery = std::make_unique<FakeRecovery>();
  auto* transaction = recovery.get();
  FakeServiceEvents events;
  {
    RuntimeHost host(std::move(fake), std::move(probe), std::move(recovery),
                     root, false, &events);
    Expect(Contains(host.Snapshot(), "phase=artifact_ready"),
           "initial service phase was not artifact_ready");
    const auto initialized = host.Initialize();
    Expect(initialized.status == Status::kOk,
           "runtime initialization failed");
    Expect(Contains(initialized, "phase=initialized"),
           "runtime did not enter initialized phase");
    Expect(core->initialize_calls == 1,
           "core initialize was not called exactly once");

    const auto rejected = host.StageProfile("0\nnot-json");
    Expect(rejected.status == Status::kInvalid,
           "non-JSON profile was accepted");
    Expect(core->secure_calls == 0,
           "rejected profile reached secure-file boundary");

    const auto staged = host.StageProfile(
        "1\n{\"inbounds\":[{\"type\":\"tun\"}],\"route\":{\"final\":\"direct\"}}");
    Expect(staged.status == Status::kOk, "profile staging failed");
    Expect(Contains(staged, "phase=config_staged"),
           "runtime did not enter config_staged phase");
    Expect(core->secure_calls == 1,
           "staged profile was not secured exactly once");
    Expect(core->last_profile_path.find(L"managed-profile.pending") !=
               std::wstring::npos,
           "runtime used a caller-selected profile path");

    const auto connected = host.Connect(StagedDigest(host));
    Expect(connected.status == Status::kOk, "runtime connect failed");
    Expect(Contains(connected, "phase=running"),
           "runtime did not enter running phase");
    Expect(Contains(connected, "core_egress_validated=1"),
           "service did not retain authenticated egress proof");
    Expect(Contains(connected, "dns_ready=1"),
           "service did not derive DNS readiness from the egress proof");
    Expect(egress->verify_calls == 1,
           "authenticated egress probe was not called exactly once");
    Expect(!egress->last_periodic && egress->last_deadline_tick == 0,
           "startup was weakened into the lightweight periodic proof");
    Expect(core->start_calls == 1 && core->last_disable_memory_limit,
           "core start did not receive the staged bounded flag");
    Expect(transaction->begin_calls == 1 &&
               transaction->recorded.size() == 4,
           "runtime transaction did not persist every connect stage");

    egress->verify_error = "core_egress_dns_failed";
    egress->observation = EgressProbeObservation{EgressProbeStage::kDnsWait,
        EgressProbeOutcome::kTimeout, EgressErrorDomain::kNone, 0, 3000};
    const auto recheck_deadline = ::GetTickCount64() + 3000;
    const auto failed_recheck = host.RecheckEgress({}, recheck_deadline);
    Expect(egress->last_periodic && egress->last_deadline_tick == recheck_deadline,
           "runtime did not retain the exact periodic owner deadline");
    Expect(failed_recheck.status == Status::kNotReady &&
               Contains(failed_recheck, "core_egress_validated=0") &&
               Contains(failed_recheck, "failure=core_egress_dns_failed") &&
               Contains(failed_recheck, "egress_probe_outcome=timeout"),
           "failed egress recheck did not revoke its proof");
    Expect(host.CanRecheckEgress(),
           "failed egress recheck stopped future checks");
    bool cancelled = false;
    egress->verify_error = "core_egress_probe_failed";
    egress->on_verify = [&] {
      egress->observation = EgressProbeObservation{EgressProbeStage::kDnsWait,
          EgressProbeOutcome::kCancelled, EgressErrorDomain::kNone, 0, 12};
      cancelled = true;
    };
    const auto cancelled_recheck = host.RecheckEgress([&] {
      return cancelled ? OperationInterruption::kCancelled : OperationInterruption::kNone;
    });
    Expect(Contains(cancelled_recheck, "failure=core_egress_dns_failed") &&
               !Contains(cancelled_recheck, "egress_probe_stage=") &&
               Contains(host.Snapshot(), "failure=core_egress_dns_failed") &&
               !Contains(host.Snapshot(), "egress_probe_stage="),
           "cancelled recheck attached a new observation to the previous DNS failure");
    bool timed_out = false;
    egress->verify_error = "core_egress_probe_unavailable";
    egress->on_verify = [&] {
      egress->observation = EgressProbeObservation{EgressProbeStage::kProof,
          EgressProbeOutcome::kFailed, EgressErrorDomain::kHttpStatus, 503, 3000};
      timed_out = true;
    };
    const auto unavailable_recheck = host.RecheckEgress([&] {
      return timed_out ? OperationInterruption::kDeadlineExceeded : OperationInterruption::kNone;
    });
    Expect(unavailable_recheck.status == Status::kNotReady && host.CanRecheckEgress() &&
               Contains(unavailable_recheck, "failure=core_egress_probe_unavailable"),
           "the owner deadline replaced the observed responder failure");

    egress->on_verify = {};
    egress->observation.reset();
    egress->verify_error.clear();
    const auto recovered_recheck = host.RecheckEgress({});
    Expect(recovered_recheck.status == Status::kOk &&
               Contains(recovered_recheck, "core_egress_validated=1") &&
               Contains(recovered_recheck, "failure=none") &&
               egress->verify_calls == 5,
           "successful egress recheck did not restore proof");

    const auto disconnected = host.Disconnect();
    Expect(disconnected.status == Status::kOk,
           "runtime disconnect failed");
    Expect(core->stop_calls == 1, "core stop was not called exactly once");
    Expect(transaction->begin_rollback_calls == 1 &&
               transaction->restore_network_calls == 1 &&
               transaction->complete_rollback_calls == 1 &&
               !transaction->requires_recovery,
           "disconnect did not durably complete rollback");
    Expect(Contains(disconnected, "phase=config_staged"),
           "runtime did not retain the staged profile after stop");

    const auto repeated = host.Disconnect();
    Expect(repeated.status == Status::kOk && core->stop_calls == 1 &&
               transaction->restore_network_calls == 1,
           "repeated disconnect was not idempotent");

    const auto invalidated = host.InvalidateProfile();
    Expect(invalidated.status == Status::kOk,
           "profile invalidation failed");
    Expect(Contains(invalidated, "phase=initialized"),
           "profile invalidation did not return to initialized");
  }
  Expect(events.Has(ServiceEvent::kRuntimeNetworkSnapshot,
                    ServiceEventOutcome::kSucceeded) &&
             events.Has(ServiceEvent::kRuntimeAdapterApply,
                        ServiceEventOutcome::kSucceeded) &&
             events.Has(ServiceEvent::kRuntimeWintunStart,
                        ServiceEventOutcome::kSucceeded) &&
             events.Has(ServiceEvent::kRuntimeRouteApply,
                        ServiceEventOutcome::kSucceeded) &&
             events.Has(ServiceEvent::kRuntimeDnsApply,
                        ServiceEventOutcome::kSucceeded) &&
             events.Has(ServiceEvent::kRuntimeRollbackComplete,
                        ServiceEventOutcome::kSucceeded),
         "runtime lifecycle did not emit closed recovery breadcrumbs");
  RemoveTestRoot(root);
}

void TestCoreErrorsAreSanitized() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "error test root was not created");
    return;
  }
  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* observed = fake.get();
  fake->start_error = "raw provider secret must not cross IPC";
  RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                   std::make_unique<FakeRecovery>(), root, false);
  host.Initialize();
  host.StageProfile("0\n{}");
  const auto result = host.Connect(StagedDigest(host));
  Expect(result.status == Status::kNotReady,
         "core start failure did not fail closed");
  Expect(Contains(result, "failure=core_start_failed"),
         "core start failure category was not sanitized");
  Expect(!Contains(result, "provider secret"),
         "raw core error crossed the service boundary");
  observed->start_error = "profile_payload_invalid";
  const auto invalid = host.Connect(StagedDigest(host));
  Expect(invalid.status == Status::kNotReady && Contains(invalid, "failure=profile_payload_invalid"),
         "rejected settings were reported as a generic Core failure");
  RemoveTestRoot(root);
}

void TestKillSwitchAfterTunnelStart() {
  using namespace pokrov::service;
  for (const bool enabled : {true, false}) {
    const auto root = CreateTestRoot();
    {
      auto core = std::make_unique<FakeCoreRuntime>();
      auto* observed = core.get();
      auto probe = std::make_unique<FakeEgressProbe>();
      auto* health = probe.get();
      auto guard = std::make_unique<FakeTransitionGuard>();
      auto* protection = guard.get();
      auto recovery = std::make_unique<FakeRecovery>();
      auto* journal = recovery.get();
      RuntimeHost host(std::move(core), std::move(probe), std::move(recovery),
                       root, false, nullptr, std::move(guard));
      const std::string profile = enabled ? "0\n{}" : "0\n{\"_meta\":{\"kill_switch\":false}}";
      const auto digest = ProfileDigest(profile);
      Expect(host.StageProfile(profile).status == Status::kOk, "kill switch profile failed");
      journal->begin_error = "recovery_network_capture_failed";
      Expect(host.Connect(digest).status != Status::kOk && !protection->armed && observed->start_calls == 0,
             "failure before tunnel startup blocked internet");
      journal->begin_error.clear();
      observed->on_start = [&] { Expect(protection->armed, "route setup lacked temporary protection"); };
      health->verify_error = "core_egress_connect_failed";
      Expect(host.Connect(digest).status != Status::kOk && protection->armed == enabled,
             "first traffic failure violated kill switch choice");
      Expect(host.Disconnect().status == Status::kOk && !protection->armed, "stop retained a failed start");
      health->verify_error.clear();
      Expect(host.Connect(digest).status == Status::kOk, "could not retry after first failure");
      health->verify_error = "core_egress_connect_failed";
      const auto loss = host.RecheckEgress({});
      Expect(loss.status != Status::kOk && protection->armed == enabled &&
             Contains(loss, enabled ? "phase=running;" : "phase=config_staged;"),
             "periodic failure did not respect kill switch");
      Expect(host.Disconnect().status == Status::kOk && !protection->armed, "stop retained protection");
    }
    RemoveTestRoot(root);
  }
}

void TestOwnedDnsProtectsStartAndRetriesProof() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "owned DNS test root was not created");
    return;
  }
  const std::string dns = R"("dns":{"final":"pokrov-owned-dns","servers":[{"tag":"pokrov-owned-dns","type":"tls"}]})";
  Expect(UsesWindowsOwnedDns(R"({"dns":{"final":"pokrov-owned-dns","servers":[{"tag":"pokrov-owned-dns","type":"https"}]}})"),
         "VPN DoH must retain Windows DNS protection");
  const std::string body = "0\n{" + dns + "}";
  {
    auto core = std::make_unique<FakeCoreRuntime>();
    auto* runtime = core.get();
    auto guard = std::make_unique<FakeTransitionGuard>();
    auto* protection = guard.get();
    auto probe = std::make_unique<FakeEgressProbe>();
    auto* egress = probe.get();
    runtime->on_initialize = [&] {
      Expect(!protection->armed && !protection->llmnr_blocked,
             "preparing the owned DNS profile blocked ordinary traffic");
    };
    runtime->on_start = [&] {
      Expect(protection->armed && protection->llmnr_blocked,
             "owned DNS tunnel started before the network protection");
    };
    EgressProbeObservation timeout{};
    timeout.stage = EgressProbeStage::kDnsWait;
    timeout.outcome = EgressProbeOutcome::kTimeout;
    egress->on_verify = [&] {
      egress->verify_error = egress->verify_calls == 1 ? "core_egress_dns_failed" : "";
      egress->observation = egress->verify_calls == 1
          ? std::optional<EgressProbeObservation>(timeout) : std::nullopt;
    };
    RuntimeHost host(std::move(core), std::move(probe), std::make_unique<FakeRecovery>(),
                     root, false, nullptr, std::move(guard));
    const auto staged = host.StageProfile(body);
    Expect(staged.status == Status::kOk && !protection->armed &&
               Contains(staged, "failure=none;") && Contains(staged, "can_connect=1;"),
           "staging alone changed network protection");
    Expect(host.Connect(ProfileDigest(body)).status == Status::kOk &&
               runtime->start_calls == 1 && egress->verify_calls == 2 && protection->offs == 0 &&
               egress->last_reserve == EgressProbeReserve::kApi && protection->llmnr_blocked,
           "owned DNS proof timeout did not retry in the same protected tunnel");
    const auto initial_starts = protection->starts;
    EgressProbeObservation tls_timeout{EgressProbeStage::kTls,
        EgressProbeOutcome::kDeadline, EgressErrorDomain::kNone, 0, 3000};
    tls_timeout.dns_a_accepted = true;
    EgressProbeObservation response_timeout{EgressProbeStage::kResponse,
        EgressProbeOutcome::kDeadline, EgressErrorDomain::kNone, 0, 3000};
    response_timeout.http_local_is_tun = true;
    EgressProbeObservation bad_gateway{EgressProbeStage::kProof,
        EgressProbeOutcome::kFailed, EgressErrorDomain::kHttpStatus, 502, 210};
    bad_gateway.http_local_is_tun = true;
    const std::pair<EgressProbeObservation, const char*> transient_checks[] = {
        {tls_timeout, "core_egress_tls_timeout"},
        {timeout, "core_egress_dns_failed"},
        {response_timeout, "core_egress_response_timeout"},
        {bad_gateway, "core_egress_probe_unavailable"},
    };
    for (const auto& [observation, failure] : transient_checks) {
      const auto calls_before = egress->verify_calls;
      egress->on_verify = [&] {
        const bool first_check = egress->verify_calls == calls_before + 1;
        // A healthy but slow TLS handshake still times out if the confirmation
        // repeats the regular three-second budget across both probe targets.
        const bool slow_tls = observation.stage == EgressProbeStage::kTls &&
            egress->last_deadline_tick < ::GetTickCount64() + 5000;
        const bool check_failed = first_check || slow_tls;
        egress->verify_error = check_failed ? failure : "";
        egress->observation = check_failed
            ? std::optional<EgressProbeObservation>(observation) : std::nullopt;
      };
      const auto first_deadline = ::GetTickCount64() + 1;
      const auto retried = host.RecheckEgress({}, first_deadline);
      Expect(retried.status == Status::kOk && egress->verify_calls == calls_before + 2 &&
                 egress->last_deadline_tick > first_deadline && runtime->start_calls == 1 &&
                 protection->starts == initial_starts &&
                 Contains(retried, "core_egress_validated=1;dns_ready=1"),
             "a single periodic probe failure interrupted the healthy owned-DNS tunnel");
    }
    egress->on_verify = {};
    const auto calls_before = egress->verify_calls;
    egress->verify_error = "core_egress_tls_timeout";
    egress->observation = tls_timeout;
    const auto failed = host.RecheckEgress({}, ::GetTickCount64() + host.EgressCheckBudgetMs());
    Expect(failed.status == Status::kNotReady && egress->verify_calls == calls_before + 2 &&
               protection->armed && protection->starts == initial_starts + 1 &&
               Contains(failed, "core_egress_validated=0;dns_ready=0"),
           "consecutive TLS timeouts did not retain protection for recovery");
    host.Disconnect();
    for (const auto* helper : {
        R"("endpoints":[{"type":"warp","tag":"pokrov-warp"}])",
        R"("outbounds":[{"type":"psiphon","tag":"pokrov-warp"}])"}) {
      Expect(host.StageProfile("0\n{" + dns + "," + helper + "}").status == Status::kOk &&
                 !protection->armed && !protection->llmnr_blocked,
             "owned DNS staging changed a connection helper's startup");
    }
  }
  RemoveTestRoot(root);
}

void TestConnectionHelperWaitsForFullTunProof() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  auto probe = std::make_unique<FakeEgressProbe>();
  auto* egress = probe.get();
  egress->verify_error = "core_egress_dns_failed";
  egress->observation = EgressProbeObservation{EgressProbeStage::kDnsWait,
      EgressProbeOutcome::kTimeout, EgressErrorDomain::kNone, 0, 3000};
  egress->on_verify = [&] {
    if (egress->verify_calls == 2) {
      egress->verify_error.clear();
      egress->observation.reset();
    }
  };
  {
    RuntimeHost host(std::make_unique<FakeCoreRuntime>(), std::move(probe),
                     std::make_unique<FakeRecovery>(), root, false);
    host.Initialize();
    host.StageProfile(R"(0
{"outbounds":[{"type":"vless","tag":"proxy","detour":"helper"},{"type":"psiphon","tag":"helper"}],"route":{"final":"proxy"}})");
    const auto connected = host.Connect(StagedDigest(host));
    Expect(connected.status == Status::kOk && egress->verify_calls == 2 &&
               Contains(connected, "core_egress_validated=1;dns_ready=1") && !egress->last_periodic,
           "cold helper did not wait for the full TUN proof");
    Expect(egress->last_io_timeout_ms == 15000 && host.EgressCheckBudgetMs() == 15000,
           "Psiphon startup and periodic checks kept the direct-path timeout");
    const auto periodic = host.RecheckEgress({}, ::GetTickCount64() + host.EgressCheckBudgetMs());
    Expect(periodic.status == Status::kOk && egress->last_periodic &&
               egress->last_io_timeout_ms == 15000,
           "Psiphon periodic check lost its carrier timeout");
  }
  RemoveTestRoot(root);
}

void TestSlipstreamPeriodicEgressBudget() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  auto probe = std::make_unique<FakeEgressProbe>();
  auto* egress = probe.get();
  egress->on_verify = [&] {
    egress->verify_error = egress->last_periodic && egress->last_io_timeout_ms < 4000
        ? "core_egress_tls_timeout" : "";
  };
  {
    RuntimeHost host(std::make_unique<FakeCoreRuntime>(), std::move(probe),
                     std::make_unique<FakeRecovery>(), root, false);
    host.Initialize();
    host.StageProfile(R"(0
{"outbounds":[{"type":"vless","tag":"proxy","detour":"helper"},{"type":"slipstream","tag":"helper"}],"route":{"final":"proxy"}})");
    Expect(host.Connect(StagedDigest(host)).status == Status::kOk,
           "Slipstream startup did not establish its TUN proof");
    const auto periodic = host.RecheckEgress({}, ::GetTickCount64() + host.EgressCheckBudgetMs());
    Expect(periodic.status == Status::kOk && egress->last_periodic &&
               Contains(periodic, "core_egress_validated=1;dns_ready=1"),
           "Slipstream periodic proof rejected a working slower DNS path");
  }
  RemoveTestRoot(root);
}

void TestBitrixPeriodicEgressTargets() {
  using namespace pokrov::service;
  const std::string profile = R"({"outbounds":[{"type":"hysteria2","tag":"pokrov-bitrix"}],"route":{"final":"pokrov-bitrix"}})";
  EgressProbeReserve reserve = EgressProbeReserve::kStatic;
  const std::string room = R"({"outbounds":[{"type":"vless","pokrov_room":{"provider":"ktalk"}}]})";
  Expect(WindowsConnectionHelperIoTimeoutMs(room) == 15000 &&
             WindowsConnectionHelperStartupBudgetMs(room) == 60000,
         "A paired VLESS call needs time to join before the first protected check");
  Expect(WindowsConnectionHelperIoTimeoutMs(profile) == 15000,
         "Bitrix periodic proof must allow the relay budget");
  Expect(!ReadWindowsSmartAccessProbeTarget(profile, false, &reserve) &&
             reserve == EgressProbeReserve::kBitrixOrigin,
         "Bitrix periodic proof must use the reachable API origin");
}

void TestEgressFailureStopsCoreAndIsSanitized() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "egress test root was not created");
    return;
  }
  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  auto probe = std::make_unique<FakeEgressProbe>();
  auto* egress = probe.get();
  probe->verify_error =
      "raw DNS and provider response must not cross IPC";
  probe->observation = EgressProbeObservation{EgressProbeStage::kDnsWait,
      EgressProbeOutcome::kTimeout, EgressErrorDomain::kNone, 0, 3000};
  probe->on_verify = [&] { core->first_owned_dns_state = FirstOwnedDnsState::kReplyWritten; };
  core->on_stop = [&] { core->first_owned_dns_state = FirstOwnedDnsState::kReplyFailed; };
  RuntimeHost host(std::move(fake), std::move(probe),
                   std::make_unique<FakeRecovery>(), root, false);
  host.Initialize();
  host.StageProfile("0\n{}");

  const auto result = host.Connect(StagedDigest(host));

  Expect(result.status == Status::kNotReady,
         "failed authenticated egress probe did not fail closed");
  Expect(core->start_calls == 1 && core->stop_calls == 1,
         "failed egress proof did not stop the started Core runtime");
  Expect(Contains(result, "phase=config_staged"),
         "failed egress proof left the runtime in a running phase");
  Expect(Contains(result, "core_egress_validated=0;dns_ready=0"),
         "failed egress proof exposed a green runtime signal");
  Expect(Contains(result, "failure=core_egress_probe_failed"),
         "egress failure category was not sanitized");
  Expect(!Contains(result, "provider response"),
         "raw egress probe error crossed the service boundary");
  Expect(Contains(result, "egress_probe_outcome=timeout") &&
             Contains(result, "first_owned_dns_state=reply_written") &&
             Contains(host.Snapshot(), "first_owned_dns_state=reply_written") &&
             core->first_owned_dns_state == FirstOwnedDnsState::kReplyFailed,
         "first owned reply was replaced by final native failure or rollback DNS work");
  egress->on_verify = {};
  core->on_start = [&] {
    core->first_owned_dns_state = FirstOwnedDnsState::kUnknown;
    Expect(!Contains(host.Snapshot(), "first_owned_dns_state="),
           "new Connect exposed a previous frozen DNS tuple");
  };
  const auto next_failure = host.Connect(StagedDigest(host));
  Expect(Contains(next_failure, "first_owned_dns_state=unknown"),
         "new Core attempt reused a previous first owned DNS state");
  auto classified_core = std::make_unique<FakeCoreRuntime>();
  auto classified_probe = std::make_unique<FakeEgressProbe>();
  classified_probe->verify_error = "core_egress_response_timeout";
  RuntimeHost classified(std::move(classified_core), std::move(classified_probe),
                         std::make_unique<FakeRecovery>(), root, false);
  classified.Initialize();
  classified.StageProfile("0\n{}");
  const auto observed = classified.Connect(StagedDigest(classified));
  Expect(Contains(observed, "failure=core_egress_response_timeout") &&
             Contains(observed, "core_egress_validated=0;dns_ready=0"),
         "service discarded the observed egress failure after rollback");
  const std::string smart_profile = R"({"inbounds":[{"type":"tun"}],"outbounds":[
    {"type":"direct","tag":"direct"},
    {"type":"pokrov-smart-access","tag":"pokrov-smart-access-00000000000000000000000000000000","lease_id":"00000000000000000000000000000000",
     "domains":[{"name":"service.example","match":"exact"}],"relay_addresses":["203.0.113.1"]}],
    "route":{"final":"direct","rules":[{"domain":["service.example"],"network":"tcp","port":[443],"ip_version":4,"action":"route",
     "outbound":"pokrov-smart-access-00000000000000000000000000000000","pokrov_catalog_window":{
       "issued_at":"2026-10-05T10:00:00Z","expires_at":"2099-01-01T00:00:00Z","service_id":"owned-service",
       "lease_id":"00000000000000000000000000000000","lease_group":["00000000000000000000000000000000"]}}]},
    "dns":{"servers":[{"tag":"pokrov-smart-access-dns-00000000000000000000000000000000","address":"https://resolver.example/dns-query","detour":"direct"}],
     "rules":[{"domain":["service.example"],"query_type":["A","AAAA","HTTPS","SVCB"],"action":"route","server":"pokrov-smart-access-dns-00000000000000000000000000000000",
      "disable_cache":true,"rewrite_ttl":0,"pokrov_catalog_window":{
       "issued_at":"2026-10-05T10:00:00Z","expires_at":"2099-01-01T00:00:00Z","service_id":"owned-service",
       "lease_id":"00000000000000000000000000000000","lease_group":["00000000000000000000000000000000"]}}]}})";
  const auto smart_target = ReadWindowsSmartAccessProbeTarget(smart_profile);
  Expect(smart_target && *smart_target == "pokrov-smart-access-00000000000000000000000000000000",
         "bound service graph did not select its Smart anchor");
  auto ipv4_dns = smart_profile;
  ipv4_dns.insert(ipv4_dns.find("\"rewrite_ttl\""), "\"strategy\":\"ipv4_only\",");
  Expect(ReadWindowsSmartAccessProbeTarget(ipv4_dns) == smart_target,
         "IPv4-scoped DNS did not preserve its Smart anchor");
  ipv4_dns.replace(ipv4_dns.find("ipv4_only"), std::string("ipv4_only").size(), "ipv6_only");
  const auto wrong_family_target = ReadWindowsSmartAccessProbeTarget(ipv4_dns);
  Expect(wrong_family_target && wrong_family_target->empty(),
         "incompatible DNS family acquired IPv4 SmartAccess authority");
  auto unsupported_dns = smart_profile;
  const std::string query_types = "\"query_type\":[\"A\",\"AAAA\",\"HTTPS\",\"SVCB\"]";
  unsupported_dns.replace(unsupported_dns.find(query_types), query_types.size(),
      "\"query_type\":[\"A\",\"AAAA\",\"HTTPS\",\"SVCB\",\"TXT\"]");
  const auto unsupported_dns_target = ReadWindowsSmartAccessProbeTarget(unsupported_dns);
  Expect(unsupported_dns_target && unsupported_dns_target->empty(),
         "unsupported DNS types acquired SmartAccess authority");
  auto smart_core = std::make_unique<FakeCoreRuntime>();
  auto* selected_core = smart_core.get();
  selected_core->smart_probe_version = 1;
  auto smart_api = std::make_unique<FakeEgressProbe>();
  auto* unrelated_api = smart_api.get();
  RuntimeHost smart(std::move(smart_core), std::move(smart_api), std::make_unique<FakeRecovery>(), root, false);
  smart.Initialize(); smart.StageProfile("0\n" + smart_profile);
  const auto smart_connected = smart.Connect(StagedDigest(smart));
  Expect(smart_connected.status == Status::kOk && Contains(smart_connected, "core_egress_validated=1") &&
         selected_core->smart_probe_calls == 1 && !selected_core->smart_probe_periodic &&
         selected_core->smart_probe_tag == "pokrov-smart-access-00000000000000000000000000000000" && unrelated_api->verify_calls == 0,
         "local Smart readiness used Direct API health instead of its captured service");
  selected_core->smart_probe_error = "core_egress_tls_failed";
  const auto smart_failed = smart.RecheckEgress({});
  Expect(Contains(smart_failed, "core_egress_validated=0") && Contains(smart_failed, "failure=core_egress_tls_failed") &&
         selected_core->smart_probe_calls == 2 && selected_core->smart_probe_periodic && unrelated_api->verify_calls == 0,
         "periodic Smart failure fell back to healthy Direct API egress");
  selected_core->smart_probe_error = "core_smart_access_lease_expired";
  const auto smart_expired = smart.RecheckEgress({});
  Expect(Contains(smart_expired, "core_egress_validated=0") &&
         Contains(smart_expired, "failure=core_smart_access_lease_expired") &&
         selected_core->smart_probe_calls == 3 && unrelated_api->verify_calls == 0,
         "expired Smart admission lost its closed outcome or used Direct API proof");
  smart.Disconnect();
  auto old_core = std::make_unique<FakeCoreRuntime>();
  auto old_api = std::make_unique<FakeEgressProbe>();
  auto* old_api_calls = old_api.get();
  RuntimeHost old(std::move(old_core), std::move(old_api), std::make_unique<FakeRecovery>(), root, false);
  old.Initialize(); old.StageProfile("0\n" + smart_profile);
  const auto unsupported = old.Connect(StagedDigest(old));
  Expect(Contains(unsupported, "failure=core_egress_probe_unavailable") &&
         Contains(unsupported, "core_egress_validated=0") && old_api_calls->verify_calls == 0,
         "old Core proved local Smart readiness through Direct API health");
  auto unused = smart_profile;
  const auto route_domain = unused.find("\"domain\":[\"service.example\"]");
  unused.replace(route_domain, std::string("\"domain\":[\"service.example\"]").size(), "\"domain\":[\"other.example\"]");
  const auto unused_target = ReadWindowsSmartAccessProbeTarget(unused);
  Expect(unused_target && unused_target->empty(), "an unused anchor became Smart proof");
  auto mixed = smart_profile;
  mixed.insert(mixed.find("\"outbounds\":[") + std::string("\"outbounds\":[").size(), "{\"type\":\"vless\",\"tag\":\"vpn\"},");
  mixed.insert(mixed.find("\"rules\":[") + std::string("\"rules\":[").size(),
      "{\"domain\":[\"api.pokrov.space\"],\"network\":\"tcp\",\"port\":[443],\"action\":\"route\",\"outbound\":\"vpn\"},");
  const auto dns_start = mixed.find("\"dns\":");
  mixed.insert(mixed.find("\"servers\":[", dns_start) + std::string("\"servers\":[").size(), "{\"tag\":\"dns-vpn\",\"detour\":\"vpn\"},");
  mixed.insert(mixed.find("\"rules\":[", dns_start) + std::string("\"rules\":[").size(),
      "{\"domain\":[\"api.pokrov.space\"],\"action\":\"route\",\"server\":\"dns-vpn\",\"disable_cache\":true,\"rewrite_ttl\":0},");
  EgressProbeReserve reserve = EgressProbeReserve::kStatic;
  Expect(!ReadWindowsSmartAccessProbeTarget(mixed, false, &reserve) && reserve == EgressProbeReserve::kNone,
         "legacy single-origin Selective acquired an unprotected reserve");
  Expect(ReadWindowsSmartAccessProbeTarget(mixed, true) == smart_target,
         "explicit QA did not select the service behind the valid mixed VPN boundary");
  const std::string single_api_domain = "\"domain\":[\"api.pokrov.space\"]";
  const std::string paired_api_domains = "\"domain\":[\"api.pokrov.space\",\"app.pokrov.space\"]";
  for (std::size_t offset = 0; (offset = mixed.find(single_api_domain, offset)) != std::string::npos;) {
    mixed.replace(offset, single_api_domain.size(), paired_api_domains);
    offset += paired_api_domains.size();
  }
  // Older selective profiles protect both API origins in their matching
  // TCP/443 and DNS rules. Ordinary VPN proof must still run before QA proof.
  Expect(!ReadWindowsSmartAccessProbeTarget(mixed, false, &reserve) && reserve == EgressProbeReserve::kApi,
         "current paired API origins lost ordinary protected VPN verification");
  Expect(ReadWindowsSmartAccessProbeTarget(mixed, true) == smart_target,
         "current paired API origins rejected the explicit QA service target");
  const std::string ordinary_selective = R"({"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"vpn"}],
    "route":{"final":"direct","rules":[{"domain":["api.pokrov.space","app.pokrov.space"],"network":"tcp","port":[443],"action":"route","outbound":"vpn"}]},
    "dns":{"servers":[{"tag":"dns-vpn","detour":"vpn"}],"rules":[{"domain":["api.pokrov.space","app.pokrov.space"],"action":"route","server":"dns-vpn","disable_cache":true,"rewrite_ttl":0}]}})";
  Expect(!ReadWindowsSmartAccessProbeTarget(ordinary_selective, false, &reserve) && reserve == EgressProbeReserve::kApi,
         "Selective without SmartDNS lost the paired API reserve binding");
  const std::string pinned_domains = R"("domain":["api.pokrov.space","app.pokrov.space","birch.portal-privacy.online","sequoia.portal-privacy.online"])";
  auto selective_quorum = ordinary_selective;
  selective_quorum.replace(selective_quorum.find(paired_api_domains), paired_api_domains.size(), pinned_domains);
  Expect(ReadWindowsSmartAccessProbeTarget(selective_quorum, false, &reserve) == std::optional<std::string>{""},
         "selective quorum accepted a missing DNS pin");
  selective_quorum.replace(selective_quorum.find(paired_api_domains), paired_api_domains.size(), pinned_domains);
  Expect(!ReadWindowsSmartAccessProbeTarget(selective_quorum, false, &reserve) && reserve == EgressProbeReserve::kQuorum,
         "selective quorum rejected matching VPN and DNS pins");
  auto full_vpn = ordinary_selective;
  full_vpn.replace(full_vpn.find("\"final\":\"direct\""), std::string("\"final\":\"direct\"").size(), "\"final\":\"vpn\"");
  Expect(!ReadWindowsSmartAccessProbeTarget(full_vpn, false, &reserve) && reserve == EgressProbeReserve::kQuorum,
         "Full VPN lost its API-independent static reserve");
  const std::string app_scoped = R"({"outbounds":[{"type":"selector","tag":"vpn"},{"type":"direct","tag":"direct"}],
    "route":{"final":"vpn","rules":[{"domain":["api.pokrov.space"],"network":"tcp","port":[443],"process_name":["pokrov_service.exe"],"action":"route","outbound":"vpn"},
      {"process_name":["pokrov_service.exe"],"action":"route","outbound":"direct"}]},
    "dns":{"final":"dns-vpn","servers":[{"tag":"dns-vpn","detour":"vpn"}]}})";
  Expect(!ReadWindowsSmartAccessProbeTarget(app_scoped, false, &reserve) && reserve == EgressProbeReserve::kNone,
         "process-scoped API-only proof acquired an unprotected service reserve");
  auto unprotected_selective = ordinary_selective;
  unprotected_selective.replace(unprotected_selective.find("\"detour\":\"vpn\""), std::string("\"detour\":\"vpn\"").size(), "\"detour\":\"direct\"");
  const auto rejected_selective = ReadWindowsSmartAccessProbeTarget(unprotected_selective, false, &reserve);
  Expect(rejected_selective && rejected_selective->empty() && reserve == EgressProbeReserve::kNone,
         "Direct DNS authorized an ordinary Selective reserve");
  auto qa_core = std::make_unique<FakeCoreRuntime>();
  auto* qa_native = qa_core.get();
  qa_native->smart_probe_version = 1;
  qa_native->smart_control_version = 1;
  auto qa_api = std::make_unique<FakeEgressProbe>();
  auto* qa_vpn = qa_api.get();
  RuntimeHost qa(std::move(qa_core), std::move(qa_api), std::make_unique<FakeRecovery>(), root, false);
  qa.Initialize(); qa.StageProfile("0\n" + mixed);
  const auto qa_digest = StagedDigest(qa);
  Expect(qa.Connect(qa_digest).status == Status::kOk && qa_vpn->verify_calls == 1 && qa_vpn->last_reserve == EgressProbeReserve::kApi &&
         qa_native->smart_probe_calls == 0 && Contains(qa.Snapshot(), "core_egress_validated=1"),
         "mixed QA Connect replaced ordinary protected VPN verification");
  const std::string qa_config = "{\"schema_version\":\"pokrov-smart-access-runtime-worker-v1\",\"profile_digest\":\"" + qa_digest +
      "\",\"catalog_sha256\":\"" + std::string(64, 'a') + "\",\"platform\":\"windows\",\"audience\":\"production\"," +
      "\"api_base_url\":\"https://api.example\",\"dns_resolver\":\"dns-direct\",\"capability\":\"saqa1.synthetic." +
      std::string(64, 'b') + "\",\"issued_at\":\"2026-10-05T10:00:00Z\",\"expires_at\":\"2099-01-01T00:00:00Z\"," +
      "\"lease_keys_by_id\":{\"synthetic\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\"}}";
  const auto qa_body = qa_digest + "|" + qa_config;
  auto public_config = qa_config;
  public_config.replace(public_config.find("saqa1."), 6, "pkr_src1.");
  bool qa_current = true;
  const CheckInterruption qa_owner = [&] {
    return qa_current ? OperationInterruption::kNone : OperationInterruption::kCancelled;
  };
  Expect(qa.ConfigureSmartAccessRuntimeControl(qa_digest + "|" + public_config, false, qa_owner).status == Status::kOk &&
         qa_native->smart_probe_calls == 0, "ordinary control unexpectedly initiated QA service proof");
  const auto admitted = qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner);
  Expect(admitted.status == Status::kOk && admitted.body == "configured=1" && qa_native->smart_probe_calls == 1 &&
         qa_native->smart_probe_periodic && qa_native->smart_probe_tag == *smart_target &&
         Contains(qa.Snapshot(), "core_egress_validated=1"), "QA configure did not admit one scoped service probe after VPN proof");
  Expect(qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner).status == Status::kOk &&
         qa_native->smart_probe_calls == 1, "foreground QA control repeated the first admission probe");
  qa.Disconnect(); qa.StageProfile("0\n" + mixed); qa.Connect(StagedDigest(qa));
  qa_native->smart_probe_error = "core_egress_tls_failed";
  const auto failed_qa = qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner);
  qa_native->smart_probe_error.clear();
  const auto repeated_failure = qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner);
  Expect(failed_qa.status == Status::kNotReady && failed_qa.body == "core_egress_tls_failed" &&
         repeated_failure.status == failed_qa.status && repeated_failure.body == failed_qa.body &&
         qa_native->smart_probe_calls == 2 && Contains(qa.Snapshot(), "core_egress_validated=1"),
         "failed QA admission lost its typed outcome, revived proof, or cleared ordinary VPN health");
  qa.Disconnect(); qa.StageProfile("0\n" + mixed); qa.Connect(StagedDigest(qa));
  qa_native->on_smart_probe = [&] { qa_current = false; };
  const auto stale_qa = qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner);
  qa_current = true;
  qa_native->on_smart_probe = {};
  const auto repeated_stale = qa.ConfigureSmartAccessRuntimeControl(qa_body, false, qa_owner);
  Expect(stale_qa.status == Status::kNotReady && stale_qa.body == "operation_cancelled" &&
         repeated_stale.body == stale_qa.body && qa_native->smart_probe_calls == 3 &&
         Contains(qa.Snapshot(), "core_egress_validated=1"), "a stale captured QA owner received an ACK or revived its probe");
  qa.Disconnect();
  const auto invalid_scope = [&](std::string candidate) {
    const auto normal = ReadWindowsSmartAccessProbeTarget(candidate);
    const auto explicit_qa = ReadWindowsSmartAccessProbeTarget(candidate, true);
    return normal && normal->empty() && explicit_qa && explicit_qa->empty();
  };
  for (const auto* domains : {
      "\"domain\":[\"api.pokrov.space\",\"app.pokrov.space\",\"other.example\"]",
      "\"domain\":[\"api.pokrov.space\",\"app.pokrov.space\",\"api.pokrov.space\"]",
      "\"domain_suffix\":[\"api.pokrov.space\",\"app.pokrov.space\"]",
      "\"domain\":[\"app.pokrov.space\"]"}) {
    auto invalid = mixed;
    for (std::size_t offset = 0; (offset = invalid.find(paired_api_domains, offset)) != std::string::npos;) {
      invalid.replace(offset, paired_api_domains.size(), domains);
      offset += std::string(domains).size();
    }
    Expect(invalid_scope(invalid), "expanded, duplicate, suffix or incomplete API scope became proof");
  }
  auto mismatched_dns = mixed;
  mismatched_dns.replace(mismatched_dns.rfind(paired_api_domains), paired_api_domains.size(), single_api_domain);
  Expect(invalid_scope(mismatched_dns), "different TCP and DNS API scopes became proof");
  auto direct_dns = mixed;
  const std::string protected_dns = "\"tag\":\"dns-vpn\",\"detour\":\"vpn\"";
  direct_dns.replace(direct_dns.find(protected_dns), protected_dns.size(),
      "\"tag\":\"dns-vpn\",\"detour\":\"direct\"");
  Expect(invalid_scope(direct_dns), "Direct API DNS bypassed the protected VPN boundary");
  mixed.replace(mixed.find("\"port\":[443]"), std::string("\"port\":[443]").size(), "\"port\":[80]");
  const auto invalid_boundary = ReadWindowsSmartAccessProbeTarget(mixed);
  const auto invalid_qa_boundary = ReadWindowsSmartAccessProbeTarget(mixed, true);
  Expect(invalid_boundary && invalid_boundary->empty() && invalid_qa_boundary && invalid_qa_boundary->empty(),
         "partial owned VPN boundary silently became Smart proof");
  auto malformed_core = std::make_unique<FakeCoreRuntime>();
  auto* malformed_native = malformed_core.get();
  malformed_native->smart_probe_version = 1;
  auto malformed_api = std::make_unique<FakeEgressProbe>();
  auto* malformed_api_calls = malformed_api.get();
  RuntimeHost malformed(std::move(malformed_core), std::move(malformed_api),
                        std::make_unique<FakeRecovery>(), root, false);
  malformed.Initialize();
  Expect(malformed.StageProfile("0\n" + mixed).status == Status::kOk,
         "malformed boundary fixture did not reach the egress gate");
  const auto rejected_boundary = malformed.Connect(StagedDigest(malformed));
  Expect(Contains(rejected_boundary, "failure=profile_payload_invalid") &&
         Contains(rejected_boundary, "running=0;core_egress_validated=0;dns_ready=0") &&
         malformed_native->smart_probe_calls == 0 && malformed_api_calls->verify_calls == 0,
         "malformed protected boundary lost its exact rejection or reached a probe");
  RemoveTestRoot(root);
}

void TestDirectReadinessOverrideRequiresSelectedVpn() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "Direct readiness override test root was not created");
    return;
  }
  auto core = std::make_unique<FakeCoreRuntime>();
  auto* native = core.get();
  native->smart_probe_version = 1;
  native->smart_probe_error = "core_egress_connect_failed";
  auto probe = std::make_unique<FakeEgressProbe>();
  auto* tun = probe.get();
  RuntimeHost host(std::move(core), std::move(probe), std::make_unique<FakeRecovery>(), root, false);
  const std::string profile = R"({"outbounds":[{"type":"selector","tag":"selected-vpn"},
    {"type":"direct","tag":"user-direct"}],"route":{"final":"selected-vpn","rules":[)";
  const std::string api_direct = R"({"domain_suffix":["api.pokrov.space"],"outbound":"user-direct"})";
  const std::string reserve_direct = R"({"domain_suffix":["birch.portal-privacy.online"],"outbound":"user-direct"})";
  const auto app_pin = [](const std::string& domains) {
    return R"({"domain":)" + domains + R"(,"network":"tcp","port":[443],
      "process_name":["pokrov_service.exe"],"action":"route","outbound":"selected-vpn"})";
  };
  const auto paired_pin = app_pin(R"(["api.pokrov.space","birch.portal-privacy.online"])");
  const auto legacy_pin = app_pin(R"(["api.pokrov.space"])");
  const auto expect_app_scope = [&](const std::string& rules, EgressProbeReserve expected_reserve,
                                    const std::string& expected_tag, const char* message) {
    EgressProbeReserve reserve = EgressProbeReserve::kStatic;
    std::string selected_tag;
    const auto target = ReadWindowsSmartAccessProbeTarget(profile + rules + "]}}", false, &reserve, &selected_tag);
    Expect(!target && reserve == expected_reserve && selected_tag == expected_tag, message);
  };
  const auto triple_pin = app_pin(R"(["api.pokrov.space","birch.portal-privacy.online","sequoia.portal-privacy.online"])");
  const std::string third_direct = R"({"domain_suffix":["sequoia.portal-privacy.online"],"outbound":"user-direct"})";
  expect_app_scope(triple_pin + "," + third_direct, EgressProbeReserve::kQuorum, "",
                   "three protected hosts did not enable the majority check");
  expect_app_scope(third_direct + "," + triple_pin, EgressProbeReserve::kQuorum, "selected-vpn",
                   "a Direct override on the third host bypassed selected route proof");
  expect_app_scope(paired_pin + "," + api_direct + "," + reserve_direct, EgressProbeReserve::kStatic, "",
                   "earlier app-scope pin of both hosts still required a supplemental probe");
  expect_app_scope(legacy_pin + "," + api_direct + "," + reserve_direct, EgressProbeReserve::kNone, "",
                   "legacy app-scope pin checked an unused reserve");
  expect_app_scope(api_direct + "," + paired_pin, EgressProbeReserve::kStatic, "selected-vpn",
                   "later app-scope pin masked an earlier Direct override");

  Expect(host.Initialize().status == Status::kOk &&
             host.StageProfile("0\n" + profile + "]}}").status == Status::kOk,
         "Global profile did not stage");
  Expect(host.Connect(StagedDigest(host)).status == Status::kOk &&
             tun->verify_calls == 1 && native->smart_probe_calls == 0,
         "Global profile without an override changed its TUN-only proof");
  host.Disconnect();

  Expect(host.StageProfile("0\n" + profile + api_direct + "]}}").status == Status::kOk,
         "Direct API override did not stage");
  const auto failure = host.Connect(StagedDigest(host));
  Expect(failure.status == Status::kNotReady && Contains(failure, "failure=core_egress_connect_failed") &&
             Contains(failure, "core_egress_validated=0;dns_ready=0") && tun->verify_calls == 2 &&
             native->smart_probe_calls == 1 && native->smart_probe_tag == "selected-vpn" &&
             native->smart_probe_periodic,
         "a Direct TUN response hid the selected VPN failure or used the wrong probe");

  native->smart_probe_error.clear();
  Expect(host.Connect(StagedDigest(host)).status == Status::kOk && native->smart_probe_calls == 2,
         "TUN and selected VPN proof did not admit the Direct override profile");
  const auto expired = host.RecheckEgress({}, ::GetTickCount64());
  Expect(expired.status == Status::kNotReady && Contains(expired, "failure=core_egress_timeout") &&
             native->smart_probe_calls == 2,
         "expired egress proof started the supplemental selected VPN check");

  bool cancelled = false;
  const CheckInterruption owner = [&] {
    return cancelled ? OperationInterruption::kCancelled : OperationInterruption::kNone;
  };
  tun->on_verify = [&] { cancelled = true; };
  host.RecheckEgress(owner);
  Expect(native->smart_probe_calls == 2, "cancelled TUN proof started the selected VPN check");
  tun->on_verify = {};
  cancelled = false;
  native->on_smart_probe = [&] { cancelled = true; };
  const auto cancelled_result = host.RecheckEgress(owner);
  Expect(native->smart_probe_calls == 3 && Contains(cancelled_result, "core_egress_validated=0;dns_ready=0"),
         "cancelled selected VPN result promoted stale egress proof");
  host.Disconnect();
  RemoveTestRoot(root);
}

void TestPendingRecoveryStopsCoreBeforeRuntimeReady() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "pending recovery test root was not created");
    return;
  }
  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  auto recovery = std::make_unique<FakeRecovery>();
  auto* transaction = recovery.get();
  recovery->requires_recovery = true;
  RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                   std::move(recovery), root, false);

  const auto result = host.Initialize();

  Expect(result.status == Status::kOk,
         "pending runtime transaction was not recovered at initialization");
  Expect(core->initialize_calls == 1 && core->stop_calls == 1,
         "startup recovery did not initialize then idempotently stop Core");
  Expect(transaction->begin_rollback_calls == 1 &&
             transaction->restore_network_calls == 1 &&
             transaction->complete_rollback_calls == 1 &&
             !transaction->requires_recovery,
         "startup recovery did not return the journal to clean");
  RemoveTestRoot(root);
}

void TestStartupRecoveryIsEagerOnlyWhenJournalIsPending() {
  using namespace pokrov::service;
  const auto clean_root = CreateTestRoot();
  if (clean_root.empty()) {
    Expect(false, "clean startup recovery test root was not created");
    return;
  }
  auto clean_core = std::make_unique<FakeCoreRuntime>();
  auto* clean_core_state = clean_core.get();
  auto clean_recovery = std::make_unique<FakeRecovery>();
  auto* clean_recovery_state = clean_recovery.get();
  RuntimeHost clean_host(
      std::move(clean_core), std::make_unique<FakeEgressProbe>(),
      std::move(clean_recovery), clean_root, false);

  const auto clean_result = clean_host.RecoverOnStartup();

  Expect(clean_result.status == Status::kOk &&
             Contains(clean_result, "phase=artifact_ready") &&
             clean_core_state->initialize_calls == 0 &&
             clean_recovery_state->begin_rollback_calls == 0,
         "clean service startup initialized Core or recovery eagerly");
  RemoveTestRoot(clean_root);

  const auto pending_root = CreateTestRoot();
  if (pending_root.empty()) {
    Expect(false, "pending startup recovery test root was not created");
    return;
  }
  auto pending_core = std::make_unique<FakeCoreRuntime>();
  auto* pending_core_state = pending_core.get();
  auto pending_recovery = std::make_unique<FakeRecovery>();
  auto* pending_recovery_state = pending_recovery.get();
  pending_recovery->requires_recovery = true;
  RuntimeHost pending_host(
      std::move(pending_core), std::make_unique<FakeEgressProbe>(),
      std::move(pending_recovery), pending_root, false);

  const auto pending_result = pending_host.RecoverOnStartup();

  Expect(pending_result.status == Status::kOk &&
             Contains(pending_result, "phase=initialized") &&
             pending_core_state->initialize_calls == 1 &&
             pending_core_state->stop_calls == 1 &&
             pending_recovery_state->begin_rollback_calls == 1 &&
             pending_recovery_state->restore_network_calls == 1 &&
             pending_recovery_state->complete_rollback_calls == 1 &&
             !pending_recovery_state->requires_recovery,
         "pending service startup did not finish recovery before IPC");
  RemoveTestRoot(pending_root);
}

void TestFailedStartupRecoveryRemainsRetryable() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "retryable startup recovery test root was not created");
    return;
  }
  auto core = std::make_unique<FakeCoreRuntime>();
  auto* core_state = core.get();
  auto recovery = std::make_unique<FakeRecovery>();
  auto* recovery_state = recovery.get();
  recovery->requires_recovery = true;
  recovery->restore_error = "recovery_network_restore_failed";
  RuntimeHost host(std::move(core), std::make_unique<FakeEgressProbe>(),
                   std::move(recovery), root, false);

  const auto failed = host.RecoverOnStartup();

  Expect(failed.status == Status::kNotReady &&
             Contains(failed, "phase=recovery_required") &&
             Contains(failed, "core_ready=1") &&
             Contains(failed, "failure=recovery_network_restore_failed") &&
             core_state->initialize_calls == 1 &&
             recovery_state->requires_recovery,
         "failed startup recovery did not remain initialized and closed");

  recovery_state->restore_error.clear();
  const auto retried = host.Disconnect();

  Expect(retried.status == Status::kOk &&
             Contains(retried, "phase=initialized") &&
             !recovery_state->requires_recovery &&
             recovery_state->begin_rollback_calls == 2 &&
             recovery_state->restore_network_calls == 2 &&
             recovery_state->complete_rollback_calls == 1,
         "failed startup recovery could not be retried through disconnect");
  RemoveTestRoot(root);
}

void TestConnectFaultsRollbackEveryPersistedStage() {
  using namespace pokrov::service;
  const std::vector<RecoveryStage> stages = {
      RecoveryStage::kCoreStarted,
      RecoveryStage::kNetworkApplied,
      RecoveryStage::kVerified,
      RecoveryStage::kCommitted,
  };
  for (const auto stage : stages) {
    const auto root = CreateTestRoot();
    if (root.empty()) {
      Expect(false, "stage fault test root was not created");
      return;
    }
    auto fake = std::make_unique<FakeCoreRuntime>();
    auto* core = fake.get();
    auto probe = std::make_unique<FakeEgressProbe>();
    auto* egress = probe.get();
    auto recovery = std::make_unique<FakeRecovery>();
    auto* transaction = recovery.get();
    recovery->fail_record = true;
    recovery->fail_stage = stage;
    recovery->record_error = "recovery_write_failed";
    RuntimeHost host(std::move(fake), std::move(probe), std::move(recovery),
                     root, false);
    host.Initialize();
    host.StageProfile("0\n{}");

    const auto result = host.Connect(StagedDigest(host));

    Expect(result.status == Status::kNotReady &&
               Contains(result, "failure=recovery_write_failed") &&
               Contains(result, "phase=config_staged"),
           "persisted-stage fault did not fail closed after rollback");
    Expect(core->stop_calls == 1 &&
               transaction->begin_rollback_calls == 1 &&
               transaction->restore_network_calls == 1 &&
               transaction->complete_rollback_calls == 1,
           "persisted-stage fault did not run the complete rollback chain");
    const bool core_should_start = stage != RecoveryStage::kCoreStarted;
    Expect((core->start_calls == 1) == core_should_start,
           "Core start crossed the wrong journal failure boundary");
    const bool egress_should_run =
        stage == RecoveryStage::kVerified ||
        stage == RecoveryStage::kCommitted;
    Expect((egress->verify_calls == 1) == egress_should_run,
           "egress probe crossed the wrong journal failure boundary");
    RemoveTestRoot(root);
  }
}

void TestSnapshotCaptureFailureDoesNotStartCore() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "snapshot capture test root was not created");
    return;
  }
  auto fake = std::make_unique<FakeCoreRuntime>();
  auto* core = fake.get();
  auto recovery = std::make_unique<FakeRecovery>();
  auto* transaction = recovery.get();
  recovery->begin_error = "recovery_network_capture_failed";
  RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                   std::move(recovery), root, false);
  host.Initialize();
  host.StageProfile("0\n{}");

  const auto result = host.Connect(StagedDigest(host));

  Expect(result.status == Status::kNotReady &&
             Contains(result, "failure=recovery_network_capture_failed") &&
             Contains(result, "phase=config_staged"),
         "network snapshot failure did not leave a retryable closed state");
  Expect(core->start_calls == 0 && core->stop_calls == 0 &&
             transaction->begin_rollback_calls == 0,
         "Core mutation crossed a failed pre-mutation network snapshot");
  RemoveTestRoot(root);
}

void TestRollbackFailuresStayClosedAndCanRetry() {
  using namespace pokrov::service;
  enum class Fault { kCoreStop, kNetworkRestore, kJournalComplete };
  for (const auto fault :
       {Fault::kCoreStop, Fault::kNetworkRestore, Fault::kJournalComplete}) {
    const auto root = CreateTestRoot();
    if (root.empty()) {
      Expect(false, "rollback fault test root was not created");
      return;
    }
    auto fake = std::make_unique<FakeCoreRuntime>();
    auto* core = fake.get();
    auto recovery = std::make_unique<FakeRecovery>();
    auto* transaction = recovery.get();
    RuntimeHost host(std::move(fake), std::make_unique<FakeEgressProbe>(),
                     std::move(recovery), root, false);
    host.Initialize();
    host.StageProfile("0\n{}");
    Expect(host.Connect(StagedDigest(host)).status == Status::kOk,
           "rollback fault fixture did not connect");
    if (fault == Fault::kCoreStop) {
      core->stop_error = "stop failed";
    } else if (fault == Fault::kNetworkRestore) {
      transaction->restore_error = "recovery_network_restore_failed";
    } else {
      transaction->complete_error = "recovery_write_failed";
    }

    const auto failed = host.Disconnect();

    Expect(failed.status == Status::kNotReady &&
               Contains(failed, "phase=recovery_required") &&
               Contains(failed, "can_connect=0") &&
               Contains(failed,
                        "running=0;core_egress_validated=0;dns_ready=0"),
           "rollback fault exposed a retryable or green connection state");
    if (fault == Fault::kCoreStop) {
      Expect(transaction->restore_network_calls == 0 &&
                 transaction->complete_rollback_calls == 0,
             "network state changed after Core stop failed");
      core->stop_error.clear();
    } else if (fault == Fault::kNetworkRestore) {
      Expect(transaction->restore_network_calls == 1 &&
                 transaction->complete_rollback_calls == 0,
             "journal was closed after network restoration failed");
      transaction->restore_error.clear();
    } else {
      Expect(transaction->restore_network_calls == 1 &&
                 transaction->complete_rollback_calls == 1,
             "journal completion fault crossed the wrong rollback boundary");
      transaction->complete_error.clear();
    }

    const auto retried = host.Disconnect();

    Expect(retried.status == Status::kOk &&
               Contains(retried, "phase=config_staged") &&
               Contains(retried, "failure=none"),
           "idempotent rollback retry did not return to config_staged");
    RemoveTestRoot(root);
  }
}

void TestDurableRecoveryJournalSurvivesRestart() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "durable recovery test root was not created");
    return;
  }

  auto first_network = std::make_unique<FakeNetworkState>();
  auto* first_network_ptr = first_network.get();
  auto first =
      CreateRuntimeRecoveryForTesting(root, std::move(first_network));
  Expect(first != nullptr && !first->RequiresRecovery() &&
             std::string(first->StageName()) == "clean",
         "new recovery journal did not start clean");
  Expect(first->Begin().empty(), "recovery journal begin failed");
  Expect(first_network_ptr->capture_calls == 1,
         "network state was not captured before Core mutation");
  Expect(first->Record(RecoveryStage::kCoreStarted).empty(),
         "core_started was not persisted");
  Expect(first->Record(RecoveryStage::kNetworkApplied).empty(),
         "network_applied was not persisted");
  Expect(first->Record(RecoveryStage::kVerified).empty(),
         "verified was not persisted");
  Expect(first->Record(RecoveryStage::kCommitted).empty(),
         "committed was not persisted");
  first.reset();

  auto restarted_network = std::make_unique<FakeNetworkState>();
  auto* restarted_network_ptr = restarted_network.get();
  auto restarted = CreateRuntimeRecoveryForTesting(
      root, std::move(restarted_network));
  Expect(restarted->RequiresRecovery() &&
             std::string(restarted->StageName()) == "committed",
         "committed recovery journal was not detected after restart");
  Expect(restarted->Begin() == "recovery_required",
         "new transaction started over pending recovery");
  Expect(restarted->BeginRollback().empty() &&
             restarted->RestoreNetworkState().empty() &&
             restarted->CompleteRollback().empty(),
         "restart rollback did not complete durably");
  Expect(restarted_network_ptr->restore_calls == 1 &&
             restarted_network_ptr->restored_snapshot ==
                 "POKROV_NETWORK_TEST_V1\nadapter=absent\n",
         "restart rollback did not restore the captured network snapshot");
  restarted.reset();

  auto clean = CreateRuntimeRecoveryForTesting(
      root, std::make_unique<FakeNetworkState>());
  Expect(!clean->RequiresRecovery() &&
             std::string(clean->StageName()) == "clean",
         "completed rollback did not survive journal reload");
  const auto content = ReadTextFile(root + L"\\recovery-journal.v1");
  Expect(content.find("POKROV_RECOVERY_V1\nstage=clean\n") == 0,
         "journal wire format was not closed and versioned");
  Expect(content.find("profile") == std::string::npos &&
             content.find("endpoint") == std::string::npos,
         "recovery journal retained runtime material");
  RemoveTestRoot(root);
}

void TestRecoveredCheckpointCanRetryAndSurviveRestart() {
  using namespace pokrov::service;
  for (const bool restart : {false, true}) {
    const auto root = CreateTestRoot();
    if (root.empty()) {
      Expect(false, "recovered checkpoint test root was not created");
      return;
    }
    auto recovery = CreateRuntimeRecoveryForTesting(
        root, std::make_unique<FakeNetworkState>());
    Expect(recovery->Begin().empty() &&
               recovery->BeginRollback().empty() &&
               recovery->RestoreNetworkState().empty() &&
               recovery->Record(RecoveryStage::kRecovered).empty(),
           "recovered checkpoint fixture failed");
    if (restart) {
      recovery = CreateRuntimeRecoveryForTesting(
          root, std::make_unique<FakeNetworkState>());
    }
    const auto journal = root + L"\\recovery-journal.v1";
    const auto recovered_bytes = ReadTextFile(journal);
    HANDLE lock = ::CreateFileW(journal.c_str(), GENERIC_READ,
                                FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_ATTRIBUTE_NORMAL, nullptr);
    Expect(lock != INVALID_HANDLE_VALUE, "journal fixture lock failed");
    Expect(recovery->BeginRollback() == "recovery_write_failed" &&
               std::string(recovery->StageName()) == "recovered" &&
               recovery->RequiresRecovery(),
           "failed clean commit lost the recovered checkpoint");
    Expect(ReadTextFile(journal) == recovered_bytes,
           "failed clean commit changed durable recovery evidence");
    if (lock != INVALID_HANDLE_VALUE) {
      ::CloseHandle(lock);
    }
    Expect(recovery->BeginRollback().empty() &&
               recovery->RestoreNetworkState().empty() &&
               recovery->CompleteRollback().empty(),
           "recovered checkpoint could not finish after write retry");
    recovery = CreateRuntimeRecoveryForTesting(
        root, std::make_unique<FakeNetworkState>());
    Expect(!recovery->RequiresRecovery() &&
               std::string(recovery->StageName()) == "clean",
           "recovered checkpoint produced an invalid clean journal on restart");
    Expect(recovery->Begin().empty(),
           "recovered checkpoint blocked the next transaction");
    RemoveTestRoot(root);
  }
}

void TestCorruptRecoveryJournalIsPreservedAndFailsClosed() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "corrupt recovery test root was not created");
    return;
  }
  const auto path = root + L"\\recovery-journal.v1";
  const std::string future =
      "POKROV_RECOVERY_V2\nstage=committed\ngeneration=" +
      std::string(32, 'a') + "\nnetwork_state=00\n";
  Expect(WriteTextFile(path, future), "future journal fixture write failed");

  auto recovery = CreateRuntimeRecoveryForTesting(
      root, std::make_unique<FakeNetworkState>());
  Expect(recovery->RequiresRecovery() &&
             std::string(recovery->StageName()) == "invalid",
         "future recovery journal was not rejected");
  Expect(recovery->BeginRollback() == "recovery_journal_invalid",
         "future recovery journal did not fail closed");
  Expect(ReadTextFile(path) == future,
         "future recovery journal was overwritten instead of preserved");
  RemoveTestRoot(root);
}

void TestPartialRecoveryJournalIsPreservedAndFailsClosed() {
  using namespace pokrov::service;
  const auto root = CreateTestRoot();
  if (root.empty()) {
    Expect(false, "partial recovery test root was not created");
    return;
  }
  const auto path = root + L"\\recovery-journal.v1";
  const std::string partial =
      "POKROV_RECOVERY_V1\nstage=core_started\ngeneration=" +
      std::string(32, 'b') + "\nnetwork_state=";
  Expect(WriteTextFile(path, partial), "partial journal fixture write failed");

  auto recovery = CreateRuntimeRecoveryForTesting(
      root, std::make_unique<FakeNetworkState>());
  Expect(recovery->RequiresRecovery() &&
             std::string(recovery->StageName()) == "invalid" &&
             recovery->BeginRollback() == "recovery_journal_invalid",
         "partial recovery journal did not fail closed");
  Expect(ReadTextFile(path) == partial,
         "partial recovery journal was not preserved");
  RemoveTestRoot(root);
}

void TestCoreOperationalEventFenceRejectsLateAndUnsafeCallbacks() {
  using namespace pokrov::service;
  const std::string run_id = "018f4f2a-6d58-4c11-8c27-4fb77bd28c15";
  const std::string first_attempt =
      "57ba1c00-f8a9-4b76-a3dc-d44a6d7cff33";
  const std::string second_attempt =
      "a69dc69d-fd10-474f-8c63-4bf8b224c184";
  CoreOperationalEventFence fence;
  Expect(fence.Activate(run_id, first_attempt, 7),
         "Core event context was rejected");
  CoreOperationalEventRecord event{
      1,          1,           "2026-08-21T12:00:00Z",
      run_id,     first_attempt, 7,
      1,          "core.runtime.start",
      "core",    "start",     "info",
      "started", "",          "core_start",
  };
  Expect(fence.Accept(event), "valid Core event was rejected");
  Expect(!fence.Accept(event), "duplicate Core event was accepted");

  event.sequence = 2;
  event.generation = 6;
  Expect(!fence.Accept(event), "old-generation Core event was accepted");
  event.generation = 7;
  Expect(fence.Activate(run_id, second_attempt, 7),
         "next Core attempt was rejected");
  Expect(!fence.Accept(event), "previous-attempt Core event was accepted");
  event.attempt_id = second_attempt;
  Expect(fence.Accept(event), "active Core attempt event was rejected");

  event.sequence = 3;
  event.outcome = "failed";
  event.severity = "error";
  for (const std::string& error_code :
       {"TRANSPORT-001", "TRANSPORT-002", "TRANSPORT-003",
        "TRANSPORT-004", "TRANSPORT-005", "TRANSPORT-006", "TRANSPORT-007",
        "DNS-002"}) {
    event.error_code = error_code;
    Expect(fence.Accept(event), "closed transport failure was rejected");
    event.sequence += 1;
  }
  event.error_code =
      "https://private.example.test/path?token=planted-secret";
  Expect(!fence.Accept(event), "raw failure material crossed the Core fence");
  event.error_code = "EGRESS-001";
  event.name = "core.egress.probe";
  event.subsystem = "egress";
  event.stage = "verify";
  event.phase = "egress";
  Expect(fence.Accept(event), "closed egress failure was rejected");
  event.sequence += 1;
  event.name = "core.dns.probe";
  event.subsystem = "dns";
  event.phase = "dns";
  event.stage = "receive";
  event.outcome = "started";
  event.severity = "info";
  event.error_code.clear();
  Expect(fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kReceived,
         "current owned DNS receive was not recorded");
  event.sequence += 1;
  event.stage = "exchange";
  event.outcome = "succeeded";
  Expect(fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kReceived,
         "upstream success was promoted to a written DNS reply");
  event.sequence += 1;
  event.stage = "reply";
  Expect(fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kReplyWritten,
         "accepted owned DNS reply was not recorded");
  event.sequence += 1;
  event.outcome = "failed";
  event.severity = "error";
  event.error_code = "TRANSPORT-001";
  Expect(!fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kReplyWritten,
         "unsupported DNS error changed the first owned state");
  event.error_code = "DNS-002";
  event.generation = 6;
  Expect(!fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kReplyWritten,
         "late DNS callback changed the current first owned state");
  Expect(fence.Activate(run_id, second_attempt, 8) &&
             fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kUnknown,
         "new Core generation retained a previous owned DNS state");
  event.generation = 8;
  event.stage = "exchange";
  Expect(fence.Accept(event) && fence.FirstOwnedDnsObservation() == FirstOwnedDnsState::kExchangeFailed,
         "closed owned DNS exchange failure was not recorded");
}

void TestInterruptedConnectNeverPublishesProtection() {
  using namespace pokrov::service;
  // The signal can arrive before mutation, inside Core/probe, or while the
  // durable journal is being advanced. No late success may publish protection.
  for (int checkpoint = 0; checkpoint < 6; ++checkpoint) {
    const auto root = CreateTestRoot();
    Expect(!root.empty(), "interrupted connect root was not created");
    if (root.empty()) return;
    {
      auto core = std::make_unique<FakeCoreRuntime>();
      auto* core_state = core.get();
      auto probe = std::make_unique<FakeEgressProbe>();
      auto* probe_state = probe.get();
      auto recovery = std::make_unique<FakeRecovery>();
      auto* recovery_state = recovery.get();
      auto signal = OperationInterruption::kNone;
      const auto reason = checkpoint % 2 == 0
                              ? OperationInterruption::kDeadlineExceeded
                              : OperationInterruption::kCancelled;
      core->on_start = [&] {
        if (checkpoint == 1) signal = reason;
      };
      probe->on_verify = [&] {
        if (checkpoint == 2 || checkpoint == 5) signal = reason;
      };
      recovery->on_record = [&](RecoveryStage stage) {
        if ((checkpoint == 3 && stage == RecoveryStage::kVerified) ||
            (checkpoint == 4 && stage == RecoveryStage::kCommitted)) {
          signal = reason;
        }
      };
      if (checkpoint == 5) {
        recovery->restore_error = "recovery_network_restore_failed";
      }
      RuntimeHost host(std::move(core), std::move(probe), std::move(recovery),
                       root, false);
      Expect(host.Initialize().status == Status::kOk &&
                 host.StageProfile("0\n{\"inbounds\":[{\"type\":\"tun\"}]}")
                         .status == Status::kOk,
             "interrupted connect fixture could not stage");
      if (checkpoint == 0) signal = reason;
      const auto result = host.Connect(StagedDigest(host), [&] { return signal; });
      const auto expected_status =
          checkpoint == 5 || reason == OperationInterruption::kCancelled
              ? Status::kNotReady : Status::kDeadlineExceeded;
      Expect(result.status == expected_status,
             "interrupted connection returned success or lost interruption status");
      Expect(!Contains(result, "phase=running") &&
                 Contains(result, ";core_egress_validated=0;") &&
                 Contains(result, ";effective_profile_digest=none;"),
             "interrupted connection published protection or effective identity");
      Expect(checkpoint == 0
                 ? core_state->start_calls == 0 && recovery_state->begin_calls == 0
                 : core_state->stop_calls == 1 &&
                       recovery_state->restore_network_calls == 1,
             "interrupted connection crossed mutation boundary or skipped rollback");
      Expect(checkpoint != 1 || probe_state->verify_calls == 0,
             "cancelled Core start continued into egress verification");
      if (checkpoint == 5) {
        Expect(Contains(result, "phase=recovery_required") &&
                   Contains(result, "failure=recovery_network_restore_failed"),
               "interruption hid rollback failure");
        recovery_state->restore_error.clear();
        Expect(host.Disconnect().status == Status::kOk,
               "interrupted rollback could not be retried");
      } else {
        Expect(Contains(result, "phase=config_staged"),
               "interruption did not preserve staged profile for a fresh attempt");
      }
    }
    RemoveTestRoot(root);
  }
}

void TestProtectedHandoffRetainsGuardUntilVerifiedOrExplicitOff() {
  using namespace pokrov::service;
  for (int scenario = 0; scenario != 3; ++scenario) {
    const auto root = CreateTestRoot();
    {
      auto core = std::make_unique<FakeCoreRuntime>();
      auto* core_state = core.get();
      auto probe = std::make_unique<FakeEgressProbe>();
      auto* probe_state = probe.get();
      auto guard = std::make_unique<FakeTransitionGuard>();
      auto* guard_state = guard.get();
      RuntimeHost host(std::move(core), std::move(probe), std::make_unique<FakeRecovery>(),
          root, false, nullptr, std::move(guard));
      Expect(host.StageProfile("0\n{}").status == Status::kOk &&
             host.Connect(ProfileDigest("0\n{}")).status == Status::kOk,
             "protected handoff fixture could not connect");
      Expect(guard_state->starts == 1 && guard_state->finishes == 1 &&
                 !guard_state->armed,
             "first connection must arm before permitting the tunnel");
      OperationInterruption interruption = OperationInterruption::kNone;
      core_state->on_start = [&] { Expect(guard_state->armed, "handoff Start ran without guard"); };
      probe_state->on_verify = [&] {
        Expect(!guard_state->armed && guard_state->finishes == 2,
               "egress verification runs with the new tunnel permit only");
        if (scenario == 2) interruption = OperationInterruption::kCancelled;
      };
      if (scenario == 1) core_state->start_error = "fixture failure";
      const auto result = host.ReplaceManagedProfile("1\n{}", [&] { return interruption; });
      Expect(guard_state->starts == (scenario == 2 ? 4 : 3),
             "handoff blocks the old tunnel and re-arms after a cancelled proof");
      if (scenario == 0) {
        Expect(result.status == Status::kOk && !guard_state->armed && guard_state->finishes == 2 &&
                   Contains(result, ";core_egress_validated=1;") &&
                   result.body.find(";effective_profile_digest=" + ProfileDigest("1\n{}")) != std::string::npos,
               "verified replacement did not finish with its exact identity");
        Expect(host.CancelProtectedHandoff().status == Status::kOk && guard_state->armed,
               "late cancellation stopped replacement without rearming guard");
      } else {
        Expect(result.status != Status::kOk && guard_state->armed && guard_state->finishes == (scenario == 1 ? 1 : 2) &&
                   Contains(host.Snapshot(), ";core_egress_validated=0;"),
               "failed/cancelled replacement released guard or reported protection");
      }
      Expect(host.Disconnect().status == Status::kOk && !guard_state->armed && guard_state->offs == 1,
             "explicit off did not clear retained guard");
    }
    RemoveTestRoot(root);
  }
}

}  // namespace

int main(int argc, char** argv) {
  if (argc == 2 && std::string(argv[1]) == "--kill-switch") {
    TestCoreErrorsAreSanitized();
    TestKillSwitchAfterTunnelStart();
    TestOwnedDnsProtectsStartAndRetriesProof();
    TestProtectedHandoffRetainsGuardUntilVerifiedOrExplicitOff();
    TestInterruptedConnectNeverPublishesProtection();
    TestSnapshotCaptureFailureDoesNotStartCore();
    TestRollbackFailuresStayClosedAndCanRetry();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--bitrix-egress") {
    TestBitrixPeriodicEgressTargets();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--slipstream-egress") {
    TestSlipstreamPeriodicEgressBudget();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 3 && std::string(argv[1]) == "--local-dpi-zapret2-test-child") {
    if (!EnterZapret2TestSandbox(reinterpret_cast<HANDLE>(std::stoull(argv[2])))) return 1;
    ::Sleep(10000);
    return 0;
  }
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-metadata") {
    TestWindowsTelegramMetadataComposition();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-strategy") {
    TestReleasedCoreDescriptorCompatibility();
    TestWindowsLocalDpiScopePreparation();
    TestWindowsLocalDpiStrategyArguments();
    TestWindowsLocalDpiRetryIDs();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-readiness") {
    TestWindowsLocalDpiFilterReadiness();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-tls") {
    TestWindowsLocalDpiTls13PostHandshake();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-test-child") {
    ::Sleep(10000);
    return 0;
  }
  // Wintun notifies interface arrival before assigning its cosmetic name.
  // The requested GUID is already fixed by Core's Windows POKROV TUN contract.
  const GUID owned_tun = {0xe9b6977d, 0x1754, 0xd627, {0x33, 0xc3, 0x1c, 0xba, 0xcd, 0x74, 0x28, 0xf0}};
  Expect(pokrov::service::IsOwnedTunInterface(owned_tun, L""),
         "own TUN arrival before alias was mistaken for an external network change");
  GUID foreign = owned_tun;
  ++foreign.Data1;
  Expect(!pokrov::service::IsOwnedTunInterface(foreign, L"Ethernet") &&
         !pokrov::service::IsOwnedTunInterface(GUID{}, L""),
         "foreign or unknown interface bypassed the network change guard");
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-lifecycle") {
    TestWindowsLocalDpiOwnedCleanup();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--periodic-cancel-observation") {
    TestRuntimeLifecycle();
    return failures == 0 ? 0 : 1;
  }
  if (argc == 2 && std::string(argv[1]) == "--smart-access-admission") {
    TestEgressFailureStopsCoreAndIsSanitized();
    TestDirectReadinessOverrideRequiresSelectedVpn();
    return failures == 0 ? 0 : 1;
  }
  TestReleasedCoreDescriptorCompatibility();
  TestWindowsTelegramMetadataComposition();
  TestWindowsLocalDpiScopePreparation();
  TestWindowsLocalDpiStrategyArguments();
  TestWindowsLocalDpiRetryIDs();
  TestWindowsLocalDpiTls13PostHandshake();
  TestWindowsLocalDpiFilterReadiness();
  TestWindowsLocalDpiOwnedCleanup();
  TestProtectedHandoffRetainsGuardUntilVerifiedOrExplicitOff();
  TestInterruptedConnectNeverPublishesProtection();
  TestProfileIdentityFollowsCommittedRuntime();
  TestFailedProfileSecurityPreservesPreviouslyStagedBytes();
  TestRuntimeLifecycle();
  TestBundledRuleSetsAreStagedInsideProtectedWorkingDirectory();
  TestCoreErrorsAreSanitized();
  TestOwnedDnsProtectsStartAndRetriesProof();
  TestKillSwitchAfterTunnelStart();
  TestConnectionHelperWaitsForFullTunProof();
  TestSlipstreamPeriodicEgressBudget();
  TestBitrixPeriodicEgressTargets();
  TestEgressFailureStopsCoreAndIsSanitized();
  TestDirectReadinessOverrideRequiresSelectedVpn();
  TestPendingRecoveryStopsCoreBeforeRuntimeReady();
  TestStartupRecoveryIsEagerOnlyWhenJournalIsPending();
  TestFailedStartupRecoveryRemainsRetryable();
  TestConnectFaultsRollbackEveryPersistedStage();
  TestSnapshotCaptureFailureDoesNotStartCore();
  TestRollbackFailuresStayClosedAndCanRetry();
  TestDurableRecoveryJournalSurvivesRestart();
  TestRecoveredCheckpointCanRetryAndSurviveRestart();
  TestCorruptRecoveryJournalIsPreservedAndFailsClosed();
  TestPartialRecoveryJournalIsPreservedAndFailsClosed();
  TestCoreOperationalEventFenceRejectsLateAndUnsafeCallbacks();
  return failures == 0 ? 0 : 1;
}
