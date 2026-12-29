#include "../../beidou-ijl15/ezorsia/ScriptCenterProtocol.h"

#include <cassert>
#include <cstdint>
#include <string>

namespace {
using BeiDouBridge::ScriptCenter::Action;
using BeiDouBridge::ScriptCenter::EncodeResult;
using BeiDouBridge::ScriptCenter::IdentityMatches;
using BeiDouBridge::ScriptCenter::Parse;
using BeiDouBridge::ScriptCenter::Request;
using BeiDouBridge::ScriptCenter::RequestGuard;
using BeiDouBridge::ScriptCenter::Result;
using BeiDouBridge::ScriptCenter::Status;

const char* kInstance = "360-1dd82d0-d7383880";
const char* kRun = "20261203T024850.160717588Z";
const char* kRequest = "0123456789abcdef0123456789abcdef";
} // namespace

int main() {
    Request open;
    assert(Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101", open));
    assert(open.action == Action::Open);
    assert(open.pid == 360);
    assert(open.scene == 7);
    assert(open.character == 4101);
    assert(open.dialogType == -1);
    assert(IdentityMatches(open, kInstance, kRun, 360));
    assert(!IdentityMatches(open, kInstance, kRun, 361));

    Request talk;
    assert(
        Parse("2 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 4 1 12", talk));
    assert(talk.action == Action::TalkMore);
    assert(talk.dialogType == 4);
    assert(talk.choice == 1);
    assert(talk.selection == 12);

    Request rejected;
    Request click;
    assert(Parse("3 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 640 360",
                 click));
    assert(click.action == Action::Click);
    assert(click.x == 640);
    assert(click.y == 360);
    const auto closeLine = "4 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 ";
    Request close;
    assert(Parse(closeLine + "82", close) && close.action == Action::Close && close.dialogSequence == 82);
    assert(EncodeResult(close, {Status::Sent, "ok"}).find("\"action\":\"close\"") != std::string::npos);
    for (const auto* invalid : {"", "-1", "0", "18446744073709551616", "640 360"})
        assert(!Parse(closeLine + invalid, rejected));
    assert(!Parse("3 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 9000 360",
                  rejected));

    assert(!Parse("2 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 2 1 0",
                  rejected));
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7", rejected));
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 extra",
                  rejected));
    assert(!Parse("3 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101", rejected));
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 0 " + kRequest + " 1796266400000 7 4101", rejected));
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + std::string(32, 'g') + " 1796266400000 7 4101",
                  rejected));

    RequestGuard guard;
    const auto now = std::uint64_t{1796266300000};
    assert(guard.Consume(open, now) == BeiDouBridge::ScriptCenter::ConsumeResult::Consumed);
    assert(guard.Consume(open, now) == BeiDouBridge::ScriptCenter::ConsumeResult::Duplicate);

    Result result{Status::Sent, "script_center_open_sent"};
    const auto encoded = EncodeResult(open, result);
    assert(encoded.find("\"action\":\"open\"") != std::string::npos);
    assert(encoded.find("\"status\":\"sent\"") != std::string::npos);
    const auto talkEncoded = EncodeResult(talk, Result{Status::Unknown, "script_center_result_unknown"});
    assert(talkEncoded.find("\"action\":\"talk_more\"") != std::string::npos);
    const auto clickEncoded = EncodeResult(click, Result{Status::Sent, "script_center_click_sent"});
    assert(clickEncoded.find("\"action\":\"click\"") != std::string::npos);
    assert(talkEncoded.find("\"status\":\"unknown\"") != std::string::npos);
    return 0;
}
