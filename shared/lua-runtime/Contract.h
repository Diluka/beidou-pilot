// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"

#include <array>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace MapleControl {

// Native player inputs owned by the tick engine. Movement is a held-input
// direction; action intents are held except for one-shot transactions.
enum class ActionKind {
    Jump,
    Attack,
    UseItem,
    ReturnScroll,
    Pickup,
    Stop,
    Revive,
    AutoAp,
    SkillUp,
    Equip,
    SetPetPotion,
    ShopTrade,
    DropItem,
    NpcTalk,
    NpcReply
};

struct AttackProfile {
    bool known = false;
    std::uint32_t weaponId = 0;
    std::string family;
    std::uint32_t actionSet = 0;
    std::uint32_t moveAction = 0;
    // Immutable, shared by snapshots of the same afterimage family.
    std::shared_ptr<const Value> actions{};
    bool actionsPending = false;

    Value Document() const {
        auto document = Value::Object(
            {{"weapon_id", weaponId}, {"family", family}, {"action_set", actionSet}, {"move_action", moveAction}});
        if (actions) document["actions"] = *actions;
        if (actionsPending) document["actions_pending"] = true;
        return document;
    }

    void AddTo(Value& character) const {
        if (known) character["attack_profile"] = Document();
    }
};

struct Character : MovableObject {
    std::uint32_t id = 0;
    std::string name;
    // level, job, str, dex, int, luk, hp, max_hp, mp, max_mp, ap, sp, exp
    std::array<std::uint32_t, 13> values{};
    std::array<bool, 13> known{};
    MovementReference movement;
    // Same-step native physics end state, independent of the display x/y in the
    // shared MovableObject snapshot and of the interval-mean MotionVector.
    PhysicsPose physics;
    // Whether ordinary magic attacks originate from the caster. The native GUI
    // adapter leaves this unknown unless the verified V17 redirect field is readable.
    Fact magicOriginIsCaster = Fact::Unknown;
    // Current exact V17 weapon/action tuple. Unsupported or unverified tuples
    // stay absent instead of being generalized from weapon categories.
    AttackProfile attackProfile;
};

struct MonsterTemplateFacts {
    // Animation capability, not the current airborne pose.
    Fact canFly = Fact::Unknown;
    Fact undead = Fact::Unknown;

    struct Error {
        const char* code = nullptr; // Static error code; never a filesystem path or parser message.
        std::uint32_t templateId = 0;
    } error;

    void AddTo(Value& document) const {
        if (canFly != Fact::Unknown) document["can_fly"] = canFly == Fact::True;
        if (undead != Fact::Unknown) document["undead"] = undead == Fact::True;
        if (error.code)
            document["template_error"] = Value::Object({{"code", error.code}, {"template_id", error.templateId}});
    }
};

struct Monster : MovableObject {
    std::uint32_t objectId = 0;
    std::uint32_t templateId = 0;
    bool templateKnown = false;
    std::string name;
    bool active = false;
    // Local controller ownership of this monster. The GUI bridge keeps it
    // report it; the original client observation leaves it unknown.
    Fact controlled = Fact::Unknown;
    MonsterTemplateFacts templateFacts;
    int hpPercent = 0;
    std::uint64_t hpSequence = 0; // Zero means no server HP observation for this native object.
    bool attackRectKnown = false;
    // Absolute map coordinates from the same V17 body rectangle used by the
    // original client's target selector.
    std::array<std::int32_t, 4> attackRect{};

    void AddAttackRect(Value& document) const {
        if (!attackRectKnown) return;
        document["attack_rect"] = Value::Object(
            {{"left", attackRect[0]}, {"top", attackRect[1]}, {"right", attackRect[2]}, {"bottom", attackRect[3]}});
    }

    void AddHpFacts(Value& document) const {
        if (hpSequence == 0) return;
        document["hp_percent"] = hpPercent;
        document["hp_sequence"] = hpSequence;
        document["hp_source"] = "server_mob_hp";
    }
};

struct Item {
    int inventoryType = 0;
    int slot = 0;
    std::uint32_t itemId = 0;
    int quantity = 0;
    bool quantityKnown = false;
    std::uintptr_t stackObject = 0; // GUI-local identity comparison only; never project this address.
};

struct Drop : MovableObject {
    std::uint32_t objectId = 0;
    std::uint32_t itemId = 0;
    bool itemKnown = false;
    std::uint32_t money = 0;
    bool moneyKnown = false;
    Fact landed = Fact::Unknown;
};

// Another character this client already knows in the current scene. The
// reference is opaque per backend and only meaningful within one scene
// generation; fields the backend cannot expose stay unknown.
struct OtherPlayer : MovableObject {
    std::string reference;
    std::uint32_t characterId = 0;
    bool characterIdKnown = false;
    std::string name;
    std::uint16_t level = 0;
    bool levelKnown = false;
    bool facingKnown = false;
    bool facingLeft = false;
};

struct Npc : MovableObject {
    std::uint32_t objectId = 0;
    std::uint32_t templateId = 0;
    std::string name;
};

// Visual projectiles may have no server object ID; do not invent a stable one.
struct Projectile : MovableObject {};

struct State {
    std::string instanceId;
    std::uint64_t sequence = 0;
    std::uint64_t observedAtMs = 0; // Unix milliseconds, supplied by the host.
    std::uint64_t sceneGeneration = 0;
    bool inGame = false;
    bool transientScene = false; // A host may distinguish loading from leaving the game.
    bool ready = false;
    bool mapKnown = false;
    std::uint32_t mapId = 0;
    bool characterKnown = false;
    Character character;
    // Snapshot projection of the local player's current native position.
    bool positionKnown = false;
    double x = 0;
    double y = 0;
    bool facingKnown = false;
    bool facingLeft = false;
    bool characterUpdatesKnown = false;
    std::uint64_t characterUpdates = 0;
    bool monstersKnown = false;
    std::vector<Monster> monsters;
    bool inventoryKnown = false;
    std::vector<Item> inventory;
    bool dropsKnown = false;
    std::vector<Drop> drops;
    // Completeness of each local client list, not server map coverage.
    Fact monstersComplete = Fact::Unknown;
    Fact dropsComplete = Fact::Unknown;
    bool playersKnown = false;
    std::vector<OtherPlayer> players;
    bool npcsKnown = false;
    std::vector<Npc> npcs;
    bool projectilesKnown = false;
    std::vector<Projectile> projectiles;
    // Only native supported flying objects are covered, not every game hazard.
    Fact projectilesComplete = Fact::Unknown;
    // True only when the backend can account for every player packet in this scene.
    Fact playersComplete = Fact::Unknown;
    Fact settled = Fact::Unknown;
    Fact onGround = Fact::Unknown;
    Fact attacking = Fact::Unknown;
    // Native character action lock; independent of physical rest or held input.
    Fact actionIdle = Fact::Unknown;
    // Character-side drop gate only, not item eligibility or a transaction receipt.
    Fact dropGateOpen = Fact::Unknown;
    Fact dead = Fact::Unknown;
    Fact reviveRequestable = Fact::Unknown;

    bool LeftGame() const { return !inGame && !transientScene; }
};

enum class ActionSlot { Attack, Jump, Item, Pickup, Transaction, Count };

struct ShopTradeRequest {
    std::string windowRef;
    std::string subjectFingerprint;
    std::string dominatorFingerprint;
    std::uint32_t npc = 0;
    std::uint32_t target = 0; // Zero-based buy index or positive inventory slot.
    std::uint32_t count = 0;
    std::uint32_t price = 0; // Buy unit price or sell proceeds limit.
    std::uint32_t buyTab = 0;
    std::int32_t dominatorSlot = 0;
    bool selling = false;
    bool incompatible = false;
    bool ammoGroup = false; // Whole rechargeable slot; shop quote is for the entire group.

    // The game reads the sold quantity as a signed short. Quivers and rechargeable
    // groups can exceed the ordinary 1000-item transaction limit and cannot be split here.
    static std::uint32_t CountLimit(std::uint32_t item, bool selling) {
        const auto group = item / 10000;
        return selling && (group == 206 || group == 207 || group == 233) ? INT16_MAX : 1000;
    }

    bool operator==(const ShopTradeRequest& other) const {
        return windowRef == other.windowRef && npc == other.npc && selling == other.selling && target == other.target
               && count == other.count && price == other.price && buyTab == other.buyTab
               && subjectFingerprint == other.subjectFingerprint && dominatorSlot == other.dominatorSlot
               && dominatorFingerprint == other.dominatorFingerprint && incompatible == other.incompatible
               && ammoGroup == other.ammoGroup;
    }
};

enum class NpcReply { Next, Yes, Close };

constexpr std::uint32_t BlueBalloonNpc = 2040043;
constexpr std::uint32_t BossBalloonNpc = 2040044;

// Only the old-style sign and main rooms. In particular, the same sergeant
// offers a destructive Yes/No exit everywhere except the return map.
struct LudiNpc {
    std::uint32_t map;
    bool ok, next;
};

constexpr LudiNpc LudiNpcRule(std::int64_t id) {
    switch (id) {
    case 2040034:
        return {221024500, true, false}; // Successful registration warps without a page.
    case 2040035:
        return {922011100, false, true};
    case 2040036:
        return {922010100, true, true};
    case 2040037:
        return {922010200, true, true};
    case 2040038:
        return {922010300, true, true};
    case 2040039:
        return {922010400, true, true};
    case 2040040:
        return {922010500, true, true};
    case 2040042:
        return {922010700, true, true};
    case BlueBalloonNpc:
        return {922010800, true, true};
    case BossBalloonNpc:
        return {922010900, true, true};
    case 2040047:
        return {922010000, false, true};
    default:
        return {};
    }
}

// Bind End to the focused window and its actual controls. Text, calibration labels and
// the number of other dialogs say nothing about where a cancellation will land.
inline std::string NpcClosePage(Value& dialog) {
    auto choices = Value::Array(), buttons = Value::Array();
    for (auto choice : dialog["choices"].Elements())
        choices.Add(Value::Array({choice["link_id"], choice["game_rect"]}));
    for (auto button : dialog["buttons"].Elements())
        buttons.Add(Value::Array(
            {button["control_id"], button["game_x"], button["game_y"], button["width"], button["height"]}));
    return Value::Array({dialog["dialog_open"], dialog["dialog_address"], dialog["npc_id"], dialog["dialog_type"],
                         dialog["focused_talk_dialog_open"], dialog["focused_window"]["address"],
                         dialog["focused_window"]["type_name"], dialog["game_rect"], choices, buttons})
        .Dump();
}

struct Action {
    ActionKind kind = ActionKind::Stop;
    std::uint32_t itemId = 0;
    // Attack: zero holds the ordinary attack input, otherwise casts one skill.
    // SkillUp: identifies the single skill point request.
    std::uint32_t skillId = 0;
    std::string sessionId;
    // Runtime-bound pre-operation identity for one-shot AutoAp.
    std::string autoApInstanceId;
    std::uint32_t autoApCharacterId = 0;
    std::uint64_t autoApSceneGeneration = 0;
    // Opaque equipment identity from the inventory observation. Equip is a
    // one-shot request; the destination is the exact negative body slot.
    std::string equipmentReference;
    std::int32_t equipmentDestination = 0;
    // Compare-and-set a pet auto-potion column. Zero is an explicitly empty previous value.
    bool potionMp = false;
    std::uint32_t previousPotion = 0;
    ShopTradeRequest shop;
    std::string dropReference;
    std::uint32_t dropCount = 0;
    std::uint32_t npcId = 0;
    NpcReply npcReply = NpcReply::Next;
    std::string npcClosePage;
};

struct SkillResult {
    bool dispatched = false;
    int nativeResult = 0;
    std::string reason;
    bool nativeResultKnown = true;
};

struct ActionResult {
    bool dispatched = false;
    bool controlReleased = false;
    Fact settled = Fact::Unknown;
    std::string effect = "unknown";
    std::string reason;
    bool skillRequested = false;
    SkillResult skill;
    std::string sessionId;
    std::uint32_t shopQuote = 0;
};

// Each host supplies only native execution and its current state. The tick
// scheduler, state projection and public semantic API are compiled once per host.
class Adapter {
public:
    virtual ~Adapter() = default;
    virtual const State& Observe() const = 0;

    virtual Observation ObserveDomain(const std::string&) const {
        return {"unsupported", {}, "unsupported_observation_domain"};
    }

    virtual bool Supports(ActionKind kind) const = 0;

    virtual bool SupportsSkill() const { return false; }

    virtual ActionResult Result() const = 0;
    virtual bool Logs(const std::string& scriptId, const std::vector<std::string>& lines) = 0;
};

}
