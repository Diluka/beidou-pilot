"""同一角色的登录、换图、召唤、商城与跨次登录隔离；不需要游戏或资源。"""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PetEventsTest(unittest.TestCase):
    def test_character_binding_initial_potions_and_shop_lifetime(self):
        harness = r"""
#include "NativePetFacts.h"
#include <iostream>
#include <vector>
#include <cassert>
using namespace BeiDouBridge::NativePetFacts;
using Bytes = std::vector<unsigned char>;
static void put(Bytes& bytes, std::size_t start, unsigned long long value, int n) {
    for (int i=0; i<n; ++i) { bytes.at(start+i) = value & 255; value >>= 8; }
}
static void observe(const Bytes& data) { Observe(data.data(), data.size(), 100); }
int main() {
    // getCharInfo: fixed stats, one cash pet, no equipment and no linked name.
    Bytes login(22+9+99+13+8+3+58+1+8);
    login[0]=0x7d; login[6]=1; login[7]=1;
    put(login,22,UINT64_MAX,8); put(login,31,42,4); login[82]=1;
    const auto inv=31+99;
    for (int i=0; i<4; ++i) login[inv+i]=24;
    login[inv+4]=96; put(login,inv+5,94354848000000000ULL,8);
    const auto pet=inv+13+8+3;
    login[pet]=4; login[pet+1]=3; put(login,pet+2,5000003,4);login[pet+6]=1;
    put(login,pet+7,1234,8);login[pet+23+13]=1;login[pet+23+16]=69;put(login,pet+23+29,18000,4);
    observe({0x50,1,0,0,0,0}); assert(Character(42,102).Dump()=="null");
    observe(login); assert(Character(12,103).Dump()=="null"); assert(!HasActivePet(42));
    std::cout << Character(42,105).Dump() << '\n';
    observe({0x50,1,0,0,0,0}); Bytes mp(6);mp[0]=0x51;mp[1]=1;put(mp,2,2000003,4);observe(mp);
    Bytes warp(27);warp[0]=0x7d;observe(warp);
    observe({0xa8,0,43,0,0,0,0,0,0}); // A different character must not change my state.
    std::cout << Character(42,108).Dump() << '\n';
    Bytes update(32);update[0]=0x1f;put(update,3,0x180008,4);put(update,7,1234,8);observe(update);
    assert(HasActivePet(42) && !HasActivePet(12));
    std::cout << Character(42,111).Dump() << '\n';
    observe({0xa8,0,42,0,0,0,0,0,1});
    assert(!HasActivePet(42));
    std::cout << Character(42,112).Dump() << '\n';
    Bytes shop(login.begin()+20,login.end());shop[0]=0x7f;shop[1]=0;observe(shop);
    assert(Character(42,112).Dump()=="null");
    observe({0x45,1,0x4b,0,0,4,0,3,0});std::cout<<Locker().Dump()<<'\n';
    observe({0x45,1,0x4d,0,0});std::cout<<Locker().Dump()<<'\n';
    observe({0x10,0});assert(Locker().Dump()=="null");
    observe(login);std::cout << Character(42,120).Dump() << '\n';
    observe({0x7d,0,0,0});assert(Character(42,120).Dump()=="null");
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "facts.cpp"
            path.write_text(harness)
            exe = path.with_suffix("")
            bridge = ROOT / "beidou-ijl15/ezorsia"
            runtime = ROOT / "shared/lua-runtime"
            subprocess.run(
                [
                    "c++",
                    "-std=c++17",
                    "-I",
                    bridge,
                    "-I",
                    runtime,
                    path,
                    bridge / "NativePetFacts.cpp",
                    runtime / "Observation.cpp",
                    "-o",
                    exe,
                ],
                check=True,
            )
            initial, sync, active, changing, pending, locker, again = map(
                json.loads, subprocess.check_output([exe]).splitlines()
            )
        self.assertIsNone(initial["login_hp_item"])
        self.assertTrue(initial["inventory_complete"])
        self.assertEqual(
            initial["pets"],
            [{"slot": 4, "item_id": 5000003, "instance": "1234", "active": False, "fullness": 69, "age_ms": 5}],
        )
        self.assertEqual(sync["generation"], initial["generation"])
        self.assertEqual((sync["login_hp_item"], sync["login_mp_item"], sync["active_count"]), (0, 2000003, 0))
        self.assertTrue(active["pets"][0]["active"])
        self.assertIsNone(changing["active_count"])
        self.assertFalse(pending["complete"])
        self.assertTrue(locker["complete"])
        self.assertEqual(locker["character_id"], 42)
        self.assertEqual(locker["items"], [])
        self.assertNotEqual(again["generation"], initial["generation"])
        self.assertIsNone(again["login_mp_item"])
