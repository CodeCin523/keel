#ifndef COUNTER_HPP
#define COUNTER_HPP

#include "keel/keel.hpp"

#ifndef COUNTER_VARIANT
#  define COUNTER_VARIANT 1
#endif

namespace game {


// ################################################################################ //
// # TYPES                                                                        # //
// ################################################################################ //

struct Amount { int64_t amount = 1; };
struct Total { int64_t total = 0; };
struct Patches { uint32_t patches = 0; };
struct Frame { uint64_t frame = 0; };

enum class CounterError : uint32_t { Full = 1, Empty = 2 };

struct Vec { float x = 0, y = 0; };

struct Mapped {
    bool flag = false;
    uint8_t small = 0;
    int16_t delta = 0;
    uint32_t count = 0;
    int64_t big = 0;
    float ratio = 0;
    double precise = 0;
    char name[8] = "map";
    uint8_t raw[4] = {};
    int32_t grid[6] = {};
    Vec pos;
    keel::Name view;
    keel::Slice<uint64_t> items;
    keel::Slice<Vec> verts;
    keel::Slice<void> bytes;
    uint32_t *target = nullptr;
    Vec *obj = nullptr;
    void *any = nullptr;
    void (*callback)() = nullptr;
    keel::Opaque<uint64_t> blob;
};


// ################################################################################ //
// # OTHER SERVERS                                                                # //
// ################################################################################ //

// the Zig counter and the C c_counter, seen from C++
struct ZCounter {
    static constexpr keel::Name keel_name = "counter";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(add)

    keel::Result<Total, CounterError> add(Amount a);
};

struct CCounter {
    static constexpr keel::Name keel_name = "c_counter";
    static constexpr keel::Version keel_version{0, 1, 0};
    KEEL_ACTIONS(add)

    keel::Result<Total, CounterError> add(Amount a);
};


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

struct Counter {
    static constexpr keel::Name keel_name = "cpp_counter";
    static constexpr keel::Version keel_version{0, 1, COUNTER_VARIANT};
    KEEL_ACTIONS(KEEL_LIFECYCLE(init), add, peek, patches, relay, relay_c, mirror)
    KEEL_DEPENDENCIES(ZCounter, CCounter, KEEL_DEP("cpp_clock", 0, 1, 0))

    int64_t total = 0;
    char label[8] = "k";
    uint32_t patched = 0;
#if COUNTER_VARIANT >= 2
    uint32_t history = 0;
#endif
    keel::Action<ZCounter, "add"> zcounter_add;

    keel::Result<> init(const keel::Runtime &rt);
    keel::Result<Total, CounterError> add(Amount a);
    Total peek() const;
    Patches patches() const;
    keel::Result<Total, CounterError> relay(const keel::Runtime &rt, Amount a) const;
    keel::Result<Total, CounterError> relay_c(const keel::Runtime &rt, Amount a) const;
    Mapped mirror(const Mapped &m) const;
    void keel_patch();
};

struct Clock {
    static constexpr keel::Name keel_name = "cpp_clock";
    static constexpr keel::Version keel_version{0, 1, 0};
    static constexpr keel::ServerFlags keel_flags{.pinned = true, .no_lifecycle = true};
    KEEL_ACTIONS(tick)

    uint64_t frame = 0;

    Frame tick(Amount a);
};

} // namespace game

#endif // COUNTER_HPP
