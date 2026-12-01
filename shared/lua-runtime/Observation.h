// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstdint>
#include <initializer_list>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

namespace MapleControl {

// Small JSON output value: observations never parse arbitrary JSON in the game thread.
class Value {
public:
    enum class Kind { Null, Boolean, Number, String, Array, Object };
    Value() = default;

    Value(bool value) : kind(Kind::Boolean), boolean(value) {}

    Value(const char* value) : kind(Kind::String), text(value) {}

    Value(const std::string& value) : kind(Kind::String), text(value) {}

    Value(double value) : kind(Kind::Number), number(value) {}

    template <class T,
              typename std::enable_if<std::is_integral<T>::value && !std::is_same<T, bool>::value, int>::type = 0>
    Value(T value) : kind(Kind::Number), number(static_cast<double>(value)) {}

    static Value Object(std::initializer_list<std::pair<std::string, Value>> values = {});
    static Value Array(std::initializer_list<Value> values = {});
    Value& operator[](const std::string& key);
    void Add(Value value);
    std::string Dump() const;

    Kind Type() const { return kind; }

    bool Boolean() const { return boolean; }

    double Number() const { return number; }

    const std::string& Text() const { return text; }

    const std::vector<Value>& Elements() const { return array; }

    const std::vector<std::pair<std::string, Value>>& Members() const { return object; }

private:
    Kind kind = Kind::Null;
    bool boolean = false;
    double number = 0;
    std::string text;
    std::vector<Value> array;
    std::vector<std::pair<std::string, Value>> object;
};

// Unknown is kept separate from a known false value in both Lua and host results.
enum class Fact { Unknown, False, True };

inline Value FactValue(Fact fact) {
    return fact == Fact::Unknown ? Value{} : Value(fact == Fact::True);
}

// Dynamic velocity and model-derived mobility remain distinct observations.
// Coordinates are map pixels: right/down positive; velocity is pixels/second.
struct MotionVector {
    enum class Source { Unknown, Native, NativeUpdateDelta };
    Source source = Source::Unknown;
    double x = 0;
    double y = 0;
    double intervalMs = 0; // Known only for an actual native-update displacement sample.
    Value Document() const;
};

// One whole local-character physics sample. x/y are the unrounded physical foot
// point and velocity is the same-step instantaneous world velocity, not the
// interval-mean MotionVector. Unknown fields stay unknown (Lua nil / JSON null):
// they are never filled from display coordinates, another backend or zero.
struct PhysicsPose {
    // A native sample of this local character exists for updateId. Individual
    // fields stay independent; a known pose may still have an unknown field.
    bool known = false;
    bool updateIdKnown = false;
    std::uint64_t updateId = 0;
    bool stepMsKnown = false;
    std::uint32_t stepMs = 0; // Simulated integration time, never a publish interval.
    bool positionKnown = false;
    double x = 0;
    double y = 0;
    bool velocityKnown = false;
    double velocityX = 0;
    double velocityY = 0;
    Fact onGround = Fact::Unknown;
    bool supportFootholdIdKnown = false;
    std::int32_t supportFootholdId = 0;
    Value Document() const;
};

// Shared observation state for every movable entity, including the local player.
// Native adapters own sampling; an absent velocity is unknown, never stationary.
// Kept as a value base: observations are not heap-owned through base pointers.
struct MovableObject {
    enum class PositionSource { Native, NativeDropDestination };
    bool positionKnown = false;
    PositionSource positionSource = PositionSource::Native;
    double x = 0;
    double y = 0;
    MotionVector velocity;
    void SetPosition(double currentX, double currentY);
    Value MotionDocument() const;
};

struct MovementReference {
    bool known = false;
    std::string model;
    int effectiveSpeed = 0;
    int effectiveJump = 0;
    double maxSpeed = 0;
    double maxJumpHeight = 0;
    Value Document() const;
};

struct Observation {
    std::string status = "ok";
    Value data;
    std::string error;
};

}
