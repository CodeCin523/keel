#include "keel/keel.hpp"
#include <string>

struct Bad { int32_t keel_x = 0; };
static_assert(keel::Described<Bad>::count > 0);
