// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeImgNode.h"

#include <array>
#include <filesystem>
#include <iomanip>
#include <memory>
#include <sstream>

namespace NativeObservation {
using BeiDouBridge::ImgNode;
using MapleControl::Fact;

// A numeric animation frame is evidence of the action. Some templates number frames from "001".
static bool HasFrames(const ImgNode& action) {
    for (const auto frame : action) {
        const auto key = frame.name();
        if (!key.empty() && key.find_first_not_of("0123456789") == std::string::npos
            && (frame.IsCanvas() || frame.begin() != frame.end()))
            return true;
    }
    return false;
}

void ObserveMobFlight(const std::string& dataRoot, std::vector<MapleControl::Monster>& monsters) {
    // The game update thread owns the cache. Keep only the fact, including negative and unavailable results.
    static std::string cachedRoot;
    static std::map<std::uint32_t, Fact> cache;
    if (dataRoot != cachedRoot) {
        cachedRoot = dataRoot;
        cache.clear();
    }
    for (auto& monster : monsters) {
        monster.canFly = Fact::Unknown;
        if (!monster.templateKnown || dataRoot.empty()) continue;
        auto id = monster.templateId;
        Fact result = Fact::Unknown;
        std::vector<Fact*> chain;
        while (id > 0 && id <= 9999999) {
            // An in-progress entry terminates a circular link as unknown, without recursion.
            const auto [entry, fresh] = cache.try_emplace(id, Fact::Unknown);
            if (!fresh) {
                result = entry->second;
                break;
            }
            chain.push_back(&entry->second);
            std::ostringstream name;
            name << std::setfill('0') << std::setw(7) << id << ".img";
            const auto path = (std::filesystem::u8path(dataRoot) / "Mob" / name.str()).u8string();
            std::array<char, 512> message{};
            BeidouImgDirectory* opened = nullptr;
            if (!beidou_img_file_open(path.c_str(), &opened, message.data(), message.size())) break;
            const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(
                opened, beidou_img_directory_close);
            const ImgNode root(image.get(), 0);
            if (const auto link = root["info"]["link"]) {
                std::string text;
                if (!link.String(text) || text.empty() || text.size() > 7
                    || text.find_first_not_of("0123456789") != std::string::npos)
                    break;
                id = 0;
                for (const char digit : text) id = id * 10 + (digit - '0');
                continue;
            }
            // flySpeed can be absent on a flyer or present on a walking monster.
            if (const auto fly = root["fly"]) {
                if (HasFrames(fly)) result = Fact::True;
            } else if (HasFrames(root["move"]) || HasFrames(root["jump"])) {
                result = Fact::False;
            }
            break;
        }
        for (auto* fact : chain) *fact = result;
        monster.canFly = result;
    }
}
}
