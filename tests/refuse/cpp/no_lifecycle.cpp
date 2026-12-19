#include "keel/keel.hpp"
#include <string>

struct S {
    static constexpr keel::Name keel_name = "s";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(peek)
    int32_t v = 0;
    int32_t peek() const { return v; }
};
struct Out { int32_t v = 0; };
KEEL_PLUGIN("p", 0, 1, 0, S)
