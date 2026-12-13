// SPDX-License-Identifier: AGPL-3.0-or-later
#include "BuffFacts.h"

#include <cassert>

using namespace BeiDouBridge::NativeBuffs;
using Packet = std::vector<unsigned char>;

static void append(Packet& p, std::uint64_t value, int bytes) {
    for (int i = 0; i < bytes; ++i) {
        p.push_back(static_cast<unsigned char>(value));
        value >>= 8;
    }
}

static Packet give(std::uint64_t first, std::uint64_t second, int source, std::initializer_list<int> values,
                   bool disease = false) {
    Packet p{0x20, 0};
    append(p, first, 8);
    append(p, second, 8);
    for (int value : values) {
        append(p, value, 2);
        append(p, source, 4);
        append(p, 200000, 4);
    }
    if (disease) {
        p.insert(p.end(), {0, 0, 0x84, 3, 1});
    } else {
        append(p, 0, 5);
        append(p, *values.begin(), 4);
    }
    return p;
}

static Packet cancel(std::uint64_t second, bool disease) {
    Packet p{0x21, 0};
    append(p, 0, 8);
    append(p, second, 8);
    p.push_back(disease ? 0 : 1);
    return p;
}

int main() {
    std::vector<BuffEntry> cache;
    const auto apply = [&](const Packet& p) { Observe(cache, p.data(), p.size(), 99); };
    const auto bless = give(0, 0x3a00000000ULL, 2301004, {20, 19, 18, 17});
    for (std::size_t size = 0; size < bless.size(); ++size) {
        Observe(cache, bless.data(), size, 99);
        assert(cache.empty());
    }
    apply(bless);
    assert(cache.size() == 4 && cache[0].name == "WDEF" && cache[0].value == 20);
    assert(cache[1].name == "MDEF" && cache[1].value == 19);
    assert(cache[2].name == "ACC" && cache[2].value == 18);
    assert(cache[3].name == "AVOID" && cache[3].value == 17);
    assert(cache[3].buffId == 2301004 && cache[3].durationMs == 200000 && cache[3].startedAt == 99);
    apply(give(0, 1ULL << 33, 2001003, {40}));
    assert(cache.size() == 4 && cache[0].value == 40 && cache[0].buffId == 2001003);
    apply(cancel(1ULL << 33, false));
    assert(cache.size() == 3 && cache.front().name == "MDEF");
    apply(give(0, 1ULL << 41, 2001002, {80}));
    assert(cache.back().name == "MAGIC_GUARD");
    apply(give(0, 1ULL << 56, 2311003, {50}));
    assert(cache.back().name == "HOLY_SYMBOL");
    apply(give(0, 1ULL << 43, -2020001, {-2}));
    assert(cache.back().value == -2 && cache.back().buffId == -2020001);
    apply(give(0, 32, 3121002, {0x8028}));
    assert(cache.back().name == "SHARP_EYES" && cache.back().value == 0x8028);

    cache.clear();
    apply(give(1ULL << 41, 1ULL << 41, 1, {80, 3}));
    assert(cache.size() == 2 && cache[0].name == "MAGIC_GUARD" && cache[1].name == "BERSERK");
    cache.clear();
    apply(give(0, 1ULL << 63, -2020001, {1}));
    apply(give(0, 1ULL << 63, 0x1007c, {1}, true));
    assert(cache.size() == 2 && cache[1].name == "CURSE" && cache[1].disease && cache[1].buffId == 0x1007c);
    apply(cancel(1ULL << 63, true));
    assert(cache.size() == 1 && cache[0].name == "MAP_PROTECTION" && !cache[0].disease);
    apply(give(0, 1ULL << 14, 0x10085, {1}, true));
    assert(cache.back().name == "ZOMBIFY" && cache.back().disease);
    apply(give(0, 1, 0x1007e, {-10}, true));
    assert(cache.back().name == "SLOW" && cache.back().disease);
    apply(give(0, 1ULL << 51, 0x10078, {1}, true));
    assert(cache.back().name == "SEAL" && cache.back().disease);
    apply(cancel(1ULL << 51, false));
    assert(cache.back().name == "SEAL" && cache.back().disease);
    apply(cancel(1ULL << 51, true));
    assert(cache.back().name == "SLOW");
    apply(give(1ULL << 33, 0, 22141003, {1}));
    assert(cache.back().name == "SLOW" && !cache.back().disease);
    apply(cancel(1, true));
    assert(cache.size() == 3 && cache.back().name == "SLOW" && !cache.back().disease);
}
