/* AtomVM's smallest useful platform surface for a one-scheduler Microkit PD.
 * No files, ports, sockets, task driver, pthreads, or wall clock are exposed.
 */
#include <microkit.h>
#include <sys.h>
#include <avmpack.h>
#include <context.h>
#include <term.h>
#include <platform_nifs.h>

void platform_defaultatoms_init(GlobalContext *global) { (void) global; }
const struct Nif *platform_nifs_get_nif(const char *name) { (void) name; return NULL; }

void sys_init_platform(GlobalContext *global) { global->platform_data = NULL; }
void sys_free_platform(GlobalContext *global) { (void) global; }
/* This PD has no interrupt-driven ports or timers.  Once the one-shot
 * supervisor and every child are idle/terminated, let context_execute_loop
 * return to the PD so it can inspect and publish the real result tuple. */
void sys_poll_events(GlobalContext *global, int timeout_ms) {
    (void) timeout_ms;
    /* Receives can be briefly idle while a child is becoming ready.  Stop
     * only after the leader itself has terminated, never on that transient. */
    Context *leader = globalcontext_get_process_nolock(global, 1);
    if (leader && context_get_flags(leader, Killed)) {
        microkit_dbg_puts("AVM|SCHED leader complete, returning result to PD\n");
        global->scheduler_stop_all = true;
    }
}
void sys_register_select_event(GlobalContext *g, ErlNifEvent e, bool w) { (void) g; (void) e; (void) w; }
void sys_unregister_select_event(GlobalContext *g, ErlNifEvent e, bool w) { (void) g; (void) e; (void) w; }
void sys_register_listener(GlobalContext *g, EventListener *l) { (void) g; (void) l; }
void sys_unregister_listener(GlobalContext *g, EventListener *l) { (void) g; (void) l; }
void sys_listener_destroy(struct ListHead *item) { (void) item; }
void sys_time(struct timespec *t) { t->tv_sec = 0; t->tv_nsec = 0; }
void sys_monotonic_time(struct timespec *t) { sys_time(t); }
uint64_t sys_monotonic_time_u64(void) { return 0; }
uint64_t sys_monotonic_time_ms_to_u64(uint64_t ms) { return ms; }
uint64_t sys_monotonic_time_u64_to_ms(uint64_t t) { return t; }
/* Embedded AVM only: module.c calls this lazily when supervisor invokes the
 * Gleam service module.  There is intentionally no file-system fallback. */
Module *sys_load_module(GlobalContext *g, const char *name) {
    microkit_dbg_puts("AVM|LOADER lazy module request\n");
    char section[80]; size_t i = 0;
    while (name[i] && i < sizeof(section) - 1) { section[i] = name[i]; i++; }
    section[i] = 0;
    struct ListHead *it;
    LIST_FOR_EACH(it, synclist_nolock(&g->avmpack_data)) {
        struct AVMPackData *pack = GET_LIST_ENTRY(it, struct AVMPackData, avmpack_head);
        const void *beam = NULL; uint32_t size = 0;
        pack->in_use = true;
        if (avmpack_find_section_by_name(pack->data, section, &beam, &size) && beam) {
            Module *m = module_new_from_iff_binary(g, beam, size);
            if (m) { m->module_platform_data = NULL; microkit_dbg_puts("AVM|LOADER module loaded\n"); return m; }
        }
    }
    /* AtomVM callers differ: imports usually pass "service" while some
     * code-loader paths already pass the PackBEAM section name. */
    if (i < sizeof(section) - 6) {
        section[i++] = '.'; section[i++] = 'b'; section[i++] = 'e'; section[i++] = 'a'; section[i++] = 'm'; section[i] = 0;
        LIST_FOR_EACH(it, synclist_nolock(&g->avmpack_data)) {
            struct AVMPackData *pack = GET_LIST_ENTRY(it, struct AVMPackData, avmpack_head);
            const void *beam = NULL; uint32_t size = 0;
            pack->in_use = true;
            if (avmpack_find_section_by_name(pack->data, section, &beam, &size) && beam) {
                Module *m = module_new_from_iff_binary(g, beam, size);
                if (m) { m->module_platform_data = NULL; microkit_dbg_puts("AVM|LOADER module loaded\n"); return m; }
            }
        }
    }
    microkit_dbg_puts("AVM|LOADER module missing\n"); return NULL;
}
Module *sys_load_module_from_file(GlobalContext *g, const char *path) { (void) g; (void) path; return NULL; }
Context *sys_create_port(GlobalContext *g, const char *name, term opts) { (void) g; (void) name; (void) opts; return NULL; }
term sys_get_info(Context *ctx, term key) { (void) key; return globalcontext_make_atom(ctx->global, ATOM_STR("\11", "undefined")); }
enum OpenAVMResult sys_open_avm_from_file(GlobalContext *g, const char *p, struct AVMPackData **d) { (void) g; (void) p; (void) d; return AVM_OPEN_NOT_SUPPORTED; }
