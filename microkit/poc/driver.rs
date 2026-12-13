#![no_std]
#![no_main]

use core::panic::PanicInfo;

extern "C" {
    fn microkit_dbg_puts(s: *const u8);
    fn rust_notify(ch: u64);
    fn rust_irq_ack(ch: u64);
}

const IRQ: u64 = 0;
const COLLECTOR: u64 = 1;

#[unsafe(no_mangle)]
pub extern "C" fn init() {
    unsafe { microkit_dbg_puts(b"RUST-DRIVER|ready; IRQ capability installed\n\0".as_ptr()) }
}

#[unsafe(no_mangle)]
pub extern "C" fn notified(ch: u64) {
    if ch == IRQ {
        unsafe {
            microkit_dbg_puts(b"RUST-DRIVER|device IRQ received; forwarding collector\n\0".as_ptr());
            rust_irq_ack(IRQ);
            rust_notify(COLLECTOR);
        }
    }
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! { loop {} }
