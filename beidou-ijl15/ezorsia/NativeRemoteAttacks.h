// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <utility>
#include <vector>

namespace MapleControl {
struct Observation;
}

namespace BeiDouBridge {
namespace NativeRemoteAttacks {

// BeiDou 1.12 PacketCreator.addAttackBody, starting at the decoded opcode.
// A broadcast describes the attack display, not damage applied to monster HP.
enum class Kind : std::uint16_t { Unknown = 0, Melee = 0xBA, Ranged = 0xBB, Magic = 0xBC };
constexpr std::uint32_t MesoExplosion = 4211006;

struct Target {
    std::uint32_t object = 0;
    std::vector<std::uint32_t> hits;
};

struct Attack {
    Kind kind = Kind::Unknown;
    std::uint32_t character = 0;
    bool parsed = false;
    std::uint8_t level = 0, display = 0, direction = 0, stance = 0, speed = 0;
    std::uint32_t skill = 0, projectile = 0, charge = 0;
    bool hasCharge = false;
    std::vector<Target> targets;
    std::uint32_t diagnosticWireSize = 0, diagnosticDataLength = 0;
    std::vector<unsigned char> diagnosticPrefix;
};

inline Attack Parse(const unsigned char* data, std::size_t size) {
    Attack attack;
    if (size < 2 || data[1] != 0 || data[0] < 0xBA || data[0] > 0xBC) return attack;
    attack.kind = static_cast<Kind>(data[0]);
    size -= 2;
    data += 2;
    if (size < 4) return attack;

    bool complete = true;
    const auto read = [&](unsigned width) -> std::uint32_t {
        if (width > size) {
            complete = false;
            return 0;
        }
        std::uint32_t value = 0;
        for (unsigned i = 0; i < width; ++i) value |= std::uint32_t(*data++) << (8 * i);
        size -= width;
        return value;
    };
    attack.character = read(4);
    if (attack.character == 0 || attack.character > 0x7fffffff) {
        attack.character = 0;
        return attack;
    }
    const auto counts = read(1);
    if (read(1) != 0x5B) return attack;
    attack.level = static_cast<std::uint8_t>(read(1));
    if (attack.level != 0) {
        attack.skill = read(4);
        if (attack.skill == 0 || attack.skill > 0x7fffffff) return attack;
    }
    attack.display = static_cast<std::uint8_t>(read(1));
    attack.direction = static_cast<std::uint8_t>(read(1));
    attack.stance = static_cast<std::uint8_t>(read(1));
    attack.speed = static_cast<std::uint8_t>(read(1));
    if (read(1) != 0x0A) return attack;
    attack.projectile = read(4);
    const auto targetCount = counts >> 4;
    for (unsigned i = 0; i < targetCount; ++i) {
        Target target;
        target.object = read(4);
        if (!target.object || read(1) != 0) return attack;
        const auto hitCount = attack.skill == MesoExplosion ? read(1) : counts & 15;
        if (!complete || hitCount > size / 4) return attack;
        for (unsigned j = 0; j < hitCount; ++j) target.hits.push_back(read(4));
        attack.targets.push_back(std::move(target));
    }
    if (attack.kind == Kind::Ranged && read(4) != 0) return attack;
    if (attack.kind == Kind::Magic && size == 4) {
        switch (attack.skill) {
        case 2121001:
        case 2221001:
        case 2321001:
        case 22121000:
        case 22151001:
            attack.hasCharge = true;
            attack.charge = read(4);
            if (attack.charge == 0xffffffff) return attack; // Server omits the -1 sentinel.
            break;
        }
    }
    attack.parsed = complete && size == 0;
    return attack;
}

struct Entry {
    std::uint64_t sequence;
    std::uint64_t observedAtMs;
    Attack attack;
};

class Window {
public:
    static constexpr std::size_t Capacity = 128;

    void Bind(std::uint64_t scene) {
        if (scene != generation) entries.clear();
        generation = scene;
    }

    bool Ready() const { return generation != 0; }

    void Record(Attack attack, std::uint64_t observedAtMs) {
        if (!Ready() || attack.kind == Kind::Unknown) return;
        if (entries.size() == Capacity) entries.pop_front();
        entries.push_back({++sequence, observedAtMs, std::move(attack)});
    }

    std::uint64_t Last() const { return sequence; }

    std::uint64_t First() const { return entries.empty() ? sequence + 1 : entries.front().sequence; }

    const std::deque<Entry>& Entries() const { return entries; }

private:
    std::deque<Entry> entries;
    std::uint64_t generation = 0;
    std::uint64_t sequence = 0;
};

// Windows bridge integration; no network or input is issued by either hook.
void OnPacket(const unsigned char* data, std::size_t size, std::uint16_t declaredLength);
bool ReceiveHookInstalled();
MapleControl::Observation Observe(std::uint64_t after);

} // namespace NativeRemoteAttacks
} // namespace BeiDouBridge
