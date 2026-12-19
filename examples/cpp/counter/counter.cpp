#include "counter.hpp"
#include <cstdio>

keel::Result<> Counter::init(const keel::Runtime &rt) {
    auto logger = rt.server<Logger>();
    if (!logger) return logger.err();
    auto action = rt.action<"log">(*logger);
    if (!action) return action.err();
    log = *action;
    say(rt, {"counter ready (keel.hpp)"});
    return {};
}

keel::Result<Total, CounterError> Counter::add(const keel::Runtime &rt, Amount a) {
    if (total + a.amount > limit) return CounterError::Full;
    total += a.amount;
    if (total % 50 == 0) {
        // the clock is pinned: its state is read directly, under its read lock
        auto clock = rt.server<Clock>();
        if (!clock) return clock.err();
        auto lock = rt.scoped_read(*clock);
        if (!lock) return lock.err();
        auto state = rt.read(*clock);
        if (!state) return state.err();
        Line line;
        std::snprintf(line.text, sizeof line.text, "counter at %lld, %.1fs", static_cast<long long>(total), (*state)->now.seconds);
        say(rt, line);
    }
    return Total{total};
}

void Counter::reset(const keel::Runtime &rt) {
    total = 0;
    say(rt, {"counter full, reset"});
}

Total Counter::peek() const { return {total}; }

void Counter::keel_patch() { reloads += 1; }

void Counter::say(const keel::Runtime &rt, const Line &line) const {
    (void)rt.call(log, line);
}

KEEL_PLUGIN("counter", 0, 1, 0, Counter)
