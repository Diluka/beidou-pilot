// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "../../shared/img/ImgResources.h"

#include <cstdint>
#include <string>

namespace BeiDouBridge {
// A typed, read-only view over the existing IMG C ABI. The directory owns all
// nodes and strings for the duration of a single extraction.
class ImgNode {
public:
    ImgNode() = default;

    ImgNode(const BeidouImgDirectory* directory, std::size_t index) : owner(directory) {
        present = beidou_img_directory_node(owner, index, &info) != 0;
    }

    explicit operator bool() const { return present; }

    std::string name() const {
        if (!present) return {};
        std::size_t length = 0;
        const auto* text = beidou_img_directory_string(owner, info.name_string_id, &length);
        return text ? std::string(text, length) : std::string{};
    }

    std::uint32_t sourceOrder() const { return present ? info.source_order : 0; }

    bool IsCanvas() const { return present && info.type == BEIDOU_IMG_NODE_BITMAP; }

    bool IsDirectory() const { return present && info.type == BEIDOU_IMG_NODE_NONE; }

    ImgNode operator[](const std::string& key) const {
        for (const auto& child : *this)
            if (child.name() == key) return child;
        return {};
    }

    bool Integer(std::int64_t& value) const {
        if (!present || info.type != BEIDOU_IMG_NODE_INTEGER) return false;
        value = info.integer;
        return true;
    }

    bool Vector(std::int32_t& x, std::int32_t& y) const {
        if (!present || info.type != BEIDOU_IMG_NODE_VECTOR) return false;
        x = info.vector_x;
        y = info.vector_y;
        return true;
    }

    bool String(std::string& value) const {
        if (!present || info.type != BEIDOU_IMG_NODE_STRING) return false;
        std::size_t length = 0;
        const auto* text = beidou_img_directory_string(owner, info.value_string_id, &length);
        if (text == nullptr) return false;
        value.assign(text, length);
        return true;
    }

    struct Iterator {
        const BeidouImgDirectory* owner;
        std::size_t index;

        ImgNode operator*() const { return {owner, index}; }

        Iterator& operator++() {
            ++index;
            return *this;
        }

        bool operator!=(const Iterator& other) const { return index != other.index; }
    };

    Iterator begin() const { return {owner, info.children}; }

    Iterator end() const { return {owner, info.children + info.child_count}; }

private:
    const BeidouImgDirectory* owner = nullptr;
    BeidouImgNodeInfo info{};
    bool present = false;
};
}
