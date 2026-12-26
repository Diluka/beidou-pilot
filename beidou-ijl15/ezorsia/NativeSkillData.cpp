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

// The pet equipment panel accepts a fixed or percentage recovery value.
bool PotionRestores(const std::string& dataRoot, std::uint32_t item, bool mp) {
    if (dataRoot.empty() || item < 2000000 || item >= 2030000) return false;
    const auto path =
        (std::filesystem::u8path(dataRoot) / "Item" / "Consume" / ("0" + std::to_string(item / 10000) + ".img"))
            .u8string();
    std::array<char, 512> message{};
    BeidouImgDirectory* opened = nullptr;
    if (!beidou_img_file_open(path.c_str(), &opened, message.data(), message.size())) return false;
    const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(opened,
                                                                                           beidou_img_directory_close);
    const auto spec = ImgNode(image.get(), 0)["0" + std::to_string(item)]["spec"];
    std::int64_t value = 0;
    return (spec[mp ? "mp" : "hp"].Integer(value) && value > 0)
           || (spec[mp ? "mpR" : "hpR"].Integer(value) && value > 0);
}

// The client update thread owns the cache. Only the small projections survive an observation;
// decode each needed IMG at most once per batch of newly learned or levelled skills.
Value LearnedSkills(const std::string& dataRoot, const std::map<std::uint32_t, std::uint32_t>& levels,
                    const std::map<std::uint32_t, std::uint32_t>& masters) {
    static std::string cachedRoot;
    static std::map<std::pair<std::uint32_t, std::uint32_t>, Value> cache;
    if (dataRoot != cachedRoot) {
        cachedRoot = dataRoot;
        cache.clear();
    }
    using Image = std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)>;
    std::map<std::string, Image> images;
    const auto image = [&](const std::string& relative) -> ImgNode {
        const auto found = images.find(relative);
        if (found != images.end()) return {found->second.get(), 0};
        const auto path = (std::filesystem::u8path(dataRoot) / relative).u8string();
        std::array<char, 512> message{};
        BeidouImgDirectory* opened = nullptr;
        beidou_img_file_open(path.c_str(), &opened, message.data(), message.size());
        images.emplace(relative, Image(opened, &beidou_img_directory_close));
        return {opened, 0};
    };
    auto skills = Value::Object();
    for (const auto& [id, level] : levels) {
        const auto [entry, fresh] = cache.try_emplace(std::make_pair(id, level), Value::Object());
        if (fresh && !dataRoot.empty() && id && level) {
            std::ostringstream key, group;
            key << std::setfill('0') << std::setw(7) << id;
            group << "Skill/" << std::setfill('0') << std::setw(3) << id / 10000 << ".img";
            std::string name;
            if (image("String/Skill.img")[key.str()]["name"].String(name) && !name.empty())
                entry->second["name"] = name;
            const auto row = image(group.str())["skill"][key.str()]["level"][std::to_string(level)];
            if (row) {
                auto resource = Value::Object();
                for (const auto* field : {"mpCon", "hpCon", "damage", "mad", "attackCount", "mobCount", "bulletCount",
                                          "bulletConsume", "range"}) {
                    const auto property = row[field];
                    if (!property) continue;
                    std::int64_t value;
                    if (!property.Integer(value)) {
                        // A malformed count must not be mistaken for an omitted count.
                        resource = Value{};
                        break;
                    }
                    resource[field] = value;
                }
                if (resource.Type() == Value::Kind::Object) {
                    std::int32_t left, top, right, bottom;
                    if (row["lt"].Vector(left, top) && row["rb"].Vector(right, bottom)) {
                        resource["lt"] = Value::Object({{"x", left}, {"y", top}});
                        resource["rb"] = Value::Object({{"x", right}, {"y", bottom}});
                    }
                    entry->second["resource"] = std::move(resource);
                }
            }
        }
        auto record = entry->second;
        record["level"] = level;
        const auto master = masters.find(id);
        record["master_level"] = master == masters.end() ? Value{} : Value(master->second);
        skills[std::to_string(id)] = std::move(record);
    }
    return skills;
}
}
