// SPDX-License-Identifier: AGPL-3.0-or-later
#include "ImgResources.h"
#include "SceneTerrain.h"

#include <array>
#include <cassert>
#include <cstdlib>
#include <iostream>
#include <limits>
#include <string>

namespace {
// Exercise the real C ABI as a read-only node view. No geometry or fallback
// behavior lives here: the contract consumes the shared IMG C ABI.
class ImgNode {
public:
    ImgNode() = default;

    ImgNode(const BeidouImgDirectory* directory, std::size_t index) : directory(directory), index(index) {}

    explicit operator bool() const { return directory != nullptr && index != Missing; }

    BeidouImgNodeInfo Info() const {
        BeidouImgNodeInfo info{};
        if (*this) assert(beidou_img_directory_node(directory, index, &info) != 0);
        return info;
    }

    std::string name() const {
        if (!*this) return {};
        std::size_t length = 0;
        const auto* text = beidou_img_directory_string(directory, Info().name_string_id, &length);
        assert(text != nullptr);
        return {text, length};
    }

    std::uint32_t sourceOrder() const { return *this ? Info().source_order : 0; }

    bool String(std::string& value) const {
        if (!*this) return false;
        const auto info = Info();
        if (info.type != BEIDOU_IMG_NODE_STRING) return false;
        std::size_t length = 0;
        const auto* text = beidou_img_directory_string(directory, info.value_string_id, &length);
        if (text == nullptr) return false;
        value.assign(text, length);
        return true;
    }

    ImgNode operator[](const char* key) const {
        for (const auto& child : *this)
            if (child.name() == key) return child;
        return {};
    }

    ImgNode begin() const { return {directory, Info().children}; }

    ImgNode end() const {
        const auto info = Info();
        return {directory, info.children + info.child_count};
    }

    ImgNode operator*() const { return *this; }

    ImgNode& operator++() {
        ++index;
        return *this;
    }

    bool operator!=(const ImgNode& other) const { return directory != other.directory || index != other.index; }

private:
    static constexpr std::size_t Missing = std::numeric_limits<std::size_t>::max();
    const BeidouImgDirectory* directory = nullptr;
    std::size_t index = Missing;
};
}

int main(int argc, char** argv) {
    assert(argc == 4);
    const std::string directory = argv[1];
    const std::string filename = argv[2];
    const auto mapId = static_cast<std::uint32_t>(std::stoul(argv[3]));
    const auto source = directory + "/" + filename;
    MapleControl::Observation terrain;
    std::array<char, 1024> error{};
    BeidouImgDirectory* parsed = nullptr;
    assert(beidou_img_file_open(source.c_str(), &parsed, error.data(), error.size()) != 0);
    terrain = MapleControl::ReadSceneTerrain(
        ImgNode(parsed, 0), mapId, source,
        [](const ImgNode& node, std::int64_t& value) {
            if (!node) return false;
            const auto info = node.Info();
            if (info.type != BEIDOU_IMG_NODE_INTEGER) return false;
            value = info.integer;
            return true;
        },
        [](const ImgNode& node, std::string& value) { return node.String(value); });
    beidou_img_directory_close(parsed);
    std::cout << MapleControl::Value::Object(
                     {{"status", terrain.status},
                      {"data", terrain.data},
                      {"error", terrain.error.empty() ? MapleControl::Value{} : MapleControl::Value(terrain.error)}})
                     .Dump()
              << '\n';
}
