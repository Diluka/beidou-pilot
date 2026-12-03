#include "../../beidou-ijl15/ezorsia/CashShopProtocol.h"

#include <cassert>
#include <cstdint>
#include <string>

namespace {
using BeiDouBridge::CashShop::Action;
using BeiDouBridge::CashShop::EncodeResult;
using BeiDouBridge::CashShop::IdentityMatches;
using BeiDouBridge::CashShop::Parse;
using BeiDouBridge::CashShop::Request;
using BeiDouBridge::CashShop::RequestGuard;
using BeiDouBridge::CashShop::Result;
using BeiDouBridge::CashShop::Status;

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
    assert(IdentityMatches(open, kInstance, kRun, 360));
    assert(!IdentityMatches(open, kInstance, kRun, 361));

    Request invalid;
    assert(!Parse("2 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101",
                  invalid)); // unknown version
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 0 " + kRequest + " 1796266400000 7 4101",
                  invalid)); // zero pid
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 0 7 4101", invalid));
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 0123456789ABCDEF0123456789ABCDEF "
                  "1796266400000 7 4101", invalid)); // uppercase request id
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 4101 5",
                  invalid)); // trailing field
    assert(!Parse("1 " + std::string(kInstance) + " " + kRun + " 360 " + kRequest + " 1796266400000 7 0",
                  invalid)); // zero character

    RequestGuard guard;
    Result first = BeiDouBridge::CashShop::DispatchOnce(
        guard, open, 1, [](const Request&) { return Result{Status::Sent, "cashshop_open_sent"}; });
    assert(first.status == Status::Sent);
    Result duplicate = BeiDouBridge::CashShop::DispatchOnce(
        guard, open, 1, [](const Request&) { return Result{Status::Sent, "cashshop_open_sent"}; });
    assert(duplicate.status == Status::Rejected);
    assert(duplicate.reason == "cashshop_duplicate");

    const auto encoded = EncodeResult(open, {Status::Unknown, "cashshop_result_unknown"});
    assert(encoded.find("\"action\":\"open\"") != std::string::npos);
    assert(encoded.find("\"status\":\"unknown\"") != std::string::npos);
    assert(encoded.find("\"request_id\":\"" + std::string(kRequest) + "\"") != std::string::npos);
}
