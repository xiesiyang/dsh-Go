#ifndef RUNNER_EDITOR_WINDOWS_H_
#define RUNNER_EDITOR_WINDOWS_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <map>
#include <memory>
#include <string>
#include <vector>

class EditorWebView;
enum class EditorEvent;

class EditorWindows {
 public:
  explicit EditorWindows(flutter::BinaryMessenger* messenger);
  ~EditorWindows();

 private:
  using Reply = std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>;
  struct Entry {
    std::shared_ptr<EditorWebView> window;
    std::vector<Reply> opening;
  };
  void Handle(const flutter::MethodCall<flutter::EncodableValue>& call, Reply reply);
  void OnEvent(const std::string& id, EditorEvent event);
  void CloseNext();

  flutter::MethodChannel<flutter::EncodableValue> channel_;
  std::map<std::string, Entry> windows_;
  Reply close_all_;
  bool exiting_ = false;
};

#endif  // RUNNER_EDITOR_WINDOWS_H_
