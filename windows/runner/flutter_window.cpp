#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  // windowManager.destroy() only posts WM_QUIT, so the top-level window is
  // still alive when this runs. Tearing the controller down destroys the
  // Flutter child window, which sends WM_PARENTNOTIFY back to
  // MessageHandler. Assigning nullptr clears the pointer before the
  // controller is deleted, so that message no longer reaches a controller
  // that is halfway through destruction (letting the member's destructor do
  // it would leave the pointer set and crash in FlutterWindowsView).
  SetKeepAwake(false);
  keep_awake_channel_ = nullptr;
  flutter_controller_ = nullptr;
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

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

  keep_awake_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "ziptop/keep_awake",
          &flutter::StandardMethodCodec::GetInstance());
  keep_awake_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto* on = std::get_if<bool>(call.arguments());
        if (call.method_name() != "set" || on == nullptr) {
          result->NotImplemented();
          return;
        }
        SetKeepAwake(*on);
        result->Success();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    // ZipTop: "--minimized" (start with Windows) keeps the window hidden;
    // the app then lives in the notification area until it is opened.
    if (wcsstr(::GetCommandLineW(), L"--minimized") != nullptr) {
      return;
    }
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  SetKeepAwake(false);
  keep_awake_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Keeping awake: the power request keeps the display on, but only this
  // stops the screen saver. Windows asks the foreground window first, which
  // a full-screen window is, and returning 0 cancels it.
  if (message == WM_SYSCOMMAND && keep_awake_) {
    const WPARAM command = wparam & 0xFFF0;
    if (command == SC_SCREENSAVE || command == SC_MONITORPOWER) {
      return 0;
    }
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
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::SetKeepAwake(bool on) {
  keep_awake_ = on;
  if (on && keep_awake_request_ == nullptr) {
    // A request of its own, so it neither overrides nor is overridden by
    // wakelock_plus's per-thread SetThreadExecutionState.
    REASON_CONTEXT reason = {};
    reason.Version = POWER_REQUEST_CONTEXT_VERSION;
    reason.Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING;
    reason.Reason.SimpleReasonString =
        const_cast<LPWSTR>(L"Watching full screen");
    HANDLE request = ::PowerCreateRequest(&reason);
    if (request == INVALID_HANDLE_VALUE) {
      return;
    }
    ::PowerSetRequest(request, PowerRequestDisplayRequired);
    ::PowerSetRequest(request, PowerRequestSystemRequired);
    keep_awake_request_ = request;
  } else if (!on && keep_awake_request_ != nullptr) {
    ::PowerClearRequest(keep_awake_request_, PowerRequestDisplayRequired);
    ::PowerClearRequest(keep_awake_request_, PowerRequestSystemRequired);
    ::CloseHandle(keep_awake_request_);
    keep_awake_request_ = nullptr;
  }
}
