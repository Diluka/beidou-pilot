// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeImgNode.h"

#include <array>
#include <filesystem>
#include <iomanip>
#include <memory>
#include <sstream>
#include <tuple>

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

void ObserveMobTemplates(const std::string& dataRoot, std::vector<MapleControl::Monster>& monsters) {
    // The game update thread retains only the two facts per encountered template, including unknowns.
    static std::string cachedRoot;
    static std::map<std::uint32_t, MapleControl::MonsterTemplateFacts> cache;
    if (dataRoot != cachedRoot) {
        cachedRoot = dataRoot;
        cache.clear();
    }
    for (auto& monster : monsters) {
        monster.templateFacts = {};
        auto id = monster.templateId;
        if (!monster.templateKnown || dataRoot.empty() || id == 0 || id > 9999999) continue;
        auto [entry, fresh] = cache.try_emplace(id);
        const auto& original = entry->second;
        std::vector<Fact*> linkedFlight;
        while (fresh) {
            std::ostringstream name;
            name << std::setfill('0') << std::setw(7) << id << ".img";
            const auto path = (std::filesystem::u8path(dataRoot) / "Mob" / name.str()).u8string();
            std::array<char, 512> message{};
            BeidouImgDirectory* opened = nullptr;
            if (!beidou_img_file_open(path.c_str(), &opened, message.data(), message.size())) break;
            const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(
                opened, beidou_img_directory_close);
            const ImgNode root(image.get(), 0);
            const auto info = root["info"];
            if (const auto link = info["link"]) {
                std::string text;
                if (!link.String(text) || text.empty() || text.size() > 7
                    || text.find_first_not_of("0123456789") != std::string::npos)
                    break;
                id = 0;
                for (const char digit : text) id = id * 10 + (digit - '0');
                if (id == 0) break;
                // Only flight follows links. A cycle hits an in-progress entry with unknown flight.
                linkedFlight.push_back(&entry->second.canFly);
                std::tie(entry, fresh) = cache.try_emplace(id);
                continue;
            }
            auto& facts = entry->second;
            std::int64_t undead;
            if (info.IsDirectory() && info["undead"].Integer(undead) && (undead == 0 || undead == 1))
                facts.undead = undead == 1 ? Fact::True : Fact::False;
            // flySpeed can be absent on a flyer or present on a walking monster.
            if (const auto fly = root["fly"]) {
                if (HasFrames(fly)) facts.canFly = Fact::True;
            } else if (HasFrames(root["move"]) || HasFrames(root["jump"])) {
                facts.canFly = Fact::False;
            }
            break;
        }
        for (auto* flight : linkedFlight) *flight = entry->second.canFly;
        monster.templateFacts = original;
    }
}
}
