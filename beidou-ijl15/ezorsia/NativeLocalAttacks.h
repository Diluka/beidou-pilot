// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <utility>
#include <vector>

namespace BeiDouBridge {
namespace NativeLocalAttacks {

struct Target {
    std::uint32_t object;
    std::vector<std::int32_t> hits;
};

struct Attack {
    bool parsed = false;
    std::int32_t skill = -1;
    std::vector<Target> targets;
};

// BeiDou 1.12 AbstractDealDamageHandler.parseDamage, including the opcode.
// This is the local display result, before server adjustments or overkill.
inline bool IsAttack(const unsigned char* data, std::size_t size) {
    return size >= 2 && data[1] == 0 && data[0] >= 0x2c && data[0] <= 0x2e;
}

inline Attack Parse(const unsigned char* data, std::size_t size) {
    Attack result;
    if (!IsAttack(data, size) || size < 8) return result;
    const auto read = [&](std::size_t offset) {
        const auto* p = data + offset;
        return std::uint32_t(p[0]) | (std::uint32_t(p[1]) << 8) | (std::uint32_t(p[2]) << 16)
               | (std::uint32_t(p[3]) << 24);
    };
    const auto skill = read(4);
    if (skill > 0x7fffffff) return result;
    result.skill = static_cast<std::int32_t>(skill);
    const unsigned count = data[3] >> 4, lines = data[3] & 15;
    // Variable damage layout, server-computed Snipe and non-damaging Heal.
    if (skill == 4211006 || skill == 3221007 || (skill == 2301002 && !count) || (count && !lines)) return result;

    const bool ranged = data[0] == 0x2d;
    std::size_t cursor = ranged ? 30 : 25;
    switch (skill) {
    case 2121001:
    case 2221001:
    case 2321001:
    case 22121000:
    case 22151001:
    case 5201002:
    case 5101004:
    case 15101003:
    case 14111006:
        cursor += 4;
        break; // charge
    }
    if (ranged && (skill == 3121004 || skill == 3221001 || skill == 5221004 || skill == 13111002)) cursor += 4;
    const auto stride = 18 + lines * 4 + 4; // object, target metadata, lines, delay
    if (size < cursor + count * stride) return result;
    std::vector<Target> targets;
    for (unsigned i = 0; i < count; ++i, cursor += stride) {
        const auto object = read(cursor);
        if (!object || object > 0x7fffffff) return result;
        Target target{object, {}};
        for (unsigned line = 0; line < lines; ++line) {
            const auto damage = read(cursor + 18 + 4 * line);
            // Unlike remote broadcasts the outgoing value has no critical flag.
            target.hits.push_back(damage > 0x7fffffff ? -1 : static_cast<std::int32_t>(damage));
        }
        targets.push_back(std::move(target));
    }
    result.targets = std::move(targets);
    result.parsed = true;
    return result;
}

struct Entry {
    std::uint64_t sequence, atMs;
    double x, y;
    Attack attack;
};

class Window {
public:
    void Bind(std::uint64_t scene) {
        if (scene != generation) entries.clear();
        generation = scene;
    }

    void Record(Attack attack, std::uint64_t atMs, double x, double y) {
        if (!Ready()) return;
        if (entries.size() == 32) entries.pop_front();
        entries.push_back({++sequence, atMs, x, y, std::move(attack)});
    }

    bool Ready() const { return generation != 0; }

    std::uint64_t Last() const { return sequence; }

    std::uint64_t First() const { return entries.empty() ? sequence + 1 : entries.front().sequence; }

    const std::deque<Entry>& Entries() const { return entries; }

private:
    std::uint64_t generation = 0, sequence = 0;
    std::deque<Entry> entries;
};

bool Installed();
void Observe(const unsigned char* data, std::size_t size);

} // namespace NativeLocalAttacks
} // namespace BeiDouBridge
