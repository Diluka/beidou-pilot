// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"

#include <iostream>

int main() {
    std::string root;
    std::vector<MapleControl::Monster> monsters(1);
    auto& mob = monsters.front();
    while (std::getline(std::cin, root) && std::cin >> mob.templateId) {
        std::uint64_t nowMs = 0;
        if (std::cin.peek() == ' ') std::cin >> nowMs;
        std::cin.ignore();
        mob.templateKnown = mob.templateId != 0;
        NativeObservation::ObserveMobTemplates(root, monsters, nowMs);
        auto document = MapleControl::Value::Object();
        mob.templateFacts.AddTo(document);
        std::cout << document.Dump() << std::endl;
    }
}
