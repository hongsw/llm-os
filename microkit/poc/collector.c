#include <microkit.h>
void init(void) { microkit_dbg_puts("COLLECTOR|ready\n"); }
void notified(microkit_channel ch) {
    if (ch == 0) microkit_dbg_puts("COLLECTOR|forwarded device event received\n");
}
