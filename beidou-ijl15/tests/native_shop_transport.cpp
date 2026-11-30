// SPDX-License-Identifier: AGPL-3.0-or-later
// Exercise the production ordinary-shop request lane with an in-memory Win32 boundary.
#include <algorithm>
#include <cassert>
#include <cstring>
#include <map>
#include <string>

using DWORD = unsigned long;
using HANDLE = int;
constexpr HANDLE INVALID_HANDLE_VALUE = -1;
constexpr int GENERIC_READ = 1;
constexpr int GENERIC_WRITE = 2;
constexpr int DELETE = 4;
constexpr int FILE_SHARE_READ = 8;
constexpr int OPEN_EXISTING = 1;
constexpr int CREATE_ALWAYS = 2;
constexpr int FILE_FLAG_DELETE_ON_CLOSE = 16;
constexpr int FILE_ATTRIBUTE_NORMAL = 0;
constexpr int MOVEFILE_WRITE_THROUGH = 0;
constexpr int FALSE = 0;
std::map<std::string, std::string> files;
std::string opened;
bool deleteOnClose = false;

bool MoveFileExA(const char* from, const char* to, int) {
    const auto iterator = files.find(from);
    if (iterator == files.end() || files.count(to)) return false;
    files[to] = iterator->second;
    files.erase(iterator);
    return true;
}

HANDLE CreateFileA(const char* path, int, int, void*, int mode, int flags, void*) {
    if (mode == OPEN_EXISTING && !files.count(path)) return INVALID_HANDLE_VALUE;
    if (mode == CREATE_ALWAYS) files[path] = "";
    opened = path;
    deleteOnClose = (flags & FILE_FLAG_DELETE_ON_CLOSE) != 0;
    return 1;
}

bool ReadFile(HANDLE, void* output, DWORD capacity, DWORD* length, void*) {
    const auto& text = files.at(opened);
    *length = std::min<DWORD>(capacity, text.size());
    std::memcpy(output, text.data(), *length);
    return true;
}

bool WriteFile(HANDLE, const void* data, DWORD size, DWORD* written, void*) {
    files[opened].assign(static_cast<const char*>(data), size);
    *written = size;
    return true;
}

bool CloseHandle(HANDLE) {
    if (deleteOnClose) files.erase(opened);
    return true;
}

#include "../ezorsia/NativeShopAction.h"

int main() {
    using namespace BeiDouBridge::NativeShopAction;
    const std::string id = "0123456789abcdef0123456789abcdef";
    files["dir\\shop-action.txt"] = "2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 2 50 0 123456789";
    const std::string subject = "11111111111111111111111111111111";
    const std::string dominator = "22222222222222222222222222222222";
    std::map<std::int32_t, std::pair<std::uint32_t, std::string>> equipment{{3, {1060013, subject}},
                                                                            {-5, {1060014, dominator}}};
    int calls = 0;
    int sends = 0;
    auto dispatch = [&](const Request& request, const char*& reason, std::uint32_t& quote) {
        ++calls;
        const auto capture = [&](std::int32_t slot, std::uint32_t& item, std::string& fingerprint) {
            const auto found = equipment.find(slot);
            if (found == equipment.end()) return false;
            item = found->second.first;
            fingerprint = found->second.second;
            return true;
        };
        const auto guard = MatchEquipmentGuard(request, capture);
        if (guard != EquipmentGuardResult::Match) {
            reason = guard == EquipmentGuardResult::SubjectChanged ? "shop_sell_subject_changed"
                                                                   : "shop_sell_dominator_changed";
            return false;
        }
        quote = request.direction == Direction::Buy ? 50 : 10;
        if (ExceedsProceedsLimit(request, quote)) {
            reason = "shop_sell_proceeds_limit";
            return false;
        }
        ++sends;
        reason = "shop_packet_sent";
        return true;
    };
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 1 && sends == 1);
    const auto path = "dir\\shop-action-result-" + id + ".json";
    const auto first = files.at(path);
    assert(first.find("\"status\":\"sent\"") != std::string::npos);
    assert(first.find("\"quote\":50") != std::string::npos);
    assert(!files.count("dir\\shop-action-claimed.txt"));

    files["dir\\shop-action.txt"] = "2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 2 50 0 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 1 && sends == 1);
    assert(files.at(path) == first);

    const std::string changedSubjectId = "1123456789abcdef0123456789abcdef";
    equipment[3] = {1060013, "33333333333333333333333333333333"};
    files["dir\\shop-action.txt"] = "3 instance run " + changedSubjectId + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 "
                                    + subject + " -5 " + dominator + " 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 2 && sends == 1);
    const auto changedSubjectResult = files.at("dir\\shop-action-result-" + changedSubjectId + ".json");
    assert(changedSubjectResult.find("\"status\":\"rejected\"") != std::string::npos);
    assert(changedSubjectResult.find("shop_sell_subject_changed") != std::string::npos);

    const std::string changedDominatorId = "2123456789abcdef0123456789abcdef";
    equipment[3] = {1060013, subject};
    equipment[-5] = {1060014, "44444444444444444444444444444444"};
    files["dir\\shop-action.txt"] = "3 instance run " + changedDominatorId
                                    + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 " + subject + " -5 " + dominator
                                    + " 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 3 && sends == 1);
    const auto changedDominatorResult = files.at("dir\\shop-action-result-" + changedDominatorId + ".json");
    assert(changedDominatorResult.find("\"status\":\"rejected\"") != std::string::npos);
    assert(changedDominatorResult.find("shop_sell_dominator_changed") != std::string::npos);

    const std::string sameContentId = "3123456789abcdef0123456789abcdef";
    equipment[-5] = {1060014, dominator};
    files["dir\\shop-action.txt"] = "3 instance run " + sameContentId + " 7 123 4096 16 32 11100 1 1060013 3 1 0 0 "
                                    + subject + " -5 " + dominator + " 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 4 && sends == 2);
    const auto sameContentResult = files.at("dir\\shop-action-result-" + sameContentId + ".json");
    assert(sameContentResult.find("\"status\":\"sent\"") != std::string::npos);

    const std::string proceedsLimitId = "4123456789abcdef0123456789abcdef";
    files["dir\\shop-action.txt"] =
        "3 instance run " + proceedsLimitId + " 7 123 4096 16 32 11100 1 4000000 3 2 19 0 - 0 - 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 5 && sends == 2);
    const auto proceedsLimitResult = files.at("dir\\shop-action-result-" + proceedsLimitId + ".json");
    assert(proceedsLimitResult.find("\"status\":\"rejected\"") != std::string::npos);
    assert(proceedsLimitResult.find("shop_sell_proceeds_limit") != std::string::npos);
    assert(proceedsLimitResult.find("\"quote\":10") != std::string::npos);
}
