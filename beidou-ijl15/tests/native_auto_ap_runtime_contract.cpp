// SPDX-License-Identifier: AGPL-3.0-or-later
// Integrates the real shared TickRuntime with a model of GUI admission. The
// injected host callback is adversarial and does not prove that production
// logging actually mutates input or reenters the GUI bridge.
#include "TickRuntime.h"
#include "NativeTickInput.h"
#include <cassert>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

using MapleControl::ActionSlot;
constexpr auto Transaction = ActionSlot::Transaction;

struct Adapter final : MapleControl::TickAdapter {
    MapleControl::State state;
    BeiDouBridge::NativeTickInput input;
    bool inject = false;
    unsigned releases = 0;
    unsigned acceptedLogs = 0;
    unsigned busyLogs = 0;
    unsigned identityRejected = 0;
    std::uint64_t characterUpdates = 0;
    std::vector<bool> directionEdges;

    Adapter() {
        state.instanceId = "test";
        state.inGame = state.ready = state.characterKnown = state.positionKnown = state.mapKnown = true;
        state.character.id = 7;
        state.character.known.fill(true);
        state.character.values[6] = 100;
        state.sceneGeneration = 1;
    }

    const MapleControl::State& Observe() const override { return state; }

    bool Supports(MapleControl::ActionKind kind) const override {
        return kind == MapleControl::ActionKind::AutoAp && input[Transaction].Intent().kind != kind;
    }

    bool SetActionIntent(ActionSlot slot, const MapleControl::Action& action, std::string& error) override {
        auto& lane = input[slot];
        if (action.kind == MapleControl::ActionKind::AutoAp
            && (action.autoApInstanceId != state.instanceId || action.autoApCharacterId != state.character.id
                || action.autoApSceneGeneration != state.sceneGeneration)) {
            ++identityRejected;
            error = "auto_ap_identity_changed";
            return false;
        }
        if (action.kind == MapleControl::ActionKind::AutoAp
            && (input.ContinuousActive() || (lane.HasIntent() && action.sessionId != lane.Intent().sessionId))) {
            error = "auto_ap_input_busy";
            return false;
        }
        lane.SetIntent(action, 7);
        return true;
    }

    bool SetHeldKeys(const std::vector<std::string>& keys, std::string&) override {
        BeiDouBridge::NativeKeyInput::Mask desired{};
        for (const auto& key : keys) {
            assert(key == "left");
            desired[37] = true;
        }
        input.movement.Request(desired, 0, 7, 0);
        input.MovementChanged(7);
        return true;
    }

    void FlushMovement() {
        input.movement.Flush([&](unsigned key, bool down, std::uint64_t) {
            assert(key == 37);
            directionEdges.push_back(down);
            return true;
        }, [&] { return characterUpdates; });
        input.MovementFlushed(7, characterUpdates, false);
    }

    void CharacterStepped() { input.Observe(7, 7, ++characterUpdates, false); }

    bool HeldKeysSettled() const override { return input.HeldKeysSettled(); }

    bool ActionIntentSettled(ActionSlot slot) const override { return input[slot].ActionIntentSettled(); }

    const MapleControl::Action* ActiveAction() const override { return nullptr; }

    MapleControl::ActionResult Result() const override { return {}; }

    MapleControl::ActionResult Result(ActionSlot slot) const override { return input[slot].Result(); }

    void ReleaseAction(ActionSlot slot) override {
        assert(slot == Transaction);
        ++releases;
        input[slot].ReleaseAction();
    }

    void Release() override { input.ReleaseAll(7); }

    bool Released() const override { return input.AllReleased(); }

    bool ReleasePending() const override { return input.AnyReleasePending(); }

    bool Logs(const std::string&, const std::vector<std::string>& lines) override {
        for (const auto& line : lines) {
            if (line == "accepted") ++acceptedLogs;
            if (line == "input_busy") ++busyLogs;
        }
        if (inject) {
            inject = false;
            MapleControl::Action other;
            other.kind = MapleControl::ActionKind::AutoAp;
            other.sessionId = "external";
            input[Transaction].SetIntent(other, 7);
        }
        return true;
    }
};

int main(int argc, char** argv) {
    if (argc == 2 || argc == 3) {
        std::ifstream file(argv[1]);
        assert(file);
        std::ostringstream contents;
        contents << file.rdbuf();
        const auto source = contents.str();
        std::string error;
        if (argc == 3) {
            Adapter adapter;
            MapleControl::TickRuntime runtime(adapter);
            assert(runtime.Start("invalid", source, 1000, error));
            runtime.Tick();
            assert(adapter.input[Transaction].Intent().kind == MapleControl::ActionKind::Stop);
            assert(runtime.CurrentStatus("invalid")["error"].Text().find("invalid player action arguments")
                   != std::string::npos);
            return 0;
        }
        {
            Adapter adapter;
            MapleControl::TickRuntime runtime(adapter);
            assert(runtime.Start("compiled", source, 1000, error));
            runtime.Tick();
            assert(adapter.input[Transaction].Intent().kind == MapleControl::ActionKind::AutoAp);
            assert(adapter.input[Transaction].Intent().autoApCharacterId == 7);
            assert(adapter.input[Transaction].Intent().autoApSceneGeneration == 1);
            assert(adapter.input[Transaction].Intent().autoApInstanceId == "test");
        }
        {
            Adapter adapter;
            MapleControl::TickRuntime runtime(adapter);
            assert(runtime.Start("compiled", source, 1000, error));
            adapter.state.sceneGeneration = 2;
            runtime.Tick(true);
            adapter.FlushMovement();
            adapter.CharacterStepped();
            runtime.Tick();
            assert(adapter.input[Transaction].Intent().kind == MapleControl::ActionKind::AutoAp);
            assert(adapter.input[Transaction].Intent().autoApSceneGeneration == 2);
            assert(adapter.identityRejected == 0);
        }
        return 0;
    }
    const std::string script =
        "-- @tick.gear 4\nfunction main(c) local ok, reason = c.game.player.auto_ap(); "
        "if ok then c.game.log('accepted') else c.game.log(reason) end end";
    std::string error;
    {
        Adapter adapter;
        MapleControl::TickRuntime runtime(adapter);
        assert(runtime.Start("a", script, 1000, error));
        assert(runtime.Start("b", script, 1000, error));
        runtime.Tick();
        assert(adapter.acceptedLogs == 1);
        assert(adapter.busyLogs == 1);
        assert(adapter.input[Transaction].Intent().sessionId == "a");
    }
    {
        Adapter adapter;
        MapleControl::TickRuntime runtime(adapter);
        assert(runtime.Start("a", script, 1000, error));
        runtime.Tick();
        assert(adapter.input[Transaction].Intent().sessionId == "a");
        assert(runtime.Start("b", script, 1000, error));
        runtime.Tick();
        assert(adapter.busyLogs == 1);
        assert(adapter.input[Transaction].Intent().sessionId == "a");
        assert(adapter.releases == 0);
    }
    {
        Adapter adapter;
        MapleControl::TickRuntime runtime(adapter);
        const std::string movement =
            "-- @tick.gear 4\nlocal frame = 0\nfunction main(c) frame = frame + 1; "
            "if frame == 1 then assert(c.game.player.move('left')) "
            "elseif frame == 3 then assert(c.game.player.stop()) end end";
        assert(runtime.Start("movement", movement, 1000, error));
        runtime.Tick();
        adapter.FlushMovement();
        adapter.CharacterStepped();
        assert(adapter.directionEdges == std::vector<bool>{true});
        assert(runtime.Start("a", script, 1000, error));
        runtime.Tick(); // Another session owns the committed direction.
        assert(adapter.busyLogs == 1 && !adapter.input[Transaction].HasIntent());
        runtime.Tick(); // An explicit stop is still only a draft when AP is attempted.
        assert(adapter.busyLogs == 2 && !adapter.input[Transaction].HasIntent());
        runtime.Tick(); // Stop reached native desired state, not its consumer.
        assert(adapter.busyLogs == 3 && !adapter.input[Transaction].HasIntent());
        assert(adapter.directionEdges == std::vector<bool>{true});
        adapter.FlushMovement();
        assert((adapter.directionEdges == std::vector<bool>{true, false}));
        runtime.Tick(); // Original key-up sent; character acknowledgement is still pending.
        assert(adapter.busyLogs == 4 && !adapter.input[Transaction].HasIntent());
        adapter.CharacterStepped();
        runtime.Tick();
        assert(adapter.acceptedLogs == 1 && adapter.input[Transaction].Intent().sessionId == "a");
    }
    {
        Adapter adapter;
        adapter.state.character.id = 8;
        MapleControl::TickRuntime runtime(adapter);
        assert(runtime.Start("a", script, 1000, error));
        runtime.Tick();
        assert(adapter.input[Transaction].Intent().kind == MapleControl::ActionKind::AutoAp);
        assert(adapter.input[Transaction].Intent().autoApCharacterId == 8);
        assert(adapter.identityRejected == 0);
    }
    {
        Adapter adapter;
        MapleControl::TickRuntime runtime(adapter);
        assert(runtime.Start("a", script, 1000, error));
        adapter.inject = true;
        runtime.Tick();
        // Forced host interleaving shows rejection calls ReleaseAction; it is
        // not evidence that this interleaving is reachable in production.
        assert(adapter.acceptedLogs == 1);
        assert(adapter.releases == 1);
        assert(adapter.input[Transaction].Intent().kind == MapleControl::ActionKind::Stop);
    }
}
