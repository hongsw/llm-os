#![no_std]
#![no_main]

use core::panic::PanicInfo;

extern "C" {
    fn microkit_dbg_puts(s: *const u8);
    fn rust_notify(ch: u64);
    fn rust_irq_ack(ch: u64);
    fn uart_write(off: u64, value: u8);
    fn uart_read(off: u64) -> u8;
}

const IRQ: u64 = 0;
const COLLECTOR: u64 = 1;

#[unsafe(no_mangle)]
pub extern "C" fn init() {
    unsafe {
        // The no-device system must stop after this marker, before ready.
        microkit_dbg_puts(b"RUST-DRIVER|attempting COM2 setup\n\0".as_ptr());
        uart_write(1, 0x01); // receive-data-available interrupt
        uart_write(2, 0xc7); // FIFO on, clear queues
        uart_write(3, 0x03); // 8N1
        uart_write(4, 0x08); // OUT2 gates ISA UART interrupts
        microkit_dbg_puts(b"RUST-DRIVER|COM2 ready; IRQ capability installed\n\0".as_ptr());
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn notified(ch: u64) {
    if ch == IRQ {
        unsafe {
            let lsr = uart_read(5);
            if lsr & 1 != 0 && uart_read(0) == b'Z' {
                microkit_dbg_puts(b"RUST-DRIVER|COM2 input Z received; forwarding collector\n\0".as_ptr());
                rust_notify(COLLECTOR);
            }
            rust_irq_ack(IRQ);
        }
    }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! { loop {} }
