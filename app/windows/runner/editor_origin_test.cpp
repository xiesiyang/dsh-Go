// Standalone: cl /std:c++17 /W4 /WX /EHsc editor_origin_test.cpp
#include "editor_origin.h"

#include <cassert>
#include <string>

int main() {
  using editor::ValidEntry;
  using editor::ValidProfile;
  const std::string id = "editor-019bb344-4495-7530-8a7c-cbe34bce1501";
  assert(ValidProfile(id));
  assert(!ValidProfile(id + ".."));
  assert(!ValidProfile("editor-..\\" + id.substr(10)));
  assert(!ValidProfile("editor-/" + id.substr(8)));
  const std::string root = "http://127.0.0.1:";
  const std::string ticket = std::string(41, 'a') + "-_";
  const std::string entry = root + "65535/#" + ticket;
  assert(ValidEntry(entry));
  for (auto port : {"0", "00080", "65536", "-1", "+12", "", "9@elsewhere",
                    "8/path", "9?query", "1#fragment", "1.5", "12 "}) {
    assert(!ValidEntry(root + port + "/#" + ticket));
  }
  assert(!ValidEntry("http://localhost:80/#" + ticket));
  assert(!ValidEntry("https://127.0.0.1:80/#" + ticket));
  assert(!ValidEntry("http://127.0.0.1.example.org:80/#" + ticket));
  assert(!ValidEntry(entry + "="));
  assert(!ValidEntry(entry.substr(0, entry.size() - 1)));
  assert(!ValidEntry(root + "1/#" + std::string(43, '\0')));
}
