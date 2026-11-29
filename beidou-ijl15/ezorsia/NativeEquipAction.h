// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstdint>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>

namespace BeiDouBridge {
namespace NativeEquipAction {

struct Reference {
    std::string instance;
    std::string run;
    std::uint32_t character = 0;
    std::uint64_t scene = 0;
    std::uint32_t inventoryType = 0;
    std::int32_t slot = 0;
    std::string fingerprint;
    std::uintptr_t object = 0;
};

inline bool Decimal(const std::string& text, std::uint64_t maximum, std::uint64_t& value) {
    if (text.empty()) return false;
    value = 0;
    for (const auto byte : text) {
        if (byte < '0' || byte > '9' || value > (maximum - static_cast<unsigned int>(byte - '0')) / 10) return false;
        value = value * 10 + static_cast<unsigned int>(byte - '0');
    }
    return true;
}

inline std::string MakeReference(const Reference& reference) {
    if (reference.instance.empty() || reference.run.empty() || reference.character == 0 || reference.scene == 0
        || reference.inventoryType == 0 || reference.slot == 0 || reference.fingerprint.empty()
        || reference.object == 0)
        return {};
    std::ostringstream value;
    value << "eq1|" << reference.instance << '|' << reference.run << '|' << reference.character << '|'
          << reference.scene << '|' << reference.inventoryType << '|' << reference.slot << '|' << reference.fingerprint
          << '|' << std::hex << reference.object;
    return value.str();
}

inline bool ParseReference(const std::string& text, Reference& reference) {
    std::vector<std::string> fields;
    std::size_t start = 0;
    while (true) {
        const auto end = text.find('|', start);
        fields.push_back(text.substr(start, end == std::string::npos ? end : end - start));
        if (end == std::string::npos) break;
        start = end + 1;
    }
    if (fields.size() != 9 || fields[0] != "eq1" || fields[1].empty() || fields[2].empty() || fields[7].size() != 32)
        return false;
    for (const auto byte : fields[7])
        if (!((byte >= '0' && byte <= '9') || (byte >= 'a' && byte <= 'f'))) return false;
    std::uint64_t character = 0, scene = 0, inventoryType = 0, slot = 0;
    bool negative = !fields[6].empty() && fields[6][0] == '-';
    const auto slotText = negative ? fields[6].substr(1) : fields[6];
    if (!Decimal(fields[3], UINT32_MAX, character) || character == 0 || !Decimal(fields[4], UINT64_MAX, scene)
        || scene == 0 || !Decimal(fields[5], UINT32_MAX, inventoryType) || inventoryType == 0
        || !Decimal(slotText, INT32_MAX, slot) || slot == 0)
        return false;
    std::uintptr_t object = 0;
    std::istringstream pointer(fields[8]);
    pointer >> std::hex >> object;
    if (!pointer) return false;
    pointer >> std::ws;
    if (!pointer.eof() || object == 0) return false;
    reference.instance = fields[1];
    reference.run = fields[2];
    reference.character = static_cast<std::uint32_t>(character);
    reference.scene = scene;
    reference.inventoryType = static_cast<std::uint32_t>(inventoryType);
    reference.slot = negative ? -static_cast<std::int32_t>(slot) : static_cast<std::int32_t>(slot);
    reference.fingerprint = fields[7];
    reference.object = object;
    return true;
}

struct Admission {
    Reference source;
    std::int32_t destination = 0;
    std::uint64_t sequence = 0;
    std::uint64_t deadlineMs = 0;
};

}
}
