#include <windows.h>

#include <atomic>
#include <cstring>
#include <iostream>
#include <fstream>
#include <filesystem>
#include <thread>
#include <vector>

#include "service_pipe_client.h"
#include "service_client.h"
#include "service_dispatcher.h"
#include "service_profile_identity.h"
#include "service_runtime.h"
#include "service_security.h"
#include "service_server.h"

#ifdef _DEBUG
namespace pokrov::service {
bool StopWindowsLocalDpiChild(HANDLE& job, HANDLE& process);

class RuntimeDispatcherRetryTestAccess {
 public:
  static RuntimeResult ReadDuringMaintenance(RuntimeDispatcher& dispatcher, const Frame& request) {
    auto owner = std::make_shared<RuntimeDispatcher::ActiveConnect>();
    owner->local_dpi_owner = true;
    owner->cleanup_attempted = true;
    std::unique_lock<std::mutex> execution(dispatcher.execution_lock_);
    {
      std::lock_guard<std::mutex> state(dispatcher.state_lock_);
      owner->local_dpi_maintenance_active = true;
      dispatcher.active_connect_ = owner;
    }
    RuntimeResult result;
    std::thread reader([&] {
      result = dispatcher.Execute(request, nullptr, ::GetTickCount64() + 1000, nullptr);
    });
    ::Sleep(100);
    {
      std::lock_guard<std::mutex> state(dispatcher.state_lock_);
      owner->local_dpi_maintenance_active = false;
      execution.unlock();
      dispatcher.watch_changed_.notify_all();
    }
    reader.join();
    return result;
  }

  static void HoldProof(RuntimeDispatcher& dispatcher, HANDLE entered, HANDLE job, HANDLE child,
                        std::atomic<bool>& cancelled, std::atomic<bool>& child_stopped) {
    auto owner = std::make_shared<RuntimeDispatcher::ActiveConnect>();
    owner->local_dpi_owner = true;
    owner->cleanup_attempted = true;  // This fixture owns the controlled proof.
    std::unique_lock<std::mutex> execution(dispatcher.execution_lock_);
    {
      std::lock_guard<std::mutex> state(dispatcher.state_lock_);
      owner->local_dpi_maintenance_active = true;
      dispatcher.active_connect_ = owner;
    }
    ::SetEvent(entered);
    const auto deadline = ::GetTickCount64() + 3000;
    while (!owner->local_dpi_cancelled && ::GetTickCount64() < deadline) ::Sleep(1);
    cancelled = owner->local_dpi_cancelled.load();
    child_stopped = StopWindowsLocalDpiChild(job, child);
    {
      std::lock_guard<std::mutex> state(dispatcher.state_lock_);
      owner->local_dpi_maintenance_active = false;
    }
  }
};
}  // namespace pokrov::service

namespace {
using namespace pokrov::service;
int failures = 0;
void Expect(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; ++failures; }
}
Identifier NewId() {
  static std::atomic<unsigned> next{1};
  const unsigned value = next++;
  Identifier result{};
  std::memcpy(result.data(), &value, sizeof(value));
  return result;
}
std::uint64_t Now() {
  FILETIME time{};
  ::GetSystemTimeAsFileTime(&time);
  ULARGE_INTEGER ticks{};
  ticks.LowPart = time.dwLowDateTime;
  ticks.HighPart = time.dwHighDateTime;
  return (ticks.QuadPart - 116444736000000000ULL) / 10000ULL;
}
bool Transfer(HANDLE pipe, void* data, std::size_t size, bool write) {
  auto* bytes = static_cast<std::uint8_t*>(data);
  while (size > 0) {
    DWORD transferred = 0;
    const BOOL ok = write ? ::WriteFile(pipe, bytes, static_cast<DWORD>(size), &transferred, nullptr)
                          : ::ReadFile(pipe, bytes, static_cast<DWORD>(size), &transferred, nullptr);
    if (!ok || transferred == 0) return false;
    bytes += transferred;
    size -= transferred;
  }
  return true;
}
class Session {
 public:
  explicit Session(const std::wstring& name) {
    const auto deadline = ::GetTickCount64() + 3000;
    do {
      pipe = OpenNamedPipeClient(name.c_str(), 100);
      if (pipe != INVALID_HANDLE_VALUE) break;
      ::Sleep(10);
    } while (::GetTickCount64() < deadline);
    if (pipe == INVALID_HANDLE_VALUE) return;
    Send({FrameKind::kHelloRequest, Command::kHello, Status::kNone, NewId(), {}, {}, 0,
          kCapabilityProtocolV1 | kCapabilityStatus | kCapabilityRuntimeControl |
              kCapabilityProfileIdentity | kCapabilityCancellation, ""});
    const auto hello = Read();
    if (hello) token = hello->session_token;
  }
  ~Session() { if (pipe != INVALID_HANDLE_VALUE) ::CloseHandle(pipe); }
  Frame Request(Command command, const std::string& body = "") {
    return {FrameKind::kRequest, command, Status::kNone, NewId(), token, NewId(), Now() + 10000, 0, body};
  }
  bool Send(const Frame& frame) {
    auto bytes = Encode(frame);
    return !bytes.empty() && Transfer(pipe, bytes.data(), bytes.size(), true);
  }
  std::optional<Frame> Read() {
    std::array<std::uint8_t, kFrameHeaderSize> header{};
    if (!Transfer(pipe, header.data(), header.size(), false)) return std::nullopt;
    const auto size = ExpectedFrameSize(header.data(), header.size());
    if (!size) return std::nullopt;
    std::vector<std::uint8_t> bytes(*size);
    std::copy(header.begin(), header.end(), bytes.begin());
    if (*size > header.size() &&
        !Transfer(pipe, bytes.data() + header.size(), *size - header.size(), false)) return std::nullopt;
    return Decode(bytes.data(), bytes.size());
  }
  std::optional<Frame> Call(Command command, const std::string& body = "") {
    return Send(Request(command, body)) ? Read() : std::nullopt;
  }
  HANDLE pipe = INVALID_HANDLE_VALUE;
  Identifier token{};
};
bool Has(const std::optional<Frame>& frame, Status status, const char* body = "") {
  return frame && frame->status == status && frame->body.find(body) != std::string::npos;
}
class FakeCore : public CoreRuntime {
 public:
  std::string Initialize(const RuntimeDirectories&) override { return ""; }
  std::string SecureFile(const std::wstring&) override { return ""; }
  std::string Start(const std::wstring&, bool) override { ++starts; return ""; }
  std::string Stop() override { ++stops; return ""; }
  std::atomic<int> starts{0}, stops{0};
};
class BlockingProbe final : public RuntimeEgressProbe {
 public:
  std::string Verify(const CheckInterruption& interrupted, bool = false,
                     std::uint64_t = 0, EgressProbeReserve = EgressProbeReserve::kStatic,
                     std::uint32_t = 3000) override {
    const auto generation = ++entered;
    const auto deadline = ::GetTickCount64() + hold_ms.load();
    while (released < generation && ::GetTickCount64() < deadline) {
      if (!ignore_interruption && interrupted &&
          interrupted() != OperationInterruption::kNone) return "cancelled";
      ::Sleep(1);
    }
    return released >= generation ? "" : "fixture_timeout";
  }
  void WaitFor(int generation) {
    const auto deadline = ::GetTickCount64() + 3000;
    while (entered < generation && ::GetTickCount64() < deadline) ::Sleep(1);
    Expect(entered == generation, "Connect never reached the controlled probe");
  }
  std::atomic<int> entered{0}, released{0};
  std::atomic<bool> ignore_interruption{false};
  std::atomic<DWORD> hold_ms{5000};
};
class FakeRecovery final : public RuntimeRecovery {
 public:
  bool RequiresRecovery() const override { return false; }
  const char* StageName() const override { return "fixture"; }
  std::string Begin() override { return ""; }
  std::string Record(RecoveryStage) override { return ""; }
  std::string BeginRollback() override { return ""; }
  std::string RestoreNetworkState() override { ++restores; return ""; }
  std::string CompleteRollback() override { return ""; }
  std::atomic<int> restores{0};
};
class CommitBarrier final : public ServiceEventSink {
 public:
  bool Record(ServiceEvent event, ServiceEventOutcome outcome) override {
    if (pause && event == ServiceEvent::kRuntimeCommit && outcome == ServiceEventOutcome::kSucceeded) {
      entered = true;
      const auto deadline = ::GetTickCount64() + 5000;
      while (!resume && ::GetTickCount64() < deadline) ::Sleep(1);
    }
    return true;
  }
  bool RecordSystemBoot(std::uint64_t) override { return true; }
  bool RecordIpcRequest(Command, const Identifier&) override { return true; }
  bool RecordIpcResponse(Command, Status, const Identifier&) override { return true; }
  std::atomic<bool> pause{false}, entered{false}, resume{false};
};

void TestRecoveryReadsDuringEgress(const std::wstring& root) {
  struct RecoveryReadCore final : FakeCore {
    int SmartAccessRuntimeControlVersion() const override { return 1; }
    std::string ReadTunnelTraffic() override { return "1024;2048;1000"; }
    std::string ReadSmartAccessRestrictions() override { return R"({"entries":[]})"; }
    std::string ReadSmartAccessLeases() override { return R"({"lease_ids":[]})"; }
  };
  auto probe = std::make_unique<BlockingProbe>();
  auto* check = probe.get();
  check->released = 1;
  RuntimeHost runtime(std::make_unique<RecoveryReadCore>(), std::move(probe),
                      std::make_unique<FakeRecovery>(), root, false);
  const std::string profile = "0\n{\"inbounds\":[{\"type\":\"tun\"}]}";
  const auto digest = ProfileDigest(profile);
  Expect(runtime.Initialize().status == Status::kOk && runtime.StageProfile(profile).status == Status::kOk &&
             runtime.Connect(digest).status == Status::kOk, "recovery read fixture did not connect");
  RuntimeDispatcher dispatcher(&runtime, {}, {}, 20);
  int generation = 1;
  for (const auto command : {Command::kReadSmartAccessRestrictions, Command::kReadSmartAccessLeases}) {
    check->WaitFor(++generation);
    const bool journal = command == Command::kReadSmartAccessRestrictions;
    const Frame read{FrameKind::kRequest, command, Status::kNone, NewId(), NewId(), NewId(),
                     Now() + 3000, 0, journal ? "" : digest};
    std::thread finish_probe([check, generation] {
      ::Sleep(80);
      check->released = generation;
    });
    const auto response = dispatcher.Execute(read, nullptr, ::GetTickCount64() + 3000, nullptr);
    Expect(check->released == generation && response.status == Status::kOk &&
               response.body == (journal ? R"({"entries":[]})" : R"({"lease_ids":[]})"),
           "recovery read cancelled the active egress proof or lost its result to runtime_busy");
    finish_probe.join();
  }
  check->released = generation + 10;
  const Frame traffic{FrameKind::kRequest, Command::kReadTunnelTraffic, Status::kNone,
                      NewId(), NewId(), NewId(), Now() + 1000, 0, ""};
  const auto totals = RuntimeDispatcherRetryTestAccess::ReadDuringMaintenance(dispatcher, traffic);
  Expect(totals.status == Status::kOk && totals.body == "1024;2048;1000",
         "a brief maintenance check interrupted the live traffic chart");
}

void TestStopDuringLocalDpiProof(const std::wstring& root) {
  auto core = std::make_unique<FakeCore>();
  auto* core_state = core.get();
  auto probe = std::make_unique<BlockingProbe>();
  probe->released = 1;
  RuntimeHost runtime(std::move(core), std::move(probe), std::make_unique<FakeRecovery>(), root, false);
  const std::string profile = "0\n{\"inbounds\":[{\"type\":\"tun\"}]}";
  Expect(runtime.Initialize().status == Status::kOk && runtime.StageProfile(profile).status == Status::kOk &&
         runtime.Connect(ProfileDigest(profile)).status == Status::kOk, "retry Stop fixture did not connect");
  wchar_t executable[MAX_PATH]{};
  const auto size = ::GetModuleFileNameW(nullptr, executable, MAX_PATH);
  HANDLE job = ::CreateJobObjectW(nullptr, nullptr);
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  const bool configured = job != nullptr && ::SetInformationJobObject(job, JobObjectExtendedLimitInformation,
      &limits, sizeof(limits));
  std::wstring command = L"\"" + std::wstring(executable, size) + L"\" --local-dpi-test-child";
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  const bool created = configured && size > 0 && size < MAX_PATH &&
      ::CreateProcessW(executable, command.data(), nullptr, nullptr, FALSE,
                       CREATE_SUSPENDED | CREATE_NO_WINDOW, nullptr, nullptr, &startup, &process);
  if (!created) {
    Expect(false, "retry Stop fixture child was not created");
    if (job) ::CloseHandle(job);
    return;
  }
  const bool assigned = ::AssignProcessToJobObject(job, process.hProcess);
  HANDLE witness = nullptr;
  const bool duplicated = ::DuplicateHandle(::GetCurrentProcess(), process.hProcess, ::GetCurrentProcess(),
      &witness, SYNCHRONIZE, FALSE, 0);
  const bool resumed = ::ResumeThread(process.hThread) != static_cast<DWORD>(-1);
  ::CloseHandle(process.hThread);
  if (!assigned || !duplicated || !resumed) {
    Expect(false, "retry Stop fixture could not own its child");
    ::TerminateProcess(process.hProcess, 1);
    ::CloseHandle(process.hProcess);
    if (witness) ::CloseHandle(witness);
    ::CloseHandle(job);
    return;
  }
  const HANDLE entered = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  const HANDLE stop = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  std::atomic<bool> cancelled{false}, child_stopped{false};
  {
    RuntimeDispatcher dispatcher(&runtime);
    std::thread proof([&] { RuntimeDispatcherRetryTestAccess::HoldProof(
        dispatcher, entered, job, process.hProcess, cancelled, child_stopped); });
    Expect(::WaitForSingleObject(entered, 3000) == WAIT_OBJECT_0, "retry proof fixture did not start");
    const Frame request{FrameKind::kRequest, Command::kDisconnect, Status::kNone,
                        NewId(), NewId(), NewId(), Now() + 10000, 0, ""};
    const auto result = dispatcher.Execute(request, stop, ::GetTickCount64() + 3000, nullptr);
    proof.join();
    Expect(result.status == Status::kOk && result.body.find("phase=config_staged") != std::string::npos &&
           cancelled && child_stopped && ::WaitForSingleObject(witness, 0) == WAIT_OBJECT_0 &&
           core_state->stops == 1,
           "Stop during local DPI proof returned busy or left its owned child running");
  }
  ::CloseHandle(entered);
  ::CloseHandle(stop);
  ::CloseHandle(witness);
}
}  // namespace
#endif

int main(int argc, char** argv) {
#ifdef _DEBUG
  if (argc == 2 && std::string(argv[1]) == "--local-dpi-test-child") {
    ::Sleep(10000);
    return 0;
  }
  using namespace pokrov::service;
  wchar_t temporary[MAX_PATH]{}, root_path[MAX_PATH]{};
  if (!::GetTempPathW(MAX_PATH, temporary) ||
      !::GetTempFileNameW(temporary, L"pkc", 0, root_path)) {
    std::cerr << "temporary test path failed: " << ::GetLastError() << '\n';
    return 1;
  }
  ::DeleteFileW(root_path);
  if (!::CreateDirectoryW(root_path, nullptr)) {
    std::cerr << "temporary test directory failed: " << ::GetLastError() << '\n';
    return 1;
  }
  const std::wstring root(root_path);
  const bool local_dpi = argc == 2 && std::string(argv[1]) == "--local-dpi-stop";
  if (!local_dpi) TestRecoveryReadsDuringEgress(root);
  if (local_dpi || (argc == 2 && std::string(argv[1]) == "--recovery-read")) {
    if (local_dpi) TestStopDuringLocalDpiProof(root);
    ::DeleteFileW((root + L"\\working\\configs\\managed-profile.json").c_str());
    for (const auto* suffix : {L"\\working\\configs", L"\\working\\data", L"\\working", L"\\data", L"\\temp", L""}) {
      ::RemoveDirectoryW((root + suffix).c_str());
    }
    return failures == 0 ? 0 : 1;
  }
  const auto pipe = std::wstring(kTestPipePrefix) + L"Cancellation." + std::to_wstring(::GetCurrentProcessId());
  const HANDLE stop = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  auto core = std::make_unique<FakeCore>();
  auto* core_state = core.get();
  auto probe = std::make_unique<BlockingProbe>();
  auto* probe_state = probe.get();
  auto recovery = std::make_unique<FakeRecovery>();
  auto* recovery_state = recovery.get();
  {
    CommitBarrier commit;
    RuntimeHost runtime(std::move(core), std::move(probe), std::move(recovery), root, false, &commit);
    DWORD server_result = ERROR_INVALID_DATA;
    std::thread server([&] { server_result = RunPipeServerForTest(pipe, CurrentProcessUserSid(), stop, &runtime); });
    {
      Session first(pipe), control(pipe);
      Expect(!IsZeroIdentifier(first.token) && !IsZeroIdentifier(control.token), "IPC hello failed");
      const std::string profile = "0\n{\"inbounds\":[{\"type\":\"tun\"}]}";
      Expect(Has(control.Call(Command::kInitialize), Status::kOk), "IPC initialize failed");
      ServiceCallControl stopped_owner;
      stopped_owner.completed = true;
      const auto clean_stop = InvokeServiceForTest(
          pipe, Command::kCancelConnectAndConfirm, "", &stopped_owner);
      auto expected = ProfileDigest(profile);
      Expect(clean_stop.command_accepted && clean_stop.connect_stopped &&
                 clean_stop.trusted && clean_stop.compatible &&
                 ClearStoppedProfileIntent(clean_stop, expected) && expected.empty(),
             "settled bound Stop did not use clean native Status to clear profile intent");
      ServiceCallControl other_owner;
      other_owner.completed = true;
      other_owner.bound_cancellation_target = EncodeCancellationTarget({first.token, NewId()});
      const auto unsettled = InvokeServiceForTest(
          pipe, Command::kCancelConnectAndConfirm, "", &other_owner);
      Expect(unsettled.command_accepted && !unsettled.connect_stopped &&
                 unsettled.phase == "artifact_missing",
             "unsettled bound Stop obtained a runtime Status");
      Expect(Has(control.Call(Command::kStageProfile, profile), Status::kOk), "IPC stage failed");
      const auto staged_stop = InvokeServiceForTest(
          pipe, Command::kCancelConnectAndConfirm, "", &stopped_owner);
      expected = std::string(64, 'a');
      Expect(staged_stop.connect_stopped && staged_stop.phase == "config_staged" &&
                 !ClearStoppedProfileIntent(staged_stop, expected) &&
                 BindSnapshotToProfileIntent(staged_stop, expected).failure == "profile_identity_mismatch",
             "settled Stop cleared intent or suppressed a staged profile mismatch");
      const auto unbound_connect = InvokeServiceForTest(pipe, Command::kConnect, "");
      Expect(!unbound_connect.command_accepted && !unbound_connect.running &&
                 core_state->starts == 0,
             "Connect without a new intended profile reused staged state");
      const auto connect = first.Request(Command::kConnect, ProfileDigest(profile));
      Expect(first.Send(connect), "first connect was not sent");
      probe_state->WaitFor(1);
      Expect(Has(control.Call(Command::kDiagnosticState), Status::kUnsupported, "diagnostic_capability_required"),
             "crash diagnostics did not require negotiated capability");
      const auto empty_crashes = InvokeServiceForTest(pipe, Command::kDiagnosticState, "");
      Expect(empty_crashes.command_accepted && empty_crashes.crash_diagnostics.empty(),
             "missing crash files did not return an empty accepted result during connect");
      const auto crash_root = std::filesystem::path(root) / L"Crash";
      std::filesystem::create_directory(crash_root);
      const auto crash_path = crash_root / L"service-crash-profile.v1.log";
      {
        std::ofstream crash(crash_path, std::ios::binary);
        crash << "POKROV_WINDOWS_CRASH_V1|time=133700000000000000|process=service|exception=0xc0000005|frames=service+0x1234\n";
      }
      const auto crashes = InvokeServiceForTest(pipe, Command::kDiagnosticState, "");
      Expect(crashes.command_accepted && crashes.crash_diagnostics.size() == 1 &&
                 crashes.crash_diagnostics.front().error_code == "CRASH-003",
             "service crash file did not reach the authenticated client during connect");
      {
        std::ofstream corrupt(crash_path, std::ios::binary);
        corrupt << "token=fixture-canary path=C:\\fixture\\private";
      }
      const auto corrupt_crashes = InvokeServiceForTest(pipe, Command::kDiagnosticState, "");
      Expect(!corrupt_crashes.command_accepted && corrupt_crashes.crash_diagnostics.empty(),
             "corrupt crash file was reported as a successful empty diagnostic state");
      std::filesystem::remove(crash_path);
      std::filesystem::remove(crash_root);
      Expect(Has(control.Call(Command::kStatus), Status::kOk, "phase=connecting"),
             "status blocked behind Connect or did not expose pending state");
      Expect(Has(control.Call(Command::kStageProfile, profile), Status::kNotReady, "runtime_busy"),
             "concurrent mutation crossed the runtime owner");
      const auto wrong_target = EncodeCancellationTarget({first.token, NewId()});
      Expect(Has(control.Call(Command::kCancel, wrong_target), Status::kNotReady, "operation_not_active"),
             "foreign operation nonce cancelled the active connection");
      Expect(Has(control.Call(Command::kCancel,
                 EncodeCancellationTarget({control.token, connect.operation_nonce})),
                 Status::kNotReady, "operation_not_active"),
             "foreign session token cancelled the active connection");
      const auto target = EncodeCancellationTarget({first.token, connect.operation_nonce});
      const auto cancel = control.Request(Command::kCancel, target);
      const auto start = ::GetTickCount64();
      Expect(control.Send(cancel) && Has(control.Read(), Status::kOk, "cancellation_requested"),
             "valid correlated cancellation was not accepted");
      Expect(Has(first.Read(), Status::kNotReady, "operation_cancelled"),
             "cancelled Connect published success");
      std::cout << "ipc_cancel_rollback_ms=" << ::GetTickCount64() - start << '\n';
      Expect(core_state->starts == 1 && core_state->stops == 1 && recovery_state->restores == 1,
             "cancellation did not serialize one Core stop and network restore");
      Expect(control.Send(cancel) && Has(control.Read(), Status::kReplay), "cancel replay was accepted");
      const auto next = first.Request(Command::kConnect, ProfileDigest(profile));
      Expect(first.Send(next), "second connect was not sent");
      probe_state->WaitFor(2);
      Expect(Has(control.Call(Command::kCancel, target), Status::kNotReady, "operation_not_active"),
             "late cancellation reached the next connection generation");
      Expect(Has(control.Call(Command::kDisconnect), Status::kNotReady, "runtime_busy"),
             "concurrent disconnect raced the pending connection");
      probe_state->released = 2;
      Expect(Has(first.Read(), Status::kOk, "phase=running"), "fresh operation did not survive stale cancellation");
      Expect(Has(control.Call(Command::kDisconnect), Status::kOk, "phase=config_staged"),
             "final network rollback failed");
      Expect(core_state->stops == 2 && recovery_state->restores == 2, "final runtime ownership counts differ");
      // Cancel after RuntimeHost's final cooperative check, while its commit
      // event is being recorded. Dispatcher completion must still fence it.
      commit.pause = true;
      probe_state->released = 3;
      const auto committed_connect = first.Request(Command::kConnect, ProfileDigest(profile));
      Expect(first.Send(committed_connect), "commit-race connect was not sent");
      const auto barrier_deadline = ::GetTickCount64() + 3000;
      while (!commit.entered && ::GetTickCount64() < barrier_deadline) ::Sleep(1);
      Expect(commit.entered, "runtime did not reach post-commit barrier");
      Expect(Has(control.Call(Command::kCancel,
                 EncodeCancellationTarget({first.token, committed_connect.operation_nonce})),
                 Status::kOk, "cancellation_requested"), "post-commit cancellation was not accepted");
      commit.resume = true;
      Expect(Has(first.Read(), Status::kNotReady, "operation_cancelled"),
             "completion race published success after acknowledging cancellation");
      Expect(core_state->stops == 3 && recovery_state->restores == 3,
             "post-commit cancellation did not roll back the network owner");
      ServiceCallControl automatic;
      ServiceRuntimeSnapshot automatic_result;
      std::thread native_client([&] {
        automatic_result = InvokeServiceForTest(pipe, Command::kConnect,
                                                ProfileDigest(profile), &automatic);
      });
      probe_state->WaitFor(4);
      automatic.cancel_requested = true;
      native_client.join();
      Expect(!automatic_result.command_accepted && automatic_result.compatible &&
                 automatic_result.failure == "operation_cancelled" &&
                 core_state->stops == 4 && recovery_state->restores == 4,
             "native client's cancellation monitor did not complete correlated rollback");

      probe_state->ignore_interruption = true;
      ServiceCallControl closing;
      std::thread closing_client([&] {
        InvokeServiceForTest(pipe, Command::kConnect, ProfileDigest(profile), &closing);
      });
      probe_state->WaitFor(5);
      const auto close_started = ::GetTickCount64();
      closing.cancel_requested = true;
      closing.abandon_wait = true;
      closing_client.join();
      Expect(::GetTickCount64() - close_started < 1500,
             "native shutdown waited for a blocking remote operation");
      probe_state->released = 5;
      const auto rollback_deadline = ::GetTickCount64() + 3000;
      bool rollback_settled = false;
      while (::GetTickCount64() < rollback_deadline) {
        if (core_state->stops == 5 &&
            Has(control.Call(Command::kStatus), Status::kOk, "phase=config_staged")) {
          rollback_settled = true;
          break;
        }
        ::Sleep(1);
      }
      Expect(rollback_settled, "abandoned wait failed to settle remote cancellation");

      // Core startup and egress verification can exceed the former
      // 30-second Connect frame deadline.
      probe_state->ignore_interruption = false;
      probe_state->hold_ms = 45000;
      ServiceRuntimeSnapshot slow_result;
      std::thread slow_client([&] {
        slow_result = InvokeServiceForTest(pipe, Command::kConnect,
                                           ProfileDigest(profile));
      });
      probe_state->WaitFor(6);
      ::Sleep(35000);
      probe_state->released = 6;
      slow_client.join();
      if (!slow_result.command_accepted || !slow_result.running) {
        std::cout << "slow_connect_phase=" << slow_result.phase
                  << " failure=" << slow_result.failure << '\n';
      }
      Expect(slow_result.command_accepted && slow_result.running &&
                 slow_result.core_egress_validated,
             "ordinary Connect timed out before a slow Core could finish");
      const auto slow_disconnect = InvokeServiceForTest(
          pipe, Command::kDisconnect, "");
      Expect(slow_disconnect.command_accepted &&
                 slow_disconnect.phase == "config_staged",
             "slow Connect did not release its network owner");
    }
    ::SetEvent(stop);
    server.join();
    Expect(server_result == ERROR_SUCCESS, "IPC server did not shut down cleanly");
  }
  ::CloseHandle(stop);
  ::DeleteFileW((root + L"\\working\\configs\\managed-profile.json").c_str());
  for (const auto* suffix : {L"\\working\\configs", L"\\working\\data", L"\\working", L"\\data", L"\\temp", L""}) {
    ::RemoveDirectoryW((root + suffix).c_str());
  }
  return failures == 0 ? 0 : 1;
#else
  return 1;
#endif
}
