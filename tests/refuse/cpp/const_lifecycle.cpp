#include "keel/keel.hpp"
#include <string>

struct S {
    static constexpr keel::Name keel_name = "s";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init))
    int32_t v = 0;
    void init() const {}
};
KEEL_PLUGIN("p", 0, 1, 0, S)
