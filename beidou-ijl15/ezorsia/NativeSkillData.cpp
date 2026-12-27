// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeImgNode.h"
#include "NativeDropAction.h"

#include <array>
#include <filesystem>
#include <iomanip>
#include <memory>
#include <sstream>

namespace NativeObservation {
using BeiDouBridge::ImgNode;

static void AddBox(const ImgNode& node, Value& output) {
    std::int32_t left, top, right, bottom;
    if (node["lt"].Vector(left, top) && node["rb"].Vector(right, bottom)) {
        output["lt"] = Value::Object({{"x", left}, {"y", top}});
        output["rb"] = Value::Object({{"x", right}, {"y", bottom}});
    }
}

static auto OpenItemImage(const std::string& dataRoot, const char* tab, std::uint32_t item) {
    const auto path =
        (std::filesystem::u8path(dataRoot) / "Item" / tab / ("0" + std::to_string(item / 10000) + ".img")).u8string();
    std::array<char, 512> message{};
    BeidouImgDirectory* opened = nullptr;
    beidou_img_file_open(path.c_str(), &opened, message.data(), message.size());
    return std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)>(opened,
                                                                                      beidou_img_directory_close);
}

// The pet equipment panel accepts a fixed or percentage recovery value.
bool PotionRestores(const std::string& dataRoot, std::uint32_t item, bool mp) {
    if (dataRoot.empty() || item < 2000000 || item >= 2030000) return false;
    const auto image = OpenItemImage(dataRoot, "Consume", item);
    if (!image) return false;
    const auto spec = ImgNode(image.get(), 0)["0" + std::to_string(item)]["spec"];
    std::int64_t value = 0;
    return (spec[mp ? "mp" : "hp"].Integer(value) && value > 0)
           || (spec[mp ? "mpR" : "hpR"].Integer(value) && value > 0);
}

// The server can remove a restricted item without leaving a pickable drop.
// Check only on a requested drop, never decode item files per inventory tick.
bool DropAllowed(const std::string& dataRoot, const MapleControl::Item& item) {
    if (dataRoot.empty() || !BeiDouBridge::NativeDropAction::Supported(item)) return false;
    const auto image = OpenItemImage(dataRoot, item.inventoryType == 2 ? "Consume" : "Etc", item.itemId);
    if (!image) return false;
    const auto info = ImgNode(image.get(), 0)["0" + std::to_string(item.itemId)]["info"];
    bool found = false;
    for (const auto& field : info) {
        found = true;
        const auto name = field.name();
        // pquest is distinct from quest; party passes must be transferable.
        if (name == "cash" || name == "quest" || name == "tradeBlock" || name == "accountSharable") {
            std::int64_t value = 0;
            if (!field.Integer(value) || value != 0) return false;
        }
    }
    return found;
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
            const auto skill = image(group.str())["skill"][key.str()];
            auto attacks = Value::Object();
            for (const auto& action : skill["summon"]) {
                const auto actionName = action.name();
                if (actionName.size() <= 6 || actionName.compare(0, 6, "attack") != 0
                    || actionName.find_first_not_of("0123456789", 6) != std::string::npos)
                    continue;
                const auto range = action["info"]["range"];
                auto hints = Value::Object();
                std::int64_t radius;
                if (range["r"].Integer(radius)) hints["r"] = radius;
                std::int32_t x, y;
                if (range["sp"].Vector(x, y)) hints["sp"] = Value::Object({{"x", x}, {"y", y}});
                AddBox(range, hints);
                if (!hints.Members().empty()) attacks[actionName] = std::move(hints);
            }
            if (!attacks.Members().empty()) entry->second["summon_attacks"] = std::move(attacks);
            const auto row = skill["level"][std::to_string(level)];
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
                    std::int64_t x;
                    if (row["x"].Integer(x)) resource["x"] = x;
                    AddBox(row, resource);
                    entry->second["resource"] = std::move(resource);
                } else {
                    // Keep spatial hints visible without making malformed costs or counts look usable.
                    auto hints = Value::Object();
                    std::int64_t distance;
                    if (row["range"].Integer(distance)) hints["range"] = distance;
                    AddBox(row, hints);
                    if (!hints.Members().empty()) entry->second["range_hints"] = std::move(hints);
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
