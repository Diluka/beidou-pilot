// SPDX-License-Identifier: AGPL-3.0-or-later
#include "WorldMap.h"
#include "WorldMapImage.h"

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace {
using namespace MapleControl;

void Check(bool condition, const char* message) {
    if (!condition) {
        std::cerr << message << '\n';
        std::exit(1);
    }
}

WorldMapModel Model() {
    WorldMapModel model;
    model.logicVersion = kWorldMapLogicVersion;
    model.sourceFingerprint = "0011223344556677";
    model.scenes[100] = {{"in00", "out00", "", -5, 7, 2, 200}, {"sp", "", "", 0, 0, 0, 0}};
    model.scenes[200] = {{"out00", "in00", "", 9, 11, 2, 100},
                         {"in00", "out00", "", 4, 5, 2, 300},
                         {"scripted", "out00", "script", 1, 2, 2, 100}};
    model.scenes[300] = {{"out00", "in00", "", 3, 4, 2, 200}};
    model.scenes[400] = {};
    BuildWorldMapEdges(model);
    return model;
}

void ModelContract() {
    const auto model = Model();
    // type 0 and scripted portals never become edges.
    Check(model.edges.at(100).size() == 1, "only the cross-map portal becomes an edge");
    Check(model.edges.at(200).size() == 2, "two directed cross-map edges");
    Check(model.edges.at(200)[0].sources.size() == 1 || model.edges.at(200)[1].sources.size() == 1,
          "script portal is excluded from edges");
    const auto route = FindWorldRoute(model, 100, 300);
    Check(route.status == "ok" && route.legs.size() == 2, "directed route");
    Check(route.legs[0].from == 100 && route.legs[0].to == 200 && route.legs[0].portal == "in00", "first leg");
    Check(route.legs[0].portalAt.size() == 1 && route.legs[0].portalAt[0].first == -5, "first leg portal point");
    Check(route.legs[0].receiverAt.size() == 1 && route.legs[0].receiverAt[0].first == 9
              && route.legs[0].receiverAt[0].second == 11,
          "first leg unique receiver point");
    Check(FindWorldRoute(model, 100, 400).status == "no_route", "unknown reachability is no_route");
    Check(FindWorldRoute(model, 100, 400).error == "no_route", "no_route error");
    Check(FindWorldRoute(model, 9, 100).status == "map_unknown", "unknown start");
    Check(FindWorldRoute(model, 9, 100).error == "source_map_unknown", "unknown start error");
    Check(FindWorldRoute(model, 100, 9).status == "map_unknown", "unknown goal");
    Check(FindWorldRoute(model, 100, 9).error == "target_map_unknown", "unknown goal error");
    Check(FindWorldRoute(model, 100, 100).status == "ok" && FindWorldRoute(model, 100, 100).legs.empty(),
          "same map has an empty ok route");
    Check(FindWorldRoute(model, 100, 300, 1).status == "route_too_long", "leg limit");

    WorldMapModel receivers;
    receivers.scenes[500] = {{"unique-source", "unique-target", "", 1, 2, 2, 600}};
    receivers.scenes[600] = {{"unique-target", "", "", 3, 4, 0, 0}};
    receivers.scenes[700] = {{"unknown-source", "missing-target", "", 5, 6, 2, 800}};
    receivers.scenes[800] = {{"other-target", "", "", 7, 8, 0, 0}};
    receivers.scenes[900] = {{"duplicate-source", "duplicate-target", "", 9, 10, 2, 1000}};
    receivers.scenes[1000] = {{"duplicate-target", "", "", 11, 12, 0, 0}, {"duplicate-target", "", "", 13, 14, 0, 0}};
    BuildWorldMapEdges(receivers);
    const auto uniqueReceiver = FindWorldRoute(receivers, 500, 600);
    Check(uniqueReceiver.status == "ok" && uniqueReceiver.legs.size() == 1
              && uniqueReceiver.legs[0].receiverAt.size() == 1 && uniqueReceiver.legs[0].receiverAt[0].first == 3
              && uniqueReceiver.legs[0].receiverAt[0].second == 4,
          "unique receiver is exposed");
    const auto unknownReceiver = FindWorldRoute(receivers, 700, 800);
    Check(unknownReceiver.status == "ok" && unknownReceiver.legs.size() == 1
              && unknownReceiver.legs[0].receiverAt.empty(),
          "unknown receiver remains empty without changing the route");
    Check(receivers.edges.at(900)[0].receivers.size() == 2, "duplicate receiver facts are preserved");
    const auto duplicateReceiver = FindWorldRoute(receivers, 900, 1000);
    Check(duplicateReceiver.status == "ok" && duplicateReceiver.legs.size() == 1
              && duplicateReceiver.legs[0].receiverAt.empty(),
          "duplicate receiver remains empty without guessing");

    const auto text = SerializeWorldMap(model);
    WorldMapModel parsed;
    std::string error;
    Check(ParseWorldMap(text, parsed, error), error.c_str());
    Check(parsed.sourceFingerprint == model.sourceFingerprint, "fingerprint roundtrip");
    Check(parsed.scenes.size() == model.scenes.size(), "map count roundtrip");
    Check(parsed.edges.at(200).size() == 2, "edges rebuilt after parse");
    const auto parsedRoute = FindWorldRoute(parsed, 100, 300);
    Check(parsedRoute.status == "ok" && parsedRoute.legs.size() == 2, "route after parse");

    WorldMapModel escaped;
    escaped.scenes[1] = {{"名 字%带空格", "目标 名", "脚本 路径", 0, 1, 2, 2}};
    escaped.scenes[2] = {{"目标 名", "名 字%带空格", "", 0, 0, 2, 1}};
    BuildWorldMapEdges(escaped);
    WorldMapModel escapedParsed;
    Check(ParseWorldMap(SerializeWorldMap(escaped), escapedParsed, error), "escaped fields parse");
    Check(escapedParsed.scenes.at(1)[0].name == "名 字%带空格", "escaped portal name");
    Check(escapedParsed.scenes.at(1)[0].script == "脚本 路径", "escaped script");

    std::vector<WorldMapFile> files{{"Map/Map/Map1/a.img", 10, 100}, {"Map/Map/Map1/b.img", 20, 200}};
    const auto first = FingerprintWorldMapFiles(files);
    files[1].sampleHash = 201;
    Check(first != FingerprintWorldMapFiles(files), "fingerprint changes with source content sample");
    Check(WorldMapCacheRelativePath(first) == "world-map/2/" + first + ".wmap", "versioned cache path");

    std::cout << "{\"model\":\"ok\",\"legs\":" << route.legs.size() << ",\"roundtrip\":true}\n";
}

void CacheContract(const std::string& data, const std::string& cache) {
    WorldMapModel model;
    std::string cacheState;
    std::string error;
    Check(LoadOrBuildWorldMap(data, cache, model, cacheState, error), error.c_str());
    const auto route = FindWorldRoute(model, 101000000, 103000000);
    std::cout << "{\"cache\":\"" << cacheState << "\",\"maps\":" << model.scenes.size() << ",\"edges\":" <<
        [&] {
            std::size_t edges = 0;
            for (const auto& scene : model.edges) edges += scene.second.size();
            return edges;
        }() << ",\"fingerprint\":\""
              << model.sourceFingerprint << "\",\"route\":\"" << route.status << "\",\"legs\":" << route.legs.size()
              << "}\n";
}

void ClientContract(const std::string& data, const std::string& cache, const std::string& otherData) {
    std::string state;
    std::string error;
    const auto* first = WorldMapForClient(data, cache, state, error);
    Check(first && state == "hit", "first client load verifies the disk cache");

    // An empty higher-priority Map002 hides the fixture's Map tree. A fresh
    // inventory must fail, even though a verified disk cache exists.
    std::filesystem::create_directories(std::filesystem::path(data) / "Map002");
    WorldMapModel fresh;
    Check(!LoadOrBuildWorldMap(data, cache, fresh, state, error) && error == "world_map_data_unavailable",
          "explicit load still checks the source");
    const auto* warm = WorldMapForClient(data, cache, state, error);
    Check(warm == first && state == "memory" && error.empty(), "reuse the verified snapshot without scanning");
    Check(FindWorldRoute(*warm, 101000000, 103000000).legs.size() == 2, "warm route remains usable");

    Check(!WorldMapForClient(data, "", state, error) && state.empty() && error == "world_map_data_unavailable",
          "changing only the cache root triggers validation");
    Check(!WorldMapForClient(data, cache, state, error), "failed switch evicts the previous model");
    const auto* other = WorldMapForClient(otherData, cache, state, error);
    Check(other && error.empty() && other->scenes.size() == 1, "load a different source after failure");
    Check(!WorldMapForClient(data, cache, state, error), "data root alone invalidates the snapshot");
    std::cout << "{\"client\":\"ok\"}\n";
}

} // namespace

int main(int argc, char** argv) {
    if (argc >= 2 && std::string(argv[1]) == "model") {
        ModelContract();
        return 0;
    }
    if (argc == 4 && std::string(argv[1]) == "cache") return CacheContract(argv[2], argv[3]), 0;
    if (argc == 5 && std::string(argv[1]) == "client") return ClientContract(argv[2], argv[3], argv[4]), 0;
    std::cerr << "usage: world_map_contract model | cache DATA CACHE | client FIXTURE CACHE OTHER_DATA\n";
    return 2;
}
