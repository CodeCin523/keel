#ifdef COUNTER_HISTORY
#  define COUNTER_VARIANT 2
#endif
#include "counter.hpp"

namespace game {

keel::Result<> Counter::init(const keel::Runtime &rt) {
    total = 10;
    auto counter = rt.server<ZCounter>();
    if (!counter) return counter.err();
    auto add = rt.action<"add">(*counter);
    if (!add) return add.err();
    zcounter_add = *add;
    return {};
}

keel::Result<Total, CounterError> Counter::add(Amount a) {
    const int64_t amount = COUNTER_VARIANT >= 2 ? a.amount * 2 : a.amount;
    if (total + amount > 100) return CounterError::Full;
    total += amount;
#if COUNTER_VARIANT >= 2
    history += 1;
#endif
    return Total{total};
}

Total Counter::peek() const { return {total}; }
Patches Counter::patches() const { return {patched}; }

keel::Result<Total, CounterError> Counter::relay(const keel::Runtime &rt, Amount a) const {
    return rt.call(zcounter_add, a);
}

keel::Result<Total, CounterError> Counter::relay_c(const keel::Runtime &rt, Amount a) const {
    return rt.call<CCounter, "add">(a);
}

Mapped Counter::mirror(const Mapped &m) const {
    Mapped out = m;
    out.big += 1;
    return out;
}

void Counter::keel_patch() { patched += 1; }

Frame Clock::tick(Amount a) {
    frame += static_cast<uint64_t>(a.amount);
    return {frame};
}

} // namespace game

KEEL_PLUGIN("cpp_counter", 0, 1, COUNTER_VARIANT, game::Counter, game::Clock)
