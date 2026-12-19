#include "keel/keel_abi.h"

#ifdef COUNTER_HISTORY
#  define VARIANT 2
#else
#  define VARIANT 1
#endif

#define NAME(s) { s, sizeof(s) - 1 }
#define KNAME(s) ((KeelName){ s, sizeof(s) - 1 })
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))


/* ################################################################################ */
/* # TYPES                                                                        # */
/* ################################################################################ */

typedef struct {
    int64_t total;
    char label[8];
    uint32_t patched;
#if VARIANT >= 2
    uint32_t history;
#endif
} AbiCounter;

typedef struct { int64_t amount; } Amount;
typedef struct { int64_t total; } Total;
typedef struct { uint32_t patches; } Patches;

static const KeelField abi_counter_fields[] = {
    { NAME("total"), offsetof(AbiCounter, total), sizeof(int64_t), 1, KEEL_FIELD_KIND_SINT, KEEL_FIELD_SHAPE_INLINE },
    { NAME("label"), offsetof(AbiCounter, label), 1, 8, KEEL_FIELD_KIND_TEXT, KEEL_FIELD_SHAPE_INLINE },
    { NAME("patched"), offsetof(AbiCounter, patched), sizeof(uint32_t), 1, KEEL_FIELD_KIND_UINT, KEEL_FIELD_SHAPE_INLINE },
#if VARIANT >= 2
    { NAME("history"), offsetof(AbiCounter, history), sizeof(uint32_t), 1, KEEL_FIELD_KIND_UINT, KEEL_FIELD_SHAPE_INLINE },
#endif
};
static const KeelStruct abi_counter_struct = { NAME("AbiCounter"), sizeof(AbiCounter), _Alignof(AbiCounter), abi_counter_fields, COUNT(abi_counter_fields) };
static const AbiCounter abi_counter_default = { .total = 0, .label = "c" };

static const KeelField amount_fields[] = {
    { NAME("amount"), offsetof(Amount, amount), sizeof(int64_t), 1, KEEL_FIELD_KIND_SINT, KEEL_FIELD_SHAPE_INLINE },
};
static const KeelStruct amount_struct = { NAME("Amount"), sizeof(Amount), _Alignof(Amount), amount_fields, COUNT(amount_fields) };
static const Amount amount_default = { 1 };

static const KeelField total_fields[] = {
    { NAME("total"), offsetof(Total, total), sizeof(int64_t), 1, KEEL_FIELD_KIND_SINT, KEEL_FIELD_SHAPE_INLINE },
};
static const KeelStruct total_struct = { NAME("Total"), sizeof(Total), _Alignof(Total), total_fields, COUNT(total_fields) };

static const KeelField patches_fields[] = {
    { NAME("patches"), offsetof(Patches, patches), sizeof(uint32_t), 1, KEEL_FIELD_KIND_UINT, KEEL_FIELD_SHAPE_INLINE },
};
static const KeelStruct patches_struct = { NAME("Patches"), sizeof(Patches), _Alignof(Patches), patches_fields, COUNT(patches_fields) };


/* ################################################################################ */
/* # ACTIONS                                                                      # */
/* ################################################################################ */

static KeelOutcome init(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)rt; (void)arg; (void)ret;
    AbiCounter *c = state;
    c->total = 10;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome add(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    AbiCounter *c = state;
    const Amount *a = arg;
    Total *t = ret;
    int64_t amount = VARIANT >= 2 ? a->amount * 2 : a->amount;
    if (c->total + amount > 100) {
        rt->set_error(rt, KNAME("Full"));
        return KEEL_OUTCOME_USER_BASE + 1;
    }
    c->total += amount;
#if VARIANT >= 2
    c->history += 1;
#endif
    t->total = c->total;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome peek(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)rt; (void)arg;
    const AbiCounter *c = state;
    Total *t = ret;
    t->total = c->total;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome patches(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)rt; (void)arg;
    const AbiCounter *c = state;
    Patches *p = ret;
    p->patches = c->patched;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome relay(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)state;
    KeelServerId sid;
    KeelActionId aid;
    KeelOutcome o = rt->find_server(rt, KNAME("counter"), &sid);
    if (o != KEEL_OUTCOME_OK) return o;
    o = rt->find_action(rt, sid, KNAME("add"), &aid);
    if (o != KEEL_OUTCOME_OK) return o;
    return rt->call_ptr(rt, aid, keel_struct_hash(&amount_struct), arg, keel_struct_hash(&total_struct), ret);
}


/* ################################################################################ */
/* # HOOKS                                                                        # */
/* ################################################################################ */

static KeelOutcome patch(void *state, const KeelRuntime *rt) {
    (void)rt;
    AbiCounter *c = state;
    c->patched += 1;
    return KEEL_OUTCOME_OK;
}

static void deinit(void *state, const KeelRuntime *rt) {
    (void)state;
    KeelServerId sid;
    KeelActionId aid;
    Total t;
    if (rt->find_server(rt, KNAME("counter"), &sid) != KEEL_OUTCOME_OK) __builtin_trap();
    if (rt->find_action(rt, sid, KNAME("peek"), &aid) != KEEL_OUTCOME_OK) __builtin_trap();
    if (rt->call_ptr(rt, aid, (KeelStructHash){0}, NULL, keel_struct_hash(&total_struct), &t) != KEEL_OUTCOME_OK) __builtin_trap();
}


/* ################################################################################ */
/* # PLUGIN                                                                       # */
/* ################################################################################ */

static const KeelActionManifest abi_counter_actions[] = {
    { NAME("init"), KEEL_ACTION_FLAG_LIFECYCLE, NULL, NULL, NULL, init },
    { NAME("add"), 0, &amount_struct, &amount_default, &total_struct, add },
    { NAME("peek"), KEEL_ACTION_FLAG_READONLY, NULL, NULL, &total_struct, peek },
    { NAME("patches"), KEEL_ACTION_FLAG_READONLY, NULL, NULL, &patches_struct, patches },
    { NAME("relay"), KEEL_ACTION_FLAG_READONLY, &amount_struct, &amount_default, &total_struct, relay },
};

static const KeelDependency abi_counter_dependencies[] = {
    { NAME("counter"), KEEL_MAKE_VERSION(0, 1, 0) },
};

static const KeelServerManifest abi_counter = {
    NAME("abi_counter"), KEEL_MAKE_VERSION(0, 1, VARIANT), 0,
    &abi_counter_struct, &abi_counter_default, deinit, patch,
    abi_counter_actions, COUNT(abi_counter_actions),
    abi_counter_dependencies, COUNT(abi_counter_dependencies),
};

KEEL_EXPORT const KeelPluginManifest keel_plugin = { KEEL_ABI_VERSION, NAME("abi_counter"), KEEL_MAKE_VERSION(0, 1, VARIANT), NULL, 0 };

KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b) {
    return b->register_server(b, &abi_counter);
}
