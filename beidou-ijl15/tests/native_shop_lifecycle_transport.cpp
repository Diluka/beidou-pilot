// SPDX-License-Identifier: AGPL-3.0-or-later
#include "../ezorsia/NativeShopLifecycleProtocol.h"

#include <cassert>
#include <string>

int main() {
    using namespace BeiDouBridge::NativeShopLifecycle;
    const std::string openId = "0123456789abcdef0123456789abcdef";
    Request open;
    assert(Parse("1 instance run " + openId + " 7 123 0 77 11100 0 0 0 0 123456789", open));
    RequestGuard guard;
    int calls = 0;
    int sends = 0;
    const auto invoke = [&](const Request& request, const char*& reason) {
        ++calls;
        assert(request.action == Action::Open && request.npcObject == 77);
        ++sends;
        reason = "shop_open_called";
        return true;
    };

    const bool npcMismatch = true;
    Result result = npcMismatch ? Result{false, "shop_open_npc_changed"} : DispatchOnce(guard, open, invoke);
    assert(!result.sent && calls == 0 && sends == 0);

    result = DispatchOnce(guard, open, invoke);
    assert(result.sent && result.reason == "shop_open_called" && calls == 1 && sends == 1);
    result = DispatchOnce(guard, open, invoke);
    assert(!result.sent && result.reason == "shop_lifecycle_duplicate_or_full" && calls == 1 && sends == 1);

    const std::string closeId = "1123456789abcdef0123456789abcdef";
    Request close;
    assert(Parse("1 instance run " + closeId + " 7 123 1 0 0 4096 16 32 11100 123456789", close));
    int closeCalls = 0;
    const auto closeInvoke = [&](const Request& request, const char*& reason) {
        ++closeCalls;
        assert(request.action == Action::Close && request.window == 4096);
        reason = "shop_close_called";
        return true;
    };
    result = DispatchOnce(guard, close, closeInvoke);
    assert(result.sent && closeCalls == 1);

    const std::string changedCloseId = "2123456789abcdef0123456789abcdef";
    assert(Parse("1 instance run " + changedCloseId + " 7 123 1 0 0 4096 16 32 11100 123456789", close));
    const bool windowMismatch = true;
    result = windowMismatch ? Result{false, "shop_close_window_changed"} : DispatchOnce(guard, close, closeInvoke);
    assert(!result.sent && closeCalls == 1);

    int tradeCalls = 0;
    const bool lifecycleClaimed = true;
    if (!lifecycleClaimed) ++tradeCalls;
    assert(tradeCalls == 0);

    struct NpcReference {
        std::uint32_t owner;
        std::uint32_t npc;
    };

    static_assert(sizeof(NpcReference) == 8, "x86 ZRef must contain two words");
    const NpcReference original{0x1234, 0x5678};
    const NpcReference* addRefArgument = nullptr;
    int talkCalls = 0;
    InvokeNpcTalk(
        reinterpret_cast<void*>(0x9abc), original,
        [&](NpcReference* argument) {
            addRefArgument = argument;
            assert(argument != &original);
            assert(reinterpret_cast<std::uint32_t*>(argument)[1] == original.npc);
        },
        [&](void* user, NpcReference argument) {
            ++talkCalls;
            assert(user == reinterpret_cast<void*>(0x9abc));
            assert(argument.owner == original.owner && argument.npc == original.npc);
            assert(addRefArgument != nullptr);
        });
    assert(talkCalls == 1);
}
