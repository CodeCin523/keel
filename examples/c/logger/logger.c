#include "keel/keel.h"
#include <stdio.h>
#include <string.h>

/* the logger with keel.h: the same server as examples/abi/logger/logger.c */

#define keel_Line() (char[48], text)
KEEL_STRUCT(Line);

#define keel_Logger() (uint64_t, count), (char[48], last)
KEEL_STRUCT(Logger);

#define keel_server_Logger() "logger", 0, 1, 0
#define keel_errors_Logger() Empty
KEEL_ERRORS(Logger);
#define keel_actions_Logger() (init, KEEL_LIFECYCLE, void, void), (log, 0, Line, void)

static KeelOutcome Logger_init(Logger *self, const KeelRuntime *rt) {
    (void)rt;
    self->count = 0;
    fprintf(stderr, "[logger] ready (keel.h)\n");
    return KEEL_OUTCOME_OK;
}

static KeelOutcome Logger_log(Logger *self, const KeelRuntime *rt, const Line *arg) {
    if (arg->text[0] == 0) return KEEL_FAIL(rt, Logger, Empty);
    self->count += 1;
    memcpy(self->last, arg->text, sizeof self->last);
    fprintf(stderr, "[logger %llu] %.*s\n", (unsigned long long)self->count, (int)sizeof arg->text, arg->text);
    return KEEL_OUTCOME_OK;
}

KEEL_SERVER(Logger, 0, 0, 0);
KEEL_PLUGIN("logger", 0, 1, 0, Logger);
