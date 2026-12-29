#include "service_local_dpi_json.h"
#include "service_runtime.h"

#include <roapi.h>
#include <windows.data.json.h>
#include <wrl.h>
#include <winhttp.h>
#include <algorithm>
#include <iterator>
#include <climits>
#include <cwchar>
#include <set>
#include <cmath>
#include <string_view>

namespace pokrov::service {
namespace {
using Microsoft::WRL::ComPtr;
using namespace ABI::Windows::Data::Json;
using JsonMap = ABI::Windows::Foundation::Collections::IMap<HSTRING, IJsonValue*>;
using JsonVector = ABI::Windows::Foundation::Collections::IVector<IJsonValue*>;

struct HString {
  HSTRING value = nullptr;
  ~HString() { ::WindowsDeleteString(value); }
  bool Set(const wchar_t* text) {
    return SUCCEEDED(::WindowsCreateString(text, static_cast<UINT32>(std::wcslen(text)), &value));
  }
  bool Utf8(const std::string& text) {
    if (text.empty() || text.size() > INT_MAX) return false;
    const int size = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        text.data(), static_cast<int>(text.size()), nullptr, 0);
    if (size == 0) return false;
    std::wstring wide(static_cast<std::size_t>(size), L'\0');
    return ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(),
        static_cast<int>(text.size()), wide.data(), size) == size &&
        SUCCEEDED(::WindowsCreateString(wide.data(), static_cast<UINT32>(size), &value));
  }
  std::string Utf8() const {
    UINT32 length = 0;
    const auto* text = ::WindowsGetStringRawBuffer(value, &length);
    if (length == 0 || length > INT_MAX) return "";
    const int size = ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text,
        static_cast<int>(length), nullptr, 0, nullptr, nullptr);
    if (size == 0) return "";
    std::string result(static_cast<std::size_t>(size), '\0');
    return ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text,
        static_cast<int>(length), result.data(), size, nullptr, nullptr) == size ? result : "";
  }
};

struct JsonApartment {
  HRESULT result = ::RoInitialize(RO_INIT_MULTITHREADED);
  ~JsonApartment() { if (SUCCEEDED(result)) ::RoUninitialize(); }
  bool Ready() const { return SUCCEEDED(result) || result == RPC_E_CHANGED_MODE; }
};

ComPtr<IJsonObject> ParseObject(const std::string& encoded) {
  HString class_name, input;
  ComPtr<IJsonValueStatics> factory;
  ComPtr<IJsonValue> value;
  ComPtr<IJsonObject> object;
  boolean parsed = false;
  if (encoded.size() > 4 * 1024 * 1024 || !class_name.Set(RuntimeClass_Windows_Data_Json_JsonValue) ||
      !input.Utf8(encoded) || FAILED(::RoGetActivationFactory(class_name.value,
          __uuidof(IJsonValueStatics), reinterpret_cast<void**>(factory.GetAddressOf()))) ||
      FAILED(factory->TryParse(input.value, value.GetAddressOf(), &parsed)) || !parsed ||
      FAILED(value->GetObject(object.GetAddressOf()))) return {};
  return object;
}

std::string String(IJsonObject* object, const wchar_t* field) {
  HString name, value;
  return name.Set(field) && SUCCEEDED(object->GetNamedString(name.value, &value.value)) ? value.Utf8() : "";
}

ComPtr<IJsonObject> Object(IJsonObject* object, const wchar_t* field) {
  HString name;
  ComPtr<IJsonObject> result;
  if (!name.Set(field) || FAILED(object->GetNamedObject(name.value, result.GetAddressOf()))) return {};
  return result;
}

ComPtr<IJsonArray> Array(IJsonObject* object, const wchar_t* field) {
  HString name;
  ComPtr<IJsonArray> result;
  if (!name.Set(field) || FAILED(object->GetNamedArray(name.value, result.GetAddressOf()))) return {};
  return result;
}

std::string Encode(IJsonObject* object) {
  ComPtr<IJsonValue> value;
  HString encoded;
  return SUCCEEDED(object->QueryInterface(IID_PPV_ARGS(value.GetAddressOf()))) &&
      SUCCEEDED(value->Stringify(&encoded.value)) ? encoded.Utf8() : "";
}

std::uint64_t UtcTicks() {
  FILETIME value{};
  ::GetSystemTimeAsFileTime(&value);
  return (static_cast<std::uint64_t>(value.dwHighDateTime) << 32) | value.dwLowDateTime;
}

std::uint64_t Expiry(const std::string& value) {
  if (value.size() != 20 || value[4] != '-' || value[7] != '-' || value[10] != 'T' ||
      value[13] != ':' || value[16] != ':' || value[19] != 'Z') return 0;
  auto number = [&](std::size_t start, std::size_t size) -> WORD {
    WORD result = 0;
    for (auto i = start; i < start + size; ++i) {
      if (value[i] < '0' || value[i] > '9') return 0xffff;
      result = static_cast<WORD>(result * 10 + value[i] - '0');
    }
    return result;
  };
  SYSTEMTIME time{};
  time.wYear = number(0, 4); time.wMonth = number(5, 2); time.wDay = number(8, 2);
  time.wHour = number(11, 2); time.wMinute = number(14, 2); time.wSecond = number(17, 2);
  FILETIME file{};
  if (!::SystemTimeToFileTime(&time, &file)) return 0;
  return (static_cast<std::uint64_t>(file.dwHighDateTime) << 32) | file.dwLowDateTime;
}

bool Size(IJsonArray* array, UINT32* size) {
  ComPtr<JsonVector> vector;
  return SUCCEEDED(array->QueryInterface(IID_PPV_ARGS(vector.GetAddressOf()))) && SUCCEEDED(vector->get_Size(size));
}

std::vector<ComPtr<IJsonObject>> Rows(IJsonArray* array) {
  std::vector<ComPtr<IJsonObject>> result;
  UINT32 count = 0;
  if (!array || !Size(array, &count)) return result;
  for (UINT32 i = 0; i < count; ++i) {
    ComPtr<IJsonObject> row;
    if (SUCCEEDED(array->GetObjectAt(i, row.GetAddressOf()))) result.push_back(row);
  }
  return result;
}

std::optional<std::vector<std::string>> Strings(IJsonArray* array) {
  UINT32 count = 0;
  if (!array || !Size(array, &count)) return std::nullopt;
  std::vector<std::string> result;
  for (UINT32 i = 0; i < count; ++i) {
    HString value;
    if (FAILED(array->GetStringAt(i, &value.value))) return std::nullopt;
    result.push_back(value.Utf8());
  }
  return result;
}

bool Fields(IJsonObject* object, UINT32 expected) {
  ComPtr<JsonMap> map;
  UINT32 count = 0;
  return object && SUCCEEDED(object->QueryInterface(IID_PPV_ARGS(map.GetAddressOf()))) &&
      SUCCEEDED(map->get_Size(&count)) && count == expected;
}

bool Number(IJsonObject* object, const wchar_t* field, double expected) {
  HString name;
  double value = 0;
  return object && name.Set(field) && SUCCEEDED(object->GetNamedNumber(name.value, &value)) && value == expected;
}

bool SingleNumber(IJsonObject* object, const wchar_t* field, double expected) {
  const auto array = Array(object, field);
  UINT32 count = 0;
  double value = 0;
  return array && Size(array.Get(), &count) && count == 1 &&
      SUCCEEDED(array->GetNumberAt(0, &value)) && value == expected;
}

ComPtr<IJsonObject> Tagged(const std::vector<ComPtr<IJsonObject>>& rows, const std::string& tag) {
  ComPtr<IJsonObject> result;
  for (const auto& row : rows) if (String(row.Get(), L"tag") == tag) {
    if (result) return {};
    result = row;
  }
  return result;
}

bool IsRtcRoom(IJsonObject* outbound) {
  return String(outbound, L"type") == "vless" && Object(outbound, L"pokrov_room");
}

bool IsBitrixRelay(IJsonObject* outbound) {
  return String(outbound, L"type") == "hysteria2" &&
      String(outbound, L"tag") == "pokrov-bitrix";
}

bool IsVpnProbeTarget(IJsonObject* profile, const std::vector<ComPtr<IJsonObject>>& outbounds,
                      const std::string& tag) {
  const auto target = Tagged(outbounds, tag);
  const auto endpoints = Rows(Array(profile, L"endpoints").Get());
  const auto endpoint = Tagged(endpoints, tag);
  const auto type = target ? String(target.Get(), L"type") : endpoint ? String(endpoint.Get(), L"type") : "";
  return !type.empty() &&
      (endpoint || (type != "direct" && type != "block" && type != "dns" && type != "pokrov-smart-access"));
}

bool ProbeHostMatchesSuffix(std::string_view host, std::string_view suffix) {
  if (suffix.empty() || suffix.size() > host.size()) return false;
  const auto offset = host.size() - suffix.size();
  return host.substr(offset) == suffix && (offset == 0 || host[offset - 1] == '.');
}

bool DirectDoh(IJsonObject* server, const std::string& direct) {
  const auto detour = String(server, L"detour");
  if (!detour.empty() && detour != direct) return false;
  const auto tls = Object(server, L"tls");
  HString insecure_name;
  boolean insecure = false;
  if (tls && insecure_name.Set(L"insecure") && SUCCEEDED(tls->GetNamedBoolean(insecure_name.value, &insecure)) && insecure) return false;
  const auto type = String(server, L"type");
  if (type == "https") {
    const auto path = String(server, L"path");
    HString port_name;
    double port = 443;
    if (port_name.Set(L"server_port")) server->GetNamedNumber(port_name.value, &port);
    return !String(server, L"server").empty() && port == 443 && (path.empty() || path == "/dns-query");
  }
  if ((!type.empty() && type != "legacy") || detour != direct) return false;
  HString address;
  if (!address.Utf8(String(server, L"address"))) return false;
  UINT32 length = 0;
  const auto* url = ::WindowsGetStringRawBuffer(address.value, &length);
  URL_COMPONENTS parts{};
  parts.dwStructSize = sizeof(parts);
  parts.dwHostNameLength = parts.dwUserNameLength = parts.dwPasswordLength =
      parts.dwUrlPathLength = parts.dwExtraInfoLength = static_cast<DWORD>(-1);
  return ::WinHttpCrackUrl(url, length, 0, &parts) && parts.nScheme == INTERNET_SCHEME_HTTPS &&
      parts.nPort == 443 && parts.dwHostNameLength > 0 && parts.dwUserNameLength == 0 &&
      parts.dwPasswordLength == 0 && parts.dwExtraInfoLength == 0 &&
      std::wstring(parts.lpszUrlPath, parts.dwUrlPathLength) == L"/dns-query";
}
}  // namespace

std::optional<WindowsLocalDpiHolderObservation> ReadWindowsLocalDpiHolderObservation(
    const std::string& encoded) {
  if (encoded.empty() || encoded.size() > 512) return std::nullopt;
  JsonApartment apartment;
  if (!apartment.Ready()) return std::nullopt;
  const auto object = ParseObject(encoded);
  ComPtr<JsonMap> map;
  UINT32 size = 0;
  if (!object || FAILED(object.As(&map)) || FAILED(map->get_Size(&size)) ||
      (size != 4 && size != 5 && size != 6)) return std::nullopt;
  WindowsLocalDpiHolderObservation result;
  result.state = String(object.Get(), L"state");
  if (result.state != "unpublished" && result.state != "ready" &&
      result.state != "failed" && result.state != "withdrawn") return std::nullopt;
  if (size >= 5) {
    result.failure_reason = String(object.Get(), L"failure_reason");
    bool known = false;
    for (const auto* reason : {"none", "connect_timeout_ipv4", "connect_timeout_ipv6",
        "connect_error_ipv4", "connect_error_ipv6", "early_read", "early_write"}) {
      known |= result.failure_reason == reason;
    }
    if (!known || (result.state == "failed" && result.failure_reason == "none") ||
        ((result.state == "unpublished" || result.state == "ready") &&
         result.failure_reason != "none")) return std::nullopt;
  }
  HString completed_name;
  boolean completed = false;
  if (!completed_name.Set(L"withdraw_completed") ||
      FAILED(object->GetNamedBoolean(completed_name.value, &completed)) ||
      (completed && result.state != "withdrawn")) return std::nullopt;
  result.withdraw_completed = completed;
  const auto count = [&](const wchar_t* field, std::uint64_t* output) {
    HString name;
    double value = 0;
    if (!name.Set(field) || FAILED(object->GetNamedNumber(name.value, &value)) ||
        !std::isfinite(value) || value < 0 || value > 9007199254740991.0 ||
        std::floor(value) != value) return false;
    *output = static_cast<std::uint64_t>(value);
    return true;
  };
  if (!count(L"local_handoffs", &result.local_handoffs) ||
      !count(L"vpn_handoffs", &result.vpn_handoffs)) return std::nullopt;
  if (size == 6 && !count(L"quic_rejected", &result.quic_rejected)) return std::nullopt;
  return result;
}

bool WindowsLocalDpiRetryableRuntime(const WindowsLocalDpiHolderObservation& observation) {
  return observation.state == "failed" &&
      (observation.failure_reason == "early_read" || observation.failure_reason == "early_write" ||
       observation.failure_reason == "connect_timeout_ipv4" || observation.failure_reason == "connect_error_ipv4");
}

void InvalidateWindowsLocalDpiStrategyHint(
    WindowsLocalDpiStrategyHints& hints, const std::string& network,
    const std::string& service, WindowsLocalDpiStrategy strategy,
    const WindowsLocalDpiHolderObservation& observation) {
  if (observation.state == "failed" ||
      (!observation.failure_reason.empty() && observation.failure_reason != "none")) {
    hints.RecordFailure(network, service, strategy);
  }
}


bool IsWindowsFirstProviderQaRuntimeControl(const std::string& config) {
  JsonApartment apartment;
  if (!apartment.Ready()) return false;
  const auto worker = ParseObject(config);
  return worker && String(worker.Get(), L"platform") == "windows" &&
      String(worker.Get(), L"capability").rfind("saqa1.", 0) == 0;
}

namespace {
bool HasField(IJsonObject* object, const wchar_t* key) {
  HString name;
  ComPtr<IJsonValue> value;
  return object && name.Set(key) && SUCCEEDED(object->GetNamedValue(name.value, value.GetAddressOf()));
}

bool Enabled(IJsonObject* object, const wchar_t* key, bool expected = true) {
  HString name;
  boolean value = false;
  return object && name.Set(key) && SUCCEEDED(object->GetNamedBoolean(name.value, &value)) &&
         static_cast<bool>(value) == expected;
}

bool ProtectedPeer(IJsonObject* row) {
  const auto type = String(row, L"type");
  if ((type != "vless" && type != "hysteria2") || HasField(row, L"pokrov_room") || IsBitrixRelay(row)) return false;
  const auto tls = Object(row, L"tls");
  HString port;
  double value = 0;
  return Enabled(tls.Get(), L"enabled") &&
      (!HasField(tls.Get(), L"insecure") || Enabled(tls.Get(), L"insecure", false)) &&
      !String(row, L"server").empty() && port.Set(L"server_port") &&
      SUCCEEDED(row->GetNamedNumber(port.value, &value)) && value >= 1 && value <= 65535 && value == std::floor(value);
}

// A managed candidate contains one protected exit and possibly one bridge.
// Keep the original exit tag so the app's DNS, process and route rules stay bound.
struct ExitGraph {
  ComPtr<JsonVector> rows;
  ComPtr<IJsonObject> exit, bridge;
  UINT32 exit_index = 0, bridge_index = 0;
};

bool SameVlessExit(IJsonObject* copy, IJsonObject* exit) {
  HString port;
  double value = 0;
  return String(copy, L"type") == "vless" && String(exit, L"type") == "vless" &&
      !String(copy, L"uuid").empty() && String(copy, L"uuid") == String(exit, L"uuid") &&
      String(copy, L"server") == String(exit, L"server") && port.Set(L"server_port") &&
      SUCCEEDED(copy->GetNamedNumber(port.value, &value)) && Number(exit, L"server_port", value);
}

bool UsesExitTags(IJsonObject* config, IJsonObject* route, const std::set<std::string>& tags) {
  for (const auto& rule : Rows(Array(route, L"rules").Get()))
    if (tags.count(String(rule.Get(), L"outbound"))) return true;
  for (const auto& rule : Rows(Array(route, L"rule_set").Get()))
    if (tags.count(String(rule.Get(), L"download_detour"))) return true;
  if (const auto dns = Object(config, L"dns")) {
    for (const auto& server : Rows(Array(dns.Get(), L"servers").Get()))
      if (tags.count(String(server.Get(), L"detour"))) return true;
  }
  return false;
}

bool ReadExitGraph(IJsonObject* config, ExitGraph* graph, bool failed_owner = false) {
  if (!config || HasField(config, L"endpoints")) return false;
  const auto array = Array(config, L"outbounds");
  const auto rows = Rows(array.Get());
  UINT32 count = 0;
  if (!array || !Size(array.Get(), &count) || rows.size() != count ||
      FAILED(array.As(&graph->rows))) return false;
  std::set<std::string> tags, detours;
  for (const auto& row : rows) {
    const auto tag = String(row.Get(), L"tag");
    if (tag.empty() || !tags.insert(tag).second) return false;
    const auto detour = String(row.Get(), L"detour");
    if (!detour.empty()) detours.insert(detour);
  }
  const auto route = Object(config, L"route");
  if (failed_owner && route) {
    const auto selector = Tagged(rows, String(route.Get(), L"final"));
    const auto group = selector && String(selector.Get(), L"type") == "selector"
        ? Tagged(rows, String(selector.Get(), L"default")) : ComPtr<IJsonObject>{};
    if (group && String(group.Get(), L"type") == "urltest" && HasField(group.Get(), L"preferred_outbounds")) {
      // Only a failed, single-exit Auto policy can be replaced as a unit.
      const auto choices = Strings(Array(selector.Get(), L"outbounds").Get());
      if (!choices || choices->empty() || choices->front() != String(group.Get(), L"tag")) return false;
      for (const auto& choice : *choices) {
        const auto target = Tagged(rows, choice);
        if (!target || String(target.Get(), L"type") != "urltest") return false;
      }
      const auto preferred = Strings(Array(group.Get(), L"preferred_outbounds").Get());
      const auto members = Strings(Array(group.Get(), L"outbounds").Get());
      if (!preferred || preferred->size() != 1 || !members) return false;
      const std::set<std::string> paths(members->begin(), members->end());
      if (paths.size() < 2 || !paths.count(preferred->front())) return false;
      const auto direct_key = std::find_if(paths.begin(), paths.end(), [&](const auto& key) {
        const auto row = Tagged(rows, key);
        return row && !HasField(row.Get(), L"detour");
      });
      if (direct_key == paths.end()) return false;
      const auto direct = Tagged(rows, *direct_key);
      if (!ProtectedPeer(direct.Get())) return false;
      auto remove = paths;
      for (const auto& key : paths) {
        if (key == *direct_key) continue;
        const auto path = Tagged(rows, key);
        if (!path || !ProtectedPeer(path.Get()) || !SameVlessExit(direct.Get(), path.Get())) return false;
        const auto hop = String(path.Get(), L"detour");
        const auto bridge = Tagged(rows, hop);
        if (!bridge || paths.count(hop) || !ProtectedPeer(bridge.Get()) || HasField(bridge.Get(), L"detour")) return false;
        remove.insert(hop);
      }
      for (const auto& row : rows) {
        if (String(row.Get(), L"type") != "urltest") continue;
        const auto targets = Strings(Array(row.Get(), L"outbounds").Get());
        if (!targets || !std::all_of(targets->begin(), targets->end(),
            [&](const auto& target) { return paths.count(target); })) return false;
        remove.insert(String(row.Get(), L"tag"));
      }
      if (UsesExitTags(config, route.Get(), remove)) return false;
      UINT32 kept = 0;
      for (const auto& row : rows) {
        const auto type = String(row.Get(), L"type");
        if (remove.count(String(row.Get(), L"tag"))) {
          if (FAILED(graph->rows->RemoveAt(kept))) return false;
          continue;
        }
        if (row.Get() == selector.Get()) {
          graph->exit = selector;
          graph->exit_index = kept;
        } else if (type != "direct" && type != "block" && type != "dns") return false;
        ++kept;
      }
      return graph->exit != nullptr;
    }
  }
  UINT32 direct = count;
  for (UINT32 i = 0; i < count; ++i) {
    auto* row = rows[i].Get();
    const auto type = String(row, L"type");
    if (type == "selector" || type == "urltest" || type == "block" || type == "direct" || type == "dns") continue;
    if (!ProtectedPeer(row)) return false;
    if (detours.count(String(row, L"tag"))) {
      if (graph->bridge || HasField(row, L"detour")) return false;
      graph->bridge = rows[i];
      graph->bridge_index = i;
    } else if (!detours.empty() && !HasField(row, L"detour")) {
      if (direct != count || type != "vless") return false;
      direct = i;
    } else {
      if (graph->exit) return false;
      graph->exit = rows[i];
      graph->exit_index = i;
    }
  }
  if (!graph->exit) return false;
  const auto via = String(graph->exit.Get(), L"detour");
  if (direct != count) {
    // A pinned bridge may retain an unused direct copy of the same exit.
    auto* copy = rows[direct].Get();
    auto* exit = graph->exit.Get();
    const auto tag = String(copy, L"tag");
    if (!graph->bridge || !route || String(route.Get(), L"final") == tag ||
        !SameVlessExit(copy, exit) || UsesExitTags(config, route.Get(), {tag})) return false;
    for (const auto& row : rows) {
      if (String(row.Get(), L"default") == tag) return false;
      if (!HasField(row.Get(), L"outbounds")) continue;
      const auto members = Strings(Array(row.Get(), L"outbounds").Get());
      if (!members || std::find(members->begin(), members->end(), tag) != members->end()) return false;
    }
    if (FAILED(graph->rows->RemoveAt(direct))) return false;
    if (graph->exit_index > direct) --graph->exit_index;
    if (graph->bridge_index > direct) --graph->bridge_index;
  }
  return graph->bridge ? via == String(graph->bridge.Get(), L"tag") : via.empty();
}

// Only the app-generated video paths can be retired independently. Their
// credentials cannot be carried forward from the failed profile.
bool RetireVideoPaths(IJsonObject* config, bool* retired) {
  const auto array = Array(config, L"outbounds");
  const auto rows = Rows(array.Get());
  const auto group = Tagged(rows, "pokrov-youtube");
  if (!group || String(group.Get(), L"type") != "pokrov-youtube") return true;
  const auto route = Object(config, L"route");
  const auto paths = Strings(Array(group.Get(), L"outbounds").Get());
  if (!route || String(route.Get(), L"final") == "pokrov-youtube" || !paths || paths->size() < 2) return false;
  const bool boost = paths->front() == "pokrov-youtube-boost";
  if (boost && paths->size() != 2) return false;
  const auto& base_tag = boost ? paths->back() : paths->front();
  const auto primary = Tagged(rows, base_tag);
  if (!primary || !ProtectedPeer(primary.Get())) return false;
  std::set<std::string> obsolete;
  for (size_t i = 1; i < paths->size(); ++i) {
    const auto key = boost ? "pokrov-youtube-boost" : "pokrov-youtube-path-" + std::to_string(i);
    const auto path = Tagged(rows, key);
    if ((*paths)[boost ? 0 : i] != key || !path || String(path.Get(), L"type") != "vless" || !ProtectedPeer(path.Get())) return false;
    obsolete.insert(key);
    if (HasField(path.Get(), L"detour")) {
      const auto hop = String(path.Get(), L"detour");
      const auto relay = Tagged(rows, hop);
      if (hop != key + "-bridge" || !relay || String(relay.Get(), L"type") != "vless" ||
          !ProtectedPeer(relay.Get()) || HasField(relay.Get(), L"detour")) return false;
      obsolete.insert(hop);
    }
  }
  if (obsolete.count(base_tag) || obsolete.count(String(route.Get(), L"final")) ||
      UsesExitTags(config, route.Get(), obsolete)) return false;
  for (const auto& row : rows) {
    if (row.Get() == group.Get() || obsolete.count(String(row.Get(), L"tag"))) continue;
    if (obsolete.count(String(row.Get(), L"detour"))) return false;
    if (!HasField(row.Get(), L"outbounds")) continue;
    const auto members = Strings(Array(row.Get(), L"outbounds").Get());
    if (!members || std::any_of(members->begin(), members->end(),
        [&](const auto& member) { return obsolete.count(member); })) return false;
  }
  obsolete.insert("pokrov-youtube");
  ComPtr<JsonVector> entries;
  UINT32 count = 0;
  if (!Size(array.Get(), &count) || rows.size() != count || FAILED(array.As(&entries))) return false;
  for (UINT32 i = count; i > 0; --i) {
    if (obsolete.count(String(rows[i - 1].Get(), L"tag")) && FAILED(entries->RemoveAt(i - 1))) return false;
  }
  *retired = true;
  return true;
}

std::string UpdatedExit(const std::string& base, IJsonObject* source, IJsonObject* candidate, bool review) {
  const auto config = ParseObject(base);
  ExitGraph local, remote;
  bool video = false;
  if (!config || !RetireVideoPaths(config.Get(), &video)) return {};
  if (!ReadExitGraph(config.Get(), &local, !review) || !ReadExitGraph(source, &remote)) return {};
  const auto tls = Object(remote.exit.Get(), L"tls");
  const bool reality = Enabled(Object(tls.Get(), L"reality").Get(), L"enabled");
  if (String(remote.exit.Get(), L"type") != String(candidate, L"protocol") ||
      String(candidate, L"protection") != (reality ? "reality" : "tls")) return {};
  if (review) {
    const auto transport = [](IJsonObject* row) {
      const auto options = Object(row, L"transport");
      auto method = options ? String(options.Get(), L"type") : std::string{};
      return method.empty() ? std::string("tcp") : method;
    };
    const auto local_tls = Object(local.exit.Get(), L"tls");
    if (String(local.exit.Get(), L"type") != String(remote.exit.Get(), L"type") ||
        String(local.exit.Get(), L"flow") != String(remote.exit.Get(), L"flow") ||
        transport(local.exit.Get()) != transport(remote.exit.Get()) ||
        Enabled(Object(local_tls.Get(), L"reality").Get(), L"enabled") != reality ||
        (local.bridge.Get() == nullptr) != (remote.bridge.Get() == nullptr)) return {};
  }
  HString name;
  ComPtr<IJsonValue> tag, replacement;
  ComPtr<JsonMap> fields;
  boolean replaced = false;
  if (!name.Set(L"tag") || FAILED(local.exit->GetNamedValue(name.value, tag.GetAddressOf())) ||
      FAILED(remote.exit.As(&fields)) || FAILED(fields->Insert(name.value, tag.Get(), &replaced)) ||
      FAILED(remote.exit.As(&replacement)) || FAILED(local.rows->SetAt(local.exit_index, replacement.Get()))) return {};
  if (local.bridge && FAILED(local.rows->RemoveAt(local.bridge_index))) return {};
  if (remote.bridge) {
    const auto bridge = String(remote.bridge.Get(), L"tag");
    if (video && bridge == "pokrov-youtube") return {};
    if (Tagged(Rows(Array(config.Get(), L"outbounds").Get()), bridge)) return {};
    ComPtr<IJsonValue> value;
    if (FAILED(remote.bridge.As(&value)) || FAILED(local.rows->Append(value.Get()))) return {};
  }
  if (video) {
    // Keep local rules intact, now pointing only to the refreshed VPN exit.
    const auto alias = ParseObject(R"({"type":"selector","tag":"pokrov-youtube","outbounds":[]})");
    ComPtr<JsonVector> members;
    ComPtr<IJsonValue> value;
    ComPtr<JsonMap> properties;
    if (!alias || !name.Set(L"default") || FAILED(alias.As(&properties)) ||
        FAILED(properties->Insert(name.value, tag.Get(), &replaced))) return {};
    const auto children = Array(alias.Get(), L"outbounds");
    if (!children || FAILED(children.As(&members)) || FAILED(members->Append(tag.Get())) ||
        FAILED(alias.As(&value)) || FAILED(local.rows->Append(value.Get()))) return {};
  }
  return Encode(config.Get());
}

std::uint64_t ProfileExpiry(IJsonObject* access, std::uint64_t ceiling) {
  HString key;
  ComPtr<IJsonValue> value;
  JsonValueType type{};
  if (!key.Set(L"expiry_at") || FAILED(access->GetNamedValue(key.value, value.GetAddressOf())) ||
      FAILED(value->get_ValueType(&type))) return 0;
  if (type == JsonValueType_Null) return ceiling;
  auto stamp = String(access, L"expiry_at");
  if (stamp.size() >= 6 && stamp.compare(stamp.size() - 6, 6, "+00:00") == 0) stamp.resize(stamp.size() - 6);
  else if (!stamp.empty() && stamp.back() == 'Z') stamp.pop_back();
  if (stamp.size() > 19 && stamp[19] == '.' && stamp.size() > 20 &&
      stamp.find_first_not_of("0123456789", 20) == std::string::npos) stamp.resize(19);
  const auto ticks = Expiry(stamp + "Z");
  constexpr std::uint64_t epoch = 116444736000000000ULL;
  return ticks > epoch ? (std::min)(ceiling, (ticks - epoch) / 10000) : 0;
}
}  // namespace

RecoveryUpdate ReadRecoveryUpdate(const RecoveryAccess& grant, const std::string& base,
                                  const std::string& response, std::uint64_t now) {
  JsonApartment apartment;
  if (!apartment.Ready() || now >= grant.until_ms) return {};
  const auto root = ParseObject(response);
  if (!root) return {};
  const auto access = Object(root.Get(), L"access");
  if (!access) return {};
  const auto state = String(access.Get(), L"access_state");
  if (state == "expired_or_blocked") return {{}, 0, true};
  if (state != grant.access_state) return {{}, 30, false};
  const auto until = ProfileExpiry(access.Get(), (std::min)(grant.until_ms, now + 86400000));
  if (!until) return {};
  if (until <= now) return {{}, 0, true};
  const auto catalog = Object(root.Get(), L"transport_catalog");
  if (!catalog) return {};
  const auto candidates = Rows(Array(catalog.Get(), L"candidates").Get());
  std::set<std::string> refs;
  for (const auto& candidate : candidates) {
    const auto ref = String(candidate.Get(), L"candidate_ref");
    if (ref.empty() || !refs.insert(ref).second) return {};
  }
  RecoveryUpdate update;
  const bool review = !grant.review_source.empty();
  if (review) {
    const auto notice = Object(root.Get(), L"exit_continuity");
    HString remaining, delay;
    double left = -1, after = -1;
    if (!notice || String(notice.Get(), L"source") != grant.review_source ||
        !remaining.Set(L"remaining_seconds") || !delay.Set(L"switch_after_seconds") ||
        FAILED(notice->GetNamedNumber(remaining.value, &left)) ||
        FAILED(notice->GetNamedNumber(delay.value, &after)) ||
        !(left >= 0 && left <= 1800 && after >= 0 && after <= left) ||
        left != std::floor(left) || after != std::floor(after)) return {};
    if (HasField(notice.Get(), L"reboot_country")) {
      const auto source = RecoveryCountry(grant.review_source);
      if (source.empty() || source == "ZZ" || String(notice.Get(), L"reboot_country") != source ||
          (!grant.country.empty() && grant.country != source)) return {};
      update.reboot = true;
    }
    update.switch_after = static_cast<unsigned>(after);
  }
  const auto materials = Rows(Array(root.Get(), L"candidate_materials").Get());
  if (materials.size() > 6) return {};
  for (const auto& material : materials) {
    const auto ref = String(material.Get(), L"candidate_ref");
    const auto found = std::find_if(candidates.begin(), candidates.end(),
        [&](const auto& row) { return String(row.Get(), L"candidate_ref") == ref; });
    if (found == candidates.end() || String(material.Get(), L"config_format") != "singbox-json") continue;
    auto* row = found->Get();
    const auto node = String(row, L"node_code");
    const auto transport = String(row, L"transport");
    const auto target = String(row, L"country_code");
    if (!IsRecoveryNode(node) || node == grant.review_source ||
        (!grant.node.empty() && node != grant.node) || HasField(row, L"warp_mode") ||
        (!update.reboot && !grant.country.empty() && target != grant.country) ||
        (update.reboot && (target.empty() || target == "ZZ" || target != RecoveryCountry(node) ||
                           target == RecoveryCountry(grant.review_source))) ||
        (transport != "tcp" && transport != "udp" && transport != "grpc" && transport != "xhttp")) continue;
    auto config = UpdatedExit(base, Object(material.Get(), L"config_payload").Get(), row, review || grant.temporary);
    if (!config.empty() && std::none_of(update.routes.begin(), update.routes.end(),
        [&](const auto& existing) { return existing.body == config; }))
      update.routes.push_back({until, std::move(config), node});
  }
  return update;
}

bool SuccessfulWindowsCandidateProbe(const std::string& encoded) {
  if (encoded.size() > kMaxCandidateProbeResultBodySize) return false;
  JsonApartment apartment;
  if (!apartment.Ready()) return false;
  const auto result = ParseObject(encoded);
  HString name;
  boolean success = false;
  return result && name.Set(L"success") && SUCCEEDED(result->GetNamedBoolean(name.value, &success)) &&
         success && String(result.Get(), L"failure_kind").empty();
}

std::string CancelWindowsCandidateProbeResult(const std::string& encoded,
    bool network_changed) {
  JsonApartment apartment;
  if (!apartment.Ready()) return "";
  const auto result = ParseObject(encoded);
  const auto cancelled = ParseObject(network_changed
      ? R"({"success":false,"failure_kind":"network_changed"})"
      : R"({"success":false,"failure_kind":"cancelled"})");
  ComPtr<JsonMap> fields;
  if (!result || !cancelled || FAILED(result->QueryInterface(IID_PPV_ARGS(fields.GetAddressOf())))) return "";
  for (const auto* field : {L"success", L"failure_kind"}) {
    HString name;
    ComPtr<IJsonValue> value;
    boolean replaced = false;
    if (!name.Set(field) || FAILED(cancelled->GetNamedValue(name.value, value.GetAddressOf())) ||
        FAILED(fields->Insert(name.value, value.Get(), &replaced))) return "";
  }
  return Encode(result.Get());
}

std::uint32_t WindowsConnectionHelperIoTimeoutMs(const std::string& encoded) {
  JsonApartment apartment;
  if (!apartment.Ready()) return 3000;
  const auto profile = ParseObject(encoded);
  if (!profile) return 3000;
  for (const auto& outbound : Rows(Array(profile.Get(), L"outbounds").Get())) {
    const auto type = String(outbound.Get(), L"type");
    if (type == "psiphon" || type == "slipstream" || IsBitrixRelay(outbound.Get()) ||
        IsRtcRoom(outbound.Get())) return 15000;
  }
  return 3000;
}

std::uint64_t WindowsConnectionHelperStartupBudgetMs(const std::string& encoded) {
  JsonApartment apartment;
  if (!apartment.Ready()) return 0;
  const auto profile = ParseObject(encoded);
  if (!profile) return 0;
  for (const auto& outbound : Rows(Array(profile.Get(), L"outbounds").Get())) {
    if (String(outbound.Get(), L"type") == "psiphon" || IsRtcRoom(outbound.Get())) return 60000;
  }
  for (const auto& endpoint : Rows(Array(profile.Get(), L"endpoints").Get())) {
    if (String(endpoint.Get(), L"type") == "warp" &&
        String(endpoint.Get(), L"mode") == "masque_h2") return 30000;
  }
  return 0;
}

bool UsesWindowsOwnedDns(const std::string& encoded) {
  JsonApartment apartment;
  if (!apartment.Ready()) return false;
  const auto profile = ParseObject(encoded);
  if (!profile) return false;
  const auto dns = Object(profile.Get(), L"dns");
  if (!dns || String(dns.Get(), L"final") != "pokrov-owned-dns") return false;
  const auto resolver = Tagged(Rows(Array(dns.Get(), L"servers").Get()),
                               "pokrov-owned-dns");
  if (!resolver) return false;
  const auto type = String(resolver.Get(), L"type");
  if (type != "tls" && type != "https") return false;
  for (const auto& endpoint : Rows(Array(profile.Get(), L"endpoints").Get())) {
    if (String(endpoint.Get(), L"type") == "warp" ||
        String(endpoint.Get(), L"tag") == "pokrov-warp") return false;
  }
  for (const auto& outbound : Rows(Array(profile.Get(), L"outbounds").Get())) {
    if (String(outbound.Get(), L"type") == "psiphon") return false;
  }
  return true;
}

std::optional<std::string> ReadWindowsSmartAccessProbeTarget(const std::string& encoded,
    bool first_provider_qa, EgressProbeReserve* egress_reserve, std::string* selected_vpn_tag,
    bool use_api_reserve) {
  if (egress_reserve) {
    *egress_reserve = use_api_reserve ? EgressProbeReserve::kApi : EgressProbeReserve::kStatic;
  }
  if (selected_vpn_tag) selected_vpn_tag->clear();
  JsonApartment apartment;
  if (!apartment.Ready()) return std::string{};
  const auto profile = ParseObject(encoded);
  if (!profile) return std::string{};
  const auto route = Object(profile.Get(), L"route");
  const auto outbounds = Rows(Array(profile.Get(), L"outbounds").Get());
  if (std::any_of(outbounds.begin(), outbounds.end(), [](const auto& row) {
        return IsBitrixRelay(row.Get());
      })) {
    use_api_reserve = true;
    if (egress_reserve) *egress_reserve = EgressProbeReserve::kBitrixOrigin;
  }
  const auto final_tag = route ? String(route.Get(), L"final") : "";
  if (final_tag.empty()) return std::nullopt;
  const auto direct = Tagged(outbounds, final_tag);
  if (!direct || String(direct.Get(), L"type") != "direct") {
    if (!egress_reserve && !selected_vpn_tag) return std::nullopt;
    const auto routes = Rows(Array(route.Get(), L"rules").Get());
    constexpr char api_host[] = "api.pokrov.space";
    const char* reserve_host = use_api_reserve ? "app.pokrov.space" : "birch.portal-privacy.online";
    enum class ProbeRoute { kUnmatched, kPinned, kDirect };
    ProbeRoute api = ProbeRoute::kUnmatched;
    ProbeRoute reserve = ProbeRoute::kUnmatched;
    ProbeRoute third = ProbeRoute::kUnmatched;
    bool legacy_pair = false;
    bool quorum = !egress_reserve || *egress_reserve != EgressProbeReserve::kBitrixOrigin;
    constexpr char birch[] = "birch.portal-privacy.online";
    constexpr char sequoia[] = "sequoia.portal-privacy.online";
    if (quorum) reserve_host = birch;
    bool api_only = false;
    // The first matching generated pin or Direct override settles each host.
    for (const auto& rule : routes) {
      if (Fields(rule.Get(), 6) &&
          Strings(Array(rule.Get(), L"process_name").Get()) == std::optional<std::vector<std::string>>{{"pokrov_service.exe"}} &&
          String(rule.Get(), L"network") == "tcp" && SingleNumber(rule.Get(), L"port", 443) &&
          String(rule.Get(), L"action") == "route") {
        const auto hosts = Strings(Array(rule.Get(), L"domain").Get());
        const auto tag = String(rule.Get(), L"outbound");
        const bool single = hosts == std::optional<std::vector<std::string>>{{api_host}};
        const bool paired = hosts == std::optional<std::vector<std::string>>{{api_host,
            use_api_reserve ? "app.pokrov.space" : birch}};
        const bool triple = hosts == std::optional<std::vector<std::string>>{{api_host, birch, sequoia}};
        if (paired && !tag.empty()) legacy_pair = true;
        if (single && !tag.empty()) api_only = true;
        if (selected_vpn_tag && (single || paired || triple) && tag == final_tag &&
            IsVpnProbeTarget(profile.Get(), outbounds, tag)) {
          if (api == ProbeRoute::kUnmatched) api = ProbeRoute::kPinned;
          if ((paired || triple) && reserve == ProbeRoute::kUnmatched) reserve = ProbeRoute::kPinned;
          if (triple && third == ProbeRoute::kUnmatched) third = ProbeRoute::kPinned;
        }
        continue;
      }
      // App emits explicit domain overrides as a suffix and an outbound.
      if (!selected_vpn_tag || !Fields(rule.Get(), 2)) continue;
      const auto suffixes = Strings(Array(rule.Get(), L"domain_suffix").Get());
      if (!suffixes) continue;
      const auto target = Tagged(outbounds, String(rule.Get(), L"outbound"));
      if (!target || String(target.Get(), L"type") != "direct") continue;
      for (const auto& suffix : *suffixes) {
        if (api == ProbeRoute::kUnmatched && ProbeHostMatchesSuffix(api_host, suffix)) api = ProbeRoute::kDirect;
        if (reserve == ProbeRoute::kUnmatched && (ProbeHostMatchesSuffix(reserve_host, suffix) ||
            (use_api_reserve && ProbeHostMatchesSuffix("app.pokrov.space", suffix)))) reserve = ProbeRoute::kDirect;
        if (third == ProbeRoute::kUnmatched && ProbeHostMatchesSuffix(sequoia, suffix)) third = ProbeRoute::kDirect;
      }
    }
    // Legacy app-scoped profiles pin only the API and never probe the reserve.
    quorum = quorum && !api_only && !legacy_pair;
    if (egress_reserve && quorum) *egress_reserve = EgressProbeReserve::kQuorum;
    if (egress_reserve && api_only) *egress_reserve = EgressProbeReserve::kNone;
    if (selected_vpn_tag && (api == ProbeRoute::kDirect || (!api_only && reserve == ProbeRoute::kDirect) ||
                            (quorum && third == ProbeRoute::kDirect))) {
      if (!IsVpnProbeTarget(profile.Get(), outbounds, final_tag)) return std::string{};
      *selected_vpn_tag = final_tag;
    }
    return std::nullopt;
  }
  // A Direct final cannot prove an unpinned reserve merely by entering TUN.
  if (egress_reserve) *egress_reserve = EgressProbeReserve::kNone;
  const bool has_smart_access = std::any_of(outbounds.begin(), outbounds.end(), [](const auto& row) {
        return String(row.Get(), L"type") == "pokrov-smart-access";
      });
  if (!String(direct.Get(), L"detour").empty()) return std::string{};
  const auto dns = Object(profile.Get(), L"dns");
  if (!dns) return std::string{};
  const auto routes = Rows(Array(route.Get(), L"rules").Get());
  const auto dns_rules = Rows(Array(dns.Get(), L"rules").Get());
  const auto servers = Rows(Array(dns.Get(), L"servers").Get());
  auto owned = [](IJsonObject* rule) {
    for (const auto* field : {L"domain", L"domain_suffix"}) {
      const auto values = Strings(Array(rule, field).Get());
      if (values && std::any_of(values->begin(), values->end(), [](const auto& value) {
            return value == "api.pokrov.space" || value == "app.pokrov.space" ||
                value == "birch.portal-privacy.online" || value == "sequoia.portal-privacy.online";
          })) return true;
    }
    return false;
  };
  auto exact_owned = [](IJsonObject* rule) {
    const auto domains = Strings(Array(rule, L"domain").Get());
    return domains == std::optional<std::vector<std::string>>{{"api.pokrov.space"}} ||
        domains == std::optional<std::vector<std::string>>{{"api.pokrov.space", "app.pokrov.space"}} ||
        domains == std::optional<std::vector<std::string>>{{"api.pokrov.space", "app.pokrov.space",
            "birch.portal-privacy.online", "sequoia.portal-privacy.online"}};
  };
  std::vector<ComPtr<IJsonObject>> owned_routes, owned_dns;
  std::copy_if(routes.begin(), routes.end(), std::back_inserter(owned_routes), [&](const auto& rule) { return owned(rule.Get()); });
  std::copy_if(dns_rules.begin(), dns_rules.end(), std::back_inserter(owned_dns), [&](const auto& rule) { return owned(rule.Get()); });
  if (!owned_routes.empty() || !owned_dns.empty()) {
    // Keep the established exact API/VPN boundary. A partial or malformed
    // boundary cannot silently switch to either Direct or Smart proof.
    if (owned_routes.size() != 1 || owned_dns.size() != 1) return std::string{};
    const auto& rr = owned_routes.front(); const auto& dr = owned_dns.front();
    const auto tag = String(rr.Get(), L"outbound");
    const auto resolver = Tagged(servers, String(dr.Get(), L"server"));
    HString cache_name;
    boolean disabled = false;
    if (!(Fields(rr.Get(), 5) && exact_owned(rr.Get()) && String(rr.Get(), L"network") == "tcp" &&
        SingleNumber(rr.Get(), L"port", 443) && String(rr.Get(), L"action") == "route" &&
        tag != final_tag && IsVpnProbeTarget(profile.Get(), outbounds, tag) &&
        Fields(dr.Get(), 5) && Strings(Array(dr.Get(), L"domain").Get()) ==
            Strings(Array(rr.Get(), L"domain").Get()) && String(dr.Get(), L"action") == "route" &&
        cache_name.Set(L"disable_cache") && SUCCEEDED(dr->GetNamedBoolean(cache_name.value, &disabled)) && disabled &&
        Number(dr.Get(), L"rewrite_ttl", 0) && resolver && String(resolver.Get(), L"detour") == tag)) return std::string{};
    if (egress_reserve && Strings(Array(rr.Get(), L"domain").Get())->size() == 4) {
      *egress_reserve = EgressProbeReserve::kQuorum;
    } else if (egress_reserve && Strings(Array(rr.Get(), L"domain").Get())->size() == 2) {
      *egress_reserve = EgressProbeReserve::kApi;
    }
    if (!first_provider_qa) return std::nullopt;
  } else if (first_provider_qa) {
    return std::string{};
  }
  if (!has_smart_access) return std::string{};
  auto lease_id = [](const std::string& value) {
    return value.size() == 32 && std::all_of(value.begin(), value.end(), [](char c) {
      return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
    });
  };
  for (const auto& rule : routes) {
    const auto key = Array(rule.Get(), L"domain") ? L"domain" : L"domain_suffix";
    const auto names = Strings(Array(rule.Get(), key).Get());
    const auto window = Object(rule.Get(), L"pokrov_catalog_window");
    if (!Fields(rule.Get(), 7) || !names || names->size() != 1 || !Fields(window.Get(), 5) ||
        String(rule.Get(), L"network") != "tcp" || String(rule.Get(), L"action") != "route" ||
        !SingleNumber(rule.Get(), L"port", 443) || !Number(rule.Get(), L"ip_version", 4)) continue;
    const auto lease = String(window.Get(), L"lease_id");
    const auto group = Strings(Array(window.Get(), L"lease_group").Get());
    if (!lease_id(lease) || !group || group->empty() || group->size() > 16 || group->front() != lease ||
        std::set<std::string>(group->begin(), group->end()).size() != group->size() ||
        !std::all_of(group->begin(), group->end(), lease_id) || String(window.Get(), L"service_id").empty() ||
        String(window.Get(), L"issued_at").empty() || String(window.Get(), L"expires_at").empty()) continue;
    const auto tag = "pokrov-smart-access-" + lease;
    const auto outbound = Tagged(outbounds, tag);
    if (String(rule.Get(), L"outbound") != tag || !outbound || String(outbound.Get(), L"type") != "pokrov-smart-access" ||
        String(outbound.Get(), L"lease_id") != lease) continue;
    const auto relays = Strings(Array(outbound.Get(), L"relay_addresses").Get());
    const auto domains = Rows(Array(outbound.Get(), L"domains").Get());
    if (!relays || relays->empty() || std::none_of(domains.begin(), domains.end(), [&](const auto& domain) {
          return Fields(domain.Get(), 2) && String(domain.Get(), L"name") == names->front() &&
              String(domain.Get(), L"match") == (std::wcscmp(key, L"domain") == 0 ? "exact" : "suffix");
        })) continue;
    const auto dns_tag = "pokrov-smart-access-dns-" + lease;
    const auto resolver = Tagged(servers, dns_tag);
    if (!resolver || !DirectDoh(resolver.Get(), final_tag)) continue;
    for (const auto& dns_rule : dns_rules) {
      const auto dns_window = Object(dns_rule.Get(), L"pokrov_catalog_window");
      HString cache_name;
      boolean disabled = false;
      if ((Fields(dns_rule.Get(), 7) ||
           (Fields(dns_rule.Get(), 8) && String(dns_rule.Get(), L"strategy") == "ipv4_only")) &&
          Strings(Array(dns_rule.Get(), key).Get()) == names &&
          Strings(Array(dns_rule.Get(), L"query_type").Get()) == std::optional<std::vector<std::string>>{{"A", "AAAA", "HTTPS", "SVCB"}} &&
          Fields(dns_window.Get(), 5) && Strings(Array(dns_window.Get(), L"lease_group").Get()) == group &&
          String(dns_window.Get(), L"lease_id") == lease && String(dns_window.Get(), L"service_id") == String(window.Get(), L"service_id") &&
          String(dns_window.Get(), L"issued_at") == String(window.Get(), L"issued_at") &&
          String(dns_window.Get(), L"expires_at") == String(window.Get(), L"expires_at") &&
          String(dns_rule.Get(), L"action") == "route" && String(dns_rule.Get(), L"server") == dns_tag &&
          cache_name.Set(L"disable_cache") && SUCCEEDED(dns_rule->GetNamedBoolean(cache_name.value, &disabled)) &&
          disabled && Number(dns_rule.Get(), L"rewrite_ttl", 0)) return tag;
    }
  }
  return std::string{};
}

bool StripWindowsLocalDpiMetadata(const std::string& original,
                                 std::string* runtime_copy, bool* requested,
                                 bool* telegram_requested, bool* kill_switch,
                                 std::vector<std::string>* lan_subnets) {
  if (lan_subnets) lan_subnets->clear();
  if (kill_switch) *kill_switch = true;
  *requested = false;
  if (telegram_requested) *telegram_requested = false;
  JsonApartment apartment;
  if (!apartment.Ready()) return false;
  const auto profile = ParseObject(original);
  if (!profile) return false;
  ComPtr<JsonMap> fields;
  HString meta_name;
  boolean has_meta = false;
  if (!meta_name.Set(L"_meta") || FAILED(profile.As(&fields)) ||
      FAILED(fields->HasKey(meta_name.value, &has_meta))) return false;
  if (!has_meta) { *runtime_copy = original; return true; }
  const auto meta = Object(profile.Get(), L"_meta");
  if (lan_subnets && meta) {
    if (const auto array = Array(meta.Get(), L"lan_subnets")) {
      auto values = Strings(array.Get());
      if (!values || values->size() > 16) return false;
      *lan_subnets = std::move(*values);
    }
  }
  if (kill_switch && Enabled(meta.Get(), L"kill_switch", false)) *kill_switch = false;
  const auto dpi = meta ? Object(meta.Get(), L"local_dpi") : ComPtr<IJsonObject>{};
  if (dpi) {
    const auto mode = String(dpi.Get(), L"mode");
    // This dispatches proof preparation; Core verifies the signed service scope
    // and the protected VPN fallback before returning any admission holders.
    *requested = String(dpi.Get(), L"platform") == "windows" &&
        (mode == "selective" || mode == "smart_safe" || mode == "full");
  }
  if (telegram_requested) {
    const auto telegram = meta ? Object(meta.Get(), L"telegram_ws") : ComPtr<IJsonObject>{};
    if (telegram) *telegram_requested = String(telegram.Get(), L"platform") == "windows" &&
        String(telegram.Get(), L"mode") == "selective";
  }
  if (FAILED(fields->Remove(meta_name.value))) return false;
  *runtime_copy = Encode(profile.Get());
  return !runtime_copy->empty();
}

std::optional<WindowsLocalDpiPreparation> ReadWindowsLocalDpiPreparation(const std::string& encoded) {
  JsonApartment apartment;
  if (!apartment.Ready()) return std::nullopt;
  const auto receipt = ParseObject(encoded);
  if (!receipt) return std::nullopt;
  const auto profile = Object(receipt.Get(), L"profile");
  const auto services = Array(receipt.Get(), L"services");
  UINT32 service_count = 0;
  WindowsLocalDpiPreparation result;
  result.expires_utc_ticks = Expiry(String(receipt.Get(), L"expires_at"));
  const auto now = UtcTicks();
  if (!profile || !services || !Size(services.Get(), &service_count) ||
      service_count == 0 || service_count > 256 || result.expires_utc_ticks <= now) return std::nullopt;
  result.profile = Encode(profile.Get());
  if (result.profile.empty()) return std::nullopt;
  for (const auto* key : {L"outbounds", L"endpoints"}) {
    for (const auto& row : Rows(Array(profile.Get(), key).Get())) {
      HString port_name;
      double port = 0;
      if (port_name.Set(L"server_port") &&
          SUCCEEDED(row->GetNamedNumber(port_name.value, &port)) && port == 443) {
        result.vpn_peers.push_back(String(row.Get(), L"server"));
      }
    }
  }
  result.expires_elapsed_ms = ::GetTickCount64() + (result.expires_utc_ticks - now) / 10000;
  std::set<std::string> tags;
  for (UINT32 i = 0; i < service_count; ++i) {
    ComPtr<IJsonObject> row;
    if (FAILED(services->GetObjectAt(i, row.GetAddressOf()))) return std::nullopt;
    WindowsLocalDpiService service{String(row.Get(), L"service_id"), String(row.Get(), L"outbound_tag"),
        String(row.Get(), L"control_host"), {}};
    const auto domains = Array(row.Get(), L"domains");
    UINT32 domain_count = 0;
    if (service.service_id.empty() || !tags.insert(service.outbound_tag).second ||
        !domains || !Size(domains.Get(), &domain_count) || domain_count == 0 || domain_count > 1024) return std::nullopt;
    for (UINT32 j = 0; j < domain_count; ++j) {
      ComPtr<IJsonObject> domain;
      HString shared_name;
      boolean shared = true;
      if (FAILED(domains->GetObjectAt(j, domain.GetAddressOf())) || !shared_name.Set(L"shared") ||
          FAILED(domain->GetNamedBoolean(shared_name.value, &shared)) || shared) return std::nullopt;
      const auto match = String(domain.Get(), L"match");
      if (match != "exact" && match != "suffix") return std::nullopt;
      service.domains.push_back({String(domain.Get(), L"name"), match == "exact", false});
    }
    result.services.push_back(std::move(service));
  }
  if (WindowsLocalDpiHostList(result.services).empty()) return std::nullopt;
  return result;
}

bool WindowsLocalDpiPreparationCurrent(const WindowsLocalDpiPreparation& value) {
  return ::GetTickCount64() < value.expires_elapsed_ms && UtcTicks() < value.expires_utc_ticks;
}

std::optional<WindowsTelegramWSPreparation> ReadWindowsTelegramWSPreparation(const std::string& encoded) {
  JsonApartment apartment;
  if (!apartment.Ready()) return std::nullopt;
  const auto receipt = ParseObject(encoded);
  double schema = 0;
  HString schema_name;
  if (!receipt || !schema_name.Set(L"schema_version") ||
      FAILED(receipt->GetNamedNumber(schema_name.value, &schema)) || schema != 1) return std::nullopt;
  const auto profile = Object(receipt.Get(), L"profile");
  const auto services = Array(receipt.Get(), L"services");
  UINT32 count = 0;
  WindowsTelegramWSPreparation result;
  const auto issued = Expiry(String(receipt.Get(), L"issued_at"));
  result.expires_utc_ticks = Expiry(String(receipt.Get(), L"expires_at"));
  const auto now = UtcTicks();
  if (!profile || !services || !Size(services.Get(), &count) || count == 0 || count > 256 ||
      issued == 0 || issued > now || issued >= result.expires_utc_ticks ||
      result.expires_utc_ticks <= now) return std::nullopt;
  result.profile = Encode(profile.Get());
  if (result.profile.empty()) return std::nullopt;
  result.expires_elapsed_ms = ::GetTickCount64() + (result.expires_utc_ticks - now) / 10000;
  std::set<std::string> ids, tags;
  for (UINT32 i = 0; i < count; ++i) {
    ComPtr<IJsonObject> row;
    if (FAILED(services->GetObjectAt(i, row.GetAddressOf()))) return std::nullopt;
    const auto id = String(row.Get(), L"service_id"), tag = String(row.Get(), L"outbound_tag");
    if (id.empty() || tag.empty() || !ids.insert(id).second || !tags.insert(tag).second) return std::nullopt;
    result.services.emplace_back(id, tag);
  }
  return result;
}

bool WindowsTelegramWSPreparationCurrent(const WindowsTelegramWSPreparation& value) {
  return ::GetTickCount64() < value.expires_elapsed_ms && UtcTicks() < value.expires_utc_ticks;
}
}  // namespace pokrov::service
