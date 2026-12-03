#include "../../beidou-ijl15/ezorsia/Win32InputProtocol.h"

#include <cassert>
#include <string>

namespace {
using BeiDouBridge::Win32Input::Action;
using BeiDouBridge::Win32Input::EncodeResult;
using BeiDouBridge::Win32Input::IdentityMatches;
using BeiDouBridge::Win32Input::Parse;
using BeiDouBridge::Win32Input::Request;
using BeiDouBridge::Win32Input::Result;
using BeiDouBridge::Win32Input::Status;

const char* kInstance = "360-1dd82d0-d7383880";
const char* kRun = "20261203T024850.160717588Z";
const char* kRequest = "0123456789abcdef0123456789abcdef";
} // namespace

int main() {
    Request click;
    assert(Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 640 360",
                 click));
    assert(click.action == Action::Click);
    assert(click.x == 640 && click.y == 360);
    assert(IdentityMatches(click, kInstance, kRun, 360));

    Request key;
    assert(Parse("2 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 73 0", key));
    assert(key.action == Action::Key);
    assert(key.key == 73 && key.down == 0);

    Request rejected;
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 9000 0",
                  rejected));
    assert(!Parse("2 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 256 1",
                  rejected));
    assert(
        !Parse("2 " + std::string(kInstance) + " " + kRun + " 0 " + kRequest + " 1796266400000 7 4101 73 1", rejected));

    const auto encoded = EncodeResult(click, Result{Status::Sent, "win32_input_click_sent"});
    assert(encoded.find("\"action\":\"click\"") != std::string::npos);
    const auto keyEncoded = EncodeResult(key, Result{Status::Rejected, "win32_input_state_changed"});
    assert(keyEncoded.find("\"action\":\"key\"") != std::string::npos);
    assert(keyEncoded.find("\"status\":\"rejected\"") != std::string::npos);
    return 0;
}
