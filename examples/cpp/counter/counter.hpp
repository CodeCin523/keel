#ifndef COUNTER_HPP
#define COUNTER_HPP

#include "keel/keel.hpp"

// Callers include this header: the counter's own declaration is its contract.


// ################################################################################ //
// # OTHER SERVERS                                                                # //
// ################################################################################ //

// the Zig clock: pinned, so its state is part of what callers see
struct Now { uint64_t frame = 0; double seconds = 0; };
struct Delta { double seconds = 0; };

struct Clock {
    static constexpr keel::Name keel_name = "clock";
    static constexpr keel::Version keel_version{0, 1, 0};
    static constexpr keel::ServerFlags keel_flags{.pinned = true, .no_lifecycle = true};
    KEEL_ACTIONS(tick)

    Now now;

    Now tick(Delta d);
};

// the C logger: declarations only
struct Line { char text[48] = {}; };
enum class LoggerError : uint32_t { Empty = 1 };

struct Logger {
    static constexpr keel::Name keel_name = "logger";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), log)

    void init();
    keel::Result<void, LoggerError> log(Line line);
};


// ################################################################################ //
// # COUNTER                                                                      # //
// ################################################################################ //

struct Amount { int64_t amount = 1; };
struct Total { int64_t total = 0; };
enum class CounterError : uint32_t { Full = 1 };

struct Counter {
    static constexpr keel::Name keel_name = "counter";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), add, reset, peek)
    KEEL_DEPENDENCIES(Clock, Logger)

    int64_t total = 0;
    int64_t limit = 100;
    uint32_t reloads = 0;
    keel::Action<Logger, "log"> log;   // resolved once in init, kept across reloads

    keel::Result<> init(const keel::Runtime &rt);
    keel::Result<Total, CounterError> add(const keel::Runtime &rt, Amount a);
    void reset(const keel::Runtime &rt);
    Total peek() const;                // const: READONLY
    void keel_patch();                 // runs after a reload

    void say(const keel::Runtime &rt, const Line &line) const;
};

#endif // COUNTER_HPP
