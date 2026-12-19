#include "keel/keel_abi.h"
#include <stdio.h>
#include <string.h>

/* the logger against keel_abi.h alone: the same server as examples/c/logger/logger.c, every
   description, manifest and shim written by hand. This is what keel.h generates. */

#define NAME(s) { s, sizeof(s) - 1 }
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))


/* ################################################################################ */
/* # TYPES                                                                        # */
/* ################################################################################ */

typedef struct { char text[48]; } Line;
typedef struct { uint64_t count; char last[48]; } Logger;

static const KeelField line_fields[] = {
    { NAME("text"), offsetof(Line, text), 1, 48, KEEL_FIELD_KIND_TEXT, KEEL_FIELD_SHAPE_INLINE },
};
static const KeelStruct line_struct = { NAME("Line"), sizeof(Line), _Alignof(Line), line_fields, COUNT(line_fields) };
static const Line line_default = { {0} };

static const KeelField logger_fields[] = {
    { NAME("count"), offsetof(Logger, count), sizeof(uint64_t), 1, KEEL_FIELD_KIND_UINT, KEEL_FIELD_SHAPE_INLINE },
    { NAME("last"), offsetof(Logger, last), 1, 48, KEEL_FIELD_KIND_TEXT, KEEL_FIELD_SHAPE_INLINE },
};
static const KeelStruct logger_struct = { NAME("Logger"), sizeof(Logger), _Alignof(Logger), logger_fields, COUNT(logger_fields) };
static const Logger logger_default = { 0, {0} };

#define LOGGER_EMPTY (KEEL_OUTCOME_USER_BASE + 1)


/* ################################################################################ */
/* # ACTIONS                                                                      # */
/* ################################################################################ */

static KeelOutcome init(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)rt; (void)arg; (void)ret;
    Logger *self = state;
    self->count = 0;
    fprintf(stderr, "[logger] ready (keel_abi.h)\n");
    return KEEL_OUTCOME_OK;
}

static KeelOutcome log_line(void *state, const KeelRuntime *rt, const void *arg, void *ret) {
    (void)ret;
    Logger *self = state;
    const Line *line = arg;
    if (line->text[0] == 0) {
        if (rt->last_error(rt).len == 0) rt->set_error(rt, (KeelName)NAME("Empty"));
        return LOGGER_EMPTY;
    }
    self->count += 1;
    memcpy(self->last, line->text, sizeof self->last);
    fprintf(stderr, "[logger %llu] %.*s\n", (unsigned long long)self->count, (int)sizeof line->text, line->text);
    return KEEL_OUTCOME_OK;
}


/* ################################################################################ */
/* # PLUGIN                                                                       # */
/* ################################################################################ */

static const KeelActionManifest logger_actions[] = {
    { NAME("init"), KEEL_ACTION_FLAG_LIFECYCLE, NULL, NULL, NULL, init },
    { NAME("log"), 0, &line_struct, &line_default, NULL, log_line },
};

static const KeelServerManifest logger = {
    NAME("logger"), KEEL_MAKE_VERSION(0, 1, 0), 0,
    &logger_struct, &logger_default, NULL, NULL,
    logger_actions, COUNT(logger_actions),
    NULL, 0,
};

KEEL_EXPORT const KeelPluginManifest keel_plugin = { KEEL_ABI_VERSION, NAME("logger"), KEEL_MAKE_VERSION(0, 1, 0), NULL, 0 };

KEEL_EXPORT KeelOutcome keel_build(const KeelBuilder *b) {
    return b->register_server(b, &logger);
}
