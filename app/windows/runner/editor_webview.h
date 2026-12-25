#ifndef RUNNER_EDITOR_WEBVIEW_H_
#define RUNNER_EDITOR_WEBVIEW_H_

#include "win32_window.h"

#include <wrl.h>
#include <WebView2.h>

#include <filesystem>
#include <functional>
#include <memory>
#include <string>

enum class EditorEvent { Opened, Closed, Cancelled, MissingRuntime, Failed };

struct EditorLabels {
  std::wstring title;
  std::wstring confirm;
  std::wstring disconnected;
};

// Lives on the runner's STA. The map owns the window; WebView callbacks must
// never keep a disposed profile (or the Flutter engine) alive.
class EditorWebView final : public Win32Window,
                            public std::enable_shared_from_this<EditorWebView> {
 public:
  EditorWebView(std::wstring entry, EditorLabels labels,
                std::function<void(EditorEvent)> notify);
  const std::wstring& entry() const { return entry_; }
  void Start(const std::string& id);
  void Focus();
  void Disconnect();
  void RequestClose();
  void Shutdown();

 protected:
  LRESULT MessageHandler(HWND hwnd, UINT message, WPARAM wparam,
                         LPARAM lparam) noexcept override;

 private:
  bool CreateController(ICoreWebView2Environment* environment);
  bool Navigate(ICoreWebView2Controller* controller);
  bool Configure();
  void OnMessage(ICoreWebView2WebMessageReceivedEventArgs* args);
  void Post(EditorEvent event);
  void ResolveDirty(bool clean);

  std::wstring entry_;
  EditorLabels labels_;
  std::function<void(EditorEvent)> notify_;
  Microsoft::WRL::ComPtr<ICoreWebView2Controller> controller_;
  Microsoft::WRL::ComPtr<ICoreWebView2> view_;
  std::filesystem::path profile_;
  bool ready_ = false;
  bool closing_ = false;
  unsigned int sequence_ = 0;
  std::wstring request_;
};

#endif  // RUNNER_EDITOR_WEBVIEW_H_
