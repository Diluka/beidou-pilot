// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeSceneTerrain.h"
#include "SceneTerrain.h"
#include "NativeImgNode.h"

#include <array>
#include <filesystem>
#include <iomanip>
#include <memory>
#include <sstream>

MapleControl::Observation BeiDouBridge::ObserveSceneTerrain(const MapleControl::State& state,
                                                            const std::string& dataRoot) {
    using MapleControl::Observation;
    using MapleControl::Value;
    std::string source;
    const auto unavailable = [&](const char* reason, const std::string& message = {}) {
        auto data = Value::Object({{"map_id", state.mapId}, {"source", source}});
        if (!message.empty()) data["message"] = message;
        return Observation{"unavailable", std::move(data), reason};
    };
    if (!state.ready || !state.mapKnown || !state.characterKnown) return unavailable("strategy_scene_unavailable");
    if (dataRoot.empty()) return unavailable("terrain_data_root_unavailable");

    const auto root = std::filesystem::u8path(dataRoot);
    std::error_code error;
    const auto maps = std::filesystem::is_directory(root / "Map002", error) ? root / "Map002" : root / "Map";
    if (error && error != std::errc::no_such_file_or_directory)
        return unavailable("terrain_data_root_unavailable", error.message());
    std::ostringstream name;
    name << std::setfill('0') << std::setw(9) << state.mapId << ".img";
    const auto imagePath = maps / "Map" / ("Map" + std::to_string(state.mapId / 100000000)) / name.str();
    source = imagePath.generic_u8string();
    std::array<char, 4096> message{};
    BeidouImgDirectory* opened = nullptr;
    if (!beidou_img_file_open(imagePath.u8string().c_str(), &opened, message.data(), message.size()))
        return unavailable("hunt_terrain_unavailable", message.data());
    const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(opened,
                                                                                           beidou_img_directory_close);
    return MapleControl::ReadSceneTerrain(
        ImgNode(image.get(), 0), state.mapId, source,
        [](const ImgNode& node, std::int64_t& value) { return node.Integer(value); },
        [](const ImgNode& node, std::string& value) { return node.String(value); });
}
