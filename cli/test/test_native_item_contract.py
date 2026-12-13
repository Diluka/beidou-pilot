"""Exercise the production native-item boundary with an isolated native context."""

from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class NativeItemContract(unittest.TestCase):
    def test_consumable_inventory_selection(self):
        source = (ROOT / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text(encoding="utf-8-sig")
        start = source.index("bool RequestNativeItem(")
        end = source.index("\n}\n", start) + 2
        harness = (
            r"""
#include <cassert>
#include <cstdint>
#include <string>
#include <vector>
#include "NativeItemUse.h"
namespace MapleControl { enum class ActionKind { UseItem, ReturnScroll, Jump }; }
bool petReady = false;
bool PetFoodAvailable(unsigned id, std::string& error) {
    assert(id == 7);
    if (!petReady) error = "active_pet_unavailable";
    return petReady;
}
struct InventoryItem { int inventoryType, slot; unsigned itemId; bool quantityKnown; int quantity; };
struct State { bool inventoryKnown = true; std::vector<InventoryItem> inventory; struct { unsigned id = 7; } character; unsigned sceneGeneration = 1; };
State state; State* currentState = &state;
bool ReadAt(unsigned, std::uint32_t& value) { value = 42; return true; }
"""
            + source[start:end]
            + r"""
int main() {
    using MapleControl::ActionKind;
    BeiDouBridge::NativeItemUse target; std::string error;
    auto check = [&](unsigned id, bool expected, const char* reason, int slot, ActionKind kind = ActionKind::UseItem) {
        error.clear(); target.Reset();
        assert(RequestNativeItem(kind, id, target, error) == expected);
        assert(error == reason);
        assert(target.Pending() == expected);
        int selected = 0;
        target.Consume(7, 1, 42, [&](const auto& item) { selected = item.slot; assert(item.itemId == id); });
        assert(selected == slot);
    };
    state.inventory = {{2, 3, 2000000, true, 1}, {2, 4, 2010007, true, 1},
                       {2, 8, 2030004, true, 1}, {3, 5, 3000000, true, 1}};
    check(2000000, true, "", 3);
    check(2010007, true, "", 4);
    check(2030004, true, "", 8);
    state.inventory.push_back({2, 9, 2030000, true, 11});
    check(2030000, true, "", 9, ActionKind::ReturnScroll);
    check(2030004, true, "", 8, ActionKind::ReturnScroll);
    state.inventory.push_back({2, 11, 2120000, true, 1});
    check(2120000, false, "active_pet_unavailable", 0);
    petReady = true;
    check(2120000, true, "", 11);
    assert(!RequestNativeItem(ActionKind::ReturnScroll, 2030001, target, error));
    assert(error == "unsupported: verified return scroll required");
    check(3000000, false, "item_not_in_inventory", 0);
    state.inventory = {{2, 0, 2010000, true, 1}, {2, -1, 2010000, true, 1},
                       {2, 2, 2010000, true, 0}, {2, 3, 2010000, true, -1}};
    check(2010000, false, "item_not_in_inventory", 0);
    state.inventory.push_back({2, 6, 2010000, false, 0});
    check(2010000, false, "inventory_unavailable", 0);
    state.inventory.push_back({2, 7, 2010000, true, 2});
    check(2010000, true, "", 7);
    state.inventoryKnown = false;
    check(2010000, false, "inventory_unavailable", 0);
    error.clear();
    assert(!RequestNativeItem(ActionKind::ReturnScroll, 2010000, target, error));
    assert(error == "unsupported: verified return scroll required");
}
"""
        )
        with tempfile.TemporaryDirectory() as directory:
            cpp = Path(directory) / "contract.cpp"
            binary = Path(directory) / "contract"
            cpp.write_text(harness, encoding="utf-8")
            subprocess.run(
                ["c++", "-std=c++17", f"-I{ROOT / 'beidou-ijl15/ezorsia'}", str(cpp), "-o", str(binary)], check=True
            )
            subprocess.run([str(binary)], check=True)
