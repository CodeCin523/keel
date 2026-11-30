#ifndef KEEL_ABI_H
#define KEEL_ABI_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif


/* ------------------------------------------------------------------------ */
/* Basic types                                                              */
/* ------------------------------------------------------------------------ */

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

/* initializer; keel_make_version is the expression form */
#define KEEL_MAKE_VERSION(major, minor, patch) { \
    ((((uint32_t)(major)) & KEEL_VERSION_MAJOR_MASK) << KEEL_VERSION_MAJOR_SHIFT) | \
    ((((uint32_t)(minor)) & KEEL_VERSION_MINOR_MASK) << KEEL_VERSION_MINOR_SHIFT) | \
    ((((uint32_t)(patch)) & KEEL_VERSION_PATCH_MASK) << KEEL_VERSION_PATCH_SHIFT) }

#define KEEL_ABI_VERSION KEEL_MAKE_VERSION(0, 1, 0)

static inline KeelVersion keel_make_version(uint32_t major, uint32_t minor, uint32_t patch) {
    KeelVersion v = KEEL_MAKE_VERSION(major, minor, patch);
    return v;
}
static inline uint32_t keel_version_major(KeelVersion v) { return (v._v >> KEEL_VERSION_MAJOR_SHIFT) & KEEL_VERSION_MAJOR_MASK; }
static inline uint32_t keel_version_minor(KeelVersion v) { return (v._v >> KEEL_VERSION_MINOR_SHIFT) & KEEL_VERSION_MINOR_MASK; }
static inline uint32_t keel_version_patch(KeelVersion v) { return (v._v >> KEEL_VERSION_PATCH_SHIFT) & KEEL_VERSION_PATCH_MASK; }

/* same major, and (minor, patch) of `have` >= `want` */
static inline uint8_t keel_version_satisfies(KeelVersion have, KeelVersion want) {
    if (keel_version_major(have) != keel_version_major(want)) return 0;
    return (have._v & 0x003FFFFFu) >= (want._v & 0x003FFFFFu);
}

/* UTF-8, not necessarily NUL-terminated */
typedef struct {
    const char *_ptr;
    uint64_t    _len;
} KeelName;

/* initializer for a string literal; keel_make_name is the expression form */
#define KEEL_MAKE_NAME(lit) { (lit), sizeof(lit) - 1 }

static inline KeelName keel_make_name(const char *ptr, uint64_t len) {
    KeelName n; n._ptr = ptr; n._len = len; return n;
}

/* ids are dense: servers are 0..server_count-1, actions 0..action_count-1 */
typedef struct { uint16_t _sid; } KeelServerId;
typedef struct { uint16_t _sid; uint16_t _aid; } KeelActionId;

#define KEEL_ID_INVALID 0xFFFFu

static inline KeelServerId keel_server_id_invalid(void) { KeelServerId i; i._sid = KEEL_ID_INVALID; return i; }
static inline KeelActionId keel_action_id_invalid(void) { KeelActionId i; i._sid = KEEL_ID_INVALID; i._aid = KEEL_ID_INVALID; return i; }
static inline uint8_t keel_server_id_valid(KeelServerId i) { return i._sid != KEEL_ID_INVALID; }
static inline uint8_t keel_action_id_valid(KeelActionId i) { return i._sid != KEEL_ID_INVALID && i._aid != KEEL_ID_INVALID; }


/* ------------------------------------------------------------------------ */
/* Outcome                                                                  */
/* ------------------------------------------------------------------------ */

typedef struct { int32_t _code; } KeelOutcome;

enum {
    KEEL_OUTCOME_OK                = 0,
    KEEL_OUTCOME_NOT_FOUND     = 1,
    KEEL_OUTCOME_TYPE_MISMATCH = 2,
    KEEL_OUTCOME_INVALID_ARG   = 3,
    KEEL_OUTCOME_BAD_STATE     = 4,
    KEEL_OUTCOME_DUPLICATE     = 5,
    KEEL_OUTCOME_VERSION       = 6,
    KEEL_OUTCOME_OUT_OF_MEMORY = 7,
    KEEL_OUTCOME_UNSUPPORTED   = 8,
    KEEL_OUTCOME_NOT_ALIVE     = 9,   /* server has not completed a lifecycle action */
    KEEL_OUTCOME_VALUE_RANGE   = 10,  /* IR value does not fit the field it is cast to */
    KEEL_OUTCOME_USER_BASE     = 0x10000
};

static inline KeelOutcome keel_outcome(int32_t code) { KeelOutcome o; o._code = code; return o; }
static inline uint8_t keel_ok(KeelOutcome o) { return o._code == KEEL_OUTCOME_OK; }


/* ------------------------------------------------------------------------ */
/* Flags                                                                    */
/* ------------------------------------------------------------------------ */

typedef uint32_t KeelFieldFlags;
typedef uint32_t KeelStructFlags;
typedef uint32_t KeelActionFlags;
typedef uint32_t KeelServerFlags;

#define KEEL_FIELD_FLAG_FLOAT     0x1u
#define KEEL_FIELD_FLAG_SIGNED    0x2u
#define KEEL_FIELD_FLAG_POINTER   0x4u  /* pointer to one element */
#define KEEL_FIELD_FLAG_SLICE     0x8u  /* KeelSlice: pointer + length, elements are `size` bytes */
#define KEEL_FIELD_FLAG_CHAR      0x10u /* elements are text */
#define KEEL_FIELD_FLAG_OPAQUE    0x20u /* footprint is hashed; never interpreted, cast or addressed by IR */

#define KEEL_STRUCT_FLAG_UNNAMED  0x1u  /* no field has a name */

#define KEEL_ACTION_FLAG_READONLY  0x1u
#define KEEL_ACTION_FLAG_LIFECYCLE 0x2u  /* a server is alive after its first one succeeds */

#define KEEL_SERVER_FLAG_HOT_RELOAD      0x1u


/* ------------------------------------------------------------------------ */
/* Struct types                                                             */
/* ------------------------------------------------------------------------ */

typedef struct { uint64_t _v; } KeelTypeHash;

static inline KeelTypeHash keel_type_hash_none(void) { KeelTypeHash h; h._v = 0; return h; }
static inline uint8_t keel_type_hash_is_none(KeelTypeHash h) { return h._v == 0; }
static inline uint8_t keel_type_hash_eq(KeelTypeHash a, KeelTypeHash b) { return a._v == b._v; }

typedef struct {
    void    *_ptr;
    uint64_t _len;
} KeelSlice;

/*
 * A struct is a flat field list. Nested structs are flattened:
 * `struct { struct { int bonjour; } allo; }` has one field named "allo.bonjour",
 * with its offset measured from the start of the outermost struct.
 * size: one element. count: 1 for a single value, N for an inline array.
 */
typedef struct {
    KeelName       name;
    uint64_t       size;
    uint64_t       offset;
    uint32_t       count;
    KeelFieldFlags flags;
} KeelField;

/* zero fields: fully opaque, only size and align matter */
typedef struct {
    const KeelField *fields;
    uint32_t         field_count;
    KeelStructFlags  flags;
    uint64_t         size;
    uint64_t         align;
} KeelStructType;

static inline KeelField keel_field(KeelName name, uint64_t size, uint64_t offset, uint32_t count, KeelFieldFlags flags) {
    KeelField f; f.name = name; f.size = size; f.offset = offset; f.count = count; f.flags = flags; return f;
}

/* bytes the field occupies inside its struct */
static inline uint64_t keel_field_footprint(const KeelField *f) {
    if (f->flags & KEEL_FIELD_FLAG_SLICE)   return sizeof(KeelSlice);
    if (f->flags & KEEL_FIELD_FLAG_POINTER) return sizeof(void *);
    return f->size * f->count;
}

/*
 * Hash: FNV-1a 64 over, little-endian fixed width:
 *   u32 KEEL_HASH_DOMAIN, u64 size, u64 align, u32 field_count,
 *   per field: u32 flags, u64 size, u32 count, u64 offset
 * Names and struct flags are not hashed. Result 0 is remapped to 1.
 */
#define KEEL_HASH_DOMAIN 0x4C454531u

static inline uint64_t keel__fnv(uint64_t h, uint64_t v, unsigned nbytes) {
    for (unsigned i = 0; i < nbytes; i++) {
        h ^= (uint8_t)(v >> (8u * i));
        h *= 0x100000001B3ull;
    }
    return h;
}

static inline KeelTypeHash keel_struct_hash(const KeelStructType *t) {
    KeelTypeHash out = keel_type_hash_none();
    if (!t) return out;
    uint64_t h = 0xCBF29CE484222325ull;
    h = keel__fnv(h, KEEL_HASH_DOMAIN, 4);
    h = keel__fnv(h, t->size, 8);
    h = keel__fnv(h, t->align, 8);
    h = keel__fnv(h, t->field_count, 4);
    for (uint32_t i = 0; i < t->field_count; i++) {
        h = keel__fnv(h, t->fields[i].flags, 4);
        h = keel__fnv(h, t->fields[i].size, 8);
        h = keel__fnv(h, t->fields[i].count, 4);
        h = keel__fnv(h, t->fields[i].offset, 8);
    }
    out._v = h ? h : 1;
    return out;
}


/* ------------------------------------------------------------------------ */
/* Package                                                                  */
/* ------------------------------------------------------------------------ */

typedef struct KeelRuntime KeelRuntime;
typedef struct KeelBuilder KeelBuilder;

typedef void        (*KeelServerUninitFn)(void *server, KeelRuntime *rt);
typedef KeelOutcome (*KeelServerPatchFn) (void *server, KeelRuntime *rt);  /* re-link only; state layout is frozen */
typedef KeelOutcome (*KeelActionFn)      (void *server, KeelRuntime *rt, const void *arg, void *ret);
typedef KeelOutcome (*KeelPackageBuildFn)(KeelBuilder *builder);

typedef struct {
    KeelName              name;
    KeelActionFlags       flags;
    const KeelStructType *arg;   /* NULL = no argument */
    const void           *arg_default;  /* arg-typed value, NULL = zeroed */
    const KeelStructType *ret;   /* NULL = no return */
    KeelActionFn          fn;
} KeelActionManifest;

typedef struct {
    KeelName              name;
    KeelVersion           version;
    KeelServerFlags       flags;
    const KeelStructType *state;
    const void           *state_default;  /* state-typed value, NULL = zeroed */
    KeelServerUninitFn    uninit;
    KeelServerPatchFn     patch;
} KeelServerManifest;

/* a package exports exactly two symbols */
typedef struct {
    KeelVersion abi;          /* first, so it is readable before anything else is trusted */
    uint32_t    struct_size;
    KeelName    name;
    KeelVersion version;
} KeelPackageManifest;

#define KEEL_PACKAGE_SYMBOL "keel_package"  /* const KeelPackageManifest */
#define KEEL_BUILD_SYMBOL   "keel_build"    /* KeelPackageBuildFn */

/*
 * Example package: exactly two exports.
 *
 *   KEEL_EXPORT const KeelPackageManifest keel_package = {
 *       KEEL_ABI_VERSION, sizeof(KeelPackageManifest),
 *       KEEL_MAKE_NAME("game.player"), KEEL_MAKE_VERSION(1, 2, 0)
 *   };
 *
 *   KEEL_EXPORT KeelOutcome keel_build(KeelBuilder *b) {
 *       KeelServerManifest server = { KEEL_MAKE_NAME("player"), KEEL_MAKE_VERSION(1, 0, 0),
 *                                     KEEL_SERVER_FLAG_HOT_RELOAD, &player_type, NULL, NULL, NULL };
 *       KeelActionManifest spawn  = { KEEL_MAKE_NAME("spawn"), KEEL_ACTION_FLAG_LIFECYCLE,
 *                                     NULL, NULL, NULL, player_spawn };
 *       KeelOutcome o;
 *       if (!keel_ok(o = b->begin_server(b, &server))) return o;
 *       if (!keel_ok(o = b->add_action(b, &spawn)))    return o;
 *       return b->end_server(b);
 *   }
 */

#ifdef __cplusplus
#  define KEEL__EXTERN_C extern "C"
#else
#  define KEEL__EXTERN_C
#endif

#if defined(_WIN32)
#  define KEEL_EXPORT KEEL__EXTERN_C __declspec(dllexport)
#else
#  define KEEL_EXPORT KEEL__EXTERN_C __attribute__((visibility("default")))
#endif


/* ------------------------------------------------------------------------ */
/* Runtime                                                                  */
/* ------------------------------------------------------------------------ */

typedef struct {
    KeelName        name;
    KeelVersion     version;
    KeelServerFlags flags;
    KeelTypeHash    state;
    uint32_t        action_count;
} KeelServerInfo;

typedef struct {
    KeelName        name;
    KeelActionFlags flags;
    KeelTypeHash    arg;
    KeelTypeHash    ret;
} KeelActionInfo;

/*
 * IR values are what a console / macro / JSON front end can say, not a layout.
 * The runtime converts them to the field's real type (widen or checked contract).
 */
typedef struct { uint32_t _v; } KeelValueKind;

enum {
    KEEL_VALUE_KIND_BOOL = 0,
    KEEL_VALUE_KIND_I64  = 1,
    KEEL_VALUE_KIND_U64  = 2,
    KEEL_VALUE_KIND_F64  = 3,
    KEEL_VALUE_KIND_STR  = 4    /* targets CHAR arrays and slices */
};

typedef struct {
    KeelValueKind kind;
    union { uint8_t b; int64_t i; uint64_t u; double f; KeelName s; } as;
} KeelScalar;

static inline KeelScalar keel_bool(uint8_t v)      { KeelScalar x; x.kind._v = KEEL_VALUE_KIND_BOOL; x.as.b = v ? 1 : 0; return x; }
static inline KeelScalar keel_i64(int64_t v)       { KeelScalar x; x.kind._v = KEEL_VALUE_KIND_I64;  x.as.i = v; return x; }
static inline KeelScalar keel_u64(uint64_t v)      { KeelScalar x; x.kind._v = KEEL_VALUE_KIND_U64;  x.as.u = v; return x; }
static inline KeelScalar keel_f64(double v)        { KeelScalar x; x.kind._v = KEEL_VALUE_KIND_F64;  x.as.f = v; return x; }
static inline KeelScalar keel_str(KeelName v)      { KeelScalar x; x.kind._v = KEEL_VALUE_KIND_STR;  x.as.s = v; return x; }

/*
 * path : "pos", "pos[1]", "inner.speed", "items[2].hp"
 * a list sets a whole primitive array: path "pos", is_list, values = {1,2,3}
 */
typedef struct {
    KeelName          path;
    const KeelScalar *values;
    uint64_t          count;
    uint8_t           is_list;
} KeelArg;

typedef struct {
    const KeelArg *items;
    uint32_t       count;
} KeelArgList;

typedef KeelServerId (*KeelFindServerFn)(KeelRuntime *rt, KeelName server);
typedef KeelActionId (*KeelFindActionFn)(KeelRuntime *rt, KeelServerId server, KeelName action);

typedef uint32_t           (*KeelServerCountFn)(KeelRuntime *rt);
typedef KeelOutcome        (*KeelServerInfoFn) (KeelRuntime *rt, KeelServerId id, KeelServerInfo *out);
typedef KeelOutcome        (*KeelActionInfoFn) (KeelRuntime *rt, KeelActionId id, KeelActionInfo *out);
typedef const KeelStructType *(*KeelFindTypeFn)(KeelRuntime *rt, KeelTypeHash hash);

/* state pointers are stable from the first successful lifecycle action until uninit */
typedef void       *(*KeelServerStateFn)     (KeelRuntime *rt, KeelServerId id, KeelTypeHash state);
typedef const void *(*KeelServerStateConstFn)(KeelRuntime *rt, KeelServerId id, KeelTypeHash state);

typedef KeelOutcome (*KeelCallPtrFn)(KeelRuntime *rt, KeelActionId action,
                                     KeelTypeHash arg_hash, const void *arg,
                                     KeelTypeHash ret_hash, void *ret);

/* rets: every non-opaque return field, runtime-owned, valid until the next Keel call on this thread. NULL discards. */
typedef KeelOutcome (*KeelCallIrFn)(KeelRuntime *rt, KeelActionId action,
                                    const KeelArg *args, uint32_t arg_count,
                                    KeelArgList *rets);

/* marks a point where no Keel action is running; pending patch sets are applied here, all or nothing */
typedef KeelOutcome (*KeelSafePointFn)(KeelRuntime *rt);

/* copies the message into a per-thread, runtime-owned buffer */
typedef void     (*KeelSetErrorFn) (KeelRuntime *rt, KeelName message);
/* last message set on this thread, valid until the next Keel call on this thread */
typedef KeelName (*KeelLastErrorFn)(KeelRuntime *rt);

struct KeelRuntime {
    uint32_t struct_size;
    void    *ctx;

    KeelFindServerFn        find_server;
    KeelFindActionFn        find_action;

    KeelServerCountFn       server_count;
    KeelServerInfoFn        server_info;
    KeelActionInfoFn        action_info;
    KeelFindTypeFn          find_type;

    KeelServerStateFn       server_state;
    KeelServerStateConstFn  server_state_const;

    KeelCallPtrFn           call_ptr;
    KeelCallIrFn            call_ir;      /* reserved, may be NULL */

    KeelSafePointFn         safe_point;

    KeelSetErrorFn          set_error;
    KeelLastErrorFn         last_error;
};


/* ------------------------------------------------------------------------ */
/* Builder                                                                  */
/* ------------------------------------------------------------------------ */

typedef KeelOutcome (*KeelBeginServerFn)    (KeelBuilder *b, const KeelServerManifest *m);
typedef KeelOutcome (*KeelAddActionFn)      (KeelBuilder *b, const KeelActionManifest *m);
typedef KeelOutcome (*KeelAddDependencyFn)  (KeelBuilder *b, KeelName server, KeelVersion min_version);
typedef KeelOutcome (*KeelEndServerFn)      (KeelBuilder *b);
typedef void        (*KeelBuilderSetErrorFn)(KeelBuilder *b, KeelName message);

struct KeelBuilder {
    uint32_t struct_size;
    void    *ctx;

    KeelBeginServerFn      begin_server;
    KeelAddActionFn        add_action;
    KeelAddDependencyFn    add_dependency;
    KeelEndServerFn        end_server;     /* fails unless >= 1 lifecycle action was added */
    KeelBuilderSetErrorFn  set_error;
};


#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* KEEL_ABI_H */