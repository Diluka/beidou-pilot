// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "WorldMap.h"

#include <string>

namespace MapleControl {

// Persisted world-map cache root from the client environment. Empty means the
// caller runs without a shared file cache (model is still built in memory).
std::string WorldMapCacheRootFromEnvironment();

// Loads the versioned cache for this data root, or derives it from the local
// IMG portal records and publishes it. cacheState is hit, built or memory.
// Rechecks the source fingerprint on every call; only the cache root is written.
bool LoadOrBuildWorldMap(const std::string& dataRoot, std::string cacheRoot, WorldMapModel& model,
                         std::string& cacheState, std::string& error);

// GUI resources are read-only for the session. Reuse one verified snapshot per
// game thread (cacheState = memory), without checking the files again. The
// borrowed pointer expires on a change of either root, even if loading the new
// root fails, or at thread exit. Failures return nullptr and are not cached.
const WorldMapModel* WorldMapForClient(const std::string& dataRoot, const std::string& cacheRoot,
                                       std::string& cacheState, std::string& error);

} // namespace MapleControl
