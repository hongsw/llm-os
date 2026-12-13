#include <microkit.h>
#include <avmpack.h>
#include <context.h>
#include <globalcontext.h>
#include <module.h>
#include <term.h>
#include <stdlib.h>
#include "service_avm.h"

static GlobalContext *global;
static Module *service;
static void line(const char *s) { microkit_dbg_puts(s); }
/* Keep one byte for the newline and one for the terminator.  A decimal
 * unsigned long needs no more than three characters per byte; the temporary
 * buffer has one additional byte (24 is enough for 64-bit unsigned long). */
static char *append_string(char *p, char *end, const char *s) { while (*s && p < end) *p++ = *s++; return p; }
static char *number(char *p, char *end, unsigned long v) { char r[3 * sizeof(v) + 1]; size_t n = 0; do { r[n++] = (char) ('0' + v % 10); v /= 10; } while (v); while (n && p < end) *p++ = r[--n]; return p; }

/* Only emit term data read from AtomVM, and cap the serial line. */
static char *append_binary(char *p, char *end, term value) { const char *data = term_binary_data(value); size_t size = term_binary_size(value); while (size-- && p < end) *p++ = *data++; return p; }

static int load(void)
{
    const void *beam = NULL;
    uint32_t size = 0;
    const char *name = NULL;
    if (!avmpack_is_valid(service_avm, service_avm_len)) return -1;
    struct ConstAVMPack *pack = malloc(sizeof(*pack));
    if (!pack) return -1;
    avmpack_data_init(&pack->base, &const_avm_pack_info);
    pack->base.data = service_avm;
    if (!avmpack_find_section_by_flag(service_avm, BEAM_START_FLAG, &beam, &size, &name) || !beam || !size) return -1;
    service = module_new_from_iff_binary(global, beam, size);
    if (!service) return -1;
    synclist_append(&global->avmpack_data, &pack->base.avmpack_head);
    pack->base.in_use = true;
    globalcontext_insert_module(global, service);
    return 0;
}

static int emit_reply(term request, term reply, term pid)
{
    if (!term_is_binary(request) || !term_is_binary(reply) || !term_is_pid(pid)) return -1;
    char out[192]; char *p = out; char *end = out + sizeof(out) - 2;
    /* Reserve every fixed field and the largest possible local PID before
     * copying untrusted binary terms.  Thus boundary-sized binaries are
     * clipped, while labels, PID, newline, and NUL always remain in-bounds. */
    const char *prefix = "AVM|MAILBOX request=", *between = " reply=", *pid_label = " pid=";
    size_t reserved = __builtin_strlen(prefix) + __builtin_strlen(between) + __builtin_strlen(pid_label) + 3 * sizeof(unsigned long);
    size_t payload_left = (size_t) (end - out) - reserved;
    p = append_string(p, end, prefix);
    char *payload_start = p;
    p = append_binary(p, p + payload_left, request);
    payload_left -= (size_t) (p - payload_start);
    p = append_string(p, end, between);
    p = append_binary(p, p + payload_left, reply);
    p = append_string(p, end, pid_label);
    p = number(p, end, term_to_local_process_id(pid)); *p++ = '\n'; *p = 0;
    line(out); return 0;
}

void init(void)
{
    line("AVM|BOOT single GlobalContext supervisor\n"); global = globalcontext_new();
    if (!global || load()) { line("AVM|FATAL bootstrap\n"); return; }
    Context *supervisor = context_new(global); supervisor->leader = 1;
    if (context_execute_loop(supervisor, service, "start", 0)) { line("AVM|FATAL supervisor execution\n"); return; }
    term result = supervisor->x[0];
    if (!term_is_tuple(result) || term_get_tuple_arity(result) != 8) { line("AVM|FATAL supervisor result tuple\n"); return; }
    term runtime = term_get_tuple_element(result, 0), old = term_get_tuple_element(result, 1), fresh = term_get_tuple_element(result, 2), req1 = term_get_tuple_element(result, 3), reply1 = term_get_tuple_element(result, 4), down = term_get_tuple_element(result, 5), req2 = term_get_tuple_element(result, 6), reply2 = term_get_tuple_element(result, 7);
    term intentional = globalcontext_make_atom(global, ATOM_STR("\13", "intentional"));
    if (!term_is_pid(runtime) || !term_is_pid(old) || !term_is_pid(fresh) || !term_is_tuple(down) || term_get_tuple_arity(down) != 2 || term_get_tuple_element(down, 0) != old || term_get_tuple_element(down, 1) != intentional) { line("AVM|FATAL invalid DOWN\n"); return; }
    char boot[80]; char *p = append_string(boot, boot + sizeof(boot) - 2, "AVM|SUPERVISOR runtime_pid="); p = number(p, boot + sizeof(boot) - 2, term_to_local_process_id(runtime)); *p++ = '\n'; *p = 0; line(boot);
    char down_line[112]; p = append_string(down_line, down_line + sizeof(down_line) - 2, "AVM|DOWN old_child_pid="); p = number(p, down_line + sizeof(down_line) - 2, term_to_local_process_id(old)); p = append_string(p, down_line + sizeof(down_line) - 2, " reason=intentional new_child_pid="); p = number(p, down_line + sizeof(down_line) - 2, term_to_local_process_id(fresh)); *p++ = '\n'; *p = 0; line(down_line);
    if (emit_reply(req1, reply1, old) || emit_reply(req2, reply2, fresh)) line("AVM|FATAL reply type\n");
}
void notified(microkit_channel channel) { (void) channel; }
