#include "keel/keel.h"

#define keel_A() (int32_t, v)
KEEL_STRUCT(A);
#define keel_B() (A, a)
KEEL_STRUCT(B);
#define keel_C() (B, b)
KEEL_STRUCT(C);
#define keel_D() (C, c)
KEEL_STRUCT(D);
#define keel_E() (D, d)
KEEL_STRUCT(E);
