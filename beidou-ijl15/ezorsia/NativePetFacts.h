// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include <cstddef>
#include <cstdint>

namespace BeiDouBridge {
namespace NativePetFacts {
// Observe already decoded local character events. Never change a client buffer or retain its bytes.
void Observe(const unsigned char* data, std::size_t size, std::uint64_t now);
bool HasActivePet(std::uint32_t character);
MapleControl::Value Character(std::uint32_t character, std::uint64_t now);
MapleControl::Value Locker();
} // namespace NativePetFacts
} // namespace BeiDouBridge
