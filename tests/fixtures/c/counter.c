#include "keel/keel.h"

#ifdef COUNTER_HISTORY
#  define VARIANT 2
#  define COUNTER_HISTORY_ROW , (uint32_t, history)
#else
#  define VARIANT 1
#  define COUNTER_HISTORY_ROW
#endif


/* ################################################################################ */
/* # TYPES                                                                        # */
/* ################################################################################ */

#define keel_Amount() (int64_t, amount, 1)
KEEL_STRUCT(Amount);
#define keel_Total() (int64_t, total)
KEEL_STRUCT(Total);
#define keel_Patches() (uint32_t, patches)
KEEL_STRUCT(Patches);
#define keel_Frame() (uint64_t, frame)
KEEL_STRUCT(Frame);

#define keel_Vec() (float, x), (float, y)
KEEL_STRUCT(Vec);

#define keel_Mapped() \
    (bool, flag), (uint8_t, small), (int16_t, delta), (uint32_t, count), (int64_t, big), (float, ratio), (double, precise), \
    (char[8], name, "map"), (uint8_t[4], raw), (int32_t[6], grid), (Vec, pos), (KeelName, view), \
    (KEEL_SLICE(uint64_t), items), (KEEL_SLICE(Vec), verts), (KEEL_SLICE(void), bytes), \
    (uint32_t *, target), (Vec *, obj), (void *, any), (void (*)(void), callback), (KEEL_OPAQUE(uint64_t), blob)
KEEL_STRUCT(Mapped);


/* ################################################################################ */
/* # OTHER SERVERS                                                                # */
/* ################################################################################ */

/* the Zig counter, seen from C */
#define keel_server_ZCounter() "counter", 0, 1, 0
#define keel_actions_ZCounter() (add, 0, Amount, Total)
KEEL_CALLS(ZCounter);


/* ################################################################################ */
/* # CLOCK (pinned)                                                               # */
/* ################################################################################ */

#define keel_Clock() (uint64_t, frame)
KEEL_STRUCT(Clock);
#define keel_server_Clock() "c_clock", 0, 1, 0
#define keel_actions_Clock() (tick, 0, Amount, Frame)

static KeelOutcome Clock_tick(Clock *self, const KeelRuntime *rt, const Amount *arg, Frame *ret) {
    (void)rt;
    self->frame += (uint64_t)arg->amount;
    ret->frame = self->frame;
    return KEEL_OUTCOME_OK;
}

KEEL_SERVER(Clock, KEEL_SERVER_FLAG_PINNED | KEEL_SERVER_FLAG_NO_LIFECYCLE, 0, 0);
KEEL_CALLS(Clock);
KEEL_PINNED(Clock);


/* ################################################################################ */
/* # COUNTER                                                                      # */
/* ################################################################################ */

#define keel_Counter() (int64_t, total), (char[8], label, "w"), (uint32_t, patched) COUNTER_HISTORY_ROW, (KEEL_OPAQUE(ZCounter_add_id), counter_add)
KEEL_STRUCT(Counter);
#define keel_server_Counter() "c_counter", 0, 1, VARIANT
#define keel_errors_Counter() Full, Empty
KEEL_ERRORS(Counter);
#define keel_dependencies_Counter() (ZCounter), ("c_clock", 0, 1, 0)
#define keel_actions_Counter() \
    (init, KEEL_LIFECYCLE, void, void), (add, 0, Amount, Total), (peek, 0, void, Total), (patches, 0, void, Patches), \
    (relay, 0, Amount, Total), (mirror, 0, Mapped, Mapped), (tick, 0, Amount, Frame)

static KeelOutcome Counter_init(Counter *self, const KeelRuntime *rt) {
    self->total = 10;
    return ZCounter_add_find(rt, &self->counter_add);
}

static KeelOutcome Counter_add(Counter *self, const KeelRuntime *rt, const Amount *arg, Total *ret) {
    int64_t amount = VARIANT >= 2 ? arg->amount * 2 : arg->amount;
    if (self->total + amount > 100) return KEEL_FAIL(rt, Counter, Full);
    self->total += amount;
#if VARIANT >= 2
    self->history += 1;
#endif
    ret->total = self->total;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome Counter_peek(const Counter *self, const KeelRuntime *rt, Total *ret) {
    (void)rt;
    ret->total = self->total;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome Counter_patches(const Counter *self, const KeelRuntime *rt, Patches *ret) {
    (void)rt;
    ret->patches = self->patched;
    return KEEL_OUTCOME_OK;
}

static KeelOutcome Counter_relay(const Counter *self, const KeelRuntime *rt, const Amount *arg, Total *ret) {
    return ZCounter_add_call(rt, self->counter_add, arg, ret);
}

static KeelOutcome Counter_mirror(const Counter *self, const KeelRuntime *rt, const Mapped *arg, Mapped *ret) {
    (void)self; (void)rt;
    *ret = *arg;
    ret->big += 1;
    return KEEL_OUTCOME_OK;
}

/* direct access to the pinned clock, locked around the batch (rules A7) */
static KeelOutcome Counter_tick(const Counter *self, const KeelRuntime *rt, const Amount *arg, Frame *ret) {
    (void)self;
    Clock_sid clock;
    Clock_tick_id tick;
    Clock_tick_direct_t direct;
    Clock *state;
    KeelOutcome o = Clock_find(rt, &clock);
    if (o == KEEL_OUTCOME_OK) o = Clock_tick_find(rt, &tick);
    if (o == KEEL_OUTCOME_OK) o = Clock_tick_direct(rt, tick, &direct);
    if (o == KEEL_OUTCOME_OK) o = Clock_enter_write(rt, clock);
    if (o != KEEL_OUTCOME_OK) return o;
    o = Clock_write(rt, clock, &state);
    if (o == KEEL_OUTCOME_OK) {
        state->frame += 100;
        o = Clock_tick_invoke(rt, direct, arg, ret);
    }
    KeelOutcome left = Clock_leave(rt, clock);
    return o != KEEL_OUTCOME_OK ? o : left;
}

static KeelOutcome Counter_patch(Counter *self, const KeelRuntime *rt) {
    (void)rt;
    self->patched += 1;
    return KEEL_OUTCOME_OK;
}

KEEL_SERVER(Counter, 0, Counter_patch, 0);


/* ################################################################################ */
/* # PLUGIN                                                                       # */
/* ################################################################################ */

KEEL_PLUGIN("c_counter", 0, 1, VARIANT, Clock, Counter);
