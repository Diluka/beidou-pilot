"""用独立的离线夹具核对本角色现金栏宠物快照和增量读数。"""

from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PetInventoryFacts(unittest.TestCase):
    def test_snapshot_and_slot_updates(self):
        harness = r"""
#include "PetInventoryFacts.h"
#include <cassert>
#include <vector>
using BeiDouBridge::PetInventoryFacts::State;
using Bytes = std::vector<unsigned char>;

// Synthetic fixtures following BeiDou-Server 00422c2e PacketCreator, not client captures.
void le(Bytes& b, std::uint64_t n, int width) {
    for (int i = 0; i < width; ++i) {
        b.push_back(static_cast<unsigned char>(n));
        n >>= 8;
    }
}
void item(Bytes& b, int kind, int id, bool cash, std::uint64_t serial) {
    le(b, kind, 1); le(b, id, 4); le(b, cash, 1);
    if (cash) le(b, serial, 8);
    le(b, 133445566778899000ULL, 8);
}
void pet(Bytes& b, std::uint64_t serial, int fullness) {
    item(b, 3, 5000003, true, serial);
    for (int i = 0; i < 13; ++i) le(b, 'a' + i, 1);
    le(b, 11, 1); le(b, 512, 2); le(b, fullness, 1);
    le(b, 133445566778899000ULL, 8); le(b, 123, 2); le(b, 0, 2);
    le(b, 18000, 4); le(b, 0, 2);
}
void owner(Bytes& b) {
    le(b, 3, 2); le(b, 0x616263, 3); le(b, 4, 2);
}
void equip(Bytes& b, int slot, int id, bool cash) {
    le(b, slot, 2); item(b, 1, id, cash, 222);
    le(b, 7, 1); le(b, 1, 1);
    for (int i = 0; i < 15; ++i) le(b, i, 2);
    owner(b);
    if (cash) {
        for (int i = 0; i < 10; ++i) le(b, 0x40, 1);
    } else {
        le(b, 0, 1); le(b, 1, 1); le(b, 333, 4); le(b, 0, 4); le(b, 0, 8);
    }
    le(b, 94354848000000000ULL, 8); le(b, 0xffffffff, 4);
}
void stack(Bytes& b, int id) {
    item(b, 2, id, id >= 5000000, 444); le(b, 12, 2); owner(b);
    if (id == 2070000 || id == 2330000) { le(b, 2, 4); le(b, 0x34000054, 4); }
}
Bytes snapshot(bool populated = true) {
    Bytes b{24,48,24,24,96,0,0x40,0xe0,0xfd,0x3b,0x37,0x4f,1};
    if (populated) equip(b, 1, 1000001, false);
    le(b, 0, 2);
    if (populated) {
        equip(b, 1, 1000002, true); equip(b, 14, 1802014, true); equip(b, 23, 1812000, true);
    }
    le(b, 0, 2);
    if (populated) equip(b, 14, 1812003, true); // Owned, not worn.
    le(b, 0, 4);
    if (populated) {
        le(b, 7, 1); stack(b, 2120000); le(b, 8, 1); stack(b, 2070000); le(b, 9, 1); stack(b, 2330000);
    }
    le(b, 0, 1);
    if (populated) { le(b, 1, 1); stack(b, 3010000); }
    le(b, 0, 1);
    if (populated) { le(b, 1, 1); stack(b, 4000000); }
    le(b, 0, 1);
    if (populated) {
        le(b, 7, 1); pet(b, 0x12345678, 69);
        le(b, 2, 1); stack(b, 5030000);
        le(b, 96, 1); pet(b, 42, 100);
    }
    le(b, 0, 1); // addSkillInfo starts here.
    return b;
}
int main() {
    State state;
    assert(!state.complete && state.pets.empty());
    const std::uint64_t now = 0x100000025ULL;
    auto load = [&](const Bytes& b) { return state.Load(b.data(), b.size(), now); };
    auto update = [&](const Bytes& b) { state.Observe(b.data(), b.size(), now + 5); };
    auto snapshotData = snapshot();
    assert(load(snapshotData));
    assert(state.complete && state.pets.size() == 2 && state.pets.at(7).serial == 0x12345678);
    assert(state.pets.at(7).id == 5000003 && state.pets.at(7).fullness == 69 && state.pets.at(7).at == now);
    assert(state.pets.at(96).serial == 42 && state.pets.at(96).fullness == 100);
    assert(state.worn.size() == 2 && state.worn.at(14) == 1802014 && state.worn.at(23) == 1812000);
    for (std::size_t i = 0; i < snapshotData.size(); ++i) {
        assert(!state.Load(snapshotData.data(), i, now));
        assert(!state.complete && state.pets.empty() && state.worn.empty());
    }
    auto bad = snapshotData; bad[5] ^= 1;
    assert(!load(bad));
    bad = snapshotData; bad[4] = 97;
    assert(!load(bad));
    for (int slot : {7, 97, 8}) {
        bad = snapshotData; bad.pop_back(); le(bad, slot, 1); pet(bad, slot == 8 ? 42 : 45, 65); le(bad, 0, 1);
        assert(!load(bad) && !state.complete && state.pets.empty() && state.worn.empty());
    }
    le(snapshotData, 0x1234, 2); // Skill count belongs to the caller.
    assert(load(snapshotData));
    Bytes refresh{0x1d,0,1,2, 3,5,7,0, 0,5,7,0};
    pet(refresh, 0x12345678, 99);
    update(refresh);
    update({0x1d,0,0,1, 1,2,7,0, 4,0}); // Pet food / potion quantity.
    update({0x1d,0,0,1, 3,2,7,0}); // Last consumable.
    update({0x1d,0,1,1, 2,1,233,255, 1,0, 1}); // Unequip; worn is still the login snapshot.
    update({0x1d,0,1,0});
    update({0x1e,0,1,1, 3,5,7,0});
    assert(state.complete && state.pets.at(7).fullness == 99 && state.pets.at(7).at == now + 5);
    assert(state.pets.at(96).at == now && state.worn.at(23) == 1812000);
    update({0x1d,0,1,1, 2,5,7,0, 96,0});
    assert(!state.complete && state.pets.empty());
    update(refresh);
    assert(!state.complete && state.pets.size() == 1);
    assert(load(snapshotData));
    update({0x1d,0,1,1, 1,5,7,0, 1,0});
    assert(!state.complete && state.pets.size() == 1 && state.pets.count(96));
    assert(load(snapshotData));
    Bytes replacement{0x1d,0,1,1, 0,5,7,0}; stack(replacement, 5030000);
    update(replacement);
    assert(state.complete && state.pets.size() == 1 && state.pets.count(96));
    update({0x1d,0,1,1, 3,5,96,0});
    assert(state.complete && state.pets.empty());
    Bytes mixed{0x1d,0,1,2, 0,2,7,0}; stack(mixed, 2070000);
    le(mixed, 0, 1); le(mixed, 5, 1); le(mixed, 7, 2); pet(mixed, 11, 68);
    update(mixed);
    assert(state.complete && state.pets.at(7).serial == 11 && state.pets.at(7).fullness == 68);
    mixed[3] = 3; // Declared third operation missing: do not publish even a valid prefix.
    update(mixed);
    assert(!state.complete && state.pets.empty() && state.worn.at(23) == 1812000);
    assert(load(snapshot(false)) && state.complete && state.pets.empty() && state.worn.empty());
    for (std::size_t i = 2; i < refresh.size(); ++i) {
        assert(load(snapshotData));
        state.Observe(refresh.data(), i, now);
        assert(!state.complete && state.pets.empty());
    }
    for (int offset : {2,4,9,10,12,15,17,22,50,51,61,63,68}) {
        assert(load(snapshotData));
        bad = refresh; bad[offset] = 255; update(bad);
        assert(!state.complete && state.pets.empty());
    }
    bad = refresh; le(bad, 0, 1); update(bad);
    assert(!state.complete && state.pets.empty());
    for (int serial : {0, 42}) {
        assert(load(snapshotData));
        bad = {0x1d,0,1,1, 0,5,7,0}; pet(bad, serial, 88); update(bad);
        assert(!state.complete && state.pets.empty());
    }
    // An incomplete item is not evidence of zero fullness. An explicit zero is.
    Bytes add{0x1d,0,1,1, 0,5,7,0}; pet(add, 333, 0); update(add);
    assert(!state.complete && state.pets.at(7).fullness == 0 && state.pets.at(7).serial == 333);
}
"""
        with tempfile.TemporaryDirectory() as directory:
            cpp = Path(directory) / "contract.cpp"
            binary = Path(directory) / "contract"
            cpp.write_text(harness, encoding="utf-8")
            include = ROOT / "beidou-ijl15/ezorsia"
            subprocess.run(["c++", "-std=c++17", "-I", str(include), str(cpp), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], cwd=directory, check=True)
