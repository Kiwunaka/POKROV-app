#include "flutter_window.h"

#include <cwctype>
#include <optional>
#include <windows.h>
#include <shellapi.h>
#include "resource.h"

#include <flutter/standard_method_codec.h>

#include "activation_protocol.h"
#include "flutter/generated_plugin_registrant.h"
#include "service_client.h"
#include "service_profile_identity.h"
#include "utils.h"
#include "uplink_status.h"

namespace {
constexpr ULONG_PTR kPokrovAcquisitionCopyData = 0x504F4B52;
constexpr char kAcquisitionLinksChannel[] = "space.pokrov/acquisition-links";
constexpr char kWindowsShellChannel[] = "space.pokrov/windows-shell";
constexpr char kRuntimeEngineChannel[] = "space.pokrov/runtime_engine";
constexpr UINT kRuntimeCompletionMessage = WM_APP + 41;
constexpr UINT kNoticeMessage = WM_APP + 42;

std::wstring NoticeText(const std::string& value) {
  const int count = MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                        static_cast<int>(value.size()), nullptr, 0);
  std::wstring text(count, L'\0');
  if (count > 0) MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                      static_cast<int>(value.size()), text.data(), count);
  return text;
}
constexpr wchar_t kPokrovPreferencesKey[] =
    L"Software\\space.pokrov\\POKROV";
constexpr wchar_t kWindowsRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kPokrovRunValue[] = L"POKROV";
constexpr wchar_t kCloseToTrayValue[] = L"CloseToTray";

bool IsConnectRequestId(const std::string& value) {
  return value.size() == 32 &&
      value.find_first_not_of("0123456789abcdef") == std::string::npos;
}

std::wstring ReadDeviceModelField(const wchar_t* name) {
  wchar_t value[128]{};
  DWORD size = sizeof(value);
  if (::RegGetValueW(HKEY_LOCAL_MACHINE, L"HARDWARE\\DESCRIPTION\\System\\BIOS",
                     name, RRF_RT_REG_SZ, nullptr, value, &size) !=
      ERROR_SUCCESS) {
    return L"";
  }
  std::wstring normalized;
  bool space = false;
  for (const wchar_t character : std::wstring(value)) {
    if (std::iswspace(character) || std::iswcntrl(character)) {
      space = !normalized.empty();
      continue;
    }
    if (space) normalized += L' ';
    normalized += character;
    space = false;
  }
  return normalized;
}

std::string DeviceModelName() {
  const auto manufacturer = ReadDeviceModelField(L"SystemManufacturer");
  const auto model = ReadDeviceModelField(L"SystemProductName");
  if (model.empty()) return Utf8FromUtf16(manufacturer.c_str());
  if (manufacturer.empty() ||
      (model.size() >= manufacturer.size() &&
       ::CompareStringOrdinal(model.c_str(), static_cast<int>(manufacturer.size()),
                              manufacturer.c_str(), -1, TRUE) == CSTR_EQUAL)) {
    return Utf8FromUtf16(model.c_str());
  }
  return Utf8FromUtf16((manufacturer + L" " + model).c_str());
}

bool BeginNetworkObservation() {
  SYSTEM_POWER_STATUS power{};
  if (!::GetSystemPowerStatus(&power) || power.SystemStatusFlag != 0 ||
      (power.ACLineStatus != 1 && (power.BatteryLifePercent <= 20 || power.BatteryLifePercent == 255))) return false;
  constexpr wchar_t value_name[] = L"LastNetworkContextAttempt";
  ULONGLONG previous = 0;
  DWORD size = sizeof(previous);
  const auto read = ::RegGetValueW(HKEY_CURRENT_USER, kPokrovPreferencesKey, value_name,
                                    RRF_RT_REG_QWORD, nullptr, &previous, &size);
  if (read != ERROR_SUCCESS && read != ERROR_FILE_NOT_FOUND) return false;
  FILETIME file_time{};
  ::GetSystemTimeAsFileTime(&file_time);
  const ULARGE_INTEGER now{{file_time.dwLowDateTime, file_time.dwHighDateTime}};
  if (previous != 0 && (now.QuadPart <= previous || now.QuadPart - previous < 3600ULL * 10000000ULL)) return false;
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kPokrovPreferencesKey, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) return false;
  const auto written = ::RegSetValueExW(key, value_name, 0, REG_QWORD,
      reinterpret_cast<const BYTE*>(&now.QuadPart), sizeof(now.QuadPart));
  ::RegCloseKey(key);
  return written == ERROR_SUCCESS;
}

std::wstring CurrentExecutablePath() {
  std::wstring path(32768, L'\0');
  const DWORD length = ::GetModuleFileNameW(
      nullptr, path.data(), static_cast<DWORD>(path.size()));
  if (length == 0 || length >= path.size()) {
    return L"";
  }
  path.resize(length);
  return path;
}

std::wstring QuotedExecutablePath() {
  const auto path = CurrentExecutablePath();
  return path.empty() ? L"" : L"\"" + path + L"\"";
}

std::wstring StartupCommand() {
  const auto executable = QuotedExecutablePath();
  return executable.empty() ? L"" : executable + L" --startup";
}

bool ReadDword(HKEY root, const wchar_t* path, const wchar_t* name,
               DWORD fallback) {
  DWORD value = fallback;
  DWORD type = 0;
  DWORD size = sizeof(value);
  if (::RegGetValueW(root, path, name, RRF_RT_REG_DWORD, &type, &value,
                     &size) != ERROR_SUCCESS) {
    return fallback != 0;
  }
  return value != 0;
}

bool HasCurrentRunEntry() {
  wchar_t value[32768]{};
  DWORD type = 0;
  DWORD size = sizeof(value);
  if (::RegGetValueW(HKEY_CURRENT_USER, kWindowsRunKey, kPokrovRunValue,
                     RRF_RT_REG_SZ, &type, value, &size) != ERROR_SUCCESS) {
    return false;
  }
  const auto current = StartupCommand();
  return !current.empty() &&
         ::CompareStringOrdinal(value, -1, current.c_str(), -1, TRUE) ==
             CSTR_EQUAL;
}

bool WriteDword(const wchar_t* path, const wchar_t* name, bool value) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, path, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) !=
      ERROR_SUCCESS) {
    return false;
  }
  const DWORD data = value ? 1 : 0;
  const auto status = ::RegSetValueExW(
      key, name, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&data),
      sizeof(data));
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

bool WriteLaunchAtLogin(bool enabled) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kWindowsRunKey, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) !=
      ERROR_SUCCESS) {
    return false;
  }
  LONG status = ERROR_SUCCESS;
  if (enabled) {
    const auto command = StartupCommand();
    if (command.empty()) {
      ::RegCloseKey(key);
      return false;
    }
    status = ::RegSetValueExW(
        key, kPokrovRunValue, 0, REG_SZ,
        reinterpret_cast<const BYTE*>(command.c_str()),
        static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
  } else {
    status = ::RegDeleteValueW(key, kPokrovRunValue);
    if (status == ERROR_FILE_NOT_FOUND) {
      status = ERROR_SUCCESS;
    }
  }
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

flutter::EncodableValue ReadPreferences() {
  flutter::EncodableMap values;
  values[flutter::EncodableValue("launchAtLogin")] =
      flutter::EncodableValue(HasCurrentRunEntry());
  values[flutter::EncodableValue("closeToTray")] = flutter::EncodableValue(
      ReadDword(HKEY_CURRENT_USER, kPokrovPreferencesKey, kCloseToTrayValue,
                1));
  return flutter::EncodableValue(values);
}

bool WriteString(const wchar_t* path, const wchar_t* name,
                 const std::wstring& value) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, path, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key, nullptr) !=
      ERROR_SUCCESS) {
    return false;
  }
  const auto status = ::RegSetValueExW(
      key, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
      static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t)));
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

bool EnsureUserProtocolRegistration() {
  const auto executable = CurrentExecutablePath();
  const auto quoted = QuotedExecutablePath();
  if (executable.empty() || quoted.empty()) {
    return false;
  }
  return WriteString(L"Software\\Classes\\pokrov", L"",
                     L"URL:POKROV acquisition continuation") &&
         WriteString(L"Software\\Classes\\pokrov", L"URL Protocol", L"") &&
         WriteString(L"Software\\Classes\\pokrov\\DefaultIcon", L"",
                     executable + L",0") &&
         WriteString(L"Software\\Classes\\pokrov\\shell\\open\\command",
                     L"", quoted + L" \"%1\"");
}

std::string DartRuntimePhase(const std::string& phase) {
  if (phase == "artifact_ready") {
    return "artifactReady";
  }
  if (phase == "config_staged" || phase == "connecting") {
    return "configStaged";
  }
  if (phase == "initialized" || phase == "running") {
    return phase;
  }
  if (phase == "busy") return "initialized";
  return "artifactMissing";
}

flutter::EncodableValue EgressProbeObservationValue(
    const pokrov::service::EgressProbeObservation& observation) {
  flutter::EncodableMap values{
    {flutter::EncodableValue("stage"), flutter::EncodableValue(pokrov::service::EgressProbeStageName(observation.stage))},
    {flutter::EncodableValue("outcome"), flutter::EncodableValue(pokrov::service::EgressProbeOutcomeName(observation.outcome))},
    {flutter::EncodableValue("error_domain"), flutter::EncodableValue(pokrov::service::EgressProbeErrorDomainName(observation.error_domain))},
    {flutter::EncodableValue("error_code"), flutter::EncodableValue(static_cast<std::int64_t>(observation.error_code))},
    {flutter::EncodableValue("elapsed_ms"), flutter::EncodableValue(static_cast<std::int64_t>(observation.elapsed_ms))},
    {flutter::EncodableValue("http_local_is_tun"), observation.http_local_is_tun
        ? flutter::EncodableValue(*observation.http_local_is_tun) : flutter::EncodableValue()},
  };
  if (observation.target) {
    values[flutter::EncodableValue("target")] =
        flutter::EncodableValue(pokrov::service::EgressProbeTargetName(*observation.target));
    values[flutter::EncodableValue("owner_remaining_ms_at_entry")] =
        observation.owner_remaining_ms_at_entry
            ? flutter::EncodableValue(static_cast<std::int64_t>(*observation.owner_remaining_ms_at_entry))
            : flutter::EncodableValue();
    values[flutter::EncodableValue("dns_a_accepted")] = observation.dns_a_accepted
        ? flutter::EncodableValue(*observation.dns_a_accepted) : flutter::EncodableValue();
  }
  return flutter::EncodableValue(values);
}

flutter::EncodableValue RuntimeSnapshotValue(
    pokrov::service::ServiceRuntimeSnapshot snapshot,
    const std::string& expected_profile_digest = "") {
  snapshot = pokrov::service::BindSnapshotToProfileIntent(
      std::move(snapshot), expected_profile_digest);
  const auto uplink = snapshot.running ? HasDefaultUplink() : std::nullopt;
  const bool proof_pending = snapshot.transport_proof_state_available &&
      snapshot.transport_proof_pending;
  const bool current_proof =
      snapshot.core_egress_validated && !proof_pending && uplink.value_or(false);
  flutter::EncodableMap values;
  if (snapshot.compatible && current_proof && !snapshot.temporary_country.empty()) {
    values[flutter::EncodableValue("temporaryCountry")] = flutter::EncodableValue(snapshot.temporary_country);
  }
  if (snapshot.compatible && snapshot.transport_proof_state_available) {
    values[flutter::EncodableValue("transportProofPending")] =
        flutter::EncodableValue(snapshot.transport_proof_pending);
  }
  if (snapshot.compatible && snapshot.transport_lease_state_available) {
    values[flutter::EncodableValue("transportLeaseActive")] =
        flutter::EncodableValue(snapshot.transport_lease_active);
  }
  values[flutter::EncodableValue("routingCatalogWindowVersion")] =
      flutter::EncodableValue(snapshot.compatible
          ? snapshot.routing_catalog_window_version : 0);
  values[flutter::EncodableValue("transportCapabilitiesJson")] =
      snapshot.compatible && !snapshot.transport_capabilities_json.empty()
          ? flutter::EncodableValue(snapshot.transport_capabilities_json)
          : flutter::EncodableValue();
  values[flutter::EncodableValue("slipstreamClientReady")] =
      flutter::EncodableValue(snapshot.compatible && snapshot.slipstream_client_ready);
  values[flutter::EncodableValue("coreModuleSha256")] =
      snapshot.compatible && !snapshot.core_module_sha256.empty()
          ? flutter::EncodableValue(snapshot.core_module_sha256) : flutter::EncodableValue();
  values[flutter::EncodableValue("coreVersion")] =
      snapshot.compatible && !snapshot.core_version.empty()
          ? flutter::EncodableValue(snapshot.core_version) : flutter::EncodableValue();
  values[flutter::EncodableValue("smartAccessLeaseVersion")] =
      flutter::EncodableValue(snapshot.compatible
          ? snapshot.smart_access_lease_version : 0);
  values[flutter::EncodableValue("routingCatalogControlVersion")] =
      flutter::EncodableValue(snapshot.compatible
          ? snapshot.routing_catalog_control_version : 0);
  values[flutter::EncodableValue("smartAccessRuntimeControlVersion")] =
      flutter::EncodableValue(snapshot.compatible ? snapshot.smart_access_runtime_control_version : 0);
  values[flutter::EncodableValue("windowsLocalDpiAdmissionVersion")] =
      flutter::EncodableValue(snapshot.compatible ? snapshot.windows_local_dpi_admission_version : 0);
  if (snapshot.compatible && snapshot.windows_local_dpi_runtime) {
    const auto& observation = *snapshot.windows_local_dpi_runtime;
    values[flutter::EncodableValue("windowsLocalDpiRuntime")] = flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("services"), flutter::EncodableValue(static_cast<std::int64_t>(observation.services))},
        {flutter::EncodableValue("admitted"), flutter::EncodableValue(static_cast<std::int64_t>(observation.admitted))},
        {flutter::EncodableValue("failed"), flutter::EncodableValue(static_cast<std::int64_t>(observation.failed))},
        {flutter::EncodableValue("withdraw_completed"), flutter::EncodableValue(static_cast<std::int64_t>(observation.withdraw_completed))},
        {flutter::EncodableValue("local_handoffs"), flutter::EncodableValue(static_cast<std::int64_t>(observation.local_handoffs))},
        {flutter::EncodableValue("vpn_handoffs"), flutter::EncodableValue(static_cast<std::int64_t>(observation.vpn_handoffs))}});
  }
  values[flutter::EncodableValue("phase")] =
      flutter::EncodableValue(DartRuntimePhase(snapshot.phase));
  values[flutter::EncodableValue("supportsLiveConnect")] =
      flutter::EncodableValue(snapshot.compatible);
  values[flutter::EncodableValue("canInitialize")] =
      flutter::EncodableValue(snapshot.compatible && snapshot.can_initialize);
  values[flutter::EncodableValue("canConnect")] =
      flutter::EncodableValue(snapshot.command_accepted &&
                              snapshot.can_connect);
  values[flutter::EncodableValue("coreBinaryPath")] =
      snapshot.core_ready
          ? flutter::EncodableValue("service://pokrov-core.dll")
          : flutter::EncodableValue();
  values[flutter::EncodableValue("helperBinaryPath")] =
      snapshot.available
          ? flutter::EncodableValue("service://pokrov_service.exe")
          : flutter::EncodableValue();
  values[flutter::EncodableValue("stagedConfigPath")] =
      !snapshot.staged_profile_digest.empty()
          ? flutter::EncodableValue("service://managed-profile")
          : flutter::EncodableValue();
  const char* diagnostic_state =
      current_proof ? "healthy" : "unknown";
  values[flutter::EncodableValue("hostHealth")] =
      flutter::EncodableValue(uplink == false ? "degraded" : diagnostic_state);
  values[flutter::EncodableValue("dnsState")] =
      flutter::EncodableValue(diagnostic_state);
  values[flutter::EncodableValue("uplinkState")] =
      flutter::EncodableValue(uplink == false ? "degraded" : diagnostic_state);
  if (uplink == true) {
    values[flutter::EncodableValue("defaultNetworkInterface")] =
        flutter::EncodableValue("network_available");
  }
  values[flutter::EncodableValue("dnsReady")] =
      flutter::EncodableValue(snapshot.dns_ready && !proof_pending && uplink.value_or(false));
  values[flutter::EncodableValue("stagedProfileDigest")] =
      flutter::EncodableValue(snapshot.staged_profile_digest);
  values[flutter::EncodableValue("effectiveProfileDigest")] =
      flutter::EncodableValue(snapshot.effective_profile_digest);
  values[flutter::EncodableValue("profileIdentityOrigin")] =
      flutter::EncodableValue("windows_service_stage_request_sha256");
  values[flutter::EncodableValue("coreEgressValidated")] =
      flutter::EncodableValue(current_proof);
  values[flutter::EncodableValue("protectionRetained")] =
      flutter::EncodableValue(snapshot.compatible && snapshot.protection_retained);
  values[flutter::EncodableValue("coreEgressValidationRequired")] =
      flutter::EncodableValue(true);
  values[flutter::EncodableValue("connectionPending")] =
      flutter::EncodableValue(snapshot.phase == "connecting" || snapshot.phase == "busy");
  if (snapshot.failure != "none" &&
      snapshot.failure != "service_unavailable") {
    values[flutter::EncodableValue("lastFailureKind")] =
        flutter::EncodableValue(snapshot.failure);
    if (snapshot.failure == "transition_guard_failed" && !snapshot.guard_code.empty()) {
      values[flutter::EncodableValue("guardFailureCode")] = flutter::EncodableValue(snapshot.guard_code);
    }
    if (snapshot.egress_failure_observation && snapshot.failure.rfind("core_egress_", 0) == 0) {
      values[flutter::EncodableValue("egressProbeObservation")] =
          EgressProbeObservationValue(*snapshot.egress_failure_observation);
    }
  } else if (uplink == false) {
    values[flutter::EncodableValue("lastFailureKind")] =
        flutter::EncodableValue("network_unavailable");
  }
  return flutter::EncodableValue(values);
}

const flutter::EncodableMap* MapArguments(
    const flutter::MethodCall<flutter::EncodableValue>& call) {
  return std::get_if<flutter::EncodableMap>(call.arguments());
}

const std::string* StringArgument(const flutter::EncodableMap* arguments,
                                  const char* key) {
  if (arguments == nullptr) {
    return nullptr;
  }
  const auto iterator = arguments->find(flutter::EncodableValue(key));
  return iterator == arguments->end()
             ? nullptr
             : std::get_if<std::string>(&iterator->second);
}

std::optional<std::uint64_t> ElapsedArgument(const flutter::EncodableMap* arguments,
                                          const char* key) {
  if (arguments == nullptr) return std::nullopt;
  const auto field = arguments->find(flutter::EncodableValue(key));
  if (field == arguments->end()) return std::nullopt;
  std::int64_t value = -1;
  if (const auto* number = std::get_if<std::int64_t>(&field->second)) value = *number;
  else if (const auto* number32 = std::get_if<std::int32_t>(&field->second)) value = *number32;
  if (value < 0 || value > 9007199254740991LL) return std::nullopt;
  return static_cast<std::uint64_t>(value);
}

const bool* BoolArgument(const flutter::EncodableMap* arguments,
                         const char* key) {
  if (arguments == nullptr) {
    return nullptr;
  }
  const auto iterator = arguments->find(flutter::EncodableValue(key));
  return iterator == arguments->end()
             ? nullptr
             : std::get_if<bool>(&iterator->second);
}
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             std::string initial_acquisition_uri,
                             bool start_hidden)
    : project_(project),
      pending_acquisition_uri_(std::move(initial_acquisition_uri)),
      start_hidden_(start_hidden) {}

FlutterWindow::~FlutterWindow() {
  // View teardown can synchronously dispatch parent-window messages. Clear the
  // controller through OnDestroy before its destructor re-enters our handler.
  OnDestroy();
}

bool FlutterWindow::QueueRuntime(pokrov::service::Command command, std::string body,
                                RuntimeTaskRunner::Completion completion,
                                std::string connect_request_id) {
  using pokrov::service::Command;
  if (pending_connect_bound_ && pending_connect_ &&
      (pokrov::service::IsConnectCommand(command) || command == Command::kStageProfile ||
       command == Command::kStageBoundProfile ||
       command == Command::kInvalidateProfile || command == Command::kInitialize)) return false;
  const bool diagnostic = command == Command::kDiagnosticState || command == Command::kObserveNetworkContext ||
                          command == Command::kConnectionSpeedTest || command == Command::kCheckServices;
  if (diagnostic && !diagnostic_tasks_) {
    const HWND window = GetHandle();
    diagnostic_tasks_ = std::make_unique<RuntimeTaskRunner>([window] {
      ::PostMessageW(window, kRuntimeCompletionMessage, 0, 0);
    });
  }
  auto* tasks = diagnostic
                    ? diagnostic_tasks_.get() : runtime_tasks_.get();
  auto control = std::make_shared<pokrov::service::ServiceCallControl>();
  if (!tasks || !tasks->Submit(command, std::move(body), control,
                                                std::move(completion))) return false;
  if (pokrov::service::IsConnectCommand(command) || command == Command::kDisconnect ||
      command == Command::kStageProfile || command == Command::kStageBoundProfile ||
      command == Command::kInvalidateProfile) {
    if (pending_connect_) pending_connect_->cancel_requested = true;
    if (!pending_connect_bound_) pending_connect_request_id_.clear();
  }
  if (pokrov::service::IsConnectCommand(command)) {
    pending_connect_ = std::move(control);
    pending_connect_request_id_ = std::move(connect_request_id);
    pending_connect_bound_ = command == Command::kConnectWithIdentity;
    pending_connect_promoted_ = false;
  }
  return true;
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  EnsureUserProtocolRegistration();

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  notice_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "space.pokrov/client_notices",
      &flutter::StandardMethodCodec::GetInstance());
  notice_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto* args = MapArguments(call);
        const auto* id = StringArgument(args, "id");
        const auto* title = StringArgument(args, "title");
        const auto* body = StringArgument(args, "body");
        if (call.method_name() != "show" || !id || !title || !body) {
          result->NotImplemented();
          return;
        }
        NOTIFYICONDATAW data{};
        data.cbSize = sizeof(data);
        data.hWnd = GetHandle();
        data.uID = next_notice_id_++;
        data.uFlags = NIF_INFO | NIF_ICON | NIF_MESSAGE;
        data.uCallbackMessage = kNoticeMessage;
        data.hIcon = LoadIconW(GetModuleHandle(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
        const auto urgent = args->find(flutter::EncodableValue("urgent"));
        const bool sound = urgent != args->end() && urgent->second == flutter::EncodableValue(true);
        data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME | (sound ? 0 : NIIF_NOSOUND);
        wcsncpy_s(data.szInfoTitle, NoticeText(*title).c_str(), _TRUNCATE);
        wcsncpy_s(data.szInfo, NoticeText(*body).c_str(), _TRUNCATE);
        if (!Shell_NotifyIconW(NIM_ADD, &data)) {
          result->Error("windows_notification", "Cannot show notification");
          return;
        }
        notice_ids_[data.uID] = *id;
        result->Success();
      });
  acquisition_links_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kAcquisitionLinksChannel,
          &flutter::StandardMethodCodec::GetInstance());
  acquisition_links_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "getInitialUri") {
          result->NotImplemented();
          return;
        }
        acquisition_links_ready_ = true;
        if (pending_acquisition_uri_.empty()) {
          result->Success();
          return;
        }
        const auto uri = pending_acquisition_uri_;
        pending_acquisition_uri_.clear();
        result->Success(flutter::EncodableValue(uri));
      });
  windows_shell_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kWindowsShellChannel,
          &flutter::StandardMethodCodec::GetInstance());
  windows_shell_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "readServiceStatus") {
          const auto probe = pokrov::service::ProbeInstalledService();
          flutter::EncodableMap status;
          status[flutter::EncodableValue("state")] = flutter::EncodableValue(
              pokrov::service::ClientStateName(probe.state));
          status[flutter::EncodableValue("available")] =
              flutter::EncodableValue(probe.available);
          status[flutter::EncodableValue("trusted")] =
              flutter::EncodableValue(probe.trusted);
          status[flutter::EncodableValue("compatible")] =
              flutter::EncodableValue(probe.compatible);
          status[flutter::EncodableValue("runtimeReady")] =
              flutter::EncodableValue(probe.runtime_ready);
          result->Success(flutter::EncodableValue(status));
          return;
        }
        if (call.method_name() == "readPreferences") {
          result->Success(ReadPreferences());
          return;
        }
        if (call.method_name() == "updatePreferences") {
          const auto* arguments = std::get_if<flutter::EncodableMap>(
              call.arguments());
          if (arguments == nullptr) {
            result->Error("invalid_arguments", "Preferences are required.");
            return;
          }
          const auto launch_it =
              arguments->find(flutter::EncodableValue("launchAtLogin"));
          const auto close_it =
              arguments->find(flutter::EncodableValue("closeToTray"));
          const auto* launch = launch_it == arguments->end()
                                   ? nullptr
                                   : std::get_if<bool>(&launch_it->second);
          const auto* close = close_it == arguments->end()
                                  ? nullptr
                                  : std::get_if<bool>(&close_it->second);
          if (launch == nullptr || close == nullptr ||
              !WriteLaunchAtLogin(*launch) ||
              !WriteDword(kPokrovPreferencesKey, kCloseToTrayValue, *close)) {
            result->Error("write_failed", "Windows preferences were not saved.");
            return;
          }
          result->Success(ReadPreferences());
          return;
        }
        result->NotImplemented();
      });
  runtime_engine_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kRuntimeEngineChannel,
          &flutter::StandardMethodCodec::GetInstance());
  const HWND runtime_window = GetHandle();
  runtime_tasks_ = std::make_unique<RuntimeTaskRunner>([runtime_window] {
    ::PostMessageW(runtime_window, kRuntimeCompletionMessage, 0, 0);
  });
  for (auto& worker : candidate_tasks_) {
    worker = std::make_unique<RuntimeTaskRunner>([runtime_window] {
      ::PostMessageW(runtime_window, kRuntimeCompletionMessage, 0, 0);
    });
  }
  runtime_engine_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        using pokrov::service::Command;
        auto reply = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(std::move(result));
        const auto snapshot_call = [this, reply](Command command, std::string body,
                                                std::string expected) {
          if (QueueRuntime(command, std::move(body),
              [this, reply, command, expected = std::move(expected)](auto snapshot) mutable {
                if (command == Command::kStageProfile || command == Command::kStageBoundProfile) {
                  const auto failure = pokrov::service::ConfirmStagedProfile(
                      snapshot, expected, expected_profile_digest_);
                  if (!failure.empty()) {
                    reply->Error(failure, "Windows service did not accept the profile.");
                    return;
                  }
                } else if (command == Command::kInvalidateProfile && snapshot.command_accepted) {
                  expected_profile_digest_.clear();
                } else if (command == Command::kStatus) {
                  // Completions run in service order, including a stage queued before this read.
                  expected = expected_profile_digest_;
                }
                if (command == Command::kDisconnect &&
                    pokrov::service::ClearExplicitStopProfileIntent(
                        snapshot, expected, expected_profile_digest_)) {
                  expected.clear();
                }
                reply->Success(RuntimeSnapshotValue(std::move(snapshot), expected));
              })) return true;
          reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return false;
        };
        if (call.method_name() == "runtimeEngine.deviceName") {
          const auto model = DeviceModelName();
          reply->Success(model.empty() ? flutter::EncodableValue()
                                       : flutter::EncodableValue(model));
          return;
        }
        if (call.method_name() == "runtimeEngine.observeNetworkContext") {
          const auto respond = [reply](const std::string& status, const std::string& network_class = "unknown") {
            reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                {flutter::EncodableValue("status"), flutter::EncodableValue(status)},
                {flutter::EncodableValue("network_class"), flutter::EncodableValue(network_class)},
            }));
          };
          const auto* arguments = MapArguments(call);
          const auto* base = StringArgument(arguments, "apiBaseUrl");
          const auto* token = StringArgument(arguments, "sessionToken");
          const auto* version = StringArgument(arguments, "appVersion");
          const auto* profile = StringArgument(arguments, "profileRevision");
          const auto* phase = StringArgument(arguments, "runtimePhase");
          const auto* run = StringArgument(arguments, "reportRunId");
          if (arguments == nullptr || arguments->size() != 6 || base == nullptr || token == nullptr ||
              version == nullptr || profile == nullptr || phase == nullptr || run == nullptr) {
            respond("unavailable");
            return;
          }
          std::string host;
          for (const std::string owned : {"api.pokrov.space", "app.pokrov.space"}) {
            const auto url = "https://" + owned;
            if (*base == url || *base == url + "/" || *base == url + ":443" || *base == url + ":443/") host = owned;
          }
          const auto body = pokrov::service::EncodeNetworkObservation({host, *token, *version, *profile, *phase, *run});
          if (body.empty()) { respond("unavailable"); return; }
          if (!BeginNetworkObservation()) { respond("skipped"); return; }
          if (!QueueRuntime(Command::kObserveNetworkContext, body, [respond](auto snapshot) {
                respond(snapshot.command_accepted && !snapshot.network_observation_status.empty()
                            ? snapshot.network_observation_status : "unavailable",
                        snapshot.command_accepted && !snapshot.candidate_network_class.empty()
                            ? snapshot.candidate_network_class : "unknown");
              })) respond("unavailable");
          return;
        }
        if (call.method_name() == "runtimeEngine.snapshot") {
          snapshot_call(Command::kStatus, "", expected_profile_digest_);
          return;
        }
        if (call.method_name() == "runtimeEngine.candidateNetwork") {
          if (!QueueRuntime(Command::kReadCandidateNetwork, "", [this, reply](auto snapshot) {
                if (snapshot.command_accepted && pending_candidates_.empty()) {
                  candidate_settlement_lost_ = false;
                }
                const auto available = HasDefaultUplink();
                const auto captive = HasCaptivePortal();
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("selection_key"), snapshot.candidate_selection_key.empty()
                        ? flutter::EncodableValue() : flutter::EncodableValue(snapshot.candidate_selection_key)},
                    {flutter::EncodableValue("context_ref"), snapshot.transport_network_context_ref.empty()
                        ? flutter::EncodableValue() : flutter::EncodableValue(snapshot.transport_network_context_ref)},
                    {flutter::EncodableValue("network_class"), snapshot.candidate_network_class.empty()
                        ? flutter::EncodableValue() : flutter::EncodableValue(snapshot.candidate_network_class)},
                    {flutter::EncodableValue("ipv6_available"), snapshot.candidate_ipv6_available.has_value()
                        ? flutter::EncodableValue(*snapshot.candidate_ipv6_available) : flutter::EncodableValue()},
                    {flutter::EncodableValue("network_available"), available.has_value()
                        ? flutter::EncodableValue(*available) : flutter::EncodableValue()},
                    {flutter::EncodableValue("captive_portal"), captive.has_value()
                        ? flutter::EncodableValue(*captive) : flutter::EncodableValue()},
                }));
              })) reply->Error("runtime_busy", "Network observation unavailable.");
          return;
        }
        if (call.method_name() == "runtimeEngine.probeCandidate") {
          if (candidate_settlement_lost_) {
            reply->Error("candidate_probe_unconfirmed", "A previous candidate completion is unavailable.");
            return;
          }
          const auto* arguments = MapArguments(call);
          const auto* id = StringArgument(arguments, "probeId");
          const auto* config = StringArgument(arguments, "configContent");
          const auto* network = StringArgument(arguments, "expectedNetworkContext");
          const auto timeout = ElapsedArgument(arguments, "timeoutMs");
          if (arguments == nullptr || arguments->size() != 4 || id == nullptr || config == nullptr ||
              network == nullptr || !timeout || *timeout > 60000) {
            reply->Error("invalid_probe_request", "Candidate probe parameters are required.");
            return;
          }
          const auto body = pokrov::service::EncodeCandidateProbe({*id, static_cast<std::uint32_t>(*timeout), *network, *config});
          if (body.empty() || pending_candidates_.count(*id) != 0) {
            reply->Error("invalid_probe_request", "Candidate probe identity is invalid or active.");
            return;
          }
          std::array<bool, 4> used{};
          for (const auto& entry : pending_candidates_) used[entry.second.worker] = true;
          const auto free = std::find(used.begin(), used.end(), false);
          if (free == used.end()) {
            reply->Error("runtime_busy", "Four candidate probes are already active.");
            return;
          }
          const auto slot = static_cast<std::size_t>(free - used.begin());
          auto control = std::make_shared<pokrov::service::ServiceCallControl>();
          pending_candidates_.emplace(*id, PendingCandidate{control, slot, {}});
          if (!candidate_tasks_[slot]->Submit(Command::kProbeCandidate, body, control,
              [this, reply, id = *id](auto snapshot) {
                auto found = pending_candidates_.find(id);
                if (found == pending_candidates_.end()) return;
                const bool settled = snapshot.command_accepted && !snapshot.candidate_probe_json.empty();
                if (!settled) candidate_settlement_lost_ = true;
                auto completions = std::move(found->second.cancellation_completions);
                pending_candidates_.erase(found);
                if (settled) reply->Success(flutter::EncodableValue(snapshot.candidate_probe_json));
                else reply->Error("candidate_probe_unconfirmed", "Candidate probe completion is unavailable.");
                for (auto& complete : completions) complete(settled);
              })) {
            pending_candidates_.erase(*id);
            reply->Error("runtime_busy", "Candidate probe worker unavailable.");
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.cancelCandidateProbe") {
          const auto* arguments = MapArguments(call);
          const auto* id = StringArgument(arguments, "probeId");
          if (arguments == nullptr || arguments->size() != 1 || id == nullptr || !pokrov::service::IsCandidateProbeId(*id)) {
            reply->Error("invalid_probe_request", "Candidate probe identity is required.");
            return;
          }
          const auto found = pending_candidates_.find(*id);
          if (found == pending_candidates_.end()) {
            if (candidate_settlement_lost_) reply->Error("candidate_probe_unconfirmed", "Candidate settlement is unavailable.");
            else reply->Success();
            return;
          }
          found->second.control->cancel_requested = true;
          found->second.cancellation_completions.push_back([reply](bool settled) {
            if (settled) reply->Success();
            else reply->Error("candidate_probe_unconfirmed", "Candidate cancellation did not settle.");
          });
          return;
        }
        if (call.method_name() == "runtimeEngine.clockSnapshot") {
          if (!QueueRuntime(Command::kReadBootClock, "", [reply](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible || snapshot.boot_clock_json.empty()) {
                  reply->Error("runtime_clock_unavailable", "System clock unavailable.");
                  return;
                }
                reply->Success(flutter::EncodableValue(snapshot.boot_clock_json));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.transportNetworkContext") {
          if (!QueueRuntime(Command::kReadTransportNetworkContext, "", [reply](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible ||
                    !pokrov::service::IsTransportNetworkContextRef(snapshot.transport_network_context_ref)) {
                  reply->Error("network_context_unavailable", "Network context unavailable.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("network_context_ref"), flutter::EncodableValue(snapshot.transport_network_context_ref)},
                }));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.revokeRoutingCatalog") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          if (arguments == nullptr || arguments->size() != 1 || profile == nullptr ||
              !pokrov::service::IsProfileDigest(*profile)) {
            reply->Error("invalid_catalog_revocation", "Invalid catalog revocation.");
            return;
          }
          if (!QueueRuntime(Command::kRevokeRoutingCatalog, *profile,
              [reply, profile = *profile](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("catalog_revoke_unconfirmed", "Catalog revocation was not confirmed.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("revoked"), flutter::EncodableValue(snapshot.routing_catalog_found)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.revokeRoutingCatalogService") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* service = StringArgument(arguments, "serviceId");
          if (arguments == nullptr || arguments->size() != 2 || profile == nullptr || service == nullptr ||
              !pokrov::service::IsRoutingCatalogServiceRevocation(*profile + ":" + *service)) {
            reply->Error("invalid_catalog_revocation", "Invalid service revocation.");
            return;
          }
          if (!QueueRuntime(Command::kRevokeRoutingCatalogService, *profile + ":" + *service,
              [reply, profile = *profile, service = *service](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("catalog_revoke_unconfirmed", "Service revocation was not confirmed.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("serviceId"), flutter::EncodableValue(service)},
                    {flutter::EncodableValue("revoked"), flutter::EncodableValue(snapshot.routing_catalog_found)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.readSmartAccessRestrictions") {
          if (call.arguments() != nullptr && !std::holds_alternative<std::monostate>(*call.arguments())) {
            reply->Error("smart_access_restriction_read_invalid", "Invalid restriction recovery request.");
            return;
          }
          if (!QueueRuntime(Command::kReadSmartAccessRestrictions, "", [reply](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible || snapshot.smart_access_restriction_journal.empty()) {
                  reply->Error("smart_access_restriction_read_unconfirmed", "Restriction recovery was not confirmed.",
                               flutter::EncodableValue(snapshot.failure));
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("journalJson"), flutter::EncodableValue(snapshot.smart_access_restriction_journal)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.readSmartAccessLeases") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          if (arguments == nullptr || arguments->size() != 1 || profile == nullptr || !pokrov::service::IsProfileDigest(*profile)) {
            reply->Error("smart_access_lease_read_invalid", "Invalid lease recovery request.");
            return;
          }
          if (!QueueRuntime(Command::kReadSmartAccessLeases, *profile, [reply, profile = *profile](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible || snapshot.smart_access_lease_ids_json.empty()) {
                  reply->Error("smart_access_lease_read_unconfirmed", "Lease recovery was not confirmed.",
                               flutter::EncodableValue(snapshot.failure));
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("leaseIdsJson"), flutter::EncodableValue(snapshot.smart_access_lease_ids_json)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.acknowledgeSmartAccessRestrictions") {
          const auto* arguments = MapArguments(call);
          const auto* digest = StringArgument(arguments, "snapshotSha256");
          if (arguments == nullptr || arguments->size() != 1 || digest == nullptr || !pokrov::service::IsProfileDigest(*digest)) {
            reply->Error("smart_access_restriction_ack_invalid", "Invalid restriction acknowledgement.");
            return;
          }
          if (!QueueRuntime(Command::kAcknowledgeSmartAccessRestrictions, *digest, [reply, digest = *digest](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("smart_access_restriction_ack_unconfirmed", "Restriction acknowledgement was not confirmed.",
                               flutter::EncodableValue(snapshot.failure));
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("snapshotSha256"), flutter::EncodableValue(digest)},
                    {flutter::EncodableValue("acknowledged"), flutter::EncodableValue(snapshot.smart_access_restrictions_acknowledged)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.configureSmartAccessRuntimeControl" ||
            call.method_name() == "runtimeEngine.configureBoundSmartAccessRuntimeControl" ||
            call.method_name() == "runtimeEngine.configureSmartAccessRenewal") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* config = StringArgument(arguments, "configJson");
          const bool bound = call.method_name() == "runtimeEngine.configureBoundSmartAccessRuntimeControl";
          const auto* request_id = StringArgument(arguments, "requestId");
          if (arguments == nullptr || arguments->size() != (bound ? 3 : 2) || profile == nullptr || config == nullptr ||
              (bound && (request_id == nullptr || !IsConnectRequestId(*request_id))) ||
              !pokrov::service::IsSmartAccessRuntimeControl(*profile + "|" + *config)) {
            reply->Error("invalid_smart_access_runtime_control", "Invalid runtime control request.");
            return;
          }
          std::string body = *profile + "|" + *config;
          std::string id;
          if (bound) {
            if (!pending_connect_bound_ || !pending_connect_ || pending_connect_request_id_ != *request_id ||
                !pending_connect_->completed || pending_connect_->cancel_requested) {
              reply->Error("connect_owner_changed", "Runtime control owner is unavailable.");
              return;
            }
            std::string target;
            {
              std::lock_guard<std::mutex> guard(pending_connect_->cancellation_lock);
              target = pending_connect_->bound_cancellation_target;
            }
            if (!pokrov::service::DecodeCancellationTarget(target)) {
              reply->Error("connect_owner_changed", "Runtime control owner is unavailable.");
              return;
            }
            id = *request_id;
            body = target + "|" + body;
          }
          const auto command = bound ? Command::kConfigureBoundSmartAccessRuntimeControl
              : call.method_name() == "runtimeEngine.configureSmartAccessRenewal"
              ? Command::kConfigureSmartAccessRenewal : Command::kConfigureSmartAccessRuntimeControl;
          if (!QueueRuntime(command, std::move(body),
              [this, reply, profile = *profile, id](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible ||
                    (!id.empty() && (!pending_connect_bound_ || !pending_connect_ ||
                      pending_connect_request_id_ != id || pending_connect_->cancel_requested))) {
                  const auto code = snapshot.client_state == pokrov::service::ClientState::kUnavailable ? "service_unavailable" :
                      snapshot.trusted && snapshot.compatible && snapshot.failure != "none" &&
                          snapshot.failure != "service_unavailable"
                      ? snapshot.failure : "smart_access_runtime_control_unconfirmed";
                  if (!id.empty() && code == "smart_access_runtime_control_unconfirmed") {
                    reply->Error(code, "Runtime control was not confirmed.",
                        flutter::EncodableValue(pokrov::service::ClientStateName(snapshot.client_state)));
                  } else {
                    reply->Error(code, "Runtime control was not confirmed.");
                  }
                  return;
                }
                flutter::EncodableMap receipt{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("configured"), flutter::EncodableValue(snapshot.smart_access_runtime_control_configured)}};
                if (!id.empty()) receipt.emplace(flutter::EncodableValue("requestId"), flutter::EncodableValue(id));
                reply->Success(flutter::EncodableValue(std::move(receipt)));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.renewSmartAccessLease") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* expected = StringArgument(arguments, "expectedLeaseId");
          const auto* next = StringArgument(arguments, "nextLeaseId");
          const auto* issued = StringArgument(arguments, "issuedAt");
          const auto* new_until = StringArgument(arguments, "newFlowsUntil");
          const auto* active_until = StringArgument(arguments, "activeFlowsUntil");
          if (arguments == nullptr || arguments->size() != 6 || profile == nullptr || expected == nullptr ||
              next == nullptr || issued == nullptr || new_until == nullptr || active_until == nullptr) {
            reply->Error("invalid_smart_access_renewal", "Invalid lease renewal.");
            return;
          }
          const auto body = pokrov::service::EncodeSmartAccessRenewal({*profile, *expected, *next, *issued, *new_until, *active_until});
          if (body.empty()) {
            reply->Error("invalid_smart_access_renewal", "Invalid lease renewal.");
            return;
          }
          if (!QueueRuntime(Command::kRenewSmartAccessLease, body,
              [reply, profile = *profile, expected = *expected, next = *next](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("smart_access_renewal_unconfirmed", "Lease renewal was not confirmed.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("expectedLeaseId"), flutter::EncodableValue(expected)},
                    {flutter::EncodableValue("nextLeaseId"), flutter::EncodableValue(next)},
                    {flutter::EncodableValue("renewed"), flutter::EncodableValue(snapshot.smart_access_lease_renewed)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.revokeSmartAccessLease") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* lease = StringArgument(arguments, "leaseId");
          const auto* terminate = BoolArgument(arguments, "terminateActive");
          if (arguments == nullptr || arguments->size() != 3 || profile == nullptr ||
              lease == nullptr || terminate == nullptr) {
            reply->Error("invalid_smart_access_revocation", "Invalid lease revocation.");
            return;
          }
          const auto body = pokrov::service::EncodeSmartAccessRevocation({*profile, *lease, *terminate});
          if (body.empty()) {
            reply->Error("invalid_smart_access_revocation", "Invalid lease revocation.");
            return;
          }
          if (!QueueRuntime(Command::kRevokeSmartAccessLease, body,
              [reply, profile = *profile, lease = *lease](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("smart_access_revoke_unconfirmed", "Lease revocation was not confirmed.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("leaseId"), flutter::EncodableValue(lease)},
                    {flutter::EncodableValue("revoked"), flutter::EncodableValue(snapshot.smart_access_lease_found)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.revokeSmartAccessPolicy") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* terminate = BoolArgument(arguments, "terminateActive");
          if (arguments == nullptr || arguments->size() != 2 || profile == nullptr ||
              terminate == nullptr || !pokrov::service::IsProfileDigest(*profile)) {
            reply->Error("invalid_smart_access_revocation", "Invalid policy revocation.");
            return;
          }
          if (!QueueRuntime(Command::kRevokeSmartAccessPolicy, *profile + (*terminate ? ":1" : ":0"),
              [reply, profile = *profile, terminate = *terminate](auto snapshot) {
                if (!snapshot.command_accepted || !snapshot.compatible) {
                  reply->Error("smart_access_revoke_unconfirmed", "Policy revocation was not confirmed.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("profileDigest"), flutter::EncodableValue(profile)},
                    {flutter::EncodableValue("terminateActive"), flutter::EncodableValue(terminate)},
                    {flutter::EncodableValue("revoked"), flutter::EncodableValue(snapshot.smart_access_lease_found)}}));
              })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.crashDiagnostics") {
          if (!QueueRuntime(Command::kDiagnosticState, "", [reply](auto snapshot) {
            if (!snapshot.command_accepted) {
              reply->Error("crash_diagnostics_unavailable", "Crash diagnostics could not be read.");
              return;
            }
            flutter::EncodableList records;
            for (const auto& record : snapshot.crash_diagnostics) {
              records.emplace_back(flutter::EncodableMap{
                  {flutter::EncodableValue("occurred_at_unix_ms"), flutter::EncodableValue(record.occurred_at_unix_ms)},
                  {flutter::EncodableValue("error_code"), flutter::EncodableValue(record.error_code)},
                  {flutter::EncodableValue("signature"), flutter::EncodableValue(record.signature)}});
            }
            reply->Success(flutter::EncodableValue(records));
          })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.initialize") {
          snapshot_call(Command::kInitialize, "", expected_profile_digest_);
          return;
        }
        if (call.method_name() == "runtimeEngine.configureRecoveryProfiles" ||
            call.method_name() == "runtimeEngine.configureRecoveryAccess") {
          const bool grant = call.method_name() == "runtimeEngine.configureRecoveryAccess";
          const auto command = grant ? Command::kConfigureRecoveryAccess : Command::kConfigureRecoveryProfiles;
          const auto* body = StringArgument(MapArguments(call), grant ? "grant" : "bundle");
          if (!body || body->size() > pokrov::service::kMaxBodySize ||
              !QueueRuntime(command, *body, [reply](auto snapshot) {
                reply->Success(flutter::EncodableValue(snapshot.command_accepted));
              })) reply->Success(flutter::EncodableValue(false));
          return;
        }
        if (call.method_name() == "runtimeEngine.stageManagedProfile" ||
            call.method_name() == "runtimeEngine.replaceManagedProfile") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "configPayload");
          const auto* service_profile_bundle =
              StringArgument(arguments, "serviceProfileBundle");
          const auto* disable_memory_limit =
              BoolArgument(arguments, "disableMemoryLimit");
          const auto* materialized =
              BoolArgument(arguments, "materializedForRuntime");
          const auto* requires_bound_connect =
              BoolArgument(arguments, "requiresBoundConnect");
          const bool replace = call.method_name() == "runtimeEngine.replaceManagedProfile";
          const auto* request_id = StringArgument(arguments, "requestId");
          if (profile == nullptr || disable_memory_limit == nullptr ||
              materialized == nullptr || !*materialized ||
              requires_bound_connect == nullptr || (replace && (*requires_bound_connect ||
                  request_id == nullptr || !IsConnectRequestId(*request_id)))) {
            reply->Error("invalid_arguments",
                          "A materialized managed profile is required.");
            return;
          }
          const std::string& service_profile =
              service_profile_bundle == nullptr ? *profile
                                                : *service_profile_bundle;
          const std::string body =
              (*disable_memory_limit ? "1\n" : "0\n") + service_profile;
          const auto expected = pokrov::service::ProfileDigest(body);
          const auto* persisted_digest = StringArgument(arguments, "expectedProfileDigest");
          if (persisted_digest != nullptr && *persisted_digest != expected) {
            reply->Error("profile_identity_mismatch", "Prepared profile identity changed.");
            return;
          }
          if (replace) {
            if (QueueRuntime(Command::kReplaceManagedProfile, body,
                [this, reply, expected, previous = expected_profile_digest_, id = *request_id](auto snapshot) {
                  if (pending_connect_request_id_ == id && expected_profile_digest_ == expected &&
                      pokrov::service::PreviousProfileSurvived(snapshot, previous)) {
                    expected_profile_digest_ = previous;
                  }
                  // A rejected replacement cannot pass as a successful apply.
                  reply->Success(RuntimeSnapshotValue(std::move(snapshot), expected));
                }, *request_id)) expected_profile_digest_ = expected;
            else reply->Error("runtime_busy", "Protected handoff was not dispatched.");
            return;
          }
          snapshot_call(*requires_bound_connect ? Command::kStageBoundProfile
                                                : Command::kStageProfile, body, expected);
          return;
        }
        if (call.method_name() == "runtimeEngine.invalidateManagedProfile") {
          snapshot_call(Command::kInvalidateProfile, "", "");
          return;
        }
        if (call.method_name() == "runtimeEngine.connectWithCoreIdentity") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          const auto* core = StringArgument(arguments, "expectedCoreModuleSha256");
          const auto* profile = StringArgument(arguments, "expectedProfileDigest");
          const auto* network = StringArgument(arguments, "expectedNetworkContextRef");
          const auto* boot = StringArgument(arguments, "bootRef");
          const auto started = ElapsedArgument(arguments, "startedElapsedMs");
          const auto deadline = ElapsedArgument(arguments, "deadlineElapsedMs");
          if (arguments == nullptr || arguments->size() != 7 || request_id == nullptr ||
              !IsConnectRequestId(*request_id) || *request_id == pending_connect_request_id_ ||
              core == nullptr || profile == nullptr || boot == nullptr || network == nullptr || !started || !deadline) {
            reply->Error("invalid_connect_request", "Exact connection identity and deadline are required.");
            return;
          }
          const pokrov::service::BoundConnectTarget target{*core, *profile, *boot, *started, *deadline, *network};
          const auto body = pokrov::service::EncodeBoundConnect(target);
          const auto not_dispatched = [reply, id = *request_id] {
            reply->Error("core_identity_connect_not_dispatched", "Connection request was not dispatched.",
                flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                    {flutter::EncodableValue("settled"), flutter::EncodableValue(true)},
                }));
          };
          if (body.empty() || *profile != expected_profile_digest_) {
            not_dispatched();
            return;
          }
          if (!QueueRuntime(Command::kConnectWithIdentity, body,
              [this, reply, id = *request_id, target](auto snapshot) {
                if (pending_connect_request_id_ != id || !pending_connect_ || pending_connect_->cancel_requested) {
                  reply->Error("operation_cancelled", "Connection request was cancelled.");
                  return;
                }
                if (!snapshot.command_accepted || !snapshot.running ||
                    snapshot.core_module_sha256 != target.core_module_sha256 ||
                    snapshot.effective_profile_digest != target.profile_digest) {
                  // Preserve only the closed negative receipt before exact
                  // cancellation can replace the service's primary failure.
                  // Service parsing already allowlists phase/failure tokens.
                  flutter::EncodableMap failure_details{
                          {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                          {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                          {flutter::EncodableValue("operation"), flutter::EncodableValue("core_connect")},
                          {flutter::EncodableValue("nativePhase"), flutter::EncodableValue(snapshot.phase)},
                          {flutter::EncodableValue("failureKind"), flutter::EncodableValue(
                              snapshot.trusted && snapshot.compatible && snapshot.failure != "none"
                                  ? snapshot.failure : "runtime_failure")},
                          {flutter::EncodableValue("moduleMatches"), flutter::EncodableValue(
                              snapshot.core_module_sha256 == target.core_module_sha256)},
                          {flutter::EncodableValue("profileMatches"), flutter::EncodableValue(
                              snapshot.staged_profile_digest == target.profile_digest ||
                              snapshot.effective_profile_digest == target.profile_digest)},
                  };
                  if (snapshot.trusted && snapshot.compatible &&
                      snapshot.core_module_sha256 == target.core_module_sha256 &&
                      (snapshot.staged_profile_digest == target.profile_digest ||
                       snapshot.effective_profile_digest == target.profile_digest) &&
                      snapshot.failure.rfind("core_egress_", 0) == 0 &&
                      snapshot.egress_failure_observation) {
                    failure_details[flutter::EncodableValue("egressProbeObservation")] =
                        EgressProbeObservationValue(*snapshot.egress_failure_observation);
                  }
                  reply->Error("core_identity_connect_failed", "Service did not acknowledge this connection.",
                      flutter::EncodableValue(failure_details));
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                    {flutter::EncodableValue("snapshot"), RuntimeSnapshotValue(std::move(snapshot), target.profile_digest)},
                }));
              }, *request_id)) {
            not_dispatched();
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.promoteBoundTransportLease") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* lease = StringArgument(arguments, "endpointLeaseRef");
          const auto* issued = StringArgument(arguments, "issuedAt");
          const auto* new_until = StringArgument(arguments, "newFlowsUntil");
          const auto* active_until = StringArgument(arguments, "activeFlowsUntil");
          if (arguments == nullptr || arguments->size() != 6 || request_id == nullptr ||
              profile == nullptr || lease == nullptr || issued == nullptr || new_until == nullptr ||
              active_until == nullptr || !pending_connect_bound_ || !pending_connect_ ||
              pending_connect_request_id_ != *request_id || !pending_connect_->completed ||
              pending_connect_->cancel_requested || *profile != expected_profile_digest_) {
            reply->Error("transport_lease_handoff_unavailable", "Bound connection unavailable.");
            return;
          }
          std::string encoded_target;
          {
            std::lock_guard<std::mutex> guard(pending_connect_->cancellation_lock);
            encoded_target = pending_connect_->bound_cancellation_target;
          }
          const auto target = pokrov::service::DecodeCancellationTarget(encoded_target);
          const auto body = target ? pokrov::service::EncodeTransportLeasePromotion(
              pokrov::service::TransportLeasePromotion{*target, *profile, *lease,
                  *issued, *new_until, *active_until}) : "";
          if (body.empty()) {
            reply->Error("invalid_transport_lease_handoff", "Invalid transport lease.");
            return;
          }
          if (!QueueRuntime(Command::kPromoteTransportLease, body,
              [this, reply, id = *request_id, profile = *profile](auto snapshot) {
                if (pending_connect_request_id_ != id || !pending_connect_bound_ || !pending_connect_ ||
                    pending_connect_->cancel_requested || !snapshot.command_accepted ||
                    !snapshot.compatible || !snapshot.running || !snapshot.core_egress_validated ||
                    !snapshot.transport_proof_state_available || snapshot.transport_proof_pending ||
                    snapshot.effective_profile_digest != profile) {
                  reply->Error("transport_lease_handoff_unconfirmed", "Transport lease unavailable.");
                  return;
                }
                pending_connect_promoted_ = true;
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                    {flutter::EncodableValue("snapshot"), RuntimeSnapshotValue(std::move(snapshot), profile)},
                }));
              })) {
            reply->Error("transport_lease_handoff_unavailable", "Runtime request queue unavailable.");
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.revokeBoundTransportLease") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          const auto* profile = StringArgument(arguments, "profileDigest");
          const auto* lease = StringArgument(arguments, "endpointLeaseRef");
          const auto* terminate = BoolArgument(arguments, "terminateActive");
          if (arguments == nullptr || arguments->size() != 4 || request_id == nullptr ||
              profile == nullptr || lease == nullptr || terminate == nullptr ||
              !pending_connect_bound_ || !pending_connect_ ||
              pending_connect_request_id_ != *request_id || !pending_connect_->completed ||
              pending_connect_->cancel_requested || *profile != expected_profile_digest_) {
            reply->Error("transport_lease_revocation_unavailable", "Bound connection unavailable.");
            return;
          }
          std::string encoded_target;
          {
            std::lock_guard<std::mutex> guard(pending_connect_->cancellation_lock);
            encoded_target = pending_connect_->bound_cancellation_target;
          }
          const auto target = pokrov::service::DecodeCancellationTarget(encoded_target);
          const auto body = target ? pokrov::service::EncodeTransportLeaseRevocation(
              pokrov::service::TransportLeaseRevocation{*target, *profile, *lease, *terminate}) : "";
          if (body.empty()) {
            reply->Error("invalid_transport_lease_revocation", "Invalid transport lease.");
            return;
          }
          if (!QueueRuntime(Command::kRevokeTransportLease, body,
              [this, reply, id = *request_id, profile = *profile, terminal = *terminate](auto snapshot) {
                if (pending_connect_request_id_ != id || !pending_connect_bound_ || !pending_connect_ ||
                    pending_connect_->cancel_requested || !snapshot.command_accepted ||
                    !snapshot.compatible || !snapshot.running || snapshot.core_egress_validated ||
                    (terminal && (!snapshot.transport_proof_state_available || !snapshot.transport_proof_pending ||
                                  !snapshot.transport_lease_state_available || snapshot.transport_lease_active)) ||
                    snapshot.effective_profile_digest != profile) {
                  reply->Error("transport_lease_revocation_unconfirmed", "Transport lease unavailable.");
                  return;
                }
                reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                    {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                    {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                    {flutter::EncodableValue("snapshot"), RuntimeSnapshotValue(std::move(snapshot), profile)},
                }));
              })) {
            reply->Error("transport_lease_revocation_unavailable", "Runtime request queue unavailable.");
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.connect") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          if (arguments == nullptr || arguments->size() != 1 || request_id == nullptr ||
              !IsConnectRequestId(*request_id) || *request_id == pending_connect_request_id_) {
            reply->Error("invalid_connect_request", "A fresh connection request ID is required.");
            return;
          }
          if (!QueueRuntime(Command::kConnect, expected_profile_digest_,
              [reply, expected = expected_profile_digest_](auto snapshot) {
                reply->Success(RuntimeSnapshotValue(std::move(snapshot), expected));
              }, *request_id)) {
            reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.cancelAndConfirmConnectStopped") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          if (arguments == nullptr || arguments->size() != 1 || request_id == nullptr || !IsConnectRequestId(*request_id)) {
            reply->Error("invalid_connect_request", "A connection request ID is required.");
            return;
          }
          const auto respond = [reply, id = *request_id](bool settled) {
            reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                {flutter::EncodableValue("settled"), flutter::EncodableValue(settled)},
            }));
          };
          if (!pending_connect_bound_ || !pending_connect_ || pending_connect_request_id_ != *request_id) {
            respond(stopped_connect_request_id_ == *request_id);
            return;
          }
          const auto owner = pending_connect_;
          owner->cancel_requested = true;
          if (!runtime_tasks_ || !runtime_tasks_->Submit(Command::kCancelConnectAndConfirm, "", owner,
              [this, owner, respond, id = *request_id, intent = expected_profile_digest_](auto snapshot) {
                if (!snapshot.command_accepted) {
                  respond(false);
                  return;
                }
                if (snapshot.connect_stopped && pending_connect_ == owner) {
                  if (expected_profile_digest_ == intent) {
                    pokrov::service::ClearStoppedProfileIntent(snapshot, expected_profile_digest_);
                  }
                  stopped_connect_request_id_ = id;
                  pending_connect_.reset();
                  pending_connect_request_id_.clear();
                  pending_connect_bound_ = false;
                  pending_connect_promoted_ = false;
                }
                respond(snapshot.connect_stopped);
              })) {
            reply->Error("connect_cancel_unconfirmed", "Cancellation queue is unavailable.");
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.cancelConnectRequest") {
          const auto* arguments = MapArguments(call);
          const auto* request_id = StringArgument(arguments, "requestId");
          if (arguments == nullptr || arguments->size() != 1 || request_id == nullptr ||
              !IsConnectRequestId(*request_id)) {
            reply->Error("invalid_connect_request", "A connection request ID is required.");
            return;
          }
          if (pending_connect_bound_ && pending_connect_ && *request_id == pending_connect_request_id_) {
            const auto owner = pending_connect_;
            owner->cancel_requested = true;
            // The atomic flag reaches an in-flight call immediately. This
            // queued exact lookup also handles an already completed response.
            if (!runtime_tasks_ || !runtime_tasks_->Submit(Command::kCancel, "", owner,
                [reply, id = *request_id](auto snapshot) {
                  if (!snapshot.command_accepted) {
                    reply->Error("connect_cancel_unconfirmed", "Service cancellation was not acknowledged.");
                    return;
                  }
                  // ACK only admits cancellation. The exact settlement call
                  // must confirm restoration before this bound owner retires.
                  reply->Success(flutter::EncodableValue(flutter::EncodableMap{
                      {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
                      {flutter::EncodableValue("requestId"), flutter::EncodableValue(id)},
                      {flutter::EncodableValue("cancelled"), flutter::EncodableValue(true)},
                  }));
                })) {
              reply->Error("connect_cancel_unconfirmed", "Cancellation queue is unavailable.");
            }
            return;
          }
          const bool accepted = pending_connect_ != nullptr &&
              *request_id == pending_connect_request_id_ && !pending_connect_->completed.load();
          if (accepted) pending_connect_->cancel_requested = true;
          reply->Success(flutter::EncodableValue(flutter::EncodableMap{
              {flutter::EncodableValue("schema"), flutter::EncodableValue(1)},
              {flutter::EncodableValue("requestId"), flutter::EncodableValue(*request_id)},
              {flutter::EncodableValue("cancelled"), flutter::EncodableValue(accepted)},
          }));
          return;
        }
        if (call.method_name() == "runtimeEngine.disconnect") {
          snapshot_call(Command::kDisconnect, "", expected_profile_digest_);
          return;
        }
        if (call.method_name() == "runtimeEngine.applyWarp") {
          const auto* arguments = MapArguments(call);
          const auto* profile = StringArgument(arguments, "configPayload");
          const auto* service_profile_bundle =
              StringArgument(arguments, "serviceProfileBundle");
          if (profile == nullptr) {
            reply->Error("invalid_arguments", "A managed profile is required.");
            return;
          }
          const std::string body =
              "0\n" + (service_profile_bundle == nullptr
                           ? *profile : *service_profile_bundle);
          const auto expected = pokrov::service::ProfileDigest(body);
          if (!QueueRuntime(Command::kStageProfile, body, [reply](auto snapshot) {
          flutter::EncodableMap values;
          values[flutter::EncodableValue("applied")] =
              flutter::EncodableValue(snapshot.command_accepted);
          values[flutter::EncodableValue("effectiveAt")] =
              flutter::EncodableValue(snapshot.command_accepted
                                           ? "next_connect"
                                           : "none");
          values[flutter::EncodableValue("fallbackUsed")] =
              flutter::EncodableValue(false);
          if (!snapshot.command_accepted) {
            values[flutter::EncodableValue("reason")] =
                flutter::EncodableValue("runtime_failure");
          }
          reply->Success(flutter::EncodableValue(values));
          })) {
            reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          } else {
            expected_profile_digest_ = expected;
          }
          return;
        }
        if (call.method_name() == "runtimeEngine.connectionSpeedTest" || call.method_name() == "runtimeEngine.checkServices") {
          const bool services = call.method_name() == "runtimeEngine.checkServices";
          const auto* profile = StringArgument(MapArguments(call), "profileDigest");
          if (profile == nullptr || !pokrov::service::IsProfileDigest(*profile)) {
            reply->Error("speed_test_unavailable", "A current tunnel profile is required.");
            return;
          }
          if (!QueueRuntime(services ? Command::kCheckServices : Command::kConnectionSpeedTest, *profile, [reply](auto snapshot) {
                if (snapshot.connection_speed_json.empty()) {
                  reply->Error("route_check_incomplete", "Connection check did not finish.");
                } else {
                  reply->Success(flutter::EncodableValue(snapshot.connection_speed_json));
                }
              })) reply->Error("runtime_busy", "Diagnostic request queue is full.");
          return;
        }
        if (call.method_name() == "runtimeEngine.liveStats") {
          if (!QueueRuntime(Command::kReadTunnelTraffic, "", [reply](auto snapshot) {
            using Value = flutter::EncodableValue;
            flutter::EncodableMap values{{Value("available"), Value(snapshot.command_accepted)}};
            if (snapshot.command_accepted) {
              values[Value("counterState")] = Value("available");
              values[Value("uplinkTotalBytes")] = Value(snapshot.tunnel_up);
              values[Value("downlinkTotalBytes")] = Value(snapshot.tunnel_down);
              values[Value("counterOrigin")] = Value(snapshot.tunnel_started_ms);
              values[Value("sinceMs")] = Value(snapshot.tunnel_started_ms);
              values[Value("protocol")] = Value("sing-box");
            }
            reply->Success(Value(values));
          })) reply->Error("runtime_busy", "Runtime request queue is full or shutting down.");
          return;
        }
        if (call.method_name() == "runtimeEngine.pushToken") {
          flutter::EncodableMap values;
          values[flutter::EncodableValue("available")] =
              flutter::EncodableValue(false);
          reply->Success(flutter::EncodableValue(values));
          return;
        }
        reply->NotImplemented();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  if (!start_hidden_) {
    flutter_controller_->engine()->SetNextFrameCallback([&]() {
      this->Show();
    });
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  for (auto& entry : pending_candidates_) entry.second.control->cancel_requested = true;
  for (auto& worker : candidate_tasks_) {
    if (worker) worker->Shutdown();
    worker.reset();
  }
  pending_candidates_.clear();
  if (pending_connect_bound_ && pending_connect_ && !pending_connect_promoted_) pending_connect_->cancel_requested = true;
  if (diagnostic_tasks_) {
    diagnostic_tasks_->Shutdown();
    diagnostic_tasks_.reset();
  }
  if (runtime_tasks_) {
    runtime_tasks_->Shutdown();
    runtime_tasks_.reset();
  }
  if (pending_connect_bound_ && pending_connect_ &&
      (!pending_connect_promoted_ || pending_connect_->cancel_requested)) {
    // An unpromoted attempt or explicit stop still needs the exact lookup.
    // An accepted lease stays with the service after this window closes.
    pokrov::service::CancelInstalledServiceConnect(pending_connect_.get());
  }
  pending_connect_.reset();
  pending_connect_request_id_.clear();
  pending_connect_bound_ = false;
  pending_connect_promoted_ = false;
  for (const auto& entry : notice_ids_) {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof(data);
    data.hWnd = GetHandle();
    data.uID = entry.first;
    Shell_NotifyIconW(NIM_DELETE, &data);
  }
  notice_ids_.clear();
  notice_channel_.reset();
  runtime_engine_channel_.reset();
  windows_shell_channel_.reset();
  acquisition_links_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Restart Manager uses these messages during an in-place update. A normal
  // WM_CLOSE can be converted to hide-to-tray by the window-manager plugin.
  if (message == WM_QUERYENDSESSION) {
    return TRUE;
  }
  if (message == WM_ENDSESSION) {
    if (wparam != FALSE) Destroy();
    return 0;
  }
  if (message == kNoticeMessage) {
    const auto item = notice_ids_.find(static_cast<UINT>(wparam));
    if (item == notice_ids_.end() || !notice_channel_) return 0;
    if (lparam == NIN_BALLOONUSERCLICK) {
      ::ShowWindow(hwnd, SW_RESTORE);
      ::SetForegroundWindow(hwnd);
      notice_channel_->InvokeMethod("opened",
          std::make_unique<flutter::EncodableValue>(item->second));
    }
    if (lparam == NIN_BALLOONUSERCLICK || lparam == NIN_BALLOONHIDE || lparam == NIN_BALLOONTIMEOUT) {
      NOTIFYICONDATAW data{};
      data.cbSize = sizeof(data);
      data.hWnd = hwnd;
      data.uID = item->first;
      notice_ids_.erase(item);
      Shell_NotifyIconW(NIM_DELETE, &data);
    }
    return 0;
  }
  if (message == kRuntimeCompletionMessage) {
    for (auto& worker : candidate_tasks_) if (worker) worker->Drain();
    if (runtime_tasks_) runtime_tasks_->Drain();
    if (diagnostic_tasks_) diagnostic_tasks_->Drain();
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_COPYDATA: {
      const auto* payload = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (payload == nullptr ||
          payload->dwData != kPokrovAcquisitionCopyData ||
          payload->lpData == nullptr) {
        break;
      }
      const auto activation = pokrov::activation::Decode(
          payload->lpData, static_cast<std::size_t>(payload->cbData));
      if (!activation.has_value()) {
        break;
      }
      if (activation->command ==
          pokrov::activation::Command::kAcquisitionContinue) {
        if (acquisition_links_channel_ && acquisition_links_ready_) {
          acquisition_links_channel_->InvokeMethod(
              "uriChanged",
              std::make_unique<flutter::EncodableValue>(activation->payload));
        } else {
          pending_acquisition_uri_ = activation->payload;
        }
      }
      ::ShowWindow(GetHandle(), SW_RESTORE);
      ::SetForegroundWindow(GetHandle());
      return TRUE;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
