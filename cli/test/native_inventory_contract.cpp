// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"

#include <cassert>
#include <cstring>
#include <map>

namespace {
using Address = std::uint32_t;
constexpr Address context = 0x100000, character = 0x200000, consume = 0x300000, item = 0x400000;
constexpr Address contextPointer = 0x00BE7918, characterPointer = context + 0x20B8, consumePointer = character + 0x44F;
std::map<Address, Address> memory;
Address changeOnReread = 0;
unsigned reads = 0;

MapleControl::Value Observe(Address changed = 0) {
    changeOnReread = changed;
    reads = 0;
    return NativeObservation::Inventory();
}
}

namespace NativeObservation {
// Only the external memory and unrelated instance references are fixtures.
void Copy(std::uintptr_t address, void* output, std::size_t size) {
    assert(size == sizeof(Address));
    auto value = memory.at(address);
    if (address == changeOnReread && ++reads > 1) ++value;
    std::memcpy(output, &value, size);
}

std::vector<unsigned char> Bytes(std::uintptr_t address, std::size_t size) {
    std::vector<unsigned char> bytes(size);
    for (std::size_t offset = 0; offset < size; offset += sizeof(Address))
        Copy(address + offset, bytes.data() + offset, sizeof(Address));
    return bytes;
}

std::uint32_t SecureValue(std::uintptr_t address) {
    return Read<Address>(address);
}

Value InventoryCashBody(std::uint32_t, std::uint32_t) {
    return {};
}

std::string DropReference(const MapleControl::Item&) {
    return {};
}

const std::string& EquipmentDataRoot() {
    throw ReadError("Unexpected equipment lookup");
}

EquipmentRequirements StaticEquipmentRequirements(const std::string&, std::uint32_t) {
    return {};
}

std::string EquipmentReference(std::uintptr_t, std::uint32_t, std::uint32_t, std::int32_t, const std::string&) {
    return {};
}
}

int main() {
    memory[contextPointer] = context;
    memory[characterPointer] = character;
    for (int slot = 1; slot <= 51; ++slot) memory[character + 0xEB + slot * 8] = 0;
    for (int type = 1; type <= 5; ++type) {
        const Address array = consume + (type - 2) * 0x100;
        memory[character + 0x447 + type * 4] = array;
        memory[array - 4] = 3;
        for (int offset = 0; offset < 24; offset += 4) memory[array + offset] = 0;
    }
    memory[consume + 12] = item;
    memory[item] = 0x00AF3204;
    memory[item + 12] = 2000000;
    auto stable = Observe();
    assert(stable["items"].Elements().size() == 1 && stable["checksums_valid"].Boolean());
    assert(stable["capacities"].Members().size() == 5 && stable["capacities"]["2"].Number() == 2);
    const auto otherTabs = R"({"1":2,"3":2,"4":2,"5":2})";
    for (const auto address : {consumePointer, consume - 4, consume + 20}) {
        auto torn = Observe(address);
        assert(torn["items"].Elements().empty() && torn["capacities"].Dump() == otherTabs);
        assert(torn["checksums_valid"].Boolean() && !torn["unavailable"].Elements().empty());
    }
    auto replaced = Observe(consume + 12);
    assert(!replaced["checksums_valid"].Boolean() && replaced["capacities"].Dump() == otherTabs);
    for (const auto address : {contextPointer, characterPointer}) {
        auto switched = Observe(address);
        assert(!switched["checksums_valid"].Boolean() && switched["capacities"].Members().empty());
        assert(switched["items"].Elements().empty() && switched["equipped"].Elements().empty());
    }
    memory[consume + 20] = item + 0x100;
    memory[item + 0x100] = 0xDEAD;
    auto partial = Observe();
    assert(partial["items"].Elements().size() == 1 && partial["capacities"].Dump() == otherTabs);
    memory[consume + 20] = 0;
    memory[consume + 12] = 0;
    auto empty = Observe();
    assert(empty["items"].Elements().empty() && empty["capacities"]["2"].Number() == 2);
}
