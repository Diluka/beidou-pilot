// SPDX-License-Identifier: AGPL-3.0-or-later
#include "../ezorsia/NativeShopLifecycleProtocol.h"

#include <cassert>
#include <string>
#include <vector>

int main() {
    using namespace BeiDouBridge::NativeShopLifecycle;
    const std::string id = "0123456789abcdef0123456789abcdef";
    static_assert(NativeMaximumOpenDistance == 200, "native NPC interaction radius must match V17");
    Request request;
    assert(Parse("1 instance run " + id + " 7 123 0 77 11100 0 0 0 0 123456789", request));
    assert(request.action == Action::Open && request.npcObject == 77 && request.npcTemplate == 11100);
    assert(!Expired(request, 123456788) && Expired(request, 123456789));
    std::vector<unsigned char> payload;
    request.npcObject = 0x12345678;
    assert(OpenPayload(request, -10, 20, payload));
    assert((payload == std::vector<unsigned char>{0x3a, 0x00, 0x78, 0x56, 0x34, 0x12, 0xf6, 0xff, 0x14, 0x00}));
    assert(!OpenPayload(request, 32768, 0, payload));

    assert(Parse("1 instance run " + id + " 7 123 1 0 0 4096 16 32 11100 123456789", request));
    assert(request.action == Action::Close && request.window == 4096 && request.windowTokenA == 16
           && request.windowTokenB == 32 && request.shopNpc == 11100);
    assert(!OpenPayload(request, 0, 0, payload));

    assert(!Parse("1 instance run bad 7 123 0 77 11100 0 0 0 0 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 2 77 11100 0 0 0 0 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 0 0 11100 0 0 0 0 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 0 77 11100 4096 0 0 0 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 1 0 0 0 16 32 11100 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 1 77 0 4096 16 32 11100 123456789", request));
    assert(!Parse("1 instance run " + id + " 7 123 1 0 0 4096 16 32 11100 0", request));

    const NpcIdentity npc{1, 2, {3, 4, 5}, 77, 11100, {-280, 122}};
    assert(SameNpcIdentity(npc, npc));
    auto changed = npc;
    changed.npc = 6;
    assert(!SameNpcIdentity(npc, changed));
    changed = npc;
    changed.object = 78;
    assert(!SameNpcIdentity(npc, changed));
    changed = npc;
    changed.npcTemplate = 11101;
    assert(!SameNpcIdentity(npc, changed));
    changed = npc;
    changed.coordinates[1] = 123;
    assert(!SameNpcIdentity(npc, changed));

    const Result sent{true, "shop_open_called"};
    assert(EncodeResult(request, sent).find("\"status\":\"sent\"") != std::string::npos);
}
