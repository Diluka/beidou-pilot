// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <chrono>
#include <cstdint>
#include <ostream>

namespace BeiDouBridge {

// Game-thread wall time, independent of Lua budgets and of the V17 30ms clock.
// Count completed hooks only: a publication cannot include its own write time.
struct NativeHostProfile {
    using Clock = std::chrono::steady_clock;
    using Micros = std::chrono::microseconds;

    struct Span {
        std::uint64_t last = 0, total = 0, peak = 0;

        void Add(Clock::duration elapsed) {
            last = std::chrono::duration_cast<Micros>(elapsed).count();
            total += last;
            if (last > peak) peak = last;
        }

        void Write(std::ostream& out) const {
            out << "{\"last_us\":" << last << ",\"total_us\":" << total << ",\"max_us\":" << peak << '}';
        }
    };

    Span interval, original, local, physics, bridge;
    Clock::duration localTime{}, physicsTime{};
    Clock::time_point previous{};
    std::uint64_t seq = 0, steps = 0, peakSteps = 0, totalSteps = 0;

    void Complete(std::uint64_t frame, std::uint64_t updates, Clock::time_point start, Clock::time_point updated,
                  Clock::time_point end) {
        if (seq) interval.Add(start - previous);
        previous = start;
        seq = frame;
        steps = updates;
        totalSteps += steps;
        if (steps > peakSteps) peakSteps = steps;
        original.Add(updated - start);
        local.Add(localTime);
        physics.Add(physicsTime);
        bridge.Add(end - updated);
        localTime = physicsTime = Clock::duration::zero();
    }

    void Write(std::ostream& out) const {
        out << "{\"seq\":" << seq << ",\"steps\":" << steps << ",\"max_steps\":" << peakSteps
            << ",\"total_steps\":" << totalSteps << ",\"interval\":";
        interval.Write(out);
        out << ",\"original\":";
        original.Write(out);
        out << ",\"local\":";
        local.Write(out);
        out << ",\"physics\":";
        physics.Write(out);
        out << ",\"bridge\":";
        bridge.Write(out);
        out << '}';
    }
};

extern thread_local NativeHostProfile hostProfile;
}
