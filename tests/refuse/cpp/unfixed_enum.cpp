#include "keel/keel.hpp"
#include <string>

enum Mode { a, b };
struct Bad { Mode m = a; };
static_assert(keel::Described<Bad>::count > 0);
