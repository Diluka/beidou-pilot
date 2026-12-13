// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include "SceneNavigation.h"

#include <algorithm>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <sstream>
#include <utility>
#include <vector>

namespace MapleControl {

inline bool ReadTerrainIndex(const std::string& name, std::int64_t& value) {
    std::istringstream input(name);
    if (!(input >> value)) return false;
    input >> std::ws;
    return input.eof();
}

// Node is a read-only IMG view: bool for presence, operator[](const char*),
// name(), sourceOrder(), and range-for children. readInteger/readString must
// accept only an actual value property of the requested type, never a missing
// node's default conversion. This keeps the restricted IMG view and the GUI's single-IMG view
// on one contract.
// Scene identity/lifetime belongs to the caller, not to static resource data.
template <class Node, class ReadInteger, class ReadString>
Observation ReadSceneTerrain(const Node& map, std::uint32_t mapId, const std::string& source, ReadInteger readInteger,
                             ReadString readString, const std::function<std::string(std::int64_t)>& monsterName = {}) {
    const auto unavailable = [&](const char* status, const char* error) {
        return Observation{status, Value::Object({{"map_id", mapId}, {"source", source}}), error};
    };
    if (!map) return unavailable("unavailable", "hunt_terrain_unavailable");

    const auto fields = [&](const Node& node, std::initializer_list<const char*> names, Value& output) {
        for (const auto* name : names) {
            std::int64_t value = 0;
            if (!readInteger(node[name], value)) return false;
            output[name] = value;
        }
        return true;
    };
    Value footholds = Value::Array();
    std::vector<SceneFoothold> footholdData;
    for (const auto& layer : map["foothold"])
        for (const auto& group : layer)
            for (const auto& entry : group) {
                std::int64_t id = 0;
                if (!ReadTerrainIndex(entry.name(), id)) return unavailable("unavailable", "hunt_terrain_invalid");
                auto foothold = Value::Object({{"id", id}});
                if (!fields(entry, {"x1", "x2", "y1", "y2", "prev", "next"}, foothold))
                    return unavailable("unavailable", "hunt_terrain_invalid");
                footholdData.push_back({id, static_cast<std::int64_t>(foothold["x1"].Number()),
                                        static_cast<std::int64_t>(foothold["x2"].Number()),
                                        static_cast<std::int64_t>(foothold["y1"].Number()),
                                        static_cast<std::int64_t>(foothold["y2"].Number()),
                                        static_cast<std::int64_t>(foothold["prev"].Number()),
                                        static_cast<std::int64_t>(foothold["next"].Number())});
                footholds.Add(std::move(foothold));
            }
    // Match load_hunt_terrain: use this map's own complete geometry when it
    // exists, even if info.link also exists. Never follow link for missing data.
    if (footholds.Elements().empty())
        return map["info"]["link"] ? unavailable("unsupported", "hunt_terrain_unsupported")
                                   : unavailable("unavailable", "hunt_terrain_unavailable");

    Value ropes = Value::Array();
    std::vector<SceneRope> ropeData;
    for (const auto& entry : map["ladderRope"]) {
        std::int64_t index = 0;
        if (!ReadTerrainIndex(entry.name(), index)) return unavailable("unavailable", "hunt_terrain_invalid");
        auto rope = Value::Object({{"index", index}});
        if (!fields(entry, {"x", "y1", "y2"}, rope)) return unavailable("unavailable", "hunt_terrain_invalid");
        ropeData.push_back({index, static_cast<std::int64_t>(rope["x"].Number()),
                            static_cast<std::int64_t>(rope["y1"].Number()),
                            static_cast<std::int64_t>(rope["y2"].Number())});
        for (const auto* name : {"l", "uf"}) {
            std::int64_t value = 0;
            if (readInteger(entry[name], value)) rope[name] = value;
        }
        ropes.Add(std::move(rope));
    }
    Value monsterSpawns = Value::Array();
    for (const auto& entry : map["life"]) {
        std::string type;
        if (!readString(entry["type"], type)) return unavailable("unavailable", "hunt_terrain_invalid");
        if (type != "m") continue;
        auto spawn = Value::Object();
        if (!fields(entry, {"x", "y"}, spawn)) return unavailable("unavailable", "hunt_terrain_invalid");
        std::int64_t foothold = 0;
        if (readInteger(entry["fh"], foothold)) spawn["foothold"] = foothold;
        // The life id is a template, not the record index or a live object id.
        // Missing metadata must not erase a known spawn from platform safety checks.
        const auto id = entry["id"];
        std::int64_t templateId = 0;
        std::string text;
        if ((readInteger(id, templateId)
             || (readString(id, text) && text.find_first_not_of("0123456789") == std::string::npos
                 && ReadTerrainIndex(text, templateId)))
            && templateId > 0 && templateId <= INT32_MAX) {
            spawn["template_id"] = templateId;
            if (monsterName) {
                const auto name = monsterName(templateId);
                if (!name.empty()) spawn["name"] = name;
            }
        }
        monsterSpawns.Add(std::move(spawn));
    }
    std::vector<std::pair<std::uint32_t, Value>> portalRecords;
    for (const auto& entry : map["portal"]) {
        auto portal = Value::Object();
        bool malformed = false;
        std::int64_t value = 0;
        std::string text;
        if (ReadTerrainIndex(entry.name(), value))
            portal["index"] = value;
        else
            malformed = true;
        const auto integer = [&](const char* sourceName, const char* outputName) {
            const auto field = entry[sourceName];
            if (!field) return;
            if (readInteger(field, value))
                portal[outputName] = value;
            else
                malformed = true;
        };
        const auto string = [&](const char* sourceName, const char* outputName) {
            const auto field = entry[sourceName];
            if (!field) return;
            if (readString(field, text))
                portal[outputName] = text;
            else
                malformed = true;
        };
        string("pn", "name");
        integer("x", "x");
        integer("y", "y");
        integer("pt", "type");
        integer("tm", "target_map_id");
        string("tn", "target_name");
        string("script", "script");
        if (malformed) portal["malformed"] = true;
        portalRecords.emplace_back(entry.sourceOrder(), std::move(portal));
    }
    std::stable_sort(portalRecords.begin(), portalRecords.end(),
                     [](const auto& left, const auto& right) { return left.first < right.first; });
    Value portals = Value::Array();
    for (auto& portal : portalRecords) portals.Add(std::move(portal.second));
    Value data = Value::Object({{"map_id", mapId},
                                {"source", source},
                                {"footholds", std::move(footholds)},
                                {"ropes", std::move(ropes)},
                                {"monster_spawns", std::move(monsterSpawns)},
                                {"portals", std::move(portals)}});
    std::int64_t returnMap = 0;
    if (readInteger(map["info"]["returnMap"], returnMap) && returnMap > 0 && returnMap < 999999999)
        data["return_map"] = returnMap;
    data["navigation"] = SceneNavigationValue(BuildSceneNavigation(footholdData, ropeData));
    return {"ok", std::move(data), {}};
}

}
