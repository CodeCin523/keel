#include "keel/keel.hpp"
#include <string>

struct Bad { int32_t v; Bad() : v(1) {} };
static_assert(keel::Described<Bad>::count > 0);
