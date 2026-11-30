#ifndef KEEL_ABI_H
#define KEEL_ABI_H

/*
 * Keel ABI 0.2.0
 *
 * Communication and lifetime layer between an engine runtime and hot-reloadable
 * packages. A package is constant data: servers (runtime-owned state + actions)
 * and the types they use. Actions are called either with raw typed memory
 * (call_ptr) or with IR values (call_ir).
 *
 * Requires C11 or C++11. 64-bit targets only.
 *
 * ========================================================================
 * Conventions (apply to every declaration in this file)
 * ========================================================================
 *
 * C1  Size prefix. Every struct reached through a single pointer starts with
 *     `uint32_t struct_size` (after `KeelVersion abi` for the package manifest
 *     and the runtime table). Fields are only ever appended. A zero field means
 *     "default". Lists of size-prefixed structs are arrays of pointers.
 *     Array elements (KeelField, KeelAttr, KeelEnumValue, KeelDependency,
 *     KeelOutcomeName, KeelArg, KeelScalar) are not size-prefixed and are
 *     frozen for a major version; KeelField grows through attrs instead.
 *
 * C2  Out structs. The caller sets out->struct_size = sizeof(*out) and zeroes
 *     the rest (KEEL_OUT_INIT does both). The runtime writes at most that many
 *     bytes and sets struct_size to what it actually wrote.
 *
 * C3  No implicit padding. Holes are named `_reserved*` and must be zero.
 *
 * C4  Widths. Counts and indices are u32. Byte sizes and offsets are u64.
 *     Strings and slices are { ptr, u64 len }.
 *
 * C5  Errors. A function that can fail returns KeelOutcome and writes results
 *     through out-pointers; out-pointers are untouched on failure. A function
 *     that cannot fail returns its value. No sentinels, no NULL-as-error.
 *
 * C6  Newtypes and helpers. Values whose bits mean more than the integer
 *     (versions, outcomes, ids, hashes) are single-member structs with
 *     `_`-prefixed members; use the helpers. Plain data structs have public
 *     members. Helpers that must work in constant expressions (packing, range
 *     checks, initializers) are macros on raw integers. Helpers that take or
 *     return a newtype, and guaranteed behaviour (hash, version satisfaction,
 *     name equality), are inline functions; this header is their definition.
 *
 * C7  Zero is "none". The all-zero KeelServerId, KeelActionId and KeelTypeHash
 *     mean "none". The runtime never issues a zero id; a real hash of 0 is
 *     remapped to 1.
 *
 * C8  Names. Server, action and enum-value names are identifiers:
 *     [A-Za-z_][A-Za-z0-9_]*. Field names are flattened paths: segments joined
 *     by '.', each an identifier or a decimal (tuple fields), e.g.
 *     "allo.bonjour". Package names are dot-separated identifiers. Server names
 *     are unique across the runtime. Free UTF-8 is only for attribute values.
 *
 * ========================================================================
 * Ownership
 * ========================================================================
 *
 * O1  When the host loads a package, the runtime validates and deep-copies the
 *     whole manifest tree (names, types, defaults, attrs, everything reachable
 *     from keel_package). Nothing in the package image is referenced afterwards
 *     except function pointers.
 *
 * O2  Everything the runtime hands out (names, KeelStructType pointers,
 *     defaults, arrays inside info structs) lives until the runtime is
 *     destroyed.
 *
 * O3  Call results. `ret` is caller memory. Every slice a `ret` value points
 *     to is allocated from the arena passed to the call (actions see it as
 *     ctx->arena). A NULL arena is only valid when the ret type has no slices
 *     (KEEL_STRUCT_FLAG_HAS_SLICE clear); otherwise INVALID_ARG. call_ir
 *     allocates its whole result list in its arena.
 *
 * O4  Memory referenced from server state, including from OPAQUE fields, must
 *     come from rt->alloc or a process-wide allocator, never from a package's
 *     static storage: a reload replaces the package image.
 *
 * ========================================================================
 * Lifecycle
 * ========================================================================
 *
 * L1  A server is REGISTERED once its package is loaded. Its state is allocated
 *     then, initialised from state_default (or zeroed), and its address never
 *     changes until uninit.
 * L2  While REGISTERED only LIFECYCLE actions may be called; anything else
 *     returns NOT_ALIVE. A lifecycle action returns NOT_ALIVE until every
 *     server it depends on is ALIVE.
 * L3  The first successful lifecycle action makes the server ALIVE. Further
 *     lifecycle actions (e.g. a device init after an instance init) are
 *     ordinary as far as Keel is concerned; their mutual order is the server's
 *     business (return BAD_STATE).
 * L4  Packages are never unloaded while the runtime lives. When the runtime is
 *     destroyed, uninit is called on every ALIVE server, in reverse dependency
 *     order.
 *
 * ========================================================================
 * Hot reload
 * ========================================================================
 *
 * R1  The host decides that a package was rebuilt and hands the new image to
 *     the runtime. The reload is applied at safe_point, all or nothing. Before
 *     anything changes the runtime checks that every server of the old image
 *     still exists with the same name and state hash (state layout is frozen),
 *     that every dependency on it is still satisfied, and that each server
 *     still has a lifecycle action. New servers may be added; they start
 *     REGISTERED. Any failure rejects the whole set; nothing changes and
 *     safe_point returns the outcome.
 * R2  Commit. Function pointers are swapped and actions are matched by name: an
 *     action that still exists keeps its KeelActionId; a removed action's id
 *     returns STALE forever (ids are never reused); a changed arg or ret type
 *     makes callers using the old hash fail with TYPE_MISMATCH. State bytes are
 *     not touched; state_default is ignored for existing servers.
 * R3  After commit, patch is called on every server of the reloaded package,
 *     dependencies first. Its only job is to rebuild what the server's own
 *     state holds that points into the package image (function pointers,
 *     vtables, pointers to statics). patch cannot fail: validation already
 *     happened in R1.
 * R4  Ids and state pointers held by anyone stay valid across reloads.
 * R5  The old image is released after every patch has returned.
 *
 * ========================================================================
 * Threads
 * ========================================================================
 *
 * T1  Keel takes no locks around actions. Servers own their synchronisation.
 * T2  By default an action may only be called from the main thread (the one
 *     that created the runtime). KEEL_ACTION_FLAG_ANY_THREAD opts in to any
 *     thread. Checked runtimes return WRONG_THREAD; release runtimes may skip
 *     the check.
 * T3  Discovery and info functions may be called from any thread, except
 *     while safe_point runs.
 * T4  safe_point must be called on the main thread with no action in flight on
 *     any thread. Called from inside an action, it returns BAD_STATE.
 * T5  Actions may call other actions, including on their own server. Keel does
 *     not detect re-entry.
 *
 * ========================================================================
 * Errors
 * ========================================================================
 *
 * E1  Every runtime function that returns a non-OK outcome sets this thread's
 *     error message (possibly to the outcome's name). An action that fails may
 *     call set_error first; its message is kept. Successful calls never touch
 *     the message.
 * E2  last_error returns the latest message on this thread. It stays valid
 *     until the next failure on this thread.
 */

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


/* ------------------------------------------------------------------------ */
/* Version                                                                  */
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
#define KEEL_VERSION_MINOR_PATCH_MASK \
    ((KEEL_VERSION_MINOR_MASK << KEEL_VERSION_MINOR_SHIFT) | \
     (KEEL_VERSION_PATCH_MASK << KEEL_VERSION_PATCH_SHIFT))

/* constant expressions on raw integers (C6) */
#define KEEL_VERSION_FITS(major, minor, patch) \
    ((uint32_t)(major) <= KEEL_VERSION_MAJOR_MASK && \
     (uint32_t)(minor) <= KEEL_VERSION_MINOR_MASK && \
     (uint32_t)(patch) <= KEEL_VERSION_PATCH_MASK)

/* out-of-range parts are truncated: check with KEEL_VERSION_FITS */
#define KEEL_VERSION_PACK(major, minor, patch) \
    (((((uint32_t)(major)) & KEEL_VERSION_MAJOR_MASK) << KEEL_VERSION_MAJOR_SHIFT) | \
     ((((uint32_t)(minor)) & KEEL_VERSION_MINOR_MASK) << KEEL_VERSION_MINOR_SHIFT) | \
     ((((uint32_t)(patch)) & KEEL_VERSION_PATCH_MASK) << KEEL_VERSION_PATCH_SHIFT))

/* initializer; keel_make_version is the expression form */
#define KEEL_MAKE_VERSION(major, minor, patch) { KEEL_VERSION_PACK(major, minor, patch) }

#define KEEL_ABI_VERSION KEEL_MAKE_VERSION(0, 2, 0)

static inline KeelVersion keel_make_version(uint32_t major, uint32_t minor, uint32_t patch) {
    KeelVersion v = KEEL_MAKE_VERSION(major, minor, patch);
    return v;
}
static inline uint32_t keel_version_major(KeelVersion v) { return (v._v >> KEEL_VERSION_MAJOR_SHIFT) & KEEL_VERSION_MAJOR_MASK; }
static inline uint32_t keel_version_minor(KeelVersion v) { return (v._v >> KEEL_VERSION_MINOR_SHIFT) & KEEL_VERSION_MINOR_MASK; }
static inline uint32_t keel_version_patch(KeelVersion v) { return (v._v >> KEEL_VERSION_PATCH_SHIFT) & KEEL_VERSION_PATCH_MASK; }
static inline uint8_t  keel_version_eq(KeelVersion a, KeelVersion b) { return a._v == b._v; }

/* semver: same major and have >= want. For major 0 every minor is breaking,
   so the minor must match too. */
static inline uint8_t keel_version_satisfies(KeelVersion have, KeelVersion want) {
    uint32_t major = keel_version_major(have);
    if (major != keel_version_major(want)) return 0;
    if (major == 0 && keel_version_minor(have) != keel_version_minor(want)) return 0;
    return (have._v & KEEL_VERSION_MINOR_PATCH_MASK) >= (want._v & KEEL_VERSION_MINOR_PATCH_MASK);
}


/* ------------------------------------------------------------------------ */
/* Names and slices                                                         */
/* ------------------------------------------------------------------------ */

/* UTF-8, not necessarily NUL-terminated */
typedef struct {
    const char *ptr;
    uint64_t    len;
} KeelName;

/* initializer for a string literal only: `"" lit ""` rejects pointers at
   compile time. keel_make_name is the expression form. */
#define KEEL_MAKE_NAME(lit) { ("" lit ""), sizeof("" lit "") - 1 }

static inline KeelName keel_make_name(const char *ptr, uint64_t len) {
    KeelName n; n.ptr = ptr; n.len = len; return n;
}
static inline uint8_t keel_name_eq(KeelName a, KeelName b) {
    if (a.len != b.len) return 0;
    for (uint64_t i = 0; i < a.len; i++) if (a.ptr[i] != b.ptr[i]) return 0;
    return 1;
}

/* layout-identical to KeelName; a CHAR slice field holds one of these */
typedef struct {
    void    *ptr;
    uint64_t len;   /* element count, not bytes */
} KeelSlice;


/* ------------------------------------------------------------------------ */
/* Ids                                                                      */
/* ------------------------------------------------------------------------ */

/* Opaque, never zero (C7), never reused for the lifetime of a runtime (R2).
   Not dense: enumerate with server_at / action_at. */
typedef struct { uint16_t _v; } KeelServerId;
typedef struct { uint16_t _server; uint16_t _action; } KeelActionId;

static inline KeelServerId keel_server_id_none(void) { KeelServerId i; i._v = 0; return i; }
static inline KeelActionId keel_action_id_none(void) { KeelActionId i; i._server = 0; i._action = 0; return i; }
static inline uint8_t keel_server_id_is_none(KeelServerId i) { return i._v == 0; }
static inline uint8_t keel_action_id_is_none(KeelActionId i) { return i._action == 0; }
static inline uint8_t keel_server_id_eq(KeelServerId a, KeelServerId b) { return a._v == b._v; }
static inline uint8_t keel_action_id_eq(KeelActionId a, KeelActionId b) { return a._server == b._server && a._action == b._action; }
static inline KeelServerId keel_action_server(KeelActionId a) { KeelServerId s; s._v = a._server; return s; }


/* ------------------------------------------------------------------------ */
/* Outcome                                                                  */
/* ------------------------------------------------------------------------ */

typedef struct { int32_t _code; } KeelOutcome;

#define KEEL_OUTCOME_OK            0
#define KEEL_OUTCOME_NOT_FOUND     1
#define KEEL_OUTCOME_TYPE_MISMATCH 2
#define KEEL_OUTCOME_INVALID_ARG   3
#define KEEL_OUTCOME_BAD_STATE     4
#define KEEL_OUTCOME_DUPLICATE     5
#define KEEL_OUTCOME_VERSION       6
#define KEEL_OUTCOME_OUT_OF_MEMORY 7
#define KEEL_OUTCOME_UNSUPPORTED   8
#define KEEL_OUTCOME_NOT_ALIVE     9   /* L2 */
#define KEEL_OUTCOME_VALUE_RANGE   10  /* IR value does not fit its field */
#define KEEL_OUTCOME_STALE         11  /* action removed by a reload (R2) */
#define KEEL_OUTCOME_WRONG_THREAD  12  /* T2 */
#define KEEL_OUTCOME_USER_BASE     0x10000  /* server-defined codes start here; named per server */

static inline KeelOutcome keel_outcome(int32_t code) { KeelOutcome o; o._code = code; return o; }
static inline int32_t     keel_outcome_code(KeelOutcome o) { return o._code; }
static inline uint8_t     keel_ok(KeelOutcome o) { return o._code == KEEL_OUTCOME_OK; }
static inline uint8_t     keel_outcome_is_user(KeelOutcome o) { return o._code >= KEEL_OUTCOME_USER_BASE; }

/* names of the built-in codes; user codes go through rt->outcome_name */
static inline KeelName keel_outcome_builtin_name(KeelOutcome o) {
    switch (o._code) {
    case KEEL_OUTCOME_OK:            return keel_make_name("ok", 2);
    case KEEL_OUTCOME_NOT_FOUND:     return keel_make_name("not_found", 9);
    case KEEL_OUTCOME_TYPE_MISMATCH: return keel_make_name("type_mismatch", 13);
    case KEEL_OUTCOME_INVALID_ARG:   return keel_make_name("invalid_arg", 11);
    case KEEL_OUTCOME_BAD_STATE:     return keel_make_name("bad_state", 9);
    case KEEL_OUTCOME_DUPLICATE:     return keel_make_name("duplicate", 9);
    case KEEL_OUTCOME_VERSION:       return keel_make_name("version", 7);
    case KEEL_OUTCOME_OUT_OF_MEMORY: return keel_make_name("out_of_memory", 13);
    case KEEL_OUTCOME_UNSUPPORTED:   return keel_make_name("unsupported", 11);
    case KEEL_OUTCOME_NOT_ALIVE:     return keel_make_name("not_alive", 9);
    case KEEL_OUTCOME_VALUE_RANGE:   return keel_make_name("value_range", 11);
    case KEEL_OUTCOME_STALE:         return keel_make_name("stale", 5);
    case KEEL_OUTCOME_WRONG_THREAD:  return keel_make_name("wrong_thread", 12);
    default:                         return keel_make_name("", 0);
    }
}


/* ------------------------------------------------------------------------ */
/* Constants                                                                */
/* ------------------------------------------------------------------------ */

typedef uint32_t KeelFieldKind;
typedef uint32_t KeelFieldShape;
typedef uint32_t KeelStructFlags;
typedef uint32_t KeelActionFlags;
typedef uint32_t KeelServerFlags;
typedef uint32_t KeelServerLife;
typedef uint32_t KeelValueKind;
typedef uint32_t KeelArgFlags;

/* what one element is */
#define KEEL_KIND_BOOL    1u  /* size 1, 0 or 1 */
#define KEEL_KIND_UINT    2u  /* size 1, 2, 4, 8 */
#define KEEL_KIND_SINT    3u  /* size 1, 2, 4, 8 */
#define KEEL_KIND_FLOAT   4u  /* size 4, 8 */
#define KEEL_KIND_CHAR    5u  /* size 1, UTF-8 code unit; arrays and slices of it are text */
#define KEEL_KIND_ENUM    6u  /* size 1, 2, 4, 8; named values on the field */
#define KEEL_KIND_OPAQUE  7u  /* any size; never interpreted, converted or addressed by IR.
                                 Everything Keel does not describe is OPAQUE: arrays,
                                 pointers or slices of structs, handles, unions... */

/* how the elements are held. POINTER and SLICE require count 1 and a kind
   other than OPAQUE. */
#define KEEL_SHAPE_INLINE  0u  /* `count` contiguous elements in place */
#define KEEL_SHAPE_POINTER 1u  /* pointer to one element */
#define KEEL_SHAPE_SLICE   2u  /* KeelSlice of contiguous elements */

/* computed by the runtime on its copy; ignored on input */
#define KEEL_STRUCT_FLAG_HAS_SLICE   0x1u
#define KEEL_STRUCT_FLAG_HAS_POINTER 0x2u
#define KEEL_STRUCT_FLAG_HAS_OPAQUE  0x4u

#define KEEL_ACTION_FLAG_READONLY   0x1u  /* does not modify state; must not write through `state` */
#define KEEL_ACTION_FLAG_LIFECYCLE  0x2u  /* L1..L3 */
#define KEEL_ACTION_FLAG_ANY_THREAD 0x4u  /* T2; default is main thread only */

#define KEEL_SERVER_FLAG_HOT_RELOAD 0x1u

#define KEEL_SERVER_LIFE_REGISTERED 1u
#define KEEL_SERVER_LIFE_ALIVE      2u

#define KEEL_VALUE_KIND_BOOL 1u
#define KEEL_VALUE_KIND_I64  2u
#define KEEL_VALUE_KIND_U64  3u
#define KEEL_VALUE_KIND_F64  4u
#define KEEL_VALUE_KIND_STR  5u

#define KEEL_ARG_FLAG_LIST 0x1u  /* values set a whole INLINE array or SLICE */


/* ------------------------------------------------------------------------ */
/* Scalars and attributes                                                   */
/* ------------------------------------------------------------------------ */

typedef struct {
    KeelValueKind kind;
    uint32_t      _reserved;
    union { uint8_t b; int64_t i; uint64_t u; double f; KeelName s; } v;
} KeelScalar;

static inline KeelScalar keel_bool(uint8_t x)  { KeelScalar s; s.kind = KEEL_VALUE_KIND_BOOL; s._reserved = 0; s.v.s = keel_make_name(0, 0); s.v.b = x ? 1 : 0; return s; }
static inline KeelScalar keel_i64(int64_t x)   { KeelScalar s; s.kind = KEEL_VALUE_KIND_I64;  s._reserved = 0; s.v.s = keel_make_name(0, 0); s.v.i = x; return s; }
static inline KeelScalar keel_u64(uint64_t x)  { KeelScalar s; s.kind = KEEL_VALUE_KIND_U64;  s._reserved = 0; s.v.s = keel_make_name(0, 0); s.v.u = x; return s; }
static inline KeelScalar keel_f64(double x)    { KeelScalar s; s.kind = KEEL_VALUE_KIND_F64;  s._reserved = 0; s.v.s = keel_make_name(0, 0); s.v.f = x; return s; }
static inline KeelScalar keel_str(KeelName x)  { KeelScalar s; s.kind = KEEL_VALUE_KIND_STR;  s._reserved = 0; s.v.s = x; return s; }

/*
 * Free-form metadata for tooling; never hashed, never affects calls.
 * Well-known keys: "doc" (STR), "min" / "max" (number), "unit" (STR),
 * "hidden" (BOOL: console and inspector skip it).
 */
typedef struct {
    KeelName   key;
    KeelScalar value;
} KeelAttr;


/* ------------------------------------------------------------------------ */
/* Struct types                                                             */
/* ------------------------------------------------------------------------ */

/* `bits` is the field's raw value zero-extended to 64 bits
   (an i8 enum value of -1 is 0xFF) */
typedef struct {
    KeelName name;
    uint64_t bits;
} KeelEnumValue;

/*
 * A struct is a flat field list. Nested structs are flattened:
 * `struct { struct { int bonjour; } allo; }` has one field named "allo.bonjour",
 * with its offset measured from the start of the outermost struct.
 * size: one element. count: 1 for a single value, N for an inline array.
 */
typedef struct {
    KeelName             name;          /* C8 */
    uint64_t             offset;
    uint64_t             size;
    uint32_t             count;         /* INLINE: >= 1; POINTER / SLICE: 1 */
    KeelFieldKind        kind;
    KeelFieldShape       shape;
    uint32_t             value_count;   /* ENUM: number of named values, else 0 */
    const KeelEnumValue *values;        /* ENUM, else NULL */
    const KeelAttr      *attrs;
    uint32_t             attr_count;
    uint32_t             _reserved;
} KeelField;

/*
 * Validated when the package is loaded (INVALID_ARG otherwise): fields sorted
 * by offset, no overlap, every footprint inside `size`, sizes legal for their
 * kind, shapes legal for their kind, field names unique (C8), enum names and
 * values unique within a field.
 * Zero fields: fully opaque, only size and align matter.
 */
typedef struct {
    uint32_t         struct_size;
    KeelStructFlags  flags;            /* runtime-computed */
    KeelName         name;             /* display only, not hashed */
    const KeelField *fields;
    uint32_t         field_count;
    uint32_t         _reserved0;
    uint64_t         size;
    uint64_t         align;
    const KeelAttr  *attrs;
    uint32_t         attr_count;
    uint32_t         _reserved1;
} KeelStructType;

/* bytes the field occupies inside its struct */
static inline uint64_t keel_field_footprint(const KeelField *f) {
    if (f->shape == KEEL_SHAPE_SLICE)   return sizeof(KeelSlice);
    if (f->shape == KEEL_SHAPE_POINTER) return sizeof(void *);
    return f->size * f->count;
}

typedef struct { uint64_t _v; } KeelTypeHash;

static inline KeelTypeHash keel_type_hash_none(void) { KeelTypeHash h; h._v = 0; return h; }
static inline uint8_t keel_type_hash_is_none(KeelTypeHash h) { return h._v == 0; }
static inline uint8_t keel_type_hash_eq(KeelTypeHash a, KeelTypeHash b) { return a._v == b._v; }

/*
 * Hash: FNV-1a 64. Integers little-endian fixed width; a string is u64 len
 * followed by its bytes.
 *
 *   u32 KEEL_HASH_DOMAIN, u64 size, u64 align, u32 field_count,
 *   per field: str name, u64 offset, u64 size, u32 count, u32 kind, u32 shape,
 *              u32 value_count, per value: str name, u64 bits
 *
 * Field and enum-value names are hashed: {x, y} and {r, g} are different types.
 * Not hashed: the type name, attrs, defaults, struct flags.
 * Offsets are hashed, so hashes are per-platform: never persist them.
 * Result 0 is remapped to 1 (C7).
 */
#define KEEL_HASH_DOMAIN     0x4B454C32u  /* "KEL2" */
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

static inline KeelTypeHash keel_struct_hash(const KeelStructType *t) {
    KeelTypeHash out = keel_type_hash_none();
    if (!t) return out;
    uint64_t h = KEEL_IMPL_FNV_OFFSET;
    h = keel_impl_fnv(h, KEEL_HASH_DOMAIN, 4);
    h = keel_impl_fnv(h, t->size, 8);
    h = keel_impl_fnv(h, t->align, 8);
    h = keel_impl_fnv(h, t->field_count, 4);
    for (uint32_t i = 0; i < t->field_count; i++) {
        const KeelField *f = &t->fields[i];
        h = keel_impl_fnv_name(h, f->name);
        h = keel_impl_fnv(h, f->offset, 8);
        h = keel_impl_fnv(h, f->size, 8);
        h = keel_impl_fnv(h, f->count, 4);
        h = keel_impl_fnv(h, f->kind, 4);
        h = keel_impl_fnv(h, f->shape, 4);
        h = keel_impl_fnv(h, f->value_count, 4);
        for (uint32_t v = 0; v < f->value_count; v++) {
            h = keel_impl_fnv_name(h, f->values[v].name);
            h = keel_impl_fnv(h, f->values[v].bits, 8);
        }
    }
    out._v = h ? h : 1;
    return out;
}


/* ------------------------------------------------------------------------ */
/* Package                                                                  */
/* ------------------------------------------------------------------------ */

typedef struct KeelRuntime KeelRuntime;
typedef struct KeelArena   KeelArena;    /* runtime-owned bump allocator */

/* what an action knows about the call it is serving */
typedef struct {
    uint32_t     struct_size;
    KeelActionId action;       /* keel_action_server(action) is the server */
    KeelRuntime *rt;
    KeelArena   *arena;        /* O3: allocate ret's slices here; NULL if the caller passed none */
} KeelCallCtx;

typedef void        (*KeelServerUninitFn)(void *state, KeelRuntime *rt);  /* L4 */
typedef void        (*KeelServerPatchFn) (void *state, KeelRuntime *rt);  /* R3 */
typedef KeelOutcome (*KeelActionFn)      (void *state, const KeelCallCtx *ctx, const void *arg, void *ret);

typedef struct {
    KeelName    server;
    KeelVersion min_version;
    uint32_t    _reserved;
} KeelDependency;

/* names a server-defined outcome code (>= KEEL_OUTCOME_USER_BASE) */
typedef struct {
    KeelOutcome code;
    uint32_t    _reserved;
    KeelName    name;
} KeelOutcomeName;

typedef struct {
    uint32_t              struct_size;
    KeelActionFlags       flags;
    KeelName              name;
    const KeelStructType *arg;           /* NULL = no argument */
    const void           *arg_default;   /* arg-typed value; NULL = zeroed */
    const KeelStructType *ret;           /* NULL = no return */
    KeelActionFn          fn;
    const KeelAttr       *attrs;
    uint32_t              attr_count;
    uint32_t              _reserved;
} KeelActionManifest;

typedef struct {
    uint32_t                         struct_size;
    KeelServerFlags                  flags;
    KeelName                         name;
    KeelVersion                      version;
    uint32_t                         _reserved0;
    const KeelStructType            *state;
    const void                      *state_default;   /* state-typed value; NULL = zeroed */
    KeelServerUninitFn               uninit;          /* NULL = nothing to do */
    KeelServerPatchFn                patch;           /* NULL = nothing to rebuild */
    const KeelActionManifest *const *actions;         /* at least one LIFECYCLE */
    uint32_t                         action_count;
    uint32_t                         dependency_count;
    const KeelDependency            *dependencies;
    const KeelOutcomeName           *outcomes;
    uint32_t                         outcome_count;
    uint32_t                         _reserved1;
    const KeelAttr                  *attrs;
    uint32_t                         attr_count;
    uint32_t                         _reserved2;
} KeelServerManifest;

/* the only symbol a package exports */
typedef struct {
    KeelVersion                      abi;          /* first, so it is readable before anything else is trusted */
    uint32_t                         struct_size;
    KeelName                         name;
    KeelVersion                      version;
    uint32_t                         _reserved0;
    const KeelServerManifest *const *servers;
    uint32_t                         server_count;
    uint32_t                         _reserved1;
} KeelPackageManifest;

#define KEEL_PACKAGE_SYMBOL "keel_package"  /* const KeelPackageManifest */

#define KEEL_COUNT_OF(array) ((uint32_t)(sizeof(array) / sizeof((array)[0])))

/*
 * Example package (C11):
 *
 *   static const KeelActionManifest player_spawn_action = {
 *       .struct_size = sizeof(KeelActionManifest), .flags = KEEL_ACTION_FLAG_LIFECYCLE,
 *       .name = KEEL_MAKE_NAME("spawn"), .fn = player_spawn,
 *   };
 *   static const KeelActionManifest *const player_actions[] = { &player_spawn_action };
 *   static const KeelDependency player_deps[] = { { KEEL_MAKE_NAME("gpu"), KEEL_MAKE_VERSION(0, 3, 0), 0 } };
 *
 *   static const KeelServerManifest player_server = {
 *       .struct_size = sizeof(KeelServerManifest), .flags = KEEL_SERVER_FLAG_HOT_RELOAD,
 *       .name = KEEL_MAKE_NAME("player"), .version = KEEL_MAKE_VERSION(1, 0, 0),
 *       .state = &player_type,
 *       .actions = player_actions, .action_count = KEEL_COUNT_OF(player_actions),
 *       .dependencies = player_deps, .dependency_count = KEEL_COUNT_OF(player_deps),
 *   };
 *   static const KeelServerManifest *const servers[] = { &player_server };
 *
 *   KEEL_EXPORT const KeelPackageManifest keel_package = {
 *       .abi = KEEL_ABI_VERSION, .struct_size = sizeof(KeelPackageManifest),
 *       .name = KEEL_MAKE_NAME("game.player"), .version = KEEL_MAKE_VERSION(1, 2, 0),
 *       .servers = servers, .server_count = KEEL_COUNT_OF(servers),
 *   };
 */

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


/* ------------------------------------------------------------------------ */
/* Runtime: info structs (C2)                                               */
/* ------------------------------------------------------------------------ */

/* `KeelServerInfo info = KEEL_OUT_INIT(KeelServerInfo);` */
#if !defined(__cplusplus) || __cplusplus >= 202002L
#  define KEEL_OUT_INIT(type) { .struct_size = sizeof(type) }
#else
#  define KEEL_OUT_INIT(type) { sizeof(type) }
#endif

typedef struct {
    uint32_t        struct_size;
    KeelServerFlags flags;
    KeelName        name;
    KeelName        package;
    KeelVersion     version;
    KeelServerLife  life;
    KeelTypeHash    state;
    const void     *state_default;    /* NULL = zeroed */
    uint32_t        action_count;
    uint32_t        dependency_count;
    uint32_t        outcome_count;
    uint32_t        _reserved;
} KeelServerInfo;

typedef struct {
    uint32_t        struct_size;
    KeelActionFlags flags;
    KeelName        name;
    KeelTypeHash    arg;              /* none = no argument */
    KeelTypeHash    ret;              /* none = no return */
    const void     *arg_default;      /* NULL = zeroed */
    const KeelAttr *attrs;
    uint32_t        attr_count;
    uint32_t        _reserved;
} KeelActionInfo;

typedef struct {
    uint32_t     struct_size;
    KeelServerId server;              /* resolved */
    uint16_t     _reserved0;
    KeelName     name;
    KeelVersion  min_version;
    uint32_t     _reserved1;
} KeelDependencyInfo;


/* ------------------------------------------------------------------------ */
/* Runtime: IR                                                              */
/* ------------------------------------------------------------------------ */

/*
 * IR values are what a console, macro or JSON front end can say; the runtime
 * converts them to and from the field's real type.
 *
 * Path:   path  := name ('[' index ']')?
 *         name  := a field name exactly as declared (C8), e.g. "allo.bonjour"
 *         index := decimal, < count (INLINE) or < len (SLICE)
 * OPAQUE and POINTER fields cannot be addressed (INVALID_ARG).
 *
 * A single value (flags 0, count 1) sets one element. A list
 * (KEEL_ARG_FLAG_LIST) sets a whole INLINE array (count must equal the field's
 * count) or a whole SLICE (any count; elements are allocated in the call's
 * arena). Unset fields take the action's arg_default. Setting the same element
 * twice: the last one wins.
 *
 * Conversions (anything not listed is TYPE_MISMATCH):
 *   BOOL    <- BOOL; I64/U64 equal to 0 or 1
 *   UINT    <- U64, I64 in range; F64 that is integral and in range
 *   SINT    <- I64, U64 in range; F64 that is integral and in range
 *   FLOAT   <- F64 (to f32: rounded to nearest; VALUE_RANGE if a finite value
 *              becomes infinite); I64/U64 (rounded to nearest)
 *   ENUM    <- STR naming a value; I64/U64 whose bits equal a value
 *   CHAR[N] <- STR of at most N bytes, rest zero-filled (no NUL is required)
 *   CHAR slice <- STR, copied into the arena
 * Out of range is VALUE_RANGE, never a silent truncation.
 *
 * Results: one entry per field that is not OPAQUE or POINTER, in field order.
 * INLINE arrays with count > 1 and SLICEs come back as lists, except CHAR
 * text, which is one STR (inline: up to the first NUL or N bytes).
 * BOOL -> BOOL, UINT -> U64, SINT -> I64, FLOAT -> F64,
 * ENUM -> STR when the value has a name, else U64 of its bits.
 */
typedef struct {
    KeelName          path;
    const KeelScalar *values;
    uint64_t          count;
    KeelArgFlags      flags;
    uint32_t          _reserved;
} KeelArg;

typedef struct {
    const KeelArg *items;
    uint32_t       count;
    uint32_t       _reserved;
} KeelArgList;


/* ------------------------------------------------------------------------ */
/* Runtime                                                                  */
/* ------------------------------------------------------------------------ */

/* discovery: indices are dense 0..count-1 at the time of the call; ids are opaque */
typedef uint32_t    (*KeelServerCountFn)  (KeelRuntime *rt);
typedef KeelOutcome (*KeelServerAtFn)     (KeelRuntime *rt, uint32_t index, KeelServerId *out);
typedef KeelOutcome (*KeelActionAtFn)     (KeelRuntime *rt, KeelServerId server, uint32_t index, KeelActionId *out);
typedef KeelOutcome (*KeelDependencyAtFn) (KeelRuntime *rt, KeelServerId server, uint32_t index, KeelDependencyInfo *out);
typedef KeelOutcome (*KeelFindServerFn)   (KeelRuntime *rt, KeelName name, KeelServerId *out);
typedef KeelOutcome (*KeelFindActionFn)   (KeelRuntime *rt, KeelServerId server, KeelName name, KeelActionId *out);

/* info */
typedef KeelOutcome (*KeelServerInfoFn)   (KeelRuntime *rt, KeelServerId id, KeelServerInfo *out);
typedef KeelOutcome (*KeelActionInfoFn)   (KeelRuntime *rt, KeelActionId id, KeelActionInfo *out);
typedef KeelOutcome (*KeelFindTypeFn)     (KeelRuntime *rt, KeelTypeHash hash, const KeelStructType **out);
/* built-in codes ignore `server`; user codes are looked up in that server's table */
typedef KeelOutcome (*KeelOutcomeNameFn)  (KeelRuntime *rt, KeelServerId server, KeelOutcome code, KeelName *out);

/* state: address fixed from registration until uninit (L1, R4).
   Mutable access requires ALIVE; const access also works while REGISTERED. */
typedef KeelOutcome (*KeelServerStateFn)     (KeelRuntime *rt, KeelServerId id, KeelTypeHash state, void **out);
typedef KeelOutcome (*KeelServerStateConstFn)(KeelRuntime *rt, KeelServerId id, KeelTypeHash state, const void **out);

/* calls. ret == NULL discards the result. arena: O3. */
typedef KeelOutcome (*KeelCallPtrFn)(KeelRuntime *rt, KeelActionId action,
                                     KeelTypeHash arg_hash, const void *arg,
                                     KeelTypeHash ret_hash, void *ret,
                                     KeelArena *arena);
/* args may be NULL (all defaults). rets == NULL discards; otherwise arena is required. */
typedef KeelOutcome (*KeelCallIrFn)(KeelRuntime *rt, KeelActionId action,
                                    const KeelArgList *args,
                                    KeelArena *arena, KeelArgList *rets);

/* memory: rt->alloc is the allocator for anything state refers to (O4) */
typedef KeelOutcome (*KeelAllocFn)       (KeelRuntime *rt, uint64_t size, uint64_t align, void **out);
typedef void        (*KeelFreeFn)        (KeelRuntime *rt, void *ptr, uint64_t size, uint64_t align);
typedef KeelOutcome (*KeelArenaCreateFn) (KeelRuntime *rt, KeelArena **out);
typedef KeelOutcome (*KeelArenaAllocFn)  (KeelRuntime *rt, KeelArena *arena, uint64_t size, uint64_t align, void **out);
typedef void        (*KeelArenaResetFn)  (KeelRuntime *rt, KeelArena *arena);
typedef void        (*KeelArenaDestroyFn)(KeelRuntime *rt, KeelArena *arena);

/* R1..R5, T4 */
typedef KeelOutcome (*KeelSafePointFn)(KeelRuntime *rt);

/* E1, E2 */
typedef void     (*KeelSetErrorFn) (KeelRuntime *rt, KeelName message);
typedef KeelName (*KeelLastErrorFn)(KeelRuntime *rt);

struct KeelRuntime {
    KeelVersion abi;
    uint32_t    struct_size;
    void       *ctx;

    KeelServerCountFn       server_count;
    KeelServerAtFn          server_at;
    KeelActionAtFn          action_at;
    KeelDependencyAtFn      dependency_at;
    KeelFindServerFn        find_server;
    KeelFindActionFn        find_action;

    KeelServerInfoFn        server_info;
    KeelActionInfoFn        action_info;
    KeelFindTypeFn          find_type;
    KeelOutcomeNameFn       outcome_name;

    KeelServerStateFn       server_state;
    KeelServerStateConstFn  server_state_const;

    KeelCallPtrFn           call_ptr;
    KeelCallIrFn            call_ir;

    KeelAllocFn             alloc;
    KeelFreeFn              free;
    KeelArenaCreateFn       arena_create;
    KeelArenaAllocFn        arena_alloc;
    KeelArenaResetFn        arena_reset;
    KeelArenaDestroyFn      arena_destroy;

    KeelSafePointFn         safe_point;

    KeelSetErrorFn          set_error;
    KeelLastErrorFn         last_error;
};

/* does a size-prefixed table or struct carry `member`? e.g. KEEL_HAS(rt, KeelRuntime, call_ir) */
#define KEEL_HAS(ptr, type, member) \
    ((uint64_t)(ptr)->struct_size >= offsetof(type, member) + sizeof(((type *)0)->member))


/* ------------------------------------------------------------------------ */
/* Frozen layouts (64-bit). Mirrors in other languages must match these.    */
/* ------------------------------------------------------------------------ */

KEEL_STATIC_ASSERT(sizeof(KeelVersion)         ==   4, "KeelVersion");
KEEL_STATIC_ASSERT(sizeof(KeelName)            ==  16, "KeelName");
KEEL_STATIC_ASSERT(sizeof(KeelSlice)           ==  16, "KeelSlice");
KEEL_STATIC_ASSERT(sizeof(KeelServerId)        ==   2, "KeelServerId");
KEEL_STATIC_ASSERT(sizeof(KeelActionId)        ==   4, "KeelActionId");
KEEL_STATIC_ASSERT(sizeof(KeelOutcome)         ==   4, "KeelOutcome");
KEEL_STATIC_ASSERT(sizeof(KeelTypeHash)        ==   8, "KeelTypeHash");
KEEL_STATIC_ASSERT(sizeof(KeelScalar)          ==  24, "KeelScalar");
KEEL_STATIC_ASSERT(sizeof(KeelAttr)            ==  40, "KeelAttr");
KEEL_STATIC_ASSERT(sizeof(KeelEnumValue)       ==  24, "KeelEnumValue");
KEEL_STATIC_ASSERT(sizeof(KeelField)           ==  72, "KeelField");
KEEL_STATIC_ASSERT(sizeof(KeelStructType)      ==  72, "KeelStructType");
KEEL_STATIC_ASSERT(sizeof(KeelCallCtx)         ==  24, "KeelCallCtx");
KEEL_STATIC_ASSERT(sizeof(KeelDependency)      ==  24, "KeelDependency");
KEEL_STATIC_ASSERT(sizeof(KeelOutcomeName)     ==  24, "KeelOutcomeName");
KEEL_STATIC_ASSERT(sizeof(KeelActionManifest)  ==  72, "KeelActionManifest");
KEEL_STATIC_ASSERT(sizeof(KeelServerManifest)  == 120, "KeelServerManifest");
KEEL_STATIC_ASSERT(sizeof(KeelPackageManifest) ==  48, "KeelPackageManifest");
KEEL_STATIC_ASSERT(sizeof(KeelServerInfo)      ==  80, "KeelServerInfo");
KEEL_STATIC_ASSERT(sizeof(KeelActionInfo)      ==  64, "KeelActionInfo");
KEEL_STATIC_ASSERT(sizeof(KeelDependencyInfo)  ==  32, "KeelDependencyInfo");
KEEL_STATIC_ASSERT(sizeof(KeelArg)             ==  40, "KeelArg");
KEEL_STATIC_ASSERT(sizeof(KeelArgList)         ==  16, "KeelArgList");
KEEL_STATIC_ASSERT(offsetof(KeelPackageManifest, abi) == 0, "abi must be first");
KEEL_STATIC_ASSERT(offsetof(KeelRuntime, abi)         == 0, "abi must be first");


#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* KEEL_ABI_H */