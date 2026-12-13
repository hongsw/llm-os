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
static char *number(char *p, unsigned long v) { char r[16]; int n = 0; do { r[n++] = '0' + v % 10; v /= 10; } while (v); while (n) *p++ = r[--n]; return p; }

/* Only emit term data read from AtomVM, and cap the serial line. */
static char *append_binary(char *p, char *end, term value) { const char *data = term_binary_data(value); size_t size = term_binary_size(value); while (size-- && p < end) *p++ = *data++; return p; }

static int load(void) { const void *beam = NULL; uint32_t size = 0; const char *name = NULL; struct ConstAVMPack *pack = malloc(sizeof(*pack)); if (!pack) return -1; avmpack_data_init(&pack->base, &const_avm_pack_info); pack->base.data = service_avm; synclist_append(&global->avmpack_data, &pack->base.avmpack_head); pack->base.in_use = true; avmpack_find_section_by_flag(service_avm, 1, &beam, &size, &name); service = module_new_from_iff_binary(global, beam, size); if (!service) return -1; globalcontext_insert_module(global, service); return 0; }

static int emit_reply(term request, term reply, term pid)
{
    if (!term_is_binary(request) || !term_is_binary(reply) || !term_is_pid(pid)) return -1;
    char out[192]; char *p = out; char *end = out + sizeof(out) - 2;
    for (const char *s = "AVM|MAILBOX request="; *s; s++) *p++ = *s;
    p = append_binary(p, end, request);
    for (const char *s = " reply="; *s; s++) *p++ = *s;
    p = append_binary(p, end, reply);
    for (const char *s = " pid="; *s; s++) *p++ = *s;
    p = number(p, term_to_local_process_id(pid)); *p++ = '\n'; *p = 0;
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
    char boot[80] = "AVM|SUPERVISOR runtime_pid="; char *p = number(boot + __builtin_strlen(boot), term_to_local_process_id(runtime)); *p++ = '\n'; *p = 0; line(boot);
    char down_line[112] = "AVM|DOWN old_child_pid="; p = number(down_line + __builtin_strlen(down_line), term_to_local_process_id(old)); for (const char *s = " reason=intentional new_child_pid="; *s; s++) *p++ = *s; p = number(p, term_to_local_process_id(fresh)); *p++ = '\n'; *p = 0; line(down_line);
    if (emit_reply(req1, reply1, old) || emit_reply(req2, reply2, fresh)) line("AVM|FATAL reply type\n");
}
void notified(microkit_channel channel) { (void) channel; }
