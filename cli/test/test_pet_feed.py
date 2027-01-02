"""食品只提交一次，库存和原出战实例的饱满度必须分别确认。"""

import ctypes.util
import os
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cli, pet_feed
from beidou_pilot.errors import ClientError


class FeedTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev"))
        self.enterContext(patch.object(pet_feed.time, "sleep"))
        self.enterContext(patch.object(pet_feed.time, "monotonic", side_effect=range(1000)))
        self.idle = self.enterContext(patch.object(pet_feed, "require_input_idle"))
        self.owner = self.enterContext(patch.object(pet_feed, "require_workflow_character"))
        self.bridge = self.enterContext(patch.object(pet_feed, "BridgeClient")).return_value
        self.bridge.snapshot.return_value = {
            "ready": True,
            "character": {"id": 6},
            "instance_id": "i",
            "run_id": "r",
            "scene_generation": 2,
            "map_id": 123,
            "pid": 12,
        }
        self.args = dict(item_id=2120000, slot=10, pet_id=5000003, instance=3, fullness=31, before=198)
        self.food = dict(inventory_type=2, slot=10, item_id=2120000, quantity=198)
        self.cash = dict(inventory_type=5, slot=1, item_id=5000003, quantity=None)
        self.items = [self.food, self.cash]
        self.pet = dict(slot=1, item_id=5000003, instance="3", active=True, fullness=31)
        self.care = dict(character_id=6, generation=3, active_count=1, inventory_complete=True, pets=[self.pet])
        self.backend = Mock()
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = AssertionError("喂食只能提交物品意图")
        self.effect = self.fed
        self.bridge.run_script.side_effect = self.submit

    def read(self, domain, *args):
        data = dict(
            instance_id="i", scene_generation=2, client={"run_id": "r"}, unavailable=[], native_values_valid=True
        )
        if domain == "inventory":
            self.assertEqual(args, ("--type", "2", "--type", "5"))
            return dict(data, items=self.items)
        self.assertEqual(domain, "character")
        return dict(data, character_id=6, pet_care=self.care)

    def fed(self):
        self.food["quantity"] -= 1
        self.pet["fullness"] = 61

    def submit(self, *, code, seconds, timeout):
        self.assertTrue(0 < seconds < timeout)
        self.effect()
        return dict(status="completed", reason="script_returned", script={"return_reason": "submitted"})

    def failed(self, attempted=False):
        with self.assertRaises(ClientError) as raised:
            pet_feed.feed(self.backend, **self.args)
        self.assertEqual(raised.exception.code, "pet_feed_unconfirmed" if attempted else "pet_feed_rejected")
        self.assertEqual(self.bridge.run_script.call_count, int(attempted))

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_public_command_checks_original_food_and_pet(self):
        self.enterContext(patch("beidou_pilot.bridge.BridgeClient", return_value=self.bridge))
        args = cli.parser().parse_args(
            "pet feed 2120000 --slot 10 --pet-id 5000003 --pet-instance 3 --fullness 31 --before 198".split()
        )
        self.assertEqual(
            cli.dispatch(self.backend, args),
            dict(
                status="fed",
                character_id=6,
                pet_id=5000003,
                instance=3,
                before=198,
                after=197,
                fullness_before=31,
                fullness_after=61,
            ),
        )
        self.owner.assert_called_once_with(6)
        self.idle.assert_called_with(self.bridge, "i", "r")
        self.bridge.run_script.assert_called_once()

    def test_only_unique_lowest_before_submission_and_last_piece_in_stack(self):
        self.food["quantity"] = 1
        self.items.extend([dict(self.food, slot=11, quantity=197), dict(self.cash, slot=2)])
        self.care["active_count"] = 2
        self.care["pets"].append(dict(self.pet, instance="4", slot=2, fullness=45))

        def change():
            self.items.remove(self.food)
            self.pet["fullness"] = 61

        self.effect = change
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["after"], 197)
        self.bridge.run_script.assert_called_once()

    def test_use_by_id_cannot_select_a_later_stack(self):
        self.food["quantity"] = 197
        self.items.append(dict(self.food, slot=2, quantity=1))
        self.failed()

    def test_no_input_on_unknown_partition_or_busy_client_or_wrong_owner(self):
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="unknown"):
            self.failed()
        self.idle.side_effect = ClientError("input_busy", "busy")
        self.failed()
        self.idle.side_effect = None
        self.owner.side_effect = ClientError("character_changed", "changed")
        self.failed()

    def test_unknown_or_stale_food_and_pet_rejected_before_submission(self):
        for obj, changes in (
            (self.args, dict(item_id=2000000)),
            (self.food, dict(slot=11)),
            (self.food, dict(quantity=None)),
            (self.food, dict(quantity=199)),
            (self.pet, dict(fullness=32)),
            (self.pet, dict(active=False)),
            (self.pet, dict(instance="4")),
            (self.pet, dict(instance=3)),
            (self.cash, dict(slot=2)),
            (self.care, dict(inventory_complete=False)),
            (self.care, dict(active_count=None)),
            (self.care, dict(character_id=7)),
        ):
            with self.subTest(changes=changes), patch.dict(obj, changes):
                self.failed()
        self.args["fullness"] = self.pet["fullness"] = 70
        self.failed()

    def test_tied_or_lower_other_pet(self):
        self.items.append(dict(self.cash, slot=2))
        self.care["active_count"] = 2
        for value in (31, 30, None):
            self.care["pets"] = [self.pet, dict(self.pet, slot=2, instance="4", fullness=value)]
            self.failed()

    def test_duplicate_serial_cannot_identify_which_pet_is_active(self):
        self.items.append(dict(self.cash, slot=2))
        self.care["pets"].insert(0, dict(self.pet, slot=2, active=False))
        self.failed()

    def test_stale_observation_is_rejected(self):
        def stale(domain, *args):
            data = self.read(domain, *args)
            if domain == "character":
                data["client"] = {"run_id": "other"}
            return data

        self.backend.read.side_effect = stale
        self.failed()

    def test_fullness_alone_confirms_without_food_change(self):
        self.effect = lambda: self.pet.update(fullness=61)
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["fullness_after"], 61)
        self.bridge.run_script.assert_called_once()

    def test_food_alone_confirms_without_fullness_change(self):
        self.effect = lambda: self.food.update(quantity=197)
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["after"], 197)
        self.bridge.run_script.assert_called_once()

    def test_post_submission_ambiguity_never_replays(self):
        for change in (
            lambda: (self.fed(), self.food.update(quantity=196)),
            lambda: (self.fed(), self.food.update(slot=2)),
            lambda: (self.fed(), self.pet.update(instance="4")),
            lambda: (self.fed(), self.care.update(generation=4)),
            Mock(side_effect=ClientError("bridge_timeout", "unknown")),
        ):
            with self.subTest(change=change), patch.dict(self.food), patch.dict(self.pet), patch.dict(self.care):
                self.effect = change
                self.bridge.run_script.reset_mock()
                self.failed(attempted=True)

    def test_scene_change_after_submission_is_confirmed(self):
        self.effect = lambda: (
            self.food.update(quantity=197),
            setattr(self.bridge.snapshot, "return_value", dict(self.bridge.snapshot.return_value, scene_generation=3)),
        )
        self.assertEqual(pet_feed.feed(self.backend, **self.args)["after"], 197)
        self.bridge.run_script.assert_called_once()

    def test_only_explicit_tick_rejection_is_safe(self):
        for status, reason, error in (
            ("completed", "rejected", "pet_feed_rejected"),
            ("cancelled", "rejected", "pet_feed_unconfirmed"),
            ("completed", None, "pet_feed_unconfirmed"),
        ):
            with self.subTest(status=status, reason=reason):
                self.bridge.run_script.reset_mock()
                self.bridge.run_script.side_effect = None
                self.bridge.run_script.return_value = dict(
                    status=status, reason="script_returned", script={"return_reason": reason}
                )
                with self.assertRaises(ClientError) as raised:
                    pet_feed.feed(self.backend, **self.args)
                self.assertEqual(raised.exception.code, error)
                self.bridge.run_script.assert_called_once()

    def test_tick_rechecks_facts_submits_once_and_only_clears_its_own_item(self):
        library = ctypes.util.find_library("lua5.4")
        if not library:
            self.skipTest("Lua 5.4 shared library unavailable")
        lua = ctypes.CDLL(library)
        lua.luaL_newstate.restype = ctypes.c_void_p
        lua.luaL_openlibs.argtypes = [ctypes.c_void_p]
        lua.luaL_loadstring.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lua.lua_pcallk.argtypes = [
            ctypes.c_void_p,
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_longlong,
            ctypes.c_void_p,
        ]
        lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        lua.lua_tolstring.restype = ctypes.c_char_p
        lua.lua_close.argtypes = [ctypes.c_void_p]
        pet_feed.feed(self.backend, **self.args)
        code = self.bridge.run_script.call_args.kwargs["code"]
        source = (
            "local function load_feed()\n"
            + code
            + "\nend\n"
            + """
local function run(change, owner)
    local entry = load_feed()
    local ctx = entry.context
    assert(ctx.scene.instance_id == "i" and ctx.scene.character_id == 6)
    local pet = {instance="3", item_id=5000003, active=true, slot=1, fullness=31}
    local care = {character_id=6, generation=3, inventory_complete=true, active_count=1, pets={pet}}
    local food = {inventory_type=2, slot=10.0, item_id=2120000, quantity=198}
    local cash = {inventory_type=5, slot=1, item_id=5000003}
    local inventory = {status="ok", checksums_valid=true, unavailable={}, items={food, cash}}
    local item, calls = {}, 0
    ctx.tick = {script_id="self", scene_generation=2}
    ctx.game = {character={id=6, pet_care=care}, inventory=inventory, player={
        status=function() return {slots={item=item}} end,
        use_item=function(...)
            calls = calls + 1
            assert(select("#", ...) == 1)
            if calls == 1 then assert((...) == 2120000) else assert((...) == nil and calls == 2) end
            return true
        end,
    }}
    if change then
        change(ctx, pet, care, food, item)
        local status, reason = entry.main(ctx)
        assert(status == "done" and reason == "rejected" and calls == 0)
        return
    end
    assert(entry.main(ctx) == nil and calls == 1)
    item.session_id = owner
    local status, reason = entry.main(ctx)
    assert(status == "done" and reason == "submitted" and calls == (owner == "self" and 2 or 1))
end
run(nil, "self")
run(nil, "other")
run(function(ctx) ctx.game.character.id=7 end)
run(function(ctx) ctx.game.inventory.items[2].slot=2 end)
run(function(_, pet) pet.instance="5" end)
run(function(_, pet) pet.fullness=70 end)
run(function(_, _, care) care.active_count=2; care.pets[2]={active=true, instance="4", fullness=31} end)
run(function(_, _, _, food) food.slot=9 end)
run(function(_, _, _, food) food.quantity=197 end)
run(function(_, _, _, _, item) item.input_action="use_item" end)
"""
        )
        state = lua.luaL_newstate()
        self.assertTrue(state)
        try:
            lua.luaL_openlibs(state)
            rc = lua.luaL_loadstring(state, source.encode())
            if rc == 0:
                rc = lua.lua_pcallk(state, 0, 0, 0, 0, None)
            self.assertEqual(0, rc, lua.lua_tolstring(state, -1, None) if rc else None)
        finally:
            lua.lua_close(state)
