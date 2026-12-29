// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeImgNode.h"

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

void ObserveMobTemplates(const std::string& dataRoot, std::vector<MapleControl::Monster>& monsters,
                         std::uint64_t nowMs) {
    // One game-thread entry per encountered template. Only file failures expire; absent fields are normal.
    struct Entry {
        MapleControl::MonsterTemplateFacts facts;
        std::uint64_t retryAt = 0;
        bool followingLink = false;
    };

    static std::string cachedRoot;
    static std::map<std::uint32_t, Entry> cache;
    if (dataRoot != cachedRoot) {
        cachedRoot = dataRoot;
        cache.clear();
    }
    for (auto& monster : monsters) {
        monster.templateFacts = {};
        auto id = monster.templateId;
        if (!monster.templateKnown || dataRoot.empty() || id == 0 || id > 9999999) continue;
        auto [entry, fresh] = cache.try_emplace(id);
        const auto& original = entry->second.facts;
        std::vector<Entry*> linked;
        while (fresh || (entry->second.retryAt && nowMs >= entry->second.retryAt)) {
            auto& current = entry->second;
            current = {};
            auto& facts = current.facts;
            std::ostringstream name;
            name << std::setfill('0') << std::setw(7) << id << ".img";
            const auto path = (std::filesystem::u8path(dataRoot) / "Mob" / name.str()).u8string();
            BeidouImgDirectory* opened = nullptr;
            if (const auto* code = beidou_img_file_open_checked(path.c_str(), &opened, nullptr, 0)) {
                facts.error = {code, id};
                current.retryAt = nowMs + 5000;
                break;
            }
            const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(
                opened, beidou_img_directory_close);
            const ImgNode root(image.get(), 0);
            const auto info = root["info"];
            if (const auto link = info["link"]) {
                std::string text;
                std::uint32_t next = 0;
                if (link.String(text) && text.size() <= 7 && text.find_first_not_of("0123456789") == std::string::npos)
                    for (const char digit : text) next = next * 10 + (digit - '0');
                if (!next) {
                    facts.error = {"invalid_link", id};
                    break;
                }
                current.followingLink = true;
                linked.push_back(&current);
                id = next;
                std::tie(entry, fresh) = cache.try_emplace(id);
                if (entry->second.followingLink) {
                    entry->second.facts.error = {"link_cycle", id};
                    break;
                }
                continue;
            }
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
        // Propagate the failing template and deadline through aliases, but never inherit undead.
        for (auto* parent : linked) {
            parent->followingLink = false;
            parent->facts.canFly = entry->second.facts.canFly;
            parent->facts.error = entry->second.facts.error;
            parent->retryAt = entry->second.retryAt;
        }
        monster.templateFacts = original;
    }
}
}
