// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeChatReply.h"

#include <cassert>
#include <string>

int main() {
    using BeiDouBridge::NativeChatReply::Inbox;
    using Delivery = Inbox::Delivery;
    Inbox inbox;
    assert(inbox.Receive("whisper", "甲", "#打猎", 5, "a", 100) == Delivery::Ignored);
    assert(inbox.Receive("party", "乙", "#任务", 5, "b", 101) == Delivery::Ignored);
    assert(inbox.Poll().Elements().empty());
    assert(inbox.Receive("party", "乙", "#跟随", 5, "c", 102, 8) == Delivery::Queued);
    assert(inbox.Receive("whisper", "甲", "在哪", 4, "d", 103) == Delivery::Queued);
    assert(inbox.Receive("whisper", "", "#状态", 5, "e", 104) == Delivery::Ignored);
    assert(inbox.Receive("party", "甲", "a\nb", 3, "f", 105) == Delivery::Ignored);
    auto batch = inbox.Poll().Elements();
    assert(batch.size() == 2 && batch[0]["channel"].Text() == "party" && batch[0]["sender"].Text() == "乙");
    assert(batch[0]["id"].Text() == "c" && batch[0]["bytes"].Number() == 5 && batch[0]["text"].Text() == "#跟随");
    assert(batch[1]["created_ms"].Number() == 103 && batch[1]["text"].Text() == "在哪");
    assert(batch[0]["party_generation"].Number() == 8 && batch[1].Dump().find("party_generation") == std::string::npos);
    assert(inbox.Poll().Elements().empty());
    assert(inbox.Receive("whisper", "甲", "#复活", 5, "g", 106) == Delivery::Queued);
    inbox.Release();
    assert(inbox.Receive("party", "乙", "#停止", 5, "h", 107) == Delivery::Ignored);
    assert(inbox.Poll().Elements().empty());
    for (int i = 0; i < 65; ++i) {
        const auto result = inbox.Receive("party", "乙", "消息", 4, std::to_string(i), 200 + i);
        assert(result == (i == 64 ? Delivery::DroppedOldest : Delivery::Queued));
    }
    batch = inbox.Poll().Elements();
    assert(batch.size() == 64 && batch.front()["id"].Text() == "1" && batch.back()["id"].Text() == "64");
}
