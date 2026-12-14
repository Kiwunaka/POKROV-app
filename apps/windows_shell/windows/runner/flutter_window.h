#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <array>
#include <map>
#include <vector>

#include "win32_window.h"
#include "runtime_task_runner.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         std::string initial_acquisition_uri = "",
                         bool start_hidden = false);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  bool QueueRuntime(pokrov::service::Command command, std::string body,
                    RuntimeTaskRunner::Completion completion,
                    std::string connect_request_id = "");
  std::unique_ptr<RuntimeTaskRunner> runtime_tasks_;
  std::unique_ptr<RuntimeTaskRunner> diagnostic_tasks_;
  std::array<std::unique_ptr<RuntimeTaskRunner>, 4> candidate_tasks_;
  struct PendingCandidate {
    std::shared_ptr<pokrov::service::ServiceCallControl> control;
    std::size_t worker;
    std::vector<std::function<void(bool)>> cancellation_completions;
  };
  std::map<std::string, PendingCandidate> pending_candidates_;
  bool candidate_settlement_lost_ = false;
  std::shared_ptr<pokrov::service::ServiceCallControl> pending_connect_;
  std::string pending_connect_request_id_;
  std::string stopped_connect_request_id_;
  bool pending_connect_bound_ = false;
  bool pending_connect_promoted_ = false;
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      acquisition_links_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      windows_shell_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      runtime_engine_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> notice_channel_;
  std::map<UINT, std::string> notice_ids_;
  UINT next_notice_id_ = 100;
  std::string pending_acquisition_uri_;
  bool acquisition_links_ready_ = false;
  std::string expected_profile_digest_;
  bool start_hidden_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
