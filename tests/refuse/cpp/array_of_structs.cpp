#include "keel/keel.hpp"
#include <string>

struct Vec { float x = 0, y = 0; };
struct Bad { Vec vs[2]; };
static_assert(keel::Described<Bad>::count > 0);
