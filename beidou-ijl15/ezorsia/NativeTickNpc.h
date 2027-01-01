// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"
#include "NativePartyEvents.h"

namespace BeiDouBridge {
namespace NativeTickNpc {

using MapleControl::Action;
using MapleControl::ActionKind;
using MapleControl::NpcReply;
using MapleControl::State;
using MapleControl::Value;

struct Target {
    std::uint32_t object = 0;
    int x = 0, y = 0;
    std::string page;

    bool operator==(const Target& other) const {
        return object == other.object && x == other.x && y == other.y && page == other.page;
    }
};

inline bool Closed(Value& dialog) {
    // No active CUITalk leaves dialog_open unknown. Require both independent negatives.
    return !dialog["dialog_open"].Boolean() && !dialog["script_dialog_open"].Boolean()
           && dialog["focused_talk_dialog_open"].Type() == Value::Kind::Boolean
           && !dialog["focused_talk_dialog_open"].Boolean()
           && dialog["registered_talk_dialog_open"].Type() == Value::Kind::Boolean
           && !dialog["registered_talk_dialog_open"].Boolean();
}

// Bind the first CUITalk opened by this request. Before it appears, a closed
// sample is normal. Afterwards a close ends ownership, even without a reply.
struct Conversation {
    std::string owner;
    std::uint32_t npc = 0;
    std::string window;
    std::string answered;
    std::uint64_t deadline = 0;
    NativePartyEvents::Verdict atDispatch;

    Conversation() = default;

    Conversation(const Action& talk, std::uint64_t now, NativePartyEvents::Verdict verdict)
        : owner(talk.sessionId), npc(talk.npcId), deadline(now + 8000), atDispatch(verdict) {}

    void Observe(Value dialog, std::uint64_t now, NativePartyEvents::Verdict verdict) {
        // Box verdicts and successful boss submissions can return just an effect.
        // Entry has no effect or page on success; only the scene change ends it.
        const bool noPage = window.empty() && verdict.NewSince(atDispatch)
                            && (npc == MapleControl::BlueBalloonNpc
                                || (npc == MapleControl::BossBalloonNpc && verdict.clear && !atDispatch.clear));
        if (now >= deadline || ((!window.empty() || noPage) && Closed(dialog))) {
            *this = {};
            return;
        }
        if (!dialog["dialog_open"].Boolean()) return;
        const auto address = dialog["dialog_address"].Text();
        const auto id = dialog["npc_id"].Number();
        if ((!window.empty() && !address.empty() && address != window) || (id && id != npc)) {
            *this = {};
            return;
        }
        if (window.empty() && !address.empty() && id == npc) {
            window = address;
            deadline = now + 8000;
        }
    }
};

inline bool EndButtonIsolated(Value& dialog, const Target& target) {
    const auto valid = [](Value& rect) {
        for (const auto* edge : {"left", "top", "right", "bottom"})
            if (rect[edge].Type() != Value::Kind::Number) return false;
        return rect["left"].Number() < rect["right"].Number() && rect["top"].Number() < rect["bottom"].Number();
    };
    const auto contains = [&](double left, double top, double right, double bottom) {
        return left <= target.x && target.x < right && top <= target.y && target.y < bottom;
    };
    const auto hit = [&](Value& rect) {
        return contains(rect["left"].Number(), rect["top"].Number(), rect["right"].Number(), rect["bottom"].Number());
    };
    if (!valid(dialog["game_rect"]) || !hit(dialog["game_rect"])) return false;
    for (auto choice : dialog["choices"].Elements()) {
        if (!valid(choice["game_rect"]) || hit(choice["game_rect"])) return false;
    }
    for (auto button : dialog["buttons"].Elements()) {
        if (button["control_id"].Number() == 2) continue;
        const auto x = button["game_x"].Number(), y = button["game_y"].Number();
        const auto width = button["width"].Number(), height = button["height"].Number();
        if (button["game_x"].Type() != Value::Kind::Number || button["game_y"].Type() != Value::Kind::Number
            || width <= 0 || height <= 0 || contains(x, y, x + width, y + height))
            return false;
    }
    return true;
}

inline const char* Resolve(const Action& action, const State& live, Value dialog, const Conversation& conversation,
                           Target& target) {
    const auto id = action.npcId;
    const auto map = live.mapId;
    const bool close = action.kind == ActionKind::NpcReply && action.npcReply == NpcReply::Close;
    const bool yes = action.npcReply == NpcReply::Yes;
    const auto ludi = MapleControl::LudiNpcRule(id);
    const bool allowedScene = (id == 9020000 && map == 103000000)
                              || (id == 9020001 && map >= 103000800 && map <= 103000804)
                              || (id == 9020002 && (map == 103000805 || map == 103000890))
                              || (ludi.map && map == ludi.map && action.npcReply == NpcReply::Next);
    if (!live.ready || live.dead != MapleControl::Fact::False || !live.mapKnown || !id || (!close && !allowedScene))
        return "npc_scene_mismatch";
    auto& view = dialog["camera_viewport"];
    for (const auto* edge : {"left", "top", "right", "bottom"})
        if (view[edge].Type() != Value::Kind::Number) return "npc_viewport_unavailable";
    const auto left = view["left"].Number(), top = view["top"].Number();
    const auto right = view["right"].Number(), bottom = view["bottom"].Number();
    if (action.kind == ActionKind::NpcTalk) {
        if (!Closed(dialog)) return "npc_window_busy";
        if (!conversation.owner.empty()) return "npc_talk_pending";
        const MapleControl::Npc* match = nullptr;
        for (const auto& npc : live.npcs) {
            if (npc.templateId != id) continue;
            if (match) return "npc_ambiguous";
            match = &npc;
        }
        if (!live.npcsKnown || !match || !match->objectId || !match->positionKnown || match->x < left
            || match->x >= right || match->y < top || match->y >= bottom)
            return "npc_not_visible";
        target = {match->objectId, static_cast<int>(match->x), static_cast<int>(match->y), {}};
        return nullptr;
    }
    const auto address = dialog["dialog_address"].Text();
    if (!close
        && (conversation.owner != action.sessionId || conversation.npc != id || address.empty()
            || conversation.window != address))
        return "npc_dialog_not_owned";
    if (address.empty() || !dialog["dialog_open"].Boolean() || !dialog["focused_talk_dialog_open"].Boolean()
        || dialog["npc_id"].Number() != id || dialog["focused_window"]["address"].Text() != address)
        return "npc_page_mismatch";
    if (close) {
        // End belongs to the focused CUITalk, even when other dialogs are stacked behind it.
        if (dialog["focused_window"]["type_name"].Text() != "CUITalk" || dialog["choices"].Type() != Value::Kind::Array
            || action.npcClosePage != MapleControl::NpcClosePage(dialog))
            return "npc_page_mismatch";
    } else {
        const auto count = dialog["registered_talk_count"].Number();
        if (dialog["registered_talk_count"].Type() != Value::Kind::Number || (count != 0 && count != 1)
            || (count == 0 && !dialog["script_dialog_open"].Boolean()) || dialog["lines"].Elements().empty()
            || dialog["dialog_type"].Type() != Value::Kind::Number || dialog["dialog_type"].Number() != (yes ? 1 : 0)
            || !dialog["choices"].Elements().empty())
            return "npc_page_mismatch";
    }
    const auto page =
        close ? action.npcClosePage : address + ":" + dialog["dialog_type"].Dump() + ":" + dialog["lines"].Dump();
    if (!close && conversation.answered == page) return "npc_page_answered";
    bool found = false;
    for (auto button : dialog["buttons"].Elements()) {
        const auto control = button["control_id"].Number();
        if (close ? control != 2 : (yes ? control != 6 : (control != 8193 && control != 1))) continue;
        if (!close && ludi.map && !(control == 1 ? ludi.ok : ludi.next)) return "npc_button_unverified";
        if (found || (!close && button["click_validation"].Text() != "verified-observed-case")
            || button["game_x"].Type() != Value::Kind::Number || button["game_y"].Type() != Value::Kind::Number)
            return "npc_button_unverified";
        const auto x = button["game_x"].Number(), y = button["game_y"].Number();
        const auto width = button["width"].Number(), height = button["height"].Number();
        if (x < 0 || y < 0 || width <= 0 || height <= 0 || x + width > right - left || y + height > bottom - top)
            return "npc_button_unavailable";
        target = {0, static_cast<int>(x + width / 2), static_cast<int>(y + height / 2), page};
        if (close && !EndButtonIsolated(dialog, target)) return "npc_button_unverified";
        found = true;
    }
    return found ? nullptr : "npc_button_unavailable";
}

} // namespace NativeTickNpc
} // namespace BeiDouBridge
