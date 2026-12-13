#include <microkit.h>
void rust_notify(unsigned long ch) { microkit_notify(ch); }
void rust_irq_ack(unsigned long ch) { microkit_irq_ack(ch); }
unsigned long uart_ioport_id;
unsigned long uart_ioport_addr;
void uart_write(unsigned long off, unsigned char value) {
    microkit_x86_ioport_write_8(uart_ioport_id, uart_ioport_addr + off, value);
}
unsigned char uart_read(unsigned long off) {
    return microkit_x86_ioport_read_8(uart_ioport_id, uart_ioport_addr + off);
}
