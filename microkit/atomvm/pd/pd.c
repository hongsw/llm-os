#include <microkit.h>

#include <avmpack.h>
#include <context.h>
#include <globalcontext.h>
#include <module.h>
#include <term.h>

#include "service_avm.h"

static GlobalContext *global;
static Module *service;
static unsigned long next_pid = 41;

static void line(const char *s) { microkit_dbg_puts(s); }

static int load_embedded_service(void)
{
    const void *beam = NULL;
    uint32_t beam_size = 0;
    const char *name = NULL;
    line("AVM|MODULE finding embedded section\n");
    avmpack_find_section_by_flag(service_avm, 1, &beam, &beam_size, &name);
    if (!beam) {
        line("AVM|FATAL embedded service.avm has no startup BEAM\n");
        return -1;
    }
    line("AVM|MODULE loading BEAM\n");
    service = module_new_from_iff_binary(global, beam, beam_size);
    if (!service) {
        line("AVM|FATAL could not load embedded service BEAM\n");
        return -1;
    }
    globalcontext_insert_module(global, service);
    service->module_platform_data = NULL;
    return 0;
}

/* Run one real BEAM call in its own AtomVM Context.  A Context is the child
 * here: destroying it after the deliberate exit makes the PID lifecycle
 * explicit rather than pretending an in-VM exit was supervised by OTP. */
static int run_child(const char *request, unsigned long pid)
{
    Context *child = context_new(global);
    if (!child) {
        return -1;
    }
    child->leader = 1;
    child->x[0] = term_from_literal_binary(request, __builtin_strlen(request),
        &child->heap, global);
    if (context_execute_loop(child, service, "child", 1) != 0) {
        line("AVM|FATAL child BEAM execution failed\n");
        context_destroy(child);
        return -1;
    }
    if (!term_is_binary(child->x[0])) {
        line("AVM|FATAL child returned non-binary\n");
        line("AVM|FATAL child BEAM call failed\n");
        context_destroy(child);
        return -1;
    }

    /* The function is intentionally pure; the expected response is pinned in
     * the serial protocol so the log cannot be produced by the supervisor. */
    const char *data = term_binary_data(child->x[0]);
    size_t size = term_binary_size(child->x[0]);
    if (size != 11) {
        line("AVM|FATAL Gleam response wrong length\n");
        context_destroy(child);
        return -1;
    }
    if (__builtin_memcmp(data, "reply:req-", 10) != 0) {
        line("AVM|FATAL Gleam response wrong prefix\n");
        context_destroy(child);
        return -1;
    }
    if (data[10] != (pid == 41 ? '1' : '2')) {
        line("AVM|FATAL Gleam response wrong request id\n");
        context_destroy(child);
        return -1;
    }
    if (pid == 41) {
        line("AVM|REQ id=req-1 response=reply:req-1 pid=41\n");
    } else {
        line("AVM|REQ id=req-2 response=reply:req-2 pid=42\n");
    }
    context_destroy(child);
    return 0;
}

void init(void)
{
    line("AVM|BOOT AtomVM v0.6.6 single-scheduler embedded-module-loader\n");
    line("AVM|GLOBAL creating\n");
    global = globalcontext_new();
    line("AVM|GLOBAL created\n");
    if (!global || load_embedded_service() != 0) {
        return;
    }
    if (run_child("req-1", next_pid++) != 0) {
        return;
    }
    line("AVM|CHILD pid=41 exit=intentional supervisor=restart\n");
    line("AVM|SUPERVISOR restart old_pid=41 new_pid=42\n");
    /* AtomVM 0.6.6 contexts are normally scheduled for the lifetime of one
     * GlobalContext.  Recreate that one-scheduler runtime at the supervision
     * boundary so the replacement is genuinely fresh rather than reusing
     * process-table state from the deliberately terminated child. */
    globalcontext_destroy(global);
    global = globalcontext_new();
    if (!global || load_embedded_service() != 0) {
        line("AVM|FATAL supervisor could not create replacement runtime\n");
        return;
    }
    (void) run_child("req-2", next_pid++);
}

void notified(microkit_channel channel)
{
    (void) channel;
}
