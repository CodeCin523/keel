#include "keel/keel.hpp"
#include <string>

struct Amount { int64_t amount = 1; };
struct Api {
    static constexpr keel::Name keel_name = "s";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), add)
    void init();
    Amount add(Amount a);
};
struct S {
    static constexpr keel::Name keel_name = "s";
    static constexpr keel::Version keel_version{0, 1, 0};
    using keel_contract = Api;
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), add)
    int32_t v = 0;
    void init() {}
    Amount add(Amount a) const { return a; }
};
KEEL_PLUGIN("p", 0, 1, 0, S)
