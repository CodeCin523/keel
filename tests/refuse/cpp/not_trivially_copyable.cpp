#include "keel/keel.hpp"
#include <string>

struct Bad { std::string s; };
static_assert(keel::Described<Bad>::count > 0);
