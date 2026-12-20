#include "keel/keel_abi.h"

/* Two plugins from one file: linked_base exports a helper, linked_user (-DLINKED_USER) calls it
   and so needs linked_base's library. The host refuses linked_user before running any of it. */

#ifdef LINKED_USER
#  define NAME "linked_user"
int linked_helper(void);
#else
#  define NAME "linked_base"
KEEL_EXPORT int linked_helper(void) { return 0; }
#endif

KEEL_EXPORT const KeelPluginManifest keel_plugin = { KEEL_ABI_VERSION, { NAME, sizeof(NAME) - 1 }, KEEL_MAKE_VERSION(0, 1, 0), NULL, 0 };

KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b) {
    (void)b;
    return (KeelOutcome)linked_helper();
}
