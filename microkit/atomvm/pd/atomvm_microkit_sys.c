/* AtomVM's smallest useful platform surface for a one-scheduler Microkit PD.
 * No files, ports, sockets, task driver, pthreads, or wall clock are exposed.
 */
#include <microkit.h>
#include <sys.h>
#include <term.h>
#include <platform_nifs.h>

void platform_defaultatoms_init(GlobalContext *global) { (void) global; }
const struct Nif *platform_nifs_get_nif(const char *name) { (void) name; return NULL; }

void sys_init_platform(GlobalContext *global) { global->platform_data = NULL; }
void sys_free_platform(GlobalContext *global) { (void) global; }
void sys_poll_events(GlobalContext *global, int timeout_ms) { (void) global; (void) timeout_ms; }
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
Module *sys_load_module(GlobalContext *g, const char *name) { (void) g; (void) name; return NULL; }
Module *sys_load_module_from_file(GlobalContext *g, const char *path) { (void) g; (void) path; return NULL; }
Context *sys_create_port(GlobalContext *g, const char *name, term opts) { (void) g; (void) name; (void) opts; return NULL; }
term sys_get_info(Context *ctx, term key) { (void) key; return globalcontext_make_atom(ctx->global, ATOM_STR("\11", "undefined")); }
enum OpenAVMResult sys_open_avm_from_file(GlobalContext *g, const char *p, struct AVMPackData **d) { (void) g; (void) p; (void) d; return AVM_OPEN_NOT_SUPPORTED; }
