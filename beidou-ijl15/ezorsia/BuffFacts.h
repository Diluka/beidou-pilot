// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace BeiDouBridge {
namespace NativeBuffs {

struct BuffStatDef {
    const char* name;
    const char* label;
    std::uint64_t value;
    bool second;
};

// BuffStat declaration order from the server's BuffStat.java; duplicate mask
// values are read once because the packet cannot distinguish them.
constexpr BuffStatDef kBuffStats[] = {
    {"MORPH", "变身", 0x0000000000000002ULL, true},
    {"RECOVERY", "恢复", 0x0000000000000004ULL, true},
    {"MAPLE_WARRIOR", "冒险岛勇士", 0x0000000000000008ULL, true},
    {"STANCE", "稳如泰山", 0x0000000000000010ULL, true},
    {"SHARP_EYES", "鹰眼", 0x0000000000000020ULL, true},
    {"MANA_REFLECTION", "魔力反射", 0x0000000000000040ULL, true},
    {"SHADOW_CLAW", "SHADOW_CLAW", 0x0000000000000100ULL, true},
    {"INFINITY", "无限", 0x0000000000000200ULL, true},
    {"HOLY_SHIELD", "神圣护盾", 0x0000000000000400ULL, true},
    {"HAMSTRING", "断筋", 0x0000000000000800ULL, true},
    {"BLIND", "致盲", 0x0000000000001000ULL, true},
    {"CONCENTRATE", "集中", 0x0000000000002000ULL, true},
    {"PUPPET", "替身", 0x0000000000004000ULL, true},
    {"ECHO_OF_HERO", "英雄回声", 0x0000000000008000ULL, true},
    {"MESO_UP_BY_ITEM", "金币术", 0x0000000000010000ULL, true},
    {"GHOST_MORPH", "GHOST_MORPH", 0x0000000000020000ULL, true},
    {"AURA", "灵气", 0x0000000000040000ULL, true},
    {"CONFUSE", "CONFUSE", 0x0000000000080000ULL, true},
    {"COUPON_EXP1", "经验加成", 0x0000000000100000ULL, true},
    {"EXP_BUFF", "经验加成", 0x0000000040000000ULL, true},
    {"COUPON_EXP2", "经验加成", 0x0000000000200000ULL, true},
    {"COUPON_EXP3", "经验加成", 0x0000000000400000ULL, true},
    {"COUPON_DRP1", "掉落率", 0x0000000000800000ULL, true},
    {"COUPON_DRP2", "掉落率", 0x0000000001000000ULL, true},
    {"ITEM_UP_BY_ITEM", "道具掉落", 0x0000000000100000ULL, true},
    {"RESPECT_PIMMUNE", "RESPECT_PIMMUNE", 0x0000000000200000ULL, true},
    {"RESPECT_MIMMUNE", "RESPECT_MIMMUNE", 0x0000000000400000ULL, true},
    {"DEFENSE_ATT", "防御攻击", 0x0000000000800000ULL, true},
    {"DEFENSE_STATE", "防御状态", 0x0000000001000000ULL, true},
    {"HPREC", "HP恢复", 0x0000000002000000ULL, true},
    {"MPREC", "MP恢复", 0x0000000004000000ULL, true},
    {"BERSERK_FURY", "狂暴", 0x0000000008000000ULL, true},
    {"DIVINE_BODY", "神圣之躯", 0x0000000010000000ULL, true},
    {"SPARK", "火花", 0x0000000020000000ULL, true},
    {"MAP_CHAIR", "椅子", 0x0000000040000000ULL, true},
    {"FINALATTACK", "终极攻击", 0x0000000080000000ULL, true},
    {"WATK", "攻击力", 0x0000000100000000ULL, true},
    {"WDEF", "防御力", 0x0000000200000000ULL, true},
    {"MATK", "魔攻", 0x0000000400000000ULL, true},
    {"MDEF", "魔防", 0x0000000800000000ULL, true},
    {"ACC", "命中", 0x0000001000000000ULL, true},
    {"AVOID", "回避", 0x0000002000000000ULL, true},
    {"HANDS", "命中", 0x0000004000000000ULL, true},
    {"SPEED", "移动速度", 0x0000008000000000ULL, true},
    {"JUMP", "跳跃", 0x0000010000000000ULL, true},
    {"MAGIC_GUARD", "魔法盾", 0x0000020000000000ULL, true},
    {"DARKSIGHT", "暗器", 0x0000040000000000ULL, true},
    {"BOOSTER", "加速", 0x0000080000000000ULL, true},
    {"POWERGUARD", "稳如泰山", 0x0000100000000000ULL, true},
    {"HYPERBODYHP", "力量激发", 0x0000200000000000ULL, true},
    {"HYPERBODYMP", "魔力激发", 0x0000400000000000ULL, true},
    {"INVINCIBLE", "无敌", 0x0000800000000000ULL, true},
    {"SOULARROW", "灵魂之箭", 0x0001000000000000ULL, true},
    {"STUN", "STUN", 0x0002000000000000ULL, true},
    {"POISON", "POISON", 0x0004000000000000ULL, true},
    {"SEAL", "SEAL", 0x0008000000000000ULL, true},
    {"DARKNESS", "DARKNESS", 0x0010000000000000ULL, true},
    {"COMBO", "连击", 0x0020000000000000ULL, true},
    {"SUMMON", "SUMMON", 0x0020000000000000ULL, true},
    {"WK_CHARGE", "属性攻击", 0x0040000000000000ULL, true},
    {"DRAGONBLOOD", "龙之血", 0x0080000000000000ULL, true},
    {"HOLY_SYMBOL", "神圣祈祷", 0x0100000000000000ULL, true},
    {"MESOUP", "金钱提升", 0x0200000000000000ULL, true},
    {"SHADOWPARTNER", "影子伙伴", 0x0400000000000000ULL, true},
    {"PICKPOCKET", "扒窃", 0x0800000000000000ULL, true},
    {"MESOGUARD", "金钱护盾", 0x1000000000000000ULL, true},
    {"EXP_INCREASE", "经验增加", 0x2000000000000000ULL, true},
    {"WEAKEN", "虚弱", 0x4000000000000000ULL, true},
    {"MAP_PROTECTION", "地图保护", 0x8000000000000000ULL, true},
    {"SLOW", "减速", 0x0000000200000000ULL, false},
    {"ELEMENTAL_RESET", "元素重置", 0x0000000200000000ULL, false},
    {"MAGIC_SHIELD", "魔法盾", 0x0000000400000000ULL, false},
    {"MAGIC_RESISTANCE", "魔法抵抗", 0x0000000800000000ULL, false},
    {"WIND_WALK", "疾风步", 0x0000000400000000ULL, false},
    {"ARAN_COMBO", "连击", 0x0000001000000000ULL, false},
    {"COMBO_DRAIN", "连击吸血", 0x0000002000000000ULL, false},
    {"COMBO_BARRIER", "连击屏障", 0x0000004000000000ULL, false},
    {"BODY_PRESSURE", "身体压制", 0x0000008000000000ULL, false},
    {"SMART_KNOCKBACK", "击退", 0x0000010000000000ULL, false},
    {"BERSERK", "狂暴", 0x0000020000000000ULL, false},
    {"ENERGY_CHARGE", "能量充能", 0x0004000000000000ULL, false},
    {"DASH2", "冲刺", 0x0008000000000000ULL, false},
    {"DASH", "冲刺", 0x0010000000000000ULL, false},
    {"MONSTER_RIDING", "骑乘", 0x0020000000000000ULL, false},
    {"SPEED_INFUSION", "加速", 0x0040000000000000ULL, false},
    {"HOMING_BEACON", "追踪", 0x0080000000000000ULL, false},
};

constexpr unsigned short kGiveBuffOpcode = 0x0020;
constexpr unsigned short kCancelBuffOpcode = 0x0021;

struct BuffEntry {
    std::string name;
    std::string label;
    std::int32_t buffId = 0;
    std::uint32_t durationMs = 0;
    std::uint64_t startedAt = 0;
    int value = 0;
    bool disease = false;
};

// Disease.java uses the second mask, including bits shared with PUPPET and MAP_PROTECTION.
constexpr BuffStatDef kDiseases[] = {
    {"SLOW", "减速", 1ULL, true},
    {"SEDUCE", "诱惑", 1ULL << 7, true},
    {"ZOMBIFY", "活死人", 1ULL << 14, true},
    {"CONFUSE", "混乱", 1ULL << 19, true},
    {"STUN", "眩晕", 1ULL << 49, true},
    {"POISON", "中毒", 1ULL << 50, true},
    {"SEAL", "封印", 1ULL << 51, true},
    {"DARKNESS", "黑暗", 1ULL << 52, true},
    {"WEAKEN", "虚弱", 1ULL << 62, true},
    {"CURSE", "诅咒", 1ULL << 63, true},
};

// PacketCreator writes little-endian words. Validate all mask bits and the entire
// layout before touching the cache: a truncated multi-stat packet is not an update.
inline void Observe(std::vector<BuffEntry>& cache, const unsigned char* data, std::size_t size, std::uint64_t now) {
    if (size < 19 || data[1] != 0 || (data[0] != kGiveBuffOpcode && data[0] != kCancelBuffOpcode)) return;
    const bool cancel = data[0] == kCancelBuffOpcode;
    if (cancel && (size != 19 || data[18] > 1)) return;
    const bool disease =
        cancel ? data[18] == 0
               : size == 33 && data[28] == 0 && data[29] == 0 && data[30] == 0x84 && data[31] == 3 && data[32] == 1;
    const auto* definitions = disease ? kDiseases : kBuffStats;
    const auto count = disease ? sizeof(kDiseases) / sizeof(kDiseases[0]) : sizeof(kBuffStats) / sizeof(kBuffStats[0]);
    std::uint64_t masks[2];
    std::memcpy(masks, data + 2, sizeof(masks));
    // MONSTER_RIDING and HOMING_BEACON add three trailing bytes to a regular GIVE.
    const bool special = (masks[0] & ((1ULL << 53) | (1ULL << 55))) != 0;
    const BuffStatDef* selected[128];
    std::size_t n = 0;
    for (std::size_t i = 0; i < count; ++i) {
        const auto& def = definitions[i];
        auto& mask = masks[def.second];
        if (!(mask & def.value)) continue;
        mask &= ~def.value;
        selected[n++] = &def;
    }
    if (masks[0] || masks[1] || !n) return;
    if (!cancel && size != 18 + n * 10 + (disease ? 5 : special ? 12 : 9)) return;
    for (std::size_t i = 0; i < n; ++i) {
        const auto& def = *selected[i];
        auto it = cache.begin();
        while (it != cache.end() && (it->name != def.name || it->disease != disease)) ++it;
        if (cancel) {
            if (it != cache.end()) cache.erase(it);
            continue;
        }
        const auto* triple = data + 18 + i * 10;
        std::int16_t value;
        std::int32_t source;
        std::uint32_t duration;
        std::memcpy(&value, triple, 2);
        std::memcpy(&source, triple + 2, 4);
        std::memcpy(&duration, triple + 6, 4);
        // SHARP_EYES packs two independent bytes (x << 8 | y).
        const int strength = def.second && def.value == 0x20 ? static_cast<std::uint16_t>(value) : value;
        BuffEntry entry{def.name, def.label, source, duration, now, strength, disease};
        if (it == cache.end())
            cache.push_back(entry);
        else
            *it = entry;
    }
}

} // namespace NativeBuffs
} // namespace BeiDouBridge
