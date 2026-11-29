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
    int calls = 0;
    auto dispatch = [&](const Request& request, const char*& reason, std::uint32_t& quote) {
        ++calls;
        assert(request.direction == Direction::Buy && request.item == 2000000 && request.count == 2);
        reason = "shop_packet_sent";
        quote = 50;
        return true;
    };
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 1);
    const auto path = "dir\\shop-action-result-" + id + ".json";
    const auto first = files.at(path);
    assert(first.find("\"status\":\"sent\"") != std::string::npos);
    assert(first.find("\"quote\":50") != std::string::npos);
    assert(!files.count("dir\\shop-action-claimed.txt"));

    files["dir\\shop-action.txt"] = "2 instance run " + id + " 7 123 4096 16 32 11100 0 2000000 0 2 50 0 123456789";
    Tick("dir", "instance", "run", dispatch);
    assert(calls == 1);
    assert(files.at(path) == first);
}
