// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeHostProfile.h"

#include <cassert>
#include <iostream>

int main() {
    using Profile = BeiDouBridge::NativeHostProfile;
    using namespace std::chrono;
    Profile p;
    auto t = Profile::Clock::time_point{};
    p.Complete(1, 0, t, t + milliseconds(1), t + milliseconds(4));
    assert(!p.interval.last && !p.steps && p.bridge.last == 3000);
    t += milliseconds(106000);
    p.localTime += milliseconds(1234);
    p.physicsTime += milliseconds(3);
    p.physicsTime += milliseconds(4);
    p.Complete(2, 3570, t, t + milliseconds(163600), t + milliseconds(163616));
    assert(p.interval.last == 106000000 && p.original.last == 163600000);
    assert(p.local.last == 1234000 && p.physics.last == 7000 && p.bridge.last == 16000);
    t += milliseconds(163625);
    p.Complete(3, 1, t, t + milliseconds(2), t + milliseconds(5));
    assert(p.physics.last == 0 && p.local.last == 0 && p.physics.total == 7000);
    assert(p.totalSteps == 3571 && p.peakSteps == 3570 && p.steps == 1);
    assert(p.interval.peak == 163625000 && p.original.peak == 163600000);
    p.Write(std::cout);
}
