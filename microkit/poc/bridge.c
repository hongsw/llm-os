#include <microkit.h>
void rust_notify(unsigned long ch) { microkit_notify(ch); }
void rust_irq_ack(unsigned long ch) { microkit_irq_ack(ch); }
