#ifndef RUNNER_EDITOR_ORIGIN_H_
#define RUNNER_EDITOR_ORIGIN_H_

#include <charconv>
#include <string_view>

namespace editor {

// This value also becomes a single, case-insensitive directory name on NTFS.
inline bool ValidProfile(std::string_view id) {
  return id.size() == 43 && id.substr(0, 7) == "editor-" &&
         id.find_first_not_of("0123456789abcdef-", 7) == id.npos;
}

inline bool ValidEntry(std::string_view url) {
  constexpr std::string_view prefix = "http://127.0.0.1:";
  if (url.substr(0, prefix.size()) != prefix) return false;
  url.remove_prefix(prefix.size());
  const auto split = url.find("/#");
  if (split == url.npos || split == 0 || url.front() == '0') return false;
  unsigned short port = 0;
  const auto end = url.data() + split;
  const auto parsed = std::from_chars(url.data(), end, port);
  if (parsed.ec != std::errc{} || parsed.ptr != end || port == 0) return false;
  url.remove_prefix(split + 2);
  return url.size() == 43 && url.find_first_not_of(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") == url.npos;
}

}  // namespace editor
#endif  // RUNNER_EDITOR_ORIGIN_H_
