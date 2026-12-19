#ifndef KEEL_H
#define KEEL_H

#ifdef __cplusplus
#  error "keel.h is for C; use keel.hpp in C++"
#endif
#if !defined(__STDC_VERSION__) || __STDC_VERSION__ < 201112L
#  error "keel.h needs C11"
#endif

#include "keel_abi.h"
#include <stdbool.h>

#if defined(__GNUC__) || defined(__clang__)
#  define KEEL__TYPEOF(x) __typeof__(x)
#  define KEEL__UNUSED __attribute__((unused))
#elif defined(_MSC_VER) && _MSC_VER >= 1939
#  define KEEL__TYPEOF(x) __typeof__(x)
#  define KEEL__UNUSED
#elif __STDC_VERSION__ >= 202311L
#  define KEEL__TYPEOF(x) typeof(x)
#  define KEEL__UNUSED [[maybe_unused]]
#else
#  error "keel.h needs __typeof__ (GCC, Clang, MSVC 17.9+) or C23"
#endif


/* ################################################################################ */
/* # NAMES && VERSIONS                                                            # */
/* ################################################################################ */

#define KEEL_NAME_INIT(lit) { ("" lit ""), sizeof("" lit "") - 1 }
#define keel_name(lit) ((KeelName)KEEL_NAME_INIT(lit))

static inline KeelName keel_cstr(const char *s) {
    KeelName n = { s, 0 };
    while (s && s[n.len]) n.len++;
    return n;
}

static inline KeelVersion keel_version(uint32_t major, uint32_t minor, uint32_t patch) {
    KeelVersion v = KEEL_MAKE_VERSION(major, minor, patch);
    return v;
}


/* ################################################################################ */
/* # PREPROCESSOR                                                                 # */
/* ################################################################################ */

#define KEEL__CAT(a, b) KEEL__CAT_(a, b)
#define KEEL__CAT_(a, b) a##b
#define KEEL__UNPACK(...) __VA_ARGS__
#define KEEL__FIRST(a, ...) a
#define KEEL__SECOND(a, b, ...) b
#define KEEL__SECOND_(...) KEEL__SECOND(__VA_ARGS__)
#define KEEL__IF(c) KEEL__CAT(KEEL__IF_, c)
#define KEEL__IF_0(t, f) f
#define KEEL__IF_1(t, f) t
#define KEEL__IS_PAREN(...) KEEL__SECOND_(KEEL__IS_PAREN_P __VA_ARGS__, 0, ~)
#define KEEL__IS_PAREN_P(...) ~, 1
#define KEEL__VOID_void ~, 1
#define KEEL__IS_VOID(T) KEEL__SECOND_(KEEL__CAT(KEEL__VOID_, T), 0, ~)
#define KEEL__IF_VOID(T) KEEL__IF(KEEL__IS_VOID(T))
#define KEEL__ZERO_0 ~, 1
#define KEEL__IS_ZERO(x) KEEL__SECOND_(KEEL__CAT(KEEL__ZERO_, x), 0, ~)
#define KEEL__PARENS ()

/* A row type naming a struct with its own `keel_<T>()` row list is nested */
#define KEEL__NESTED(type) KEEL__IS_PAREN(keel_ ## type ())
#define KEEL__SLICE_KEEL_SLICE(E) ~, 1
#define KEEL__SLICE_ELEM_KEEL_SLICE(E) E
#define KEEL__IS_SLICE(type) KEEL__SECOND_(KEEL__SLICE_ ## type, 0, ~)
#define KEEL__OPAQUE_KEEL_OPAQUE(T) ~, 1
#define KEEL__OPAQUE_TYPE_KEEL_OPAQUE(T) T
#define KEEL__IS_OPAQUE(type) KEEL__SECOND_(KEEL__OPAQUE_ ## type, 0, ~)

/* One map per nesting level: a level can't re-enter its own macros */
#define KEEL__EVALA(...) KEEL__EVALA4(KEEL__EVALA4(KEEL__EVALA4(KEEL__EVALA4(__VA_ARGS__))))
#define KEEL__EVALA4(...) KEEL__EVALA3(KEEL__EVALA3(KEEL__EVALA3(KEEL__EVALA3(__VA_ARGS__))))
#define KEEL__EVALA3(...) KEEL__EVALA2(KEEL__EVALA2(KEEL__EVALA2(KEEL__EVALA2(__VA_ARGS__))))
#define KEEL__EVALA2(...) KEEL__EVALA1(KEEL__EVALA1(KEEL__EVALA1(KEEL__EVALA1(__VA_ARGS__))))
#define KEEL__EVALA1(...) __VA_ARGS__
#define KEEL__MAPA(f, d, ...) __VA_OPT__(KEEL__EVALA(KEEL__MAPA_(f, d, __VA_ARGS__)))
#define KEEL__MAPA_(f, d, x, ...) f(d, x) __VA_OPT__(KEEL__MAPA_AGAIN KEEL__PARENS (f, d, __VA_ARGS__))
#define KEEL__MAPA_AGAIN() KEEL__MAPA_
#define KEEL__APPLYA(m, ...) KEEL__APPLYA_(m, __VA_ARGS__)
#define KEEL__APPLYA_(m, ...) m(__VA_ARGS__)
#define KEEL__EVALB(...) KEEL__EVALB4(KEEL__EVALB4(KEEL__EVALB4(KEEL__EVALB4(__VA_ARGS__))))
#define KEEL__EVALB4(...) KEEL__EVALB3(KEEL__EVALB3(KEEL__EVALB3(KEEL__EVALB3(__VA_ARGS__))))
#define KEEL__EVALB3(...) KEEL__EVALB2(KEEL__EVALB2(KEEL__EVALB2(KEEL__EVALB2(__VA_ARGS__))))
#define KEEL__EVALB2(...) KEEL__EVALB1(KEEL__EVALB1(KEEL__EVALB1(KEEL__EVALB1(__VA_ARGS__))))
#define KEEL__EVALB1(...) __VA_ARGS__
#define KEEL__MAPB(f, d, ...) __VA_OPT__(KEEL__EVALB(KEEL__MAPB_(f, d, __VA_ARGS__)))
#define KEEL__MAPB_(f, d, x, ...) f(d, x) __VA_OPT__(KEEL__MAPB_AGAIN KEEL__PARENS (f, d, __VA_ARGS__))
#define KEEL__MAPB_AGAIN() KEEL__MAPB_
#define KEEL__APPLYB(m, ...) KEEL__APPLYB_(m, __VA_ARGS__)
#define KEEL__APPLYB_(m, ...) m(__VA_ARGS__)
#define KEEL__EVALC(...) KEEL__EVALC4(KEEL__EVALC4(KEEL__EVALC4(KEEL__EVALC4(__VA_ARGS__))))
#define KEEL__EVALC4(...) KEEL__EVALC3(KEEL__EVALC3(KEEL__EVALC3(KEEL__EVALC3(__VA_ARGS__))))
#define KEEL__EVALC3(...) KEEL__EVALC2(KEEL__EVALC2(KEEL__EVALC2(KEEL__EVALC2(__VA_ARGS__))))
#define KEEL__EVALC2(...) KEEL__EVALC1(KEEL__EVALC1(KEEL__EVALC1(KEEL__EVALC1(__VA_ARGS__))))
#define KEEL__EVALC1(...) __VA_ARGS__
#define KEEL__MAPC(f, d, ...) __VA_OPT__(KEEL__EVALC(KEEL__MAPC_(f, d, __VA_ARGS__)))
#define KEEL__MAPC_(f, d, x, ...) f(d, x) __VA_OPT__(KEEL__MAPC_AGAIN KEEL__PARENS (f, d, __VA_ARGS__))
#define KEEL__MAPC_AGAIN() KEEL__MAPC_
#define KEEL__APPLYC(m, ...) KEEL__APPLYC_(m, __VA_ARGS__)
#define KEEL__APPLYC_(m, ...) m(__VA_ARGS__)
#define KEEL__EVALD(...) KEEL__EVALD4(KEEL__EVALD4(KEEL__EVALD4(KEEL__EVALD4(__VA_ARGS__))))
#define KEEL__EVALD4(...) KEEL__EVALD3(KEEL__EVALD3(KEEL__EVALD3(KEEL__EVALD3(__VA_ARGS__))))
#define KEEL__EVALD3(...) KEEL__EVALD2(KEEL__EVALD2(KEEL__EVALD2(KEEL__EVALD2(__VA_ARGS__))))
#define KEEL__EVALD2(...) KEEL__EVALD1(KEEL__EVALD1(KEEL__EVALD1(KEEL__EVALD1(__VA_ARGS__))))
#define KEEL__EVALD1(...) __VA_ARGS__
#define KEEL__MAPD(f, d, ...) __VA_OPT__(KEEL__EVALD(KEEL__MAPD_(f, d, __VA_ARGS__)))
#define KEEL__MAPD_(f, d, x, ...) f(d, x) __VA_OPT__(KEEL__MAPD_AGAIN KEEL__PARENS (f, d, __VA_ARGS__))
#define KEEL__MAPD_AGAIN() KEEL__MAPD_
#define KEEL__APPLYD(m, ...) KEEL__APPLYD_(m, __VA_ARGS__)
#define KEEL__APPLYD_(m, ...) m(__VA_ARGS__)


/* ################################################################################ */
/* # FIELD CLASSIFICATION                                                         # */
/* ################################################################################ */

#define KEEL__REQUIRE(ok, reason) (0 * sizeof(struct { char reason[(ok) ? 1 : -1]; }))

#define KEEL__SCALARS(B, S, U, F) \
    _Bool: B, \
    signed char: S, short: S, int: S, long: S, long long: S, \
    unsigned char: U, unsigned short: U, unsigned int: U, unsigned long: U, unsigned long long: U, \
    float: F, double: F

/* x is an lvalue of the member: every expression below is valid whatever its type, so
   only the selected branch decides */
#define KEEL__X(T, m) (((T *)0)->m)
#define KEEL__IS_SCALAR(x) _Generic((x), KEEL__SCALARS(1, 1, 1, 1), default: 0)
#define KEEL__IS_NAME(x) _Generic((x), KeelName: 1, default: 0)
#define KEEL__IS_CHAR(x) _Generic((x), char: 1, default: 0)
#define KEEL__IS_RAW_SLICE(x) _Generic((x), KeelSlice: 1, default: 0)
#define KEEL__IS_ARRAY(x) (!KEEL__IS_SCALAR(x) && !KEEL__IS_CHAR(x) && _Generic(&(x), KEEL__TYPEOF(1 ? (x) : (x)) *: 0, default: 1))
#define KEEL__IS_POINTER(x) (!KEEL__IS_SCALAR(x) && !KEEL__IS_NAME(x) && !KEEL__IS_CHAR(x) && !KEEL__IS_ARRAY(x))
#define KEEL__PTRISH(x) _Generic((x), KEEL__SCALARS((unsigned char *)0, (unsigned char *)0, (unsigned char *)0, (unsigned char *)0), \
    char: (unsigned char *)0, KeelName: (unsigned char *)0, KeelSlice: (unsigned char *)0, default: (1 ? (x) : (x)))
#define KEEL__IS_VOIDP(x) _Generic(KEEL__PTRISH(x), void *: 1, const void *: 1, default: 0)
#define KEEL__NOVOID(x) _Generic(KEEL__PTRISH(x), void *: (unsigned char *)0, const void *: (const unsigned char *)0, default: KEEL__PTRISH(x))
#define KEEL__IS_FNPTR(x) _Generic(*KEEL__NOVOID(x), KEEL__TYPEOF(KEEL__NOVOID(x)): 1, default: 0)
#define KEEL__ELEMP(x) _Generic(*KEEL__NOVOID(x), KEEL__TYPEOF(KEEL__NOVOID(x)): (unsigned char *)0, default: KEEL__NOVOID(x))
#define KEEL__ELEM(x) (*KEEL__ELEMP(x))
#define KEEL__ELEM_KIND(e) _Generic((e), KEEL__SCALARS(KEEL_FIELD_KIND_BOOL, KEEL_FIELD_KIND_SINT, KEEL_FIELD_KIND_UINT, KEEL_FIELD_KIND_FLOAT), \
    char: KEEL_FIELD_KIND_TEXT, default: KEEL_FIELD_KIND_OPAQUE)
#define KEEL__ELEM_NUMBER(e) _Generic((e), KEEL__SCALARS(1, 1, 1, 1), default: 0)

#define KEEL__CHECKS(x) \
    KEEL__REQUIRE(!KEEL__IS_CHAR(x), keel_a_scalar_char_is_not_text_use_uint8_t_or_char_N) \
    + KEEL__REQUIRE(!KEEL__IS_RAW_SLICE(x), keel_a_KeelSlice_has_no_element_type_use_KEEL_SLICE_E) \
    + KEEL__REQUIRE(!KEEL__IS_ARRAY(x) || KEEL__ELEM_NUMBER(KEEL__ELEM(x)) || KEEL__IS_CHAR(KEEL__ELEM(x)), \
        keel_arrays_hold_numbers_or_char_write_2d_arrays_flat_and_wrap_structs_in_KEEL_OPAQUE) \
    + KEEL__REQUIRE(!KEEL__IS_POINTER(x) || KEEL__IS_FNPTR(x) || KEEL__IS_VOIDP(x) || !KEEL__IS_CHAR(KEEL__ELEM(x)), \
        keel_char_pointers_are_not_text_use_KeelName_or_uint8_t)

#define KEEL__KIND(x) (KEEL__IS_NAME(x) ? KEEL_FIELD_KIND_TEXT \
    : KEEL__IS_SCALAR(x) ? _Generic((x), KEEL__SCALARS(KEEL_FIELD_KIND_BOOL, KEEL_FIELD_KIND_SINT, KEEL_FIELD_KIND_UINT, KEEL_FIELD_KIND_FLOAT), default: 0) \
    : KEEL__IS_ARRAY(x) ? KEEL__ELEM_KIND(KEEL__ELEM(x)) \
    : KEEL__IS_VOIDP(x) || KEEL__IS_FNPTR(x) ? KEEL_FIELD_KIND_OPAQUE : KEEL__ELEM_KIND(KEEL__ELEM(x)))
#define KEEL__SIZE(x) (KEEL__IS_NAME(x) ? 1 : KEEL__IS_SCALAR(x) ? sizeof(x) \
    : KEEL__IS_ARRAY(x) ? sizeof(KEEL__ELEM(x)) : KEEL__IS_VOIDP(x) || KEEL__IS_FNPTR(x) ? 0 : sizeof(KEEL__ELEM(x)))
#define KEEL__COUNT(x) (KEEL__IS_ARRAY(x) ? (uint64_t)sizeof(x) / (uint64_t)sizeof(KEEL__ELEM(x)) : 1)
#define KEEL__SHAPE(x) (KEEL__IS_NAME(x) ? KEEL_FIELD_SHAPE_SLICE : KEEL__IS_POINTER(x) ? KEEL_FIELD_SHAPE_POINTER : KEEL_FIELD_SHAPE_INLINE)

#define KEEL__SLICE_FIELD(path, off, E) { KEEL_NAME_INIT(path), (off), KEEL__IF_VOID(E)(0, sizeof(E)), 1, \
    KEEL__IF_VOID(E)(KEEL_FIELD_KIND_OPAQUE, KEEL__ELEM_KIND(*(E *)0) \
        + KEEL__REQUIRE(_Generic(*(E *)0, char: 0, default: 1), keel_char_slices_are_not_text_use_KeelName)), \
    KEEL_FIELD_SHAPE_SLICE }
#define KEEL__PLAIN_FIELD(path, off, T, m) { KEEL_NAME_INIT(path), (off) + KEEL__CHECKS(KEEL__X(T, m)), \
    KEEL__SIZE(KEEL__X(T, m)), KEEL__COUNT(KEEL__X(T, m)), KEEL__KIND(KEEL__X(T, m)), KEEL__SHAPE(KEEL__X(T, m)) }
#define KEEL__SLICE_LEAF(T, path, off, type, name) KEEL__SLICE_FIELD(path, off, KEEL__SLICE_ELEM_ ## type),
#define KEEL__OPAQUE_LEAF(T, path, off, type, name) \
    { KEEL_NAME_INIT(path), (off), sizeof(KEEL__OPAQUE_TYPE_ ## type), 1, KEEL_FIELD_KIND_OPAQUE, KEEL_FIELD_SHAPE_INLINE },
#define KEEL__PLAIN_LEAF(T, path, off, type, name) KEEL__PLAIN_FIELD(path, off, T, name),
#define KEEL__TOO_DEEP(T, path, off, type, name) { KEEL_NAME_INIT(path), KEEL__REQUIRE(0, keel_structs_nest_at_most_four_levels_deep), 0, 0, 0, 0 },
#define KEEL__LEAF(type) \
    KEEL__IF(KEEL__IS_SLICE(type))(KEEL__SLICE_LEAF, KEEL__IF(KEEL__IS_OPAQUE(type))(KEEL__OPAQUE_LEAF, KEEL__PLAIN_LEAF))

#define KEEL__FIELDA(d, row) KEEL__APPLYA(KEEL__FIELDA_, KEEL__UNPACK d, KEEL__UNPACK row)
#define KEEL__FIELDA_(T, pre, base, type, name, ...) \
    KEEL__IF(KEEL__NESTED(type))(KEEL__NESTB, KEEL__LEAF(type))(T, pre #name, base + offsetof(T, name), type, name)
#define KEEL__NESTB(T, path, off, type, name) KEEL__MAPB(KEEL__FIELDB, (type, path ".", off), keel_##type())
#define KEEL__FIELDB(d, row) KEEL__APPLYB(KEEL__FIELDB_, KEEL__UNPACK d, KEEL__UNPACK row)
#define KEEL__FIELDB_(T, pre, base, type, name, ...) \
    KEEL__IF(KEEL__NESTED(type))(KEEL__NESTC, KEEL__LEAF(type))(T, pre #name, base + offsetof(T, name), type, name)
#define KEEL__NESTC(T, path, off, type, name) KEEL__MAPC(KEEL__FIELDC, (type, path ".", off), keel_##type())
#define KEEL__FIELDC(d, row) KEEL__APPLYC(KEEL__FIELDC_, KEEL__UNPACK d, KEEL__UNPACK row)
#define KEEL__FIELDC_(T, pre, base, type, name, ...) \
    KEEL__IF(KEEL__NESTED(type))(KEEL__NESTD, KEEL__LEAF(type))(T, pre #name, base + offsetof(T, name), type, name)
#define KEEL__NESTD(T, path, off, type, name) KEEL__MAPD(KEEL__FIELDD, (type, path ".", off), keel_##type())
#define KEEL__FIELDD(d, row) KEEL__APPLYD(KEEL__FIELDD_, KEEL__UNPACK d, KEEL__UNPACK row)
#define KEEL__FIELDD_(T, pre, base, type, name, ...) \
    KEEL__IF(KEEL__NESTED(type))(KEEL__TOO_DEEP, KEEL__LEAF(type))(T, pre #name, base + offsetof(T, name), type, name)

#define KEEL__SLICE_MEMBER(type, name) struct { KEEL__SLICE_ELEM_ ## type *ptr; uint64_t len; } name;
#define KEEL__OPAQUE_MEMBER(type, name) KEEL__OPAQUE_TYPE_ ## type name;
#define KEEL__PLAIN_MEMBER(type, name) KEEL__TYPEOF(type) name;
#define KEEL__MEMBER(d, row) KEEL__APPLYA(KEEL__MEMBER_, KEEL__UNPACK row)
#define KEEL__MEMBER_(type, name, ...) KEEL__IF(KEEL__IS_SLICE(type))(KEEL__SLICE_MEMBER, \
    KEEL__IF(KEEL__IS_OPAQUE(type))(KEEL__OPAQUE_MEMBER, KEEL__PLAIN_MEMBER))(type, name)

/* a row without a default is zero, a nested row without one takes its type's defaults */
#define KEEL__HAS_DEFAULT(...) KEEL__IS_PAREN(__VA_OPT__((~)))
#define KEEL__DEF_SET(lvl, type, name, ...) .name = __VA_ARGS__,
#define KEEL__DEF_NONE(lvl, type, name, ...)
#define KEEL__DEF_PICK(nest, type, ...) KEEL__IF(KEEL__HAS_DEFAULT(__VA_ARGS__))(KEEL__DEF_SET, KEEL__IF(KEEL__NESTED(type))(nest, KEEL__DEF_NONE))
#define KEEL__DEFAULTA(d, row) KEEL__APPLYA(KEEL__DEFAULTA_, KEEL__UNPACK row)
#define KEEL__DEFAULTA_(type, name, ...) KEEL__DEF_PICK(KEEL__DEF_NESTB, type, __VA_ARGS__)(~, type, name, __VA_ARGS__)
#define KEEL__DEF_NESTB(lvl, type, name, ...) .name = { KEEL__MAPB(KEEL__DEFAULTB, ~, keel_##type()) },
#define KEEL__DEFAULTB(d, row) KEEL__APPLYB(KEEL__DEFAULTB_, KEEL__UNPACK row)
#define KEEL__DEFAULTB_(type, name, ...) KEEL__DEF_PICK(KEEL__DEF_NESTC, type, __VA_ARGS__)(~, type, name, __VA_ARGS__)
#define KEEL__DEF_NESTC(lvl, type, name, ...) .name = { KEEL__MAPC(KEEL__DEFAULTC, ~, keel_##type()) },
#define KEEL__DEFAULTC(d, row) KEEL__APPLYC(KEEL__DEFAULTC_, KEEL__UNPACK row)
#define KEEL__DEFAULTC_(type, name, ...) KEEL__DEF_PICK(KEEL__DEF_NESTD, type, __VA_ARGS__)(~, type, name, __VA_ARGS__)
#define KEEL__DEF_NESTD(lvl, type, name, ...) .name = { KEEL__MAPD(KEEL__DEFAULTD, ~, keel_##type()) },
#define KEEL__DEFAULTD(d, row) KEEL__APPLYD(KEEL__DEFAULTD_, KEEL__UNPACK row)
#define KEEL__DEFAULTD_(type, name, ...) KEEL__DEF_PICK(KEEL__DEF_NONE, type, __VA_ARGS__)(~, type, name, __VA_ARGS__)


/* ################################################################################ */
/* # TYPES                                                                        # */
/* ################################################################################ */

/* #define keel_Amount() (int64_t, amount, 1)
   KEEL_STRUCT(Amount);
   One row per member: (type, name[, default]). The type is written as in C (char[8],
   uint32_t *, void (*)(void)), plus KEEL_SLICE(E) and KEEL_OPAQUE(T). */
#define KEEL_STRUCT(T) \
    typedef struct T T; \
    struct T { KEEL__MAPA(KEEL__MEMBER, ~, keel_##T()) }; \
    KEEL__UNUSED static const T keel_default_##T = { KEEL__MAPA(KEEL__DEFAULTA, ~, keel_##T()) }; \
    KEEL__UNUSED static const KeelField keel_fields_##T[] = { KEEL__MAPA(KEEL__FIELDA, (T, "", 0), keel_##T()) }; \
    KEEL__UNUSED static const KeelStruct keel_desc_##T = { KEEL_NAME_INIT(#T), sizeof(T), _Alignof(T), \
        keel_fields_##T, sizeof(keel_fields_##T) / sizeof(KeelField) }

/* an existing struct: list its leaves by hand, offsets from offsetof */
#define KEEL_FIELD(T, path) KEEL__PLAIN_FIELD(#path, offsetof(T, path), T, path)
#define KEEL_DESCRIBE(T, ...) \
    KEEL__UNUSED static const KeelField keel_fields_##T[] = { __VA_ARGS__ }; \
    KEEL__UNUSED static const KeelStruct keel_desc_##T = { KEEL_NAME_INIT(#T), sizeof(T), _Alignof(T), \
        keel_fields_##T, sizeof(keel_fields_##T) / sizeof(KeelField) }
#define KEEL_DEFAULT(T, ...) KEEL__UNUSED static const T keel_default_##T = { __VA_ARGS__ }

#define KEEL__DESC(T) KEEL__IF_VOID(T)(NULL, &keel_desc_##T)
#define KEEL__DEFAULT(T) KEEL__IF_VOID(T)(NULL, &keel_default_##T)
#define KEEL__HASH(T) keel_struct_hash(KEEL__DESC(T))


/* ################################################################################ */
/* # ERRORS                                                                       # */
/* ################################################################################ */

/* #define keel_errors_Counter() Full, Empty
   KEEL_ERRORS(Counter);   gives Counter_Full = USER_BASE + 1, Counter_Empty = USER_BASE + 2 */
#define KEEL__ERROR_ENUM(S, e) S##_##e,
#define KEEL__ERROR_CASE(S, e) case S##_##e: return #e;
#define KEEL_ERRORS(S) \
    enum { S##_keel_error_base = KEEL_OUTCOME_USER_BASE, KEEL__MAPA(KEEL__ERROR_ENUM, S, keel_errors_##S()) }; \
    KEEL__UNUSED static inline const char *S##_error_name(KeelOutcome o) { \
        switch (o) { KEEL__MAPA(KEEL__ERROR_CASE, S, keel_errors_##S()) default: return ""; } \
    }

static inline KeelOutcome keel_fail(const KeelRuntime *rt, KeelOutcome code, const char *name) {
    if (rt->last_error(rt).len == 0) rt->set_error(rt, keel_cstr(name));
    return code;
}
#define KEEL_FAIL(rt, S, e) keel_fail((rt), S##_##e, #e)

static inline const char *keel_outcome_name(KeelOutcome o) {
    switch (o) {
    case KEEL_OUTCOME_OK: return "ok";
    case KEEL_OUTCOME_NOT_FOUND: return "not_found";
    case KEEL_OUTCOME_TYPE_MISMATCH: return "type_mismatch";
    case KEEL_OUTCOME_INVALID_ARG: return "invalid_arg";
    case KEEL_OUTCOME_BAD_STATE: return "bad_state";
    case KEEL_OUTCOME_DUPLICATE: return "duplicate";
    case KEEL_OUTCOME_VERSION: return "version";
    case KEEL_OUTCOME_OUT_OF_MEMORY: return "out_of_memory";
    case KEEL_OUTCOME_UNSUPPORTED: return "unsupported";
    case KEEL_OUTCOME_NOT_ALIVE: return "not_alive";
    case KEEL_OUTCOME_VALUE_RANGE: return "value_range";
    case KEEL_OUTCOME_WRONG_THREAD: return "wrong_thread";
    case KEEL_OUTCOME_DENIED: return "denied";
    case KEEL_OUTCOME_CAPACITY: return "capacity";
    case KEEL_OUTCOME_CYCLE: return "cycle";
    case KEEL_OUTCOME_INCOMPATIBLE: return "incompatible";
    case KEEL_OUTCOME_BUSY: return "busy";
    default: return "";
    }
}


/* ################################################################################ */
/* # SERVERS                                                                      # */
/* ################################################################################ */

/* #define keel_server_Counter() "counter", 0, 1, 0
   #define keel_actions_Counter() (init, KEEL_LIFECYCLE, void, void), (add, 0, Amount, Total)
   #define keel_dependencies_Counter() (ZCounter), ("audio", 0, 2, 0)   (optional)
   static KeelOutcome Counter_add(Counter *self, const KeelRuntime *rt, const Amount *arg, Total *ret) { ... }
   KEEL_SERVER(Counter, 0, Counter_patch, 0);
   An action is `S_name`; a void Arg or Ret drops its parameter; a `const S *self` makes it READONLY. */
#define KEEL_LIFECYCLE KEEL_ACTION_FLAG_LIFECYCLE
#define KEEL_MAIN_THREAD KEEL_ACTION_FLAG_MAIN_THREAD

#define KEEL__SNAME(name, maj, min, pat) name
#define KEEL__SVERSION(name, maj, min, pat) KEEL_MAKE_VERSION(maj, min, pat)
#define KEEL__APPLYS(m, ...) KEEL__APPLYS_(m, __VA_ARGS__)
#define KEEL__APPLYS_(m, ...) m(__VA_ARGS__)
#define KEEL__SERVER_NAME(S) KEEL__APPLYS(KEEL__SNAME, keel_server_##S())
#define KEEL__SERVER_VERSION(S) KEEL__APPLYS(KEEL__SVERSION, keel_server_##S())

#define KEEL__NOTHING(...)
#define KEEL__OPT(T, m) KEEL__IF_VOID(T)(KEEL__NOTHING, m)(T)
#define KEEL__P_ARG(Arg) , const Arg *
#define KEEL__P_RET(Ret) , Ret *
#define KEEL__D_ARG(Arg) , const Arg *arg
#define KEEL__D_RET(Ret) , Ret *ret
#define KEEL__C_ARG(Arg) , (const Arg *)a
#define KEEL__C_RET(Ret) , (Ret *)r
#define KEEL__V_ARG(Arg) , arg
#define KEEL__V_RET(Ret) , ret
#define KEEL__PARAMS(Arg, Ret) KEEL__OPT(Arg, KEEL__P_ARG) KEEL__OPT(Ret, KEEL__P_RET)
#define KEEL__RW_FN(S, Arg, Ret) KeelOutcome (*)(S *, const KeelRuntime * KEEL__PARAMS(Arg, Ret))
#define KEEL__RO_FN(S, Arg, Ret) KeelOutcome (*)(const S *, const KeelRuntime * KEEL__PARAMS(Arg, Ret))
#define KEEL__READONLY(S, act, Arg, Ret) _Generic(&S##_##act, KEEL__RO_FN(S, Arg, Ret): KEEL_ACTION_FLAG_READONLY, default: 0)

#define KEEL__SHIM(S, row) KEEL__APPLYA(KEEL__SHIM_, S, KEEL__UNPACK row)
#define KEEL__SHIM_(S, act, flags, Arg, Ret) \
    _Static_assert(_Generic(&S##_##act, KEEL__RW_FN(S, Arg, Ret): 1, KEEL__RO_FN(S, Arg, Ret): 1, default: 0), \
        "keel: " #S "_" #act " must be KeelOutcome " #S "_" #act "([const] " #S " *, const KeelRuntime *" \
        KEEL__IF_VOID(Arg)("", ", const " #Arg " *") KEEL__IF_VOID(Ret)("", ", " #Ret " *") ")"); \
    _Static_assert(((flags) & KEEL_ACTION_FLAG_READONLY) == 0, "keel: " #S "_" #act ": READONLY comes from a const self, not a flag"); \
    _Static_assert(!((flags) & KEEL_ACTION_FLAG_LIFECYCLE) || !KEEL__READONLY(S, act, Arg, Ret), \
        "keel: " #S "_" #act " is a lifecycle action, it can't take a const self"); \
    static KeelOutcome keel__shim_##S##_##act(void *s, const KeelRuntime *rt, const void *a, void *r) { \
        (void)a; (void)r; \
        return S##_##act((S *)s, rt KEEL__OPT(Arg, KEEL__C_ARG) KEEL__OPT(Ret, KEEL__C_RET)); \
    }
#define KEEL__ACTION_ROW(S, row) KEEL__APPLYA(KEEL__ACTION_ROW_, S, KEEL__UNPACK row)
#define KEEL__ACTION_ROW_(S, act, flags, Arg, Ret) \
    { KEEL_NAME_INIT(#act), (flags) | KEEL__READONLY(S, act, Arg, Ret), KEEL__DESC(Arg), KEEL__DEFAULT(Arg), KEEL__DESC(Ret), keel__shim_##S##_##act },
#define KEEL__LIFECYCLES(S, row) KEEL__APPLYA(KEEL__LIFECYCLES_, KEEL__UNPACK row)
#define KEEL__LIFECYCLES_(act, flags, Arg, Ret) + !!((flags) & KEEL_ACTION_FLAG_LIFECYCLE)

#define KEEL__PICK5(a, b, c, d, e, ...) e
#define KEEL__PICK5_(...) KEEL__PICK5(__VA_ARGS__)
#define KEEL__MANY(...) KEEL__PICK5_(__VA_ARGS__, 1, 1, 1, 0, ~)
#define KEEL__DEPENDENCY(d, dep) KEEL__APPLYA(KEEL__IF(KEEL__MANY(KEEL__UNPACK dep))(KEEL__DEP_EXPLICIT, KEEL__DEP_SERVER), KEEL__UNPACK dep)
#define KEEL__DEP_EXPLICIT(name, maj, min, pat) { KEEL_NAME_INIT(name), KEEL_MAKE_VERSION(maj, min, pat) },
#define KEEL__DEP_SERVER(S) { KEEL_NAME_INIT(KEEL__SERVER_NAME(S)), KEEL__SERVER_VERSION(S) },
#define KEEL__DEPENDENCIES(S) KEEL__IF(KEEL__IS_PAREN(keel_dependencies_##S()))(KEEL__DEPS_LIST, KEEL__DEPS_NONE)(S)
#define KEEL__DEPS_NONE(S) \
    static const KeelDependency *const keel__deps_##S = NULL; \
    enum { keel__dep_count_##S = 0 };
#define KEEL__DEPS_LIST(S) \
    static const KeelDependency keel__dep_array_##S[] = { KEEL__MAPA(KEEL__DEPENDENCY, ~, keel_dependencies_##S()) }; \
    static const KeelDependency *const keel__deps_##S = keel__dep_array_##S; \
    enum { keel__dep_count_##S = sizeof(keel__dep_array_##S) / sizeof(KeelDependency) };

#define KEEL__PATCH_HOOK(S, fn) KEEL__IF(KEEL__IS_ZERO(fn))(, \
    _Static_assert(_Generic(&fn, KeelOutcome (*)(S *, const KeelRuntime *): 1, default: 0), \
        "keel: the patch hook of " #S " must be KeelOutcome " #fn "(" #S " *, const KeelRuntime *)"); \
    static KeelOutcome keel__patch_##S(void *s, const KeelRuntime *rt) { return fn((S *)s, rt); })
#define KEEL__DEINIT_HOOK(S, fn) KEEL__IF(KEEL__IS_ZERO(fn))(, \
    _Static_assert(_Generic(&fn, void (*)(S *, const KeelRuntime *): 1, default: 0), \
        "keel: the deinit hook of " #S " must be void " #fn "(" #S " *, const KeelRuntime *)"); \
    static void keel__deinit_##S(void *s, const KeelRuntime *rt) { fn((S *)s, rt); })

#define KEEL_SERVER(S, flags, patch, deinit) \
    KEEL__MAPA(KEEL__SHIM, S, keel_actions_##S()) \
    KEEL__PATCH_HOOK(S, patch) \
    KEEL__DEINIT_HOOK(S, deinit) \
    static const KeelActionManifest keel__actions_##S[] = { KEEL__MAPA(KEEL__ACTION_ROW, S, keel_actions_##S()) }; \
    _Static_assert((0 KEEL__MAPA(KEEL__LIFECYCLES, S, keel_actions_##S())) <= 1, "keel: " #S " has more than one lifecycle action"); \
    _Static_assert(((0 KEEL__MAPA(KEEL__LIFECYCLES, S, keel_actions_##S())) == 0) == (((flags) & KEEL_SERVER_FLAG_NO_LIFECYCLE) != 0), \
        "keel: " #S " needs a lifecycle action, or KEEL_SERVER_FLAG_NO_LIFECYCLE and none"); \
    KEEL__DEPENDENCIES(S) \
    static const KeelServerManifest keel_server_manifest_##S = { \
        KEEL_NAME_INIT(KEEL__SERVER_NAME(S)), KEEL__SERVER_VERSION(S), (flags), &keel_desc_##S, &keel_default_##S, \
        KEEL__IF(KEEL__IS_ZERO(deinit))(NULL, keel__deinit_##S), KEEL__IF(KEEL__IS_ZERO(patch))(NULL, keel__patch_##S), \
        keel__actions_##S, sizeof(keel__actions_##S) / sizeof(KeelActionManifest), keel__deps_##S, keel__dep_count_##S }


/* ################################################################################ */
/* # PLUGIN                                                                       # */
/* ################################################################################ */

#define KEEL__REGISTER(d, S) &keel_server_manifest_##S,
#define KEEL_PLUGIN(name, maj, min, pat, ...) \
    KEEL_EXPORT const KeelPluginManifest keel_plugin = { KEEL_ABI_VERSION, KEEL_NAME_INIT(name), KEEL_MAKE_VERSION(maj, min, pat), NULL, 0 }; \
    KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b) { \
        static const KeelServerManifest *const servers[] = { KEEL__MAPA(KEEL__REGISTER, ~, __VA_ARGS__) }; \
        for (size_t i = 0; i < sizeof(servers) / sizeof(servers[0]); i++) { \
            KeelOutcome o = b->register_server(b, servers[i]); \
            if (o != KEEL_OUTCOME_OK) return o; \
        } \
        return KEEL_OUTCOME_OK; \
    }


/* ################################################################################ */
/* # CALLS                                                                        # */
/* ################################################################################ */

/* ids are stored inverted: a zero-filled handle is unresolved */
typedef struct { uint16_t sid_inv, aid_inv; } KeelCall;

static inline uint8_t keel_call_resolved(KeelCall c) {
    return c.sid_inv != 0 || c.aid_inv != 0;
}
static inline KeelActionId keel_call_id(KeelCall c) {
    KeelActionId id;
    id._sid = (uint16_t)~c.sid_inv;
    id._aid = (uint16_t)~c.aid_inv;
    return id;
}

static inline KeelOutcome keel_find_server(const KeelRuntime *rt, KeelName name, KeelVersion want, KeelServerId *out, uint8_t *unguarded) {
    KeelVersion have = {0};
    KeelServerFlags flags = 0;
    KeelOutcome o = rt->find_server(rt, name, out);
    if (o != KEEL_OUTCOME_OK) return o;
    o = rt->server_info(rt, *out, NULL, &have, &flags, NULL);
    if (o != KEEL_OUTCOME_OK) return o;
    if (!keel_version_satisfies(have, want)) return KEEL_OUTCOME_VERSION;
    if (unguarded) *unguarded = (flags & KEEL_SERVER_FLAG_PINNED) && (flags & KEEL_SERVER_FLAG_SELF_SYNC);
    return KEEL_OUTCOME_OK;
}

static inline KeelOutcome keel_resolve(const KeelRuntime *rt, KeelCall *out, KeelServerId sid, KeelName action,
                                       const KeelStruct *arg, const KeelStruct *ret, uint8_t lifecycle) {
    KeelActionId aid;
    const KeelStruct *have_arg = NULL, *have_ret = NULL;
    KeelActionFlags flags = 0;
    out->sid_inv = 0;
    out->aid_inv = 0;
    KeelOutcome o = rt->find_action(rt, sid, action, &aid);
    if (o != KEEL_OUTCOME_OK) return o;
    o = rt->action_info(rt, aid, &have_arg, &have_ret, &flags);
    if (o != KEEL_OUTCOME_OK) return o;
    if (keel_struct_hash(have_arg)._h != keel_struct_hash(arg)._h || keel_struct_hash(have_ret)._h != keel_struct_hash(ret)._h
        || ((flags & KEEL_ACTION_FLAG_LIFECYCLE) != 0) != (lifecycle != 0)) {
        rt->set_error(rt, action);
        return KEEL_OUTCOME_TYPE_MISMATCH;
    }
    out->sid_inv = (uint16_t)~aid._sid;
    out->aid_inv = (uint16_t)~aid._aid;
    return KEEL_OUTCOME_OK;
}

/* KEEL_CALLS(ZCounter) needs keel_server_ZCounter() and keel_actions_ZCounter(). Per action:
   ZCounter_add_id, ZCounter_add_find(rt, &id), ZCounter_add_call(rt, id, &arg, &ret),
   and the one-shot KEEL_CALL(rt, ZCounter, add, &arg, &ret). */
#define KEEL__CALL_FNS(S, row) KEEL__APPLYA(KEEL__CALL_FNS_, S, KEEL__UNPACK row)
#define KEEL__CALL_FNS_(S, act, flags, Arg, Ret) \
    typedef struct { KeelCall call; } S##_##act##_id; \
    KEEL__UNUSED static inline KeelOutcome S##_##act##_find(const KeelRuntime *rt, S##_##act##_id *out) { \
        KeelServerId sid; \
        out->call.sid_inv = 0; \
        out->call.aid_inv = 0; \
        KeelOutcome o = keel_find_server(rt, keel_name(KEEL__SERVER_NAME(S)), (KeelVersion)KEEL__SERVER_VERSION(S), &sid, NULL); \
        if (o != KEEL_OUTCOME_OK) return o; \
        return keel_resolve(rt, &out->call, sid, keel_name(#act), KEEL__DESC(Arg), KEEL__DESC(Ret), ((flags) & KEEL_ACTION_FLAG_LIFECYCLE) != 0); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_##act##_call(const KeelRuntime *rt, S##_##act##_id id \
        KEEL__OPT(Arg, KEEL__D_ARG) KEEL__OPT(Ret, KEEL__D_RET)) { \
        if (!keel_call_resolved(id.call)) return KEEL_OUTCOME_INVALID_ARG; \
        return (((flags) & KEEL_ACTION_FLAG_LIFECYCLE) ? rt->call_lifecycle : rt->call_ptr)(rt, keel_call_id(id.call), \
            KEEL__HASH(Arg), KEEL__IF_VOID(Arg)(NULL, arg), KEEL__HASH(Ret), KEEL__IF_VOID(Ret)(NULL, ret)); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_##act##_once(const KeelRuntime *rt \
        KEEL__OPT(Arg, KEEL__D_ARG) KEEL__OPT(Ret, KEEL__D_RET)) { \
        S##_##act##_id id; \
        KeelOutcome o = S##_##act##_find(rt, &id); \
        if (o != KEEL_OUTCOME_OK) return o; \
        return S##_##act##_call(rt, id KEEL__OPT(Arg, KEEL__V_ARG) KEEL__OPT(Ret, KEEL__V_RET)); \
    }
#define KEEL_CALLS(S) KEEL__MAPA(KEEL__CALL_FNS, S, keel_actions_##S()) struct keel__calls_##S
#define KEEL_CALL(rt, S, act, ...) S##_##act##_once((rt) __VA_OPT__(,) __VA_ARGS__)


/* ################################################################################ */
/* # PINNED SERVERS                                                               # */
/* ################################################################################ */

/* KEEL_PINNED(Clock) needs KEEL_STRUCT(Clock), keel_server_Clock() and keel_actions_Clock():
   Clock_sid, Clock_find, Clock_read / Clock_write (no lock taken), Clock_enter_read /
   Clock_enter_write / Clock_leave, and per action Clock_tick_direct + Clock_tick_invoke.
   Locking around direct access is the caller's (rules A7). */
typedef struct { KeelServerId id; uint8_t unguarded; } KeelSid;

#define KEEL__DIRECT_FNS(S, row) KEEL__APPLYA(KEEL__DIRECT_FNS_, S, KEEL__UNPACK row)
#define KEEL__DIRECT_FNS_(S, act, flags, Arg, Ret) \
    typedef struct { KeelActionFn fn; void *state; } S##_##act##_direct_t; \
    KEEL__UNUSED static inline KeelOutcome S##_##act##_direct(const KeelRuntime *rt, S##_##act##_id id, S##_##act##_direct_t *out) { \
        _Static_assert(!((flags) & KEEL_ACTION_FLAG_LIFECYCLE), "keel: " #S "_" #act " is a lifecycle action, it can't be called directly"); \
        if (!keel_call_resolved(id.call)) return KEEL_OUTCOME_INVALID_ARG; \
        KeelActionId aid = keel_call_id(id.call); \
        KeelServerId sid = { aid._sid }; \
        KeelOutcome o = rt->action_impl(rt, aid, KEEL__HASH(Arg), KEEL__HASH(Ret), &out->fn); \
        if (o != KEEL_OUTCOME_OK) return o; \
        return rt->server_write(rt, sid, keel_struct_hash(&keel_desc_##S), &out->state); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_##act##_invoke(const KeelRuntime *rt, S##_##act##_direct_t d \
        KEEL__OPT(Arg, KEEL__D_ARG) KEEL__OPT(Ret, KEEL__D_RET)) { \
        return d.fn(d.state, rt, KEEL__IF_VOID(Arg)(NULL, arg), KEEL__IF_VOID(Ret)(NULL, ret)); \
    }
#define KEEL_PINNED(S) \
    typedef KeelSid S##_sid; \
    KEEL__UNUSED static inline KeelOutcome S##_find(const KeelRuntime *rt, S##_sid *out) { \
        return keel_find_server(rt, keel_name(KEEL__SERVER_NAME(S)), (KeelVersion)KEEL__SERVER_VERSION(S), &out->id, &out->unguarded); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_read(const KeelRuntime *rt, S##_sid sid, const S **out) { \
        return rt->server_read(rt, sid.id, keel_struct_hash(&keel_desc_##S), (const void **)out); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_write(const KeelRuntime *rt, S##_sid sid, S **out) { \
        return rt->server_write(rt, sid.id, keel_struct_hash(&keel_desc_##S), (void **)out); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_enter_read(const KeelRuntime *rt, S##_sid sid) { \
        return sid.unguarded ? KEEL_OUTCOME_OK : rt->server_enter_read(rt, sid.id); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_enter_write(const KeelRuntime *rt, S##_sid sid) { \
        return sid.unguarded ? KEEL_OUTCOME_OK : rt->server_enter_write(rt, sid.id); \
    } \
    KEEL__UNUSED static inline KeelOutcome S##_leave(const KeelRuntime *rt, S##_sid sid) { \
        return sid.unguarded ? KEEL_OUTCOME_OK : rt->server_leave(rt, sid.id); \
    } \
    KEEL__MAPA(KEEL__DIRECT_FNS, S, keel_actions_##S()) struct keel__pinned_##S

#endif /* KEEL_H */
