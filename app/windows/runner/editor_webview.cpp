#include "editor_webview.h"

#include <shlobj.h>

#include <thread>
#include <utility>

#include "utils.h"

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
namespace fs = std::filesystem;

namespace {
constexpr UINT kEvent = WM_APP + 201;
constexpr UINT kConfirm = WM_APP + 202;
constexpr UINT_PTR kDirtyTimer = 1;
constexpr UINT_PTR kOpenTimer = 2;

// WebView2 returns CoTaskMem-allocated strings even for short protocol values.
struct WebString {
  LPWSTR text = nullptr;
  ~WebString() { ::CoTaskMemFree(text); }
};

void RemoveProfile(const fs::path& path) {
  std::error_code ignored;
  fs::remove_all(path, ignored);
}

bool Loaded(ICoreWebView2NavigationCompletedEventArgs* args) {
  BOOL success = FALSE;
  int status = 0;
  ComPtr<ICoreWebView2NavigationCompletedEventArgs2> response;
  return SUCCEEDED(args->get_IsSuccess(&success)) && success &&
         SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&response))) &&
         SUCCEEDED(response->get_HttpStatusCode(&status)) && status == 200;
}
}  // namespace

EditorWebView::EditorWebView(std::wstring entry, EditorLabels labels,
                             std::function<void(EditorEvent)> notify)
    : entry_(std::move(entry)), labels_(std::move(labels)), notify_(std::move(notify)) {}

void EditorWebView::Start(const std::string& id) {
  const auto exe = GetExecutablePath();
  WebString local;
  if (exe.empty() || FAILED(::SHGetKnownFolderPath(FOLDERID_LocalAppData, 0,
                                                    nullptr, &local.text)) ||
      !Create(labels_.title, {60, 60}, {1200, 800})) {
    auto failed = notify_;
    failed(EditorEvent::Failed);
    return;
  }
  const auto runtime = fs::path(exe).parent_path() / L"WebView2Runtime";
  std::error_code error;
  const auto folder = fs::exists(runtime, error) ? runtime.c_str() : nullptr;
  WebString version;
  if (error || FAILED(::GetAvailableCoreWebView2BrowserVersionString(folder, &version.text)) ||
      !version.text) {
    Post(EditorEvent::MissingRuntime);
    return;
  }
  const auto root = fs::path(local.text) / L"DSH Go" / L"EditorProfiles";
  fs::create_directories(root, error);
  // Never reuse a profile left behind after a crash, nor clean a directory
  // that this instance did not create.
  if (error || !fs::create_directory(root / id, error)) {
    Post(EditorEvent::Failed);
    return;
  }
  profile_ = root / id;
  auto created = Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
      [weak = weak_from_this()](HRESULT hr, ICoreWebView2Environment* env) -> HRESULT {
        auto self = weak.lock();
        if (self && self->notify_ && (FAILED(hr) || !env || !self->CreateController(env))) {
          self->Post(EditorEvent::Failed);
        }
        return S_OK;
      });
  if (!::SetTimer(GetHandle(), kOpenTimer, 60000, nullptr) ||
      FAILED(::CreateCoreWebView2EnvironmentWithOptions(
          folder, profile_.c_str(), nullptr, created.Get()))) {
    Post(EditorEvent::Failed);
  }
}

bool EditorWebView::CreateController(ICoreWebView2Environment* environment) {
  // WebView2 environment variables or machine policy can override the folder
  // supplied to the loader. Never navigate inside a shared browser profile.
  ComPtr<ICoreWebView2Environment7> actual;
  WebString folder;
  std::error_code error;
  if (FAILED(environment->QueryInterface(IID_PPV_ARGS(&actual))) ||
      FAILED(actual->get_UserDataFolder(&folder.text)) || !folder.text ||
      !fs::equivalent(profile_, folder.text, error)) return false;

  auto created = Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
      [weak = weak_from_this()](HRESULT hr, ICoreWebView2Controller* controller) -> HRESULT {
        auto self = weak.lock();
        if (!self || !self->notify_) {
          if (controller) controller->Close();
        } else if (FAILED(hr) || !controller || !self->Navigate(controller)) {
          self->Post(EditorEvent::Failed);
        }
        return S_OK;
      });
  return SUCCEEDED(environment->CreateCoreWebView2Controller(GetHandle(), created.Get()));
}

bool EditorWebView::Navigate(ICoreWebView2Controller* controller) {
  controller_ = controller;
  if (FAILED(controller_->get_CoreWebView2(&view_)) || !view_ ||
      FAILED(controller_->put_Bounds(GetClientArea())) ||
      FAILED(controller_->put_IsVisible(TRUE)) || !Configure()) return false;

  // WebView2 can create the renderer while its parent is hidden, but some
  // runtimes never submit the first compositor frame in that state.
  Show();

  // Only the first top-level document may load. Compare its navigation ID so
  // a later cancelled reload cannot complete or fail the original open call.
  auto navigation = std::make_shared<UINT64>(0);
  auto starting = Callback<ICoreWebView2NavigationStartingEventHandler>(
      [navigation, entry = entry_](ICoreWebView2*,
          ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
        WebString uri;
        if (*navigation || FAILED(args->get_Uri(&uri.text)) || !uri.text ||
            entry != uri.text || FAILED(args->get_NavigationId(navigation.get()))) {
          return args->put_Cancel(TRUE);
        }
        return S_OK;
      });
  auto completed = Callback<ICoreWebView2NavigationCompletedEventHandler>(
      [weak = weak_from_this(), navigation](ICoreWebView2*,
          ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        auto self = weak.lock();
        UINT64 id = 0;
        if (self && !self->ready_ && SUCCEEDED(args->get_NavigationId(&id)) &&
            (!*navigation || id == *navigation)) {
          self->Post(*navigation && Loaded(args) ? EditorEvent::Opened : EditorEvent::Failed);
        }
        return S_OK;
      });
  auto message = Callback<ICoreWebView2WebMessageReceivedEventHandler>(
      [weak = weak_from_this()](ICoreWebView2*,
          ICoreWebView2WebMessageReceivedEventArgs* args) -> HRESULT {
        if (auto self = weak.lock()) self->OnMessage(args);
        return S_OK;
      });
  EventRegistrationToken token{};
  return SUCCEEDED(view_->add_NavigationStarting(starting.Get(), &token)) &&
         SUCCEEDED(view_->add_NavigationCompleted(completed.Get(), &token)) &&
         SUCCEEDED(view_->add_WebMessageReceived(message.Get(), &token)) &&
         SUCCEEDED(view_->Navigate(entry_.c_str()));
}

bool EditorWebView::Configure() {
  ComPtr<ICoreWebView2Settings> settings;
  ComPtr<ICoreWebView2Settings3> shortcuts;
  ComPtr<ICoreWebView2Controller4> drops;
  ComPtr<ICoreWebView2_18> browser;
  if (FAILED(view_.As(&browser)) || FAILED(controller_.As(&drops)) ||
      FAILED(view_->get_Settings(&settings)) || FAILED(settings.As(&shortcuts)) ||
      FAILED(drops->put_AllowExternalDrop(FALSE)) ||
      FAILED(shortcuts->put_AreBrowserAcceleratorKeysEnabled(FALSE)) ||
      FAILED(settings->put_AreDevToolsEnabled(TRUE)) ||
      FAILED(settings->put_AreDefaultContextMenusEnabled(FALSE)) ||
      FAILED(settings->put_AreHostObjectsAllowed(FALSE)) ||
      FAILED(settings->put_IsStatusBarEnabled(FALSE))) return false;

  auto popup = Callback<ICoreWebView2NewWindowRequestedEventHandler>(
      [](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) {
        return args->put_Handled(TRUE);
      });
  auto external = Callback<ICoreWebView2LaunchingExternalUriSchemeEventHandler>(
      [](ICoreWebView2*, ICoreWebView2LaunchingExternalUriSchemeEventArgs* args) {
        return args->put_Cancel(TRUE);
      });
  auto download = Callback<ICoreWebView2DownloadStartingEventHandler>(
      [](ICoreWebView2*, ICoreWebView2DownloadStartingEventArgs* args) {
        return args->put_Cancel(TRUE);
      });
  EventRegistrationToken token{};
  return SUCCEEDED(view_->add_NewWindowRequested(popup.Get(), &token)) &&
         SUCCEEDED(browser->add_LaunchingExternalUriScheme(external.Get(), &token)) &&
         SUCCEEDED(browser->add_DownloadStarting(download.Get(), &token));
}

void EditorWebView::Focus() {
  if (!ready_) return;
  const auto hwnd = GetHandle();
  ::ShowWindow(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(hwnd);
  controller_->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
}

void EditorWebView::Disconnect() {
  const auto text = labels_.disconnected + L" \u2014 " + labels_.title;
  ::SetWindowTextW(GetHandle(), text.c_str());
}

void EditorWebView::RequestClose() {
  if (closing_) return;
  closing_ = true;
  if (!ready_) {
    Post(EditorEvent::Closed);
    return;
  }
  request_ = std::to_wstring(++sequence_);
  const auto script = L"globalThis.dshEditorDirty?.('" + request_ + L"')";
  auto ran = Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
      [weak = weak_from_this(), id = request_](HRESULT hr, LPCWSTR) -> HRESULT {
        auto self = weak.lock();
        if (FAILED(hr) && self && self->request_ == id) self->ResolveDirty(false);
        return S_OK;
      });
  if (!::SetTimer(GetHandle(), kDirtyTimer, 4000, nullptr) ||
      FAILED(view_->ExecuteScript(script.c_str(), ran.Get()))) ResolveDirty(false);
}

void EditorWebView::OnMessage(ICoreWebView2WebMessageReceivedEventArgs* args) {
  // Only the top-level WebMessageReceived event is subscribed. The workbench
  // scrubs the bootstrap fragment via history.replaceState after opening.
  if (request_.empty()) return;
  WebString source, message;
  if (FAILED(args->get_Source(&source.text)) || !source.text ||
      (entry_ != source.text && entry_.substr(0, entry_.find(L'#')) != source.text) ||
      FAILED(args->TryGetWebMessageAsString(&message.text)) || !message.text) return;
  if (L"clean:" + request_ == message.text) ResolveDirty(true);
  else if (L"dirty:" + request_ == message.text) ResolveDirty(false);
}

void EditorWebView::ResolveDirty(bool clean) {
  if (request_.empty()) return;
  request_.clear();
  ::KillTimer(GetHandle(), kDirtyTimer);
  // WebView2 does not support a nested modal loop or teardown in its callback.
  if (clean) Post(EditorEvent::Closed);
  else ::PostMessageW(GetHandle(), kConfirm, 0, 0);
}

void EditorWebView::Post(EditorEvent event) {
  if (notify_) ::PostMessageW(GetHandle(), kEvent, static_cast<WPARAM>(event), 0);
}

LRESULT EditorWebView::MessageHandler(HWND hwnd, UINT message, WPARAM wparam,
                                      LPARAM lparam) noexcept {
  [[maybe_unused]] auto keep_alive = shared_from_this();
  switch (message) {
    case WM_CLOSE:
      RequestClose();
      return 0;
    case WM_TIMER:
      if (wparam == kDirtyTimer) ResolveDirty(false);
      if (wparam == kOpenTimer && !ready_) Post(EditorEvent::Failed);
      return 0;
    case kConfirm: {
      Focus();
      const int answer = ::MessageBoxW(hwnd, labels_.confirm.c_str(), labels_.title.c_str(),
                                       MB_OKCANCEL | MB_DEFBUTTON2 | MB_ICONWARNING);
      closing_ = answer == IDOK;
      Post(closing_ ? EditorEvent::Closed : EditorEvent::Cancelled);
      return 0;
    }
    case kEvent: {
      auto event = static_cast<EditorEvent>(wparam);
      if (event == EditorEvent::Opened) {
        ::KillTimer(hwnd, kOpenTimer);
        ready_ = true;
        view_->OpenDevToolsWindow();
        Focus();
      }
      if (ready_ && event == EditorEvent::Failed) return 0;
      auto notify = notify_;
      if (notify) notify(event);
      return 0;
    }
    case WM_SIZE:
      if (controller_) controller_->put_Bounds(GetClientArea());
      break;
    case WM_MOVE:
      if (controller_) controller_->NotifyParentWindowPositionChanged();
      break;
    case WM_SETFOCUS:
      if (controller_) controller_->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
      break;
  }
  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void EditorWebView::Shutdown() {
  notify_ = nullptr;
  request_.clear();
  ready_ = false;
  // Close releases the controller, not necessarily the browser's file locks.
  // Capture a handle before Close so a recycled PID cannot delay cleanup.
  UINT32 pid = 0;
  HANDLE browser = view_ && SUCCEEDED(view_->get_BrowserProcessId(&pid))
      ? ::OpenProcess(SYNCHRONIZE, FALSE, pid) : nullptr;
  if (controller_) controller_->Close();
  view_.Reset();
  controller_.Reset();
  Destroy();
  if (browser) {
    std::thread([browser, path = std::move(profile_)] {
      const auto status = ::WaitForSingleObject(browser, 30000);
      ::CloseHandle(browser);
      if (status == WAIT_OBJECT_0) RemoveProfile(path);
    }).detach();
  } else if (!profile_.empty()) {
    RemoveProfile(profile_);
  }
}
