// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeShopActionProtocol.h"
#include "NativeShopLifecycleProtocol.h"
#include "NpcTalkProtocol.h"

#include <cassert>
#include <string>
#include <vector>

int main() {
    using namespace BeiDouBridge;
    const std::string requestId = "2a06d6274c314252b87a80dc50cd058a";
    const std::string token = "0123456789abcdef0123456789abcdef";
    const std::string fields = " instance run " + requestId + " 17 7 100 11 12 1032001 0 2000000 3 2 100 0";

    NativeShopAction::Request v2;
    assert(NativeShopAction::Parse("2" + fields + " 2000", v2));
    assert(v2.workflowToken.empty());

    NativeShopAction::Request v3;
    assert(NativeShopAction::Parse("3" + fields + " - 0 - 2000", v3));
    assert(v3.workflowToken.empty());

    NativeShopAction::Request v4;
    assert(NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + token, v4));
    assert(v4.workflowToken == token);
    assert(v4.instance == v3.instance && v4.run == v3.run && v4.requestId == v3.requestId);
    assert(v4.scene == v3.scene && v4.character == v3.character && v4.window == v3.window);
    assert(v4.windowTokenA == v3.windowTokenA && v4.windowTokenB == v3.windowTokenB && v4.npc == v3.npc);
    assert(v4.direction == v3.direction && v4.item == v3.item && v4.target == v3.target && v4.count == v3.count);
    assert(v4.price == v3.price && v4.buyTab == v3.buyTab && v4.deadlineMs == v3.deadlineMs);
    assert(v4.subjectFingerprint == v3.subjectFingerprint && v4.dominatorSlot == v3.dominatorSlot);
    assert(v4.dominatorFingerprint == v3.dominatorFingerprint);
    std::vector<unsigned char> v3Payload, v4Payload;
    assert(NativeShopAction::Payload(v3, v3Payload) && NativeShopAction::Payload(v4, v4Payload));
    assert(v3Payload == v4Payload);

    NativeShopAction::Request invalid;
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000", invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + std::string(31, 'a'), invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + std::string(32, 'A'), invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + token + " extra", invalid));
    assert(!NativeShopAction::Parse("3" + fields + " - 0 - 2000 " + token, invalid));
    assert(!NativeShopAction::Parse("2" + fields + " 2000 " + token, invalid));

    const std::string sell = " instance run " + requestId + " 17 7 100 11 12 1032001 1 1000000 3 1";
    assert(!NativeShopAction::Parse("2" + sell + " 100 0 2000", invalid));
    assert(NativeShopAction::Parse("2" + sell + " 0 0 2000", invalid));

    NativeShopAction::RequestGuard guard;
    assert(guard.Consume(v4.requestId));
    assert(!guard.Consume(v4.requestId));

    const std::string lifecycle = " instance run " + requestId + " 17 7 0 1 2 0 0 0 0 2000";
    NativeShopLifecycle::Request lifecycleRequest;
    assert(NativeShopLifecycle::Parse("2" + lifecycle + " " + token, lifecycleRequest));
    assert(lifecycleRequest.workflowToken == token);
    assert(!NativeShopLifecycle::Parse("4" + lifecycle + " " + token, lifecycleRequest));

    const std::string talk =
        " instance run 364 " + requestId + " 2000 17 7 1000000002 1032001 -7 -77";
    NpcTalk::Request talkRequest;
    assert(NpcTalk::Parse("2" + talk + " " + token, talkRequest));
    assert(talkRequest.workflowToken == token);
    assert(!NpcTalk::Parse("4" + talk + " " + token, talkRequest));
}
