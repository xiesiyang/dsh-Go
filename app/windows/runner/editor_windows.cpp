#include "editor_windows.h"

#include <flutter/standard_method_codec.h>

#include <utility>

#include "editor_origin.h"
#include "editor_webview.h"
#include "utils.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;

std::string ReadString(const Map* args, const char* name) {
  if (!args) return {};
  const auto it = args->find(Value(name));
  if (it == args->end()) return {};
  const auto* text = std::get_if<std::string>(&it->second);
  return text ? *text : std::string{};
}

bool ReadLabel(const Map* args, const char* name, std::wstring* label) {
  return Utf16FromUtf8(ReadString(args, name), label) && !label->empty() &&
         label->find(L'\0') == std::wstring::npos;
}
}  // namespace

EditorWindows::EditorWindows(flutter::BinaryMessenger* messenger)
    : channel_(messenger, "dsh/editor", &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler([this](const auto& call, auto reply) {
    Handle(call, std::move(reply));
  });
}

EditorWindows::~EditorWindows() {
  channel_.SetMethodCallHandler(nullptr);
  for (auto& item : windows_) {
    item.second.window->Shutdown();
    for (auto& reply : item.second.opening) reply->Error("EDITOR_WINDOW_FAILED");
  }
  if (close_all_) close_all_->Success(Value(true));
}

void EditorWindows::Handle(const flutter::MethodCall<Value>& call, Reply reply) {
  const auto& method = call.method_name();
  if (method == "closeAll") {
    if (close_all_ || exiting_) {
      reply->Success(Value(exiting_));
      return;
    }
    close_all_ = std::move(reply);
    CloseNext();
    return;
  }
  const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
  const auto id = ReadString(args, "profileId");
  if (!editor::ValidProfile(id)) {
    reply->Error("EDITOR_WINDOW_FAILED");
    return;
  }
  const auto it = windows_.find(id);
  if (method == "open") {
    const auto url = ReadString(args, "url");
    EditorLabels labels;
    if (close_all_ || exiting_ || !editor::ValidEntry(url) ||
        !ReadLabel(args, "title", &labels.title) ||
        !ReadLabel(args, "confirmClose", &labels.confirm) ||
        !ReadLabel(args, "disconnected", &labels.disconnected)) {
      reply->Error("EDITOR_WINDOW_FAILED");
      return;
    }
    const std::wstring entry(url.begin(), url.end());
    if (it != windows_.end()) {
      if (it->second.window->entry() != entry) {
        reply->Error("EDITOR_WINDOW_FAILED");
      } else if (!it->second.opening.empty()) {
        it->second.opening.push_back(std::move(reply));
      } else {
        it->second.window->Focus();
        reply->Success();
      }
      return;
    }
    auto window = std::make_shared<EditorWebView>(entry, std::move(labels),
        [this, id](EditorEvent event) { OnEvent(id, event); });
    auto& item = windows_[id];
    item.window = window;
    item.opening.push_back(std::move(reply));
    window->Start(id);
    return;
  }

  if (method == "dispose") {
    if (it != windows_.end()) OnEvent(id, EditorEvent::Closed);
  } else if (method == "disconnected") {
    if (it != windows_.end()) it->second.window->Disconnect();
  } else if (method == "focus") {
    if (it == windows_.end()) {
      reply->Error("EDITOR_WINDOW_FAILED");
      return;
    }
    it->second.window->Focus();
  } else {
    reply->NotImplemented();
    return;
  }
  reply->Success();
}

void EditorWindows::OnEvent(const std::string& id, EditorEvent event) {
  const auto it = windows_.find(id);
  if (it == windows_.end()) return;
  if (event == EditorEvent::Cancelled) {
    auto reply = std::move(close_all_);
    if (reply) reply->Success(Value(false));
    return;
  }
  if (event == EditorEvent::Opened) {
    auto pending = std::exchange(it->second.opening, {});
    for (auto& reply : pending) reply->Success();
    return;
  }

  const bool current = close_all_ && it == windows_.begin();
  auto item = std::move(it->second);
  windows_.erase(it);
  item.window->Shutdown();
  for (auto& reply : item.opening) {
    reply->Error(event == EditorEvent::MissingRuntime ? "EDITOR_RUNTIME_MISSING"
                                                    : "EDITOR_WINDOW_FAILED");
  }
  if (event == EditorEvent::Closed) {
    channel_.InvokeMethod("closed", std::make_unique<Value>(id));
  }
  if (current) CloseNext();
}

void EditorWindows::CloseNext() {
  if (windows_.empty()) {
    exiting_ = true;
    auto reply = std::move(close_all_);
    reply->Success(Value(true));
  } else {
    windows_.begin()->second.window->RequestClose();
  }
}
