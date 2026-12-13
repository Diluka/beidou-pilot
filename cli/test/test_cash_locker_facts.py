"""Exercise cash locker snapshots and deltas independently of the game and the native bridge."""

from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CashLockerFacts(unittest.TestCase):
    def test_locker_history(self):
        harness = r"""
#include "CashLockerFacts.h"
#include <cassert>

using BeiDouBridge::CashLockerFacts::State;
using Bytes = std::vector<unsigned char>;
constexpr std::uint64_t expiry = 150842304000000000ULL;
constexpr std::uint64_t serial = 0x1234567887654321ULL;
constexpr unsigned pet = 5000004, gear = 1812000, stack = 5240000;

// Write fields in BeiDou-Server 00422c2e PacketCreator order, without using the reader's offsets.
void put(Bytes& out, std::uint64_t value, int width) {
    while (width--) {
        out.push_back(static_cast<unsigned char>(value));
        value >>= 8;
    }
}

void row(Bytes& out, std::uint64_t instance, unsigned id, unsigned sn, unsigned quantity) {
    put(out, instance, 8);
    put(out, 123, 4); put(out, 0, 4);
    put(out, id, 4); put(out, sn, 4); put(out, quantity, 2);
    out.insert(out.end(), 13, 0x41);
    put(out, expiry, 8); put(out, 0, 8);
}

Bytes list(unsigned count) {
    Bytes out{0x45, 1, 0x4B};
    put(out, count, 2);
    for (unsigned i = 0; i < count; ++i) row(out, serial + i, pet, 0, 1);
    put(out, 4, 2); put(out, 3, 2);
    return out;
}

Bytes take(unsigned id, std::uint64_t instance, unsigned type) {
    Bytes out{0x45, 1, 0x68};
    put(out, 2, 2); put(out, type, 1); put(out, id, 4); put(out, 1, 1);
    put(out, instance, 8); put(out, expiry, 8);
    if (type == 3) {
        out.insert(out.end(), 13, 0x42);
        put(out, 3, 1); put(out, 32, 2); put(out, 97, 1);
        put(out, expiry, 8); put(out, 15, 2); put(out, 0, 2);
        put(out, 18000, 4); put(out, 0, 2);
    } else {
        if (type == 1) out.insert(out.end(), 32, 0);
        else put(out, 100, 2);
        put(out, 2, 2); put(out, 0x4242, 2); put(out, 0, 2);
        if (type == 1) {
            out.insert(out.end(), 10, 0x40);
            put(out, 94354848000000000ULL, 8); put(out, 0xFFFFFFFF, 4);
        }
    }
    return out;
}

int main() {
    State state{};
    auto see = [&](const Bytes& event) { state.Observe(event.data(), event.size()); };
    const Bytes gifts{0x45, 1, 0x4D, 0, 0};
    auto enter = [&](unsigned count) {
        see(list(count)); assert(!state.complete && !state.destination);
        see(gifts); assert(state.complete && state.items.size() == count);
    };
    Bytes buy{0x45, 1, 0x57}; row(buy, 77, pet, 50100001, 1);
    assert(!state.complete);
    see(buy); see(gifts); assert(!state.complete);
    enter(0);
    Bytes wishes{0x45, 1, 0x4F}; wishes.insert(wishes.end(), 40, 0);
    see(wishes); see({0x44, 1, 0x4B, 0x57});
    assert(state.complete && state.items.empty());

    enter(2);
    assert(state.items[0].serial == serial && state.items[0].sn == 0);
    see(buy);
    assert(state.complete && state.items.size() == 3 && state.items[2].sn == 50100001);
    assert(state.items[2].id == pet && state.items[2].serial == 77 && state.items[2].quantity == 1);
    see(take(pet, serial + 1, 3));
    assert(state.complete && state.items.size() == 2 && state.items[0].serial == serial && state.items[1].serial == 77);
    see(take(pet, serial, 3)); see(take(pet, 77, 3));
    assert(state.complete && state.items.empty());
    assert(state.destination == 2 && state.lastWithdrawal.serial == 77 && state.lastWithdrawal.sn == 50100001);
    Bytes deposit{0x45, 1, 0x6A}; row(deposit, 34, stack, 0, 100);
    Bytes equip{0x45, 1, 0x57}; row(equip, 35, gear, 51100001, 1);
    see(deposit); see(equip);
    assert(state.complete && state.items.size() == 2 && state.items[0].quantity == 100);
    assert(state.lastWithdrawal.serial == 77);
    see(take(gear, 35, 1));
    assert(state.destination == 2 && state.lastWithdrawal.id == gear && state.lastWithdrawal.serial == 35);
    see(take(stack, 34, 2));
    assert(state.complete && state.items.empty());

    // Truncated/revised messages must not leave either a partial list or a stale complete snapshot.
    const auto baseline = list(1);
    for (auto event : {baseline, gifts, wishes, buy, take(pet, serial, 3), take(gear, 35, 1), take(stack, 34, 2)}) {
        auto invalid = [&](std::size_t size) {
            enter(1); see(deposit); see(equip);
            if (event[2] == 0x4D) see(baseline);
            state.Observe(event.data(), size);
            assert(!state.complete && state.items.empty() && !state.destination);
            see(gifts); assert(!state.complete);
        };
        for (std::size_t n = 0; n < event.size(); ++n) invalid(n);
        event.push_back(1); invalid(event.size());
    }
    enter(0); state.Observe(nullptr, 10); assert(!state.complete);
    Bytes gift{0x45, 1, 0x4D, 1, 0};
    put(gift, serial, 8); put(gift, pet, 4); gift.insert(gift.end(), 13 + 73, 0);
    see(list(0)); see(gift); see(wishes); assert(!state.complete);
    for (Bytes bad : {Bytes{0x45, 1, 0x89}, Bytes{0x45, 1, 0xFE}, Bytes{0x4D, 1, 0xE5},
                      take(pet, serial + 1, 3), take(pet + 1, serial, 3), take(pet, serial, 2)}) {
        enter(1); see(bad); see(buy); assert(!state.complete && state.items.empty());
    }
    enter(0); see(buy); see(buy); assert(!state.complete);
    Bytes noSN{0x45, 1, 0x57}; row(noSN, 12, pet, 0, 1);
    enter(0); see(noSN); assert(!state.complete);
    auto mismatch = take(stack, 34, 2); mismatch[27] = 99;
    enter(0); see(deposit); see(mismatch); assert(!state.complete);
    auto changed = take(pet, serial, 3); changed.back() = 1;
    enter(1); see(changed); assert(!state.complete);
    for (auto index : {17, 30, 59}) { // Reserved fields or an impossible pet quantity.
        auto bad = baseline; bad[index] = 1;
        see(bad); see(gifts); assert(!state.complete);
    }
    enter(999); see(buy); assert(!state.complete);
    for (unsigned count : {1000, 1001}) {
        see(list(count)); see(gifts); assert(!state.complete && state.items.empty());
    }
    enter(0); state = {}; see(gifts); assert(!state.complete);
}
"""
        with tempfile.TemporaryDirectory() as directory:
            cpp = Path(directory) / "locker.cpp"
            binary = Path(directory) / "locker"
            cpp.write_text(harness, encoding="utf-8")
            include = ROOT / "beidou-ijl15/ezorsia"
            subprocess.run(["c++", "-std=c++17", "-I", str(include), str(cpp), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
