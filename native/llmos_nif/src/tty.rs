//! Terminal modes for the text console (`LlmOs.Console`).
//!
//! The kernel delivers PS/2 (i8042) and virtio-input keys to the virtual
//! terminal `/dev/tty1`, while `beam.smp`'s stdin is the serial console. To
//! read the keyboard without the VT drawing its own echo over the screen,
//! the console switches `/dev/tty1` to non-canonical mode with echo off and
//! echoes what it accepts itself. The same call turns the serial console's
//! echo off while an API key is typed.
//!
//! Erlang has no termios binding, and the image has no `stty`, so this is a
//! few lines of libc. The termios layout below is Linux's (musl), the same on
//! x86-64 and riscv64.

use std::ffi::CString;

#[repr(C)]
#[derive(Clone, Copy)]
struct Termios {
    c_iflag: u32,
    c_oflag: u32,
    c_cflag: u32,
    c_lflag: u32,
    c_line: u8,
    c_cc: [u8; 32],
    c_ispeed: u32,
    c_ospeed: u32,
}

extern "C" {
    fn open(path: *const std::os::raw::c_char, flags: i32, ...) -> i32;
    fn close(fd: i32) -> i32;
    fn read(fd: i32, buf: *mut std::ffi::c_void, count: usize) -> isize;
    fn write(fd: i32, buf: *const std::ffi::c_void, count: usize) -> isize;
    fn tcgetattr(fd: i32, t: *mut Termios) -> i32;
    fn tcsetattr(fd: i32, action: i32, t: *const Termios) -> i32;
}

const O_RDWR: i32 = 0o2;
const O_NOCTTY: i32 = 0o400;
const O_CLOEXEC: i32 = 0o2000000;
const TCSANOW: i32 = 0;

// c_lflag
const ISIG: u32 = 0o1;
const ICANON: u32 = 0o2;
const ECHO: u32 = 0o10;
const IEXTEN: u32 = 0o100000;
// c_iflag
const ICRNL: u32 = 0o400;
// c_cc
const VTIME: usize = 5;
const VMIN: usize = 6;

/// Sets the mode of a terminal and returns `:ok` or `{:error, reason}`.
///
/// `path` is a device such as `/dev/tty1`, or `""` for this process's stdin.
/// `canonical: false` gives byte-at-a-time reads (`VMIN=1`) without signal
/// keys; Enter still arrives as `\n` (`ICRNL`). `echo` is the kernel's echo.
#[rustler::nif]
fn tty_mode(path: String, canonical: bool, echo: bool) -> Result<rustler::Atom, String> {
    let (fd, owned) = if path.is_empty() {
        (0, false)
    } else {
        let c = CString::new(path.clone()).map_err(|_| "bad path".to_string())?;
        let fd = unsafe { open(c.as_ptr(), O_RDWR | O_NOCTTY | O_CLOEXEC) };
        if fd < 0 {
            return Err(format!("open {path}: {}", std::io::Error::last_os_error()));
        }
        (fd, true)
    };

    let result = set(fd, canonical, echo);
    if owned {
        unsafe { close(fd) };
    }
    result.map(|_| rustler::types::atom::ok())
}

fn set(fd: i32, canonical: bool, echo: bool) -> Result<(), String> {
    let mut t = Termios {
        c_iflag: 0,
        c_oflag: 0,
        c_cflag: 0,
        c_lflag: 0,
        c_line: 0,
        c_cc: [0; 32],
        c_ispeed: 0,
        c_ospeed: 0,
    };
    if unsafe { tcgetattr(fd, &mut t) } != 0 {
        return Err(format!("tcgetattr: {}", std::io::Error::last_os_error()));
    }
    if canonical {
        t.c_lflag |= ICANON | ISIG | IEXTEN;
    } else {
        t.c_lflag &= !(ICANON | ISIG | IEXTEN);
        t.c_cc[VMIN] = 1;
        t.c_cc[VTIME] = 0;
    }
    if echo {
        t.c_lflag |= ECHO;
    } else {
        t.c_lflag &= !ECHO;
    }
    t.c_iflag |= ICRNL;
    if unsafe { tcsetattr(fd, TCSANOW, &t) } != 0 {
        return Err(format!("tcsetattr: {}", std::io::Error::last_os_error()));
    }
    Ok(())
}

/// Opens a terminal for reading (`O_NOCTTY`: it must not become the
/// controlling terminal of `beam.smp`'s session). Returns the descriptor.
#[rustler::nif]
fn tty_open(path: String) -> Result<i32, String> {
    let c = CString::new(path.clone()).map_err(|_| "bad path".to_string())?;
    let fd = unsafe { open(c.as_ptr(), O_RDWR | O_NOCTTY | O_CLOEXEC) };
    if fd < 0 {
        Err(format!("open {path}: {}", std::io::Error::last_os_error()))
    } else {
        Ok(fd)
    }
}

/// Blocks until the terminal has input and returns up to `max` bytes (an
/// empty binary at end of file). Runs on a dirty I/O scheduler.
#[rustler::nif(schedule = "DirtyIo")]
fn tty_read<'a>(env: rustler::Env<'a>, fd: i32, max: usize) -> Result<rustler::Binary<'a>, String> {
    let mut buf = vec![0u8; max.clamp(1, 4096)];
    loop {
        let n = unsafe { read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if n >= 0 {
            let mut bin = rustler::OwnedBinary::new(n as usize);
            bin.as_mut_slice().copy_from_slice(&buf[..n as usize]);
            return Ok(bin.release(env));
        }
        let err = std::io::Error::last_os_error();
        if err.kind() != std::io::ErrorKind::Interrupted {
            return Err(format!("read: {err}"));
        }
    }
}

/// Writes all of `data` to the terminal `path` and closes it again. What is
/// written to `/dev/tty1` reaches the framebuffer only, not the serial port
/// that stdout is (`LlmOs.KeyScreen`). The error never quotes the data.
#[rustler::nif(schedule = "DirtyIo")]
fn tty_write(path: String, data: rustler::Binary) -> Result<rustler::Atom, String> {
    let c = CString::new(path.clone()).map_err(|_| "bad path".to_string())?;
    let fd = unsafe { open(c.as_ptr(), O_RDWR | O_NOCTTY | O_CLOEXEC) };
    if fd < 0 {
        return Err(format!("open {path}: {}", std::io::Error::last_os_error()));
    }
    let mut rest = data.as_slice();
    let mut result = Ok(rustler::types::atom::ok());
    while !rest.is_empty() {
        let n = unsafe { write(fd, rest.as_ptr().cast(), rest.len()) };
        if n > 0 {
            rest = &rest[n as usize..];
            continue;
        }
        let err = std::io::Error::last_os_error();
        if n < 0 && err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        result = Err(format!("write {path}: {err}"));
        break;
    }
    unsafe { close(fd) };
    result
}
