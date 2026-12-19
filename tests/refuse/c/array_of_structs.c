#include "keel/keel.h"

#define keel_Vec() (float, x), (float, y)
KEEL_STRUCT(Vec);
#define keel_Bad() (Vec[2], vs)
KEEL_STRUCT(Bad);
