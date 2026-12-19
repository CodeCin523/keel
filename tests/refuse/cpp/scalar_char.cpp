#include "keel/keel.hpp"
#include <string>

struct Bad { char c = 0; };
static_assert(keel::Described<Bad>::count > 0);
