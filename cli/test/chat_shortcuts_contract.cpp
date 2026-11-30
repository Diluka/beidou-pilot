#include "../../beidou-ijl15/ezorsia/ChatShortcuts.h"
#include <cassert>
#include <string>

int main() {
    std::string action;
    assert(ChatShortcuts::Resolve("", "come", action) && action == "summon");
    assert(ChatShortcuts::Resolve("", "task", action) && action == "quest");
    assert(ChatShortcuts::Resolve("", "quest", action) && action == "quest");
    assert(ChatShortcuts::Resolve("", u8"任务", action) && action == "quest");
    assert(ChatShortcuts::Resolve("revive=save\n", "SAVE", action) && action == "revive");
    assert(ChatShortcuts::Resolve("revive=save\n", u8"复活", action) && action == "revive");
    assert(!ChatShortcuts::Resolve("revive=come\n", "come", action));
    assert(ChatShortcuts::Resolve(u8"revive=复活,救我\n", u8"救我", action) && action == "revive");
    assert(!ChatShortcuts::Resolve(std::string("revive=\xff\n"), "x", action));
    assert(ChatShortcuts::Resolve("\xef\xbb\xbf"
                                  "revive=rescue\r\n",
                                  "rescue", action)
           && action == "revive");
    assert(!ChatShortcuts::Resolve("unknown=x\n", "x", action));
    assert(!ChatShortcuts::Resolve("revive=x,,y\n", "x", action));
    assert(!ChatShortcuts::Resolve("revive=x\nstop=X\n", "x", action));
}
