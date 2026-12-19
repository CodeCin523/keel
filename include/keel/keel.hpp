#ifndef KEEL_HPP
#define KEEL_HPP

#ifndef __cplusplus
#  error "keel.hpp is for C++; use keel.h in C"
#endif
#if defined(_MSVC_LANG)
#  define KEEL_CPLUSPLUS _MSVC_LANG
#else
#  define KEEL_CPLUSPLUS __cplusplus
#endif
#if KEEL_CPLUSPLUS < 202002L
#  error "keel.hpp needs C++20"
#endif

#include "keel_abi.h"
#include <array>
#include <cstddef>
#include <cstdint>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>

#if defined(__clang__)
#  pragma clang diagnostic push
#  pragma clang diagnostic ignored "-Wundefined-var-template"
#endif

#if defined(_MSC_VER) && !defined(__clang__)
#  define KEEL__SIGNATURE __FUNCSIG__
#else
#  define KEEL__SIGNATURE __PRETTY_FUNCTION__
#endif

namespace keel {


// ################################################################################ //
// # BASICS                                                                       # //
// ################################################################################ //

struct Name {
    const char *ptr = nullptr;
    uint64_t len = 0;

    constexpr Name() = default;
    constexpr Name(const char *p, uint64_t n) : ptr(p), len(n) {}
    template<std::size_t N> constexpr Name(const char (&s)[N]) : ptr(s), len(N - 1) {}
    static constexpr Name from(KeelName n) { return {n.ptr, n.len}; }
    constexpr operator KeelName() const { return KeelName{ptr, len}; }
    constexpr std::string_view view() const { return {ptr, static_cast<std::size_t>(len)}; }
};

template<class T>
struct Slice {
    T *ptr = nullptr;
    uint64_t len = 0;

    using elem = T;
    constexpr T *begin() const { return ptr; }
    constexpr T *end() const { return ptr + len; }
};

template<class T>
struct Opaque {
    T value{};

    using type = T;
};

struct Version {
    uint32_t major = 0;
    uint32_t minor = 0;
    uint32_t patch = 0;

    constexpr operator KeelVersion() const {
        return KeelVersion{((major & KEEL_VERSION_MAJOR_MASK) << KEEL_VERSION_MAJOR_SHIFT)
            | ((minor & KEEL_VERSION_MINOR_MASK) << KEEL_VERSION_MINOR_SHIFT)
            | ((patch & KEEL_VERSION_PATCH_MASK) << KEEL_VERSION_PATCH_SHIFT)};
    }
    constexpr bool operator==(const Version &) const = default;
};

struct ServerFlags {
    bool pinned = false;
    bool no_lifecycle = false;
    bool self_sync = false;

    constexpr operator KeelServerFlags() const {
        return (pinned ? KEEL_SERVER_FLAG_PINNED : 0) | (no_lifecycle ? KEEL_SERVER_FLAG_NO_LIFECYCLE : 0) | (self_sync ? KEEL_SERVER_FLAG_SELF_SYNC : 0);
    }
};

static_assert(sizeof(Name) == sizeof(KeelName) && offsetof(Name, len) == offsetof(KeelName, len), "keel::Name mirrors KeelName");
static_assert(sizeof(Slice<int>) == sizeof(KeelSlice) && offsetof(Slice<int>, len) == offsetof(KeelSlice, len), "keel::Slice mirrors KeelSlice");

namespace detail {

template<std::size_t N>
struct Fixed {
    char s[N]{};

    constexpr Fixed(const char (&v)[N]) {
        for (std::size_t i = 0; i < N; i++) s[i] = v[i];
    }
    constexpr std::string_view view() const { return {s, N - 1}; }
};

template<class T> struct Tag {};
template<class...> inline constexpr bool always_false = false;


// ################################################################################ //
// # NAMES FROM THE COMPILER                                                      # //
// ################################################################################ //

template<class T> struct Wrap { const T *p; };
template<class T> extern const T fake;

template<auto W> constexpr std::string_view signature() { return KEEL__SIGNATURE; }
template<class T> constexpr std::string_view type_signature() { return KEEL__SIGNATURE; }

constexpr bool ident_char(char c) {
    return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

// the template argument of a signature: after "W = " (GCC, Clang) or inside "<...>(" (MSVC)
constexpr std::string_view argument(std::string_view s, std::string_view key) {
    std::size_t from = s.find(key);
    if (from != std::string_view::npos) {
        from += key.size();
        std::size_t to = s.find("; ", from);
        if (to == std::string_view::npos) to = s.rfind(']');
        return s.substr(from, to == std::string_view::npos || to < from ? s.size() - from : to - from);
    }
    std::size_t open = s.find('<'), close = s.rfind(">(");
    if (open == std::string_view::npos || close == std::string_view::npos) return {};
    return s.substr(open + 1, close - open - 1);
}

// `Wrap<char [8]>{(& fake<T>.T::label)}` -> "label"
constexpr std::string_view member_name(std::string_view arg) {
    std::size_t end = arg.rfind('}');
    if (end == std::string_view::npos) return {};
    while (end > 0 && !ident_char(arg[end - 1])) end--;
    std::size_t begin = end;
    while (begin > 0 && ident_char(arg[begin - 1])) begin--;
    return arg.substr(begin, end - begin);
}

// `game::CounterError::Full` -> "Full"; `(game::CounterError)3` -> ""
constexpr std::string_view enum_name(std::string_view arg) {
    while (!arg.empty() && arg.front() == ' ') arg.remove_prefix(1);
    if (arg.empty() || arg.front() == '(' || (arg.front() >= '0' && arg.front() <= '9') || arg.front() == '-') return {};
    std::size_t end = arg.size();
    while (end > 0 && !ident_char(arg[end - 1])) end--;
    std::size_t begin = end;
    while (begin > 0 && ident_char(arg[begin - 1])) begin--;
    return arg.substr(begin, end - begin);
}

constexpr bool identifier(std::string_view s) {
    if (s.empty() || (s[0] >= '0' && s[0] <= '9')) return false;
    for (char c : s) {
        if (!ident_char(c)) return false;
    }
    return true;
}

template<class T>
constexpr std::string_view type_name() {
    std::string_view a = argument(type_signature<T>(), "T = ");
    if (a.starts_with("struct ")) a.remove_prefix(7);
    else if (a.starts_with("class ")) a.remove_prefix(6);
    return a;
}

template<auto V>
constexpr std::string_view value_name() {
    return enum_name(argument(signature<V>(), "W = "));
}

} // namespace detail


// ################################################################################ //
// # REFLECTION                                                                   # //
// ################################################################################ //

namespace detail {

// braced elements, so a C array counts as one member (no brace elision)
struct Any {
    template<class T> constexpr operator T() const noexcept;
};

template<class T, std::size_t... I>
constexpr bool braced(std::index_sequence<I...>) {
    return requires { T{{(void(I), Any{})}...}; };
}

template<class T, std::size_t N = 0>
constexpr std::size_t member_count() {
    if constexpr (N > 64 || !braced<T>(std::make_index_sequence<N + 1>{})) return N;
    else return member_count<T, N + 1>();
}

template<std::size_t N, class T>
constexpr auto bind(T &t) {
    static_assert(N <= 64, "keel: a reflected struct has at most 64 members; describe a bigger one with KEEL_TYPE");
    if constexpr (N == 1) { auto &[m0] = t; return std::tuple(&m0); }
    else if constexpr (N == 2) { auto &[m0, m1] = t; return std::tuple(&m0, &m1); }
    else if constexpr (N == 3) { auto &[m0, m1, m2] = t; return std::tuple(&m0, &m1, &m2); }
    else if constexpr (N == 4) { auto &[m0, m1, m2, m3] = t; return std::tuple(&m0, &m1, &m2, &m3); }
    else if constexpr (N == 5) { auto &[m0, m1, m2, m3, m4] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4); }
    else if constexpr (N == 6) { auto &[m0, m1, m2, m3, m4, m5] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5); }
    else if constexpr (N == 7) { auto &[m0, m1, m2, m3, m4, m5, m6] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6); }
    else if constexpr (N == 8) { auto &[m0, m1, m2, m3, m4, m5, m6, m7] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7); }
    else if constexpr (N == 9) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8); }
    else if constexpr (N == 10) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9); }
    else if constexpr (N == 11) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10); }
    else if constexpr (N == 12) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11); }
    else if constexpr (N == 13) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12); }
    else if constexpr (N == 14) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13); }
    else if constexpr (N == 15) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14); }
    else if constexpr (N == 16) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15); }
    else if constexpr (N == 17) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16); }
    else if constexpr (N == 18) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17); }
    else if constexpr (N == 19) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18); }
    else if constexpr (N == 20) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19); }
    else if constexpr (N == 21) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20); }
    else if constexpr (N == 22) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21); }
    else if constexpr (N == 23) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22); }
    else if constexpr (N == 24) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23); }
    else if constexpr (N == 25) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24); }
    else if constexpr (N == 26) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25); }
    else if constexpr (N == 27) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26); }
    else if constexpr (N == 28) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27); }
    else if constexpr (N == 29) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28); }
    else if constexpr (N == 30) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29); }
    else if constexpr (N == 31) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30); }
    else if constexpr (N == 32) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31); }
    else if constexpr (N == 33) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32); }
    else if constexpr (N == 34) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33); }
    else if constexpr (N == 35) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34); }
    else if constexpr (N == 36) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35); }
    else if constexpr (N == 37) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36); }
    else if constexpr (N == 38) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37); }
    else if constexpr (N == 39) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38); }
    else if constexpr (N == 40) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39); }
    else if constexpr (N == 41) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40); }
    else if constexpr (N == 42) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41); }
    else if constexpr (N == 43) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42); }
    else if constexpr (N == 44) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43); }
    else if constexpr (N == 45) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44); }
    else if constexpr (N == 46) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45); }
    else if constexpr (N == 47) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46); }
    else if constexpr (N == 48) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47); }
    else if constexpr (N == 49) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48); }
    else if constexpr (N == 50) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49); }
    else if constexpr (N == 51) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50); }
    else if constexpr (N == 52) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51); }
    else if constexpr (N == 53) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52); }
    else if constexpr (N == 54) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53); }
    else if constexpr (N == 55) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54); }
    else if constexpr (N == 56) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55); }
    else if constexpr (N == 57) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56); }
    else if constexpr (N == 58) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57); }
    else if constexpr (N == 59) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58); }
    else if constexpr (N == 60) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58, m59] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58, &m59); }
    else if constexpr (N == 61) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58, m59, m60] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58, &m59, &m60); }
    else if constexpr (N == 62) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58, m59, m60, m61] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58, &m59, &m60, &m61); }
    else if constexpr (N == 63) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58, m59, m60, m61, m62] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58, &m59, &m60, &m61, &m62); }
    else if constexpr (N == 64) { auto &[m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, m24, m25, m26, m27, m28, m29, m30, m31, m32, m33, m34, m35, m36, m37, m38, m39, m40, m41, m42, m43, m44, m45, m46, m47, m48, m49, m50, m51, m52, m53, m54, m55, m56, m57, m58, m59, m60, m61, m62, m63] = t; return std::tuple(&m0, &m1, &m2, &m3, &m4, &m5, &m6, &m7, &m8, &m9, &m10, &m11, &m12, &m13, &m14, &m15, &m16, &m17, &m18, &m19, &m20, &m21, &m22, &m23, &m24, &m25, &m26, &m27, &m28, &m29, &m30, &m31, &m32, &m33, &m34, &m35, &m36, &m37, &m38, &m39, &m40, &m41, &m42, &m43, &m44, &m45, &m46, &m47, &m48, &m49, &m50, &m51, &m52, &m53, &m54, &m55, &m56, &m57, &m58, &m59, &m60, &m61, &m62, &m63); }
    else return std::tuple<>();
}

template<class T> constexpr auto pointers = bind<member_count<T>()>(fake<T>);

template<class T, std::size_t I>
using member_t = std::remove_cv_t<std::remove_pointer_t<std::tuple_element_t<I, std::remove_cv_t<decltype(pointers<T>)>>>>;

template<class T, std::size_t I>
constexpr std::string_view reflected_name() {
    constexpr auto p = std::get<I>(pointers<T>);
    constexpr std::string_view name = member_name(argument(signature<Wrap<member_t<T, I>>{p}>(), "W = "));
    static_assert(identifier(name), "keel: this compiler prints member names in an unknown way; describe the struct with KEEL_TYPE");
    return name;
}

constexpr uint64_t align_up(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }

template<class T, std::size_t I>
constexpr uint64_t reflected_offset() {
    if constexpr (I == 0) return 0;
    else return align_up(reflected_offset<T, I - 1>() + sizeof(member_t<T, I - 1>), alignof(member_t<T, I>));
}

template<class T, std::size_t... I>
constexpr bool layout_matches(std::index_sequence<I...>) {
    constexpr std::size_t n = sizeof...(I);
    uint64_t align = 1;
    ((align = alignof(member_t<T, I>) > align ? alignof(member_t<T, I>) : align), ...);
    if constexpr (n == 0) return false;
    else return align == alignof(T) && align_up(reflected_offset<T, n - 1>() + sizeof(member_t<T, n - 1>), align) == sizeof(T);
}

// KEEL_TYPE gives an explicit member list instead
void keel_visit();
void keel_cover();
template<class T, class = void> struct listed : std::false_type {};
template<class T> struct listed<T, std::void_t<decltype(keel_visit(Tag<T>{}, std::declval<int &>()))>> : std::true_type {};

template<class T> struct is_slice : std::false_type {};
template<class T> struct is_slice<Slice<T>> : std::true_type {};
template<class T> struct is_opaque : std::false_type {};
template<class T> struct is_opaque<Opaque<T>> : std::true_type {};
template<class T> struct is_std_array : std::false_type {};
template<class T, std::size_t N> struct is_std_array<std::array<T, N>> : std::true_type {};
template<class T, class = void> struct handle : std::false_type {};
template<class T> struct handle<T, std::enable_if_t<T::keel_handle>> : std::true_type {};

template<class T>
constexpr bool special = std::is_same_v<T, Name> || std::is_same_v<T, KeelName> || std::is_same_v<T, KeelSlice> || is_slice<T>::value
    || is_opaque<T>::value || is_std_array<T>::value || handle<T>::value;

template<class T>
constexpr bool nested = std::is_class_v<T> && !special<T> && (listed<T>::value || std::is_aggregate_v<T>);

template<class T, class V>
constexpr void visit(V &v) {
    if constexpr (listed<T>::value) {
        keel_visit(Tag<T>{}, v);
    } else {
        static_assert(std::is_aggregate_v<T>, "keel: a reflected type must be an aggregate (no constructors, no private members); or describe it with KEEL_TYPE");
        constexpr std::size_t n = member_count<T>();
        static_assert(n > 0, "keel: empty structs can't be described");
        static_assert(n <= 64, "keel: a reflected struct has at most 64 members; describe a bigger one with KEEL_TYPE");
        static_assert(std::tuple_size_v<std::remove_cv_t<decltype(pointers<T>)>> == n, "keel: the member count doesn't match the structured binding");
        static_assert(layout_matches<T>(std::make_index_sequence<n>{}),
            "keel: the members don't add up to the struct's size and alignment (alignas, packing?); describe it with KEEL_TYPE");
        [&]<std::size_t... I>(std::index_sequence<I...>) {
            (v.template member<member_t<T, I>>(reflected_name<T, I>(), reflected_offset<T, I>()), ...);
        }(std::make_index_sequence<n>{});
    }
}

template<class E> constexpr bool is_char = std::is_same_v<E, char> || std::is_same_v<E, wchar_t> || std::is_same_v<E, char8_t>
    || std::is_same_v<E, char16_t> || std::is_same_v<E, char32_t>;

template<class E, class = void> struct fixed_enum : std::false_type {};
template<class E> struct fixed_enum<E, std::void_t<decltype(E{std::underlying_type_t<E>{}})>> : std::true_type {};

template<class T> constexpr bool scalar_like = std::is_same_v<T, bool> || std::is_enum_v<T>
    || (std::is_integral_v<T> && !is_char<T>) || std::is_same_v<T, float> || std::is_same_v<T, double>;

template<class T> struct element { using type = T; };
template<class T, std::size_t N> struct element<T[N]> { using type = typename element<T>::type; };
template<class T, std::size_t N> struct element<std::array<T, N>> { using type = typename element<T>::type; };

struct Map {
    KeelFieldKind kind;
    KeelFieldShape shape;
    uint64_t size;
    uint64_t count;
};

template<class E>
constexpr Map scalar() {
    using U = std::remove_cv_t<E>;
    if constexpr (std::is_same_v<U, bool>) {
        return {KEEL_FIELD_KIND_BOOL, KEEL_FIELD_SHAPE_INLINE, 1, 1};
    } else if constexpr (std::is_enum_v<U>) {
        static_assert(fixed_enum<U>::value, "keel: an enum member needs a fixed underlying type (enum class, or enum : uint8_t)");
        return scalar<std::underlying_type_t<U>>();
    } else if constexpr (is_char<U>) {
        static_assert(always_false<U>, "keel: a char outside an inline char[N] isn't text; use uint8_t, int8_t or keel::Name");
        return {};
    } else if constexpr (std::is_integral_v<U>) {
        static_assert(sizeof(U) == 1 || sizeof(U) == 2 || sizeof(U) == 4 || sizeof(U) == 8, "keel: integers are 8, 16, 32 or 64 bits");
        return {std::is_signed_v<U> ? KEEL_FIELD_KIND_SINT : KEEL_FIELD_KIND_UINT, KEEL_FIELD_SHAPE_INLINE, sizeof(U), 1};
    } else if constexpr (std::is_same_v<U, float> || std::is_same_v<U, double>) {
        return {KEEL_FIELD_KIND_FLOAT, KEEL_FIELD_SHAPE_INLINE, sizeof(U), 1};
    } else {
        static_assert(always_false<U>, "keel: this member type can't be mapped; wrap it in keel::Opaque<T>");
        return {};
    }
}

template<class E>
constexpr Map pointee() {
    using U = std::remove_cv_t<E>;
    if constexpr (std::is_void_v<U> || std::is_function_v<U>) {
        return {KEEL_FIELD_KIND_OPAQUE, KEEL_FIELD_SHAPE_INLINE, 0, 1};
    } else if constexpr (is_char<U>) {
        static_assert(always_false<U>, "keel: char pointers and slices aren't text; use keel::Name, or uint8_t");
        return {};
    } else if constexpr (scalar_like<U>) {
        return scalar<U>();
    } else {
        return {KEEL_FIELD_KIND_OPAQUE, KEEL_FIELD_SHAPE_INLINE, sizeof(U), 1};
    }
}

template<class M>
constexpr Map map() {
    using U = std::remove_cv_t<M>;
    if constexpr (std::is_same_v<U, Name> || std::is_same_v<U, KeelName>) {
        return {KEEL_FIELD_KIND_TEXT, KEEL_FIELD_SHAPE_SLICE, 1, 1};
    } else if constexpr (is_slice<U>::value) {
        Map e = pointee<typename U::elem>();
        return {e.kind, KEEL_FIELD_SHAPE_SLICE, e.size, 1};
    } else if constexpr (is_opaque<U>::value) {
        return {KEEL_FIELD_KIND_OPAQUE, KEEL_FIELD_SHAPE_INLINE, sizeof(typename U::type), 1};
    } else if constexpr (handle<U>::value) {
        return {KEEL_FIELD_KIND_OPAQUE, KEEL_FIELD_SHAPE_INLINE, sizeof(U), 1};
    } else if constexpr (std::is_array_v<U> || is_std_array<U>::value) {
        using E = std::remove_cv_t<typename element<U>::type>;
        if constexpr (is_char<E>) {
            static_assert(std::is_same_v<E, char> && (std::rank_v<U> == 1 || is_std_array<U>::value), "keel: text is a one-dimensional char[N]");
            return {KEEL_FIELD_KIND_TEXT, KEEL_FIELD_SHAPE_INLINE, 1, sizeof(U)};
        } else {
            static_assert(scalar_like<E>, "keel: arrays hold numbers only; wrap an array of structs in keel::Opaque<T>");
            Map e = scalar<E>();
            return {e.kind, KEEL_FIELD_SHAPE_INLINE, e.size, sizeof(U) / sizeof(E)};
        }
    } else if constexpr (std::is_pointer_v<U>) {
        Map e = pointee<std::remove_pointer_t<U>>();
        return {e.kind, KEEL_FIELD_SHAPE_POINTER, e.size, 1};
    } else if constexpr (std::is_same_v<U, KeelSlice>) {
        static_assert(always_false<U>, "keel: KeelSlice has no element type; use keel::Slice<T>");
        return {};
    } else {
        return scalar<U>();
    }
}

constexpr std::size_t name_capacity = 64;
uint64_t keel_field_name_is_longer_than_63_bytes();
void keel_member_names_starting_with_keel_are_reserved();

struct Leaf {
    char name[name_capacity];
    uint64_t name_len;
    uint64_t offset;
    Map map;
};

struct CountLeaves {
    std::size_t count = 0;

    template<class M> constexpr void member(std::string_view, uint64_t) {
        if constexpr (nested<std::remove_cv_t<M>>) {
            CountLeaves sub;
            visit<std::remove_cv_t<M>>(sub);
            count += sub.count;
        } else {
            count += 1;
        }
    }
};

template<std::size_t N>
struct BuildLeaves {
    std::array<Leaf, N> leaves{};
    std::size_t at = 0;
    char prefix[name_capacity] = {};
    uint64_t prefix_len = 0;
    uint64_t base = 0;

    constexpr uint64_t append(char *dst, uint64_t at_, std::string_view src) {
        for (char c : src) {
            if (at_ + 1 >= name_capacity) return keel_field_name_is_longer_than_63_bytes();
            dst[at_++] = c;
        }
        return at_;
    }

    template<class M> constexpr void member(std::string_view name, uint64_t offset) {
        using U = std::remove_cv_t<M>;
        if (name.starts_with("keel_")) keel_member_names_starting_with_keel_are_reserved();
        if constexpr (nested<U>) {
            const uint64_t saved_len = prefix_len, saved_base = base;
            prefix_len = append(prefix, append(prefix, prefix_len, name), ".");
            base += offset;
            visit<U>(*this);
            prefix_len = saved_len;
            base = saved_base;
        } else {
            Leaf &l = leaves[at++];
            for (uint64_t i = 0; i < prefix_len; i++) l.name[i] = prefix[i];
            l.name_len = append(l.name, prefix_len, name);
            l.offset = base + offset;
            l.map = map<M>();
        }
    }
};

constexpr uint64_t fnv(uint64_t h, uint64_t v, unsigned bytes) {
    for (unsigned i = 0; i < bytes; i++) {
        h ^= static_cast<uint8_t>(v >> (8u * i));
        h *= KEEL_IMPL_FNV_PRIME;
    }
    return h;
}

constexpr uint64_t hash(const KeelStruct &s) {
    uint64_t h = KEEL_IMPL_FNV_OFFSET;
    h = fnv(h, KEEL_HASH_DOMAIN, 4);
    h = fnv(h, s.size, 8);
    h = fnv(h, s.align, 8);
    h = fnv(h, s.field_count, 8);
    for (uint64_t i = 0; i < s.field_count; i++) {
        const KeelField &f = s.fields[i];
        h = fnv(h, f.name.len, 8);
        for (uint64_t c = 0; c < f.name.len; c++) {
            h ^= static_cast<uint8_t>(f.name.ptr[c]);
            h *= KEEL_IMPL_FNV_PRIME;
        }
        h = fnv(h, f.offset, 8);
        h = fnv(h, f.size, 8);
        h = fnv(h, f.count, 8);
        h = fnv(h, f.kind, 4);
        h = fnv(h, f.shape, 4);
    }
    return h ? h : 1;
}

template<std::size_t N>
constexpr bool increasing(const std::array<Leaf, N> &leaves) {
    for (std::size_t i = 1; i < N; i++) {
        if (leaves[i].offset <= leaves[i - 1].offset) return false;
    }
    return true;
}

template<std::size_t N>
constexpr std::array<KeelField, N> fields_of(const std::array<Leaf, N> &leaves) {
    std::array<KeelField, N> out{};
    for (std::size_t i = 0; i < N; i++) {
        out[i] = KeelField{KeelName{leaves[i].name, leaves[i].name_len}, leaves[i].offset,
            leaves[i].map.size, leaves[i].map.count, leaves[i].map.kind, leaves[i].map.shape};
    }
    return out;
}

// load time: the computed offsets of a reflected struct against a real object
template<class T>
bool layout_real() {
    if constexpr (listed<T>::value) {
        return true;
    } else {
        static const T object{};
        auto ptrs = bind<member_count<T>()>(object);
        const char *base = reinterpret_cast<const char *>(&object);
        return [&]<std::size_t... I>(std::index_sequence<I...>) {
            return ((static_cast<uint64_t>(reinterpret_cast<const char *>(std::get<I>(ptrs)) - base) == reflected_offset<T, I>()
                && (!nested<member_t<T, I>> || layout_real<member_t<T, I>>())) && ...);
        }(std::make_index_sequence<member_count<T>()>{});
    }
}

} // namespace detail

template<class T>
struct Described {
    static_assert(std::is_standard_layout_v<T>, "keel: a described type must be standard-layout");
    static_assert(std::is_trivially_copyable_v<T>, "keel: a described type must be trivially copyable: keel copies and migrates its bytes");
    static_assert(std::is_default_constructible_v<T>, "keel: a described type needs a default (default member initializers)");

    static constexpr std::size_t count = [] {
        detail::CountLeaves c;
        detail::visit<T>(c);
        return c.count;
    }();

    static constexpr detail::BuildLeaves<count> built = [] {
        detail::BuildLeaves<count> b;
        detail::visit<T>(b);
        return b;
    }();
    static_assert(detail::increasing(built.leaves), "keel: KEEL_TYPE lists members in declaration order, each once");

    static constexpr std::array<KeelField, count> fields = detail::fields_of(built.leaves);
    static constexpr std::string_view name = detail::type_name<T>();
    static constexpr KeelStruct desc = {KeelName{name.data(), name.size()}, sizeof(T), alignof(T), fields.data(), count};
    static constexpr KeelStructHash hash = {detail::hash(desc)};
};

template<class T> inline constexpr T default_of{};

template<class T>
constexpr const KeelStruct *desc_of() {
    if constexpr (std::is_void_v<T>) return nullptr;
    else return &Described<T>::desc;
}
template<class T>
constexpr KeelStructHash hash_of() {
    if constexpr (std::is_void_v<T>) return KeelStructHash{0};
    else return Described<T>::hash;
}
template<class T>
constexpr const void *default_ptr() {
    if constexpr (std::is_void_v<T>) return nullptr;
    else return &default_of<T>;
}


// ################################################################################ //
// # ERRORS && RESULT                                                             # //
// ################################################################################ //

struct Error {
    KeelOutcome outcome;
};

namespace detail {

void keel_error_names();
template<class E, class = void> struct named_errors : std::false_type {};
template<class E> struct named_errors<E, std::void_t<decltype(keel_error_names(Tag<E>{}))>> : std::true_type {};

inline constexpr std::size_t error_probe = 64;

// enumerators run 1, 2, 3... with no gap; their names come from the compiler
template<class E>
constexpr std::size_t error_count() {
    std::size_t n = 0;
    [&]<std::size_t... I>(std::index_sequence<I...>) {
        ((n == I && !value_name<static_cast<E>(I + 1)>().empty() ? void(n++) : void()), ...);
    }(std::make_index_sequence<error_probe>{});
    return n;
}

template<class E>
constexpr std::string_view error_name(uint32_t value) {
    if constexpr (named_errors<E>::value) {
        for (const auto &e : keel_error_names(Tag<E>{})) {
            if (static_cast<uint32_t>(e.first) == value) return e.second;
        }
        return {};
    } else {
        std::string_view out;
        [&]<std::size_t... I>(std::index_sequence<I...>) {
            ((value == I + 1 ? void(out = value_name<static_cast<E>(I + 1)>()) : void()), ...);
        }(std::make_index_sequence<error_probe>{});
        return out;
    }
}

template<class E>
constexpr bool check_errors() {
    static_assert(std::is_enum_v<E> && sizeof(E) == 4 && std::is_unsigned_v<std::underlying_type_t<E>>,
        "keel: an error type is an enum class with a uint32_t underlying type");
    if constexpr (!named_errors<E>::value) {
        static_assert(error_count<E>() > 0, "keel: an error enum starts at 1 (wire code USER_BASE + value)");
        static_assert(value_name<static_cast<E>(0)>().empty(), "keel: an error enum has no value 0");
    }
    return true;
}

} // namespace detail

template<class T = void, class E = void>
class [[nodiscard]] Result {
public:
    constexpr Result(T value) : value_(std::move(value)) {}
    constexpr Result(Error e) : outcome_(e.outcome) {}
    template<class F, std::enable_if_t<std::is_same_v<F, E> && !std::is_void_v<F>, int> = 0>
    constexpr Result(F e) : outcome_(KEEL_OUTCOME_USER_BASE + static_cast<uint32_t>(e)), own_(true) {}

    constexpr bool ok() const { return outcome_ == KEEL_OUTCOME_OK; }
    constexpr explicit operator bool() const { return ok(); }
    constexpr KeelOutcome outcome() const { return outcome_; }
    constexpr Error err() const { return {outcome_}; }
    constexpr bool is_user() const { return outcome_ >= KEEL_OUTCOME_USER_BASE; }
    constexpr bool own() const { return own_; }
    template<class F = E> constexpr F error() const { return static_cast<F>(outcome_ - KEEL_OUTCOME_USER_BASE); }

    constexpr T &value() { return value_; }
    constexpr const T &value() const { return value_; }
    constexpr T &operator*() { return value_; }
    constexpr const T &operator*() const { return value_; }
    constexpr T *operator->() { return &value_; }
    constexpr const T *operator->() const { return &value_; }

private:
    T value_{};
    KeelOutcome outcome_ = KEEL_OUTCOME_OK;
    bool own_ = false;
};

template<class E>
class [[nodiscard]] Result<void, E> {
public:
    constexpr Result() = default;
    constexpr Result(Error e) : outcome_(e.outcome) {}
    template<class F, std::enable_if_t<std::is_same_v<F, E> && !std::is_void_v<F>, int> = 0>
    constexpr Result(F e) : outcome_(KEEL_OUTCOME_USER_BASE + static_cast<uint32_t>(e)), own_(true) {}

    constexpr bool ok() const { return outcome_ == KEEL_OUTCOME_OK; }
    constexpr explicit operator bool() const { return ok(); }
    constexpr KeelOutcome outcome() const { return outcome_; }
    constexpr Error err() const { return {outcome_}; }
    constexpr bool is_user() const { return outcome_ >= KEEL_OUTCOME_USER_BASE; }
    constexpr bool own() const { return own_; }
    template<class F = E> constexpr F error() const { return static_cast<F>(outcome_ - KEEL_OUTCOME_USER_BASE); }

private:
    KeelOutcome outcome_ = KEEL_OUTCOME_OK;
    bool own_ = false;
};


// ################################################################################ //
// # ACTIONS                                                                      # //
// ################################################################################ //

class Runtime;

namespace detail {

template<class P> constexpr bool is_runtime = std::is_same_v<std::remove_cvref_t<P>, Runtime>;

template<class... P> struct params {
    static_assert(sizeof...(P) == 0, "keel: an action takes at most a const keel::Runtime & and one argument");
    static constexpr bool has_rt = false;
    using arg = void;
};
template<class P> struct params<P> {
    static constexpr bool has_rt = is_runtime<P>;
    using arg = std::conditional_t<is_runtime<P>, void, std::remove_cvref_t<P>>;
};
template<class Rt, class P> struct params<Rt, P> {
    static_assert(is_runtime<Rt>, "keel: the keel::Runtime comes first");
    static constexpr bool has_rt = true;
    using arg = std::remove_cvref_t<P>;
};

template<class R> struct returns {
    using ret = R;
    using error = void;
    static constexpr bool result = false;
};
template<class T, class E> struct returns<Result<T, E>> {
    using ret = T;
    using error = E;
    static constexpr bool result = true;
};

template<class F> struct fn;
#define KEEL__MEMBER_FN(CONST, NOEXCEPT, READONLY) \
    template<class S_, class R_, class... P> struct fn<R_ (S_::*)(P...) CONST NOEXCEPT> { \
        using S = S_; using R = R_; using args = params<P...>; \
        static constexpr bool readonly = READONLY; \
    };
KEEL__MEMBER_FN(, , false)
KEEL__MEMBER_FN(const, , true)
KEEL__MEMBER_FN(, noexcept, false)
KEEL__MEMBER_FN(const, noexcept, true)
#undef KEEL__MEMBER_FN

// one entry of KEEL_ACTIONS: the name, the member function type, the flags; no address
template<Fixed N, class F, KeelActionFlags Flags>
struct Act {
    using traits = fn<F>;
    using server = typename traits::S;
    using arg = typename traits::args::arg;
    using ret = typename returns<typename traits::R>::ret;
    using error = typename returns<typename traits::R>::error;
    static constexpr std::string_view name = N.view();
    static constexpr bool lifecycle = (Flags & KEEL_ACTION_FLAG_LIFECYCLE) != 0;
    static constexpr KeelActionFlags flags = Flags | (traits::readonly ? KEEL_ACTION_FLAG_READONLY : 0);
    static_assert([] { if constexpr (std::is_void_v<error>) return true; else return check_errors<error>(); }());
    static_assert(!(lifecycle && traits::readonly), "keel: a lifecycle action can't be const");
};

// an action known only by its types (a server without a C++ declaration)
template<class A, class R, class E>
struct Remote {
    using arg = A;
    using ret = R;
    using error = E;
    static constexpr bool lifecycle = false;
};

template<class... A> struct ActionList {};
template<auto... F> struct BindList {};
template<class V, class... A> using actions_list = ActionList<A...>;
template<auto V, auto... F> using binds_list = BindList<F...>;

template<std::size_t I, class... A> struct at;
template<class A, class... R> struct at<0, A, R...> { using type = A; };
template<std::size_t I, class A, class... R> struct at<I, A, R...> : at<I - 1, R...> {};

template<Fixed N, class... A>
constexpr std::size_t index_of(ActionList<A...>) {
    std::size_t i = 0, found = sizeof...(A);
    ((A::name == N.view() && found == sizeof...(A) ? void(found = i) : void(), i++), ...);
    return found;
}

template<class S> using actions_of = decltype(S::template keel_action_types<S>());

template<class S, Fixed N>
struct find_act {
    template<class... A> static auto pick(ActionList<A...>) {
        constexpr std::size_t i = index_of<N>(ActionList<A...>{});
        static_assert(i < sizeof...(A), "keel: this server has no such action");
        return static_cast<typename at<i, A...>::type *>(nullptr);
    }
    using type = std::remove_pointer_t<decltype(pick(actions_of<S>{}))>;
};

struct DepEntry {
    Name name;
    KeelVersion want;

    constexpr DepEntry(Name n, uint32_t major, uint32_t minor, uint32_t patch) : name(n), want(Version{major, minor, patch}) {}
    constexpr DepEntry(Name n, KeelVersion v) : name(n), want(v) {}
};
template<class S> constexpr DepEntry dep_of() { return DepEntry{S::keel_name, S::keel_version}; }
template<class... D> constexpr std::array<KeelDependency, sizeof...(D)> dependencies(D... d) {
    return {KeelDependency{KeelName(d.name), d.want}...};
}

} // namespace detail


// ################################################################################ //
// # RUNTIME                                                                      # //
// ################################################################################ //

template<class S>
struct Sid {
    KeelServerId id{KEEL_SERVER_ID_INVALID};
    bool unguarded = false;

    using server = S;
    static constexpr bool keel_handle = true;
};

template<class A>
struct Aid {
    KeelActionId id{KEEL_SERVER_ID_INVALID, KEEL_ACTION_ID_INVALID};

    using action = A;
    static constexpr bool keel_handle = true;
};

template<class A>
struct Direct {
    KeelActionFn fn = nullptr;
    void *state = nullptr;

    using action = A;
    static constexpr bool keel_handle = true;
};

// a handle type to keep in a state: keel::Action<ZCounter, "add">
template<class S, detail::Fixed N> using Action = Aid<typename detail::find_act<S, N>::type>;

template<class S> constexpr KeelServerFlags flags_of() {
    if constexpr (requires { S::keel_flags; }) {
        static_assert(std::is_same_v<std::remove_cv_t<decltype(S::keel_flags)>, ServerFlags>, "keel: keel_flags is a keel::ServerFlags, e.g. {.pinned = true}");
        return S::keel_flags;
    }
    else return 0;
}

class [[nodiscard]] Scope {
public:
    Scope() = default;
    Scope(const KeelRuntime *rt, KeelServerId id) : rt_(rt), id_(id) {}
    Scope(const Scope &) = delete;
    Scope &operator=(const Scope &) = delete;
    Scope(Scope &&o) noexcept : rt_(o.rt_), id_(o.id_) { o.rt_ = nullptr; }
    Scope &operator=(Scope &&o) noexcept {
        if (this != &o) {
            leave();
            rt_ = o.rt_;
            id_ = o.id_;
            o.rt_ = nullptr;
        }
        return *this;
    }
    ~Scope() { leave(); }

    void leave() {
        if (rt_) (void)rt_->server_leave(rt_, id_);
        rt_ = nullptr;
    }

private:
    const KeelRuntime *rt_ = nullptr;
    KeelServerId id_{KEEL_SERVER_ID_INVALID};
};

class Runtime {
public:
    const KeelRuntime *raw;

    constexpr Runtime(const KeelRuntime *r) : raw(r) {}

    template<class S>
    Result<Sid<S>> server() const {
        KeelServerId sid{KEEL_SERVER_ID_INVALID};
        KeelOutcome o = raw->find_server(raw, S::keel_name, &sid);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        KeelVersion v{0};
        KeelServerFlags flags = 0;
        o = raw->server_info(raw, sid, nullptr, &v, &flags, nullptr);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        if (!keel_version_satisfies(v, S::keel_version)) return Error{KEEL_OUTCOME_VERSION};
        return Sid<S>{sid, (flags & KEEL_SERVER_FLAG_PINNED) && (flags & KEEL_SERVER_FLAG_SELF_SYNC)};
    }

    template<detail::Fixed N, class S>
    Result<Aid<typename detail::find_act<S, N>::type>> action(Sid<S> server) const {
        using A = typename detail::find_act<S, N>::type;
        return resolve<A>(server.id, Name(N.s, N.view().size()));
    }

    template<class A, class R, class E = void>
    Result<Aid<detail::Remote<A, R, E>>> find_action(Name server, Name action) const {
        KeelServerId sid{KEEL_SERVER_ID_INVALID};
        KeelOutcome o = raw->find_server(raw, server, &sid);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return resolve<detail::Remote<A, R, E>>(sid, action);
    }

    template<class A, class Arg = typename A::arg> requires (!std::is_void_v<Arg>)
    Result<typename A::ret, typename A::error> call(Aid<A> action, const Arg &arg) const {
        static_assert(!A::lifecycle, "keel: this is a lifecycle action, use Runtime::lifecycle");
        return invoke<A>(raw->call_ptr, action.id, &arg);
    }
    template<class A> requires std::is_void_v<typename A::arg>
    Result<typename A::ret, typename A::error> call(Aid<A> action) const {
        static_assert(!A::lifecycle, "keel: this is a lifecycle action, use Runtime::lifecycle");
        return invoke<A>(raw->call_ptr, action.id, nullptr);
    }
    template<class A, class Arg = typename A::arg> requires (!std::is_void_v<Arg>)
    Result<typename A::ret, typename A::error> lifecycle(Aid<A> action, const Arg &arg) const {
        static_assert(A::lifecycle, "keel: this isn't a lifecycle action, use Runtime::call");
        return invoke<A>(raw->call_lifecycle, action.id, &arg);
    }
    template<class A> requires std::is_void_v<typename A::arg>
    Result<typename A::ret, typename A::error> lifecycle(Aid<A> action) const {
        static_assert(A::lifecycle, "keel: this isn't a lifecycle action, use Runtime::call");
        return invoke<A>(raw->call_lifecycle, action.id, nullptr);
    }

    // one shot: find the server, the action, then call
    template<class S, detail::Fixed N, class... Arg>
    auto call(const Arg &...arg) const -> Result<typename detail::find_act<S, N>::type::ret, typename detail::find_act<S, N>::type::error> {
        auto sid = server<S>();
        if (!sid) return sid.err();
        auto aid = action<N>(*sid);
        if (!aid) return aid.err();
        if constexpr (detail::find_act<S, N>::type::lifecycle) return lifecycle(*aid, arg...);
        else return call(*aid, arg...);
    }

    // pinned servers only: the state and the functions, without keel in between (rules A7)
    template<class S>
    Result<const S *> read(Sid<S> s) const {
        static_assert(flags_of<S>() & KEEL_SERVER_FLAG_PINNED, "keel: the state of a server is private, only pinned servers can be read directly");
        const void *p = nullptr;
        KeelOutcome o = raw->server_read(raw, s.id, hash_of<S>(), &p);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return static_cast<const S *>(p);
    }
    template<class S>
    Result<S *> write(Sid<S> s) const {
        static_assert(flags_of<S>() & KEEL_SERVER_FLAG_PINNED, "keel: the state of a server is private, only pinned servers can be written directly");
        void *p = nullptr;
        KeelOutcome o = raw->server_write(raw, s.id, hash_of<S>(), &p);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return static_cast<S *>(p);
    }
    template<class A>
    Result<Direct<A>> direct(Aid<A> action) const {
        using S = typename A::server;
        static_assert(flags_of<S>() & KEEL_SERVER_FLAG_PINNED, "keel: only the actions of a pinned server can be called directly");
        static_assert(!A::lifecycle, "keel: a lifecycle action can't be called directly");
        Direct<A> d;
        KeelOutcome o = raw->action_impl(raw, action.id, hash_of<typename A::arg>(), hash_of<typename A::ret>(), &d.fn);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        o = raw->server_write(raw, KeelServerId{action.id._sid}, hash_of<S>(), &d.state);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return d;
    }
    template<class A, class Arg = typename A::arg> requires (!std::is_void_v<Arg>)
    Result<typename A::ret, typename A::error> call(Direct<A> d, const Arg &arg) const {
        return invoke_direct<A>(d, &arg);
    }
    template<class A> requires std::is_void_v<typename A::arg>
    Result<typename A::ret, typename A::error> call(Direct<A> d) const {
        return invoke_direct<A>(d, nullptr);
    }

    template<class S> Result<> enter_read(Sid<S> s) const { return s.unguarded ? Result<>{} : check(raw->server_enter_read(raw, s.id)); }
    template<class S> Result<> enter_write(Sid<S> s) const { return s.unguarded ? Result<>{} : check(raw->server_enter_write(raw, s.id)); }
    template<class S> Result<> leave(Sid<S> s) const { return s.unguarded ? Result<>{} : check(raw->server_leave(raw, s.id)); }
    template<class S> Result<Scope> scoped_read(Sid<S> s) const { return scoped(s, raw->server_enter_read); }
    template<class S> Result<Scope> scoped_write(Sid<S> s) const { return scoped(s, raw->server_enter_write); }

    KeelOutcome call_ir(KeelActionId action, const KeelArgList &args, KeelArgList &rets) const {
        return raw->call_ir(raw, action, &args, &rets);
    }

    Result<> thread_start() const { return check(raw->thread_start(raw)); }
    Result<> thread_exit() const { return check(raw->thread_exit(raw)); }
    Result<> safepoint(uint64_t min_delay_ns = 0) const { return check(raw->safepoint(raw, min_delay_ns)); }

    Result<void *> alloc(uint64_t size, uint64_t align) const {
        void *p = nullptr;
        KeelOutcome o = raw->alloc(raw, size, align, &p);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return p;
    }
    void free(void *p, uint64_t size, uint64_t align) const { raw->free(raw, p, size, align); }
    Result<void *> push(uint64_t size, uint64_t align) const {
        void *p = nullptr;
        KeelOutcome o = raw->scratch_push(raw, size, align, &p);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return p;
    }
    uint64_t mark() const { return raw->scratch_mark(raw); }
    void restore(uint64_t m) const { raw->scratch_restore(raw, m); }

    Name last_error() const { return Name::from(raw->last_error(raw)); }
    void set_error(Name message) const { raw->set_error(raw, message); }

private:
    static Result<> check(KeelOutcome o) { return o == KEEL_OUTCOME_OK ? Result<>{} : Result<>{Error{o}}; }

    template<class S>
    Result<Scope> scoped(Sid<S> s, KeelServerEnterFn enter) const {
        if (s.unguarded) return Scope{};
        KeelOutcome o = enter(raw, s.id);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        return Scope{raw, s.id};
    }

    template<class A>
    Result<Aid<A>> resolve(KeelServerId server, Name name) const {
        KeelActionId aid{KEEL_SERVER_ID_INVALID, KEEL_ACTION_ID_INVALID};
        KeelOutcome o = raw->find_action(raw, server, name, &aid);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        const KeelStruct *arg = nullptr, *ret = nullptr;
        KeelActionFlags flags = 0;
        o = raw->action_info(raw, aid, &arg, &ret, &flags);
        if (o != KEEL_OUTCOME_OK) return Error{o};
        if (keel_struct_hash(arg)._h != hash_of<typename A::arg>()._h || keel_struct_hash(ret)._h != hash_of<typename A::ret>()._h
            || ((flags & KEEL_ACTION_FLAG_LIFECYCLE) != 0) != A::lifecycle) {
            raw->set_error(raw, name);
            return Error{KEEL_OUTCOME_TYPE_MISMATCH};
        }
        return Aid<A>{aid};
    }

    template<class A>
    Result<typename A::ret, typename A::error> invoke(KeelCallPtrFn fn, KeelActionId id, const void *arg) const {
        using R = typename A::ret;
        const KeelStructHash ah = hash_of<typename A::arg>(), rh = hash_of<R>();
        if constexpr (std::is_void_v<R>) {
            KeelOutcome o = fn(raw, id, ah, arg, rh, nullptr);
            if (o != KEEL_OUTCOME_OK) return Error{o};
            return {};
        } else {
            R ret{};
            KeelOutcome o = fn(raw, id, ah, arg, rh, &ret);
            if (o != KEEL_OUTCOME_OK) return Error{o};
            return ret;
        }
    }

    template<class A>
    Result<typename A::ret, typename A::error> invoke_direct(Direct<A> d, const void *arg) const {
        using R = typename A::ret;
        if constexpr (std::is_void_v<R>) {
            KeelOutcome o = d.fn(d.state, raw, arg, nullptr);
            if (o != KEEL_OUTCOME_OK) return Error{o};
            return {};
        } else {
            R ret{};
            KeelOutcome o = d.fn(d.state, raw, arg, &ret);
            if (o != KEEL_OUTCOME_OK) return Error{o};
            return ret;
        }
    }
};


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

namespace detail {

template<class E>
KeelOutcome fail(const KeelRuntime *rt, KeelOutcome o, bool own) {
    if constexpr (!std::is_void_v<E>) {
        if (o >= KEEL_OUTCOME_USER_BASE) {
            const std::string_view name = error_name<E>(o - KEEL_OUTCOME_USER_BASE);
            if (name.empty()) {
                if (!own) return o;
                rt->set_error(rt, Name("keel: an error value outside its enum"));
                return KEEL_OUTCOME_INVALID_ARG;
            }
            if (rt->last_error(rt).len == 0) rt->set_error(rt, KeelName{name.data(), name.size()});
        }
    }
    return o;
}

template<class A, auto F>
KeelOutcome action_shim(void *state, const KeelRuntime *rt, const void *arg, void *ret) noexcept {
    using Fn = fn<decltype(F)>;
    using Arg = typename A::arg;
    using Out = returns<typename Fn::R>;
    auto *self = static_cast<typename Fn::S *>(state);
    const Runtime r{rt};
    auto call = [&]() -> decltype(auto) {
        if constexpr (Fn::args::has_rt && !std::is_void_v<Arg>) return (self->*F)(r, *static_cast<const Arg *>(arg));
        else if constexpr (Fn::args::has_rt) return (self->*F)(r);
        else if constexpr (!std::is_void_v<Arg>) return (self->*F)(*static_cast<const Arg *>(arg));
        else return (self->*F)();
    };
    if constexpr (std::is_void_v<typename Fn::R>) {
        call();
        return KEEL_OUTCOME_OK;
    } else if constexpr (!Out::result) {
        *static_cast<typename Out::ret *>(ret) = call();
        return KEEL_OUTCOME_OK;
    } else {
        auto result = call();
        if (!result.ok()) return fail<typename Out::error>(rt, result.outcome(), result.own());
        if constexpr (!std::is_void_v<typename Out::ret>) *static_cast<typename Out::ret *>(ret) = *result;
        return KEEL_OUTCOME_OK;
    }
}

template<class S, auto F>
auto hook(S *self, const Runtime &r) {
    using Fn = fn<decltype(F)>;
    static_assert(std::is_void_v<typename Fn::args::arg>, "keel: keel_patch and keel_deinit take no argument, only an optional const keel::Runtime &");
    if constexpr (Fn::args::has_rt) return (self->*F)(r);
    else return (self->*F)();
}

template<class S>
KeelOutcome patch_shim(void *state, const KeelRuntime *rt) noexcept {
    using R = typename fn<decltype(&S::keel_patch)>::R;
    if constexpr (std::is_void_v<R>) {
        hook<S, &S::keel_patch>(static_cast<S *>(state), Runtime{rt});
        return KEEL_OUTCOME_OK;
    } else {
        auto result = hook<S, &S::keel_patch>(static_cast<S *>(state), Runtime{rt});
        return result.ok() ? KEEL_OUTCOME_OK : fail<typename returns<R>::error>(rt, result.outcome(), result.own());
    }
}

template<class S>
void deinit_shim(void *state, const KeelRuntime *rt) noexcept {
    static_assert(std::is_void_v<typename fn<decltype(&S::keel_deinit)>::R>, "keel: keel_deinit returns void");
    hook<S, &S::keel_deinit>(static_cast<S *>(state), Runtime{rt});
}

template<class S, class... A, auto... F>
constexpr auto action_manifests(ActionList<A...>, BindList<F...>) {
    static_assert(sizeof...(A) == sizeof...(F), "keel: unreachable: actions and bindings differ");
    static_assert((std::is_same_v<typename A::server, S> && ...), "keel: an action of this server belongs to another struct");
    return std::array<KeelActionManifest, sizeof...(A)>{KeelActionManifest{KeelName{A::name.data(), A::name.size()}, A::flags,
        desc_of<typename A::arg>(), default_ptr<typename A::arg>(), desc_of<typename A::ret>(), &action_shim<A, F>}...};
}

template<class... A>
constexpr bool unique_names(ActionList<A...>) {
    std::array<std::string_view, sizeof...(A)> names{A::name...};
    for (std::size_t i = 0; i < names.size(); i++) {
        for (std::size_t j = 0; j < i; j++) {
            if (names[i] == names[j]) return false;
        }
    }
    return true;
}
template<class... A>
constexpr std::size_t lifecycles(ActionList<A...>) { return (std::size_t{0} + ... + std::size_t{A::lifecycle}); }

template<class S>
constexpr auto dependencies_of() {
    if constexpr (requires { S::keel_dependency_list(); }) return S::keel_dependency_list();
    else return std::array<KeelDependency, 0>{};
}

// `using keel_contract = CounterApi;`: the server matches its published view one to one
template<class... A, class... C>
constexpr bool same_actions(ActionList<A...>, ActionList<C...>) {
    if constexpr (sizeof...(A) != sizeof...(C)) {
        return false;
    } else {
        return ((A::name == C::name && std::is_same_v<typename A::arg, typename C::arg> && std::is_same_v<typename A::ret, typename C::ret>
            && std::is_same_v<typename A::error, typename C::error> && A::flags == C::flags) && ...);
    }
}

template<class S>
struct Server {
    using actions = actions_of<S>;
    static_assert(requires { S::keel_name; S::keel_version; }, "keel: a server needs static constexpr keel_name and keel_version");
    static_assert(std::is_same_v<std::remove_cv_t<decltype(S::keel_name)>, Name>, "keel: keel_name is a keel::Name");
    static_assert(std::is_same_v<std::remove_cv_t<decltype(S::keel_version)>, Version>, "keel: keel_version is a keel::Version, e.g. {0, 1, 0}");
    static_assert(unique_names(actions{}), "keel: two actions of this server share a name");
    static_assert(lifecycles(actions{}) <= 1, "keel: a server has at most one lifecycle action");
    static_assert((lifecycles(actions{}) == 1) != ((flags_of<S>() & KEEL_SERVER_FLAG_NO_LIFECYCLE) != 0),
        "keel: a server needs a lifecycle action, or KEEL_SERVER_FLAG_NO_LIFECYCLE and none");
    static constexpr bool contract_ok = [] {
        if constexpr (requires { typename S::keel_contract; }) {
            using C = typename S::keel_contract;
            return S::keel_name.view() == C::keel_name.view() && S::keel_version == C::keel_version && same_actions(actions{}, actions_of<C>{});
        } else {
            return true;
        }
    }();
    static_assert(contract_ok, "keel: this server differs from its keel_contract (name, version or actions)");

    static constexpr auto action_array = action_manifests<S>(actions{}, decltype(S::template keel_action_bind<S>()){});
    static constexpr auto dependency_array = dependencies_of<S>();
    static constexpr KeelServerManifest manifest = {S::keel_name, S::keel_version, flags_of<S>(), desc_of<S>(), &default_of<S>,
        [] { if constexpr (requires { &S::keel_deinit; }) return &deinit_shim<S>; else return KeelServerDeinitFn{nullptr}; }(),
        [] { if constexpr (requires { &S::keel_patch; }) return &patch_shim<S>; else return KeelServerPatchFn{nullptr}; }(),
        action_array.data(), action_array.size(), dependency_array.data(), dependency_array.size()};
};

template<class T>
bool layout_ok() {
    if constexpr (std::is_void_v<T>) return true;
    else return layout_real<T>();
}
template<class... A>
bool action_layouts_ok(ActionList<A...>) {
    return ((layout_ok<typename A::arg>() && layout_ok<typename A::ret>()) && ...);
}

} // namespace detail

constexpr KeelPluginManifest plugin(Name name, Version v) {
    return {KEEL_ABI_VERSION, name, v, nullptr, 0};
}

// registers the servers, after checking every reflected layout against the real one
template<class... S>
KeelOutcome build(const KeelBuilder *b) {
    if (!((detail::layout_ok<S>() && detail::action_layouts_ok(detail::actions_of<S>{})) && ...)) return KEEL_OUTCOME_INVALID_ARG;
    for (const KeelServerManifest *m : {&detail::Server<S>::manifest...}) {
        KeelOutcome o = b->register_server(b, m);
        if (o != KEEL_OUTCOME_OK) return o;
    }
    return KEEL_OUTCOME_OK;
}

} // namespace keel


// ################################################################################ //
// # MACROS                                                                       # //
// ################################################################################ //

#define KEEL__CAT(a, b) KEEL__CAT_(a, b)
#define KEEL__CAT_(a, b) a##b
#define KEEL__UNPACK(...) __VA_ARGS__
#define KEEL__SECOND(a, b, ...) b
#define KEEL__SECOND_(...) KEEL__SECOND(__VA_ARGS__)
#define KEEL__PARENS ()
#define KEEL__EVAL(...) KEEL__EVAL4(KEEL__EVAL4(KEEL__EVAL4(KEEL__EVAL4(__VA_ARGS__))))
#define KEEL__EVAL4(...) KEEL__EVAL3(KEEL__EVAL3(KEEL__EVAL3(KEEL__EVAL3(__VA_ARGS__))))
#define KEEL__EVAL3(...) KEEL__EVAL2(KEEL__EVAL2(KEEL__EVAL2(KEEL__EVAL2(__VA_ARGS__))))
#define KEEL__EVAL2(...) KEEL__EVAL1(KEEL__EVAL1(KEEL__EVAL1(KEEL__EVAL1(__VA_ARGS__))))
#define KEEL__EVAL1(...) __VA_ARGS__
#define KEEL__MAP(f, d, ...) __VA_OPT__(KEEL__EVAL(KEEL__MAP_(f, d, __VA_ARGS__)))
#define KEEL__MAP_(f, d, x, ...) f(d, x) __VA_OPT__(KEEL__MAP_AGAIN KEEL__PARENS (f, d, __VA_ARGS__))
#define KEEL__MAP_AGAIN() KEEL__MAP_
#define KEEL__APPLY(m, ...) KEEL__APPLY_(m, __VA_ARGS__)
#define KEEL__APPLY_(m, ...) m(__VA_ARGS__)

// KEEL_ACTIONS(KEEL_LIFECYCLE(init), add, KEEL_MAIN(draw)): KEEL_LIFECYCLE and KEEL_MAIN are markers, not macros
#define KEEL__ACT_KEEL_LIFECYCLE(x) ~, (x, KEEL_ACTION_FLAG_LIFECYCLE)
#define KEEL__ACT_KEEL_MAIN(x) ~, (x, KEEL_ACTION_FLAG_MAIN_THREAD)
#define KEEL__ACT_ROW(e) KEEL__SECOND_(KEEL__ACT_ ## e, (e, 0), ~)
#define KEEL__ACT_TYPE(d, e) KEEL__APPLY(KEEL__ACT_TYPE_, KEEL__UNPACK KEEL__ACT_ROW(e))
#define KEEL__ACT_TYPE_(x, flags) , ::keel::detail::Act<#x, decltype(&keel_S::x), (flags)>
#define KEEL__ACT_BIND(d, e) KEEL__APPLY(KEEL__ACT_BIND_, KEEL__UNPACK KEEL__ACT_ROW(e))
#define KEEL__ACT_BIND_(x, flags) , &keel_S::x
#define KEEL_ACTIONS(...) \
    template<class keel_S> static constexpr auto keel_action_types() { \
        return ::keel::detail::actions_list<void KEEL__MAP(KEEL__ACT_TYPE, ~, __VA_ARGS__)>{}; \
    } \
    template<class keel_S> static constexpr auto keel_action_bind() { \
        return ::keel::detail::binds_list<nullptr KEEL__MAP(KEEL__ACT_BIND, ~, __VA_ARGS__)>{}; \
    }

// KEEL_DEPENDENCIES(ZCounter, KEEL_DEP("audio", 0, 2, 0)): a server or view type, or a name and version
#define KEEL__DEP_KEEL_DEP(...) ~, ::keel::detail::DepEntry(__VA_ARGS__)
#define KEEL__DEP(d, e) , KEEL__SECOND_(KEEL__DEP_ ## e, ::keel::detail::dep_of<e>(), ~)
#define KEEL_DEPENDENCIES(...) \
    static constexpr auto keel_dependency_list() { \
        return [](auto, auto... d) { return ::keel::detail::dependencies(d...); }(0 KEEL__MAP(KEEL__DEP, ~, __VA_ARGS__)); \
    }

// escape hatch: an explicit member list, offsets from offsetof (alignas, packing, non-aggregates)
#define KEEL__VISIT(T, m) keel_v.template member<decltype(T::m)>(#m, offsetof(T, m));
#define KEEL_TYPE(T, ...) \
    template<class V> constexpr void keel_visit(::keel::detail::Tag<T>, V &keel_v) { KEEL__MAP(KEEL__VISIT, T, __VA_ARGS__) } \
    [[maybe_unused]] inline void keel_cover(T &keel_t) { [[maybe_unused]] auto &[__VA_ARGS__] = keel_t; }

// KEEL_PLUGIN("game", 0, 1, 0, Counter, Clock): name, version, then the servers it registers
#define KEEL_PLUGIN(name, major, minor, patch, ...) \
    KEEL_EXPORT const KeelPluginManifest keel_plugin = ::keel::plugin(name, ::keel::Version{major, minor, patch}); \
    KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b) { return ::keel::build<__VA_ARGS__>(b); }

#if defined(__clang__)
#  pragma clang diagnostic pop
#endif

#endif // KEEL_HPP
