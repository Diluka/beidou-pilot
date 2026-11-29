// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "NativeShopActionProtocol.h"

#include <array>
#include <string>

namespace BeiDouBridge {
namespace NativeShopAction {

// Consume at most one ordinary-shop request on the game update thread. The
// claimed-file lane and request guard make a published request at-most-once;
// callers must reconcile the wallet and inventory instead of replaying it.
template <class Dispatch>
inline void Tick(const std::string& directory, const std::string& instance, const std::string& run, Dispatch dispatch) {
    const std::string path = directory + "\\shop-action.txt";
    const std::string claimed = directory + "\\shop-action-claimed.txt";
    if (!MoveFileExA(path.c_str(), claimed.c_str(), MOVEFILE_WRITE_THROUGH)) return;
    HANDLE file = CreateFileA(claimed.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                              FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    const bool complete = ReadFile(file, bytes.data(), 4096, &size, nullptr) && size < 4096;
    const bool closed = CloseHandle(file) != FALSE;
    if (!complete || !closed) return;
    Request request;
    if (!Parse(std::string(bytes.data(), size), request) || request.instance != instance || request.run != run) return;
    static RequestGuard guard;
    const char* reason = "shop_action_duplicate_or_full";
    std::uint32_t quote = 0;
    bool dispatched = false;
    if (guard.Consume(request.requestId)) dispatched = dispatch(request, reason, quote);
    const std::string result = "{\"protocol\":1,\"request_id\":\"" + request.requestId + "\",\"status\":\""
                               + (dispatched ? "sent" : "rejected") + "\",\"reason\":\"" + reason
                               + "\",\"quote\":" + std::to_string(quote) + "}\n";
    const auto prefix = directory + "\\shop-action-result-" + request.requestId;
    file = CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL,
                       nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    const bool ok = WriteFile(file, result.data(), static_cast<DWORD>(result.size()), &written, nullptr)
                    && written == result.size();
    const bool resultClosed = CloseHandle(file) != FALSE;
    if (ok && resultClosed) MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
}

} // namespace NativeShopAction
} // namespace BeiDouBridge
