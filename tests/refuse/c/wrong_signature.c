#include "keel/keel.h"

#define keel_Amount() (int64_t, amount)
KEEL_STRUCT(Amount);
#define keel_S() (int64_t, total)
KEEL_STRUCT(S);
#define keel_server_S() "s", 0, 1, 0
#define keel_actions_S() (init, KEEL_LIFECYCLE, void, void), (add, 0, Amount, void)
static KeelOutcome S_init(S *self, const KeelRuntime *rt) { (void)self; (void)rt; return 0; }
static KeelOutcome S_add(S *self, const KeelRuntime *rt, const int64_t *arg) { (void)self; (void)rt; (void)arg; return 0; }
KEEL_SERVER(S, 0, 0, 0);
