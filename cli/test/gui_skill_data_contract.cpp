// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"

#include <iostream>

int main() {
    std::string root;
    std::uint32_t id, level, master;
    while (std::getline(std::cin, root) && std::cin >> id >> level >> master) {
        std::cin.ignore();
        std::map<std::uint32_t, std::uint32_t> masters;
        if (master) masters[id] = master;
        std::cout << NativeObservation::LearnedSkills(root, {{id, level}}, masters).Dump() << std::endl;
    }
}
