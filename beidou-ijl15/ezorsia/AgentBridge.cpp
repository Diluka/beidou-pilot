#include "stdafx.h"
#include "AgentBridge.h"
#include "Contract.h"
#include "TickRuntime.h"
#include "NativeKeyUnion.h"
#include "NativeTickInput.h"
#include "NativeTickNpc.h"
#include "NativeAutoApTransaction.h"
#include "NativeSkillUp.h"
#include "NativeSkillUpCalls.h"
#include "NativeSkillUpFacts.h"
#include "NativeSkillUpStage.h"
#include "NativeShopAction.h"
#include "NativeShopLifecycleProtocol.h"
#include "NpcTalkProtocol.h"
#include "ScriptCenterProtocol.h"
#include "CashShopProtocol.h"
#include "Win32InputProtocol.h"
#include "EventTransport.h"
#include "NativeKeyBindings.h"
#include "NativeItemUse.h"
#include "NativePetFacts.h"
#include "PetLoadout.h"
#include "NativeEquipment.h"
#include "NativeEquipAction.h"
#include "NativeDropAction.h"
#include "NativeObservation.h"
#include "NativeMotion.h"
#include "NativeHostProfile.h"
#include "NativeMobHp.h"
#include "NativeHuntTrajectory.h"
#include "NativeWeaponAttackProfile.h"
#include "NativeCombatRewards.h"
#include "NativeLocalAttacks.h"
#include "NativeRemoteAttacks.h"
#include "NativeRemoteAttackView.h"
#include "NativeDeath.h"
#include "NativeSceneTerrain.h"
#include "NativeParty.h"
#include "NativePartyEvents.h"
#include "NativeChatQueue.h"
#include "NativeBuffs.h"
#include "NativeChatReply.h"
#include "LoginAction.h"

#include <array>
#include <algorithm>
#include <cstdint>
#include <cmath>
#include <cstring>
#include <iomanip>
#include <intrin.h>
#include <bcrypt.h>
#include "detours.h"
#include <fstream>
#include <limits>
#include <memory>
#include <sstream>
#include <string>
#include <vector>
#include <utility>

thread_local BeiDouBridge::NativeHostProfile BeiDouBridge::hostProfile;

// These addresses and layouts belong to BeiDou Client V17, EXE SHA256
// 1198fa57ca5a7c489bae43ec13c69681d9cabe0f96762f3dc0357facf2e7d4df.
// The bridge calls original client routines. Ordinary-shop requests mirror the
// verified V17 client packet layout and still use the original send routine.
namespace {
struct ClientApplication;
struct InputSystem;
using ApplicationUpdate = void(__thiscall*)(ClientApplication*, int);
using KeyPressed = unsigned int(__thiscall*)(InputSystem*, int);
using InputModifiers = unsigned int(__thiscall*)(InputSystem*);
using InputMessage = void(__stdcall*)(unsigned int, unsigned int, unsigned int);
struct ClientPlayer;
using ActiveSkill = int(__thiscall*)(ClientPlayer*, int, int, int*);
struct ClientContext;
using UseItem = void(__thiscall*)(ClientContext*, int, int);
using ReviveButtonHandler = void(__thiscall*)(void*, int);

auto originalUpdate = reinterpret_cast<ApplicationUpdate>(0x009F84D0);
auto originalKeyPressed = reinterpret_cast<KeyPressed>(0x0059A25A);
const auto dispatchInput = reinterpret_cast<InputMessage>(0x009F97B7);
const auto inputModifiers = reinterpret_cast<InputModifiers>(0x0059B1EB);
const auto activeSkill = reinterpret_cast<ActiveSkill>(0x00966F7A);
const auto useCharacterItem = reinterpret_cast<UseItem>(0x00A092FB);
// V17 inventory and item hotkeys both call this original two-argument routine
// for group 212. It performs the client's own item-use timing check.
const auto usePetFood = reinterpret_cast<UseItem>(0x00A09905);

struct NativeContext {
    std::uint32_t field = 0;
    std::uint32_t stats = 0;
    std::uint32_t user = 0;
    bool loginStage = false;
};

// Per-game-thread reward history. Only the three most recent credited kills
// can affect the gate; cumulative EXP remains available after they expire.
struct CombatRewardWindow {
    struct Reward {
        std::uint64_t at = 0;
        std::uint64_t experience = 0;
        std::uint64_t sequence = 0;
    };

    std::array<Reward, 3> rewards{};
    std::uint64_t sequence = 0, total = 0;
    bool ready = false;
};

thread_local CombatRewardWindow combatRewards;
thread_local BeiDouBridge::NativeLocalAttacks::Window localAttacks;
std::uint64_t UnixMilliseconds();
thread_local BeiDouBridge::NativeRemoteAttacks::Window remoteAttacks;
thread_local BeiDouBridge::NativePartyEvents::State partyEvents;
std::string directory;
std::string sceneDataRoot;
std::string instanceId;
std::string runId;
std::string commandId;
std::string commandStatus = "idle";
std::string commandReason;
std::string rejectedId;
std::string rejectedReason;
std::string lastConsumedId;
std::string latestScriptId;
using MapleControl::ActionSlot;
BeiDouBridge::NativeTickInput tickInput;
auto& transactionInput = tickInput[ActionSlot::Transaction];

struct TickTransactionIdentity {
    std::uint32_t character = 0;
    std::uint32_t map = 0;
    std::uint64_t scene = 0;
    NativeContext native;
};

TickTransactionIdentity transactionIdentity;
bool transactionInvoking = false;
BeiDouBridge::NativeSkillUp::PendingFence nativeSkillUpPending;
BeiDouBridge::NativeSkillUp::PendingFence nativeSkillUpActionPending;
BeiDouBridge::NativeSkillUp::Request nativeSkillUpActionAdmission;
std::uint64_t nativeSkillUpActionSequence = 0;
bool nativeSkillUpActionInvoked = false;
BeiDouBridge::NativeEquipAction::Admission nativeEquipAdmission;
std::uint64_t nativeEquipSequence = 0;
bool nativeEquipInvoked = false;
BeiDouBridge::NativeDropAction::Request nativeDropAdmission;
BeiDouBridge::NativeDropAction::Pending pendingDrop;
BeiDouBridge::NativeShopAction::Request nativeShopAdmission;
bool nativeShopLaneBusy = false;
BeiDouBridge::NativeTickNpc::Conversation tickConversation;
BeiDouBridge::NativeTickNpc::Target tickNpcTarget;
bool tickNpcInvoking = false;
HWND tickReplyWindow = nullptr;
std::uint64_t tickReplyDownAt = 0;

struct ReplyRelease {
    HWND window = nullptr;
    int x = 0, y = 0;
    std::uint64_t at = 0;
} tickReplyRelease;

BeiDouBridge::NativeKeyUnion nativeKeys{&tickInput.movement, &tickInput[ActionSlot::Attack].action,
                                        &tickInput[ActionSlot::Jump].action, &tickInput[ActionSlot::Pickup].action};
bool scriptCommand = false;
bool stopCommand = false;
std::string commandScriptId;
const MapleControl::State* currentState = nullptr;
NativeContext currentNative;
std::uint32_t updatedCharacter = 0;
std::uint64_t characterUpdates = 0;
bool haveScene = false;
MapleControl::State previousState;
std::uint64_t sceneGeneration = 1;
std::uint64_t sequence = 0;
std::uint64_t inputEvents = 0;
std::array<unsigned int, 256> scanCodes{};
std::array<std::uint32_t, 256> nativeScanCodes{};
std::uint32_t nativeScanCodesOwner = 0;
ULONGLONG lastPublishedAt = 0;
bool eventsPublished = false;
volatile LONG nativeAutoApReady = 0;
DWORD nativeAutoApThread = 0;
thread_local bool nativeAutoApActive = false;
thread_local std::uintptr_t nativeAutoApModal = 0;
thread_local int nativeAutoApModalResult = 0;
thread_local BeiDouBridge::NativeAutoApTransaction nativeAutoApTransaction;
BeiDouBridge::NativeAutoApTransaction::Identity nativeAutoApAdmission;
std::uint32_t nativeAutoApField = 0, nativeAutoApStats = 0;
bool nativeAutoApConfirmed = false;
// Survives Lua cancellation/restart until a fresh character sample proves recovery.
std::uint32_t reviveDispatchedCharacter = 0;

bool InvokeNativeSkill(std::uint32_t skillId, int& result, std::string& error);
bool DispatchNativeSkillUp(const BeiDouBridge::NativeSkillUp::Request& request,
                           BeiDouBridge::NativeSkillUp::PendingFence& pending, bool resident, const char*& reason);
bool NativeLogs(const std::string& scriptId, const std::vector<std::string>& lines);
const MapleControl::Value& Member(const MapleControl::Value& object, const std::string& name);

// The native UI observation also serves the CLI. Its resource count is not a
// tick API field, so project only that field out at the Lua adapter boundary.
MapleControl::Value TickUiView(const MapleControl::Value& ui) {
    using MapleControl::Value;
    if (ui.Type() != Value::Kind::Object) return ui;
    auto result = Value::Object();
    for (const auto& field : ui.Members()) {
        if (field.first != "windows" || field.second.Type() != Value::Kind::Array) {
            result[field.first] = field.second;
            continue;
        }
        auto windows = Value::Array();
        for (const auto& window : field.second.Elements()) {
            if (window.Type() != Value::Kind::Object) {
                windows.Add(window);
                continue;
            }
            auto copy = Value::Object();
            for (const auto& member : window.Members()) {
                if (member.first != "skills" || member.second.Type() != Value::Kind::Object) {
                    copy[member.first] = member.second;
                    continue;
                }
                auto skills = Value::Object();
                for (const auto& skillField : member.second.Members())
                    if (skillField.first != "resource_counts") skills[skillField.first] = skillField.second;
                copy[member.first] = skills;
            }
            windows.Add(copy);
        }
        result[field.first] = windows;
    }
    return result;
}

MapleControl::Value TickCharacterView(const MapleControl::Value& character) {
    using MapleControl::Value;
    if (character.Type() != Value::Kind::Object) return character;
    auto result = Value::Object();
    for (const auto& field : character.Members())
        if (field.first != "skill_level_deltas" && field.first != "skill_level_deltas_complete"
            && field.first != "skill_point_books" && field.first != "skill_point_books_complete")
            result[field.first] = field.second;
    return result;
}

class BeiDouTickAdapter final : public MapleControl::TickAdapter {
public:
    const MapleControl::State& Observe() const override { return previousState; }

    MapleControl::Value PollChat() override { return BeiDouBridge::NativeChatReply::PollChat(); }

    MapleControl::Value SentChat() override { return BeiDouBridge::NativeChatReply::SentChat(); }

    void ReleaseChat() override { BeiDouBridge::NativeChatReply::ReleaseChat(); }

    MapleControl::Value ChatInfo() const override { return BeiDouBridge::NativeChatReply::ChatInfo(); }

    bool SendChat(const std::string& target, const std::string& text, const MapleControl::ChatMetadata& meta,
                  std::string& error) override {
        return BeiDouBridge::NativeChatReply::SendChat(target, text, meta, error);
    }

    bool ChangeChannel(std::uint32_t channel, std::string& error) override {
        if (BeiDouBridge::NativeChatQueue::EnqueueChangeChannel(channel - 1)) return true;
        error = "chat_queue_full";
        return false;
    }

    MapleControl::Fact AttackTerrain(std::uint32_t skill, std::uint32_t object, bool facingLeft,
                                     std::int32_t farDistance) const override;

    MapleControl::Observation ObserveDomain(const std::string& domain) const override {
        if (domain == "terrain") return BeiDouBridge::ObserveSceneTerrain(previousState, sceneDataRoot);
        if (domain == "local_attacks") {
            using MapleControl::Value;
            if (!BeiDouBridge::NativeLocalAttacks::Installed()) return {"unsupported", {}, "local_attacks_unavailable"};
            if (!localAttacks.Ready()) return {"unavailable", {}, "local_attack_scene_unavailable"};
            auto events = Value::Array();
            for (const auto& row : localAttacks.Entries()) {
                auto event = Value::Object({{"seq", row.sequence},
                                            {"at_ms", row.atMs},
                                            {"parsed", row.attack.parsed},
                                            {"x", row.x},
                                            {"y", row.y}});
                if (row.attack.skill >= 0) event["skill_id"] = row.attack.skill;
                if (row.attack.parsed) {
                    auto targets = Value::Array();
                    for (const auto& target : row.attack.targets) {
                        auto hits = Value::Array();
                        for (auto hit : target.hits) hits.Add(hit);
                        targets.Add(Value::Object({{"object_id", target.object}, {"hits", std::move(hits)}}));
                    }
                    event["targets"] = std::move(targets);
                }
                events.Add(std::move(event));
            }
            auto data = Value::Object({{"map_id", previousState.mapId},
                                       {"scene_generation", previousState.sceneGeneration},
                                       {"character_id", previousState.character.id},
                                       {"observed_at_ms", UnixMilliseconds()},
                                       {"first_seq", localAttacks.First()},
                                       {"last_seq", localAttacks.Last()}});
            data["events"] = std::move(events);
            return {"ok", std::move(data)};
        }
        if (domain == "remote_attacks")
            return BeiDouBridge::NativeRemoteAttacks::TickView(
                remoteAttacks, previousState, BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled());
        if (domain == "combat_rewards" && combatRewards.ready) {
            auto kills = MapleControl::Value::Array();
            const auto now = GetTickCount64();
            for (const auto& reward : combatRewards.rewards)
                if (reward.sequence != 0 && now - reward.at <= 30000)
                    kills.Add(MapleControl::Value::Object({{"sequence", reward.sequence},
                                                           {"experience", reward.experience},
                                                           {"age_ms", static_cast<std::uint64_t>(now - reward.at)}}));
            return {"ok", MapleControl::Value::Object({{"source", "beidou_1_12_contributor_kill_reward"},
                                                       {"map_id", previousState.mapId},
                                                       {"scene_generation", previousState.sceneGeneration},
                                                       {"total_experience", combatRewards.total},
                                                       {"kills", std::move(kills)}})};
        }
        auto observation = NativeObservation::Collect(domain);
        if (domain == "scene" && BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled())
            observation.data["party_events"] = partyEvents.Snapshot();
        if (domain == "ui") observation.data = TickUiView(observation.data);
        if (domain == "character") {
            observation.data = TickCharacterView(observation.data);
            // Active temporary stats come from the GIVE_BUFF/CANCEL_BUFF packets
            // the bridge tracks, not from the skill maps.
            if (BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled()) {
                observation.data["party"] =
                    BeiDouBridge::NativeParty::Character(previousState.characterKnown ? previousState.character.id : 0);
                observation.data["buffs"] = BeiDouBridge::NativeBuffs::Snapshot();
                observation.data["buffs_status"] = "ok";
            } else {
                observation.data["buffs_status"] = "unavailable";
            }
        }
        return observation;
    }

    bool Supports(MapleControl::ActionKind kind) const override {
        const LONG autoApState = InterlockedCompareExchange(&nativeAutoApReady, 0, 0);
        return kind == MapleControl::ActionKind::Jump || kind == MapleControl::ActionKind::Attack
               || kind == MapleControl::ActionKind::Pickup || kind == MapleControl::ActionKind::UseItem
               || kind == MapleControl::ActionKind::ReturnScroll || kind == MapleControl::ActionKind::Revive
               || (kind == MapleControl::ActionKind::AutoAp
                   && transactionInput.Intent().kind != MapleControl::ActionKind::AutoAp
                   && BeiDouBridge::NativeAutoApTransaction::MayRequestInstall(autoApState))
               || kind == MapleControl::ActionKind::SkillUp || kind == MapleControl::ActionKind::Equip
               || kind == MapleControl::ActionKind::SetPetPotion || kind == MapleControl::ActionKind::ShopTrade
               || kind == MapleControl::ActionKind::DropItem || kind == MapleControl::ActionKind::NpcTalk
               || kind == MapleControl::ActionKind::NpcReply;
    }

    bool SupportsSkill() const override { return true; }

    bool SetActionIntent(ActionSlot slot, const MapleControl::Action& action, std::string& error) override;

    const MapleControl::Action* ActiveAction() const override { return tickInput.ActiveAction(); }

    bool ActionIntentSettled(ActionSlot slot) const override {
        return (slot != ActionSlot::Transaction || (!transactionInvoking && !tickReplyRelease.window))
               && tickInput[slot].ActionIntentSettled();
    }

    bool SetHeldKeys(const std::vector<std::string>& keys, std::string& error) override;

    bool HeldKeysSettled() const override { return tickInput.HeldKeysSettled(); }

    MapleControl::ActionResult Result() const override {
        MapleControl::ActionResult result;
        result.controlReleased = Released();
        return result;
    }

    MapleControl::ActionResult Result(ActionSlot slot) const override {
        auto result = tickInput[slot].Result();
        if (slot != ActionSlot::Transaction) return result;
        if (transactionInput.Intent().kind == MapleControl::ActionKind::AutoAp)
            result.dispatched =
                BeiDouBridge::NativeAutoApTransaction::ReportedDispatched(result.dispatched, nativeAutoApConfirmed);
        if (transactionInput.Intent().kind == MapleControl::ActionKind::SkillUp)
            result.dispatched = result.dispatched && nativeSkillUpActionInvoked;
        if (transactionInput.Intent().kind == MapleControl::ActionKind::Equip)
            result.dispatched = result.dispatched && nativeEquipInvoked;
        if (transactionInput.Intent().kind == MapleControl::ActionKind::Revive
            || transactionInput.Intent().kind == MapleControl::ActionKind::SetPetPotion)
            result.dispatched = result.dispatched && transactionInput.result.dispatched;
        result.controlReleased = !transactionInvoking && !tickReplyRelease.window && result.controlReleased;
        return result;
    }

    void Release() override { tickInput.ReleaseAll(currentNative.user); }

    void ReleaseAction(ActionSlot slot) override { tickInput[slot].ReleaseAction(); }

    bool Released() const override {
        return !transactionInvoking && !tickReplyRelease.window && tickInput.AllReleased();
    }

    bool ReleasePending() const override {
        return tickInput.AnyReleasePending() || transactionInvoking || tickReplyRelease.window;
    }

    bool Logs(const std::string& id, const std::vector<std::string>& lines) override { return NativeLogs(id, lines); }
};

BeiDouTickAdapter tickAdapter;
MapleControl::TickRuntime tickRuntime(tickAdapter);
std::unique_ptr<MapleControl::EventTransport> eventTransport;

constexpr char kMapHeatObserverId[] = "resident-map-heat";

struct MapHeatObserver {
    std::string packageRoot;
    std::uint32_t character = 0;
    std::uint64_t scene = 0;
    std::uint64_t firstUpdate = 0;
    unsigned int attempts = 0;
    ULONGLONG checkAt = 0;
    bool sourceUnavailable = false;
};

MapHeatObserver residentMapHeat;

template <typename T> bool ReadAt(std::uintptr_t address, T& value) {
    SIZE_T count = 0;
    return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), &value, sizeof(value), &count)
           && count == sizeof(value);
}

template <std::size_t Size> bool MatchesCode(std::uintptr_t address, const std::array<unsigned char, Size>& expected) {
    std::array<unsigned char, Size> actual{};
    return ReadAt(address, actual) && actual == expected;
}

template <typename T> bool WriteAt(std::uintptr_t address, const T& value) {
    SIZE_T count = 0;
    return WriteProcessMemory(GetCurrentProcess(), reinterpret_cast<LPVOID>(address), &value, sizeof(value), &count)
           && count == sizeof(value);
}

struct NativeShopPacket {
    int loopback;

    union {
        unsigned char* data;
        void* unknown;
        unsigned short* header;
    };

    unsigned long size;
    unsigned int offset;
    int encryptedByShanda;
};

using NativeShopSend = void(__fastcall*)(void*, void*, NativeShopPacket*);
using NativeShopBuildSellItems = void(__thiscall*)(void*, int, void*);
using NativeShopButton = void(__thiscall*)(void*, int);

struct NativeNpcReference {
    std::uint32_t owner = 0;
    std::uint32_t npc = 0;
};

static_assert(sizeof(NativeNpcReference) == 8, "V17 ZRef<CNpc> must be passed as two x86 words");
using NativeNpcAddRef = void(__thiscall*)(NativeNpcReference*);
using NativeNpcTalk = void(__thiscall*)(void*, NativeNpcReference);
const auto nativeShopSend = reinterpret_cast<NativeShopSend>(0x0049637B);
const auto nativeShopBuildSellItems = reinterpret_cast<NativeShopBuildSellItems>(0x007543F5);
const auto nativeShopButton = reinterpret_cast<NativeShopButton>(0x00754087);
const auto nativeNpcAddRef = reinterpret_cast<NativeNpcAddRef>(0x006D9BAD);
const auto nativeNpcTalk = reinterpret_cast<NativeNpcTalk>(0x0095FE9E);

// V17's original move entry is shared by equipping (negative destination)
// and dropping a stack (zero destination and an explicit positive count).
void MoveInventoryItem(std::uint32_t context, int type, int source, int destination, int count) {
    using NativeMoveItem = void(__thiscall*)(void*, int, int, int, int);
    reinterpret_cast<NativeMoveItem>(0x00A0900A)(reinterpret_cast<void*>(context), type, source, destination, count);
}

const char* NativeEquipFingerprintMismatch() {
    const std::array<unsigned char, 18> callSite{
        {0x8b, 0x4d, 0xbc, 0x6a, 0xff, 0xff, 0x75, 0xd8, 0xff, 0x75, 0x08, 0x6a, 0x01, 0xe8, 0x81, 0x64, 0x51, 0x00}};
    const std::array<unsigned char, 18> entry{
        {0xb8, 0x94, 0x9b, 0xae, 0x00, 0xe8, 0x84, 0x7b, 0x05, 0x00, 0x83, 0xec, 0x14, 0x56, 0x57, 0x8b, 0xf9, 0x8b}};
    const std::array<unsigned char, 12> gate{{0x55, 0x8b, 0xec, 0xa1, 0x98, 0xbf, 0xbe, 0x00, 0x33, 0xc9, 0x3b, 0xc1}};
    std::array<unsigned char, 18> actual{};
    if (!ReadAt(0x004F2B77, actual)) return "equip_call_fingerprint_unavailable";
    if (actual != callSite) return "equip_call_fingerprint_changed";
    if (!ReadAt(0x00A0900A, actual)) return "equip_send_fingerprint_unavailable";
    if (actual != entry) return "equip_send_fingerprint_changed";
    std::array<unsigned char, 12> gateActual{};
    if (!ReadAt(0x004F5697, gateActual)) return "equip_gate_fingerprint_unavailable";
    if (gateActual != gate) return "equip_gate_fingerprint_changed";
    return nullptr;
}

const char* NativeShopFingerprintMismatch() {
    // SelectCharMacFix intentionally detours SendPacket during bridge startup.
    // The full executable hash and untouched shop call sites establish its ABI.
    const std::array<unsigned char, 16> buy{
        {0x6a, 0x3d, 0x8d, 0x4d, 0xa8, 0xe8, 0x80, 0x60, 0xf9, 0xff, 0x53, 0x8d, 0x4d, 0xa8, 0xc6, 0x45}};
    const std::array<unsigned char, 16> sell{
        {0x6a, 0x3d, 0x8d, 0x4d, 0xc0, 0xe8, 0x18, 0x5e, 0xf9, 0xff, 0x6a, 0x01, 0x5e, 0x56, 0x8d, 0x4d}};
    const std::array<unsigned char, 16> build{
        {0xb8, 0x40, 0x34, 0xab, 0x00, 0xe8, 0x99, 0xc7, 0x30, 0x00, 0x83, 0xec, 0x48, 0x83, 0x7d, 0x08}};
    std::array<unsigned char, 16> actual{};
    if (!ReadAt(0x00756944, actual)) return "shop_buy_fingerprint_unavailable";
    if (actual != buy) return "shop_buy_fingerprint_changed";
    if (!ReadAt(0x00756BAC, actual)) return "shop_sell_fingerprint_unavailable";
    if (actual != sell) return "shop_sell_fingerprint_changed";
    if (!ReadAt(0x007543F5, actual)) return "shop_sell_builder_fingerprint_unavailable";
    if (actual != build) return "shop_sell_builder_fingerprint_changed";
    return nullptr;
}

bool NativeShopEquipmentGuardMatches(const BeiDouBridge::NativeShopAction::Request& request, std::uint32_t character,
                                     const MapleControl::Character& actor, const char*& reason) {
    using namespace BeiDouBridge::NativeShopAction;
    const auto capture = [&](std::int32_t slot, std::uint32_t& itemId, std::string& fingerprint) {
        std::uint32_t pointerAddress = 0;
        if (slot > 0) {
            std::uint32_t array = 0;
            std::uint32_t count = 0;
            if (!ReadAt(character + 0x44B, array) || array == 0 || !ReadAt(array - 4, count) || count == 0
                || count > 257 || static_cast<std::uint32_t>(slot) >= count)
                return false;
            pointerAddress = array + static_cast<std::uint32_t>(slot) * 8 + 4;
        } else {
            if (slot < -51) return false;
            pointerAddress = character + 0xEB + static_cast<std::uint32_t>(-slot) * 8;
        }
        std::uint32_t object = 0;
        std::uint32_t table = 0;
        if (!ReadAt(pointerAddress, object) || object == 0 || !ReadAt(object, table)
            || table != BeiDouBridge::NativeEquipment::Vtable)
            return false;
        try {
            itemId = NativeObservation::SecureValue(object + 0x0C);
        } catch (const NativeObservation::ReadError&) {
            return false;
        }
        if (itemId == 0) return false;
        BeiDouBridge::NativeEquipment::Instance instance;
        const auto read = [](std::uintptr_t address, void* output, std::size_t size) {
            SIZE_T copied = 0;
            return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), output, size, &copied)
                   && copied == size;
        };
        if (!BeiDouBridge::NativeEquipment::Capture(object, itemId, read, instance)) return false;
        if (request.incompatible
            && !IncompatibleEquipment(actor, instance, NativeObservation::EquipmentJobMask(itemId)))
            return false;
        std::uint32_t verifyObject = 0;
        std::uint32_t verifyTable = 0;
        std::uint32_t verifyItem = 0;
        if (!ReadAt(pointerAddress, verifyObject) || verifyObject != object || !ReadAt(object, verifyTable)
            || verifyTable != table)
            return false;
        try {
            verifyItem = NativeObservation::SecureValue(object + 0x0C);
        } catch (const NativeObservation::ReadError&) {
            return false;
        }
        if (verifyItem != itemId) return false;
        fingerprint = BeiDouBridge::NativeEquipment::Fingerprint(instance);
        return true;
    };
    switch (MatchEquipmentGuard(request, capture)) {
    case EquipmentGuardResult::Match:
        return true;
    case EquipmentGuardResult::Invalid:
        reason = "shop_sale_guard_invalid";
        return false;
    case EquipmentGuardResult::SubjectChanged:
        reason = "shop_sell_subject_changed";
        return false;
    case EquipmentGuardResult::DominatorChanged:
        reason = "shop_sell_dominator_changed";
        return false;
    }
    reason = "shop_sale_guard_invalid";
    return false;
}

bool NativeShopWindowMatches(const BeiDouBridge::NativeShopAction::Request& request, const char*& reason,
                             std::uint32_t& quote, std::uint32_t& restoreSellTab, bool wholeSlot) {
    std::uint32_t manager = 0;
    std::uint32_t focused = 0;
    if (!ReadAt(0x00BEC20C, manager) || !manager || !ReadAt(manager + 0x80, focused) || focused != request.window) {
        reason = "shop_window_not_focused";
        return false;
    }
    std::array<std::uint32_t, 3> membership{};
    if (!ReadAt(0x00BF1650, membership) || membership[0] > 256) {
        reason = "shop_window_membership_unavailable";
        return false;
    }
    auto node = membership[1];
    std::set<std::uint32_t> visited;
    std::uint32_t shop = 0;
    std::uint32_t shops = 0;
    std::uint32_t prompts = 0;
    for (std::uint32_t index = 0; index < membership[0]; ++index) {
        if (node == 0 || !visited.insert(node).second) {
            reason = "shop_window_membership_invalid";
            return false;
        }
        std::uint32_t address = 0;
        std::uint32_t table = 0;
        std::uint32_t next = 0;
        if (!ReadAt(node, address) || !address || !ReadAt(address, table) || !ReadAt(node - 12, next)) {
            reason = "shop_window_membership_unavailable";
            return false;
        }
        if (table == 0x00AFE110) {
            ++shops;
            shop = address;
        }
        std::uint32_t promptType = 0;
        if (table == 0x00B3E100 && ReadAt(address + 0x7C, promptType) && promptType == 2) ++prompts;
        node = next == 0 ? 0 : next + 16;
    }
    std::array<std::uint32_t, 3> after{};
    if (!ReadAt(0x00BF1650, after) || after != membership || shops != 1 || shop != request.window || prompts != 0) {
        reason = "shop_window_changed";
        return false;
    }
    std::uint32_t table = 0;
    std::uint32_t windowTokenA = 0;
    std::uint32_t windowTokenB = 0;
    std::uint32_t npc = 0;
    std::uint32_t busy = 0;
    if (!ReadAt(shop, table) || table != 0x00AFE110 || !ReadAt(shop + 0x18, windowTokenA)
        || windowTokenA != request.windowTokenA || !ReadAt(shop + 0x5C, windowTokenB)
        || windowTokenB != request.windowTokenB || !ReadAt(shop + 0xBC, npc) || npc != request.npc
        || !ReadAt(shop + 0xFC, busy) || busy != 0) {
        reason = "shop_state_changed";
        return false;
    }
    if (request.direction == BeiDouBridge::NativeShopAction::Direction::Sell) {
        const auto group = request.item / 10000;
        if ((group == 207 || group == 233) && !(wholeSlot && request.ammoGroup)) {
            reason = "shop_sell_price_unsupported";
            return false;
        }
        std::uint32_t sellTabControl = 0;
        std::uint32_t originalSellTab = 0;
        if (!ReadAt(shop + 0xA4, sellTabControl) || !sellTabControl || !ReadAt(sellTabControl + 0x3C, originalSellTab)
            || originalSellTab >= 5) {
            reason = "shop_sell_tab_unavailable";
            return false;
        }
        restoreSellTab = originalSellTab;
        const auto restoreSellList = [&]() {
            nativeShopBuildSellItems(reinterpret_cast<void*>(shop), static_cast<int>(originalSellTab + 1),
                                     reinterpret_cast<void*>(shop + 0xD4));
        };
        nativeShopBuildSellItems(reinterpret_cast<void*>(shop), static_cast<int>(request.item / 1000000),
                                 reinterpret_cast<void*>(shop + 0xD4));
        std::uint32_t array = 0;
        std::uint32_t length = 0;
        if (!ReadAt(shop + 0xD4, array) || !array || !ReadAt(array - 4, length) || length > 4096) {
            restoreSellList();
            reason = "shop_sell_list_unavailable";
            return false;
        }
        std::uint32_t matches = 0;
        for (std::uint32_t index = 0; index < length; ++index) {
            const auto record = array + index * 0x48;
            std::uint32_t item = 0;
            try {
                item = NativeObservation::SecureValue(record);
            } catch (const NativeObservation::ReadError&) {
                restoreSellList();
                reason = "shop_sell_item_unavailable";
                return false;
            }
            std::int32_t slot = 0;
            std::int32_t price = 0;
            std::int32_t quantity = 0;
            if (!ReadAt(record + 0x0C, slot) || !ReadAt(record + 0x18, price) || !ReadAt(record + 0x34, quantity)) {
                restoreSellList();
                reason = "shop_sell_item_unavailable";
                return false;
            }
            if (item == request.item && slot == static_cast<std::int32_t>(request.target)) {
                ++matches;
                if (price < 0 || quantity < static_cast<std::int32_t>(request.count)
                    || (wholeSlot && quantity != static_cast<std::int32_t>(request.count))) {
                    restoreSellList();
                    reason = "shop_sell_item_changed";
                    return false;
                }
                quote = static_cast<std::uint32_t>(price);
            }
        }
        if (matches != 1) {
            restoreSellList();
            reason = "shop_sell_item_changed";
            return false;
        }
        std::uint32_t currentTable = 0;
        std::uint32_t currentWindowTokenA = 0;
        std::uint32_t currentWindowTokenB = 0;
        std::uint32_t currentNpc = 0;
        std::uint32_t currentBusy = 0;
        if (!ReadAt(shop, currentTable) || currentTable != 0x00AFE110 || !ReadAt(shop + 0x18, currentWindowTokenA)
            || currentWindowTokenA != request.windowTokenA || !ReadAt(shop + 0x5C, currentWindowTokenB)
            || currentWindowTokenB != request.windowTokenB || !ReadAt(shop + 0xBC, currentNpc)
            || currentNpc != request.npc || !ReadAt(shop + 0xFC, currentBusy) || currentBusy != 0) {
            restoreSellList();
            reason = "shop_state_changed";
            return false;
        }
        if (BeiDouBridge::NativeShopAction::ExceedsProceedsLimit(request, quote)) {
            restoreSellList();
            reason = "shop_sell_proceeds_limit";
            return false;
        }
        return true;
    }
    std::uint32_t tabControl = 0;
    std::uint32_t tab = 0;
    std::uint32_t array = 0;
    std::uint32_t length = 0;
    if (!ReadAt(shop + 0x9C, tabControl) || !tabControl || !ReadAt(tabControl + 0x3C, tab) || tab > 1
        || tab != request.buyTab || !ReadAt(shop + (tab == 0 ? 0xC4 : 0xC8), array) || array < 4
        || !ReadAt(array - 4, length)
        || !BeiDouBridge::NativeShopAction::ValidBuyList(request.buyTab, tab, array, length, request.target, 0x48)) {
        reason = "shop_buy_list_changed";
        return false;
    }
    const auto record = array + request.target * 0x48;
    std::uint32_t item = 0;
    std::uint32_t price = 0;
    std::uint32_t maximum = 0;
    std::uint32_t bundle = 0;
    try {
        item = NativeObservation::SecureValue(record);
    } catch (const NativeObservation::ReadError&) {
        reason = "shop_buy_item_unavailable";
        return false;
    }
    if (!ReadAt(record + 0x18, price) || !ReadAt(record + 0x30, maximum) || !ReadAt(record + 0x38, bundle)
        || item != request.item || price != request.price || bundle > 1 || (maximum != 0 && request.count > maximum)) {
        reason = "shop_buy_item_changed";
        return false;
    }
    quote = request.price;
    return true;
}

template <class BeforeSend>
bool SendNativeShop(const BeiDouBridge::NativeShopAction::Request& request, const char*& reason,
                    std::uint32_t restoreSellTab, const BeforeSend& beforeSend) {
    const auto restoreSellList = [&]() {
        if (request.direction != BeiDouBridge::NativeShopAction::Direction::Sell || restoreSellTab >= 5) return;
        std::uint32_t tabControl = 0;
        if (ReadAt(request.window + 0xA4, tabControl) && tabControl) WriteAt(tabControl + 0x3C, restoreSellTab);
        nativeShopBuildSellItems(reinterpret_cast<void*>(request.window), static_cast<int>(restoreSellTab + 1),
                                 reinterpret_cast<void*>(request.window + 0xD4));
    };
    auto packetRequest = request;
    if (request.direction == BeiDouBridge::NativeShopAction::Direction::Buy && request.buyTab == 1) {
        std::uint32_t mapping = 0, length = 0, mapped = 0, tabControl = 0, tab = 0;
        if (!ReadAt(request.window + 0x9C, tabControl) || !tabControl || !ReadAt(tabControl + 0x3C, tab)
            || tab != request.buyTab || !ReadAt(request.window + 0xCC, mapping) || mapping < 4
            || !ReadAt(mapping - 4, length)
            || !BeiDouBridge::NativeShopAction::ValidBuyList(request.buyTab, tab, mapping, length, request.target, 4)
            || !ReadAt(mapping + request.target * 4, mapped)
            || !BeiDouBridge::NativeShopAction::MappedBuyTarget(request, tab, mapped, packetRequest)) {
            reason = "shop_buy_mapping_unavailable";
            return false;
        }
        std::uint32_t source = 0, sourceLength = 0, originalItem = 0;
        std::uint32_t originalPrice = 0;
        if (!ReadAt(request.window + 0xC4, source) || source < 4 || !ReadAt(source - 4, sourceLength)
            || !BeiDouBridge::NativeShopAction::ValidBuyList(0, 0, source, sourceLength, mapped, 0x48)) {
            reason = "shop_buy_mapping_unavailable";
            return false;
        }
        try {
            originalItem = NativeObservation::SecureValue(source + mapped * 0x48);
        } catch (const NativeObservation::ReadError&) {
            reason = "shop_buy_mapping_unavailable";
            return false;
        }
        if (!ReadAt(source + mapped * 0x48 + 0x18, originalPrice) || originalItem != request.item
            || originalPrice != request.price) {
            reason = "shop_buy_mapping_changed";
            return false;
        }
    }
    std::vector<unsigned char> payload;
    if (!BeiDouBridge::NativeShopAction::Payload(packetRequest, payload)) {
        restoreSellList();
        reason = "shop_packet_invalid";
        return false;
    }
    std::uint32_t socket = 0;
    std::uint32_t manager = 0;
    std::uint32_t focused = 0;
    if (!ReadAt(0x00BE7914, socket) || !socket) {
        restoreSellList();
        reason = "shop_socket_unavailable";
        return false;
    }
    if (!ReadAt(0x00BEC20C, manager) || !manager || !ReadAt(manager + 0x80, focused) || focused != request.window) {
        restoreSellList();
        reason = "shop_window_not_focused";
        return false;
    }
    if (request.direction == BeiDouBridge::NativeShopAction::Direction::Buy) {
        if (!WriteAt(request.window + 0xF0, request.target)) {
            reason = "shop_buy_selection_unavailable";
            return false;
        }
    } else {
        std::uint32_t array = 0;
        std::uint32_t length = 0;
        std::uint32_t selection = 0;
        std::uint32_t matches = 0;
        if (!ReadAt(request.window + 0xD4, array) || !array || !ReadAt(array - 4, length) || length > 4096) {
            restoreSellList();
            reason = "shop_sell_selection_unavailable";
            return false;
        }
        for (std::uint32_t index = 0; index < length; ++index) {
            const auto record = array + index * 0x48;
            try {
                std::int32_t slot = 0;
                if (NativeObservation::SecureValue(record) == request.item && ReadAt(record + 0x0C, slot)
                    && slot == static_cast<std::int32_t>(request.target)) {
                    selection = index;
                    ++matches;
                }
            } catch (const NativeObservation::ReadError&) {
                restoreSellList();
                reason = "shop_sell_selection_unavailable";
                return false;
            }
        }
        std::uint32_t tabControl = 0;
        const auto tab = request.item / 1000000 - 1;
        if (matches != 1 || !ReadAt(request.window + 0xA4, tabControl) || !tabControl
            || !WriteAt(tabControl + 0x3C, tab) || !WriteAt(request.window + 0xF4, selection)) {
            restoreSellList();
            reason = "shop_sell_selection_unavailable";
            return false;
        }
    }
    if (!beforeSend()) {
        restoreSellList();
        return false;
    }
    NativeShopPacket packet{0, {payload.data()}, static_cast<unsigned long>(payload.size()), 0, 0};
    nativeShopSend(reinterpret_cast<void*>(socket), nullptr, &packet);
    const std::uint32_t busy = 1;
    bool stateUpdated = WriteAt(request.window + 0xFC, busy);
    if (request.direction == BeiDouBridge::NativeShopAction::Direction::Buy) {
        const auto inventoryType = request.item / 1000000;
        stateUpdated = WriteAt(request.window + 0xF8, inventoryType) && stateUpdated;
        nativeShopBuildSellItems(reinterpret_cast<void*>(request.window), static_cast<int>(inventoryType),
                                 reinterpret_cast<void*>(request.window + 0xD8));
    }
    reason = stateUpdated ? "shop_packet_sent" : "shop_packet_sent_state_unknown";
    return true;
}

// Native AutoAp entry points; the modal hook is installed only after a request.
using NativeStatButton = void(__thiscall*)(void*, int);
using NativeAutoApWorkflow = void(__thiscall*)(void*, int);
using NativeModal = int(__thiscall*)(void*);
auto originalNativeModal = reinterpret_cast<NativeModal>(0x004EDBA1);

enum class NativeAutoApHash { Match, Mismatch, Unavailable };

NativeAutoApHash NativeAutoApExecutableMatches() {
    const std::array<unsigned char, 32> expected{{0x11, 0x98, 0xfa, 0x57, 0xca, 0x5a, 0x7c, 0x48, 0x9b, 0xae, 0x43,
                                                  0xec, 0x13, 0xc6, 0x96, 0x81, 0xd9, 0xca, 0xbe, 0x0f, 0x96, 0x76,
                                                  0x2f, 0x3d, 0xc0, 0x35, 0x7f, 0xac, 0xf2, 0xe7, 0xd4, 0xdf}};
    const HMODULE library = LoadLibraryExW(L"bcrypt.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!library) return NativeAutoApHash::Unavailable;
    const auto open = reinterpret_cast<decltype(&BCryptOpenAlgorithmProvider)>(
        GetProcAddress(library, "BCryptOpenAlgorithmProvider"));
    const auto property = reinterpret_cast<decltype(&BCryptGetProperty)>(GetProcAddress(library, "BCryptGetProperty"));
    const auto create = reinterpret_cast<decltype(&BCryptCreateHash)>(GetProcAddress(library, "BCryptCreateHash"));
    const auto update = reinterpret_cast<decltype(&BCryptHashData)>(GetProcAddress(library, "BCryptHashData"));
    const auto finish = reinterpret_cast<decltype(&BCryptFinishHash)>(GetProcAddress(library, "BCryptFinishHash"));
    const auto destroy = reinterpret_cast<decltype(&BCryptDestroyHash)>(GetProcAddress(library, "BCryptDestroyHash"));
    const auto close = reinterpret_cast<decltype(&BCryptCloseAlgorithmProvider)>(
        GetProcAddress(library, "BCryptCloseAlgorithmProvider"));
    std::array<wchar_t, 32768> path{};
    const DWORD length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    HANDLE file = INVALID_HANDLE_VALUE;
    if (length != 0 && length < path.size())
        file = CreateFileW(path.data(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    BCRYPT_ALG_HANDLE algorithm = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    DWORD objectLength = 0, returned = 0;
    std::array<unsigned char, 32> digest{};
    bool ok = open && property && create && update && finish && destroy && close && file != INVALID_HANDLE_VALUE;
    if (ok) ok = open(&algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, 0) >= 0;
    if (ok)
        ok = property(algorithm, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&objectLength), sizeof(objectLength),
                      &returned, 0)
                 >= 0
             && returned == sizeof(objectLength);
    auto* object = ok ? static_cast<unsigned char*>(HeapAlloc(GetProcessHeap(), 0, objectLength)) : nullptr;
    if (ok) ok = object != nullptr;
    if (ok) ok = create(algorithm, &hash, object, objectLength, nullptr, 0, 0) >= 0;
    std::array<unsigned char, 65536> buffer{};
    while (ok) {
        DWORD count = 0;
        if (!ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size()), &count, nullptr)) {
            ok = false;
            break;
        }
        if (count == 0) break;
        ok = update(hash, buffer.data(), count, 0) >= 0;
    }
    if (ok) ok = finish(hash, digest.data(), static_cast<ULONG>(digest.size()), 0) >= 0;
    if (hash) destroy(hash);
    if (object) HeapFree(GetProcessHeap(), 0, object);
    if (algorithm) close(algorithm, 0);
    if (file != INVALID_HANDLE_VALUE && !CloseHandle(file)) ok = false;
    if (!FreeLibrary(library)) ok = false;
    if (!ok) return NativeAutoApHash::Unavailable;
    return digest == expected ? NativeAutoApHash::Match : NativeAutoApHash::Mismatch;
}

int __fastcall NativeAutoApModalHook(void* object, void*) {
    const auto caller = reinterpret_cast<std::uintptr_t>(_ReturnAddress());
    const bool bound = nativeAutoApActive && !nativeAutoApModal && caller == 0x00992EB1;
    if (bound) nativeAutoApModal = reinterpret_cast<std::uintptr_t>(object);

    struct ModalGuard {
        bool bound;

        ~ModalGuard() {
            if (bound) nativeAutoApModal = 0;
        }
    } guard{bound};

    const int result = originalNativeModal(object);
    if (bound) nativeAutoApModalResult = result;
    return result;
}

BeiDouBridge::NativeActionState CaptureNativeAction(std::uintptr_t user) {
    return BeiDouBridge::ReadNativeActionState(
        user, [](std::uintptr_t address, std::uint32_t& value) { return ReadAt(address, value); });
}

BeiDouBridge::NativeRepeatSettings CaptureNativeRepeat() {
    std::uint32_t input = 0;
    if (!ReadAt(0x00BEC33C, input)) return {};
    return BeiDouBridge::ReadNativeRepeatSettings(
        input, [](std::uintptr_t address, std::uint32_t& value) { return ReadAt(address, value); });
}

const MapleControl::Value& Member(const MapleControl::Value& object, const std::string& name) {
    for (const auto& entry : object.Members())
        if (entry.first == name) return entry.second;
    static const MapleControl::Value unknown;
    return unknown;
}

std::string Quote(const std::string& text) {
    std::ostringstream out;
    out << '"';
    for (unsigned char byte : text) {
        if (byte == '"' || byte == '\\')
            out << '\\' << byte;
        else if (byte < 0x20) {
            out << "\\u00" << std::hex << std::setw(2) << std::setfill('0') << static_cast<unsigned int>(byte)
                << std::dec;
        } else
            out << byte;
    }
    out << '"';
    return out.str();
}

std::string Utf8Name(const char* name, int length) {
    const int wideLength = MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, name, length, nullptr, 0);
    if (wideLength == 0) return {};
    std::wstring wide(wideLength, L'\0');
    MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, name, length, &wide[0], wideLength);
    const int utf8Length = WideCharToMultiByte(CP_UTF8, 0, wide.data(), wideLength, nullptr, 0, nullptr, nullptr);
    std::string result(utf8Length, '\0');
    if (utf8Length != 0)
        WideCharToMultiByte(CP_UTF8, 0, wide.data(), wideLength, &result[0], utf8Length, nullptr, nullptr);
    return result;
}

bool SecureValue(std::uintptr_t address, std::uint32_t& map) {
    std::array<unsigned char, 12> guards{};
    if (!ReadAt(address, guards)) return false;
    std::uint32_t pointer = 0;
    std::memcpy(&pointer, guards.data() + 8, sizeof(pointer));
    std::array<unsigned char, 10> encrypted{};
    if (!ReadAt(pointer, encrypted)) return false;
    unsigned char key = encrypted[4];
    std::uint16_t checksum = 0x9A65;
    map = 0;
    for (unsigned int index = 0; index < 4; ++index) {
        if (key == 0) key = 42;
        map |= static_cast<std::uint32_t>(encrypted[index] ^ key) << (index * 8);
        key = static_cast<unsigned char>(key + encrypted[index] + 42);
        checksum = static_cast<std::uint16_t>((checksum << 3) | ((checksum >> 13) + key));
    }
    std::uint16_t expected = 0;
    std::memcpy(&expected, encrypted.data() + 8, sizeof(expected));
    return guards[0] == encrypted[5] && guards[4] == encrypted[6] && checksum == expected;
}

bool SecureInteger(std::uintptr_t address, std::uint32_t& value) {
    std::array<std::uint32_t, 3> data{};
    if (!ReadAt(address, data)) return false;
    const std::uint32_t mixed = data[0] ^ 0xBAADF00D;
    const std::uint32_t checksum = data[1] + ((mixed >> 5) | (mixed << 27));
    value = data[0] ^ ((data[1] << 5) | (data[1] >> 27));
    return checksum == data[2];
}

bool ValidateNativeEquip(const BeiDouBridge::NativeEquipAction::Admission& admission, std::uint32_t& context,
                         const char*& reason) {
    const auto& source = admission.source;
    std::uint32_t character = 0, array = 0, count = 0, item = 0, table = 0, identifier = 0;
    if (source.instance != instanceId || source.run != runId || source.character != previousState.character.id
        || source.scene != sceneGeneration || source.inventoryType != 1 || source.slot <= 0
        || !ReadAt(0x00BE7918, context) || context == 0 || !ReadAt(context + 0x20B8, character) || character == 0
        || character != currentNative.stats || !ReadAt(character, identifier) || identifier != source.character) {
        reason = "equip_identity_changed";
        return false;
    }
    if (!ReadAt(character + 0x44B, array) || array == 0 || !ReadAt(array - 4, count) || count == 0 || count > 257
        || static_cast<std::uint32_t>(source.slot) >= count || !ReadAt(array + source.slot * 8 + 4, item)
        || item != source.object || !ReadAt(item, table) || table != BeiDouBridge::NativeEquipment::Vtable
        || !SecureValue(item + 0x0C, identifier) || identifier == 0) {
        reason = "equip_source_changed";
        return false;
    }
    BeiDouBridge::NativeEquipment::Instance instance;
    const auto read = [](std::uintptr_t address, void* output, std::size_t size) {
        SIZE_T copied = 0;
        return ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), output, size, &copied)
               && copied == size;
    };
    if (!BeiDouBridge::NativeEquipment::Capture(item, identifier, read, instance)
        || BeiDouBridge::NativeEquipment::Fingerprint(instance) != source.fingerprint || !instance.Ordinary()) {
        reason = "equip_instance_changed";
        return false;
    }
    unsigned char gender = 0;
    if (!ReadAt(character + 0x11, gender) || gender > 1) {
        reason = "equip_character_unavailable";
        return false;
    }
    const auto accepts = reinterpret_cast<int(__cdecl*)(int, int, int)>(0x00460358);
    int compatible = 0;
    std::int32_t unique = 0;
    for (int body = 1; body <= 51; ++body)
        if (accepts(identifier, body, gender)) {
            ++compatible;
            unique = -body;
        }
    if (compatible != 1 || unique != admission.destination) {
        reason = compatible == 0 ? "equip_destination_incompatible" : "equip_destination_ambiguous";
        return false;
    }
    std::uint32_t verifyArray = 0, verifyItem = 0, verifyTable = 0, verifyIdentifier = 0, verifyContext = 0,
                  verifyCharacter = 0;
    if (!ReadAt(0x00BE7918, verifyContext) || verifyContext != context || !ReadAt(context + 0x20B8, verifyCharacter)
        || verifyCharacter != character || !ReadAt(character + 0x44B, verifyArray) || verifyArray != array
        || !ReadAt(array + source.slot * 8 + 4, verifyItem) || verifyItem != item || !ReadAt(item, verifyTable)
        || verifyTable != table || !SecureValue(item + 0x0C, verifyIdentifier) || verifyIdentifier != identifier) {
        reason = "equip_source_changed";
        return false;
    }
    return true;
}

// V17 MobPool routes the server's 0xFA HP percentage to the actual CMob.
// The original decoder stores its byte at +0x520; the later global boss HP
// renderer accepts a template ID and cannot identify an instance.
using MobHpUpdate = void(__thiscall*)(void*, void*);
auto originalMobHpUpdate = reinterpret_cast<MobHpUpdate>(0x0066D639);
// Both the original mob dispatcher and scene observation run on the game thread.
thread_local BeiDouBridge::NativeMobHp mobHp;
thread_local std::uint64_t mobListSample = 0;

// Valid only within the same game-thread capture and script step.
struct MobTrajectoryIdentity {
    std::uint32_t id, address, position;
};

thread_local std::vector<MobTrajectoryIdentity> trajectoryMobs;
thread_local std::uint32_t trajectoryPool = 0;
thread_local bool trajectoryGameThread = false;

// Read the same V17 facts as CMob::GetBodyRect(RECT*, TRUE) at 0x00664559,
// without calling into the client for each mob in every scene capture.
bool CaptureMobAttackRect(std::uint32_t object, std::uint32_t entry, MapleControl::Monster& monster) {
    std::int32_t useFirst = 0;
    std::uint32_t action = 0;
    std::array<RECT, 2> local{};
    std::array<POINT, 2> positions{};
    if (!entry || !ReadAt(entry + 0x1A0, useFirst) || (!useFirst && !SecureInteger(object + 0x3B4, action))
        || !ReadAt(object + 0x40C, local) || IsRectEmpty(&local[0]) || !ReadAt(object + 0x510, positions))
        return false;
    // 0x00663FE2 returns true on the template override or the low bit of the secure action value.
    const auto& rect = local[useFirst || (action & 1) ? 0 : 1];
    if (IsRectEmpty(&rect)) return false;
    RECT current = rect, next = rect, total{};
    OffsetRect(&current, positions[0].x, positions[0].y);
    OffsetRect(&next, positions[1].x, positions[1].y);
    if (!UnionRect(&total, &current, &next)) return false;
    monster.attackRect = {total.left, total.top, total.right, total.bottom};
    return true;
}

void __fastcall MobHpUpdateHook(void* object, void*, void* packet) {
    originalMobHpUpdate(object, packet);
    const auto address = static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(object));
    std::uint32_t objectId = 0, percent = 0, context = 0;
    BeiDouBridge::NativeMobHp::Scene scene{};
    if (ReadAt(0x00BEDED4, scene[0]) && scene[0] != 0 && ReadAt(0x00BEBF98, scene[1]) && ReadAt(0x00BE7918, context)
        && context != 0 && ReadAt(context + 0x20B8, scene[2]) && SecureValue(scene[0] + 0x138, scene[3])
        && SecureInteger(address + 0x17C, objectId) && ReadAt(address + 0x520, percent))
        mobHp.Record(scene, address, objectId, percent);
}

bool CaptureMonsters(std::vector<MapleControl::Monster>& monsters, bool retainTrajectoryTargets) {
    std::uint32_t pool = 0;
    std::uint32_t vtable = 0;
    std::array<std::uint32_t, 3> membership{};
    if (!ReadAt(0x00BEBFA4, pool) || pool == 0 || !ReadAt(pool, vtable) || vtable != 0x00AF8378
        || !ReadAt(pool + 0x24, membership) || membership[0] > 512)
        return false;
    auto position = membership[1];
    const auto sample = ++mobListSample;
    const auto attackRectAvailable =
        MatchesCode(0x00664559, std::array<unsigned char, 16>{0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x14, 0x53, 0x56, 0x8B,
                                                              0xD9, 0x8D, 0xB3, 0x0C, 0x04, 0x00, 0x00});
    while (position != 0 && monsters.size() < membership[0]) {
        std::uint32_t object = 0;
        std::array<std::uint32_t, 3> vtables{};
        std::array<int, 2> coordinates{};
        std::uint32_t entry = 0;
        MapleControl::Monster monster;
        std::uint32_t activeValue = 0;
        if (!ReadAt(position + 4, object) || object == 0 || !ReadAt(object, vtables)
            || vtables != std::array<std::uint32_t, 3>{0x00AF8270, 0x00AF824C, 0x00AF8248}
            || !ReadAt(object + 0x510, coordinates) || !SecureInteger(object + 0x17C, monster.objectId)
            || !SecureInteger(object + 0x124, activeValue) || !ReadAt(object + 0x188, entry))
            return false;
        monster.SetPosition(coordinates[0], coordinates[1]);
        monster.velocity = NativeMotion::CaptureVelocity(NativeMotion::EntityKind::Mob, object);
        monster.active = activeValue != 0;
        if (monster.active && attackRectAvailable) {
            monster.attackRectKnown = CaptureMobAttackRect(object, entry, monster);
            if (retainTrajectoryTargets && monster.attackRectKnown)
                trajectoryMobs.push_back({monster.objectId, object, position});
        }
        if (entry != 0) {
            if (!SecureInteger(entry + 0x0C, monster.templateId)) return false;
            monster.templateKnown = true;
            std::uint32_t name = 0;
            std::uint32_t nameLength = 0;
            if (ReadAt(entry + 0x30, name) && name != 0 && ReadAt(name - 4, nameLength) && nameLength > 0
                && nameLength <= 512) {
                std::array<char, 513> bytes{};
                SIZE_T read = 0;
                if (ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(name), bytes.data(),
                                      nameLength + 1, &read)
                    && read == nameLength + 1 && bytes[nameLength] == 0)
                    monster.name = Utf8Name(bytes.data(), static_cast<int>(nameLength));
            }
        }
        const auto hp = mobHp.Find(object, monster.objectId, sample);
        monster.hpPercent = hp.percent;
        monster.hpSequence = hp.sequence;
        monsters.push_back(monster);
        std::uint32_t node = 0;
        if (!ReadAt(position - 12, node)) return false;
        position = node == 0 ? 0 : node + 16;
    }
    std::uint32_t currentPool = 0;
    std::array<std::uint32_t, 3> after{};
    const bool complete = position == 0 && monsters.size() == membership[0] && ReadAt(0x00BEBFA4, currentPool)
                          && currentPool == pool && ReadAt(pool + 0x24, after) && after == membership;
    if (complete) {
        if (retainTrajectoryTargets) trajectoryPool = pool;
        mobHp.Prune(sample);
    }
    return complete;
}

MapleControl::Fact BeiDouTickAdapter::AttackTerrain(std::uint32_t skill, std::uint32_t object, bool facingLeft,
                                                    std::int32_t farDistance) const {
    using MapleControl::Fact;
    using namespace BeiDouBridge::NativeHuntTrajectory;
    if (!trajectoryGameThread || !trajectoryPool || !previousState.ready) return Fact::Unknown;
    const bool magic = MagicBulletSkill(skill, farDistance);
    const auto& profile = previousState.character.attackProfile;
    // The ray uses the current origin and foothold. The avatar's movement animation is not a cast gate.
    const bool physical = profile.known && previousState.onGround == Fact::True
                          && ValidPhysicalFarDistance(profile.weaponId, skill, farDistance);
    if (!magic && !physical) return Fact::Unknown;
    const auto target = std::find_if(trajectoryMobs.begin(), trajectoryMobs.end(),
                                     [object](const auto& row) { return row.id == object; });
    std::uint32_t pool = 0, field = 0, id = 0, active = 0;
    if (target == trajectoryMobs.end() || !ReadAt(0x00BEDED4, field) || field != currentNative.field
        || !ReadAt(kMobPoolGlobal, pool) || pool != trajectoryPool || !SecureInteger(target->address + 0x17C, id)
        || id != object || !SecureInteger(target->address + 0x124, active) || !active)
        return Fact::Unknown;
    static const bool matched = NativeAutoApExecutableMatches() == NativeAutoApHash::Match;
    const Context context{matched, trajectoryGameThread};
    const auto direction = facingLeft ? Direction::Left : Direction::Right;
    const auto read = [](auto address, auto& output) { return ReadAt(address, output); };
    const auto status = magic ? EvaluateMagicBullet(context, currentNative.user, target->address, target->position,
                                                    direction, read, ReadCurrentMobRect, InvokeOriginal)
                                    .status
                              : EvaluatePhysicalProjectile(context, currentNative.user, target->address,
                                                           target->position, profile.weaponId, skill, farDistance,
                                                           direction, read, ReadCurrentMobRect, InvokeOriginal)
                                    .status;
    if (status == Status::Clear) return Fact::True;
    if (status == Status::Blocked) return Fact::False;
    return Fact::Unknown;
}

bool CaptureDrops(std::vector<MapleControl::Drop>& drops) {
    std::uint32_t pool = 0;
    std::uint32_t vtable = 0;
    std::array<std::uint32_t, 3> membership{};
    if (!ReadAt(0x00BED6AC, pool) || pool == 0 || !ReadAt(pool, vtable) || vtable != 0x00AF3700
        || !ReadAt(pool + 0x28, membership) || membership[0] > 512)
        return false;
    auto position = membership[1];
    while (position != 0 && drops.size() < membership[0]) {
        std::uint32_t object = 0;
        std::uint32_t money = 0;
        std::uint32_t value = 0;
        std::uint32_t landed = 0;
        std::uint32_t x = 0;
        std::uint32_t y = 0;
        MapleControl::Drop drop;
        if (!ReadAt(position + 4, object) || object == 0 || !ReadAt(object + 0x20, drop.objectId)
            || !ReadAt(object + 0x30, money) || !ReadAt(object + 0x34, value) || !ReadAt(object + 0x48, landed)
            || !SecureValue(object + 0x74, x) || !SecureValue(object + 0x68, y))
            return false;
        drop.SetPosition(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y));
        drop.positionSource = MapleControl::MovableObject::PositionSource::NativeDropDestination;
        drop.itemKnown = money == 0;
        drop.itemId = money == 0 ? value : 0;
        drop.moneyKnown = money != 0;
        drop.money = money != 0 ? value : 0;
        drop.landed = landed == 3 ? MapleControl::Fact::True : MapleControl::Fact::False;
        drops.push_back(drop);
        std::uint32_t node = 0;
        if (!ReadAt(position - 12, node)) return false;
        position = node == 0 ? 0 : node + 16;
    }
    std::uint32_t currentPool = 0;
    std::array<std::uint32_t, 3> after{};
    return position == 0 && drops.size() == membership[0] && ReadAt(0x00BED6AC, currentPool) && currentPool == pool
           && ReadAt(pool + 0x28, after) && after == membership;
}

bool CaptureInventory(std::uint32_t stats, std::vector<MapleControl::Item>& inventory) {
    for (int type = 1; type <= 5; ++type) {
        std::uint32_t array = 0;
        std::uint32_t length = 0;
        if (!ReadAt(stats + 0x447 + type * 4, array) || array == 0 || !ReadAt(array - 4, length) || length == 0
            || length > 257)
            return false;
        for (std::uint32_t slot = 1; slot < length; ++slot) {
            std::uint32_t object = 0;
            if (!ReadAt(array + slot * 8 + 4, object)) return false;
            if (object == 0) continue;
            std::uint32_t vtable = 0;
            MapleControl::Item item;
            item.inventoryType = type;
            item.slot = static_cast<int>(slot);
            if (!ReadAt(object, vtable) || (vtable != 0x00AF310C && vtable != 0x00AF318C && vtable != 0x00AF3204)
                || !SecureValue(object + 0x0C, item.itemId))
                return false;
            if (vtable == 0x00AF310C) {
                item.quantity = 1;
                item.quantityKnown = true;
            } else if (vtable == 0x00AF318C) {
                item.stackObject = object;
                std::array<unsigned char, 8> data{};
                if (!ReadAt(object + 0x28, data)) return false;
                std::uint32_t checksum = 0xBAADF00D;
                for (unsigned int index = 0; index < 2; ++index) {
                    const auto mixed = data[index] ^ checksum;
                    checksum = data[index + 2] + ((mixed >> 5) | (mixed << 27));
                }
                std::uint32_t expected = 0;
                std::memcpy(&expected, data.data() + 4, sizeof(expected));
                if (checksum != expected) return false;
                item.quantity = (data[0] ^ data[2]) | ((data[1] ^ data[3]) << 8);
                item.quantityKnown = true;
            }
            inventory.push_back(item);
        }
    }
    return true;
}

std::uint64_t UnixMilliseconds() {
    FILETIME fileTime{};
    GetSystemTimeAsFileTime(&fileTime);
    const auto ticks = (static_cast<std::uint64_t>(fileTime.dwHighDateTime) << 32) | fileTime.dwLowDateTime;
    return (ticks - 116444736000000000ULL) / 10000;
}

bool BindingKey(BeiDouBridge::NativeBindingType type, std::uint32_t id, unsigned int& key, std::string& error) {
    std::uint32_t mapped = 0;
    std::uint32_t input = 0;
    std::uint32_t vtable = 0;
    std::array<unsigned char, 89 * 5> table{};
    if (!ReadAt(0x00BED5A0, mapped) || mapped == 0 || !ReadAt(mapped, vtable) || vtable != 0x00AF5650
        || !ReadAt(mapped + 4, table) || !ReadAt(0x00BEC33C, input) || input == 0) {
        error = "native_binding_unavailable";
        return false;
    }
    if (BeiDouBridge::FindNativeBinding(table, type, id, key, [input](unsigned scan, unsigned int& value) {
            return ReadAt(input + 0x424 + scan * 4, value);
        }))
        return true;
    error = "unsupported: native_action_not_bound";
    return false;
}

MapleControl::State CaptureState(NativeContext& native, bool retainTrajectoryTargets = false) {
    MapleControl::State state;
    ReadAt(0x00BEDED4, native.field);
    std::uint32_t stageType = 0;
    native.loginStage = native.field != 0 && ReadAt(native.field, stageType) && stageType == 0x00AF6B24;
    if (native.field != 0) state.mapKnown = SecureValue(native.field + 0x138, state.mapId);
    std::uint32_t context = 0;
    if (ReadAt(0x00BE7918, context) && context != 0 && ReadAt(context + 0x20B8, native.stats) && native.stats != 0) {
        std::array<unsigned char, 0x100> data{};
        if (ReadAt(native.stats, data)) {
            std::memcpy(&state.character.id, data.data(), sizeof(state.character.id));
            int nameLength = 0;
            while (nameLength < 13 && data[4 + nameLength] != 0) ++nameLength;
            state.character.name = Utf8Name(reinterpret_cast<const char*>(data.data() + 4), nameLength);
            const std::array<unsigned int, 13> offsets{0x33, 0x39, 0x41, 0x49, 0x51, 0x59, 0x61,
                                                       0x69, 0x71, 0x79, 0x81, 0x89, 0x91};
            state.characterKnown = true;
            for (unsigned int field = 0; field < offsets.size(); ++field) {
                const unsigned int size = field == 0 ? 1 : field == 12 ? 4 : 2;
                const unsigned int offset = offsets[field];
                std::uint32_t checksum = 0xBAADF00D;
                std::uint32_t value = 0;
                if (size == 4) {
                    std::uint32_t key = 0;
                    std::uint32_t encrypted = 0;
                    std::memcpy(&key, data.data() + offset, sizeof(key));
                    std::memcpy(&encrypted, data.data() + offset + 4, sizeof(encrypted));
                    value = key ^ ((encrypted << 5) | (encrypted >> 27));
                    const std::uint32_t mixed = key ^ checksum;
                    checksum = encrypted + ((mixed >> 5) | (mixed << 27));
                } else
                    for (unsigned int index = 0; index < size; ++index) {
                        const unsigned char key = data[offset + index];
                        const unsigned char encrypted = data[offset + size + index];
                        const std::uint32_t mixed = key ^ checksum;
                        checksum = encrypted + ((mixed >> 5) | (mixed << 27));
                        value |= static_cast<std::uint32_t>(key ^ encrypted) << (index * 8);
                    }
                std::uint32_t expected = 0;
                std::memcpy(&expected, data.data() + offset + size * 2, sizeof(expected));
                if (checksum != expected) state.characterKnown = false;
                state.character.values[field] = value;
            }
            // CharacterData stores the server/base maxima. The V17 stat window reads
            // CWvsContext::m_basicStat at +0x20BC instead; those authenticated values
            // already include the client-applied equipment and skill contributions.
            std::uint32_t effectiveMaxHp = 0;
            std::uint32_t effectiveMaxMp = 0;
            if (!SecureInteger(context + 0x20BC + 0x60, effectiveMaxHp)
                || !SecureInteger(context + 0x20BC + 0x6C, effectiveMaxMp)) {
                state.characterKnown = false;
            } else {
                state.character.values[7] = effectiveMaxHp;
                state.character.values[9] = effectiveMaxMp;
            }
        }
    }
    if (ReadAt(0x00BEBF98, native.user) && native.user != 0) {
        std::array<std::uint32_t, 2> vtables{};
        std::array<int, 2> position{};
        state.positionKnown = ReadAt(native.user, vtables) && vtables[0] == 0x00B3D20C && vtables[1] == 0x00B3D1E8
                              && ReadAt(native.user + 0x116C, position);
        if (state.positionKnown) {
            state.x = position[0];
            state.y = position[1];
            std::uint32_t facing = 0;
            state.facingKnown = ReadAt(native.user + 0x570, facing);
            state.facingLeft = (facing & 1) != 0;
            const auto magicOriginFieldVerified =
                MatchesCode(0x00955CC3, std::array<unsigned char, 11>{0x8B, 0x87, 0x30, 0x1F, 0x00, 0x00, 0x83, 0xEE,
                                                                      0x1C, 0x85, 0xC0});
            std::uint32_t magicOrigin = 0;
            if (magicOriginFieldVerified && ReadAt(native.user + 0x1F30, magicOrigin))
                state.character.magicOriginIsCaster =
                    magicOrigin == 0 ? MapleControl::Fact::True : MapleControl::Fact::False;
            static const bool v17 = NativeAutoApExecutableMatches() == NativeAutoApHash::Match;
            if (v17) {
                state.dropGateOpen = BeiDouBridge::NativeDropAction::ReadGate(native.user, ReadAt<std::uint32_t>);
                const auto profile = BeiDouBridge::NativeWeaponAttackProfile::Capture(
                    native.user, [](std::uintptr_t address, auto& output) { return ReadAt(address, output); });
                if (profile.known)
                    state.character.attackProfile = {true, profile.weaponId, profile.family, profile.actionSet,
                                                     profile.moveAction};
            }
        }
    }
    if (state.characterKnown) {
        state.inventoryKnown = CaptureInventory(native.stats, state.inventory);
        if (!state.inventoryKnown) state.inventory.clear();
    }
    state.character.known.fill(state.characterKnown);
    state.inGame = !native.loginStage && !(native.field == 0 && native.stats == 0 && native.user == 0);
    state.transientScene = !state.inGame && !native.loginStage;
    state.ready = state.inGame && state.mapKnown && state.characterKnown && state.positionKnown;
    state.dead = BeiDouBridge::DeathFromState(state);
    if (state.positionKnown) state.character.SetPosition(state.x, state.y);
    state.characterUpdatesKnown = state.ready && updatedCharacter == native.user;
    state.characterUpdates = characterUpdates;
    if (state.ready) {
        // Reuse the whole record cached by the real character update; host frames
        // that do not advance the native step must not re-read a mixed pose.
        const auto& physics = NativeMotion::CachedLocalPhysics();
        if (state.characterUpdatesKnown && physics.user == native.user) state.character.physics = physics.pose;
        auto motion = NativeMotion::Capture(native.user);
        state.character.velocity = std::move(motion.velocity);
        state.character.movement = std::move(motion.movement);
        state.onGround = motion.onGround;
        // The grounding branch of Capture can be unreadable while the cached
        // local physics pose still carries the same native fact; do not publish
        // unknown when the validated pose already resolved it.
        if (state.onGround == MapleControl::Fact::Unknown && physics.user == native.user
            && physics.pose.onGround != MapleControl::Fact::Unknown)
            state.onGround = physics.pose.onGround;
        state.actionIdle = CaptureNativeAction(native.user).idle;
    }
    state.playersKnown = false;
    state.players.clear();
    state.playersComplete = MapleControl::Fact::Unknown;
    mobHp.Bind(state.ready ? BeiDouBridge::NativeMobHp::Scene{native.field, native.user, native.stats, state.mapId}
                           : BeiDouBridge::NativeMobHp::Scene{});
    if (state.ready) {
        using MapleControl::Fact;
        state.monstersKnown = CaptureMonsters(state.monsters, retainTrajectoryTargets);
        state.monstersComplete = state.monstersKnown ? Fact::True : Fact::False;
        if (!state.monstersKnown) state.monsters.clear();
        state.dropsKnown = CaptureDrops(state.drops);
        state.dropsComplete = state.dropsKnown ? Fact::True : Fact::False;
        if (!state.dropsKnown) state.drops.clear();
        try {
            NativeObservation::Players(state.players);
            state.playersKnown = true;
            state.playersComplete = MapleControl::Fact::True;
        } catch (const NativeObservation::ReadError&) {
            state.players.clear();
            state.playersComplete = MapleControl::Fact::False;
        }
        try {
            NativeObservation::Npcs(state.npcs);
            state.npcsKnown = true;
        } catch (const NativeObservation::ReadError&) {
            state.npcs.clear();
        }
    }
    // The ordinary bullet display list is not a proved complete Projectile
    // motion collection. Leave projectilesKnown/Complete unknown, not empty.
    return state;
}

enum class NativeNpcLookup { Matched, PoolUnavailable, PoolChanged, NpcUnavailable, NpcChanged };

struct NativeNpcAdmission {
    NativeNpcReference reference;
    BeiDouBridge::NativeShopLifecycle::NpcIdentity identity;
    std::uint32_t node = 0;
};

NativeNpcLookup ReadUniqueNativeNpc(const std::uint32_t object, const std::uint32_t npcTemplate,
                                    NativeNpcAdmission& admission) {
    std::uint32_t pool = 0;
    std::uint32_t table = 0;
    std::array<std::uint32_t, 3> membership{};
    if (!ReadAt(0x00BED780, pool) || pool == 0 || !ReadAt(pool, table) || table != 0x00AFC9F8
        || !ReadAt(pool + 0x24, membership) || membership[0] > 512)
        return NativeNpcLookup::PoolUnavailable;
    auto node = membership[1];
    std::set<std::uint32_t> visited;
    std::uint32_t matches = 0;
    for (std::uint32_t index = 0; index < membership[0]; ++index) {
        if (node == 0 || !visited.insert(node).second) return NativeNpcLookup::PoolChanged;
        NativeNpcReference candidate;
        std::array<std::uint32_t, 3> tables{};
        std::uint32_t definition = 0;
        std::uint32_t candidateObject = 0;
        std::uint32_t candidateTemplate = 0;
        std::uint32_t next = 0;
        if (!ReadAt(node + 0x0C, candidate) || candidate.npc == 0 || !ReadAt(candidate.npc, tables)
            || tables != std::array<std::uint32_t, 3>{0x00AFC9D8, 0x00AFC9B4, 0x00AFC9B0}
            || !ReadAt(candidate.npc + 0xA8, definition) || definition == 0 || !ReadAt(definition, candidateTemplate)
            || !ReadAt(candidate.npc + 0xA4, candidateObject) || !ReadAt(node + 4, next))
            return NativeNpcLookup::NpcUnavailable;
        if (candidateObject == object && candidateTemplate == npcTemplate) {
            std::array<std::int32_t, 2> coordinates{};
            if (!ReadAt(candidate.npc + 0x150, coordinates)) return NativeNpcLookup::NpcUnavailable;
            admission.reference = candidate;
            admission.identity = {candidate.owner, candidate.npc,     tables,
                                  candidateObject, candidateTemplate, coordinates};
            admission.node = node;
            ++matches;
        }
        node = next;
    }
    std::uint32_t afterPool = 0;
    std::array<std::uint32_t, 3> after{};
    if (node != 0 || !ReadAt(0x00BED780, afterPool) || afterPool != pool || !ReadAt(pool + 0x24, after)
        || after != membership)
        return NativeNpcLookup::PoolChanged;
    return matches == 1 ? NativeNpcLookup::Matched : NativeNpcLookup::NpcChanged;
}

bool NativeNpcStillMatches(const NativeNpcAdmission& admission) {
    using namespace BeiDouBridge::NativeShopLifecycle;
    if (admission.node == 0 || admission.reference.npc == 0) return false;
    NativeNpcReference reference;
    NpcIdentity current;
    std::uint32_t definition = 0;
    if (!ReadAt(admission.node + 0x0C, reference) || reference.npc == 0 || !ReadAt(reference.npc, current.tables)
        || current.tables != std::array<std::uint32_t, 3>{0x00AFC9D8, 0x00AFC9B4, 0x00AFC9B0}
        || !ReadAt(reference.npc + 0xA8, definition) || definition == 0 || !ReadAt(definition, current.npcTemplate)
        || !ReadAt(reference.npc + 0xA4, current.object) || !ReadAt(reference.npc + 0x150, current.coordinates))
        return false;
    current.owner = reference.owner;
    current.npc = reference.npc;
    return SameNpcIdentity(admission.identity, current);
}

struct NativeShopLifecycleAdmission {
    BeiDouBridge::NativeShopLifecycle::Request request;
    NativeNpcAdmission npc;
    std::uint32_t user = 0;
    std::uint32_t shop = 0;
};

bool NativeShopInputIdle(const MapleControl::State& state) {
    if (state.actionIdle != MapleControl::Fact::True) return false;
    for (unsigned int key = 0; key < 256; ++key)
        if (nativeKeys.Held(key) || nativeKeys.Owned(key)) return false;
    return true;
}

bool NativeShopLifecycleInputIdle(const MapleControl::State& state) {
    return !tickRuntime.Controlling() && tickAdapter.Released() && NativeShopInputIdle(state);
}

bool NativeShopLifecycleWindows(const BeiDouBridge::NativeShopLifecycle::Request& request,
                                NativeShopLifecycleAdmission& admission, const char*& reason,
                                std::array<std::uint32_t, 3>* windowIdentity = nullptr) {
    std::array<std::uint32_t, 3> membership{};
    if (!ReadAt(0x00BF1650, membership) || membership[0] > 256) {
        reason = "shop_lifecycle_windows_unavailable";
        return false;
    }
    auto node = membership[1];
    std::set<std::uint32_t> visited;
    std::uint32_t shops = 0;
    std::uint32_t talks = 0;
    std::uint32_t shop = 0;
    for (std::uint32_t index = 0; index < membership[0]; ++index) {
        if (node == 0 || !visited.insert(node).second) {
            reason = "shop_lifecycle_windows_changed";
            return false;
        }
        std::uint32_t address = 0;
        std::uint32_t table = 0;
        std::uint32_t next = 0;
        if (!ReadAt(node, address) || address == 0 || !ReadAt(address, table) || !ReadAt(node - 12, next)) {
            reason = "shop_lifecycle_windows_unavailable";
            return false;
        }
        if (table == 0x00AFE110) {
            ++shops;
            shop = address;
        } else if (table == 0x00B3E100) {
            ++talks;
            std::uint32_t dialogType = 0;
            if (!ReadAt(address + 0x7C, dialogType)) {
                reason = "shop_lifecycle_dialog_unavailable";
                return false;
            }
            if (dialogType == 2) {
                reason = "shop_quantity_dialog_open";
                return false;
            }
        }
        node = next == 0 ? 0 : next + 16;
    }
    std::array<std::uint32_t, 3> after{};
    if (node != 0 || !ReadAt(0x00BF1650, after) || after != membership) {
        reason = "shop_lifecycle_windows_changed";
        return false;
    }
    if (windowIdentity != nullptr) *windowIdentity = membership;
    if (request.action == BeiDouBridge::NativeShopLifecycle::Action::Open) {
        if (shops != 0 || talks != 0) {
            reason = "shop_lifecycle_blocked_by_window";
            return false;
        }
        return true;
    }
    if (shops != 1 || talks != 0 || shop != request.window) {
        reason = "shop_close_window_changed";
        return false;
    }
    std::uint32_t table = 0;
    std::uint32_t tokenA = 0;
    std::uint32_t tokenB = 0;
    std::uint32_t npc = 0;
    std::uint32_t busy = 0;
    if (!ReadAt(shop, table) || table != 0x00AFE110 || !ReadAt(shop + 0x18, tokenA) || tokenA != request.windowTokenA
        || !ReadAt(shop + 0x5C, tokenB) || tokenB != request.windowTokenB || !ReadAt(shop + 0xBC, npc)
        || npc != request.shopNpc || !ReadAt(shop + 0xFC, busy) || busy != 0) {
        reason = "shop_close_state_changed";
        return false;
    }
    admission.shop = shop;
    return true;
}

bool NativeShopLifecycleNpc(const BeiDouBridge::NativeShopLifecycle::Request& request, const MapleControl::State& state,
                            NativeShopLifecycleAdmission& admission, const char*& reason) {
    const auto result = ReadUniqueNativeNpc(request.npcObject, request.npcTemplate, admission.npc);
    if (result != NativeNpcLookup::Matched) {
        switch (result) {
        case NativeNpcLookup::PoolUnavailable:
            reason = "shop_open_npc_pool_unavailable";
            break;
        case NativeNpcLookup::PoolChanged:
            reason = "shop_open_npc_pool_changed";
            break;
        case NativeNpcLookup::NpcUnavailable:
            reason = "shop_open_npc_unavailable";
            break;
        default:
            reason = "shop_open_npc_changed";
            break;
        }
        return false;
    }
    const auto dx = static_cast<double>(admission.npc.identity.coordinates[0]) - state.x;
    const auto dy = static_cast<double>(admission.npc.identity.coordinates[1]) - state.y;
    const auto maximum = BeiDouBridge::NativeShopLifecycle::NativeMaximumOpenDistance;
    if (dx * dx + dy * dy > static_cast<double>(maximum) * maximum) {
        reason = "shop_open_npc_out_of_range";
        return false;
    }
    return true;
}

bool NativeShopLifecycleNpcStillMatches(const NativeShopLifecycleAdmission& admission) {
    return NativeNpcStillMatches(admission.npc);
}

bool ValidateNativeShopLifecycle(const BeiDouBridge::NativeShopLifecycle::Request& request,
                                 NativeShopLifecycleAdmission& admission, const char*& reason) {
    using namespace BeiDouBridge::NativeShopLifecycle;
    if (Expired(request, UnixMilliseconds())) {
        reason = "shop_lifecycle_expired";
        return false;
    }
    const auto executable = NativeAutoApExecutableMatches();
    if (executable != NativeAutoApHash::Match) {
        reason = executable == NativeAutoApHash::Mismatch ? "shop_executable_changed" : "shop_executable_unavailable";
        return false;
    }
    NativeContext native;
    const auto state = CaptureState(native);
    if (!state.ready || state.dead != MapleControl::Fact::False || !state.characterKnown
        || state.character.id != request.character || request.scene != sceneGeneration
        || !NativeShopLifecycleInputIdle(state)) {
        reason = "shop_lifecycle_state_changed";
        return false;
    }
    admission.request = request;
    admission.user = native.user;
    if (!NativeShopLifecycleWindows(request, admission, reason)) return false;
    if (request.action == Action::Close) return true;
    if (!state.positionKnown || native.user == 0) {
        reason = "shop_open_player_unavailable";
        return false;
    }
    std::uint32_t talking = 0;
    if (!ReadAt(native.user + 0x3134, talking) || talking != 0) {
        reason = "shop_open_dialog_state_changed";
        return false;
    }
    return NativeShopLifecycleNpc(request, state, admission, reason);
}

bool InvokeNativeShopLifecycle(const NativeShopLifecycleAdmission& admission, const char*& reason) {
    using namespace BeiDouBridge::NativeShopLifecycle;
    if (admission.request.action == Action::Close) {
        nativeShopLaneBusy = true;
        nativeShopButton(reinterpret_cast<void*>(admission.shop), 2);
        nativeShopLaneBusy = false;
        reason = "shop_close_called";
        return true;
    }
    if (admission.user == 0 || admission.npc.reference.npc == 0) {
        reason = "shop_open_call_unavailable";
        return false;
    }
    if (!NativeShopLifecycleNpcStillMatches(admission)) {
        reason = "shop_open_npc_changed";
        return false;
    }
    nativeShopLaneBusy = true;
    InvokeNpcTalk(
        reinterpret_cast<void*>(admission.user), admission.npc.reference,
        [](NativeNpcReference* reference) { nativeNpcAddRef(reference); },
        [](void* user, NativeNpcReference reference) { nativeNpcTalk(user, reference); });
    nativeShopLaneBusy = false;
    reason = "shop_open_called";
    return true;
}

bool TickNativeShopLifecycle() {
    using namespace BeiDouBridge::NativeShopLifecycle;
    const std::string path = directory + "\\shop-lifecycle-action.txt";
    const std::string claimed = directory + "\\shop-lifecycle-action-claimed.txt";
    if (!MoveFileExA(path.c_str(), claimed.c_str(), MOVEFILE_WRITE_THROUGH)) return false;
    HANDLE file = CreateFileA(claimed.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                              FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (file == INVALID_HANDLE_VALUE) return true;
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    const bool complete = ReadFile(file, bytes.data(), 4096, &size, nullptr) && size < 4096;
    const bool closed = CloseHandle(file) != FALSE;
    if (!complete || !closed) return true;
    Request request;
    if (!Parse(std::string(bytes.data(), size), request) || request.instance != instanceId || request.run != runId)
        return true;
    const char* reason = "shop_lifecycle_rejected";
    NativeShopLifecycleAdmission admission;
    Result result;
    if (!ValidateNativeShopLifecycle(request, admission, reason))
        result = {false, reason};
    else {
        static RequestGuard guard;
        result = DispatchOnce(guard, request, [&](const Request&, const char*& dispatchReason) {
            return InvokeNativeShopLifecycle(admission, dispatchReason);
        });
    }
    const auto encoded = EncodeResult(request, result);
    const auto prefix = directory + "\\shop-lifecycle-result-" + request.requestId;
    file = CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL,
                       nullptr);
    if (file == INVALID_HANDLE_VALUE) return true;
    DWORD written = 0;
    const bool ok = WriteFile(file, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr)
                    && written == encoded.size();
    const bool resultClosed = CloseHandle(file) != FALSE;
    if (ok && resultClosed) MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
    return true;
}

struct NativeNpcTalkAdmission {
    BeiDouBridge::NpcTalk::Request request;
    NativeNpcAdmission npc;
    BeiDouBridge::NpcTalk::AdmissionFence fence;
};

// The original NPC call can run a nested update loop until CUITalk closes.
// Only that call stack can advance the focused dialogue; the shop lane stays busy.
thread_local const NativeNpcTalkAdmission* activeNpcTalk = nullptr;

bool ValidateNativeNpcTalk(const BeiDouBridge::NpcTalk::Request& request, NativeNpcTalkAdmission& admission,
                           const char*& reason) {
    using namespace BeiDouBridge::NpcTalk;
    if (Expired(request, UnixMilliseconds())) {
        reason = "npc_talk_expired";
        return false;
    }
    const auto executable = NativeAutoApExecutableMatches();
    if (executable != NativeAutoApHash::Match) {
        reason = executable == NativeAutoApHash::Mismatch ? "npc_talk_executable_changed"
                                                          : "npc_talk_executable_unavailable";
        return false;
    }
    NativeContext native;
    const auto state = CaptureState(native);
    if (!state.ready || state.dead != MapleControl::Fact::False || !state.characterKnown
        || state.character.id != request.character || request.scene != sceneGeneration || !state.positionKnown
        || native.user == 0 || !NativeShopLifecycleInputIdle(state)) {
        reason = "npc_talk_state_changed";
        return false;
    }
    BeiDouBridge::NativeShopLifecycle::Request windowRequest;
    windowRequest.action = BeiDouBridge::NativeShopLifecycle::Action::Open;
    NativeShopLifecycleAdmission windowAdmission;
    std::array<std::uint32_t, 3> windowIdentity{};
    if (!NativeShopLifecycleWindows(windowRequest, windowAdmission, reason, &windowIdentity)) {
        reason = "npc_talk_blocked_by_window";
        return false;
    }
    std::uint32_t talking = 0;
    if (!ReadAt(native.user + 0x3134, talking) || talking != 0) {
        reason = "npc_talk_dialog_state_changed";
        return false;
    }
    const auto found = ReadUniqueNativeNpc(request.npcObject, request.npcTemplate, admission.npc);
    if (found != NativeNpcLookup::Matched) {
        reason = found == NativeNpcLookup::PoolUnavailable  ? "npc_talk_npc_pool_unavailable"
                 : found == NativeNpcLookup::PoolChanged    ? "npc_talk_npc_pool_changed"
                 : found == NativeNpcLookup::NpcUnavailable ? "npc_talk_npc_unavailable"
                                                            : "npc_talk_npc_changed";
        return false;
    }
    const auto& coordinates = admission.npc.identity.coordinates;
    if (coordinates[0] != request.npcX || coordinates[1] != request.npcY) {
        reason = "npc_talk_npc_changed";
        return false;
    }
    const auto dx = static_cast<double>(coordinates[0]) - state.x;
    const auto dy = static_cast<double>(coordinates[1]) - state.y;
    const auto maximum = BeiDouBridge::NativeShopLifecycle::NativeMaximumOpenDistance;
    if (dx * dx + dy * dy > static_cast<double>(maximum) * maximum) {
        reason = "npc_talk_npc_out_of_range";
        return false;
    }
    admission.request = request;
    admission.fence = {sceneGeneration, native.user, windowIdentity, admission.npc.identity};
    return true;
}

BeiDouBridge::NpcTalk::Result InvokeNativeNpcTalk(const NativeNpcTalkAdmission& admitted, bool& invocationStarted) {
    using namespace BeiDouBridge::NpcTalk;
    const char* reason = "npc_talk_rejected";
    NativeNpcTalkAdmission final;
    if (!ValidateNativeNpcTalk(admitted.request, final, reason)) return {Status::Rejected, reason};
    if (!NativeNpcStillMatches(final.npc)) return {Status::Rejected, "npc_talk_final_state_changed"};
    return InvokeWithFinalFence(
        admitted.request, admitted.fence, final.fence, UnixMilliseconds, invocationStarted, [&] {
            struct TalkScope {
                explicit TalkScope(const NativeNpcTalkAdmission& admission) {
                    nativeShopLaneBusy = true;
                    activeNpcTalk = &admission;
                }
                ~TalkScope() {
                    activeNpcTalk = nullptr;
                    nativeShopLaneBusy = false;
                }
            } scope(final);
            InvokeNpcTalk(
                reinterpret_cast<void*>(final.fence.user), final.npc.reference,
                [](NativeNpcReference* reference) { nativeNpcAddRef(reference); },
                [](void* user, NativeNpcReference reference) { nativeNpcTalk(user, reference); });
        });
}

bool TickNativeNpcTalk() {
    using namespace BeiDouBridge::NpcTalk;
    const std::string path = directory + "\\npc-talk-action.txt";
    HANDLE action = CreateFileA(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (action == INVALID_HANDLE_VALUE) {
        const auto error = GetLastError();
        return error == ERROR_SHARING_VIOLATION || error == ERROR_ACCESS_DENIED;
    }
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    if (!ReadFile(action, bytes.data(), 4096, &size, nullptr) || size >= 4096) {
        CloseHandle(action);
        return true;
    }
    Request request;
    if (!Parse(std::string(bytes.data(), size), request)) {
        CloseHandle(action);
        return true;
    }
    static RequestGuard guard;
    bool invocationStarted = false;
    Result result;
    try {
        const auto nowMs = UnixMilliseconds();
        if (!IdentityMatches(request, instanceId, runId, GetCurrentProcessId()))
            result = {Status::Rejected, "npc_talk_identity_changed"};
        else if (Expired(request, nowMs))
            result = {Status::Rejected, "npc_talk_expired"};
        else
            result = DispatchOnce(guard, request, nowMs, [&](const Request& claimedRequest) {
                NativeNpcTalkAdmission admission;
                const char* reason = "npc_talk_rejected";
                if (!ValidateNativeNpcTalk(claimedRequest, admission, reason)) return Result{Status::Rejected, reason};
                return InvokeNativeNpcTalk(admission, invocationStarted);
            });
    } catch (...) {
        result = invocationStarted ? Result{Status::Unknown, "npc_talk_result_unknown"}
                                   : Result{Status::Rejected, "npc_talk_native_failed"};
    }
    CloseHandle(action);
    const auto encoded = EncodeResult(request, result);
    const auto prefix = directory + "\\npc-talk-result-" + request.requestId;
    HANDLE output =
        CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (output != INVALID_HANDLE_VALUE) {
        DWORD written = 0;
        const bool ok = WriteFile(output, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr)
                        && written == encoded.size();
        const bool resultClosed = CloseHandle(output) != FALSE;
        if (ok && resultClosed)
            MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
    }
    return true;
}

bool SendScriptCenterPacket(std::uint16_t opcode, const std::vector<unsigned char>& body) {
    const auto socket = *reinterpret_cast<const std::uint32_t*>(0x00BE7914);
    if (socket == 0) return false;
    std::vector<unsigned char> payload{static_cast<unsigned char>(opcode & 0xFF),
                                       static_cast<unsigned char>((opcode >> 8) & 0xFF)};
    payload.insert(payload.end(), body.begin(), body.end());
    NativeShopPacket packet{};
    packet.data = payload.data();
    packet.size = static_cast<unsigned long>(payload.size());
    nativeShopSend(reinterpret_cast<void*>(socket), nullptr, &packet);
    return true;
}

struct FindClientWindowContext {
    DWORD pid = 0;
    HWND window = nullptr;
    std::int64_t area = 0;
};

BOOL CALLBACK FindClientWindowProc(HWND window, LPARAM param) {
    auto* context = reinterpret_cast<FindClientWindowContext*>(param);
    DWORD pid = 0;
    if (!GetWindowThreadProcessId(window, &pid) || pid != context->pid) return TRUE;
    if (GetParent(window) != nullptr || !IsWindowVisible(window)) return TRUE;
    RECT rect{};
    if (!GetClientRect(window, &rect)) return TRUE;
    const std::int64_t area = static_cast<std::int64_t>(rect.right - rect.left) * (rect.bottom - rect.top);
    if (area <= context->area) return TRUE;
    context->area = area;
    context->window = window;
    return TRUE;
}

HWND FindClientGameWindow() {
    FindClientWindowContext context{GetCurrentProcessId(), nullptr, 0};
    EnumWindows(FindClientWindowProc, reinterpret_cast<LPARAM>(&context));
    return context.window;
}

bool PostScriptCenterClick(std::int32_t x, std::int32_t y, int step, HWND window = nullptr) {
    if (!window) window = FindClientGameWindow();
    if (window == nullptr) return false;
    const auto pointer = ((static_cast<std::uint32_t>(y) & 0xFFFFu) << 16) | (static_cast<std::uint32_t>(x) & 0xFFFFu);
    switch (step) {
    case 0: {
        POINT point{x, y};
        if (ClientToScreen(window, &point)) SetCursorPos(point.x, point.y);
        return PostMessageA(window, WM_MOUSEMOVE, 0, static_cast<LPARAM>(pointer)) != FALSE;
    }
    case 1:
        return PostMessageA(window, WM_LBUTTONDOWN, MK_LBUTTON, static_cast<LPARAM>(pointer)) != FALSE;
    default:
        return PostMessageA(window, WM_LBUTTONUP, 0, static_cast<LPARAM>(pointer)) != FALSE;
    }
}

void WriteScriptCenterResult(const BeiDouBridge::ScriptCenter::Request& request,
                             const BeiDouBridge::ScriptCenter::Result& result) {
    const auto encoded = BeiDouBridge::ScriptCenter::EncodeResult(request, result);
    const auto prefix = directory + "\\script-center-result-" + request.requestId;
    HANDLE output =
        CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (output == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    const bool ok = WriteFile(output, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr)
                    && written == encoded.size();
    const bool resultClosed = CloseHandle(output) != FALSE;
    if (ok && resultClosed) MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
}

bool RemoteInputActive() {
    // Each Wine container mounts just its own workbench at /work. Web atomically replaces this file.
    HANDLE file = CreateFileA("Z:\\work\\bot\\remote-input", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return GetLastError() != ERROR_FILE_NOT_FOUND;
    std::array<char, 24> bytes{};
    DWORD size = 0;
    const bool ok = ReadFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &size, nullptr) != FALSE;
    CloseHandle(file);
    if (!ok || size == bytes.size()) return true;
    if (size && bytes[size - 1] == '\n') --size;
    std::uint64_t last = 0;
    if (!BeiDouBridge::ScriptCenter::ParseUnsigned(std::string(bytes.data(), size), UINT64_MAX, last)) return true;
    const auto now = UnixMilliseconds() / 1000;
    return last > now || now - last < 15;
}

struct PendingScriptCenterClick {
    bool active = false;
    BeiDouBridge::ScriptCenter::Request request;
    int step = 0;
    std::uint64_t nextAt = 0;
    HWND window = nullptr;
    std::string menu;

    void Advance(std::uint64_t now) {
        using BeiDouBridge::ScriptCenter::Status;
        if (now < nextAt) return;
        const auto finish = [&](Status status, const char* reason) {
            active = false;
            WriteScriptCenterResult(request, {status, reason});
        };
        const auto current = FindClientGameWindow();
        if (step == 2) {
            // Down was posted: never classify a late or failed release as an unsent click.
            const bool released = PostScriptCenterClick(request.x, request.y, step, window);
            if (!released || current != window || Expired(request, UnixMilliseconds()))
                return finish(Status::Unknown, "script_center_release_unconfirmed");
            return finish(Status::Sent, "script_center_click_sent");
        }
        if (!current || (window && current != window))
            return finish(Status::Rejected, "script_center_window_unavailable");
        if (request.action == BeiDouBridge::ScriptCenter::Action::Close) {
            if (request.scene != sceneGeneration || !previousState.characterKnown
                || previousState.character.id != request.character || !NativeShopLifecycleInputIdle(previousState))
                return finish(Status::Rejected, "script_center_state_changed");
            MapleControl::Action close;
            close.kind = MapleControl::ActionKind::NpcReply;
            close.npcId = 9900001;
            close.npcReply = MapleControl::NpcReply::Close;
            close.npcClosePage = menu;
            BeiDouBridge::NativeTickNpc::Target target;
            if (const auto reason = BeiDouBridge::NativeTickNpc::Resolve(
                    close, previousState, NativeObservation::Collect("dialog").data, {}, target))
                return finish(Status::Rejected, reason);
            if (RemoteInputActive()) return finish(Status::Rejected, "remote_input");
            request.x = target.x;
            request.y = target.y;
        }
        if (Expired(request, UnixMilliseconds())) return finish(Status::Rejected, "script_center_expired");
        window = current;
        if (!PostScriptCenterClick(request.x, request.y, step, window))
            return finish(Status::Rejected, "script_center_window_unavailable");
        ++step;
        nextAt = now + 50;
    }
};

NativeObservation::ScriptCenterMenu scriptCenterMenu;

bool TickScriptCenter() {
    using namespace BeiDouBridge::ScriptCenter;

    static PendingScriptCenterClick pending;
    if (pending.active) {
        pending.Advance(GetTickCount64());
        return true;
    }
    const std::string path = directory + "\\script-center-action.txt";
    HANDLE action = CreateFileA(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (action == INVALID_HANDLE_VALUE) {
        const auto error = GetLastError();
        return error == ERROR_SHARING_VIOLATION || error == ERROR_ACCESS_DENIED;
    }
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    if (!ReadFile(action, bytes.data(), 4096, &size, nullptr) || size >= 4096) {
        CloseHandle(action);
        return true;
    }
    Request request;
    if (!Parse(std::string(bytes.data(), size), request)) {
        CloseHandle(action);
        return true;
    }
    static RequestGuard guard;
    bool invocationStarted = false;
    Result result;
    try {
        const auto nowMs = UnixMilliseconds();
        if (!IdentityMatches(request, instanceId, runId, GetCurrentProcessId()))
            result = {Status::Rejected, "script_center_identity_changed"};
        else if (Expired(request, nowMs))
            result = {Status::Rejected, "script_center_expired"};
        else
            result = DispatchOnce(guard, request, nowMs, [&](const Request& claimed) {
                NativeContext native;
                const auto state = CaptureState(native);
                if (!state.ready || state.dead != MapleControl::Fact::False || !state.characterKnown
                    || state.character.id != claimed.character || claimed.scene != sceneGeneration
                    || !NativeShopLifecycleInputIdle(state))
                    return Result{Status::Rejected, "script_center_state_changed"};
                // The caller binds talk_more to the dialog page it just observed; the V17 user
                // object does not expose a stable "dialog open" word for this bridge to re-check.
                if (claimed.action == Action::TalkMore && native.user == 0)
                    return Result{Status::Rejected, "script_center_user_unavailable"};
                invocationStarted = true;
                if (claimed.action == Action::Click || claimed.action == Action::Close) {
                    pending = {};
                    if (claimed.action == Action::Close) {
                        pending.menu = scriptCenterMenu.Bind(claimed.scene, claimed.dialogSequence);
                        if (pending.menu.empty()) return Result{Status::Rejected, "script_center_menu_changed"};
                    }
                    pending.active = true;
                    pending.request = claimed;
                    pending.nextAt = GetTickCount64();
                    return Result{Status::Unknown, "script_center_click_armed"};
                }
                if (claimed.action == Action::Open) {
                    if (!SendScriptCenterPacket(0x009C, {}))
                        return Result{Status::Rejected, "script_center_socket_unavailable"};
                    return Result{Status::Sent, "script_center_open_sent"};
                }
                std::vector<unsigned char> body;
                body.push_back(static_cast<unsigned char>(claimed.dialogType & 0xFF));
                body.push_back(static_cast<unsigned char>(claimed.choice & 0xFF));
                const auto selection = static_cast<std::uint32_t>(claimed.selection);
                body.push_back(static_cast<unsigned char>(selection & 0xFF));
                body.push_back(static_cast<unsigned char>((selection >> 8) & 0xFF));
                body.push_back(static_cast<unsigned char>((selection >> 16) & 0xFF));
                body.push_back(static_cast<unsigned char>((selection >> 24) & 0xFF));
                if (!SendScriptCenterPacket(0x003C, body))
                    return Result{Status::Rejected, "script_center_socket_unavailable"};
                return Result{Status::Sent, "script_center_choice_sent"};
            });
    } catch (...) {
        result = invocationStarted ? Result{Status::Unknown, "script_center_result_unknown"}
                                   : Result{Status::Rejected, "script_center_native_failed"};
    }
    CloseHandle(action);
    if (result.reason == "script_center_click_armed") return true;
    WriteScriptCenterResult(request, result);
    return true;
}

void WriteCashShopResult(const BeiDouBridge::CashShop::Request& request, const BeiDouBridge::CashShop::Result& result) {
    const auto encoded = BeiDouBridge::CashShop::EncodeResult(request, result);
    const auto prefix = directory + "\\cashshop-result-" + request.requestId;
    HANDLE output =
        CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (output == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    const bool ok = WriteFile(output, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr)
                    && written == encoded.size();
    const bool resultClosed = CloseHandle(output) != FALSE;
    if (ok && resultClosed) MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
}

bool TickCashShop() {
    using namespace BeiDouBridge::CashShop;

    const std::string path = directory + "\\cashshop-action.txt";
    HANDLE action = CreateFileA(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (action == INVALID_HANDLE_VALUE) {
        const auto error = GetLastError();
        return error == ERROR_SHARING_VIOLATION || error == ERROR_ACCESS_DENIED;
    }
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    if (!ReadFile(action, bytes.data(), 4096, &size, nullptr) || size >= 4096) {
        CloseHandle(action);
        return true;
    }
    Request request;
    if (!Parse(std::string(bytes.data(), size), request)) {
        CloseHandle(action);
        return true;
    }
    static RequestGuard guard;
    bool invocationStarted = false;
    Result result;
    try {
        const auto nowMs = UnixMilliseconds();
        if (!IdentityMatches(request, instanceId, runId, GetCurrentProcessId()))
            result = {Status::Rejected, "cashshop_identity_changed"};
        else if (Expired(request, nowMs))
            result = {Status::Rejected, "cashshop_expired"};
        else
            result = DispatchOnce(guard, request, nowMs, [&](const Request& claimed) {
                NativeContext native;
                const auto state = CaptureState(native);
                if (!state.ready || state.dead != MapleControl::Fact::False || !state.characterKnown
                    || state.character.id != claimed.character || claimed.scene != sceneGeneration
                    || !NativeShopLifecycleInputIdle(state))
                    return Result{Status::Rejected, "cashshop_state_changed"};
                invocationStarted = true;
                // 原版进入现金商城请求；打开后客户端离开场景，后续点击由 Win32 输入通道按
                // 商城窗口存在与否单独校验。
                if (!SendScriptCenterPacket(0x0028, {})) return Result{Status::Rejected, "cashshop_socket_unavailable"};
                return Result{Status::Sent, "cashshop_open_sent"};
            });
    } catch (...) {
        result = invocationStarted ? Result{Status::Unknown, "cashshop_result_unknown"}
                                   : Result{Status::Rejected, "cashshop_native_failed"};
    }
    CloseHandle(action);
    WriteCashShopResult(request, result);
    return true;
}

void WriteWin32InputResult(const BeiDouBridge::Win32Input::Request& request,
                           const BeiDouBridge::Win32Input::Result& result) {
    const auto encoded = BeiDouBridge::Win32Input::EncodeResult(request, result);
    const auto prefix = directory + "\\win32-input-result-" + request.requestId;
    HANDLE output =
        CreateFileA((prefix + ".tmp").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (output == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    const bool ok = WriteFile(output, encoded.data(), static_cast<DWORD>(encoded.size()), &written, nullptr)
                    && written == encoded.size();
    const bool resultClosed = CloseHandle(output) != FALSE;
    if (ok && resultClosed) MoveFileExA((prefix + ".tmp").c_str(), (prefix + ".json").c_str(), MOVEFILE_WRITE_THROUGH);
}

std::string NpcDialogTarget(const BeiDouBridge::NpcTalk::Request& talk, const BeiDouBridge::Win32Input::Request& click,
                            const MapleControl::Value& dialog) {
    using Kind = MapleControl::Value::Kind;
    const auto& address = Member(dialog, "dialog_address").Text();
    if (click.action != BeiDouBridge::Win32Input::Action::Click || click.character != talk.character
        || click.scene != talk.scene || !Member(dialog, "dialog_open").Boolean()
        || !Member(dialog, "focused_talk_dialog_open").Boolean()
        || Member(dialog, "npc_id").Number() != talk.npcTemplate || address.empty()
        || Member(Member(dialog, "focused_window"), "address").Text() != address)
        return {};
    const auto inside = [&](double left, double top, double right, double bottom) {
        return left <= click.x && click.x < right && top <= click.y && click.y < bottom;
    };
    const auto prefix = talk.requestId + ":" + address;
    for (const auto& choice : Member(dialog, "choices").Elements()) {
        const auto& rect = Member(choice, "game_rect");
        if (Member(choice, "click_validation").Text() == "verified-observed-case"
            && inside(Member(rect, "left").Number(), Member(rect, "top").Number(), Member(rect, "right").Number(),
                      Member(rect, "bottom").Number()))
            return prefix + ":link:" + std::to_string(Member(choice, "link_id").Number());
    }
    for (const auto& button : Member(dialog, "buttons").Elements()) {
        const auto& x = Member(button, "game_x");
        const auto& y = Member(button, "game_y");
        const auto id = Member(button, "control_id").Number();
        if (x.Type() == Kind::Number && y.Type() == Kind::Number
            && (id == 1 || id == 2 || id == 6 || id == 7 || id == 8192 || id == 8193)
            && inside(x.Number(), y.Number(), x.Number() + Member(button, "width").Number(),
                      y.Number() + Member(button, "height").Number()))
            return prefix + ":button:" + std::to_string(id);
    }
    return {};
}

bool TickWin32Input(const NativeNpcTalkAdmission* modal = nullptr) {
    using namespace BeiDouBridge::Win32Input;

    struct PendingClick {
        bool active = false;
        Request request;
        int step = 0;
        std::uint64_t nextAt = 0;
        std::string dialogTarget;
        HWND dialogWindow = nullptr;
    };

    static PendingClick pending;
    const auto now = GetTickCount64();
    if (pending.active) {
        if (now < pending.nextAt) return true;
        // Once down is posted, always release on the same HWND, even if the page changed.
        const bool releasing = pending.dialogWindow && pending.step == 2;
        const bool expired = Expired(pending.request, UnixMilliseconds());
        if (!releasing && expired) {
            WriteWin32InputResult(pending.request, {Status::Rejected, "win32_input_expired"});
            pending.active = false;
            return true;
        }
        if (!releasing && (modal || pending.dialogWindow)) {
            if (!modal || !pending.dialogWindow || !previousState.ready || !previousState.characterKnown
                || previousState.dead != MapleControl::Fact::False || currentNative.user != modal->fence.user
                || previousState.character.id != pending.request.character || sceneGeneration != pending.request.scene
                || !NativeShopLifecycleInputIdle(previousState) || FindClientGameWindow() != pending.dialogWindow
                || NpcDialogTarget(modal->request, pending.request, NativeObservation::Collect("dialog").data)
                       != pending.dialogTarget) {
                WriteWin32InputResult(pending.request, {Status::Rejected, "win32_input_state_changed"});
                pending.active = false;
                return true;
            }
        }
        if (!PostScriptCenterClick(pending.request.x, pending.request.y, pending.step, pending.dialogWindow)) {
            WriteWin32InputResult(pending.request, {pending.step == 2 ? Status::Unknown : Status::Rejected,
                                                    "win32_input_window_unavailable"});
            pending.active = false;
            return true;
        }
        ++pending.step;
        pending.nextAt = now + 50;
        if (pending.step > 2) {
            WriteWin32InputResult(pending.request, expired ? Result{Status::Unknown, "win32_input_expired"}
                                                           : Result{Status::Sent, "win32_input_click_sent"});
            pending.active = false;
        }
        return true;
    }
    const std::string path = directory + "\\win32-input-action.txt";
    HANDLE action = CreateFileA(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (action == INVALID_HANDLE_VALUE) {
        const auto error = GetLastError();
        return error == ERROR_SHARING_VIOLATION || error == ERROR_ACCESS_DENIED;
    }
    std::array<char, 4097> bytes{};
    DWORD size = 0;
    if (!ReadFile(action, bytes.data(), 4096, &size, nullptr) || size >= 4096) {
        CloseHandle(action);
        return true;
    }
    Request request;
    if (!Parse(std::string(bytes.data(), size), request)) {
        CloseHandle(action);
        return true;
    }
    static RequestGuard guard;
    bool invocationStarted = false;
    Result result;
    try {
        const auto nowMs = UnixMilliseconds();
        if (!IdentityMatches(request, instanceId, runId, GetCurrentProcessId()))
            result = {Status::Rejected, "win32_input_identity_changed"};
        else if (Expired(request, nowMs))
            result = {Status::Rejected, "win32_input_expired"};
        else
            result = DispatchOnce(guard, request, nowMs, [&](const Request& claimed) {
                NativeContext native;
                const auto state = CaptureState(native);
                const bool mapReady = state.ready && state.dead == MapleControl::Fact::False && state.characterKnown
                                      && state.character.id == claimed.character && claimed.scene == sceneGeneration
                                      && NativeShopLifecycleInputIdle(state);
                pending.dialogWindow = nullptr;
                if (modal) {
                    if (!mapReady || native.user != modal->fence.user || claimed.action != Action::Click)
                        return Result{Status::Rejected, "win32_input_state_changed"};
                    pending.dialogTarget =
                        NpcDialogTarget(modal->request, claimed, NativeObservation::Collect("dialog").data);
                    if (pending.dialogTarget.empty() || !(pending.dialogWindow = FindClientGameWindow()))
                        return Result{Status::Rejected, "win32_input_window_unavailable"};
                }
                // 现金商城会移除场景角色，state.ready 为 false；商城内点击只要求同一原生进程、
                // 同一场景代次与角色，并确认商城窗口仍在活动窗口表中且无脚本或按键占用。
                bool cashShopReady = false;
                if (!mapReady && !state.ready && state.characterKnown && state.character.id == claimed.character
                    && claimed.scene == sceneGeneration && !native.loginStage && !tickRuntime.Controlling()
                    && tickAdapter.Released()) {
                    bool keysIdle = true;
                    for (unsigned int key = 0; key < 256; ++key)
                        if (nativeKeys.Held(key) || nativeKeys.Owned(key)) {
                            keysIdle = false;
                            break;
                        }
                    cashShopReady = keysIdle && NativeObservation::CashShopWindowPresent();
                }
                if (!mapReady && !cashShopReady) return Result{Status::Rejected, "win32_input_state_changed"};
                if (claimed.action == Action::Key) {
                    invocationStarted = true;
                    unsigned int flags = ((scanCodes[claimed.key] & 0x7F) | ((scanCodes[claimed.key] & 0x80) << 1))
                                         << 16;
                    if (claimed.down)
                        flags &= ~0x80000000u;
                    else
                        flags |= 0x80000000u;
                    dispatchInput(0x100, static_cast<unsigned int>(claimed.key), flags);
                    return Result{Status::Sent, "win32_input_key_sent"};
                }
                pending.active = true;
                pending.request = claimed;
                pending.step = 0;
                pending.nextAt = GetTickCount64();
                return Result{Status::Unknown, "win32_input_click_armed"};
            });
    } catch (...) {
        result = invocationStarted ? Result{Status::Unknown, "win32_input_result_unknown"}
                                   : Result{Status::Rejected, "win32_input_native_failed"};
    }
    CloseHandle(action);
    if (result.reason == "win32_input_click_armed") return true;
    WriteWin32InputResult(request, result);
    return true;
}

unsigned int __fastcall KeyPressedHook(InputSystem* input, void*, int key) {
    if (key >= 0 && key < 256 && nativeKeys.Owned(key)) return nativeKeys.Held(key) ? 1 : 0;
    // The native input system exposes both side-specific and aggregate modifier keys.
    if (key == VK_SHIFT && (nativeKeys.Owned(VK_LSHIFT) || nativeKeys.Owned(VK_RSHIFT)))
        return nativeKeys.Held(VK_LSHIFT) || nativeKeys.Held(VK_RSHIFT) || originalKeyPressed(input, key);
    if (key == VK_CONTROL && (nativeKeys.Owned(VK_LCONTROL) || nativeKeys.Owned(VK_RCONTROL)))
        return nativeKeys.Held(VK_LCONTROL) || nativeKeys.Held(VK_RCONTROL) || originalKeyPressed(input, key);
    if (key == VK_MENU && (nativeKeys.Owned(VK_LMENU) || nativeKeys.Owned(VK_RMENU)))
        return nativeKeys.Held(VK_LMENU) || nativeKeys.Held(VK_RMENU) || originalKeyPressed(input, key);
    return originalKeyPressed(input, key);
}

bool SendOwnedKey(BeiDouBridge::NativeKeyInput& source, unsigned int key, bool down, std::uint64_t epoch,
                  BeiDouBridge::NativeTickAction* owner = nullptr, std::uint64_t now = 0) {
    const auto frame = sequence;
    std::uint32_t windowManager = 0;
    std::uint32_t input = 0;
    if (!ReadAt(0x00BEC20C, windowManager) || windowManager == 0 || !ReadAt(0x00BEC33C, input) || input == 0)
        return false;
    unsigned int flags = ((scanCodes[key] & 0x7F) | ((scanCodes[key] & 0x80) << 1)) << 16;
    // 0x59B1EB's low flags encode modifiers, not a Win32 repeat count.
    flags |= inputModifiers(reinterpret_cast<InputSystem*>(input));
    if (!down) flags |= 0x80000000;
    // Native keyboard polling emits the aggregate VK and retains the side in DIK/flags.
    const unsigned int messageKey = key == VK_LSHIFT || key == VK_RSHIFT       ? VK_SHIFT
                                    : key == VK_LCONTROL || key == VK_RCONTROL ? VK_CONTROL
                                    : key == VK_LMENU || key == VK_RMENU       ? VK_MENU
                                                                               : key;
    if (down && epoch != source.Epoch()) return true;
    if (sequence != frame) return false;
    // Bind feedback to the intent reaching native delivery, before entering a
    // callback that can transfer the same held key to a newer session.
    if (down && owner != nullptr && owner->DispatchPending() && !owner->Dispatched()) owner->TakeDispatch(now);
    return nativeKeys.Deliver(source, key, down, epoch, [messageKey, flags](unsigned int, bool physicalDown) {
        auto physicalFlags = flags;
        if (physicalDown)
            physicalFlags &= ~0x80000000u;
        else
            physicalFlags |= 0x80000000u;
        ++inputEvents;
        dispatchInput(0x100, messageKey, physicalFlags);
        return true;
    });
}

bool ResolveOwnedKeys(const std::vector<unsigned int>& keys, BeiDouBridge::NativeKeyInput::Mask& desired,
                      std::string& error) {
    if (keys.empty()) return true;
    if (!currentState->mapKnown || !currentState->characterKnown || !currentState->positionKnown
        || currentState->character.values[6] == 0) {
        error = "state_unavailable_or_dead";
        return false;
    }
    std::uint32_t input = 0;
    if (!ReadAt(0x00BEC33C, input) || input == 0) {
        error = "input_route_unavailable";
        return false;
    }
    if (nativeScanCodesOwner != input) {
        if (!ReadAt(input + 0x24, nativeScanCodes)) {
            error = "input_key_map_unavailable";
            return false;
        }
        nativeScanCodesOwner = input;
    }
    for (unsigned int key : keys) {
        if (key == 0 || key > 255 || nativeScanCodes[key] == 0 || nativeScanCodes[key] > 255) {
            error = "unsupported_native_key";
            return false;
        }
        desired[key] = true;
        scanCodes[key] = nativeScanCodes[key];
    }
    return true;
}

bool ReviveWindow(std::uint32_t& address, std::string& error) {
    const auto ui = NativeObservation::Collect("ui");
    if (ui.status != "ok") {
        error = "revive_ui_unavailable";
        return false;
    }
    const auto& windows = Member(ui.data, "windows");
    if (windows.Type() != MapleControl::Value::Kind::Array) {
        error = "revive_ui_unavailable";
        return false;
    }
    const MapleControl::Value* reviveWindow = nullptr;
    for (const auto& window : windows.Elements()) {
        const auto& tables = Member(window, "vtables");
        if (tables.Type() != MapleControl::Value::Kind::Array || tables.Elements().empty()
            || tables.Elements().front().Type() != MapleControl::Value::Kind::String
            || tables.Elements().front().Text() != "0xb3b1a8")
            continue;
        if (reviveWindow != nullptr) {
            error = "revive_dialog_ambiguous";
            return false;
        }
        reviveWindow = &window;
    }
    if (reviveWindow == nullptr) {
        error = "revive_dialog_unavailable";
        return false;
    }
    const auto& buttons = Member(*reviveWindow, "buttons");
    if (buttons.Type() != MapleControl::Value::Kind::Array || buttons.Elements().size() != 1) {
        error = "revive_layout_changed";
        return false;
    }
    const auto& button = buttons.Elements().front();
    const auto& controlId = Member(button, "control_id");
    const auto& enabled = Member(button, "enabled");
    if (controlId.Type() != MapleControl::Value::Kind::Number || controlId.Number() != 1
        || enabled.Type() != MapleControl::Value::Kind::Boolean || !enabled.Boolean()) {
        error = "revive_layout_changed";
        return false;
    }
    const auto& rawAddress = Member(*reviveWindow, "address");
    if (rawAddress.Type() != MapleControl::Value::Kind::String) {
        error = "revive_dialog_unavailable";
        return false;
    }
    std::istringstream stream(rawAddress.Text());
    stream >> std::hex >> address;
    std::uint32_t table = 0, handler = 0;
    if (!stream || address == 0 || !ReadAt(address, table) || table != 0x00B3B1A8 || !ReadAt(table + 0x20, handler)
        || handler != 0x008981E1) {
        error = "revive_dialog_unavailable";
        return false;
    }
    return true;
}

bool ApplyOwnedKeys(BeiDouBridge::NativeKeyInput& target, const std::vector<unsigned int>& keys, std::string& error) {
    BeiDouBridge::NativeKeyInput::Mask desired{};
    if (!ResolveOwnedKeys(keys, desired, error)) return false;
    // Replace only this producer's desired set without flickering unchanged keys.
    target.Request(desired, 0, currentNative.user, GetTickCount64());
    return true;
}

bool PetFoodAvailable(std::uint32_t actor, std::string& error) {
    const std::array<unsigned char, 15> entry{
        {0xb8, 0x40, 0x9c, 0xae, 0x00, 0xe8, 0x89, 0x72, 0x05, 0x00, 0x83, 0xec, 0x10, 0x56, 0x57}};
    const std::array<unsigned char, 8> call{{0xff, 0x70, 0x1c, 0xe8, 0x15, 0x93, 0x51, 0x00}};
    if (!MatchesCode(0x00A09905, entry) || !MatchesCode(0x004F05E8, call)) {
        error = "unsupported: pet_food_entry_changed";
        return false;
    }
    if (!BeiDouBridge::NativePetFacts::HasActivePet(actor)) {
        error = "active_pet_unavailable";
        return false;
    }
    // Respect the same two local-player restrictions as both original UI paths.
    using Blocked = int(__thiscall*)(ClientPlayer*);
    std::uint32_t user = 0;
    if (!ReadAt(0x00BEBF98, user) || !user || user != currentNative.user
        || reinterpret_cast<Blocked>(0x004F0D45)(reinterpret_cast<ClientPlayer*>(user))
        || reinterpret_cast<Blocked>(0x004F0D64)(reinterpret_cast<ClientPlayer*>(user))) {
        error = "item_use_blocked";
        return false;
    }
    return true;
}

// The native-consumable boundary is shared; the tick adapter owns its own
// NativeItemUse slot and cancellation/dispatched facts.
bool RequestNativeItem(MapleControl::ActionKind kind, std::uint32_t itemId, BeiDouBridge::NativeItemUse& target,
                       std::string& error) {
    if (kind == MapleControl::ActionKind::ReturnScroll && itemId != 2030004 && itemId != 2030000) {
        error = "unsupported: verified return scroll required";
        return false;
    }
    if (kind != MapleControl::ActionKind::UseItem && kind != MapleControl::ActionKind::ReturnScroll) {
        error = "unsupported: consumable action required";
        return false;
    }
    if (!currentState->inventoryKnown) {
        error = "inventory_unavailable";
        return false;
    }
    int slot = 0;
    bool quantityUnknown = false;
    for (const auto& item : currentState->inventory) {
        if (item.inventoryType != 2 || item.slot <= 0 || item.itemId != itemId) continue;
        if (!item.quantityKnown) {
            quantityUnknown = true;
            continue;
        }
        if (item.quantity > 0) {
            slot = item.slot;
            break;
        }
    }
    if (slot == 0) {
        error = quantityUnknown ? "inventory_unavailable" : "item_not_in_inventory";
        return false;
    }
    std::uint32_t context = 0;
    if (!ReadAt(0x00BE7918, context) || context == 0) {
        error = "native_context_unavailable";
        return false;
    }
    if (BeiDouBridge::NativeItemUse::IsPetFood(itemId) && !PetFoodAvailable(currentState->character.id, error))
        return false;
    target.Request({currentState->character.id, currentState->sceneGeneration, context, slot, itemId});
    return true;
}

bool BeiDouTickAdapter::SetHeldKeys(const std::vector<std::string>& names, std::string& error) {
    if (!names.empty() && (transactionInput.HasIntent() || transactionInvoking || tickReplyRelease.window)) {
        error = "transaction_input_busy";
        return false;
    }
    std::vector<unsigned int> keys;
    for (const auto& name : names) {
        if (name == "left")
            keys.push_back(VK_LEFT);
        else if (name == "right")
            keys.push_back(VK_RIGHT);
        else if (name == "up")
            keys.push_back(VK_UP);
        else if (name == "down")
            keys.push_back(VK_DOWN);
        else {
            error = "unsupported: direction";
            return false;
        }
    }
    // The tick engine, not an input pulse deadline, owns persistent movement.
    if (!ApplyOwnedKeys(tickInput.movement, keys, error)) return false;
    tickInput.MovementChanged(currentNative.user);
    return true;
}

bool BeiDouTickAdapter::SetActionIntent(ActionSlot slot, const MapleControl::Action& request, std::string& error) {
    using MapleControl::ActionKind;
    auto& input = tickInput[slot];
    if (request.kind == ActionKind::Stop) {
        input.ReleaseAction();
        return true;
    }
    const bool transaction = slot == ActionSlot::Transaction;
    if (!(slot == ActionSlot::Attack   ? request.kind == ActionKind::Attack
          : slot == ActionSlot::Jump   ? request.kind == ActionKind::Jump
          : slot == ActionSlot::Item   ? request.kind == ActionKind::UseItem
          : slot == ActionSlot::Pickup ? request.kind == ActionKind::Pickup
                                       : BeiDouBridge::NativeTickAction::OneShot(request.kind))) {
        error = "unsupported: action_slot";
        return false;
    }
    if (transactionInvoking || tickReplyRelease.window || (!transaction && transactionInput.HasIntent())) {
        error = "transaction_input_busy";
        return false;
    }
    if (transaction) {
        if (input.HasIntent()) {
            if (input.Intent().sessionId == request.sessionId && input.SameIntent(input.Intent(), request)) return true;
            error = "transaction_input_busy";
            return false;
        }
        if (tickInput.ContinuousActive() || nativeShopLaneBusy
            || (tickNpcInvoking && request.kind != ActionKind::NpcReply)) {
            error = "transaction_input_busy";
            return false;
        }
        if (!previousState.ready || !previousState.characterKnown || !currentNative.user) {
            error = "transaction_identity_unavailable";
            return false;
        }
    }
    if (request.kind == MapleControl::ActionKind::AutoAp
        && (request.autoApInstanceId != instanceId || !previousState.ready || !previousState.characterKnown
            || request.autoApCharacterId != previousState.character.id
            || request.autoApSceneGeneration != sceneGeneration)) {
        error = "auto_ap_identity_changed";
        return false;
    }
    if (request.kind == MapleControl::ActionKind::Attack && BeiDouBridge::IsNativeKeyDownSkill(request.skillId)) {
        error = "unsupported: native_keydown_skill_release";
        return false;
    }
    if (input.SameIntent(input.Intent(), request)) {
        input.SetIntent(request, currentNative.user);
        return true;
    }
    if (!Supports(request.kind)) {
        error = "unsupported: tick_action";
        return false;
    }
    const auto acceptTransaction = [&] {
        input.SetIntent(request, currentNative.user);
        transactionIdentity = {previousState.character.id, previousState.mapId, sceneGeneration, currentNative};
        return true;
    };
    if (request.kind == MapleControl::ActionKind::AutoAp) {
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]
            || !previousState.character.known[10] || previousState.character.values[6] <= 0
            || previousState.character.values[10] <= 0) {
            error = "auto_ap_state_unavailable";
            return false;
        }
        std::uint32_t context = 0;
        if (!ReadAt(0x00BE7918, context) || !context) {
            error = "auto_ap_context_unavailable";
            return false;
        }
        nativeAutoApAdmission = {request.autoApCharacterId, request.autoApSceneGeneration, context,
                                 request.autoApInstanceId};
        nativeAutoApField = currentNative.field;
        nativeAutoApStats = currentNative.stats;
        nativeAutoApConfirmed = false;
        return acceptTransaction();
    }
    if (request.kind == MapleControl::ActionKind::SkillUp) {
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]
            || previousState.character.values[6] <= 0 || request.skillId == 0) {
            error = "skill_up_state_unavailable";
            return false;
        }
        if (nativeSkillUpPending.pending || nativeSkillUpActionPending.pending) {
            error = "skill_up_confirmation_pending";
            return false;
        }
        nativeSkillUpActionAdmission = {};
        std::ostringstream requestId;
        requestId << std::hex << std::setfill('0') << std::setw(8) << previousState.character.id << std::setw(8)
                  << request.skillId << std::setw(8) << static_cast<std::uint32_t>(sceneGeneration) << std::setw(8)
                  << static_cast<std::uint32_t>(++nativeSkillUpActionSequence);
        nativeSkillUpActionAdmission.requestId = requestId.str();
        nativeSkillUpActionAdmission.scene = sceneGeneration;
        nativeSkillUpActionAdmission.character = previousState.character.id;
        nativeSkillUpActionAdmission.skill = request.skillId;
        nativeSkillUpActionAdmission.remaining = 1;
        nativeSkillUpActionAdmission.deadlineMs = UnixMilliseconds() + 5000;
        nativeSkillUpActionInvoked = false;
        return acceptTransaction();
    }
    if (request.kind == ActionKind::SetPetPotion) return acceptTransaction();
    if (request.kind == ActionKind::ShopTrade) {
        if (!BeiDouBridge::NativeShopAction::TickRequest(request, nativeShopAdmission)) {
            error = "shop_action_invalid";
            return false;
        }
        nativeShopAdmission.instance = instanceId;
        nativeShopAdmission.run = runId;
        nativeShopAdmission.character = previousState.character.id;
        nativeShopAdmission.scene = sceneGeneration;
        nativeShopAdmission.deadlineMs = UnixMilliseconds() + 2000;
        return acceptTransaction();
    }
    if (request.kind == ActionKind::NpcTalk || request.kind == ActionKind::NpcReply) {
        if (const auto reason = BeiDouBridge::NativeTickNpc::Resolve(
                request, previousState, NativeObservation::Collect("dialog").data, tickConversation, tickNpcTarget)) {
            error = reason;
            return false;
        }
        tickReplyWindow = nullptr;
        return acceptTransaction();
    }
    if (request.kind == ActionKind::DropItem) {
        if (pendingDrop.character) {
            error = "drop_confirmation_pending";
            return false;
        }
        if (const auto reason = BeiDouBridge::NativeDropAction::Admit(previousState, runId, request, UnixMilliseconds(),
                                                                      nativeDropAdmission)) {
            error = reason;
            return false;
        }
        return acceptTransaction();
    }
    if (request.kind == MapleControl::ActionKind::Equip) {
        BeiDouBridge::NativeEquipAction::Reference source;
        if (!BeiDouBridge::NativeEquipAction::ParseReference(request.equipmentReference, source)
            || source.instance != instanceId || source.run != runId || source.inventoryType != 1 || source.slot <= 0
            || request.equipmentDestination > -1 || request.equipmentDestination < -51) {
            error = "equip_reference_invalid";
            return false;
        }
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]
            || previousState.character.values[6] <= 0 || source.character != previousState.character.id
            || source.scene != sceneGeneration) {
            error = "equip_identity_changed";
            return false;
        }
        if (CaptureNativeAction(currentNative.user).idle != MapleControl::Fact::True) {
            error = "equip_native_action_busy";
            return false;
        }
        nativeEquipAdmission = {source, request.equipmentDestination, ++nativeEquipSequence, UnixMilliseconds() + 5000};
        nativeEquipInvoked = false;
        return acceptTransaction();
    }
    if (request.kind == MapleControl::ActionKind::Revive) {
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]) {
            error = "character_unavailable";
            return false;
        }
        if (previousState.character.values[6] != 0) {
            error = "already_alive";
            return false;
        }
        if (reviveDispatchedCharacter == previousState.character.id) {
            error = "revive_already_dispatched";
            return false;
        }
        if (previousState.reviveRequestable == MapleControl::Fact::False) {
            error = "revive_not_requestable";
            return false;
        }
        std::uint32_t window = 0;
        if (!ReviveWindow(window, error)) return false;
        return acceptTransaction();
    }
    if (!previousState.ready || previousState.character.values[6] == 0) {
        error = "state_unavailable_or_dead";
        return false;
    }
    if (request.kind == MapleControl::ActionKind::ReturnScroll) {
        if (const auto* reason =
                BeiDouBridge::NativeTickInput::ReturnScrollBlockReason(previousState, tickInput.movement.Active())) {
            error = reason;
            return false;
        }
    }
    unsigned int key = 0;
    if (request.kind == MapleControl::ActionKind::Jump) {
        if (!BindingKey(BeiDouBridge::NativeBindingType::Action, 53, key, error)) return false;
    } else if (request.kind == MapleControl::ActionKind::Pickup) {
        if (!BindingKey(BeiDouBridge::NativeBindingType::Action, 50, key, error)) return false;
    } else if (request.kind == MapleControl::ActionKind::Attack && request.skillId == 0) {
        if (!BindingKey(BeiDouBridge::NativeBindingType::Action, 52, key, error)) return false;
    }
    // Validate before replacing the existing input. Skill IDs never resolve or
    // mutate hotkeys. Item admission uses a temporary typed request, not native I/O.
    BeiDouBridge::NativeItemUse item;
    if ((request.kind == MapleControl::ActionKind::UseItem || request.kind == MapleControl::ActionKind::ReturnScroll)
        && !RequestNativeItem(request.kind, request.itemId, item, error))
        return false;
    if (transaction) return acceptTransaction();
    const auto keys = key == 0 ? std::vector<unsigned int>{} : std::vector<unsigned int>{key};
    BeiDouBridge::NativeKeyInput::Mask desired{};
    if (!ResolveOwnedKeys(keys, desired, error)) return false;
    input.SetIntent(request, currentNative.user);
    if (key != 0) input.action.Request(desired, 0, currentNative.user, GetTickCount64());
    return true;
}

bool Publish(const MapleControl::State& state) {
    const bool ready = state.ready;
    std::ostringstream out;
    out << "{\"protocol\":1,\"instance_id\":" << Quote(instanceId) << ",\"pid\":" << GetCurrentProcessId()
        << ",\"run_id\":" << Quote(runId) << ",\"seq\":" << state.sequence
        << ",\"observed_at_ms\":" << state.observedAtMs << ",\"scene_generation\":" << sceneGeneration
        << ",\"ready\":" << (ready ? "true" : "false") << ",\"map_id\":";
    if (state.mapKnown)
        out << state.mapId;
    else
        out << "null";
    out << ",\"party_action\":" << BeiDouBridge::NativeParty::Receipt().Dump();
    out << ",\"character\":";
    if (state.characterKnown) {
        auto character = state.character.MotionDocument();
        character["id"] = state.character.id;
        character["name"] = state.character.name;
        if (BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled())
            character["party"] = BeiDouBridge::NativeParty::Character(state.character.id);
        character["physics"] = state.character.physics.Document();
        character["movement"] = state.character.movement.Document();
        state.character.attackProfile.AddTo(character);
        character["on_ground"] = state.onGround == MapleControl::Fact::Unknown
                                     ? MapleControl::Value{}
                                     : MapleControl::Value(state.onGround == MapleControl::Fact::True);
        character["action_idle"] = state.actionIdle == MapleControl::Fact::Unknown
                                       ? MapleControl::Value{}
                                       : MapleControl::Value(state.actionIdle == MapleControl::Fact::True);
        const std::array<const char*, 13> names{
            "level",  "job", "strength", "dexterity",      "intelligence", "luck",      "hp",
            "max_hp", "mp",  "max_mp",   "ability_points", "skill_points", "experience"};
        for (unsigned int index = 0; index < names.size(); ++index) {
            character[names[index]] = state.character.known[index] ? MapleControl::Value(state.character.values[index])
                                                                   : MapleControl::Value{};
        }
        out << character.Dump();
    } else
        out << "null";
    out << ",\"position\":";
    if (state.positionKnown)
        out << "{\"x\":" << state.x << ",\"y\":" << state.y << '}';
    else
        out << "null";
    out << ",\"character_updates\":";
    if (state.characterUpdatesKnown)
        out << state.characterUpdates;
    else
        out << "null";
    out << ",\"on_ground\":";
    if (state.onGround == MapleControl::Fact::Unknown)
        out << "null";
    else
        out << (state.onGround == MapleControl::Fact::True ? "true" : "false");
    out << ",\"facing\":";
    if (state.facingKnown)
        out << Quote(state.facingLeft ? "Left" : "Right");
    else
        out << "null";
    out << ",\"monsters_complete\":" << MapleControl::FactValue(state.monstersComplete).Dump() << ",\"monsters\":";
    if (state.monstersKnown) {
        out << '[';
        bool separator = false;
        for (const auto& monster : state.monsters) {
            if (separator) out << ',';
            separator = true;
            auto document = monster.MotionDocument();
            document["object_id"] = monster.objectId;
            document["template_id"] =
                monster.templateKnown ? MapleControl::Value(monster.templateId) : MapleControl::Value{};
            document["name"] = monster.name.empty() ? MapleControl::Value{} : MapleControl::Value(monster.name);
            document["active"] = monster.active;
            monster.templateFacts.AddTo(document);
            monster.AddHpFacts(document);
            out << document.Dump();
        }
        out << ']';
    } else
        out << "null";
    out << ",\"backend\":\"beidou\",\"capabilities\":{\"move\":true,\"jump\":true,\"attack\":true,\"pickup\":true,\"use_item\":true,\"return_scroll\":true,\"stop\":true,\"skill\":true,\"events\":true,\"projectiles\":false},\"event_stream_status\":"
        << Quote(eventsPublished ? "ok" : "publish_failed") << ",\"inventory\":";
    if (state.inventoryKnown) {
        out << '[';
        bool separator = false;
        for (const auto& item : state.inventory) {
            if (separator) out << ',';
            separator = true;
            out << "{\"inventory_type\":" << item.inventoryType << ",\"slot\":" << item.slot
                << ",\"item_id\":" << item.itemId << ",\"quantity\":";
            if (item.quantityKnown)
                out << item.quantity;
            else
                out << "null";
            out << '}';
        }
        out << ']';
    } else
        out << "null";
    out << ",\"drops_complete\":" << MapleControl::FactValue(state.dropsComplete).Dump() << ",\"drops\":";
    if (state.dropsKnown) {
        out << '[';
        bool separator = false;
        for (const auto& drop : state.drops) {
            if (separator) out << ',';
            separator = true;
            auto document = drop.MotionDocument();
            document["object_id"] = drop.objectId;
            document["item_id"] = drop.itemKnown ? MapleControl::Value(drop.itemId) : MapleControl::Value{};
            document["money"] = drop.moneyKnown ? MapleControl::Value(drop.money) : MapleControl::Value{};
            document["landed"] = drop.landed == MapleControl::Fact::Unknown
                                     ? MapleControl::Value{}
                                     : MapleControl::Value(drop.landed == MapleControl::Fact::True);
            out << document.Dump();
        }
        out << ']';
    } else
        out << "null";
    out << ",\"players\":";
    if (state.playersKnown) {
        out << '[';
        bool separator = false;
        for (const auto& player : state.players) {
            if (separator) out << ',';
            separator = true;
            auto document = player.MotionDocument();
            document["reference"] = player.reference;
            document["character_id"] =
                player.characterIdKnown ? MapleControl::Value(player.characterId) : MapleControl::Value{};
            document["name"] = player.name.empty() ? MapleControl::Value{} : MapleControl::Value(player.name);
            document["level"] = player.levelKnown ? MapleControl::Value(player.level) : MapleControl::Value{};
            document["facing"] =
                player.facingKnown ? MapleControl::Value(player.facingLeft ? "Left" : "Right") : MapleControl::Value{};
            out << document.Dump();
        }
        out << ']';
    } else
        out << "null";
    out << ",\"players_complete\":";
    if (state.playersComplete == MapleControl::Fact::Unknown)
        out << "null";
    else
        out << (state.playersComplete == MapleControl::Fact::True ? "true" : "false");
    out << ",\"npcs\":";
    if (state.npcsKnown) {
        auto npcs = MapleControl::Value::Array();
        for (const auto& npc : state.npcs) {
            auto document = npc.MotionDocument();
            document["object_id"] = npc.objectId;
            document["template_id"] = npc.templateId;
            document["name"] = npc.name.empty() ? MapleControl::Value{} : MapleControl::Value(npc.name);
            npcs.Add(std::move(document));
        }
        out << npcs.Dump();
    } else
        out << "null";
    out << ",\"projectiles\":null,\"projectiles_complete\":null";
    out << ",\"held_keys\":[";
    bool separator = false;
    for (unsigned int key = 0; key < 256; ++key)
        if (nativeKeys.Held(key)) {
            if (separator) out << ',';
            out << key;
            separator = true;
        }
    out << "],\"command\":{\"id\":" << (commandId.empty() ? "null" : Quote(commandId))
        << ",\"status\":" << Quote(commandStatus)
        << ",\"reason\":" << (commandReason.empty() ? "null" : Quote(commandReason)) << "},\"rejected_command\":";
    if (rejectedReason.empty())
        out << "null";
    else
        out << "{\"id\":" << (rejectedId.empty() ? "null" : Quote(rejectedId))
            << ",\"status\":\"rejected\",\"reason\":" << Quote(rejectedReason) << '}';
    out << ",\"script\":" << (latestScriptId.empty() ? "null" : tickRuntime.CurrentStatus(latestScriptId).Dump());
    out << ",\"scripts\":" << tickRuntime.Statuses().Dump();
    auto observers = residentMapHeat.sourceUnavailable ? MapleControl::Value::Array() : tickRuntime.ObserverStatuses();
    if (!residentMapHeat.packageRoot.empty() && observers.Elements().empty()) {
        observers.Add(MapleControl::Value::Object(
            {{"id", kMapHeatObserverId},
             {"status", residentMapHeat.sourceUnavailable ? "failed" : "waiting"},
             {"reason", residentMapHeat.sourceUnavailable ? "observer_source_unavailable" : "waiting_for_character"},
             {"control_released", true}}));
    }
    out << ",\"observers\":" << observers.Dump();
    out << ",\"tick_profile\":" << tickRuntime.Profile().Dump();
    out << ",\"host_profile\":";
    BeiDouBridge::hostProfile.Write(out);
    out << ",\"input_events\":" << inputEvents << "}\n";
    const std::string bytes = out.str();
    const std::string temporary = directory + "\\state.tmp";
    const HANDLE file =
        CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    const bool complete =
        WriteFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &written, nullptr) && written == bytes.size();
    const bool closed = CloseHandle(file) != FALSE;
    return complete && closed
           && MoveFileExA(temporary.c_str(), (directory + "\\state.json").c_str(),
                          MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
}

bool ReadScriptSource(const std::string& path, std::string& source) {
    std::ifstream file(path, std::ios::binary);
    if (!file) return false;
    file.seekg(0, std::ios::end);
    const auto length = file.tellg();
    if (length < 0 || length > 1024 * 1024) return false;
    source.resize(static_cast<std::size_t>(length));
    file.seekg(0);
    return static_cast<bool>(file.read(&source[0], static_cast<std::streamsize>(source.size())));
}

void ReadCommand() {
    std::ifstream input(directory + "\\command.txt");
    if (!input) return;
    std::string line;
    std::getline(input, line);
    input.close();
    DeleteFileA((directory + "\\command.txt").c_str());
    std::istringstream stream(line);
    unsigned int protocol = 0;
    std::uint64_t generation = 0;
    std::uint64_t value = 0;
    std::string targetInstance, id, operation, scriptId, extra;
    const bool header =
        line.size() <= 1024
        && static_cast<bool>(stream >> protocol >> targetInstance >> generation >> id >> operation >> value);
    if (!header) {
        rejectedId = id;
        rejectedReason = "invalid_command";
        return;
    }
    if (id == lastConsumedId) return;
    lastConsumedId = id;
    rejectedId.clear();
    rejectedReason.clear();
    bool valid = protocol == 1 && targetInstance == instanceId && !id.empty() && id.size() <= 64
                 && id.find_first_not_of("0123456789abcdefABCDEF-") == std::string::npos;
    if (operation == "script" || operation == "cancel_script") {
        stream >> scriptId;
        valid = valid && scriptId.size() == 32
                && scriptId.find_first_not_of("0123456789abcdefABCDEF") == std::string::npos && !(stream >> extra);
        if (operation == "script")
            // Dead-state tick scripts may submit player.revive(); action admission
            // rejects other native actions when the current HP is zero.
            valid = valid && generation == sceneGeneration && value <= 0xffffffffULL && previousState.ready;
        else
            valid = valid && value == 0;
    } else
        valid = valid && operation == "stop" && value == 0 && !(stream >> extra);
    if (!valid) {
        rejectedId = id;
        rejectedReason = "invalid_or_stale_command";
        if (!tickRuntime.Controlling() && tickAdapter.Released()) {
            commandId = id;
            commandStatus = "rejected";
            commandReason = rejectedReason;
        }
        return;
    }
    if (operation == "stop") {
        commandId = id;
        commandStatus = "running";
        commandReason.clear();
        tickRuntime.CancelControls("stopped");
        tickAdapter.Release();
        scriptCommand = false;
        stopCommand = true;
        return;
    }
    if (operation == "cancel_script") {
        if (tickRuntime.CurrentStatus(scriptId).Type() == MapleControl::Value::Kind::Null) {
            rejectedId = id;
            rejectedReason = "script_session_mismatch";
            return;
        }
        commandId = id;
        commandStatus = "running";
        commandReason.clear();
        commandScriptId = scriptId;
        scriptCommand = true;
        stopCommand = false;
        tickRuntime.Cancel(scriptId, "cancelled");
        return;
    }
    if (!tickRuntime.Controlling() && !tickAdapter.Released()) {
        rejectedId = id;
        rejectedReason = "busy";
        return;
    }
    std::string source;
    const bool sourceValid = ReadScriptSource(directory + "\\scripts\\" + scriptId + ".lua", source);
    // Optional directory package: the CLI publishes the require() root next to
    // the entry source. Wine maps the container root to Z:, so the workspace
    // path from the CLI is converted to this client process's own form.
    std::string packageRoot;
    {
        std::ifstream packageFile(directory + "\\scripts\\" + scriptId + ".package", std::ios::binary);
        if (packageFile) std::getline(packageFile, packageRoot);
        if (!packageRoot.empty() && packageRoot.back() == '\r') packageRoot.pop_back();
        if (!packageRoot.empty() && packageRoot.front() == '/') {
            for (auto& character : packageRoot)
                if (character == '/') character = '\\';
            packageRoot.insert(0, "Z:");
        }
    }
    // The tick runtime validates optional @tick.* metadata before the script
    // starts; other leading comments stay ordinary documentation.
    std::string error;
    const bool started =
        sourceValid
        && tickRuntime.StartPackage(scriptId, source, static_cast<std::uint32_t>(value), packageRoot, error);
    commandId = id;
    commandReason.clear();
    stopCommand = false;
    if (!started) {
        scriptCommand = false;
        commandStatus = "rejected";
        commandReason = !sourceValid ? "script_file_unavailable" : "script_load_error";
    } else {
        latestScriptId = commandScriptId = scriptId;
        commandStatus = "running";
        scriptCommand = true;
    }
}

// Called only for an admitted AutoAp after TickRuntime::Tick has returned.
// Other threads may still execute target code; Detours is not a proof of
// process-wide atomicity or complete recovery on failure.
bool PrepareNativeAutoAp(std::string& error) {
    const LONG state = InterlockedCompareExchange(&nativeAutoApReady, 2, 0);
    if (state == 1) {
        if (nativeAutoApThread == GetCurrentThreadId()) return true;
        error = "auto_ap_install_unknown";
        return false;
    }
    if (state != 0) {
        error = BeiDouBridge::NativeAutoApTransaction::InstallFailureReason(state);
        return false;
    }
    const std::array<unsigned char, 8> workflowExpected{{0xb8, 0xa8, 0x0b, 0xad, 0x00, 0xe8, 0xfc, 0x84}};
    const std::array<unsigned char, 8> modalExpected{{0xb8, 0x64, 0x71, 0xa8, 0x00, 0xe8, 0xed, 0x2f}};
    std::array<unsigned char, 8> workflowBytes{}, modalBytes{};
    const auto hash = NativeAutoApExecutableMatches();
    if (hash == NativeAutoApHash::Unavailable
        || (hash == NativeAutoApHash::Match
            && (!ReadAt(0x008C8692, workflowBytes) || !ReadAt(0x004EDBA1, modalBytes)))) {
        InterlockedExchange(&nativeAutoApReady, -2);
        error = "auto_ap_install_unknown";
        return false;
    }
    if (hash == NativeAutoApHash::Mismatch || workflowBytes != workflowExpected || modalBytes != modalExpected) {
        InterlockedExchange(&nativeAutoApReady, -1);
        error = "auto_ap_unsupported";
        return false;
    }
    LONG status = DetourTransactionBegin();
    if (status != NO_ERROR) {
        // Abort refuses another thread's transaction, but cannot distinguish an
        // unknown pre-existing transaction owned by this same thread.
        DetourTransactionAbort();
    } else {
        status = DetourUpdateThread(GetCurrentThread());
        if (status == NO_ERROR)
            status = DetourAttach(reinterpret_cast<void**>(&originalNativeModal), NativeAutoApModalHook);
        if (status == NO_ERROR)
            status = DetourTransactionCommit();
        else
            DetourTransactionAbort();
    }
    if (status != NO_ERROR) {
        InterlockedExchange(&nativeAutoApReady, -2);
        error = "auto_ap_install_unknown";
        return false;
    }
    nativeAutoApThread = GetCurrentThreadId();
    InterlockedExchange(&nativeAutoApReady, 1);
    return true;
}

// Native calls may pump another host frame. Nested observation and cancellation
// still run, but they cannot enter another physical delivery/transaction until
// the original native call returns.
struct NativeDispatchScope {
    explicit NativeDispatchScope(bool& flag) : flag(flag) { flag = true; }

    ~NativeDispatchScope() { flag = false; }

    bool& flag;
};

bool DeliverTickItem(BeiDouBridge::NativeTickAction& input, std::uint64_t frame, std::uint64_t now) {
    const auto revision = input.IntentRevision();
    const bool allowed = tickInput.itemThrottle.Allowed(now);
    input.RepeatDue(now, {}, allowed);
    if (input.DispatchPending() && allowed) {
        const auto request = input.TakeDispatch(now);
        input.item.Reset(); // The previous native receipt does not belong to this dispatch attempt.
        input.result.reason = "native_input_held";
        std::string error;
        const auto* blocked =
            request.kind == MapleControl::ActionKind::ReturnScroll
                ? BeiDouBridge::NativeTickInput::ReturnScrollBlockReason(previousState, tickInput.movement.Active())
                : nullptr;
        if (blocked != nullptr) {
            input.result.reason = blocked;
        } else if (!RequestNativeItem(request.kind, request.itemId, input.item, error)) {
            input.result.reason = error;
        }
    }
    if (input.item.Pending()) {
        std::uint32_t context = 0;
        if (!ReadAt(0x00BE7918, context)) context = 0;
        const auto consumed = input.ConsumeItem(
            tickInput.itemThrottle, previousState.characterKnown ? previousState.character.id : 0, sceneGeneration,
            context, GetTickCount64(), [](const BeiDouBridge::NativeItemUse::Item& item) {
                BeiDouBridge::NativeItemUse::Invoke(item, reinterpret_cast<ClientContext*>(item.context),
                                                    useCharacterItem, usePetFood);
            });
        if (sequence != frame || revision != input.IntentRevision()) return false;
        if (consumed == BeiDouBridge::NativeItemUse::Consumption::ContextChanged)
            input.result.reason = "item_context_changed";
    }
    return true;
}

bool TickTransactionIdentityMatches(MapleControl::State* checked = nullptr) {
    if (sceneGeneration != transactionIdentity.scene) return false;
    NativeContext liveNative;
    auto live = CaptureState(liveNative);
    if (!live.ready || !live.characterKnown || live.character.id != transactionIdentity.character
        || live.mapId != transactionIdentity.map || liveNative.user != transactionIdentity.native.user
        || liveNative.field != transactionIdentity.native.field || liveNative.stats != transactionIdentity.native.stats)
        return false;
    if (checked) *checked = std::move(live);
    return true;
}

// V17 CUIEquip calls CFuncKeyMappedMan before it separately opens alert settings.
// Only invoke the binding itself, preserving the original HP/MP thresholds.
const char* PreparePetPotion(const MapleControl::Action& request, std::uint32_t& manager) {
    const bool mp = request.potionMp;
    const std::array<unsigned char, 6> hpStore{{0x89, 0x86, 0xc0, 0x03, 0x00, 0x00}};
    const std::array<unsigned char, 6> mpStore{{0x89, 0x86, 0xc4, 0x03, 0x00, 0x00}};
    const std::array<unsigned char, 6> hpCall{{0x57, 0xe8, 0x52, 0xed, 0xd8, 0xff}};
    const std::array<unsigned char, 6> mpCall{{0x57, 0xe8, 0x96, 0xe8, 0xd8, 0xff}};
    if (NativeAutoApExecutableMatches() != NativeAutoApHash::Match
        || !MatchesCode(mp ? 0x007FF80C : 0x007FF2E4, mp ? mpCall : hpCall)
        || !MatchesCode(mp ? 0x0058E0C3 : 0x0058E057, mp ? mpStore : hpStore))
        return "pet_potion_unsupported";
    if (!NativeObservation::PotionRestores(NativeObservation::EquipmentDataRoot(), request.itemId, mp))
        return "pet_potion_not_restorative";
    NativeContext native;
    const auto live = CaptureState(native);
    if (!live.ready || !live.characterKnown || live.character.id != transactionIdentity.character
        || native.user != transactionIdentity.native.user || native.stats != transactionIdentity.native.stats
        || native.field != transactionIdentity.native.field || !live.character.known[6] || live.character.values[6] <= 0
        || live.actionIdle != MapleControl::Fact::True || !live.inventoryKnown)
        return "pet_potion_state_changed";
    if (std::none_of(live.inventory.begin(), live.inventory.end(), [&](const MapleControl::Item& row) {
            return row.inventoryType == 2 && row.slot > 0 && row.itemId == request.itemId && row.quantityKnown
                   && row.quantity > 0;
        }))
        return "pet_potion_missing";
    auto care = BeiDouBridge::NativePetFacts::Character(live.character.id, GetTickCount64());
    if (care.Type() != MapleControl::Value::Kind::Object || care["active_count"].Number() != 1
        || !care["inventory_complete"].Boolean() || care["pets"].Elements().size() != 1
        || !BeiDouBridge::NativePetFacts::HasActivePet(live.character.id)
        || care["login_hp_item"].Type() != MapleControl::Value::Kind::Number
        || care["login_mp_item"].Type() != MapleControl::Value::Kind::Number)
        return "pet_potion_pet_unknown";
    try {
        auto worn = NativeObservation::PetEquipment(live.character.id);
        if (worn.Type() != MapleControl::Value::Kind::Object
            || worn[mp ? "25" : "24"].Number() != (mp ? 1812003 : 1812002))
            return "pet_potion_pendant_missing";
        const auto columns = NativeObservation::PetPotions();
        if (!columns.manager || (mp ? columns.mp : columns.hp) != request.previousPotion
            || request.itemId == request.previousPotion)
            return "pet_potion_previous_changed";
        manager = columns.manager;
    } catch (const NativeObservation::ReadError&) {
        return "pet_potion_unavailable";
    }
    return nullptr;
}

// A tick trade has no preceding CLI snapshot. Apply the same ordinary-shop checks to a fresh
// observation, including discount/unknown prices and duplicate rows, before using the shared path.
bool TickShopMatches(const BeiDouBridge::NativeShopAction::Request& request, const MapleControl::State& state,
                     const NativeContext& native, const char*& reason) {
    using namespace BeiDouBridge::NativeShopAction;
    using MapleControl::Value;
    std::uint32_t mesos = 0;
    if (!SecureInteger(native.stats + 0xA5, mesos) || !TickInventoryMatches(request, state, mesos)) {
        reason = "shop_inventory_or_wallet_changed";
        return false;
    }
    const auto snapshot = NativeObservation::Collect("shop");
    const auto& shop = snapshot.data;
    const auto& busy = Member(shop, "busy");
    const auto& unavailable = Member(shop, "unavailable");
    if (snapshot.status != "ok" || !Member(shop, "open").Boolean() || busy.Type() != Value::Kind::Boolean
        || busy.Boolean() || unavailable.Type() != Value::Kind::Array || !unavailable.Elements().empty()
        || Member(shop, "quantity_dialog").Type() != Value::Kind::Null || Member(shop, "npc_id").Number() != request.npc
        || Member(Member(shop, "window"), "instance_ref").Text() != transactionInput.Intent().shop.windowRef) {
        reason = "shop_window_changed";
        return false;
    }
    if (request.direction == Direction::Sell) return true;
    const Value* match = nullptr;
    for (const auto& row : Member(shop, "buy_items").Elements()) {
        if (Member(row, "item_id").Number() != request.item) continue;
        if (match) {
            reason = "shop_buy_item_ambiguous";
            return false;
        }
        match = &row;
    }
    if (!match || Member(*match, "index").Number() != request.target || Member(*match, "bundle_quantity").Number() != 1
        || Member(*match, "unit_price").Number() != request.price
        || Member(*match, "raw_price").Number() != request.price) {
        reason = "shop_buy_item_changed";
        return false;
    }
    return true;
}

bool DispatchNativeShop(const BeiDouBridge::NativeShopAction::Request& request, bool resident, const char*& reason,
                        std::uint32_t& quote) {
    using namespace BeiDouBridge::NativeShopAction;
    const auto frame = sequence;
    const auto revision = transactionInput.IntentRevision();
    const auto residentReady = [&] {
        return tickRuntime.Controlling() && transactionInput.Intent().kind == MapleControl::ActionKind::ShopTrade
               && tickInput.ContinuousReleased() && request.scene == sceneGeneration && request.instance == instanceId
               && request.run == runId && sequence == frame && transactionInput.IntentRevision() == revision;
    };
    if (Expired(request, UnixMilliseconds())) {
        reason = "shop_action_expired";
        return false;
    }
    const bool inputBusy = resident ? !residentReady() : tickRuntime.Controlling() || !tickAdapter.Released();
    if (nativeShopLaneBusy || inputBusy || request.scene != sceneGeneration) {
        reason = "shop_action_busy_or_scene_changed";
        return false;
    }
    const auto executable = NativeAutoApExecutableMatches();
    if (executable != NativeAutoApHash::Match) {
        reason = executable == NativeAutoApHash::Mismatch ? "shop_executable_changed" : "shop_executable_unavailable";
        return false;
    }
    if (const auto mismatch = NativeShopFingerprintMismatch()) {
        reason = mismatch;
        return false;
    }
    NativeContext native;
    const auto state = CaptureState(native);
    const bool inputChanged =
        resident ? !residentReady() || !NativeShopInputIdle(state) || native.user != transactionIdentity.native.user
                       || native.field != transactionIdentity.native.field
                       || native.stats != transactionIdentity.native.stats || state.mapId != transactionIdentity.map
                 : tickRuntime.Controlling() || !tickAdapter.Released();
    if (!state.ready || state.dead != MapleControl::Fact::False || !state.characterKnown
        || state.character.id != request.character || request.scene != sceneGeneration || inputChanged) {
        reason = "shop_action_state_changed";
        return false;
    }
    if (resident && !TickShopMatches(request, state, native, reason)) return false;
    if (!NativeShopEquipmentGuardMatches(request, native.stats, state.character, reason)) return false;
    std::uint32_t restoreSellTab = UINT32_MAX;
    NativeDispatchScope lane(nativeShopLaneBusy);
    if (!NativeShopWindowMatches(request, reason, quote, restoreSellTab, resident)) return false;
    return SendNativeShop(request, reason, restoreSellTab, [&] {
        if (!resident) return true;
        // Rebuilding the sell list can enter native code. Never dispatch a withdrawn or replaced intent.
        if (!residentReady() || !TickTransactionIdentityMatches() || !residentReady()) {
            reason = "shop_action_state_changed";
            return false;
        }
        if (Expired(request, UnixMilliseconds())) {
            reason = "shop_action_expired";
            return false;
        }
        transactionInput.result.shopQuote = quote;
        transactionInput.result.dispatched = true;
        transactionInput.result.reason = "shop_trade_dispatched";
        return true;
    });
}

bool DeliverTickTransaction(std::uint64_t frame, std::uint64_t now) {
    using MapleControl::ActionKind;
    auto& input = transactionInput;
    if (!input.DispatchPending() || !tickInput.ContinuousReleased()) return true;
    const auto revision = input.IntentRevision();
    const auto kind = input.Intent().kind;
    // If a release completed during this flush, wait for the next unguarded NPC dispatch.
    if (kind == ActionKind::NpcTalk || kind == ActionKind::NpcReply) return true;
    if (kind == ActionKind::ReturnScroll && !tickInput.itemThrottle.Allowed(now)) return true;
    const auto current = [&] { return sequence == frame && revision == input.IntentRevision(); };
    const auto reject = [&](const std::string& error) {
        input.TakeDispatch(now); // Reject this one-shot without replay or dropping its owner/result.
        input.result.reason = error;
        input.result.effect = "rejected";
        return true;
    };
    NativeDispatchScope invoking(transactionInvoking);
    const bool identityMatches = TickTransactionIdentityMatches();
    if (!current()) return false;
    if (!identityMatches) return reject("transaction_identity_changed");
    if (kind == ActionKind::AutoAp) {
        std::uint32_t context = 0;
        std::string error;
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]
            || !previousState.character.known[10] || previousState.character.values[6] <= 0
            || previousState.character.values[10] <= 0 || !ReadAt(0x00BE7918, context) || !context)
            error = "auto_ap_state_unavailable";
        else if (instanceId != nativeAutoApAdmission.instance
                 || previousState.character.id != nativeAutoApAdmission.character
                 || sceneGeneration != nativeAutoApAdmission.scene || context != nativeAutoApAdmission.context
                 || currentNative.field != nativeAutoApField || currentNative.stats != nativeAutoApStats)
            error = "auto_ap_identity_changed";
        if (error.empty() && !PrepareNativeAutoAp(error)) {
            // Unsupported binaries and uncertain installation never dispatch.
        }
        if (!current()) return false;
        if (error.empty()) {
            NativeContext liveNative;
            const auto live = CaptureState(liveNative);
            std::uint32_t liveContext = 0;
            if (!live.ready || !live.characterKnown || live.character.id != nativeAutoApAdmission.character
                || liveNative.field != nativeAutoApField || liveNative.stats != nativeAutoApStats
                || liveNative.user != transactionIdentity.native.user || !ReadAt(0x00BE7918, liveContext)
                || liveContext != nativeAutoApAdmission.context)
                error = "auto_ap_identity_changed";
        }
        if (!current()) return false;
        if (!error.empty()) return reject(error);
        nativeAutoApTransaction = {};
        if (!nativeAutoApTransaction.Start(nativeAutoApAdmission)) {
            return reject("auto_ap_state_unavailable");
        }
        input.TakeDispatch(now); // Consume before the native call; never replay.
        nativeAutoApModalResult = 0;
        nativeAutoApActive = true;

        struct AutoApGuard {
            ~AutoApGuard() {
                nativeAutoApActive = false;
                nativeAutoApModal = 0;
            }
        } guard;

        // CUIStat control 2007 only forwards to this original workflow. Calling
        // it directly removes the unstable shortcut/window/focus dependency;
        // the verified native modal object still owns confirmation.
        reinterpret_cast<NativeAutoApWorkflow>(0x008C8692)(reinterpret_cast<void*>(context), 1);
        const bool confirmed =
            nativeAutoApModalResult == 6
            && nativeAutoApTransaction.State() == BeiDouBridge::NativeAutoApTransaction::Phase::AwaitingReturn;
        nativeAutoApTransaction.Returned(confirmed);
        if (!current()) return false;
        nativeAutoApConfirmed = confirmed;
        input.result.reason = confirmed ? "auto_ap_request_dispatched" : "auto_ap_confirmation_pending";
    } else if (kind == ActionKind::ShopTrade) {
        input.TakeDispatch(now); // Consumed before entering any client routine, including a sell-list rebuild.
        const auto request = nativeShopAdmission;
        const char* reason = "shop_action_rejected";
        std::uint32_t quote = 0;
        const bool sent = DispatchNativeShop(request, true, reason, quote);
        if (!current()) return false;
        input.result.reason = reason;
        input.result.effect = sent ? "unknown" : "rejected";
    } else if (kind == ActionKind::SetPetPotion) {
        std::uint32_t manager = 0;
        const auto reason = PreparePetPotion(input.Intent(), manager);
        if (!current()) return false;
        if (reason) return reject(reason);
        const auto request = input.TakeDispatch(now);
        input.result.dispatched = true;
        input.result.reason = "pet_potion_dispatched";
        struct FunctionKeyManager;
        using SetPotion = void(__thiscall*)(FunctionKeyManager*, int);
        const auto set = reinterpret_cast<SetPotion>(request.potionMp ? 0x0058E0A8 : 0x0058E03C);
        set(reinterpret_cast<FunctionKeyManager*>(manager), static_cast<int>(request.itemId));
        if (!current()) return false;
    } else if (kind == ActionKind::SkillUp) {
        input.TakeDispatch(now); // Consume before validation/native entry; never replay this request.
        const char* reason = "skill_up_state_unavailable";
        const bool invoked =
            DispatchNativeSkillUp(nativeSkillUpActionAdmission, nativeSkillUpActionPending, true, reason);
        if (!current()) return false;
        input.result.reason = reason;
        input.result.effect = invoked ? "unknown" : "rejected";
    } else if (kind == ActionKind::DropItem) {
        input.TakeDispatch(now);
        const auto request = nativeDropAdmission;
        const auto& source = request.source;
        const char* reason = nullptr;
        std::uint32_t user = 0;
        if (NativeAutoApExecutableMatches() != NativeAutoApHash::Match || NativeEquipFingerprintMismatch())
            reason = "drop_client_unsupported";
        else if (!NativeObservation::DropAllowed(sceneDataRoot, source))
            reason = "drop_item_restricted_or_unknown";
        else if (!ReadAt(0x00BEBF98, user) || !user || user != transactionIdentity.native.user)
            reason = "transaction_identity_changed";
        else {
            // The Lua observation may predate key release. Don't call the modal gate while busy.
            const auto open = BeiDouBridge::NativeDropAction::ReadGate(user, ReadAt<std::uint32_t>);
            const auto gate = reinterpret_cast<int(__stdcall*)(int)>(0x004F5697);
            const bool allowed = open == MapleControl::Fact::True && gate(1) != 0;
            if (!input.CheckDropGate(revision, sequence == frame)) return false;
            MapleControl::State live;
            const bool sameIdentity = allowed && TickTransactionIdentityMatches(&live);
            if (!input.CheckDropGate(revision, sequence == frame)) return false;
            std::uint32_t context = 0, character = 0;
            std::uint64_t serial = 0;
            if (open == MapleControl::Fact::Unknown)
                reason = "drop_gate_unavailable";
            else if (!allowed)
                reason = "drop_native_gate_closed";
            else if (!sameIdentity || !ReadAt(0x00BE7918, context) || !context || !ReadAt(context + 0x20B8, character)
                     || character != currentNative.stats)
                reason = "transaction_identity_changed";
            else if (!NativeShopInputIdle(live))
                reason = "drop_input_busy";
            else if (!ReadAt(source.stackObject + 0x18, serial) || serial != 0)
                reason = "drop_not_ordinary";
            else
                reason = pendingDrop.Prepare(live, request, UnixMilliseconds());
            if (!reason) {
                // Bind the pending decrement before calling the reentrant client. A consumed
                // intent alone is not a dispatch, and a dispatch is not a successful handoff.
                input.result.dispatched = true;
                input.result.reason = "drop_item_dispatched";
                input.result.effect = "unknown";
                MoveInventoryItem(context, source.inventoryType, source.slot, 0, request.count);
                return current();
            }
        }
        if (!current()) return false;
        input.result.reason = reason;
        input.result.effect = "rejected";
    } else if (kind == ActionKind::Equip) {
        input.TakeDispatch(now); // Consume before every validation/native entry; never replay this request.
        nativeEquipInvoked = false;
        const char* reason = "equip_state_unavailable";
        std::uint32_t context = 0;
        if (UnixMilliseconds() >= nativeEquipAdmission.deadlineMs)
            reason = "equip_request_expired";
        else if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6]
                 || previousState.character.values[6] <= 0)
            reason = "equip_state_unavailable";
        else if (CaptureNativeAction(currentNative.user).idle != MapleControl::Fact::True)
            reason = "equip_native_action_busy";
        else {
            const auto executable = NativeAutoApExecutableMatches();
            if (executable != NativeAutoApHash::Match)
                reason = executable == NativeAutoApHash::Mismatch ? "equip_executable_changed"
                                                                  : "equip_executable_unavailable";
            else if (const auto mismatch = NativeEquipFingerprintMismatch())
                reason = mismatch;
            else if (ValidateNativeEquip(nativeEquipAdmission, context, reason)) {
                // V17 0x4F5697 ends in ret 4: this is a callee-clean one-argument gate.
                const auto gate = reinterpret_cast<int(__stdcall*)(int)>(0x004F5697);
                const bool allowed = gate(1) != 0;
                if (!current()) return false;
                const bool sameIdentity = allowed && TickTransactionIdentityMatches();
                if (!current()) return false;
                std::uint32_t liveContext = 0;
                if (!allowed)
                    reason = "equip_native_gate_closed";
                else if (!sameIdentity || !ReadAt(0x00BE7918, liveContext) || liveContext != context)
                    reason = "transaction_identity_changed";
                else {
                    nativeEquipInvoked = true;
                    input.result.reason = "equip_request_dispatched";
                    input.result.effect = "unknown";
                    MoveInventoryItem(context, 1, nativeEquipAdmission.source.slot, nativeEquipAdmission.destination,
                                      -1);
                    if (!current()) return false;
                    return true;
                }
            }
        }
        if (!current()) return false;
        input.result.reason = reason;
        input.result.effect = "rejected";
    } else if (kind == ActionKind::Revive) {
        std::uint32_t window = 0;
        std::string error;
        if (!previousState.ready || !previousState.characterKnown || !previousState.character.known[6])
            error = "character_unavailable";
        else if (previousState.character.values[6] != 0)
            error = "already_alive";
        else if (reviveDispatchedCharacter == previousState.character.id)
            error = "revive_already_dispatched";
        else if (previousState.reviveRequestable == MapleControl::Fact::False)
            error = "revive_not_requestable";
        else if (!ReviveWindow(window, error)) {
            // Preserve the exact native-observation reason.
        }
        if (!current()) return false;
        if (!error.empty()) return reject(error);
        input.TakeDispatch(now);
        input.result.dispatched = true;
        input.result.reason = "revive_request_dispatched";
        reviveDispatchedCharacter = previousState.character.id;
        // The original CWnd notification handler dispatches control 1 to this slot.
        reinterpret_cast<ReviveButtonHandler>(0x008981E1)(reinterpret_cast<void*>(window), 1);
        if (!current()) return false;
    } else if (kind == ActionKind::ReturnScroll) {
        return DeliverTickItem(input, frame, now);
    }
    return true;
}

bool DeliverTickAction(ActionSlot slot, std::uint64_t frame, std::uint64_t now) {
    auto& input = tickInput[slot];
    const auto revision = input.IntentRevision();
    const auto& intent = input.Intent();
    const bool dispatched = input.Dispatched();
    const bool keyed = slot == ActionSlot::Attack || slot == ActionSlot::Jump || slot == ActionSlot::Pickup;
    const bool ordinaryKey = keyed && input.HasIntent() && (slot != ActionSlot::Attack || intent.skillId == 0);
    const auto beforeKeys = slot == ActionSlot::Attack && ordinaryKey && !dispatched
                                ? CaptureNativeAction(currentNative.user)
                                : BeiDouBridge::NativeActionState{};
    if (keyed && !input.action.Released()) {
        auto& keys = input.action;
        const auto current = [&] { return sequence == frame && revision == input.IntentRevision(); };
        const auto delivered =
            keys.Flush([&](unsigned int key, bool down,
                           std::uint64_t epoch) { return SendOwnedKey(keys, key, down, epoch, &input, now); },
                       [] { return characterUpdates; }, current);
        if (!current()) return false;
        if (delivered.failed && delivered.epoch == keys.Epoch()) input.result.reason = "input_route_unavailable";
    }
    if (ordinaryKey) {
        // The first keydown is delivered by NativeKeyInput. It stays down without a
        // pulse deadline. Jump has no synthetic repeat in this conservative bridge.
        if (slot == ActionSlot::Attack && !dispatched && input.Dispatched() && input.action.Dispatched())
            input.NativeStarted(intent, revision, beforeKeys, CaptureNativeAction(currentNative.user), true);
        if (slot != ActionSlot::Jump) input.RepeatDue(now, CaptureNativeRepeat(), true);
        if (slot != ActionSlot::Jump && input.DispatchPending() && input.Dispatched()
            && (intent.kind != MapleControl::ActionKind::Attack
                || CaptureNativeAction(currentNative.user).idle == MapleControl::Fact::True)) {
            unsigned int key = 0;
            const unsigned int binding = intent.kind == MapleControl::ActionKind::Pickup ? 50 : 52;
            std::string error;
            if (!BindingKey(BeiDouBridge::NativeBindingType::Action, binding, key, error)
                || !input.action.Held()[key]) {
                input.ReleaseAction();
                input.result.reason = "native_action_binding_changed";
            } else {
                std::uint32_t inputSystem = 0, manager = 0;
                if (ReadAt(0x00BEC33C, inputSystem) && inputSystem && ReadAt(0x00BEC20C, manager) && manager) {
                    const auto before = CaptureNativeAction(currentNative.user);
                    auto flags = ((scanCodes[key] & 0x7F) | ((scanCodes[key] & 0x80) << 1)) << 16;
                    flags |= inputModifiers(reinterpret_cast<InputSystem*>(inputSystem));
                    const auto messageKey = key == VK_LCONTROL || key == VK_RCONTROL ? VK_CONTROL
                                            : key == VK_LSHIFT || key == VK_RSHIFT   ? VK_SHIFT
                                            : key == VK_LMENU || key == VK_RMENU     ? VK_MENU
                                                                                     : key;
                    if (sequence != frame || revision != input.IntentRevision()) return false;
                    const auto request = input.TakeDispatch(now);
                    ++inputEvents;
                    // This is an actual repeat keydown, not a new union ownership
                    // transition and never an up/down pulse of the held key.
                    dispatchInput(0x100, messageKey, flags);
                    if (sequence != frame || revision != input.IntentRevision()) return false;
                    if (request.kind == MapleControl::ActionKind::Attack)
                        input.NativeStarted(request, revision, before, CaptureNativeAction(currentNative.user), true);
                } else {
                    input.result.reason = "input_route_unavailable";
                }
            }
        }
    } else if (slot == ActionSlot::Attack && input.HasIntent()) {
        input.RepeatDue(now, CaptureNativeRepeat(), true);
        if (input.DispatchPending() && input.action.Released() && tickInput.HeldKeysSettled()
            && (!input.Dispatched() || CaptureNativeAction(currentNative.user).idle == MapleControl::Fact::True)) {
            const auto request = input.TakeDispatch(now);
            BeiDouBridge::NativeSkillUse::Skill skill;
            skill.skillId = request.skillId;
            skill.character = previousState.character.id;
            skill.user = currentNative.user;
            skill.sceneGeneration = sceneGeneration;
            skill.inputEpoch = input.action.Epoch();
            // No animation/pulse timeout. The current held intent owns this pending
            // direction/context transaction; replacement and release cancel it.
            skill.deadline = (std::numeric_limits<std::uint64_t>::max)();
            input.skill.Request(skill);
            input.result.skillRequested = true;
            input.result.skill = input.skill.Result();
        }
        if (input.skill.Pending()) {
            BeiDouBridge::NativeSkillUse::Context context;
            context.character = previousState.character.id;
            context.user = currentNative.user;
            context.sceneGeneration = sceneGeneration;
            context.inputEpoch = input.action.Epoch();
            context.now = now;
            context.updatedCharacter = updatedCharacter;
            context.characterUpdates = characterUpdates;
            context.facingKnown = previousState.facingKnown;
            context.facingLeft = previousState.facingLeft;
            const auto request = intent;
            const auto before = CaptureNativeAction(currentNative.user);
            input.skill.Consume(context, InvokeNativeSkill);
            if (sequence != frame || revision != input.IntentRevision()) return false;
            if (input.skill.Pending()) return true;
            input.result.skill = input.skill.Result();
            input.result.reason = input.result.skill.reason;
            if (input.result.skill.nativeResultKnown)
                input.NativeStarted(request, revision, before, CaptureNativeAction(currentNative.user),
                                    input.result.skill.dispatched);
        }
    } else if (slot == ActionSlot::Item && !DeliverTickItem(input, frame, now)) {
        return false;
    }
    input.ActionFlushed(updatedCharacter, characterUpdates, currentNative.loginStage || !currentNative.user);
    return true;
}

void ReleaseTickNpcButton(std::uint64_t now) {
    // Once down is posted, release the same HWND even after cancellation or a scene change.
    if (tickReplyRelease.window && now >= tickReplyRelease.at) {
        PostScriptCenterClick(tickReplyRelease.x, tickReplyRelease.y, 2, tickReplyRelease.window);
        tickReplyRelease = {};
    }
}

bool DeliverTickNpc() {
    using namespace BeiDouBridge::NativeTickNpc;
    auto& input = transactionInput;
    const auto now = GetTickCount64();
    if (tickReplyWindow && now < tickReplyDownAt) return true;
    const auto revision = input.IntentRevision();
    const auto frame = sequence;
    const auto request = input.Intent();
    const auto reject = [&](const char* reason) {
        input.TakeDispatch(now);
        input.result.reason = reason;
        input.result.effect = "rejected";
        return true;
    };
    State live;
    const bool same = TickTransactionIdentityMatches(&live);
    if (sequence != frame || revision != input.IntentRevision()) return false;
    if (!same || nativeShopLaneBusy || NativeAutoApExecutableMatches() != NativeAutoApHash::Match)
        return reject("npc_context_changed");
    Target target;
    const auto changed = Resolve(request, live, NativeObservation::Collect("dialog").data, tickConversation, target);
    if (sequence != frame || revision != input.IntentRevision()) return false;
    if (changed) return reject(changed);
    if (!(target == tickNpcTarget)) return reject("npc_target_changed");
    if (request.kind == ActionKind::NpcReply) {
        const auto window = FindClientGameWindow();
        if (!window || (tickReplyWindow && window != tickReplyWindow)) return reject("npc_window_changed");
        if (request.npcReply == MapleControl::NpcReply::Close && RemoteInputActive()) return reject("remote_input");
        if (!tickReplyWindow) {
            PostScriptCenterClick(target.x, target.y, 0, window);
            tickReplyWindow = window;
            tickReplyDownAt = now + 50;
            return true;
        }
        input.TakeDispatch(now);
        if (request.npcReply != MapleControl::NpcReply::Close) tickConversation.answered = target.page;
        tickReplyRelease = {window, target.x, target.y, now + 50};
        tickReplyWindow = nullptr;
        input.result.dispatched = true;
        input.result.reason = "npc_reply_dispatched";
        PostScriptCenterClick(target.x, target.y, 1, window);
        return true;
    }

    BeiDouBridge::NativeShopLifecycle::Request open;
    open.action = BeiDouBridge::NativeShopLifecycle::Action::Open;
    NativeShopLifecycleAdmission windows;
    const char* reason = nullptr;
    std::uint32_t talking = 0;
    NativeNpcAdmission npc;
    if (!NativeShopInputIdle(live) || !NativeShopLifecycleWindows(open, windows, reason)
        || !ReadAt(currentNative.user + 0x3134, talking) || talking || tickNpcInvoking)
        return reject("npc_talk_busy");
    if (ReadUniqueNativeNpc(target.object, request.npcId, npc) != NativeNpcLookup::Matched
        || npc.identity.coordinates[0] != target.x || npc.identity.coordinates[1] != target.y
        || !NativeNpcStillMatches(npc))
        return reject("npc_target_changed");

    // CUITalk may run UpdateHook recursively. Publish the receipt before entering it,
    // leaving the transaction and input dispatch guards free for the owner's next page.
    input.TakeDispatch(now);
    input.result.dispatched = true;
    input.result.reason = "npc_talk_dispatched";
    tickConversation = {request, now, partyEvents.CurrentVerdict()};
    NativeDispatchScope modal(tickNpcInvoking);
    BeiDouBridge::NativeShopLifecycle::InvokeNpcTalk(
        reinterpret_cast<void*>(currentNative.user), npc.reference,
        [](NativeNpcReference* reference) { nativeNpcAddRef(reference); },
        [](void* user, NativeNpcReference reference) { nativeNpcTalk(user, reference); });
    return sequence == frame && revision == input.IntentRevision();
}

bool DeliverTickInput() {
    static bool delivering = false;
    if (delivering) return false;
    const auto kind = transactionInput.Intent().kind;
    if (transactionInput.DispatchPending() && tickInput.ContinuousReleased()
        && (kind == MapleControl::ActionKind::NpcTalk || kind == MapleControl::ActionKind::NpcReply))
        return DeliverTickNpc();
    NativeDispatchScope scope(delivering);
    const auto frame = sequence;
    auto& movement = tickInput.movement;
    const auto epoch = movement.Epoch();
    const auto current = [&] { return sequence == frame && epoch == movement.Epoch(); };
    if (!movement.Released())
        movement.Flush([&](unsigned int key, bool down,
                           std::uint64_t targetEpoch) { return SendOwnedKey(movement, key, down, targetEpoch); },
                       [] { return characterUpdates; }, current);
    if (!current()) return false;
    tickInput.MovementFlushed(updatedCharacter, characterUpdates, currentNative.loginStage || !currentNative.user);

    const auto now = GetTickCount64();
    for (const auto slot : {ActionSlot::Attack, ActionSlot::Jump, ActionSlot::Item, ActionSlot::Pickup})
        if (!DeliverTickAction(slot, frame, now)) return false;
    return DeliverTickTransaction(frame, now);
}

bool SkillUpChannelAvailable(bool resident) {
    if (!resident) return !tickRuntime.Controlling() && tickAdapter.Released();
    return tickRuntime.Controlling() && transactionInput.Intent().kind == MapleControl::ActionKind::SkillUp
           && tickInput.ContinuousReleased();
}

bool DispatchNativeSkillUp(const BeiDouBridge::NativeSkillUp::Request& request,
                           BeiDouBridge::NativeSkillUp::PendingFence& pending, bool resident, const char*& reason) {
    using namespace BeiDouBridge::NativeSkillUp;
    namespace Facts = BeiDouBridge::NativeSkillUpFacts;
    const auto frame = sequence;
    const auto revision = transactionInput.IntentRevision();
    if (Expired(request, UnixMilliseconds())) {
        reason = "skill_up_expired";
        return false;
    }
    if (!SkillUpChannelAvailable(resident) || request.scene != sceneGeneration) {
        reason = "skill_up_busy_or_scene_changed";
        return false;
    }
    const auto& otherPending = resident ? nativeSkillUpPending : nativeSkillUpActionPending;
    if (otherPending.pending) {
        reason = "skill_up_confirmation_pending";
        return false;
    }
    const auto hash = NativeAutoApExecutableMatches();
    auto read = [](std::uint32_t address, auto& value) { return ReadAt(address, value); };
    NativeCalls<decltype(read)> calls{read};
    if (hash != NativeAutoApHash::Match || !calls.Fingerprints()) {
        reason = "skill_up_unsupported";
        return false;
    }
    try {
        NativeContext native;
        auto state = CaptureState(native);
        Facts::JobSp job{};
        std::uint32_t context = 0, manager = 0;
        if (state.ready && state.dead == MapleControl::Fact::False && request.scene == sceneGeneration
            && state.characterKnown && state.character.id == request.character && state.character.known[1]
            && !SupportedSkill(state.character.values[1], request.skill)) {
            reason = "skill_up_job_skill_unsupported";
            return false;
        }
        if (!state.ready || state.dead != MapleControl::Fact::False || request.scene != sceneGeneration
            || !SkillUpChannelAvailable(resident) || !Facts::CaptureJobSp(state, request, job)
            || !ReadAt(0x00BE7918, context) || !context || !ReadAt(0x00BE78DC, manager) || !manager || !native.stats) {
            reason = "skill_up_state_unavailable";
            return false;
        }
        const auto skill = calls.Lookup(manager, request.skill);
        std::uint32_t blocked = 0;
        if (!skill || !ReadAt(skill + 0x2c, blocked) || blocked != 0) {
            reason = "skill_up_skill_unavailable";
            return false;
        }
        auto bytes = [](std::uintptr_t address, std::size_t size) { return NativeObservation::Bytes(address, size); };
        const bool beginner = BeginnerSkill(request.skill);
        const auto groups = beginner ? std::vector<std::uint32_t>{0} : OrdinaryGroups(job.job);
        if (!Facts::GroupContains(bytes, manager, groups, request.skill, skill, beginner)) {
            reason = "skill_up_group_unavailable_or_not_member";
            return false;
        }
        Facts::BeginnerVisibilitySnapshot visibility;
        if (beginner && !Facts::BeginnerVisible(bytes, native.stats, request.skill, skill, visibility)) {
            reason = "skill_up_visibility_unavailable_or_hidden";
            return false;
        }
        if (pending.pending) {
            if (resident) {
                reason = "skill_up_confirmation_pending";
                return false;
            }
            const auto prior = Facts::SkillLevels(bytes, native.stats, pending.skill);
            std::uint32_t priorSp = 0;
            if (!SelectPoints(
                    pending.skill, job.sp,
                    [&](std::uint32_t& points) {
                        return state.character.known[0]
                               && Facts::BeginnerPoints(bytes, native.stats, state.character.values[0], points);
                    },
                    priorSp)
                || !pending.Confirm(job.character, job.job, prior.base, priorSp)) {
                reason = "skill_up_confirmation_pending";
                return false;
            }
        }
        if (!SelectPoints(
                request.skill, job.sp,
                [&](std::uint32_t& points) {
                    return state.character.known[0]
                           && Facts::BeginnerPoints(bytes, native.stats, state.character.values[0], points);
                },
                job.sp)) {
            reason = "skill_up_state_unavailable";
            return false;
        }
        const auto levels = Facts::SkillLevels(bytes, native.stats, request.skill);
        const auto count = Facts::ResourceCount(skill, request.skill);
        Eligibility facts{true, sceneGeneration, job.character, job.job, job.sp, count, levels.base, levels.delta};
        if (RequiresMaster(request.skill))
            facts.masterKnown = Facts::SkillMaster(bytes, native.stats, request.skill, facts.master);
        if (const auto failure = BatchFailure(request, facts)) {
            reason = failure;
            return false;
        }
        auto checkStage = [&](const MapleControl::State& snapshot, std::uint32_t character) {
            if (const auto failure = StageFailure(bytes, character, snapshot.character.known[0],
                                                  snapshot.character.values[0], request.skill, request.remaining)) {
                reason = failure;
                return false;
            }
            return true;
        };
        if (!checkStage(state, native.stats)) return false;
        if (!calls.CanRaise(context, skill)) {
            reason = "skill_up_requirements_unmet";
            return false;
        }
        NativeContext liveNative;
        const auto live = CaptureState(liveNative);
        Facts::JobSp liveJob{};
        std::uint32_t liveContext = 0, liveManager = 0, liveBlocked = 0;
        if (!live.ready || live.dead != MapleControl::Fact::False || !SkillUpChannelAvailable(resident)
            || request.scene != sceneGeneration || !Facts::CaptureJobSp(live, request, liveJob)
            || liveJob.job != job.job || liveNative.field != native.field || liveNative.stats != native.stats
            || liveNative.user != native.user || !ReadAt(0x00BE7918, liveContext) || liveContext != context
            || !ReadAt(0x00BE78DC, liveManager) || liveManager != manager
            || calls.Lookup(manager, request.skill) != skill || !ReadAt(skill + 0x2c, liveBlocked)
            || liveBlocked != 0) {
            reason = "skill_up_state_changed";
            return false;
        }
        if (!Facts::GroupContains(bytes, liveManager, groups, request.skill, skill, beginner)) {
            reason = "skill_up_group_unavailable_or_not_member";
            return false;
        }
        Facts::BeginnerVisibilitySnapshot liveVisibility;
        if (beginner
            && (!Facts::BeginnerVisible(bytes, liveNative.stats, request.skill, skill, liveVisibility)
                || !(liveVisibility == visibility))) {
            reason = "skill_up_visibility_unavailable_or_hidden";
            return false;
        }
        if (!SelectPoints(
                request.skill, liveJob.sp,
                [&](std::uint32_t& points) {
                    return live.character.known[0]
                           && Facts::BeginnerPoints(bytes, liveNative.stats, live.character.values[0], points);
                },
                liveJob.sp)) {
            reason = "skill_up_state_unavailable";
            return false;
        }
        if (liveJob.sp != job.sp) {
            reason = "skill_up_state_changed";
            return false;
        }
        const auto liveLevels = Facts::SkillLevels(bytes, liveNative.stats, request.skill);
        if (liveLevels.base != levels.base || liveLevels.delta != levels.delta
            || Facts::ResourceCount(skill, request.skill) != count) {
            reason = "skill_up_state_changed";
            return false;
        }
        Eligibility liveFacts{true,       sceneGeneration, liveJob.character, liveJob.job,
                              liveJob.sp, count,           liveLevels.base,   liveLevels.delta};
        if (RequiresMaster(request.skill)) {
            liveFacts.masterKnown = Facts::SkillMaster(bytes, liveNative.stats, request.skill, liveFacts.master);
            if (!liveFacts.masterKnown) {
                reason = "skill_up_master_unavailable";
                return false;
            }
            if (!facts.masterKnown || liveFacts.master != facts.master) {
                reason = "skill_up_state_changed";
                return false;
            }
        }
        if (const auto failure = BatchFailure(request, liveFacts)) {
            reason = failure;
            return false;
        }
        if (!BeginnerSkill(request.skill)) {
            if (const auto failure =
                    LevelRecheckFailure(live.character.known[0], state.character.values[0], live.character.values[0])) {
                reason = failure;
                return false;
            }
            if (!checkStage(live, liveNative.stats)) return false;
        }
        if (request.scene != sceneGeneration || !SkillUpChannelAvailable(resident) || !ReadAt(0x00BE7918, liveContext)
            || liveContext != context || !ReadAt(context + 0x20b8, liveContext) || liveContext != native.stats
            || !ReadAt(0x00BE78DC, liveManager) || liveManager != manager) {
            reason = "skill_up_state_changed";
            return false;
        }
        if (!calls.Gate(context)) {
            reason = "skill_up_gate_closed";
            return false;
        }
        if (Expired(request, UnixMilliseconds())) {
            reason = "skill_up_expired";
            return false;
        }
        const bool sameIdentity = !resident || TickTransactionIdentityMatches();
        if (!sameIdentity || sequence != frame || (resident && revision != transactionInput.IntentRevision())) {
            reason = "skill_up_state_changed";
            return false;
        }
        pending.Arm(request, job.job, levels.base, job.sp);
        if (resident) {
            nativeSkillUpActionInvoked = true;
            transactionInput.result.reason = "skill_up_event_invoked";
            transactionInput.result.effect = "unknown";
        }
        calls.Request(context, request.skill);
        reason = "skill_up_event_invoked";
        return true;
    } catch (const NativeObservation::ReadError&) {
        reason = "skill_up_state_unavailable";
        return false;
    }
}

void ReconcileResidentSkillUp(bool identityChanged) {
    if (!nativeSkillUpActionPending.pending || !nativeSkillUpActionInvoked) return;
    MapleControl::ActionResult withdrawn;
    auto& result =
        transactionInput.Intent().kind == MapleControl::ActionKind::SkillUp ? transactionInput.result : withdrawn;
    if (identityChanged || !previousState.ready || !previousState.characterKnown || !previousState.character.known[1]
        || previousState.character.id != nativeSkillUpActionPending.character
        || previousState.character.values[1] != nativeSkillUpActionPending.job || !currentNative.stats) {
        result.reason = "skill_up_confirmation_unknown";
        result.effect = "unknown";
        return;
    }
    try {
        auto bytes = [](std::uintptr_t address, std::size_t size) { return NativeObservation::Bytes(address, size); };
        const auto levels =
            BeiDouBridge::NativeSkillUpFacts::SkillLevels(bytes, currentNative.stats, nativeSkillUpActionPending.skill);
        if (levels.base == nativeSkillUpActionPending.base) {
            result.reason = "skill_up_confirmation_pending";
            return;
        }
        if (!nativeSkillUpActionPending.ConfirmResident(previousState.character.id, previousState.character.values[1],
                                                        levels.base)) {
            result.reason = "skill_up_confirmation_unknown";
            result.effect = "unknown";
            return;
        }
        result.reason = "skill_up_observed_delta";
        result.effect = "confirmed";
    } catch (const NativeObservation::ReadError&) {
        result.reason = "skill_up_confirmation_pending";
    }
}

void TickMapHeatObserver(ULONGLONG now) {
    auto& observer = residentMapHeat;
    if (observer.packageRoot.empty()) return;
    const auto& state = previousState;
    const auto character = state.ready ? state.character.id : 0;
    if (observer.character != 0 && (currentNative.loginStage || (character != 0 && observer.character != character))) {
        tickRuntime.Cancel(kMapHeatObserverId, currentNative.loginStage ? "left_game" : "character_changed");
        observer.character = 0;
        observer.scene = 0;
        observer.attempts = 0;
        observer.checkAt = 0;
        observer.sourceUnavailable = false;
    }
    // Unready/map transition frames only defer admission; transient loss of
    // the native user while zoning does not end a running observer.
    if (character == 0 || currentNative.loginStage || !state.characterUpdatesKnown) {
        observer.scene = 0;
        return;
    }
    if (observer.scene != sceneGeneration) {
        observer.scene = sceneGeneration;
        observer.firstUpdate = state.characterUpdates;
        return;
    }
    if (state.characterUpdates - observer.firstUpdate < 2 || now < observer.checkAt || observer.attempts >= 3) return;
    observer.checkAt = now + 5000;
    const auto status = Member(tickRuntime.CurrentStatus(kMapHeatObserverId), "status").Text();
    if (status == "running" || (status == "completed" && observer.attempts != 0)) return;

    observer.character = character;
    ++observer.attempts;
    std::string source;
    observer.sourceUnavailable =
        !ReadScriptSource(observer.packageRoot + "\\observation\\map_heat_observer.lua", source);
    if (observer.sourceUnavailable) return;
    std::string error;
    tickRuntime.StartObserverPackage(kMapHeatObserverId, source, observer.packageRoot, error);
}

void Tick() {
    const ULONGLONG now = GetTickCount64();
    ReleaseTickNpcButton(now);
    NativeContext native;
    trajectoryMobs.clear();
    trajectoryPool = 0;
    MapleControl::State state = CaptureState(native, true);
    if (state.monstersKnown) NativeObservation::ObserveMobTemplates(sceneDataRoot, state.monsters, now);
    const bool changed = haveScene
                         && (native.field != currentNative.field || native.stats != currentNative.stats
                             || native.user != currentNative.user || state.mapKnown != previousState.mapKnown
                             || (state.mapKnown && state.mapId != previousState.mapId)
                             || (state.characterKnown && state.character.id != previousState.character.id));
    if (changed) ++sceneGeneration;
    state.instanceId = instanceId;
    state.sequence = ++sequence;
    state.observedAtMs = UnixMilliseconds();
    state.sceneGeneration = sceneGeneration;
    currentNative = native;
    previousState = std::move(state);
    currentState = &previousState;
    haveScene = true;
    NativeObservation::BindInventoryContext(previousState, runId, sceneDataRoot);
    pendingDrop.Observe(previousState);
    const bool ready = previousState.ready;
    if (changed || !ready || !previousState.characterKnown) combatRewards = {};
    combatRewards.ready = ready && previousState.characterKnown;
    const auto activeScene = ready && previousState.characterKnown && previousState.mapKnown ? sceneGeneration : 0;
    localAttacks.Bind(activeScene);
    remoteAttacks.Bind(activeScene);
    partyEvents.Bind(activeScene);
    if (changed || !ready || previousState.dead != MapleControl::Fact::False)
        tickConversation = {};
    else if (!tickConversation.owner.empty())
        tickConversation.Observe(NativeObservation::Collect("dialog").data, now, partyEvents.CurrentVerdict());

    if (ready && previousState.characterKnown && previousState.character.known[6]
        && previousState.character.id == reviveDispatchedCharacter && previousState.character.values[6] > 0)
        reviveDispatchedCharacter = 0;
    const bool dead = ready && previousState.characterKnown && previousState.character.known[6]
                      && previousState.character.values[6] == 0;
    const bool characterExited = native.loginStage || native.user == 0;
    // A dead character may stop stepping. Physical keyups must still reach the
    // original input route; only their subsequent character-update fence is waived.
    tickInput.Observe(native.user, updatedCharacter, characterUpdates, characterExited || dead);
    tickInput.ObserveAction(CaptureNativeAction(native.user), characterExited || changed);
    ReconcileResidentSkillUp(changed || characterExited);
    const bool deadOrStale = changed || !ready || dead;
    const bool pendingRevive = !changed && dead && transactionInput.Intent().kind == MapleControl::ActionKind::Revive;
    if (deadOrStale && pendingRevive) {
        // Preserve the one-shot revive until dispatch, but release any stale movement keys.
        if (tickInput.movement.Active()) {
            std::string error;
            if (!tickAdapter.SetHeldKeys({}, error)) {
                tickAdapter.Release();
                transactionInput.result.reason = error;
            }
        }
    } else if (deadOrStale && tickInput.AnyIntent())
        tickAdapter.Release();

    ReadCommand();
    TickMapHeatObserver(now);
    trajectoryGameThread = true;
    tickRuntime.Tick(changed);
    trajectoryGameThread = false;
    if (scriptCommand) {
        const auto script = tickRuntime.CurrentStatus(commandScriptId);
        if (script.Type() != MapleControl::Value::Kind::Null && Member(script, "status").Text() != "running") {
            commandStatus = Member(script, "status").Text();
            commandReason = Member(script, "reason").Text();
            scriptCommand = false;
        }
    }
    if (stopCommand && !tickRuntime.Controlling() && tickAdapter.Released()) {
        commandStatus = "completed";
        commandReason = "stopped";
        stopCommand = false;
    }
    NativeObservation::Tick(directory, instanceId, runId, sceneGeneration, sequence, sceneDataRoot, scriptCenterMenu);
    BeiDouBridge::LoginAction::Tick(directory, instanceId, runId);
    if (!nativeShopLaneBusy && !tickNpcInvoking && !tickReplyRelease.window) {
        const bool npcTalkClaimed = TickNativeNpcTalk();
        const bool cashShopClaimed = npcTalkClaimed ? false : TickCashShop();
        const bool scriptCenterClaimed = (npcTalkClaimed || cashShopClaimed) ? false : TickScriptCenter();
        const bool win32InputClaimed =
            (npcTalkClaimed || cashShopClaimed || scriptCenterClaimed) ? false : TickWin32Input();
        const bool shopLifecycleClaimed =
            (npcTalkClaimed || cashShopClaimed || scriptCenterClaimed || win32InputClaimed) ? false
                                                                                            : TickNativeShopLifecycle();
        if (!npcTalkClaimed && !cashShopClaimed && !scriptCenterClaimed && !win32InputClaimed && !shopLifecycleClaimed)
            BeiDouBridge::NativeShopAction::Tick(
                directory, instanceId, runId,
                [](const BeiDouBridge::NativeShopAction::Request& request, const char*& reason, std::uint32_t& quote) {
                    return DispatchNativeShop(request, false, reason, quote);
                });
    } else if (activeNpcTalk) {
        TickWin32Input(activeNpcTalk);
    }
    BeiDouBridge::NativeSkillUp::Tick(directory, instanceId, runId,
                                      [](const BeiDouBridge::NativeSkillUp::Request& request, const char*& reason) {
                                          return DispatchNativeSkillUp(request, nativeSkillUpPending, false, reason);
                                      });
    BeiDouBridge::NativeSkillUp::TickReconcile(
        directory, instanceId, runId,
        [](const BeiDouBridge::NativeSkillUp::Request& request, const std::string& originalId, const char*& reason) {
            namespace Facts = BeiDouBridge::NativeSkillUpFacts;
            auto& pending = nativeSkillUpPending;
            reason = "skill_up_confirmation_pending";
            if (BeiDouBridge::NativeSkillUp::Expired(request, UnixMilliseconds()) || request.scene != sceneGeneration
                || tickRuntime.Controlling() || !tickAdapter.Released())
                return false;
            try {
                auto bytes = [](std::uintptr_t address, std::size_t size) {
                    return NativeObservation::Bytes(address, size);
                };
                NativeContext native;
                const auto state = CaptureState(native);
                Facts::JobSp job{};
                if (!state.ready || !Facts::CaptureJobSp(state, request, job) || !native.stats) return false;
                if (BeiDouBridge::NativeSkillUp::ReconcileRecorded(pending, request, originalId, sceneGeneration,
                                                                   UnixMilliseconds(), job.job)) {
                    reason = "skill_up_observed_delta";
                    return true;
                }
                if (!pending.Matches(request, originalId) || job.job != pending.job) return false;
                std::uint32_t sp = 0;
                if (!BeiDouBridge::NativeSkillUp::SelectPoints(
                        pending.skill, job.sp,
                        [&](std::uint32_t& points) {
                            return state.character.known[0]
                                   && Facts::BeginnerPoints(bytes, native.stats, state.character.values[0], points);
                        },
                        sp))
                    return false;
                const auto levels = Facts::SkillLevels(bytes, native.stats, pending.skill);
                NativeContext verifyNative;
                const auto verify = CaptureState(verifyNative);
                Facts::JobSp verifyJob{};
                if (!verify.ready || request.scene != sceneGeneration || tickRuntime.Controlling()
                    || !tickAdapter.Released() || !Facts::CaptureJobSp(verify, request, verifyJob)
                    || verifyJob.job != job.job || verifyNative.stats != native.stats
                    || verifyNative.field != native.field || verifyNative.user != native.user)
                    return false;
                std::uint32_t verifySp = 0;
                if (!BeiDouBridge::NativeSkillUp::SelectPoints(
                        pending.skill, verifyJob.sp,
                        [&](std::uint32_t& points) {
                            return verify.character.known[0]
                                   && Facts::BeginnerPoints(bytes, verifyNative.stats, verify.character.values[0],
                                                            points);
                        },
                        verifySp))
                    return false;
                const auto verifyLevels = Facts::SkillLevels(bytes, verifyNative.stats, pending.skill);
                std::uint32_t context = 0, character = 0;
                if (sp != verifySp || levels.base != verifyLevels.base || levels.delta != verifyLevels.delta
                    || request.scene != sceneGeneration || tickRuntime.Controlling() || !tickAdapter.Released()
                    || !ReadAt(0x00BE7918, context) || !context || !ReadAt(context + 0x20b8, character)
                    || character != native.stats || BeiDouBridge::NativeSkillUp::Expired(request, UnixMilliseconds()))
                    return false;
                if (!BeiDouBridge::NativeSkillUp::ReconcileObserved(pending, request, originalId, sceneGeneration,
                                                                    UnixMilliseconds(), job.job, levels.base, sp))
                    return false;
                reason = "skill_up_observed_delta";
                return true;
            } catch (const NativeObservation::ReadError&) {
                return false;
            }
        });
    if (BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled())
        BeiDouBridge::NativeParty::Tick(previousState, directory, runId, UnixMilliseconds());
    if (now - lastPublishedAt >= 25) {
        NativeObservation::PollNotifications(*eventTransport, previousState);
        eventsPublished = eventTransport->Flush(previousState);
        if (!Publish(previousState)) {
            // This is a shared host transport failure, not a script failure.
            tickRuntime.CancelAll("state_publish_failed");
            tickAdapter.Release();
        }
        lastPublishedAt = now;
    }
    DeliverTickInput();
}

void DriveAutoApModal() {
    const auto modal = nativeAutoApModal;
    if (!modal) return;
    const int controlId = 6;
    std::uint32_t manager = 0, focused = 0, table = 0, type = 0, handler = 0, context = 0;
    if (!ReadAt(0x00BEC20C, manager) || !manager || !ReadAt(manager + 0x80, focused) || !ReadAt(modal, table)
        || !ReadAt(modal + 0x94, type) || !ReadAt(table + 0x20, handler) || !ReadAt(0x00BE7918, context))
        return;
    NativeContext liveNative;
    const auto live = CaptureState(liveNative);
    if (!live.ready || !live.characterKnown || (instanceId != nativeAutoApAdmission.instance)
        || liveNative.field != currentNative.field || liveNative.stats != currentNative.stats)
        return;
    bool enabled = false;
    try {
        const auto ui = NativeObservation::Collect("ui");
        const auto& windows = Member(ui.data, "windows");
        if (ui.status != "ok" || windows.Type() != MapleControl::Value::Kind::Array) return;
        unsigned int matches = 0;
        for (const auto& window : windows.Elements()) {
            const auto& address = Member(window, "address");
            if (address.Type() != MapleControl::Value::Kind::String) continue;
            std::uintptr_t parsed = 0;
            std::istringstream stream(address.Text());
            stream >> std::hex >> parsed;
            if (!stream || parsed != modal) continue;
            const auto& buttons = Member(window, "buttons");
            if (buttons.Type() != MapleControl::Value::Kind::Array) return;
            for (const auto& button : buttons.Elements()) {
                const auto& id = Member(button, "control_id");
                const auto& available = Member(button, "enabled");
                if (id.Type() == MapleControl::Value::Kind::Number && id.Number() == controlId) {
                    ++matches;
                    enabled = available.Type() == MapleControl::Value::Kind::Boolean && available.Boolean();
                }
            }
        }
        if (matches != 1) return;
    } catch (const NativeObservation::ReadError&) {
        return;
    }
    std::uint32_t focusAgain = 0;
    if (!ReadAt(manager + 0x80, focusAgain) || focusAgain != focused) return;
    const BeiDouBridge::NativeAutoApTransaction::Identity identity{live.character.id, sceneGeneration, context,
                                                                   instanceId};
    const bool verified = table == 0x00B3BB24 && type == 1001 && handler == 0x008D5251 && enabled;
    if (nativeAutoApTransaction.BindAndChoose(identity, true, focused == modal, verified)
        != BeiDouBridge::NativeAutoApTransaction::Decision::Confirm)
        return;
    reinterpret_cast<NativeStatButton>(handler)(reinterpret_cast<void*>(modal), controlId);
}

void __fastcall UpdateHook(ClientApplication* app, void*, int now) {
    using Clock = BeiDouBridge::NativeHostProfile::Clock;
    const auto start = Clock::now();
    const auto before = characterUpdates;
    originalUpdate(app, now);
    const auto updated = Clock::now();
    if (nativeAutoApActive) {
        DriveAutoApModal();
        return;
    }
    Tick();
    BeiDouBridge::NativeChatReply::Tick();
    BeiDouBridge::NativeChatQueue::Tick();
    BeiDouBridge::hostProfile.Complete(sequence, characterUpdates - before, start, updated, Clock::now());
}
}

namespace {
bool PacketSceneMatches() {
    // World packets between two host updates must not leak into the previous
    // scene. Read only identity here; the ordinary handler still owns the packet.
    std::uint32_t field = 0, user = 0, context = 0, stats = 0, map = 0, actor = 0;
    return ReadAt(0x00BEDED4, field) && field == currentNative.field && ReadAt(0x00BEBF98, user)
           && user == currentNative.user && ReadAt(0x00BE7918, context) && context != 0
           && ReadAt(context + 0x20B8, stats) && stats == currentNative.stats && ReadAt(stats, actor)
           && actor == previousState.character.id && SecureValue(field + 0x138, map) && map == previousState.mapId;
}
} // namespace

void BeiDouBridge::NativePartyEvents::OnPacket(const unsigned char* data, std::size_t size) {
    partyEvents.Observe(data, size, PacketSceneMatches);
}

void BeiDouBridge::NativeLocalAttacks::Observe(const unsigned char* data, std::size_t size) {
    if (localAttacks.Ready() && PacketSceneMatches())
        localAttacks.Record(Parse(data, size), UnixMilliseconds(), previousState.x, previousState.y);
}

void BeiDouBridge::NativeRemoteAttacks::OnPacket(const unsigned char* data, std::size_t size) {
    if (size < 2 || data[1] != 0 || data[0] < 0xBA || data[0] > 0xBC || !remoteAttacks.Ready() || !PacketSceneMatches())
        return;
    auto attack = Parse(data, size);
    if (attack.character != previousState.character.id) remoteAttacks.Record(std::move(attack), UnixMilliseconds());
}

MapleControl::Observation BeiDouBridge::NativeRemoteAttacks::Observe(std::uint64_t after) {
    using MapleControl::Value;
    if (!ReceiveHookInstalled()) return {"unsupported", {}, "remote_attack_receive_hook_unavailable"};
    if (!remoteAttacks.Ready()) return {"unavailable", {}, "remote_attack_scene_unavailable"};
    if (after > remoteAttacks.Last()) return {"unavailable", {}, "remote_attack_cursor_ahead"};
    auto events = Value::Array();
    for (const auto& row : remoteAttacks.Entries()) {
        if (row.sequence <= after) continue;
        const auto& attack = row.attack;
        const char* kind = attack.kind == Kind::Melee ? "melee" : attack.kind == Kind::Ranged ? "ranged" : "magic";
        auto event = Value::Object({{"seq", row.sequence},
                                    {"observed_at_ms", row.observedAtMs},
                                    {"map_id", previousState.mapId},
                                    {"scene_generation", previousState.sceneGeneration},
                                    {"opcode", static_cast<std::uint16_t>(attack.kind)},
                                    {"character_id", attack.character != 0 ? Value(attack.character) : Value{}},
                                    {"kind", kind},
                                    {"parsed", attack.parsed}});
        if (attack.parsed) {
            event["skill_id"] = attack.skill;
            event["skill_level"] = attack.level;
            event["display"] = attack.display;
            event["direction"] = attack.direction;
            event["stance"] = attack.stance;
            event["speed"] = attack.speed;
            event["projectile_id"] = attack.projectile;
            event["charge_raw"] = attack.hasCharge ? Value(attack.charge) : Value{};
            auto targets = Value::Array();
            for (const auto& target : attack.targets) {
                auto hits = Value::Array();
                for (const auto hit : target.hits) hits.Add(hit);
                targets.Add(Value::Object({{"object_id", target.object}, {"hits_raw", std::move(hits)}}));
            }
            event["targets"] = std::move(targets);
        }
        events.Add(std::move(event));
    }
    return {"ok",
            Value::Object({{"source", "beidou_v17_remote_attack_broadcast"},
                           {"map_id", previousState.mapId},
                           {"first_seq", remoteAttacks.First()},
                           {"last_seq", remoteAttacks.Last()},
                           {"events", std::move(events)}}),
            {}};
}

void BeiDouBridge::NativeCombatRewards::Record(std::uint64_t experience) {
    if (!combatRewards.ready || !PacketSceneMatches()) return;
    const auto sequence = combatRewards.sequence++;
    combatRewards.rewards[sequence % combatRewards.rewards.size()] = {GetTickCount64(), experience, sequence + 1};
    combatRewards.total += experience;
}

bool AgentBridge::Install() {
    std::array<char, MAX_PATH> path{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_BRIDGE_DIR", path.data(), static_cast<DWORD>(path.size()));
    if (length == 0) return true;
    if (length >= path.size()) return false;
    directory.assign(path.data(), length);
    std::array<char, MAX_PATH> data{};
    const DWORD dataLength = GetEnvironmentVariableA("MAPLE_DATA_ROOT", data.data(), static_cast<DWORD>(data.size()));
    if (dataLength > 0 && dataLength < data.size()) sceneDataRoot.assign(data.data(), dataLength);
    const DWORD observerLength =
        GetEnvironmentVariableA("MAPLE_OBSERVER_PACKAGE_ROOT", path.data(), static_cast<DWORD>(path.size()));
    if (observerLength > 0 && observerLength < path.size())
        residentMapHeat.packageRoot.assign(path.data(), observerLength);
    if (!CreateDirectoryA(directory.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    std::array<char, 128> run{};
    const DWORD runLength = GetEnvironmentVariableA("RUN_ID", run.data(), static_cast<DWORD>(run.size()));
    if (runLength < run.size()) runId.assign(run.data(), runLength);
    eventTransport.reset(new MapleControl::EventTransport(directory, runId));
    FILETIME created{}, exited{}, kernel{}, user{};
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) return false;
    std::ostringstream identity;
    identity << GetCurrentProcessId() << '-' << std::hex << created.dwHighDateTime << '-' << created.dwLowDateTime;
    instanceId = identity.str();
    if (!Memory::SetHook(true, reinterpret_cast<void**>(&originalKeyPressed), KeyPressedHook)) return false;
    if (!Memory::SetHook(true, reinterpret_cast<void**>(&originalUpdate), UpdateHook)) {
        Memory::SetHook(false, reinterpret_cast<void**>(&originalKeyPressed), KeyPressedHook);
        return false;
    }
    constexpr std::array<unsigned char, 12> mobHpEntry{0x55, 0x8B, 0xEC, 0x56, 0x8B, 0xF1,
                                                       0x8B, 0x4D, 0x08, 0xE8, 0xAC, 0x8F};
    std::array<unsigned char, mobHpEntry.size()> actual{};
    if (!ReadAt(reinterpret_cast<std::uintptr_t>(originalMobHpUpdate), actual) || actual != mobHpEntry
        || !Memory::SetHook(true, reinterpret_cast<void**>(&originalMobHpUpdate), MobHpUpdateHook))
        std::cerr << "Mob HP observation unavailable: V17 decoder hook not installed" << std::endl;
    return true;
}

namespace {
bool InvokeNativeSkill(std::uint32_t skillId, int& result, std::string& error) {
    if (!currentState->mapKnown || !currentState->characterKnown || !currentState->positionKnown
        || currentState->character.values[6] == 0) {
        error = "state_unavailable_or_dead";
        return false;
    }
    std::uint32_t player = 0;
    if (!ReadAt(0x00BEBF98, player) || player != currentNative.user) {
        error = "character_changed";
        return false;
    }
    result = activeSkill(reinterpret_cast<ClientPlayer*>(player), static_cast<int>(skillId), 0, nullptr);
    return true;
}

bool NativeLogs(const std::string& scriptId, const std::vector<std::string>& lines) {
    std::ostringstream records;
    for (const auto& line : lines)
        records << "{\"script_id\":" << Quote(scriptId) << ",\"at_ms\":" << GetTickCount64()
                << ",\"text\":" << Quote(line) << "}\n";
    const std::string bytes = records.str();
    const HANDLE file =
        CreateFileA((directory + "\\script-events.jsonl").c_str(), FILE_APPEND_DATA,
                    FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return false;
    }
    DWORD written = 0;
    const bool complete =
        WriteFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &written, nullptr) && written == bytes.size();
    CloseHandle(file);
    return complete;
}
}

void AgentBridge::CharacterUpdated(std::uintptr_t player) {
    using Clock = BeiDouBridge::NativeHostProfile::Clock;
    const auto start = Clock::now();
    std::uint32_t current = 0;
    if (ReadAt(0x00BEBF98, current) && current == player) {
        updatedCharacter = current;
        ++characterUpdates;
        // One whole physics record per real character update. Repeated host
        // frames and CLI character reads reuse it with this update identity.
        NativeMotion::RecordLocalPhysics(current, characterUpdates);
    }
    BeiDouBridge::hostProfile.physicsTime += Clock::now() - start;
}

void AgentBridge::AddMobHealth(std::uint32_t address, MapleControl::Monster& monster) {
    const auto hp = mobHp.Find(address, monster.objectId);
    monster.hpPercent = hp.percent;
    monster.hpSequence = hp.sequence;
}

std::uint32_t AgentBridge::CurrentMapId() {
    return currentState != nullptr && currentState->mapKnown ? currentState->mapId : 0;
}

AgentBridge::CharacterStats AgentBridge::CurrentCharacterStats() {
    CharacterStats stats;
    if (currentState == nullptr || !currentState->characterKnown) return stats;
    const auto& character = currentState->character;
    // values order: level, job, str, dex, int, luk, hp, max_hp, mp, max_mp, ap, sp, exp
    stats.level = character.values[0];
    stats.hp = character.values[6];
    stats.maxHp = character.values[7];
    stats.mp = character.values[8];
    stats.maxMp = character.values[9];
    stats.experience = character.values[12];
    stats.skillPoints = character.values[11];
    stats.known = character.known[0] && character.known[6] && character.known[7] && character.known[12];
    return stats;
}
