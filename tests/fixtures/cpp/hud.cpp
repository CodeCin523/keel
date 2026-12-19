#include <counter.hpp>

namespace game {

// a second plugin: typed calls into cpp_counter through its header, direct access to the pinned cpp_clock
struct Hud {
    static constexpr keel::Name keel_name = "cpp_hud";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), show, clock)
    KEEL_DEPENDENCIES(Counter, Clock)

    int64_t shown = 0;

    void init() {}

    keel::Result<Total, CounterError> show(const keel::Runtime &rt, Amount a) {
        auto counter = rt.server<Counter>();
        if (!counter) return counter.err();
        auto add = rt.action<"add">(*counter);
        if (!add) return add.err();
        auto r = rt.call(*add, a);
        if (r) shown = r->total;
        return r;
    }

    keel::Result<Frame> clock(const keel::Runtime &rt, Amount a) {
        auto clock = rt.server<Clock>();
        if (!clock) return clock.err();
        auto tick = rt.action<"tick">(*clock);
        if (!tick) return tick.err();
        auto direct = rt.direct(*tick);
        if (!direct) return direct.err();
        auto lock = rt.scoped_write(*clock);
        if (!lock) return lock.err();
        auto state = rt.write(*clock);
        if (!state) return state.err();
        (*state)->frame += 100;
        return rt.call(*direct, a);
    }
};

} // namespace game

KEEL_PLUGIN("cpp_hud", 0, 1, 0, game::Hud)
