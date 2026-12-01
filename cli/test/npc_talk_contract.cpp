// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NpcTalkProtocol.h"

#include <cassert>
#include <cstdint>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>

namespace {
using namespace BeiDouBridge::NpcTalk;

Request RequestLineBindsNativeIdentityAndTarget() {
    Request request;
    assert(Parse("1 instance run 364 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1000000002 1032001 -7 -77\n", request));
    assert(request.instance == "instance" && request.run == "run" && request.pid == 364);
    assert(request.deadlineMs == 2000 && request.scene == 17 && request.character == 7);
    assert(request.npcObject == 1000000002 && request.npcTemplate == 1032001);
    assert(request.npcX == -7 && request.npcY == -77 && request.workflowToken.empty());
    const std::string token(32, 'b');
    const std::string talk = " instance run 364 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1 2 3 4";
    Request workflow;
    assert(Parse("2" + talk + " " + token, workflow) && workflow.workflowToken == token);
    assert(!Parse("1" + talk + " " + token, workflow) && !Parse("2" + talk, workflow));
    assert(!Parse("2" + talk + " " + std::string(32, 'B'), workflow));
    using namespace BeiDouBridge;
    NativeShopLifecycle::Request shop;
    const std::string shopLine = " instance run 2a06d6274c314252b87a80dc50cd058a 17 7 0 1 2 0 0 0 0 2000";
    assert(NativeShopLifecycle::Parse("1" + shopLine, shop) && shop.workflowToken.empty());
    assert(NativeShopLifecycle::Parse("2" + shopLine + " " + token, shop) && shop.workflowToken == token);
    assert(!NativeShopLifecycle::Parse("2" + shopLine, shop));
    assert(!NativeShopLifecycle::Parse("2" + shopLine + " " + token + " extra", shop));
    Request invalid;
    assert(!Parse("1 instance run 0 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1 2 3 4", invalid));
    assert(!Parse("1 instance run 364 2A06D6274C314252B87A80DC50CD058A 2000 17 7 1 2 3 4", invalid));
    return request;
}

void RequestIsConsumedAtMostOnce() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    RequestGuard guard;
    int calls = 0;
    const auto first = DispatchOnce(guard, request, 1000, [&](const Request&) {
        ++calls;
        return Result{Status::Sent, "sent"};
    });
    const auto duplicate = DispatchOnce(guard, request, 1000, [&](const Request&) {
        ++calls;
        return Result{Status::Sent, "sent"};
    });
    assert(first.status == Status::Sent);
    assert(duplicate.status == Status::Rejected && duplicate.reason == "npc_talk_duplicate");
    assert(calls == 1);
}

void InvalidIdentityDoesNotConsumeAndExpiredEntriesArePruned() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    RequestGuard guard;
    int calls = 0;
    if (IdentityMatches(request, "instance", "run", 999))
        DispatchOnce(guard, request, 1000, [&](const Request&) {
            ++calls;
            return Result{Status::Sent, "sent"};
        });
    assert(calls == 0 && guard.seen.empty());

    for (std::uint32_t index = 0; index < 4096; ++index) {
        std::ostringstream id;
        id << std::hex << std::setfill('0') << std::setw(32) << index;
        request.requestId = id.str();
        request.deadlineMs = 2000;
        assert(guard.Consume(request, 1000) == ConsumeResult::Consumed);
    }
    request.requestId = "ffffffffffffffffffffffffffffffff";
    assert(guard.Consume(request, 1000) == ConsumeResult::Full);
    request.deadlineMs = 3000;
    assert(guard.Consume(request, 2000) == ConsumeResult::Consumed);
}

void FinalDeadlineBlocksInvocationAfterAdmission() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    request.deadlineMs = 1000;
    bool invocationStarted = false;
    int calls = 0;
    const auto result =
        InvokeBeforeDeadline(request, [] { return std::uint64_t{1000}; }, invocationStarted, [&] { ++calls; });
    assert(result.status == Status::Rejected && result.reason == "npc_talk_expired");
    assert(!invocationStarted && calls == 0);
}

void FinalFenceRejectsSceneUserNpcOrWindowChange() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    request.deadlineMs = 3000;
    AdmissionFence admitted{17, 9, {0, 10, 20}, {1, 2, {3, 4, 5}, 6, 7, {-7, -77}}};
    for (int changed = 0; changed < 4; ++changed) {
        auto final = admitted;
        if (changed == 0) ++final.scene;
        if (changed == 1) ++final.user;
        if (changed == 2) ++final.windows[1];
        if (changed == 3) ++final.npc.coordinates[0];
        bool invocationStarted = false;
        int calls = 0;
        const auto result = InvokeWithFinalFence(
            request, admitted, final, [] { return std::uint64_t{2000}; }, invocationStarted, [&] { ++calls; });
        assert(result.status == Status::Rejected && result.reason == "npc_talk_final_state_changed");
        assert(!invocationStarted && calls == 0);
    }
}

void SharedNpcIdentityAndInvokeOrderRemainExact() {
    NpcIdentity before{1, 2, {3, 4, 5}, 6, 7, {-7, -77}};
    auto after = before;
    assert(SameNpcIdentity(before, after));
    after.coordinates[0] = -6;
    assert(!SameNpcIdentity(before, after));

    std::vector<std::string> events;

    struct Reference {
        int value;
    };

    InvokeNpcTalk(
        9, Reference{10},
        [&](Reference* reference) {
            events.push_back("add-ref");
            ++reference->value;
        },
        [&](int user, Reference reference) {
            events.push_back("talk");
            assert(user == 9 && reference.value == 11);
        });
    assert(events == std::vector<std::string>({"add-ref", "talk"}));
}

void UnknownResultIsDistinctFromRejected() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    const auto encoded = EncodeResult(request, {Status::Unknown, "npc_talk_result_unknown"});
    assert(encoded.find("\"status\":\"unknown\"") != std::string::npos);
    assert(encoded.find("\"pid\":364") != std::string::npos);
    assert(encoded.find("\"npc_object_id\":1000000002") != std::string::npos);
}
} // namespace

int main() {
    RequestIsConsumedAtMostOnce();
    InvalidIdentityDoesNotConsumeAndExpiredEntriesArePruned();
    FinalDeadlineBlocksInvocationAfterAdmission();
    FinalFenceRejectsSceneUserNpcOrWindowChange();
    SharedNpcIdentityAndInvokeOrderRemainExact();
    UnknownResultIsDistinctFromRejected();
    return 0;
}
