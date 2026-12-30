// SPDX-License-Identifier: AGPL-3.0-or-later
#include "stdafx.h"
#include "NativeObservation.h"
#include "NativeDropAction.h"
#include "NativeEquipAction.h"
#include "NativePetFacts.h"
#include "PetLoadout.h"
#include "NativeRemoteAttacks.h"
#include "../../shared/lua-runtime/WorldMapImage.h"

#include <array>
#include <chrono>
#include <cstring>
#include <sstream>

namespace NativeObservation {
namespace {
std::string equipmentInstance;
std::string equipmentRun;
std::string equipmentDataRoot;
std::uint32_t equipmentCharacter = 0;
std::uint64_t equipmentScene = 0;
std::uint64_t inventorySequence = 0;

std::uint64_t UnixMs() {
    FILETIME time{};
    GetSystemTimeAsFileTime(&time);
    const auto ticks = (static_cast<std::uint64_t>(time.dwHighDateTime) << 32) | time.dwLowDateTime;
    return (ticks - 116444736000000000ULL) / 10000;
}
}

void BindInventoryContext(const MapleControl::State& state, const std::string& run, const std::string& dataRoot) {
    equipmentCharacter = state.characterKnown ? state.character.id : 0;
    equipmentInstance = equipmentCharacter == 0 ? "" : state.instanceId;
    equipmentRun = equipmentCharacter == 0 ? "" : run;
    equipmentScene = equipmentCharacter == 0 ? 0 : state.sceneGeneration;
    inventorySequence = state.inventoryKnown ? state.sequence : 0;
    equipmentDataRoot = dataRoot;
}

Value InventoryCashBody(std::uint32_t context, std::uint32_t character) {
    if (!equipmentCharacter) return {};
    try {
        return CashEquipment<CashView::Body>(equipmentCharacter, context, character);
    } catch (const ReadError&) {
        // Unknown appearance must not invalidate the ordinary inventory.
        return {};
    }
}

std::string DropReference(const MapleControl::Item& item) {
    return BeiDouBridge::NativeDropAction::Reference(equipmentInstance, equipmentRun, equipmentCharacter,
                                                     equipmentScene, inventorySequence, item);
}

const std::string& EquipmentDataRoot() {
    return equipmentDataRoot;
}

std::string EquipmentReference(std::uintptr_t item, std::uint32_t character, std::uint32_t inventoryType,
                               std::int32_t slot, const std::string& fingerprint) {
    if (equipmentInstance.empty() || equipmentRun.empty() || item == 0 || character != equipmentCharacter) return {};
    return BeiDouBridge::NativeEquipAction::MakeReference(
        {equipmentInstance, equipmentRun, character, equipmentScene, inventoryType, slot, fingerprint, item});
}

void Copy(std::uintptr_t address, void* output, std::size_t size) {
    if (size == 0) return;
    SIZE_T copied = 0;
    if (!ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), output, size, &copied)
        || copied != size)
        throw ReadError("native object read unavailable");
}

std::vector<unsigned char> Bytes(std::uintptr_t address, std::size_t size) {
    std::vector<unsigned char> result(size);
    Copy(address, result.data(), size);
    return result;
}

std::string Utf8(const std::string& text) {
    if (text.empty()) return {};
    const int count =
        MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0);
    if (count == 0) throw ReadError("native text is not valid CP936");
    std::wstring wide(count, L'\0');
    MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), &wide[0], count);
    const int bytes = WideCharToMultiByte(CP_UTF8, 0, wide.data(), count, nullptr, 0, nullptr, nullptr);
    std::string result(bytes, '\0');
    if (bytes != 0) WideCharToMultiByte(CP_UTF8, 0, wide.data(), count, &result[0], bytes, nullptr, nullptr);
    return result;
}

std::string ZxString(std::uintptr_t field, std::size_t maximum) {
    const auto pointer = Read<std::uint32_t>(field);
    if (pointer == 0) return {};
    const auto length = Read<std::uint32_t>(pointer - 4);
    if (length > maximum) throw ReadError("native string exceeds observation boundary");
    const auto bytes = Bytes(pointer, length + 1);
    if (bytes[length] != 0) throw ReadError("native string terminator unavailable");
    return Utf8(std::string(reinterpret_cast<const char*>(bytes.data()), length));
}

std::uint32_t SecureInt(std::uintptr_t address) {
    const auto data = Read<std::array<std::uint32_t, 3>>(address);
    const auto mixed = data[0] ^ 0xBAADF00D;
    const auto checksum = data[1] + ((mixed >> 5) | (mixed << 27));
    if (checksum != data[2]) throw ReadError("native integer checksum unavailable");
    return data[0] ^ ((data[1] << 5) | (data[1] >> 27));
}

std::uint32_t SecureValue(std::uintptr_t address) {
    const auto guards = Read<std::array<unsigned char, 12>>(address);
    std::uint32_t pointer = 0;
    std::memcpy(&pointer, guards.data() + 8, sizeof(pointer));
    const auto encoded = Read<std::array<unsigned char, 10>>(pointer);
    unsigned char key = encoded[4];
    std::uint16_t checksum = 0x9A65;
    std::uint32_t result = 0;
    for (unsigned int index = 0; index < 4; ++index) {
        if (key == 0) key = 42;
        result |= static_cast<std::uint32_t>(encoded[index] ^ key) << (index * 8);
        key = static_cast<unsigned char>(key + encoded[index] + 42);
        checksum = static_cast<std::uint16_t>((checksum << 3) | ((checksum >> 13) + key));
    }
    std::uint16_t expected = 0;
    std::memcpy(&expected, encoded.data() + 8, sizeof(expected));
    if (guards[0] != encoded[5] || guards[4] != encoded[6] || checksum != expected)
        throw ReadError("native value checksum unavailable");
    return result;
}

MapleControl::Observation Collect(const std::string& domain) {
    using Collector = Value (*)();
    const std::pair<const char*, Collector> collectors[]{{"stage", Stage},         {"scene", Scene},
                                                         {"inventory", Inventory}, {"character", Character},
                                                         {"quests", Quests},       {"hotkeys", Hotkeys},
                                                         {"dialog", Dialog},       {"ui", Ui},
                                                         {"shop", Shop},           {"notifications", Notifications},
                                                         {"cashshop", CashShop}};
    Collector selected = nullptr;
    for (const auto& entry : collectors)
        if (domain == entry.first) selected = entry.second;
    MapleControl::Observation result;
    if (selected != nullptr) {
        const auto started = std::chrono::steady_clock::now();
        try {
            result.data = selected();
            if (domain == "character" && equipmentCharacter != 0
                && result.data["character_id"].Number() == equipmentCharacter) {
                auto care = BeiDouBridge::NativePetFacts::Character(equipmentCharacter, GetTickCount64());
                if (care.Type() == Value::Kind::Object) {
                    try {
                        care["equipment"] = PetEquipment(equipmentCharacter);
                        const auto current = PetPotions();
                        if (current.manager) {
                            if (care["login_hp_item"].Type() == Value::Kind::Number) care["hp_item"] = current.hp;
                            if (care["login_mp_item"].Type() == Value::Kind::Number) care["mp_item"] = current.mp;
                        }
                    } catch (const ReadError&) {
                        // A missing live reading is unknown, never a request to replace a column.
                    }
                }
                result.data["pet_care"] = std::move(care);
            }
            if (domain == "cashshop" && result.data["grid_count"].Number() == 1)
                result.data["locker"] = BeiDouBridge::NativePetFacts::Locker();
            result.data["read_seconds"] =
                std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
        } catch (const ReadError& failure) {
            result.status = "unavailable";
            result.error = failure.what();
        }
    } else {
        result.status = "unsupported";
        result.error = "unsupported observation domain";
    }
    return result;
}

MapleControl::Observation WorldRoute(const std::string& dataRoot, std::int64_t start, std::int64_t goal) {
    using MapleControl::Observation;
    using MapleControl::Value;
    if (dataRoot.empty()) {
        return {"unavailable",
                Value::Object({{"source", "native_world_map"},
                               {"status", "unavailable"},
                               {"error", "world_map_data_root_unavailable"},
                               {"start", start},
                               {"goal", goal}}),
                "world_map_data_root_unavailable"};
    }
    std::string cacheState;
    std::string buildError;
    const auto* cached = MapleControl::WorldMapForClient(dataRoot, MapleControl::WorldMapCacheRootFromEnvironment(),
                                                         cacheState, buildError);
    if (!cached) {
        return {"unavailable",
                Value::Object({{"source", "native_world_map"},
                               {"status", "unavailable"},
                               {"error", buildError},
                               {"start", start},
                               {"goal", goal}}),
                "world_map_unavailable"};
    }
    const auto& model = *cached;
    const auto route = MapleControl::FindWorldRoute(model, start, goal);
    std::size_t edges = 0;
    for (const auto& scene : model.edges) edges += scene.second.size();
    Value legs = Value::Array();
    for (const auto& leg : route.legs) {
        Value portalAt = Value::Array();
        for (const auto& point : leg.portalAt) {
            Value pair = Value::Array();
            pair.Add(point.first);
            pair.Add(point.second);
            portalAt.Add(std::move(pair));
        }
        Value receiverAt = Value::Array();
        for (const auto& point : leg.receiverAt) {
            Value pair = Value::Array();
            pair.Add(point.first);
            pair.Add(point.second);
            receiverAt.Add(std::move(pair));
        }
        legs.Add(Value::Object({{"from", leg.from},
                                {"portal", leg.portal},
                                {"to", leg.to},
                                {"portal_at", std::move(portalAt)},
                                {"receiver_at", std::move(receiverAt)}}));
    }
    return {"ok",
            Value::Object({{"source", "native_world_map"},
                           {"status", route.status},
                           {"error", route.error.empty() ? Value{} : Value(route.error)},
                           {"start", start},
                           {"goal", goal},
                           {"model", Value::Object({{"logic_version", model.logicVersion},
                                                    {"source_fingerprint", model.sourceFingerprint},
                                                    {"maps", static_cast<std::int64_t>(model.scenes.size())},
                                                    {"edges", static_cast<std::int64_t>(edges)}})},
                           {"cache", cacheState},
                           {"legs", std::move(legs)}}),
            {}};
}

void Tick(const std::string& directory, const std::string& instance, const std::string& run, std::uint64_t generation,
          std::uint64_t sequence, const std::string& dataRoot, ScriptCenterMenu& menu) {
    const std::string path = directory + "\\observation-request.txt";
    const HANDLE input = CreateFileA(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr,
                                     OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (input == INVALID_HANDLE_VALUE) return;
    std::array<char, 513> bytes{};
    DWORD length = 0;
    const bool complete = ReadFile(input, bytes.data(), 512, &length, nullptr) != FALSE;
    CloseHandle(input);
    DeleteFileA(path.c_str());
    std::istringstream request(std::string(bytes.data(), length));
    int protocol = 0;
    std::string target, id, domain, extra;
    std::int64_t start = 0;
    std::int64_t goal = 0;
    std::int64_t after = 0;
    bool valid = complete && length != 512 && static_cast<bool>(request >> protocol >> target >> id >> domain)
                 && protocol == 1 && target == instance && id.size() == 32
                 && id.find_first_not_of("0123456789abcdefABCDEF") == std::string::npos;
    if (valid) {
        if (domain == "world-route")
            valid = static_cast<bool>(request >> start >> goal) && !(request >> extra);
        else if (domain == "remote-attacks")
            valid = static_cast<bool>(request >> after) && after >= 0 && !(request >> extra);
        else
            valid = !(request >> extra);
    }
    if (!valid) return;
    const auto observation = domain == "remote-attacks"
                                 ? BeiDouBridge::NativeRemoteAttacks::Observe(static_cast<std::uint64_t>(after))
                             : domain == "world-route" ? WorldRoute(dataRoot, start, goal)
                                                       : Collect(domain);
    menu.Observe(domain, observation, generation, sequence);
    const auto output = Value::Object({{"protocol", 1},
                                       {"instance_id", instance},
                                       {"run_id", run},
                                       {"request_id", id},
                                       {"domain", domain},
                                       {"seq", sequence},
                                       {"scene_generation", generation},
                                       {"observed_at_ms", UnixMs()},
                                       {"status", observation.status},
                                       {"data", observation.data},
                                       {"error", observation.error.empty() ? Value{} : Value(observation.error)}})
                            .Dump();
    const std::string temporary = directory + "\\observation.tmp";
    const HANDLE file =
        CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    const bool saved = WriteFile(file, output.data(), static_cast<DWORD>(output.size()), &written, nullptr)
                       && written == output.size();
    CloseHandle(file);
    if (saved)
        MoveFileExA(temporary.c_str(), (directory + "\\observation.json").c_str(),
                    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
}
}
