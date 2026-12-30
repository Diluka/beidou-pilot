// SPDX-License-Identifier: AGPL-3.0-or-later
#include "stdafx.h"
#include "AgentBridge.h"
#include "NativeObservation.h"
#include "NativeEquipment.h"
#include "NativeMotion.h"
#include "LoginPageObservation.h"
#include "PetLoadout.h"
#include "../../shared/img/ImgResources.h"

#include <algorithm>
#include <array>
#include <cstring>
#include <filesystem>
#include <iomanip>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <utility>
#include <vector>

namespace NativeObservation {
namespace {
using Address = std::uint32_t;

// BeiDou Client V17 user pool layout. Addresses are absolute in this
// non-ASLR client and stay next to the other fixed observation addresses.
constexpr Address kUserPoolGlobal = 0x00BEBFA8;
constexpr Address kUserPoolVtable = 0x00B3D778;
constexpr Address kUserMapVtable = 0x00B3D7A0;
constexpr Address kUserNodeVtable = 0x00B3D7A8;
constexpr Address kUserWrapperVtable = 0x00B3D7A4;
constexpr Address kRemoteUserVtable = 0x00B3D898;
constexpr Address kRemoteUserVtable2 = 0x00B3D874;
constexpr Address kLocalUserVtable = 0x00B3D20C;
constexpr Address kLocalUserVtable2 = 0x00B3D1E8;
constexpr Address kPoolLocalUser = 0x08;
constexpr Address kPoolUserMap = 0x0C;
constexpr Address kPoolMapBuckets = 0x10;
constexpr Address kPoolMapBucketCount = 0x14;
constexpr Address kPoolMapCount = 0x18;
constexpr Address kNodeNext = 0x04;
constexpr Address kNodeKey = 0x08;
constexpr Address kNodeWrapper = 0x10;
constexpr Address kWrapperUser = 0x10;
constexpr Address kUserCid = 0x11A8;
constexpr Address kUserName = 0x11AC;
constexpr Address kUserLevel = 0x2AE0;
constexpr Address kUserPosX = 0x116C;
constexpr Address kUserPosY = 0x1170;
constexpr Address kUserFlags = 0x570;

std::string Hex(Address address) {
    std::ostringstream output;
    output << "0x" << std::hex << address;
    return output.str();
}

std::string FixedName(Address record) {
    const auto bytes = Bytes(record + 4, 13);
    std::string name;
    for (const auto byte : bytes) {
        if (byte == 0) break;
        name.push_back(static_cast<char>(byte));
    }
    return Utf8(name);
}

Value TemplateName(Address field) {
    try {
        const auto pointer = Read<Address>(field);
        if (pointer == 0) return {};
        const auto length = Read<std::uint32_t>(pointer - 4);
        if (length == 0 || length > 512) return {};
        const auto bytes = Bytes(pointer, length + 1);
        if (bytes.back() != 0) return {};
        return Utf8(std::string(bytes.begin(), bytes.end() - 1));
    }
    catch (const ReadError&) {
        return {};
    }
}

std::string PlayerName(Address field) {
    const auto pointer = Read<Address>(field);
    if (pointer == 0) return {};
    const auto length = Read<std::uint32_t>(pointer - 4);
    if (length == 0) return {};
    if (length > 64) throw ReadError("A player name exceeds the observation boundary.");
    const auto bytes = Bytes(pointer, length);
    return Utf8(std::string(bytes.begin(), bytes.end()));
}

Value Rect(std::int32_t left, std::int32_t top, std::int32_t right, std::int32_t bottom) {
    return Value::Object({{"left", left}, {"top", top}, {"right", right}, {"bottom", bottom}});
}

Value Monsters() {
    const auto pool = Read<Address>(0x00BEBFA4);
    if (pool == 0 || Read<Address>(pool) != 0x00AF8378)
        throw ReadError("The current monster pool does not match the V17 layout.");
    const auto membership = Read<std::array<Address, 3>>(pool + 0x24);
    const auto count = membership[0];
    if (count > 512) throw ReadError("The active monster count exceeds the observation limit.");
    auto output = Value::Array();
    auto position = membership[1];
    std::set<Address> visited;
    std::uint32_t observed = 0;
    while (position != 0 && observed < count) {
        if (!visited.insert(position).second) throw ReadError("The monster list changed or contains a cycle.");
        const auto monster = Read<Address>(position + 4);
        const auto tables = Read<std::array<Address, 3>>(monster);
        if (tables != std::array<Address, 3>{0x00AF8270, 0x00AF824C, 0x00AF8248})
            throw ReadError("A monster object does not match the V17 layout.");
        const auto coordinates = Read<std::array<std::int32_t, 2>>(monster + 0x510);
        const auto definition = Read<Address>(monster + 0x188);
        MapleControl::Monster observedMonster;
        observedMonster.SetPosition(coordinates[0], coordinates[1]);
        observedMonster.velocity = NativeMotion::CaptureVelocity(NativeMotion::EntityKind::Mob, monster);
        observedMonster.objectId = SecureInt(monster + 0x17C);
        AgentBridge::AddMobHealth(monster, observedMonster);
        auto document = observedMonster.MotionDocument();
        document["address"] = Hex(monster);
        document["object_id"] = observedMonster.objectId;
        observedMonster.AddHpFacts(document);
        document["template_id"] = definition != 0 ? Value(SecureInt(definition + 0x0C)) : Value();
        document["name"] = definition != 0 ? TemplateName(definition + 0x30) : Value();
        document["active"] = SecureInt(monster + 0x124) != 0;
        // The original client's monster controller ownership is not exposed by this
        // verified read-only layout; keep it unknown rather than inferring it.
        document["controlled"] = Value{};
        output.Add(std::move(document));
        const auto node = Read<Address>(position - 12);
        position = node != 0 ? node + 16 : 0;
        ++observed;
    }
    if (position != 0 || observed != count || Read<Address>(0x00BEBFA4) != pool ||
        Read<std::array<Address, 3>>(pool + 0x24) != membership)
        throw ReadError("The monster pool changed while being observed.");
    return output;
}

Value Drops() {
    const auto pool = Read<Address>(0x00BED6AC);
    if (pool == 0 || Read<Address>(pool) != 0x00AF3700)
        throw ReadError("The current drop pool does not match the V17 layout.");
    const auto membership = Read<std::array<Address, 3>>(pool + 0x28);
    const auto count = membership[0];
    if (count > 512) throw ReadError("The drop count exceeds the observation limit.");
    auto output = Value::Array();
    auto position = membership[1];
    std::set<Address> visited;
    std::uint32_t observed = 0;
    while (position != 0 && observed < count) {
        if (!visited.insert(position).second) throw ReadError("The drop list changed or contains a cycle.");
        const auto drop = Read<Address>(position + 4);
        const bool money = Read<std::uint32_t>(drop + 0x30) != 0;
        const auto value = Read<std::uint32_t>(drop + 0x34);
        MapleControl::MovableObject motion;
        motion.SetPosition(static_cast<std::int32_t>(SecureValue(drop + 0x74)),
                           static_cast<std::int32_t>(SecureValue(drop + 0x68)));
        motion.positionSource = MapleControl::MovableObject::PositionSource::NativeDropDestination;
        // These are native destination anchors, not the animated display point.
        // No same-reference-point velocity has been proved for this object kind.
        auto document = motion.MotionDocument();
        document["address"] = Hex(drop);
        document["object_id"] = Read<std::uint32_t>(drop + 0x20);
        document["item_id"] = money ? Value() : Value(value);
        document["money"] = money ? Value(value) : Value();
        document["landed"] = Read<std::uint32_t>(drop + 0x48) == 3;
        output.Add(std::move(document));
        const auto node = Read<Address>(position - 12);
        position = node != 0 ? node + 16 : 0;
        ++observed;
    }
    if (position != 0 || observed != count || Read<Address>(0x00BED6AC) != pool ||
        Read<std::array<Address, 3>>(pool + 0x28) != membership)
        throw ReadError("The drop pool changed while being observed.");
    return output;
}

struct NpcRecord {
    Address address;
    MapleControl::Npc value;
};

// One membership algorithm for both the scene document and the typed tick State.
std::vector<NpcRecord> NpcRecords() {
    const auto pool = Read<Address>(0x00BED780);
    if (pool == 0 || Read<Address>(pool) != 0x00AFC9F8)
        throw ReadError("The current NPC pool does not match the V17 layout.");
    const auto membership = Read<std::array<Address, 3>>(pool + 0x24);
    const auto count = membership[0];
    if (count > 512) throw ReadError("The NPC count exceeds the observation limit.");
    std::vector<NpcRecord> output;
    auto node = membership[1];
    std::set<Address> visited;
    std::uint32_t observed = 0;
    while (node != 0 && observed < count) {
        if (!visited.insert(node).second) throw ReadError("The NPC list changed or contains a cycle.");
        const auto npc = Read<Address>(node + 0x10);
        const auto tables = Read<std::array<Address, 3>>(npc);
        if (tables != std::array<Address, 3>{0x00AFC9D8, 0x00AFC9B4, 0x00AFC9B0})
            throw ReadError("An NPC object does not match the V17 layout.");
        const auto definition = Read<Address>(npc + 0xA8);
        const auto coordinates = Read<std::array<std::int32_t, 2>>(npc + 0x150);
        NpcRecord record;
        record.address = npc;
        record.value.objectId = Read<std::uint32_t>(npc + 0xA4);
        record.value.templateId = Read<std::uint32_t>(definition);
        record.value.name = TemplateName(definition + 4).Text();
        record.value.SetPosition(coordinates[0], coordinates[1]);
        record.value.velocity = NativeMotion::CaptureVelocity(NativeMotion::EntityKind::Npc, npc);
        output.push_back(std::move(record));
        node = Read<Address>(node + 4);
        ++observed;
    }
    if (node != 0 || observed != count || Read<Address>(0x00BED780) != pool ||
        Read<std::array<Address, 3>>(pool + 0x24) != membership)
        throw ReadError("The NPC pool changed while being observed.");
    return output;
}

Value NpcDocuments() {
    auto output = Value::Array();
    for (const auto& record : NpcRecords()) {
        auto document = record.value.MotionDocument();
        document["address"] = Hex(record.address);
        document["object_id"] = record.value.objectId;
        document["template_id"] = record.value.templateId;
        document["name"] = record.value.name.empty() ? Value{} : Value(record.value.name);
        output.Add(std::move(document));
    }
    return output;
}

std::uint16_t StackQuantity(Address address) {
    const auto data = Read<std::array<unsigned char, 8>>(address);
    std::uint32_t checksum = 0xBAADF00D;
    for (unsigned int index = 0; index < 2; ++index) {
        const std::uint32_t mixed = data[index] ^ checksum;
        checksum = data[index + 2] + ((mixed >> 5) | (mixed << 27));
    }
    std::uint32_t expected = 0;
    std::memcpy(&expected, data.data() + 4, sizeof(expected));
    if (checksum != expected) throw ReadError("An inventory stack quantity failed its native checksum.");
    return static_cast<std::uint16_t>((data[0] ^ data[2]) | ((data[1] ^ data[3]) << 8));
}
}

Value Stage() {
    auto output = Value::Object({
        {"stage", "STARTING"}, {"stage_pointer", {}}, {"stage_vtable", {}},
        {"channel", {}}, {"world_id", {}}, {"character", {}},
        {"login", {}}, {"channel_panel", {}}, {"windows", {}}, {"unavailable", Value::Array()}
    });
    std::string stageName = "STARTING";
    try {
        const auto stage = Read<Address>(0x00BEDED4);
        if (stage != 0) {
            output["stage_pointer"] = Hex(stage);
            const auto table = Read<Address>(stage);
            output["stage_vtable"] = Hex(table);
            if (table == 0x00AF6B24) {
                const auto step = Read<std::uint32_t>(stage + 0x168);
                const auto transition = Read<std::uint32_t>(stage + 0x16C);
                const auto pending = Read<std::uint32_t>(stage + 0x170);
                const auto characters = Read<Address>(stage + 0x194);
                auto login = Value::Object({
                    {"step", step}, {"raw_step", step}, {"raw_transition", transition}, {"raw_request", pending},
                    {"request_pending", pending != 0}, {"transition_pending", transition != 0},
                    {"selected_index", Read<std::int32_t>(stage + 0x190)},
                    {"character_array", characters != 0 ? Value(Hex(characters)) : Value()},
                    {"character_slots", {}}, {"characters", Value::Array()},
                    {"characters_available", false}, {"character_errors", Value::Array()},
                    {"raw_world_selection", Value()}
                });
                if (step == 1 && transition == 0 && pending == 0) {
                    try {
                        const auto panel = Read<Address>(0x00BEDA5C);
                        bool activeKnown = false;
                        const auto active = WindowActive(panel, activeKnown);
                        std::uint32_t count = 0, index = 0;
                        if (activeKnown && active && RawWorldSelection(stage,
                            [](Address at) { return Read<std::uint32_t>(at); }, count, index)) {
                            bool stillKnown = false;
                            if (WindowActive(panel, stillKnown) && stillKnown && Read<Address>(0x00BEDA5C) == panel) {
                                auto selection = Value::Object({{"count", count},
                                    {"selected_index", index == UINT32_MAX ? -1 : static_cast<int>(index)},
                                    {"raw_world_id", Value()}});
                                try {
                                    std::uint16_t rawId = 0;
                                    if (RawWorldId(stage, [](Address at) { return Read<std::uint32_t>(at); },
                                        [](Address at) { return Read<std::uint16_t>(at); }, rawId)) {
                                        std::uint32_t afterCount = 0, afterIndex = 0;
                                        bool known = false;
                                        if (RawWorldSelection(stage, [](Address at) { return Read<std::uint32_t>(at); },
                                                afterCount, afterIndex) && afterCount == count && afterIndex == index &&
                                            WindowActive(panel, known) && known && Read<Address>(0x00BEDA5C) == panel)
                                            selection["raw_world_id"] = rawId;
                                    }
                                } catch (const ReadError&) {
                                    // Keep the selection even when the optional world-array read fails.
                                }
                                login["raw_world_selection"] = selection;
                            }
                        }
                    } catch (const ReadError&) {
                        // Preserve the rest of the stage snapshot on optional read failure.
                    }
                }
                stageName = step == 0 ? "LOGIN" : step == 1 ? "WORLD_SELECT" : step == 2 ? "CHARACTER_SELECT" : "UNKNOWN";
                if (step == 2 && transition == 0 && pending == 0) {
                    try {
                        const auto count = characters != 0 ? Read<std::uint32_t>(characters - 4) : 0;
                        login["character_slots"] = count;
                        if (count > 24) throw ReadError("The login character list exceeds the supported size.");
                        bool complete = true;
                        for (std::uint32_t index = 0; index < count; ++index) {
                            const Address entry = characters + index * 0x2AC;
                            const auto id = Read<std::uint32_t>(entry);
                            if (id == 0) continue;
                            try {
                                login["characters"].Add(Value::Object({{"index", index}, {"id", id}, {"name", FixedName(entry)}}));
                            }
                            catch (const ReadError& error) {
                                complete = false;
                                login["character_errors"].Add(Value::Object({{"index", index}, {"id", id}, {"error", error.what()}}));
                            }
                        }
                        login["characters_available"] = complete;
                        if (!complete) output["unavailable"].Add("A character name could not be decoded using CP936.");
                    }
                    catch (const ReadError& error) {
                        output["unavailable"].Add(std::string("Character list unavailable: ") + error.what());
                    }
                }
                output["login"] = login;
                if (step == 1) {
                    const auto panel = Read<Address>(0x00BEDA58);
                    if (panel != 0 && Read<Address>(panel) == 0x00AF7B4C) {
                        if (Read<std::uint32_t>(panel + 0xB8) != 0) stageName = "TRANSITION";
                        else {
                            stageName = "CHANNEL_SELECT";
                            const auto world = Read<Address>(panel + 0xE0);
                            const auto channels = world != 0 ? Read<Address>(world + 0x1C) : 0;
                            const auto count = channels != 0 ? Read<std::uint32_t>(channels - 4) : 0;
                            if (count > 20) throw ReadError("The channel list exceeds the supported size.");
                            const auto dimensions = Read<std::array<std::int32_t, 2>>(panel + 0x24);
                            const auto layer = Read<Address>(panel + 0x18);
                            const auto renderer = Read<Address>(0x00BF14EC);
                            bool viewportKnown = false;
                            bool originKnown = false;
                            std::array<std::int32_t, 4> viewport{};
                            std::int32_t originX = 0;
                            std::int32_t originY = 0;
                            if (renderer != 0 && Read<Address>(renderer) == 0x5042D154) {
                                viewport = Read<std::array<std::int32_t, 4>>(renderer + 0xF8);
                                const auto size = Read<std::array<std::int32_t, 2>>(renderer + 0x20);
                                const auto center = Read<std::array<std::int32_t, 2>>(renderer + 0xC4);
                                viewportKnown = viewport[2] - viewport[0] == size[0] &&
                                    viewport[3] - viewport[1] == size[1] &&
                                    viewport[0] == center[0] - size[0] / 2 && viewport[1] == center[1] - size[1] / 2;
                            }
                            if (viewportKnown && layer != 0 && Read<Address>(layer) == 0x5042E3F0) {
                                const auto rect = Read<std::array<std::int32_t, 4>>(layer + 0x54);
                                originKnown = rect[2] - rect[0] == dimensions[0] && rect[3] - rect[1] == dimensions[1];
                                originX = rect[0] - viewport[0];
                                originY = rect[1] - viewport[1];
                            }
                            auto buttons = Value::Array();
                            for (std::uint32_t index = 0; index < count; ++index) {
                                const auto left = 35 + 94 * static_cast<std::int32_t>(index % 4);
                                const auto top = 57 + 32 * static_cast<std::int32_t>(index / 4);
                                Value gameRect;
                                if (originKnown && left + 92 <= dimensions[0] && top + 30 <= dimensions[1])
                                    gameRect = Rect(originX + left, originY + top, originX + left + 92, originY + top + 30);
                                buttons.Add(Value::Object({{"index", index}, {"channel", index + 1},
                                    {"game_rect", gameRect}, {"root_rect", {}}}));
                            }
                            output["channel_panel"] = Value::Object({
                                {"selected_index", Read<std::int32_t>(panel + 0xDC)}, {"count", count},
                                {"camera_viewport", viewportKnown ? Rect(viewport[0], viewport[1], viewport[2], viewport[3]) : Value()},
                                {"game_origin", originKnown ? Value::Object({{"x", originX}, {"y", originY}}) : Value()},
                                {"channels", buttons},
                                {"layout_validation", "static-hit-test-0x6299E2-camera-projection-click-pending"}
                            });
                        }
                    }
                }
                if (transition != 0) stageName = "TRANSITION";
            }
            else {
                const auto user = Read<Address>(0x00BEBF98);
                stageName = "TRANSITION";
                if (user != 0 && Read<std::array<Address, 2>>(user) == std::array<Address, 2>{0x00B3D20C, 0x00B3D1E8})
                    stageName = "IN_GAME";
            }
            const auto context = Read<Address>(0x00BE7918);
            if (context != 0) {
                const auto world = Read<std::int32_t>(context + 0x2054);
                const auto channel = Read<std::int32_t>(context + 0x2058);
                output["world_id"] = world;
                if (channel >= 0 && channel < 20) output["channel"] = channel + 1;
                const auto stats = Read<Address>(context + 0x20B8);
                if (stageName == "IN_GAME" && stats != 0)
                    output["character"] = Value::Object({{"id", Read<std::uint32_t>(stats)}, {"name", FixedName(stats)}});
            }
            try {
                output["windows"] = StageWindows(table == 0x00AF6B24 ? stage : 0);
            } catch (const ReadError& error) {
                output["unavailable"].Add(std::string("Window observation unavailable: ") + error.what());
            }
            if (Read<Address>(0x00BEDED4) != stage) {
                stageName = "TRANSITION";
                output["windows"] = {};
                output["login"] = {};
                output["character"] = {};
                output["channel_panel"] = {};
                output["unavailable"].Add("The current stage changed during observation.");
            }
        }
        else output["unavailable"].Add("Window observation unavailable: current stage is not available.");
    }
    catch (const ReadError& error) {
        stageName = "UNKNOWN";
        output["unavailable"].Add(error.what());
    }
    output["stage"] = stageName;
    return output;
}

void Players(std::vector<MapleControl::OtherPlayer>& output) {
    output.clear();
    const auto pool = Read<Address>(kUserPoolGlobal);
    if (pool == 0 || Read<Address>(pool) != kUserPoolVtable)
        throw ReadError("The current user pool does not match the V17 layout.");
    Address ownCid = 0;
    const auto local = Read<Address>(pool + kPoolLocalUser);
    if (local != 0) {
        const auto tables = Read<std::array<Address, 2>>(local);
        if (tables[0] != kLocalUserVtable || tables[1] != kLocalUserVtable2)
            throw ReadError("The local user does not match the V17 layout.");
        ownCid = Read<std::uint32_t>(local + kUserCid);
    }
    if (Read<Address>(pool + kPoolUserMap) != kUserMapVtable)
        throw ReadError("The user map does not match the V17 layout.");
    const auto buckets = Read<Address>(pool + kPoolMapBuckets);
    const auto bucketCount = Read<std::uint32_t>(pool + kPoolMapBucketCount);
    const auto count = Read<std::uint32_t>(pool + kPoolMapCount);
    if (bucketCount > 4096 || count > 512 || (count != 0 && buckets == 0))
        throw ReadError("The user map exceeds the observation limit.");
    std::set<Address> visited;
    std::uint32_t observed = 0;
    for (std::uint32_t bucket = 0; bucket < bucketCount; ++bucket) {
        auto node = buckets != 0 ? Read<Address>(buckets + bucket * 4) : 0;
        while (node != 0) {
            if (!visited.insert(node).second) throw ReadError("The user map contains a cycle.");
            if (Read<Address>(node) != kUserNodeVtable)
                throw ReadError("A user map node does not match the V17 layout.");
            const auto next = Read<Address>(node + kNodeNext);
            const auto cid = Read<std::uint32_t>(node + kNodeKey);
            const auto wrapper = Read<Address>(node + kNodeWrapper);
            if (wrapper == 0) throw ReadError("A user map node has no wrapper.");
            if (Read<Address>(wrapper) != kUserWrapperVtable)
                throw ReadError("A user wrapper does not match the V17 layout.");
            const auto user = Read<Address>(wrapper + kWrapperUser);
            if (user == 0) throw ReadError("A user wrapper has no player object.");
            const auto tables = Read<std::array<Address, 2>>(user);
            if (tables[0] != kRemoteUserVtable || tables[1] != kRemoteUserVtable2)
                throw ReadError("A remote user does not match the V17 layout.");
            if (Read<std::uint32_t>(user + kUserCid) != cid)
                throw ReadError("A remote user identity does not match its map key.");
            if (cid != ownCid) {
                MapleControl::OtherPlayer player;
                player.reference = std::to_string(cid);
                player.characterId = cid;
                player.characterIdKnown = true;
                player.SetPosition(Read<std::int32_t>(user + kUserPosX), Read<std::int32_t>(user + kUserPosY));
                player.velocity = NativeMotion::CaptureVelocity(NativeMotion::EntityKind::RemoteUser, user);
                const auto flags = Read<std::uint32_t>(user + kUserFlags);
                player.facingKnown = true;
                player.facingLeft = (flags & 1) != 0;
                const auto level = Read<unsigned char>(user + kUserLevel);
                if (level != 0) {
                    player.level = level;
                    player.levelKnown = true;
                }
                try {
                    player.name = PlayerName(user + kUserName);
                } catch (const ReadError&) {
                    player.name.clear();
                }
                output.push_back(std::move(player));
            }
            node = next;
            if (++observed > count) throw ReadError("The user map contains more nodes than recorded.");
        }
    }
    if (observed != count) throw ReadError("The user map changed while being observed.");
    if (Read<Address>(kUserPoolGlobal) != pool || Read<Address>(pool + kPoolUserMap) != kUserMapVtable
        || Read<Address>(pool + kPoolMapBuckets) != buckets
        || Read<std::uint32_t>(pool + kPoolMapBucketCount) != bucketCount
        || Read<std::uint32_t>(pool + kPoolMapCount) != count)
        throw ReadError("The user map changed while being observed.");
    std::sort(output.begin(), output.end(), [](const MapleControl::OtherPlayer& left,
                                               const MapleControl::OtherPlayer& right) {
        return left.characterId < right.characterId;
    });
}

void Npcs(std::vector<MapleControl::Npc>& output) {
    output.clear();
    for (auto& record : NpcRecords()) output.push_back(std::move(record.value));
}

Value Scene() {
    const auto field = Read<Address>(0x00BEDED4);
    const auto user = Read<Address>(0x00BEBF98);
    if (field == 0 || user == 0 || Read<std::array<Address, 2>>(user) != std::array<Address, 2>{0x00B3D20C, 0x00B3D1E8})
        throw ReadError("The current game scene has no verified local character.");
    const auto coordinates = Read<std::array<std::int32_t, 2>>(user + 0x116C);
    const auto flags = Read<std::uint32_t>(user + 0x570);
    auto players = Value::Array();
    auto unavailable = Value::Array();
    bool playersComplete = true;
    try {
        std::vector<MapleControl::OtherPlayer> observed;
        Players(observed);
        for (const auto& player : observed) {
            auto document = player.MotionDocument();
            document["reference"] = player.reference;
            document["character_id"] = player.characterIdKnown ? Value(player.characterId) : Value();
            document["name"] = player.name.empty() ? Value() : Value(player.name);
            document["level"] = player.levelKnown ? Value(player.level) : Value();
            document["facing"] = player.facingKnown ? Value(player.facingLeft ? "Left" : "Right") : Value();
            players.Add(std::move(document));
        }
    } catch (const ReadError& error) {
        players = Value();
        playersComplete = false;
        unavailable.Add(std::string("Player list unavailable: ") + error.what());
    }
    MapleControl::MovableObject local;
    local.SetPosition(coordinates[0], coordinates[1]);
    local.velocity = NativeMotion::CaptureVelocity(NativeMotion::EntityKind::LocalUser, user);
    const auto mapId = SecureValue(field + 0x138);
    auto output = Value::Object({
        {"source", "client-native-api"}, {"readonly", true}, {"map_id", mapId},
        {"player", local.MotionDocument()}, {"npcs", NpcDocuments()},
        {"projectiles", Value{}}, {"projectiles_complete", Value{}},
        {"capabilities", Value::Object({{"projectiles", false}})},
        {"players", players}, {"players_complete", playersComplete},
        {"not_covered", Value::Array({"other_player_hp", "other_player_equipment", "other_player_party_relation",
                                       "monster_controlled"})},
        {"player_facing", flags & 1 ? "Left" : "Right"}, {"raw_flags", flags}, {"pending_dynamic", false},
        {"unavailable", std::move(unavailable)}
    });
    const auto collectList = [&output](const char* list, const char* complete, Value (*read)()) {
        try {
            output[list] = read();
            output[complete] = true;
        } catch (const ReadError& error) {
            output[list] = {};
            output[complete] = false;
            output["unavailable"].Add(std::string(list) + ": " + error.what());
        }
    };
    collectList("monsters", "monsters_complete", Monsters);
    collectList("drops", "drops_complete", Drops);
    if (Read<Address>(0x00BEDED4) != field || Read<Address>(0x00BEBF98) != user
        || SecureValue(field + 0x138) != mapId)
        throw ReadError("The current scene changed during observation.");
    return output;
}

struct EquipmentRequirements {
    bool known = false;
    bool attackSpeedKnown = false;
    std::int64_t level = 0, job = 0, strength = 0, dexterity = 0, intelligence = 0, luck = 0, pop = 0;
    std::int64_t attackSpeed = 0;
};

EquipmentRequirements StaticEquipmentRequirements(std::uint32_t identifier) {
    static std::string cachedRoot;
    static std::map<std::uint32_t, EquipmentRequirements> cache;
    const auto& dataRoot = EquipmentDataRoot();
    if (dataRoot != cachedRoot) {
        cachedRoot = dataRoot;
        cache.clear();
    }
    const auto found = cache.find(identifier);
    if (found != cache.end()) return found->second;
    EquipmentRequirements result;
    if (dataRoot.empty()) return cache.emplace(identifier, result).first->second;
    const auto character = std::filesystem::u8path(dataRoot) / "Character";
    std::error_code error;
    std::ostringstream filename;
    filename << std::setfill('0') << std::setw(8) << identifier << ".img";
    std::filesystem::path source;
    for (const auto& group : std::filesystem::directory_iterator(character, error)) {
        if (error) break;
        const auto candidate = group.path() / filename.str();
        if (group.is_directory() && std::filesystem::is_regular_file(candidate, error)) {
            source = candidate;
            break;
        }
        error.clear();
    }
    if (source.empty()) return cache.emplace(identifier, result).first->second;
    std::array<char, 4096> message{};
    BeidouImgDirectory* opened = nullptr;
    const auto native = source.u8string();
    if (!beidou_img_file_open(native.c_str(), &opened, message.data(), message.size()))
        return cache.emplace(identifier, result).first->second;
    const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(opened,
                                                                                          beidou_img_directory_close);
    BeidouImgNodeInfo root{};
    if (!beidou_img_directory_node(image.get(), 0, &root)) return cache.emplace(identifier, result).first->second;
    std::size_t infoIndex = 0;
    bool haveInfo = false;
    for (std::size_t index = root.children; index < root.children + root.child_count; ++index) {
        BeidouImgNodeInfo node{};
        if (!beidou_img_directory_node(image.get(), index, &node)) continue;
        std::size_t length = 0;
        const auto* name = beidou_img_directory_string(image.get(), node.name_string_id, &length);
        if (name != nullptr && std::string(name, length) == "info") {
            infoIndex = index;
            haveInfo = true;
            break;
        }
    }
    if (!haveInfo) return cache.emplace(identifier, result).first->second;
    BeidouImgNodeInfo info{};
    if (!beidou_img_directory_node(image.get(), infoIndex, &info))
        return cache.emplace(identifier, result).first->second;
    for (std::size_t index = info.children; index < info.children + info.child_count; ++index) {
        BeidouImgNodeInfo property{};
        if (!beidou_img_directory_node(image.get(), index, &property))
            return cache.emplace(identifier, result).first->second;
        std::size_t length = 0;
        const auto* name = beidou_img_directory_string(image.get(), property.name_string_id, &length);
        if (name == nullptr) return cache.emplace(identifier, result).first->second;
        const std::string key(name, length);
        std::int64_t* destination = nullptr;
        if (key == "reqLevel") destination = &result.level;
        else if (key == "reqJob") destination = &result.job;
        else if (key == "reqSTR") destination = &result.strength;
        else if (key == "reqDEX") destination = &result.dexterity;
        else if (key == "reqINT") destination = &result.intelligence;
        else if (key == "reqLUK") destination = &result.luck;
        else if (key == "reqPOP") destination = &result.pop;
        else if (key == "attackSpeed") {
            if (property.type != BEIDOU_IMG_NODE_INTEGER)
                return cache.emplace(identifier, result).first->second;
            result.attackSpeed = property.integer;
            result.attackSpeedKnown = true;
            continue;
        }
        if (destination == nullptr) continue;
        if (property.type != BEIDOU_IMG_NODE_INTEGER)
            return cache.emplace(identifier, result).first->second;
        *destination = property.integer;
    }
    result.known = true;
    return cache.emplace(identifier, result).first->second;
}

std::int64_t EquipmentJobMask(std::uint32_t identifier) {
    const auto requirements = StaticEquipmentRequirements(identifier);
    // Neither an incomplete IMG nor an unrestricted item proves a job mismatch.
    return requirements.known ? requirements.job : 0;
}

Value EquipmentBodySlots(std::uint32_t character, std::uint32_t identifier) {
    const auto gender = Read<unsigned char>(character + 0x11);
    if (gender > 1) throw ReadError("Equipment character gender is unavailable");
    // Original equip/drop paths (0x4f1a6f, 0x4f1b43) use this pure item/body/gender predicate.
    const auto accepts = reinterpret_cast<int(__cdecl*)(int, int, int)>(0x00460358);
    auto slots = Value::Array();
    for (int body = 1; body <= 51; ++body)
        if (accepts(identifier, body, gender)) slots.Add(-body);
    return slots;
}

Value EquipmentProperties(Address character, Address item, std::uint32_t identifier, std::uint32_t inventoryType,
                          std::int32_t slot) {
    if (identifier == 0 || identifier > 2147483647) throw ReadError("Equipment item identifier is unavailable");
    BeiDouBridge::NativeEquipment::Instance instance;
    if (!BeiDouBridge::NativeEquipment::Capture(
            item, identifier,
            [](std::uintptr_t address, void* output, std::size_t size) {
                Copy(address, output, size);
                return true;
            },
            instance))
        throw ReadError("Equipment instance checksum is unavailable");
    const auto fingerprint = BeiDouBridge::NativeEquipment::Fingerprint(instance);
    const auto slots = instance.Ordinary() ? EquipmentBodySlots(character, identifier) : Value::Array();
    const auto requirements = StaticEquipmentRequirements(identifier);
    auto requirementValue = Value::Object({{"level", requirements.level},
                                           {"job", requirements.job},
                                           {"strength", requirements.strength},
                                           {"dexterity", requirements.dexterity},
                                           {"intelligence", requirements.intelligence},
                                           {"luck", requirements.luck},
                                           {"pop", requirements.pop}});
    const auto reference = EquipmentReference(item, Read<std::uint32_t>(character), inventoryType, slot, fingerprint);
    return Value::Object({{"object_ref", reference.empty() ? Value() : Value(reference)},
                          {"ordinary", instance.Ordinary()},
                          {"body_slots", slots},
                          {"remaining_upgrade_slots", instance.remainingUpgradeSlots},
                          {"upgrade_count", instance.upgradeCount},
                          {"strength", instance.strength},
                          {"dexterity", instance.dexterity},
                          {"intelligence", instance.intelligence},
                          {"luck", instance.luck},
                          {"max_hp", instance.maxHp},
                          {"max_mp", instance.maxMp},
                          {"weapon_attack", instance.weaponAttack},
                          {"magic_attack", instance.magicAttack},
                          {"weapon_defense", instance.weaponDefense},
                          {"magic_defense", instance.magicDefense},
                          {"accuracy", instance.accuracy},
                          {"avoidability", instance.avoidability},
                          {"hands", instance.hands},
                          {"speed", instance.speed},
                          {"jump", instance.jump},
                          {"attack_speed", requirements.attackSpeedKnown ? Value(requirements.attackSpeed) : Value()},
                          {"expiration", std::to_string(instance.expiration)},
                          {"instance_fingerprint", fingerprint},
                          {"requirements_known", requirements.known},
                          {"requirements", requirements.known ? requirementValue : Value::Object()}});
}

Value Inventory() {
    auto output = Value::Object({
        {"source", "client-native-api"}, {"readonly", true}, {"items", Value::Array()},
        {"equipped", Value::Array()}, {"capacities", Value::Object()}, {"checksums_valid", true},
        {"unavailable", Value::Array()},
        {"not_covered", Value::Array({"item_names", "quest_status", "cash_equipped_slots_12_to_51",
                                     "cash_equipped_instance_stats"})}
    });
    const auto context = Read<Address>(0x00BE7918);
    const auto character = context != 0 ? Read<Address>(context + 0x20B8) : 0;
    if (character == 0) {
        output["checksums_valid"] = false;
        output["unavailable"].Add("The current character inventory is unavailable during a scene change.");
        return output;
    }
    for (int slot = -1; slot >= -51; --slot) {
        const Address pointer = character + 0xEB - slot * 8;
        const auto item = Read<Address>(pointer);
        if (item == 0) continue;
        try {
            if (Read<Address>(item) != 0x00AF310C) throw ReadError("An equipped item type is not covered by the V17 layout.");
            const auto identifier = SecureValue(item + 0x0C);
            if (Read<Address>(pointer) != item) throw ReadError("An equipped slot reference changed during observation.");
            auto entry = Value::Object({{"inventory_type", 1}, {"slot", slot}, {"item_id", identifier}, {"quantity", 1}});
            if (slot >= -19) entry["equipment"] = EquipmentProperties(character, item, identifier, 1, slot);
            if (Read<Address>(pointer) != item || Read<Address>(item) != 0x00AF310C
                || SecureValue(item + 0x0C) != identifier)
                throw ReadError("An equipped item changed during instance observation.");
            output["equipped"].Add(std::move(entry));
        }
        catch (const ReadError& error) {
            output["checksums_valid"] = false;
            output["unavailable"].Add(std::string("Equipped slot ") + std::to_string(slot) + ": " + error.what());
        }
    }
    for (int type = 1; type <= 5; ++type) {
        const auto array = Read<Address>(character + 0x447 + type * 4);
        if (array == 0) {
            output["unavailable"].Add(std::string("Inventory array unavailable: ") + std::to_string(type));
            continue;
        }
        const auto count = Read<std::uint32_t>(array - 4);
        if (count == 0 || count > 257) throw ReadError("An inventory slot array exceeds the supported size.");
        const auto slots = Bytes(array, count * 8);
        output["capacities"][std::to_string(type)] = count - 1;
        std::vector<Value> current;
        for (std::uint32_t slot = 1; slot < count; ++slot) {
            Address item = 0;
            std::memcpy(&item, slots.data() + slot * 8 + 4, sizeof(item));
            if (item == 0) continue;
            const auto table = Read<Address>(item);
            if (table != 0x00AF310C && table != 0x00AF318C && table != 0x00AF3204) {
                output["unavailable"].Add(std::string("Inventory item type not covered: ") + std::to_string(type) + "/" + std::to_string(slot));
                continue;
            }
            try {
                const auto identifier = SecureValue(item + 0x0C);
                Value quantity;
                if (table == 0x00AF310C) quantity = 1;
                else if (table == 0x00AF318C) quantity = StackQuantity(item + 0x28);
                auto entry = Value::Object({{"inventory_type", type}, {"slot", slot},
                    {"item_id", identifier}, {"quantity", quantity}});
                if (type == 1 && table == 0x00AF310C)
                    entry["equipment"] = EquipmentProperties(character, item, identifier, type, slot);
                if (table == 0x00AF318C) {
                    const auto ref = DropReference({type, static_cast<int>(slot), identifier,
                                                    static_cast<int>(quantity.Number()), true, item});
                    if (!ref.empty()) entry["drop_ref"] = ref;
                }
                if (Read<Address>(array + slot * 8 + 4) != item || Read<Address>(item) != table
                    || SecureValue(item + 0x0C) != identifier)
                    throw ReadError("An inventory item changed during instance observation.");
                current.push_back(std::move(entry));
            }
            catch (const ReadError& error) {
                output["checksums_valid"] = false;
                output["unavailable"].Add(std::string("Inventory slot ") + std::to_string(type) + "/" + std::to_string(slot) + ": " + error.what());
            }
        }
        if (Read<Address>(character + 0x447 + type * 4) != array || Bytes(array, count * 8) != slots)
            output["unavailable"].Add(std::string("Inventory array changed during observation: ") + std::to_string(type));
        else for (auto& item : current) output["items"].Add(std::move(item));
    }
    if (Read<Address>(context + 0x20B8) != character) {
        output["items"] = Value::Array();
        output["equipped"] = Value::Array();
        output["unavailable"].Add("The current character changed during inventory observation.");
    } else {
        output["cash_body"] = InventoryCashBody(context, character);
    }
    return output;
}
}
