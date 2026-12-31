// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeChatReply.h"

#include <cassert>
#include <string>

int main() {
    using BeiDouBridge::NativeChatQueue::Channel;
    using BeiDouBridge::NativeChatReply::Inbox;
    using Delivery = Inbox::Delivery;
    Inbox inbox;
    assert(inbox.Sent().Elements().empty());
    assert(inbox.RecordSent(Channel::Whisper, "甲", "先前", "s0", 99, 0) == Delivery::Ignored);
    assert(inbox.Receive("whisper", "甲", "#打猎", 5, "a", 100) == Delivery::Ignored);
    assert(inbox.Receive("party", "乙", "#任务", 5, "b", 101) == Delivery::Ignored);
    assert(inbox.Poll().Elements().empty());
    assert(inbox.Receive("party", "乙", "#跟随", 5, "c", 102, 8) == Delivery::Queued);
    assert(inbox.Receive("whisper", "甲", "在哪", 4, "d", 103) == Delivery::Queued);
    assert(inbox.RecordSent(Channel::Whisper, "甲", "第一段", "s1", 103, 0) == Delivery::Queued);
    assert(inbox.RecordSent(Channel::Whisper, "甲", "第二段", "s2", 104, 0, {"director", "chat_123", "aabb"})
           == Delivery::Queued);
    assert(inbox.RecordSent(Channel::Party, "", "已就绪", "s3", 105, 8, {"other", "chat_124"}) == Delivery::Queued);
    assert(inbox.Receive("whisper", "", "#状态", 5, "e", 104) == Delivery::Ignored);
    assert(inbox.Receive("party", "甲", "a\nb", 3, "f", 105) == Delivery::Ignored);
    auto batch = inbox.Poll().Elements();
    assert(batch.size() == 2 && batch[0]["channel"].Text() == "party" && batch[0]["sender"].Text() == "乙");
    assert(batch[0]["id"].Text() == "c" && batch[0]["bytes"].Number() == 5 && batch[0]["text"].Text() == "#跟随");
    assert(batch[1]["created_ms"].Number() == 103 && batch[1]["text"].Text() == "在哪");
    assert(batch[0]["party_generation"].Number() == 8 && batch[1].Dump().find("party_generation") == std::string::npos);
    assert(inbox.Poll().Elements().empty());
    assert(inbox.Receive("whisper", "甲", "#复活", 5, "g", 106) == Delivery::Queued);
    auto sent = inbox.Sent().Elements();
    assert(sent.size() == 3 && sent[0]["id"].Text() == "s1" && sent[0]["created_ms"].Number() == 103);
    assert(sent[0]["channel"].Text() == "whisper" && sent[0]["target"].Text() == "甲");
    assert(sent[0]["text"].Text() == "第一段" && sent[1]["text"].Text() == "第二段");
    assert(sent[0]["source"].Text() == "script" && sent[0].Dump().find("reply_to") == std::string::npos);
    assert(sent[1]["source"].Text() == "director" && sent[1]["reply_to"].Text() == "chat_123");
    assert(sent[1].Dump().find("aabb") == std::string::npos);
    assert(sent[2]["source"].Text() == "other" && sent[2]["reply_to"].Text() == "chat_124");
    assert(sent[2]["channel"].Text() == "party" && sent[2]["party_generation"].Number() == 8);
    assert(sent[2].Dump().find("target") == std::string::npos && inbox.Sent().Elements().empty());
    assert(inbox.RecordSent(Channel::Party, "", "未读", "s4", 106, 8) == Delivery::Queued);
    inbox.Release();
    assert(inbox.Receive("party", "乙", "#停止", 5, "h", 107) == Delivery::Ignored);
    assert(inbox.Poll().Elements().empty());
    assert(inbox.Sent().Elements().empty());
    for (int i = 0; i < 65; ++i) {
        const auto result = inbox.Receive("party", "乙", "消息", 4, std::to_string(i), 200 + i);
        assert(result == (i == 64 ? Delivery::DroppedOldest : Delivery::Queued));
        assert(inbox.RecordSent(Channel::Party, "", "回复", std::to_string(i), 300 + i, 9) == result);
    }
    sent = inbox.Sent().Elements();
    assert(sent.size() == 64 && sent.front()["id"].Text() == "1" && sent.back()["id"].Text() == "64");
    batch = inbox.Poll().Elements();
    assert(batch.size() == 64 && batch.front()["id"].Text() == "1" && batch.back()["id"].Text() == "64");
}
