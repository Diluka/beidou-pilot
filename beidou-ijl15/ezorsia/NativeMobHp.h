// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <array>
#include <cstdint>
#include <map>

namespace BeiDouBridge {
class NativeMobHp {
public:
    // Native field, local user, character data, and map ID. The zero field
    // represents a scene without a ready local character.
    using Scene = std::array<std::uint32_t, 4>;

    struct Sample {
        int percent = 0;
        std::uint64_t sequence = 0;
    };

    void Bind(const Scene& scene) {
        if (scene == scene_) return;
        scene_ = scene;
        samples_.clear();
    }

    void Record(const Scene& scene, std::uint32_t address, std::uint32_t objectId, unsigned percent) {
        if (scene[0] == 0 || scene != scene_ || address == 0 || objectId == 0 || percent > 100) return;
        auto entry = samples_.find(address);
        if (entry == samples_.end()) {
            if (percent == 0 || samples_.size() >= 512) return;
            entry = samples_.emplace(address, Entry{}).first;
        }
        auto& row = entry->second;
        if (row.objectId != objectId) row = {objectId, {}, 0};
        const auto value = static_cast<int>(percent);
        if (row.sample.sequence != 0 && row.sample.percent == value) return;
        row.sample = {value, row.sample.sequence + 1};
    }

    Sample Find(std::uint32_t address, std::uint32_t objectId, std::uint64_t frame = 0) {
        const auto row = samples_.find(address);
        if (row == samples_.end() || row->second.objectId != objectId) return {};
        if (frame != 0) row->second.frame = frame;
        // The native zero update can also clear the bar. Hide the sample,
        // keeping its internal sequence so a later positive update cannot alias it.
        return row->second.sample.percent == 0 ? Sample{} : row->second.sample;
    }

    void Prune(std::uint64_t completeFrame) {
        for (auto row = samples_.begin(); row != samples_.end();) {
            if (row->second.frame != completeFrame)
                row = samples_.erase(row);
            else
                ++row;
        }
    }

private:
    struct Entry {
        std::uint32_t objectId = 0;
        Sample sample;
        std::uint64_t frame = 0;
    };

    Scene scene_{};
    std::map<std::uint32_t, Entry> samples_;
};
} // namespace BeiDouBridge
