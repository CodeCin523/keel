#ifndef KEEL_ABI_H
#define KEEL_ABI_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
#  define KEEL_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
extern "C" {
#else
#  define KEEL_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
#endif

KEEL_STATIC_ASSERT(sizeof(void *) == 8, "Keel supports 64-bit targets only");
KEEL_STATIC_ASSERT(sizeof(double) == 8, "Keel requires 64-bit double");


/* ################################################################################ */
/* # VERSION                                                                      # */
/* ################################################################################ */

typedef struct {
    /* major : 10 bits | minor : 10 bits | patch : 12 bits */
    uint32_t _v;
} KeelVersion;

#define KEEL_VERSION_MAJOR_MASK  0x3FFu
#define KEEL_VERSION_MAJOR_SHIFT 22
#define KEEL_VERSION_MINOR_MASK  0x3FFu
#define KEEL_VERSION_MINOR_SHIFT 12
#define KEEL_VERSION_PATCH_MASK  0xFFFu
#define KEEL_VERSION_PATCH_SHIFT 0

#define KEEL_MAKE_VERSION(maj, min, pat) { \
    ((((uint32_t)(maj)) & KEEL_VERSION_MAJOR_MASK) << KEEL_VERSION_MAJOR_SHIFT) | \
    ((((uint32_t)(min)) & KEEL_VERSION_MINOR_MASK) << KEEL_VERSION_MINOR_SHIFT) | \
    ((((uint32_t)(pat)) & KEEL_VERSION_PATCH_MASK) << KEEL_VERSION_PATCH_SHIFT) }
#define KEEL_ABI_VERSION KEEL_MAKE_VERSION(0,6,0)

static inline uint8_t keel_version_fits(uint32_t major, uint32_t minor, uint32_t patch) {
    return major <= KEEL_VERSION_MAJOR_MASK && minor <= KEEL_VERSION_MINOR_MASK && patch <= KEEL_VERSION_PATCH_MASK;
}
static inline uint8_t keel_version_satisfies(KeelVersion have, KeelVersion want) {
    uint32_t major = (have._v >> KEEL_VERSION_MAJOR_SHIFT) & KEEL_VERSION_MAJOR_MASK;
    if (major != ((want._v >> KEEL_VERSION_MAJOR_SHIFT) & KEEL_VERSION_MAJOR_MASK)) return 0;
    if (major == 0 && ((have._v >> KEEL_VERSION_MINOR_SHIFT) & KEEL_VERSION_MINOR_MASK) != ((want._v >> KEEL_VERSION_MINOR_SHIFT) & KEEL_VERSION_MINOR_MASK)) return 0;
    return (have._v & ((KEEL_VERSION_MINOR_MASK << KEEL_VERSION_MINOR_SHIFT) | KEEL_VERSION_PATCH_MASK)) >= (want._v & ((KEEL_VERSION_MINOR_MASK << KEEL_VERSION_MINOR_SHIFT) | KEEL_VERSION_PATCH_MASK));
}


/* ################################################################################ */
/* # NAME && SLICE                                                                # */
/* ################################################################################ */

/* UTF-8, not necessarily NUL-terminated */
typedef struct {
    const char *ptr;
    uint64_t len;
} KeelName;

/* layout-identical to KeelName. Not used for TEXT: a TEXT field with SLICE shape holds a KeelName */
typedef struct {
    void    *ptr;
    uint64_t len;   /* element count, not bytes */
} KeelSlice;

static inline uint8_t keel_name_eq(KeelName a, KeelName b) {
    if (a.len != b.len) return 0;
    for (uint64_t i = 0; i < a.len; i++) if (a.ptr[i] != b.ptr[i]) return 0;
    return 1;
}


/* ################################################################################ */
/* # IDs                                                                          # */
/* ################################################################################ */

typedef struct { uint16_t _sid; } KeelServerId;
typedef struct { uint16_t _sid, _aid; } KeelActionId;

#define KEEL_SERVER_ID_INVALID 0xFFFF
#define KEEL_ACTION_ID_INVALID 0xFFFF

static inline uint8_t keel_server_id_valid(KeelServerId sid) {
    return sid._sid != KEEL_SERVER_ID_INVALID;
}
static inline uint8_t keel_action_id_valid(KeelActionId aid) {
    return aid._sid != KEEL_SERVER_ID_INVALID && aid._aid != KEEL_ACTION_ID_INVALID;
}


/* ################################################################################ */
/* # OUTCOME                                                                      # */
/* ################################################################################ */

typedef uint32_t KeelOutcome;
#define KEEL_OUTCOME_OK 0u
#define KEEL_OUTCOME_NOT_FOUND 1u
#define KEEL_OUTCOME_TYPE_MISMATCH 2u
#define KEEL_OUTCOME_INVALID_ARG 3u
#define KEEL_OUTCOME_BAD_STATE 4u
#define KEEL_OUTCOME_DUPLICATE 5u
#define KEEL_OUTCOME_VERSION 6u
#define KEEL_OUTCOME_OUT_OF_MEMORY 7u
#define KEEL_OUTCOME_UNSUPPORTED 8u
#define KEEL_OUTCOME_NOT_ALIVE 9u
#define KEEL_OUTCOME_VALUE_RANGE 10u
#define KEEL_OUTCOME_STALE 11u
#define KEEL_OUTCOME_WRONG_THREAD 12u
#define KEEL_OUTCOME_DENIED 13u
#define KEEL_OUTCOME_CAPACITY 14u
#define KEEL_OUTCOME_CYCLE 15u
#define KEEL_OUTCOME_INCOMPATIBLE 16u
#define KEEL_OUTCOME_BUSY 17u
#define KEEL_OUTCOME_USER_BASE 0x10000u

static inline uint8_t keel_outcome_is_ok(KeelOutcome o) { return o == KEEL_OUTCOME_OK; }
static inline uint8_t keel_outcome_is_user(KeelOutcome o) { return o >= KEEL_OUTCOME_USER_BASE; }


/* ################################################################################ */
/* # CONSTANTS                                                                    # */
/* ################################################################################ */

typedef uint32_t KeelFieldKind;
#define KEEL_FIELD_KIND_BOOL 0u
#define KEEL_FIELD_KIND_UINT 1u
#define KEEL_FIELD_KIND_SINT 2u
#define KEEL_FIELD_KIND_FLOAT 3u
#define KEEL_FIELD_KIND_TEXT 4u
#define KEEL_FIELD_KIND_OPAQUE 5u

typedef uint32_t KeelFieldShape;
#define KEEL_FIELD_SHAPE_INLINE 0u
#define KEEL_FIELD_SHAPE_POINTER 1u
#define KEEL_FIELD_SHAPE_SLICE 2u

typedef uint32_t KeelActionFlags;
#define KEEL_ACTION_FLAG_READONLY 0x1u
#define KEEL_ACTION_FLAG_LIFECYCLE 0x2u
#define KEEL_ACTION_FLAG_MAIN_THREAD 0x4u

typedef uint32_t KeelServerFlags;
#define KEEL_SERVER_FLAG_PINNED 0x1u
#define KEEL_SERVER_FLAG_NO_LIFECYCLE 0x2u
#define KEEL_SERVER_FLAG_SELF_SYNC 0x4u

typedef uint32_t KeelValueKind;
#define KEEL_VALUE_KIND_BOOL 0u
#define KEEL_VALUE_KIND_I64 1u
#define KEEL_VALUE_KIND_U64 2u
#define KEEL_VALUE_KIND_F64 3u
#define KEEL_VALUE_KIND_STR 4u
#define KEEL_VALUE_KIND_SLICE 5u
#define KEEL_VALUE_KIND_PTR 6u


/* ################################################################################ */
/* # STRUCT TYPES                                                                 # */
/* ################################################################################ */

typedef struct {
    KeelName name;
    uint64_t offset;
    uint64_t size;
    uint64_t count;
    KeelFieldKind kind;
    KeelFieldShape shape;
} KeelField;

typedef struct {
    KeelName name;
    uint64_t size;
    uint64_t align;
    const KeelField *fields;
    uint64_t field_count;
} KeelStruct;

static inline uint64_t keel_field_footprint(const KeelField *f) {
    if (f->shape == KEEL_FIELD_SHAPE_SLICE) return sizeof(KeelSlice);
    if (f->shape == KEEL_FIELD_SHAPE_POINTER) return sizeof(void *);
    return f->size * f->count;
}


/* ################################################################################ */
/* # STRUCT HASH                                                                  # */
/* ################################################################################ */

typedef struct { uint64_t _h; } KeelStructHash;

#define KEEL_HASH_DOMAIN     0x4B45454Cu
#define KEEL_IMPL_FNV_OFFSET 0xCBF29CE484222325ull
#define KEEL_IMPL_FNV_PRIME  0x100000001B3ull

static inline uint64_t keel_impl_fnv(uint64_t h, uint64_t v, unsigned nbytes) {
    for (unsigned i = 0; i < nbytes; i++) {
        h ^= (uint8_t)(v >> (8u * i));
        h *= KEEL_IMPL_FNV_PRIME;
    }
    return h;
}

static inline uint64_t keel_impl_fnv_name(uint64_t h, KeelName n) {
    h = keel_impl_fnv(h, n.len, 8);
    for (uint64_t i = 0; i < n.len; i++) {
        h ^= (uint8_t)n.ptr[i];
        h *= KEEL_IMPL_FNV_PRIME;
    }
    return h;
}

static inline KeelStructHash keel_struct_hash(const KeelStruct *t) {
    KeelStructHash out = {0};
    if (!t) return out;
    uint64_t h = KEEL_IMPL_FNV_OFFSET;
    h = keel_impl_fnv(h, KEEL_HASH_DOMAIN, 4);
    h = keel_impl_fnv(h, t->size, 8);
    h = keel_impl_fnv(h, t->align, 8);
    h = keel_impl_fnv(h, t->field_count, 8);
    for (uint64_t i = 0; i < t->field_count; i++) {
        const KeelField *f = &t->fields[i];
        h = keel_impl_fnv_name(h, f->name);
        h = keel_impl_fnv(h, f->offset, 8);
        h = keel_impl_fnv(h, f->size, 8);
        h = keel_impl_fnv(h, f->count, 8);
        h = keel_impl_fnv(h, f->kind, 4);
        h = keel_impl_fnv(h, f->shape, 4);
    }
    out._h = h ? h : 1;
    return out;
}


/* ################################################################################ */
/* # PLUGIN                                                                       # */
/* ################################################################################ */

typedef struct KeelRuntime KeelRuntime;
typedef struct KeelBuilder KeelBuilder;

typedef void (*KeelServerDeinitFn)(void *state, const KeelRuntime *rt);
typedef KeelOutcome (*KeelServerPatchFn)(void *state, const KeelRuntime *rt); /* not ok = the whole reload batch is undone */
typedef KeelOutcome (*KeelActionFn)(void *state, const KeelRuntime *rt, const void *arg, void *ret);

typedef struct {
    KeelName name; /* a server name, or a plugin name for plugin dependencies */
    KeelVersion want;
} KeelDependency;

typedef struct {
    KeelName name;
    KeelActionFlags flags;
    const KeelStruct *arg;
    const void *arg_default; /* required when arg is set */
    const KeelStruct *ret;
    KeelActionFn fn;
} KeelActionManifest;

typedef struct {
    KeelName name;
    KeelVersion version;
    KeelServerFlags flags;
    const KeelStruct *state;
    const void *state_default; /* required when state is set */
    KeelServerDeinitFn deinit;
    KeelServerPatchFn patch;
    const KeelActionManifest *actions;
    uint64_t action_count;
    const KeelDependency *dependencies;
    uint64_t dependency_count;
} KeelServerManifest;

typedef struct {
    KeelVersion abi;
    KeelName name;
    KeelVersion version;
    const KeelDependency *dependencies;
    uint64_t dependency_count;
} KeelPluginManifest;


/* ################################################################################ */
/* # EXPORT                                                                       # */
/* ################################################################################ */

/* A plugin exports exactly these two symbols:
 *   KEEL_EXPORT const KeelPluginManifest keel_plugin; (data symbol)
 *   KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b); (type KeelBuildFn) */
#define KEEL_EXPORT_SYMBOL_PLUGIN "keel_plugin"
#define KEEL_EXPORT_SYMBOL_BUILD "keel_build"

typedef KeelOutcome (*KeelBuildFn)(const KeelBuilder *b);

#ifdef __cplusplus
#  define KEEL_IMPL_EXTERN_C extern "C"
#else
#  define KEEL_IMPL_EXTERN_C
#endif

#if defined(_WIN32)
#  define KEEL_EXPORT KEEL_IMPL_EXTERN_C __declspec(dllexport)
#else
#  define KEEL_EXPORT KEEL_IMPL_EXTERN_C __attribute__((visibility("default")))
#endif


/* ################################################################################ */
/* # RUNTIME IR                                                                   # */
/* ################################################################################ */

typedef struct {
    KeelValueKind kind;
    union { uint8_t b; int64_t i; uint64_t u; double f; KeelName str; KeelSlice slc; void *ptr; } v;
} KeelScalar;

typedef struct {
    KeelName path;
    const KeelScalar *values;
    uint64_t value_count;
} KeelArg;

typedef struct {
    const KeelArg *args;
    uint64_t arg_count;
} KeelArgList;


/* ################################################################################ */
/* # RUNTIME && BUILDER                                                           # */
/* ################################################################################ */

/* Pointer arguments must be non-NULL, except: call_ptr/call_lifecycle arg and ret, free ptr,
 * and the *_info outs (NULL = not wanted).
 * The limited runtime (find_* to last_error) works on any thread and inside keel_patch.
 * The rest needs a started thread: thread_start, or the main thread. */

typedef KeelOutcome (*KeelFindServerFn)(const KeelRuntime *rt, KeelName name, KeelServerId *out);
typedef KeelOutcome (*KeelFindActionFn)(const KeelRuntime *rt, KeelServerId server, KeelName name, KeelActionId *out);

typedef KeelOutcome (*KeelServerInfoFn)(const KeelRuntime *rt, KeelServerId server, const KeelStruct **state, KeelVersion *version, KeelServerFlags *flags, uint8_t *alive);
typedef KeelOutcome (*KeelActionInfoFn)(const KeelRuntime *rt, KeelActionId action, const KeelStruct **arg, const KeelStruct **ret, KeelActionFlags *flags);

typedef KeelOutcome (*KeelAllocFn)(const KeelRuntime *rt, uint64_t size, uint64_t align, void **out);
typedef void (*KeelFreeFn)(const KeelRuntime *rt, void *ptr, uint64_t size, uint64_t align);

typedef void (*KeelSetErrorFn)(const KeelRuntime *rt, KeelName message);
typedef KeelName (*KeelLastErrorFn)(const KeelRuntime *rt);

/* Gives the calling thread its scratch; it starts inside no server and reaches them through calls. */
typedef KeelOutcome (*KeelThreadStartFn)(const KeelRuntime *rt);
typedef KeelOutcome (*KeelThreadExitFn)(const KeelRuntime *rt);
/* Sleeps at least min_delay_ns; a reload can commit meanwhile, and one in progress is waited for.
 * Not inside a non-pinned server. Waiting for a server's lock outside non-pinned servers works the same way. */
typedef KeelOutcome (*KeelSafepointFn)(const KeelRuntime *rt, uint64_t min_delay_ns);

/* server_write, server_read and action_impl are for PINNED servers only: other states are private. */
typedef KeelOutcome (*KeelServerWriteFn)(const KeelRuntime *rt, KeelServerId server, KeelStructHash state, void **out);
typedef KeelOutcome (*KeelServerReadFn)(const KeelRuntime *rt, KeelServerId server, KeelStructHash state, const void **out);
typedef KeelOutcome (*KeelActionImplFn)(const KeelRuntime *rt, KeelActionId action, KeelStructHash arg_hash, KeelStructHash ret_hash, KeelActionFn *out);

/* Be inside a server as if in one of its calls: takes its lock (shared for read, exclusive for write)
 * unless it is SELF_SYNC, until server_leave. */
typedef KeelOutcome (*KeelServerEnterFn)(const KeelRuntime *rt, KeelServerId server);
typedef KeelOutcome (*KeelServerLeaveFn)(const KeelRuntime *rt, KeelServerId server);

/* LIFECYCLE actions only. Checks dependencies (present, version, alive) and MAIN_THREAD,
 * marks the server alive on success. */
typedef KeelOutcome (*KeelCallLifecycleFn)(const KeelRuntime *rt, KeelActionId action,
    KeelStructHash arg_hash, const void *arg,
    KeelStructHash ret_hash, void *ret);
typedef KeelOutcome (*KeelCallPtrFn)(const KeelRuntime *rt, KeelActionId action,
    KeelStructHash arg_hash, const void *arg,
    KeelStructHash ret_hash, void *ret);
typedef KeelOutcome (*KeelCallIrFn)(const KeelRuntime *rt, KeelActionId action,
    const KeelArgList *args,
    KeelArgList *rets);

typedef KeelOutcome (*KeelScratchPushFn)(const KeelRuntime *rt, uint64_t size, uint64_t align, void **out);
typedef uint64_t (*KeelScratchMarkFn)(const KeelRuntime *rt);
typedef void (*KeelScratchRestoreFn)(const KeelRuntime *rt, uint64_t mark);

struct KeelRuntime {
    KeelVersion abi;
    void *host;

    KeelFindServerFn find_server;
    KeelFindActionFn find_action;
    KeelServerInfoFn server_info;
    KeelActionInfoFn action_info;
    KeelAllocFn alloc;
    KeelFreeFn free;
    KeelSetErrorFn set_error;
    KeelLastErrorFn last_error;

    KeelThreadStartFn thread_start;
    KeelThreadExitFn thread_exit;
    KeelSafepointFn safepoint;

    KeelServerWriteFn server_write;
    KeelServerReadFn server_read;
    KeelActionImplFn action_impl;
    KeelServerEnterFn server_enter_read;
    KeelServerEnterFn server_enter_write;
    KeelServerLeaveFn server_leave;

    KeelCallLifecycleFn call_lifecycle;
    KeelCallPtrFn call_ptr;
    KeelCallIrFn call_ir;

    KeelScratchPushFn scratch_push;
    KeelScratchMarkFn scratch_mark;
    KeelScratchRestoreFn scratch_restore;
};

/* The manifest and everything it points to (except functions) only needs to live until register_server returns. */
typedef KeelOutcome (*KeelRegisterServerFn)(const KeelBuilder *b, const KeelServerManifest *m);
// later : typedef KeelOutcome (*KeelOverwriteServerFn)(const KeelBuilder *b, const KeelServerManifest *m);
// maybe? : typedef KeelOutcome (*KeelOverwriteActionFn)(const KeelBuilder *b, const KeelDependency server, const KeelActionManifest *m);

struct KeelBuilder {
    KeelVersion abi;
    void *ctx;

    KeelRegisterServerFn register_server;
    // KeelOverwriteServerFn overwrite_server;
    // KeelOverwriteActionFn overwrite_action;
};


/* ################################################################################ */
/* # FROZEN LAYOUTS (64-bit), MIRRORS IN OTHER LANGUAGES MUST MATCH THESE         # */
/* ################################################################################ */

KEEL_STATIC_ASSERT(sizeof(KeelVersion) == 4, "KeelVersion");
KEEL_STATIC_ASSERT(sizeof(KeelName) == 16, "KeelName");
KEEL_STATIC_ASSERT(sizeof(KeelSlice) == 16, "KeelSlice");
KEEL_STATIC_ASSERT(sizeof(KeelServerId) == 2, "KeelServerId");
KEEL_STATIC_ASSERT(sizeof(KeelActionId) == 4, "KeelActionId");
KEEL_STATIC_ASSERT(sizeof(KeelOutcome) == 4, "KeelOutcome");
KEEL_STATIC_ASSERT(sizeof(KeelFieldKind) == 4, "KeelFieldKind");
KEEL_STATIC_ASSERT(sizeof(KeelFieldShape) == 4, "KeelFieldShape");
KEEL_STATIC_ASSERT(sizeof(KeelActionFlags) == 4, "KeelActionFlags");
KEEL_STATIC_ASSERT(sizeof(KeelServerFlags) == 4, "KeelServerFlags");
KEEL_STATIC_ASSERT(sizeof(KeelValueKind) == 4, "KeelValueKind");
KEEL_STATIC_ASSERT(sizeof(KeelField) == 48, "KeelField");
KEEL_STATIC_ASSERT(sizeof(KeelStruct) == 48, "KeelStruct");
KEEL_STATIC_ASSERT(sizeof(KeelStructHash) == 8, "KeelStructHash");
KEEL_STATIC_ASSERT(sizeof(KeelDependency) == 24, "KeelDependency");
KEEL_STATIC_ASSERT(sizeof(KeelActionManifest) == 56, "KeelActionManifest");
KEEL_STATIC_ASSERT(sizeof(KeelServerManifest) == 88, "KeelServerManifest");
KEEL_STATIC_ASSERT(sizeof(KeelPluginManifest) == 48, "KeelPluginManifest");
KEEL_STATIC_ASSERT(sizeof(KeelScalar) == 24, "KeelScalar");
KEEL_STATIC_ASSERT(sizeof(KeelArg) == 32, "KeelArg");
KEEL_STATIC_ASSERT(sizeof(KeelArgList) == 16, "KeelArgList");
KEEL_STATIC_ASSERT(sizeof(KeelRuntime) == 200, "KeelRuntime");
KEEL_STATIC_ASSERT(sizeof(KeelBuilder) == 24, "KeelBuilder");
KEEL_STATIC_ASSERT(offsetof(KeelPluginManifest, abi) == 0, "abi must be first");
KEEL_STATIC_ASSERT(offsetof(KeelRuntime, abi) == 0, "abi must be first");
KEEL_STATIC_ASSERT(offsetof(KeelBuilder, abi) == 0, "abi must be first");


#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* KEEL_ABI_H */