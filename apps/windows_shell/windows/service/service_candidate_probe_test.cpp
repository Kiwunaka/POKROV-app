#include "service_dispatcher.h"
#include "service_local_dpi_json.h"
#include "service_profile_identity.h"
#include "service_boot_clock.h"
#include "service_server.h"

#include <atomic>
#include <filesystem>
#include <iostream>
#include <thread>

namespace pokrov::service {
class RuntimeDispatcherRetryTestAccess {
 public:
  static void SetFetch(RuntimeDispatcher& dispatcher, std::function<decltype(FetchRecoveryProfile)> fetch) {
    std::lock_guard<std::mutex> execution(dispatcher.execution_lock_);
    dispatcher.fetch_recovery_ = std::move(fetch);
  }
};
}
namespace {
using namespace pokrov::service;
int failures = 0;
void Expect(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; ++failures; }
}
class ProbeCore final : public CoreRuntime {
 public:
  std::string Initialize(const RuntimeDirectories&) override { return ""; }
  std::string SecureFile(const std::wstring&) override { return ""; }
  std::string Start(const std::wstring&, bool) override { ++starts; return ""; }
  bool SupportsInterruptibleStart() const override { return true; }
  std::string StartInterruptible(const std::wstring& path, bool disabled,
      const CheckInterruption& interrupted) override {
    return interrupted() == OperationInterruption::kNone ? Start(path, disabled) : "cancelled";
  }
  std::string CoreModuleSHA256() const override { return std::string(64, 'a'); }
  int SmartAccessRuntimeControlVersion() const override { return 1; }
  int SmartAccessProbeVersion() const override { return 1; }
  std::atomic<bool> slow_sample{false}, sampling{false};
  std::string ReadTunnelTraffic() override {
    if (slow_sample) {
      sampling = true;
      ::Sleep(110);
      sampling = false;
    }
    return "1024;2048;1000";
  }
  int ConfigureSmartAccessRuntimeControl(const std::string&, const std::string&) override { return 1; }
  std::string ProbeSmartAccess(const std::string&, bool periodic, const CheckInterruption& interrupted) override {
    ++smart_probes;
    return periodic && interrupted && interrupted() == OperationInterruption::kNone ? "" : "cancelled";
  }
  std::string Stop() override { ++stops; return ""; }
  std::string ProbeCandidate(const CandidateProbeRequest& request, const std::string& binding,
                              const CheckInterruption& interrupted) override {
    if (binding != "physical-fixture" || (request.config != "{\"outbounds\":[]}" &&
        !(request.probe_id.rfind("recovery_", 0) == 0 && (request.config == "{}" || request.config.find("192.0.2.2") != std::string::npos)))) ++invalid;
    ++active;
    ++entered;
    while (!release && interrupted() == OperationInterruption::kNone) ::Sleep(1);
    const bool cancelled = interrupted() != OperationInterruption::kNone;
    // Model native Close/join: cancellation cannot settle before teardown.
    ::Sleep(15);
    --active;
    if (!cancelled && request.config == R"({"server":"192.0.2.2"})") {
      ++failed_reserves;
      return R"({"success":false,"failure_kind":"timeout","duration_ms":15})";
    }
    // Match the current Core DTO, including its always-emitted setup timings.
    return cancelled ? R"({"success":false,"failure_kind":"cancelled","duration_ms":15,"stage":"http_204","stage_started_ms":5,"parse_duration_ms":0,"create_duration_ms":0,"certificate_duration_ms":0,"probe_error":{"operation":"read_headers","cause":"closed","cancel_state":"cancelled","target":"owned_reserve","request":"egress_204","elapsed_ms":10,"stage_started_ms":5,"duration_ms":15,"primary_error":{"operation":"read_headers","cause":"timeout","cancel_state":"deadline","target":"owned_api","request":"egress_204","elapsed_ms":3,"stage_started_ms":1,"duration_ms":4}}})"
                     : "{\"success\":true,\"failure_kind\":\"\",\"duration_ms\":15}";
  }
  std::atomic<int> active{0}, entered{0}, invalid{0}, failed_reserves{0};
  std::atomic<int> starts{0}, stops{0};
  int smart_probes = 0;
  std::atomic<bool> release{false};
};
class Recovery final : public RuntimeRecovery {
 public:
  bool RequiresRecovery() const override { return false; }
  const char* StageName() const override { return "clean"; }
  std::string Begin() override { ++mutations; return ""; }
  std::string Record(RecoveryStage) override { ++mutations; return ""; }
  std::string BeginRollback() override { ++mutations; return ""; }
  std::string RestoreNetworkState() override { ++mutations; if (before_restore) before_restore(); return ""; }
  std::string CompleteRollback() override { ++mutations; return ""; }
  int mutations = 0;
  std::function<void()> before_restore;
};

class TransitionGuard final : public RuntimeTransitionGuard {
 public:
  std::string Start() override { armed_ = true; return {}; }
  std::string Finish(const std::vector<std::string>&) override { armed_ = false; return {}; }
  std::string SetLlmnrBlock(bool) override { return {}; }
  std::string ExplicitOff() override { armed_ = false; return {}; }
  bool IsArmed() const override { return armed_; }

 private:
  bool armed_ = false;
};

class HealthProbe final : public RuntimeEgressProbe {
 public:
  std::string Verify(const CheckInterruption& interrupted, bool = false,
                     std::uint64_t = 0, EgressProbeReserve = EgressProbeReserve::kStatic,
                     std::uint32_t = 3000) override {
    if (++active > 1) overlapped = true;
    ++calls;
    while (mode == 1 && interrupted() == OperationInterruption::kNone) ::Sleep(1);
    const bool cancelled = interrupted && interrupted() == OperationInterruption::kCancelled;
    if (cancelled) ::Sleep(15);  // Native request teardown must be joined.
    --active;
    return cancelled ? "late failure" : mode == 2 ? "core_egress_connect_failed" : "";
  }
  std::atomic<int> mode{0}, calls{0}, active{0};
  std::atomic<bool> overlapped{false};
};

std::string RecoveryGrant(const std::string& digest) {
  return digest + "\npkr_vpn1." + std::string(36, 'a') + "." + std::string(64, 'b') +
      "\n4102444800000\nactive\nDE\n\n2.3.1\n1.2.4\nsingbox_vless_v1,singbox_tls_v1";
}

const std::string original_exit = R"({"dns":{"final":"local"},"route":{"final":"chosen"},"outbounds":[{"type":"vless","tag":"chosen","server":"192.0.2.1","server_port":443,"tls":{"enabled":true}}]})";
const std::string fresh_response = R"({"access":{"access_state":"active","expiry_at":"2099-12-01T10:20:30.123456+00:00"},
  "transport_catalog":{"candidates":[{"candidate_ref":"a","node_code":"de-a","country_code":"DE",
  "protocol":"vless","transport":"tcp","protection":"tls"}]},"candidate_materials":[{"candidate_ref":"a",
  "config_format":"singbox-json","config_payload":{"dns":{"final":"remote"},"route":{"final":"server"},
  "outbounds":[{"type":"vless","tag":"server","server":"192.0.2.2","server_port":443,
  "tls":{"enabled":true}}]}}]})";

void TestRecoveryResponse() {
  const auto base = "0\n" + original_exit;
  const auto encoded = RecoveryGrant(ProfileDigest(base));
  const auto access = DecodeRecoveryAccess(encoded);
  Expect(access && !DecodeRecoveryAccess(encoded + "\r\n") && !DecodeRecoveryAccess(encoded + "&x=1"),
         "service accepted a malformed grant");
  if (!access) return;
  RecoveryResponse reply;
  const auto header = "HTTP/1.1 200 OK\r\nContent-Length: " + std::to_string(fresh_response.size()) + "\r\n\r\n";
  Expect(ParseRecoveryResponse(header + fresh_response.substr(0, 100), &reply) == 0 &&
         ParseRecoveryResponse(header + fresh_response, &reply) == 200 && reply.body == fresh_response &&
         ParseRecoveryResponse(header + fresh_response + "x", &reply) < 0, "response length was not enforced");
  auto grant = *access;
  auto update = ReadRecoveryUpdate(grant, original_exit, reply.body, 1);
  Expect(update.routes.size() == 1 && update.routes.front().body.find("192.0.2.2") != std::string::npos &&
         update.routes.front().body.find("chosen") != std::string::npos &&
         update.routes.front().body.find("local") != std::string::npos &&
         update.routes.front().body.find("remote") == std::string::npos, "response changed local route policy");
  auto video = original_exit;
  video.insert(video.find("\"final\":\"chosen\""), R"("rules":[{"outbound":"pokrov-youtube"}],)");
  video.insert(video.rfind(']'), R"(,{"type":"vless","tag":"pokrov-youtube-path-1","server":"192.0.2.9",
    "server_port":443,"tls":{"enabled":true}},
    {"type":"pokrov-youtube","tag":"pokrov-youtube","outbounds":["chosen","pokrov-youtube-path-1"]})");
  const auto renewed = ReadRecoveryUpdate(grant, video, fresh_response, 1);
  Expect(renewed.routes.size() == 1 &&
         renewed.routes.front().body.find("pokrov-youtube-path-1") == std::string::npos &&
         renewed.routes.front().body.find(R"("default":"chosen")") != std::string::npos &&
         renewed.routes.front().body.find(R"("outbound":"pokrov-youtube")") != std::string::npos,
         "video rules lost the refreshed protected exit");
  video.insert(video.find("pokrov-youtube") + std::string("pokrov-youtube").size(), "-path-1");
  Expect(ReadRecoveryUpdate(grant, video, fresh_response, 1).routes.empty(), "shared video path discarded");
  auto boost = original_exit;
  boost.insert(boost.find("\"final\":\"chosen\""), R"("rules":[{"outbound":"pokrov-youtube"}],)");
  boost.insert(boost.rfind(']'), R"(,{"type":"vless","tag":"pokrov-youtube-boost","server":"192.0.2.9",
    "server_port":443,"tls":{"enabled":true},"detour":"pokrov-youtube-boost-bridge"},
    {"type":"vless","tag":"pokrov-youtube-boost-bridge","server":"192.0.2.10","server_port":443,"tls":{"enabled":true}},
    {"type":"pokrov-youtube","tag":"pokrov-youtube","outbounds":["pokrov-youtube-boost","chosen"]})");
  const auto rebound = ReadRecoveryUpdate(grant, boost, fresh_response, 1);
  Expect(rebound.routes.size() == 1 && rebound.routes.front().body.find("pokrov-youtube-boost") == std::string::npos &&
         rebound.routes.front().body.find(R"("default":"chosen")") != std::string::npos,
         "refreshed exit failed to retire BOOST and its bridge");
  boost.insert(boost.find("pokrov-youtube") + std::string("pokrov-youtube").size(), "-boost");
  Expect(ReadRecoveryUpdate(grant, boost, fresh_response, 1).routes.empty(), "shared BOOST discarded");
  const std::string pinned = R"({"route":{"final":"chosen"},"outbounds":[
    {"type":"selector","tag":"chosen","default":"exit","outbounds":["exit"]},
    {"type":"vless","tag":"unused","server":"192.0.2.3","server_port":443,"uuid":"fixture","tls":{"enabled":true}},
    {"type":"vless","tag":"exit","server":"192.0.2.3","server_port":443,"uuid":"fixture","detour":"hop","tls":{"enabled":true}},
    {"type":"vless","tag":"hop","server":"192.0.2.4","server_port":443,"tls":{"enabled":true}}]})";
  auto bridge_reply = fresh_response;
  bridge_reply.replace(bridge_reply.find("{\"dns\""), bridge_reply.rfind("}]") - bridge_reply.find("{\"dns\""), pinned);
  const auto direct = ReadRecoveryUpdate(grant, pinned, fresh_response, 1);
  const auto bridge = ReadRecoveryUpdate(grant, direct.routes.empty() ? original_exit : direct.routes.front().body,
                                         bridge_reply, 1);
  Expect(direct.routes.size() == 1 && direct.routes.front().body.find("unused") == std::string::npos &&
         bridge.routes.size() == 1 && bridge.routes.front().body.find("192.0.2.4") != std::string::npos,
         "pinned bridge blocked a direct or bridged recovery");
  auto different = pinned;
  different.insert(different.find("\"final\""), R"("rules":[{"outbound":"unused"}],)");
  Expect(ReadRecoveryUpdate(grant, different, fresh_response, 1).routes.empty(), "referenced exit discarded");
  different = pinned;
  different.replace(different.find("fixture"), 7, "another");
  Expect(ReadRecoveryUpdate(grant, different, fresh_response, 1).routes.empty(), "unrelated exit discarded");
  auto mixed = pinned;
  const std::string selection = R"("default":"exit","outbounds":["exit"]})";
  mixed.replace(mixed.find(selection), selection.size(), R"("default":"auto","outbounds":["auto"]},
    {"type":"urltest","tag":"auto","outbounds":["unused","exit"],"preferred_outbounds":["unused"]})");
  const auto recovered = ReadRecoveryUpdate(grant, mixed, fresh_response, 1);
  Expect(recovered.routes.size() == 1 && recovered.routes.front().body.find("chosen") != std::string::npos &&
         recovered.routes.front().body.find("urltest") == std::string::npos,
         "failed single-exit Auto group could not be replaced");
  mixed.replace(mixed.find("unused", mixed.find("preferred_outbounds")), 6, "missing");
  Expect(ReadRecoveryUpdate(grant, mixed, fresh_response, 1).routes.empty(), "unknown preferred route accepted");
  mixed.replace(mixed.rfind("missing"), 7, "exit");
  const auto via_bridge = ReadRecoveryUpdate(grant, mixed, fresh_response, 1);
  Expect(via_bridge.routes.size() == 1 && via_bridge.routes.front().body == recovered.routes.front().body,
         "failed bridge-first group could not be replaced");
  mixed.replace(mixed.find("fixture"), 7, "another");
  Expect(ReadRecoveryUpdate(grant, mixed, fresh_response, 1).routes.empty(), "mixed exits were treated as one");
  grant.review_source = "de";
  const auto pending = R"({"exit_continuity":{"source":"de","remaining_seconds":600,"switch_after_seconds":120},)" + fresh_response.substr(1);
  update = ReadRecoveryUpdate(grant, original_exit, pending, 1);
  Expect(update.switch_after == 120U && update.routes.size() == 1 &&
         update.routes.front().node == "de-a", "scheduled review lost the waiting period or exit");
  Expect(ReadRecoveryUpdate(grant, original_exit, reply.body, 1).routes.empty(),
         "ordinary response authorized a scheduled move");
  grant.review_source = "de-b";
  Expect(ReadRecoveryUpdate(grant, original_exit, pending, 1).routes.empty(),
         "schedule applied to another exit");
  grant.review_source = "de";
  grant.country = "ES";
  Expect(ReadRecoveryUpdate(grant, original_exit, pending, 1).routes.empty(), "scheduled move changed country");
  grant.review_source = "es";
  const auto reboot = R"({"exit_continuity":{"source":"es","reboot_country":"ES","remaining_seconds":10,"switch_after_seconds":0},)" + fresh_response.substr(1);
  update = ReadRecoveryUpdate(grant, original_exit, reboot, 1);
  Expect(update.reboot && update.routes.size() == 1, "confirmed reboot kept the source country locked");
  grant.country = "NL";
  Expect(ReadRecoveryUpdate(grant, original_exit, reboot, 1).routes.empty(), "reboot bypassed unrelated pin");
  grant.review_source.clear();
  Expect(ReadRecoveryUpdate(grant, original_exit, reply.body, 1).routes.empty(), "manual country changed");
  auto insecure = fresh_response;
  insecure.insert(insecure.find("\"enabled\""), "\"insecure\":true,");
  Expect(ReadRecoveryUpdate(*access, original_exit, insecure, 1).routes.empty(), "insecure exit accepted");
  int calls = 0;
  bool current = true;
  const auto check = [&] { return current ? OperationInterruption::kNone : OperationInterruption::kCancelled; };
  const auto fetch = [&](bool) { ++calls; return reply; };
  reply.status = ParseRecoveryResponse("HTTP/1.1 429 Rate\r\nRetry-After: 19\r\n\r\n", &reply);
  Expect(RefreshRecoveryRoutes(*access, base, 1, check, fetch).retry_seconds == 19 && calls == 1,
         "rate limit did not suspend backup");
  reply.status = ParseRecoveryResponse("HTTP/1.1 401 Denied\r\nX-POKROV-Error: runtime_profile_unavailable\r\n\r\n", &reply);
  Expect(RefreshRecoveryRoutes(*access, base, 1, check, fetch).denied && calls == 2,
         "typed denial did not stop fallback");
  reply.status = 200;
  Expect(RefreshRecoveryRoutes(*access, base, 1, check,
      [&](bool) { current = false; return reply; }).routes.empty(), "late response survived cancellation");
}

std::wstring RecoveryPipe(DWORD pid) {
  return std::wstring(kTestPipePrefix) + L"Recovery." + std::to_wstring(pid);
}

int RunRecoveryClient(DWORD pid) {
  const HANDLE pipe = ::CreateFileW(RecoveryPipe(pid).c_str(), GENERIC_READ | GENERIC_WRITE, 0,
                                    nullptr, OPEN_EXISTING, 0, nullptr);
  if (pipe == INVALID_HANDLE_VALUE) return 2;
  char byte = 0;
  DWORD received = 0;
  ::ReadFile(pipe, &byte, 1, &received, nullptr);
  ::CloseHandle(pipe);
  return 0;
}

enum class RecoveryCase { Switch, Stop, Retry, Refresh, RetryRefresh, Revoke, DirectWhileRetrying, Continuity, Rejoined, Reboot, Withdrawn, Throttle };
void TestDetachedRecovery(const std::filesystem::path& root, HANDLE stop, RecoveryCase scenario) {
  const bool direct = scenario == RecoveryCase::DirectWhileRetrying;
  const bool retry = scenario == RecoveryCase::Retry;
  const bool reboot = scenario == RecoveryCase::Reboot || scenario == RecoveryCase::Withdrawn;
  const bool review = reboot || scenario == RecoveryCase::Continuity || scenario == RecoveryCase::Rejoined ||
      scenario == RecoveryCase::Throttle;
  const bool retry_refresh = scenario == RecoveryCase::RetryRefresh;
  const bool refresh = review || retry_refresh || scenario == RecoveryCase::Refresh || scenario == RecoveryCase::Revoke;
  auto core = std::make_unique<ProbeCore>();
  auto* observed = core.get();
  auto probe = std::make_unique<HealthProbe>();
  auto* health = probe.get();
  RuntimeHost runtime(std::move(core), std::move(probe), std::make_unique<Recovery>(),
      root.wstring(), false, nullptr, std::make_unique<TransitionGuard>());
  std::atomic<std::uint64_t> revision{1};
  RuntimeDispatcher dispatcher(&runtime, [&]() -> std::optional<CandidateNetworkContext> {
    return CandidateNetworkContext{{revision.load(), "network_" + std::string(32, 'b')},
        "selection_fixture", "physical-fixture", "ethernet", false};
  }, [&](std::uint64_t value) { return value == revision.load(); }, 10);
  const auto wait_for = [&](const auto& ready) {
    const auto deadline = ::GetTickCount64() + 3000;
    while (!ready() && ::GetTickCount64() < deadline) ::Sleep(1);
    return ready();
  };
  const auto name = RecoveryPipe(::GetCurrentProcessId());
  const HANDLE pipe = ::CreateNamedPipeW(name.c_str(), PIPE_ACCESS_DUPLEX, PIPE_NOWAIT | PIPE_REJECT_REMOTE_CLIENTS,
      1, 4096, 4096, 0, nullptr);
  if (pipe == INVALID_HANDLE_VALUE) { Expect(false, "recovery test pipe unavailable"); return; }
  wchar_t executable[MAX_PATH]{};
  ::GetModuleFileNameW(nullptr, executable, MAX_PATH);
  auto command = L"\"" + std::wstring(executable) + L"\" --recovery-client " + std::to_wstring(::GetCurrentProcessId());
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!::CreateProcessW(executable, command.data(), nullptr, nullptr, FALSE, CREATE_NO_WINDOW,
                        nullptr, nullptr, &startup, &process)) {
    ::CloseHandle(pipe);
    Expect(false, "recovery test client unavailable");
    return;
  }
  ::CloseHandle(process.hThread);
  Expect(wait_for([&] { return ::ConnectNamedPipe(pipe, nullptr) || ::GetLastError() == ERROR_PIPE_CONNECTED; }),
         "recovery test client did not attach");
  const auto call = [&](Command op, const std::string& body = "") {
    Frame frame{};
    frame.command = op;
    frame.body = body;
    if (op == Command::kConfigureRecoveryProfiles || op == Command::kConfigureRecoveryAccess) {
      frame.kind = FrameKind::kRequest;
      frame.status = Status::kNone;
      frame.session_token[0] = 1;
      frame.correlation_id[0] = 2;
      frame.operation_nonce[0] = 3;
      frame.deadline_unix_ms = 4102444800000ULL;
      const auto bytes = Encode(frame);
      Expect(!bytes.empty() && Decode(bytes.data(), bytes.size()) == frame, "recovery request did not round-trip");
    }
    return dispatcher.Execute(frame, stop, ::GetTickCount64() + 3000, pipe);
  };
  const std::string primary = direct ? "0\n{\"_meta\":{\"kill_switch\":false}}" :
      refresh ? "0\n" + original_exit : "0\n{}";
  const std::string reserve = "0\n{\"outbounds\":[]}";
  const auto row = [](const std::string& profile, std::string until = "4102444800000") {
    return "\n" + until + "\n" + std::to_string(profile.size()) + "\n" + profile;
  };
  const auto legacy = ProfileDigest(primary) + row(primary) + row("0\n{\"expired\":true}", "1") + row(reserve);
  auto bundle = legacy;
  if (scenario == RecoveryCase::Switch) {
    const std::string failed = "0\n{\"server\":\"192.0.2.2\"}";
    bundle = ProfileDigest(primary) + "\n@de" + row(primary) + row("0\n{\"expired\":true}", "1") +
             "\n@de2" + row(failed) + "\n@xb" + row(reserve);
    const auto decoded = DecodeRecoveryProfiles(bundle);
    Expect(decoded && decoded->routes.size() == 4 && decoded->routes[2].node == "de2" &&
           decoded->routes.back().node == "xb" && decoded->routes.back().body == reserve &&
           !DecodeRecoveryProfiles(ProfileDigest(primary) + "\n@bad/code" + row(primary)),
           "recovery route identity was lost or invalid");
    Expect(LegacyRecoveryProfiles(bundle) == legacy.substr(0, legacy.size() - row(reserve).size()) +
           row(failed) + row(reserve), "legacy service received node metadata or a changed profile");
  }
  Expect(!DecodeRecoveryProfiles(bundle.substr(0, bundle.size() - 1)) &&
         !DecodeRecoveryProfiles(ProfileDigest(reserve) + row(primary)), "invalid recovery identity accepted");
  Expect(call(Command::kStageProfile, primary).status == Status::kOk &&
         call(Command::kConnect, ProfileDigest(primary)).status == Status::kOk, "recovery test did not connect");
  Expect(call(Command::kConfigureRecoveryProfiles, ProfileDigest(reserve) + row(reserve)).status != Status::kOk,
         "different profile owned recovery");
  std::atomic<int> reads{0};
  std::string expected = ProfileDigest(retry || direct ? primary : reserve);
  std::string second;
  auto reply = fresh_response;
  if (scenario == RecoveryCase::Refresh || retry_refresh) {
    reply.insert(reply.find(']'), R"(,{"candidate_ref":"b","node_code":"de-b","country_code":"DE",
        "protocol":"vless","transport":"tcp","protection":"tls"})");
    reply.insert(reply.rfind(']'), R"(,{"candidate_ref":"b","config_format":"singbox-json",
        "config_payload":{"route":{"final":"standby"},"outbounds":[{"type":"vless","tag":"standby",
        "server":"192.0.2.2","server_port":8443,"tls":{"enabled":true}}]}})");
  }
  if (refresh) {
    auto installed = ProfileDigest(primary) + row(primary, "1");
    auto grant = RecoveryGrant(ProfileDigest(primary)) + (reboot ? "\nes" : review ? "\nde" : "");
    if (reboot) grant.replace(grant.find("\nDE\n"), 4, scenario == RecoveryCase::Withdrawn ? "\n\n" : "\nES\n");
    const auto access = DecodeRecoveryAccess(grant);
    if (!access) { Expect(false, "grant unavailable"); }
    else {
      auto ordinary = *access;
      ordinary.review_source.clear();
      if (reboot) ordinary.country = "DE";
      auto update = ReadRecoveryUpdate(ordinary, original_exit, reply, 1);
      if (!update.routes.empty()) expected = ProfileDigest("0\n" + update.routes.front().body);
      if (update.routes.size() == 2) second = ProfileDigest("0\n" + update.routes.back().body);
      if (retry_refresh && update.routes.size() == 2) {
        installed = ProfileDigest(primary) + row(primary) + row("0\n" + update.routes.front().body);
        expected = second;
      }
    }
    RuntimeDispatcherRetryTestAccess::SetFetch(dispatcher,
        [&](const RecoveryAccess& request, bool backup, const std::string& binding, const CheckInterruption&) {
          ++reads;
          if (scenario == RecoveryCase::Throttle) return RecoveryResponse{429, 19, false, {}};
          if (retry_refresh) observed->release = false;
          if (review) {
            if (request.review_source != (reboot ? "es" : "de") || binding != "physical-fixture") return RecoveryResponse{};
            if (reboot) {
              const std::string flag = scenario == RecoveryCase::Withdrawn && reads > 1 ? "" : R"("reboot_country":"ES",)";
              return RecoveryResponse{200, 0, false, R"({"exit_continuity":{"source":"es",)" + flag +
                  R"("remaining_seconds":90,"switch_after_seconds":0},)" + fresh_response.substr(1)};
            }
            if (scenario == RecoveryCase::Rejoined && reads > 1) return RecoveryResponse{204, 0, false, {}};
            return RecoveryResponse{200, 0, false, R"({"exit_continuity":{"source":"de","remaining_seconds":90,"switch_after_seconds":0},)" + fresh_response.substr(1)};
          }
          if (binding != "physical-fixture") return RecoveryResponse{};
          if (scenario == RecoveryCase::Revoke) return RecoveryResponse{401, 0, true, {}};
          return backup && reads == 2 ? RecoveryResponse{200, 0, false, reply} : RecoveryResponse{};
        });
    Expect(call(Command::kConfigureRecoveryProfiles, installed).status == Status::kOk &&
           call(Command::kConfigureRecoveryAccess, RecoveryGrant(ProfileDigest(reserve))).status != Status::kOk &&
           call(Command::kConfigureRecoveryAccess, grant).status == Status::kOk, "grant did not bind to owner");
  } else {
    Expect(call(Command::kConfigureRecoveryProfiles, bundle).status == Status::kOk, "reserves not installed");
  }
  health->mode = review ? 0 : 2;
  Expect(wait_for([&] { return direct ? observed->stops == 1 : health->calls >= 3; }) && observed->entered == 0,
         "service raced the live foreground process");
  ::CloseHandle(pipe);
  Expect(::WaitForSingleObject(process.hProcess, 3000) == WAIT_OBJECT_0, "client did not terminate");
  ::CloseHandle(process.hProcess);
  if (scenario == RecoveryCase::Throttle) {
    Expect(wait_for([&] { return reads == 1; }), "missing scheduled review");
    const auto before = health->calls.load();
    health->mode = 2;
    Expect(wait_for([&] { return health->calls >= before + 3; }) && reads == 1,
           "outage ignored Retry-After from scheduled review");
    Expect(call(Command::kDisconnect).status == Status::kOk, "throttled session did not stop");
    return;
  }
  if (scenario == RecoveryCase::Revoke) {
    Expect(wait_for([&] {
      const auto status = call(Command::kStatus).body;
      return status.find("staged_profile_digest=none") != std::string::npos &&
             status.find("effective_profile_digest=none") != std::string::npos;
    }) && reads == 1 && observed->entered == 0 && observed->stops == 1 && runtime.TransitionGuardArmed(),
       "device denial reused a profile or released protection");
    Expect(call(Command::kDisconnect).status == Status::kOk && !runtime.TransitionGuardArmed(),
           "explicit disconnect after denial failed");
    return;
  }
  Expect(wait_for([&] { return observed->active == 1; }), "service did not probe after client exit");
  if (scenario == RecoveryCase::Rejoined || scenario == RecoveryCase::Withdrawn) {
    observed->release = true;
    Expect(wait_for([&] { return reads == 2 && observed->active == 0; }) &&
           call(Command::kStatus).body.find("effective_profile_digest=" + ProfileDigest(primary)) != std::string::npos &&
           observed->starts == 1 && observed->stops == 0, "fresh source receipt failed to cancel handoff");
    Expect(call(Command::kDisconnect).status == Status::kOk, "rejoined source did not stop");
    return;
  }
  if (scenario == RecoveryCase::Stop) {
    Expect(call(Command::kDisconnect).status == Status::kOk && observed->active == 0 &&
           observed->starts == 1 && observed->stops == 1, "stop did not join recovery");
  } else {
    if (direct) {
      Expect(!runtime.TransitionGuardArmed() && observed->stops == 1, "opt-out did not release failed tunnel");
    } else if (retry_refresh) {
      Expect(reads == 0, "cached route was not attempted first");
    } else if (refresh) {
      if (review) Expect(reads == 1 && observed->stops == 0, "healthy tunnel stopped before reserve probe");
      else Expect(reads == 2, "backup API not used after failure");
    } else {
      ++revision;
      Expect(wait_for([&] { return observed->entered >= 2; }) && observed->starts == 1 && observed->stops == 0,
             "obsolete probe replaced the tunnel");
    }
    if (retry || retry_refresh) {
      observed->release = true;
      Expect(wait_for([&] { return observed->stops >= 2; }), "bad reserve start did not roll back");
      if (!retry_refresh) observed->release = false;
      Expect(wait_for([&] { return observed->active == 1; }) && runtime.TransitionGuardArmed(),
             "failed replacement lost protection before retry");
    }
    health->mode = 0;
    observed->release = true;
    const bool verified = wait_for([&] {
      const auto body = call(Command::kStatus).body;
      return body.find("effective_profile_digest=" + expected) != std::string::npos &&
             body.find("core_egress_validated=1") != std::string::npos;
    });
    if (!verified) {
      std::cerr << "scenario " << root.filename().string() << " starts " << observed->starts
                << " stops " << observed->stops << " probes " << observed->entered
                << " checks " << health->calls << " reads " << reads << '\n';
    }
    Expect(verified, "replacement not verified");
    if (scenario == RecoveryCase::Switch)
      Expect(observed->failed_reserves == 1, "failed reserve was skipped or retried before direct recovery");
    if (retry_refresh) Expect(reads == 2 && observed->entered == 2, "fresh alternatives were not tried in order");
    Expect(observed->starts == (retry || retry_refresh ? 3 : 2) && observed->stops == (retry || retry_refresh ? 2 : 1) &&
           observed->invalid == 0,
           "unexpected profile, binding or duplicate replacement");
    if (scenario == RecoveryCase::Refresh) {
      observed->release = false;
      health->mode = 2;
      Expect(wait_for([&] { return observed->active == 1; }), "second outage did not trigger a probe");
      health->mode = 0;
      observed->release = true;
      Expect(!second.empty() && wait_for([&] {
        const auto body = call(Command::kStatus).body;
        return body.find("effective_profile_digest=" + second) != std::string::npos &&
               body.find("core_egress_validated=1") != std::string::npos;
      }) && reads == 2 && observed->starts == 3 && observed->stops == 2 && observed->invalid == 0,
             "second outage failed to use the cached reserve without API");
    }
    if (reboot) Expect(reads == 2 && call(Command::kStatus).body.find(";temporary_country=DE") != std::string::npos,
                       "verified reboot did not report the temporary country");
    Expect(call(Command::kDisconnect).status == Status::kOk, "could not disconnect reserve");
    if (reboot) Expect(call(Command::kStatus).body.find(";temporary_country=") == std::string::npos,
                       "temporary country survived disconnect");
  }
  Expect(!runtime.TransitionGuardArmed(), "explicit stop left guard armed");
}

void TestPeriodicEgressSchedule() {
  EgressCheckSchedule schedule;
  Expect(!schedule.IsDue(1000, 1) && !schedule.IsDue(6999, 1) &&
             schedule.IsDue(7600, 1), "healthy egress check ran too frequently or too late");
  schedule.Checked(7600, true);
  Expect(!schedule.IsDue(8000, 2) && !schedule.IsDue(9000, 3) &&
             schedule.IsDue(10000, 3), "network changes did not advance or postponed the probe");
  schedule.Checked(10000, false);
  Expect(!schedule.IsDue(11999, 3) && schedule.IsDue(12200, 3),
         "failed check did not use the fast retry interval");
  schedule.Checked(12200, true);
  Expect(!schedule.IsDue(18000, 3), "successful retry did not restore the healthy interval");
}

void TestPeriodicEgressLifecycle(const std::filesystem::path& root, HANDLE stop) {
  auto core = std::make_unique<ProbeCore>();
  auto* observed = core.get();
  auto probe = std::make_unique<HealthProbe>();
  auto* health = probe.get();
  RuntimeHost runtime(std::move(core), std::move(probe), std::make_unique<Recovery>(),
      root.wstring(), false);
  auto dispatcher = std::make_unique<RuntimeDispatcher>(&runtime,
      std::function<std::optional<CandidateNetworkContext>()>{},
      std::function<bool(std::uint64_t)>{}, 10);
  const auto call = [&](Command command, const std::string& body = "") {
    Frame request{};
    request.command = command;
    request.body = body;
    return dispatcher->Execute(request, stop, ::GetTickCount64() + 5000, nullptr);
  };
  const auto wait_for = [&](const auto& ready) {
    const auto deadline = ::GetTickCount64() + 2000;
    while (!ready() && ::GetTickCount64() < deadline) ::Sleep(1);
    Expect(ready(), "periodic egress lifecycle did not settle");
  };
  const std::string profile = "0\n{}";
  Expect(call(Command::kStageProfile, profile).status == Status::kOk &&
             call(Command::kConnect, ProfileDigest(profile)).status == Status::kOk,
         "periodic egress fixture could not connect");
  health->mode = 1;
  wait_for([&] { return health->calls == 2; });
  Expect(call(Command::kStatus).body.find("core_egress_validated=1") != std::string::npos &&
             health->active == 1 && observed->stops == 0,
         "periodic check blocked status, overlapped, or stopped the TUN");
  Expect(call(Command::kReadTunnelTraffic).body == "1024;2048;1000" && health->active == 1,
         "periodic egress verification interrupted live tunnel measurements");
  const auto stop_started = ::GetTickCount64();
  Expect(call(Command::kDisconnect).status == Status::kOk &&
             ::GetTickCount64() - stop_started < 500 && health->active == 0 &&
             observed->stops == 1,
         "disconnect did not promptly cancel and join the periodic probe");
  ::Sleep(250);
  Expect(health->calls == 2 &&
             call(Command::kStatus).body.find("phase=config_staged;") == 0,
         "periodic check survived explicit disconnect");
  Expect(call(Command::kReadTunnelTraffic).status == Status::kNotReady,
         "a stopped tunnel still returned live measurements");

  health->mode = 0;
  Expect(call(Command::kConnect, ProfileDigest(profile)).status == Status::kOk,
         "new connection inherited cancelled health state");
  health->mode = 2;
  wait_for([&] {
    return call(Command::kStatus).body.find("failure=core_egress_connect_failed") != std::string::npos;
  });
  const auto failed = call(Command::kStatus);
  Expect(failed.body.find("phase=running;") == 0 &&
             failed.body.find("core_egress_validated=0;dns_ready=0") != std::string::npos &&
             observed->stops == 1,
         "periodic failure lost TUN ownership or retained cached green health");
  const auto failed_calls = health->calls.load();
  wait_for([&] { return health->calls >= failed_calls + 2; });
  const auto retrying = call(Command::kStatus);
  Expect(retrying.body.find("phase=running;") == 0 &&
             retrying.body.find("core_egress_validated=0;dns_ready=0") != std::string::npos &&
             health->active <= 1 && !health->overlapped &&
             observed->starts == 2 && observed->stops == 1,
         "failed health did not retry sequentially while retaining the TUN");

  health->mode = 0;
  wait_for([&] {
    const auto recovered = call(Command::kStatus);
    return recovered.body.find("core_egress_validated=1;dns_ready=1") != std::string::npos &&
        recovered.body.find("failure=none;") != std::string::npos;
  });
  Expect(observed->starts == 2 && observed->stops == 1 && !health->overlapped,
         "successful health retry reconnected instead of recovering the current TUN");

  observed->slow_sample = true;
  std::thread sample([&] { call(Command::kReadTunnelTraffic); });
  wait_for([&] { return observed->sampling.load(); });
  const auto stopped = call(Command::kDisconnect);
  sample.join();
  Expect(stopped.status == Status::kOk && observed->stops == 2,
         "a live chart read blocked explicit disconnect");
  health->mode = 0;
  Expect(call(Command::kConnect, ProfileDigest(profile)).status == Status::kOk,
         "healthy successor did not replace failed health");
  const auto successor_calls = health->calls.load();
  health->mode = 1;
  wait_for([&] { return health->calls > successor_calls && health->active == 1; });
  const auto close_started = ::GetTickCount64();
  dispatcher.reset();
  Expect(::GetTickCount64() - close_started < 500 && health->active == 0 &&
             runtime.Snapshot().body.find("core_egress_validated=1") != std::string::npos,
         "shutdown failed to join health check or published its stale failure");
  runtime.Shutdown();
}

void TestPeriodicEgressDeadlineRetainsTun(const std::filesystem::path& root, HANDLE stop) {
  auto core = std::make_unique<ProbeCore>();
  auto* observed = core.get();
  auto probe = std::make_unique<HealthProbe>();
  auto* health = probe.get();
  RuntimeHost runtime(std::move(core), std::move(probe), std::make_unique<Recovery>(),
      root.wstring(), false);
  RuntimeDispatcher dispatcher(&runtime, {}, {}, 2000);
  const auto call = [&](Command command, const std::string& body = "") {
    Frame request{};
    request.command = command;
    request.body = body;
    return dispatcher.Execute(request, stop, ::GetTickCount64() + 5000, nullptr);
  };
  const std::string profile = "0\n{}";
  Expect(call(Command::kStageProfile, profile).status == Status::kOk &&
             call(Command::kConnect, ProfileDigest(profile)).status == Status::kOk,
         "deadline fixture could not connect");
  const auto started = ::GetTickCount64();
  health->mode = 1;
  RuntimeResult result;
  do {
    ::Sleep(10);
    result = call(Command::kStatus);
  } while (result.body.find("failure=core_egress_timeout") == std::string::npos &&
           ::GetTickCount64() - started < 5600);
  Expect(result.body.find("phase=running;") == 0 &&
             result.body.find("failure=core_egress_timeout") != std::string::npos &&
             result.body.find("core_egress_validated=0;dns_ready=0") != std::string::npos &&
             health->active == 0 && health->calls == 2 && observed->stops == 0,
         "periodic deadline exceeded detection budget, overlapped, or released the TUN");
  Expect(call(Command::kDisconnect).status == Status::kOk,
         "timed-out periodic probe could not disconnect");
}

void TestBoundSmartAccessStartupHandoff(const std::filesystem::path& root, HANDLE stop) {
  auto core = std::make_unique<ProbeCore>();
  auto* observed = core.get();
  auto probe = std::make_unique<HealthProbe>();
  auto* health = probe.get();
  auto recovery = std::make_unique<Recovery>();
  auto* restored = recovery.get();
  RuntimeHost runtime(std::move(core), std::move(probe), std::move(recovery),
      root.wstring(), false, nullptr, std::make_unique<TransitionGuard>());
  RuntimeDispatcher dispatcher(&runtime, {}, {}, 10);
  // A real local pipe supplies the kernel-owned client PID; no production Core or network mutation.
  const auto name = std::wstring(kTestPipePrefix) + L"SmartHandoff." + std::to_wstring(::GetCurrentProcessId());
  const HANDLE pipe = ::CreateNamedPipeW(name.c_str(), PIPE_ACCESS_DUPLEX, PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE,
      1, 4096, 4096, 0, nullptr);
  const HANDLE client = ::CreateFileW(name.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
  if (pipe == INVALID_HANDLE_VALUE || client == INVALID_HANDLE_VALUE) {
    Expect(false, "bound Smart fixture could not create its local owner pipe");
    if (client != INVALID_HANDLE_VALUE) ::CloseHandle(client);
    if (pipe != INVALID_HANDLE_VALUE) ::CloseHandle(pipe);
    return;
  }
  const bool connected_pipe = ::ConnectNamedPipe(pipe, nullptr) || ::GetLastError() == ERROR_PIPE_CONNECTED;
  Expect(connected_pipe, "bound Smart fixture owner pipe was not connected");
  const auto call = [&](Command command, const std::string& body = "", unsigned nonce = 1) {
    Frame request{};
    request.command = command; request.body = body;
    request.session_token[0] = 1; request.operation_nonce[0] = static_cast<std::uint8_t>(nonce);
    return dispatcher.Execute(request, stop, ::GetTickCount64() + 5000, pipe);
  };
  const std::string profile = R"(0
{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"direct"},{"type":"vless","tag":"vpn"},
 {"type":"pokrov-smart-access","tag":"pokrov-smart-access-00000000000000000000000000000000","lease_id":"00000000000000000000000000000000",
  "domains":[{"name":"service.example","match":"exact"}],"relay_addresses":["203.0.113.1"]}],
 "route":{"final":"direct","rules":[{"domain":["api.pokrov.space"],"network":"tcp","port":[443],"action":"route","outbound":"vpn"},
  {"domain":["service.example"],"network":"tcp","port":[443],"ip_version":4,"action":"route","outbound":"pokrov-smart-access-00000000000000000000000000000000",
   "pokrov_catalog_window":{"issued_at":"2026-10-05T10:00:00Z","expires_at":"2099-01-01T00:00:00Z","service_id":"owned-service",
    "lease_id":"00000000000000000000000000000000","lease_group":["00000000000000000000000000000000"]}}]},
 "dns":{"servers":[{"tag":"dns-vpn","detour":"vpn"},{"tag":"pokrov-smart-access-dns-00000000000000000000000000000000","address":"https://resolver.example/dns-query","detour":"direct"}],
  "rules":[{"domain":["api.pokrov.space"],"action":"route","server":"dns-vpn","disable_cache":true,"rewrite_ttl":0},
   {"domain":["service.example"],"query_type":["A","AAAA","HTTPS","SVCB"],"action":"route","server":"pokrov-smart-access-dns-00000000000000000000000000000000","disable_cache":true,"rewrite_ttl":0,
    "pokrov_catalog_window":{"issued_at":"2026-10-05T10:00:00Z","expires_at":"2099-01-01T00:00:00Z","service_id":"owned-service",
     "lease_id":"00000000000000000000000000000000","lease_group":["00000000000000000000000000000000"]}}]}})";
  Expect(call(Command::kStageProfile, profile).status == Status::kOk, "bound Smart fixture could not stage");
  const auto clock = ReadBootClock();
  const auto network = call(Command::kReadTransportNetworkContext);
  if (!clock || network.status != Status::kOk) {
    Expect(clock.has_value(), "bound Smart fixture requires the privileged service boot clock");
    Expect(network.status == Status::kOk, "bound Smart fixture requires an available physical network context");
    ::CloseHandle(client); ::CloseHandle(pipe);
    return;
  }
  const auto digest = ProfileDigest(profile);
  const BoundConnectTarget identity{std::string(64, 'a'), digest, clock->boot_ref,
      clock->elapsed_ms, clock->elapsed_ms + 800, network.body};
  auto stale_network = identity;
  stale_network.network_context_ref = "network_" + std::string(32, 'f');
  const auto rejected = call(Command::kConnectWithIdentity, EncodeBoundConnect(stale_network), 3);
  Expect(rejected.status == Status::kNotReady && rejected.body.find("failure=network_context_unavailable") != std::string::npos &&
      observed->starts == 0, "stale network admission lost its fixed cause or started Core");
  const auto connected = call(Command::kConnectWithIdentity, EncodeBoundConnect(identity));
  Expect(connected.status == Status::kOk && connected.body.find("core_egress_validated=1;dns_ready=1") != std::string::npos &&
      connected.body.find("transport_proof_pending=0;transport_lease_active=0") != std::string::npos,
      "ordinary bound Smart start was masked as an unproven ATS lease");
  Identifier session{}, nonce{}; session[0] = 1; nonce[0] = 1;
  const auto owner = EncodeCancellationTarget({session, nonce});
  const auto config = digest + "|{\"platform\":\"windows\",\"capability\":\"saqa1.fixture." + std::string(64, 'a') + "\"}";
  const auto configured = call(Command::kConfigureBoundSmartAccessRuntimeControl, owner + "|" + config);
  Expect(configured.status == Status::kOk && configured.body == "configured=1" && observed->smart_probes == 1,
      "bound Smart control did not join one native probe");
  while (ReadBootClock()->elapsed_ms < identity.deadline_elapsed_ms + 150) ::Sleep(1);
  const auto running = call(Command::kStatus);
  Expect(running.status == Status::kOk && running.body.find("phase=running;") == 0 &&
      observed->stops == 0 && health->calls > 1,
      "handed-off ordinary owner expired at startup deadline or lost periodic VPN checks");
  Expect(call(Command::kConfigureBoundSmartAccessRuntimeControl, owner + "|" + config).body == "configured=1" &&
      observed->smart_probes == 1, "same native owner reprobed after its startup handoff");
  nonce[0] = 2;
  Expect(call(Command::kConfigureBoundSmartAccessRuntimeControl,
      EncodeCancellationTarget({session, nonce}) + "|" + config).body == "connect_owner_changed",
      "foreign owner crossed the configured Smart fence");
  Expect(call(Command::kCancelConnectAndConfirm, owner).body == "settled=1" && observed->stops == 1,
      "exact stop did not settle the handed-off ordinary native owner");
  Expect(call(Command::kStatus).body.find("failure=transition_guard_active;") != std::string::npos,
      "settlement released the physical block");
  Expect(call(Command::kDisconnect).body.find("failure=none;") != std::string::npos,
      "explicit disconnect did not release the physical block");
  // Explicit cancellation wins even when its rollback crosses the deadline.
  Expect(call(Command::kStageProfile, profile).status == Status::kOk, "cancellation fixture could not restage");
  const auto next_network = call(Command::kReadTransportNetworkContext);
  const auto next_clock = ReadBootClock();
  auto next_identity = identity;
  next_identity.boot_ref = next_clock->boot_ref;
  next_identity.started_elapsed_ms = next_clock->elapsed_ms;
  next_identity.deadline_elapsed_ms = next_clock->elapsed_ms + 2000;
  next_identity.network_context_ref = next_network.body;
  restored->before_restore = [&] {
    while (ReadBootClock()->elapsed_ms <= next_identity.deadline_elapsed_ms + 50) ::Sleep(1);
  };
  health->mode = 1;
  const auto calls_before = health->calls.load();
  RuntimeResult cancelled;
  std::thread connecting([&] {
    cancelled = call(Command::kConnectWithIdentity, EncodeBoundConnect(next_identity), 4);
  });
  const auto wait_until = ::GetTickCount64() + 1000;
  while (health->calls == calls_before && ::GetTickCount64() < wait_until) ::Sleep(1);
  Expect(health->calls > calls_before, "cancellation fixture never entered startup probe");
  nonce[0] = 4;
  Expect(call(Command::kCancel, EncodeCancellationTarget({session, nonce})).status == Status::kOk,
      "bound explicit cancellation was rejected");
  connecting.join();
  if (cancelled.body.find("failure=operation_cancelled") == std::string::npos) {
    const auto field = cancelled.body.find(";failure=");
    const auto kind = field == std::string::npos ? cancelled.body : cancelled.body.substr(field + 9);
    std::cerr << "fixture_interruption_result=" << kind.substr(0, kind.find(';')) << '\n';
  }
  Expect(cancelled.status == Status::kNotReady && cancelled.body.find("failure=operation_cancelled") != std::string::npos &&
      cancelled.body.find("phase=config_staged;") == 0 && observed->stops == 2,
      "rollback expiry replaced the first cancellation cause or skipped cleanup");
  ::CloseHandle(client); ::CloseHandle(pipe);
}
}

int main(int argc, char** argv) {
  if (argc == 3 && std::string(argv[1]) == "--recovery-client") return RunRecoveryClient(std::stoul(argv[2]));
  const bool egress_only = argc == 2 && std::string(argv[1]) == "--egress-checks";
  const auto root = std::filesystem::temp_directory_path() /
      ("pokrov-candidate-test-" + std::to_string(::GetCurrentProcessId()));
  std::error_code setup_error;
  std::filesystem::create_directories(root, setup_error);
  if (setup_error) {
    std::cerr << "test directory setup failed: " << setup_error.value() << '\n';
    return 1;
  }
  HANDLE stop = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!egress_only) {
    auto core = std::make_unique<ProbeCore>();
    auto* observed = core.get();
    auto recovery = std::make_unique<Recovery>();
    auto* network_mutations = recovery.get();
    auto probe = std::make_unique<HealthProbe>();
    auto* health = probe.get();
    RuntimeHost runtime(std::move(core), std::move(probe), std::move(recovery), root.wstring(), false);
    const auto initialized = runtime.Initialize();
    if (initialized.status != Status::kOk) {
      std::cerr << "runtime initialization failed: " << initialized.body << '\n';
      ::CloseHandle(stop);
      return 1;
    }
    const auto before = runtime.Snapshot().body;
    std::atomic<bool> current{true};
    const std::string reference = "network_" + std::string(32, 'a');
    RuntimeDispatcher dispatcher(&runtime,
        [&]() -> std::optional<CandidateNetworkContext> {
          return CandidateNetworkContext{{1, reference}, "selection_fixture", "physical-fixture", "ethernet", false};
        }, [&](std::uint64_t revision) { return revision == 1 && current.load(); });
    Frame network_frame{};
    network_frame.command = Command::kReadCandidateNetwork;
    Expect(dispatcher.Execute(network_frame, stop, ::GetTickCount64() + 1000, nullptr).body ==
               "selection_fixture;" + reference + ";ethernet;0",
           "candidate network class and IPv6 capability were not serialized");
    std::array<Frame, 4> frames{};
    std::array<RuntimeResult, 4> results{};
    std::array<std::thread, 4> workers;
    for (std::size_t i = 0; i < workers.size(); ++i) {
      frames[i].command = Command::kProbeCandidate;
      frames[i].session_token[0] = 1;
      frames[i].operation_nonce[0] = static_cast<std::uint8_t>(i + 1);
      frames[i].body = EncodeCandidateProbe({"probe_" + std::to_string(i), 4000, reference, "{\"outbounds\":[]}"});
      workers[i] = std::thread([&, i] {
        results[i] = dispatcher.Execute(frames[i], stop, ::GetTickCount64() + 5000, nullptr);
      });
    }
    const auto deadline = ::GetTickCount64() + 2000;
    while (observed->entered < 4 && ::GetTickCount64() < deadline) ::Sleep(1);
    Expect(observed->active == 4, "candidate probes serialized or changed network ownership");
    Frame fifth = frames[0];
    fifth.body = EncodeCandidateProbe({"fifth", 4000, reference, "{\"outbounds\":[]}"});
    Expect(dispatcher.Execute(fifth, stop, ::GetTickCount64() + 1000, nullptr).body.find("unavailable") != std::string::npos,
           "service admitted more than four probes");
    Frame cancel{};
    cancel.command = Command::kCancelCandidateProbe;
    cancel.body = EncodeCancellationTarget({frames[0].session_token, frames[0].operation_nonce});
    Expect(dispatcher.Execute(cancel, stop, ::GetTickCount64() + 1000, nullptr).status == Status::kOk,
           "exact candidate cancel was rejected");
    workers[0].join();
    Expect(observed->active == 3 && results[0].body.find("cancelled") != std::string::npos,
           "candidate cancellation did not join or cancelled siblings");
    Expect(results[0].body.find("\"stage\":\"http_204\"") != std::string::npos &&
               results[0].body.find("\"probe_error\":") != std::string::npos &&
               results[0].body.find("\"elapsed_ms\":10") != std::string::npos &&
               results[0].body.find("\"primary_error\":") != std::string::npos,
           "candidate cancellation discarded the completed Core error and timing");
    Frame reply{};
    reply.kind = FrameKind::kResponse;
    reply.command = Command::kProbeCandidate;
    reply.status = results[0].status;
    reply.correlation_id[0] = 1;
    reply.session_token = frames[0].session_token;
    reply.body = results[0].body;
    const auto reply_bytes = Encode(reply);
    Expect(reply.body.size() > kMaxControlBodySize &&
               Decode(reply_bytes.data(), reply_bytes.size()) == reply,
           "current Core candidate diagnostic did not survive the IPC response boundary");
    current = false;
    for (std::size_t i = 1; i < workers.size(); ++i) {
      workers[i].join();
      Expect(results[i].body.find("\"failure_kind\":\"network_changed\"") != std::string::npos,
             "late probe proof survived network change");
      Expect(results[i].body.find("\"stage\":\"http_204\"") != std::string::npos &&
                 results[i].body.find("\"probe_error\":") != std::string::npos &&
                 results[i].body.find("\"duration_ms\":15") != std::string::npos &&
                 results[i].body.find("\"primary_error\":") != std::string::npos,
             "network change discarded the completed Core diagnostic");
    }
    current = true;
    observed->release = true;
    Expect(dispatcher.Execute(fifth, stop, ::GetTickCount64() + 1000, nullptr).body.find("\"success\":true") != std::string::npos,
           "settled probe slot could not be reused");
    Expect(observed->active == 0 && observed->starts == 0 && observed->stops == 0 && observed->invalid == 0 &&
               network_mutations->mutations == 0 && runtime.Snapshot().body == before,
           "isolated probe changed TUN state or failed to close");

    // Start one probe first, hold the tunnel in egress verification, then
    // start a second probe. Neither side may wait for the other to finish.
    const std::string profile = "0\n{}";
    const auto command = [&](Command kind, const std::string& body = "") {
      Frame frame{};
      frame.command = kind;
      frame.body = body;
      return dispatcher.Execute(frame, stop, ::GetTickCount64() + 6000, nullptr);
    };
    Expect(command(Command::kStageProfile, profile).status == Status::kOk, "could not stage test tunnel");
    observed->release = false;
    health->mode = 1;
    const auto start_probe = [&](int i) {
      workers[i] = std::thread([&, i] {
        results[i] = dispatcher.Execute(frames[i], stop, ::GetTickCount64() + 6000, nullptr);
      });
      const auto limit = ::GetTickCount64() + 1200;
      while (observed->active < i + 1 && ::GetTickCount64() < limit) ::Sleep(1);
      Expect(observed->active == i + 1, "candidate waited for the tunnel to finish connecting");
    };
    start_probe(0);
    RuntimeResult connected{};
    std::thread connecting([&] { connected = command(Command::kConnect, ProfileDigest(profile)); });
    const auto limit = ::GetTickCount64() + 1200;
    while (!health->active && ::GetTickCount64() < limit) ::Sleep(1);
    Expect(health->active == 1, "tunnel startup blocked by an active probe");
    start_probe(1);
    health->mode = 0;
    connecting.join();
    Expect(connected.status == Status::kOk && observed->starts == 1 && observed->active == 2,
           "tunnel failed or waited for reserve traffic");
    observed->release = true;
    for (int i = 0; i < 2; ++i) {
      workers[i].join();
      Expect(results[i].body.find("\"success\":true") != std::string::npos, "concurrent probe failed");
    }
    Expect(command(Command::kDisconnect).status == Status::kOk, "test tunnel did not disconnect");
  }
  if (argc != 2 || std::string(argv[1]) != "--candidate-response") {
    TestRecoveryResponse();
    TestDetachedRecovery(root / "detached-direct", stop, RecoveryCase::DirectWhileRetrying);
    TestDetachedRecovery(root / "detached-refresh", stop, RecoveryCase::Refresh);
    TestDetachedRecovery(root / "detached-retry-refresh", stop, RecoveryCase::RetryRefresh);
    TestDetachedRecovery(root / "detached-continuity", stop, RecoveryCase::Continuity);
    TestDetachedRecovery(root / "detached-reboot", stop, RecoveryCase::Reboot);
    TestDetachedRecovery(root / "detached-withdrawn", stop, RecoveryCase::Withdrawn);
    TestDetachedRecovery(root / "detached-rejoin", stop, RecoveryCase::Rejoined);
    TestDetachedRecovery(root / "detached-revoke", stop, RecoveryCase::Revoke);
    TestDetachedRecovery(root / "detached-throttle", stop, RecoveryCase::Throttle);
    TestPeriodicEgressSchedule();
    TestDetachedRecovery(root / "detached", stop, RecoveryCase::Switch);
    TestDetachedRecovery(root / "detached-stop", stop, RecoveryCase::Stop);
    TestDetachedRecovery(root / "detached-retry", stop, RecoveryCase::Retry);
    TestPeriodicEgressLifecycle(root / "periodic", stop);
    TestPeriodicEgressDeadlineRetainsTun(root / "periodic-deadline", stop);
    if (!egress_only) TestBoundSmartAccessStartupHandoff(root / "bound-smart", stop);
  }
  ::CloseHandle(stop);
  std::filesystem::remove_all(root);
  return failures == 0 ? 0 : 1;
}
