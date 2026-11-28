//! hello — minimal Rust helper for the asm-llm bare-metal OS.
//!
//! Exercises the Helper ABI v1 without networking: console output,
//! args echo, timer, arena alloc read-back. Returns exit code 7 so the
//! kernel's "[helper] ... exited (7)" line proves the plumbing.
#![no_std]
#![no_main]

use core::panic::PanicInfo;

#[path = "../../abi.rs"]
mod abi;
use abi::{print, Buf, HelperAbi};

#[panic_handler]
fn panic_handler(_info: &PanicInfo) -> ! {
    // A panicking helper cannot unwind into the kernel; spin. The
    // kernel has no way to preempt us (documented ABI limitation).
    loop {
        core::hint::spin_loop();
    }
}

/// Entry point. The kernel's ELF loader sets e_entry from the `_start`
/// symbol; the kernel calls it as `i32 fn(*const HelperAbi, *const u8)`.
#[no_mangle]
pub extern "C" fn _start(abi_ptr: *const HelperAbi, args: *const u8) -> i32 {
    let abi = unsafe { &*abi_ptr };

    print(abi, "[hello] Rust helper running (ABI v");
    let mut b = Buf::<256>::new();
    b.push_u64(abi.abi_version);
    b.push_str(")\n");
    print(abi, b.as_str());

    // Echo the args string (everything after "/run hello").
    if !args.is_null() {
        let mut n = 0usize;
        unsafe {
            while *args.add(n) != 0 && n < 200 {
                n += 1;
            }
            let s = core::str::from_utf8(core::slice::from_raw_parts(args, n)).unwrap_or("<invalid utf8>");
            let mut b2 = Buf::<256>::new();
            b2.push_str("[hello] args = \"");
            b2.push_str(s);
            b2.push_str("\"\n");
            print(abi, b2.as_str());
        }
    }

    // Timer sanity: two reads must be monotonic.
    let t0 = (abi.now_ns)();
    let t1 = (abi.now_ns)();
    let mut b3 = Buf::<256>::new();
    b3.push_str("[hello] now_ns t0=");
    b3.push_u64(t0);
    b3.push_str(" t1=");
    b3.push_u64(t1);
    b3.push_str(" monotonic=");
    b3.push_str(if t1 >= t0 { "yes" } else { "NO" });
    b3.push_str("\n");
    print(abi, b3.as_str());

    // Arena alloc: write a pattern, read it back.
    let p = (abi.alloc)(128);
    if p.is_null() {
        print(abi, "[hello] alloc FAILED\n");
        return 3;
    }
    unsafe {
        for i in 0..128 {
            *p.add(i) = (i as u8) ^ 0xA5;
        }
        let mut ok = true;
        for i in 0..128 {
            if *p.add(i) != ((i as u8) ^ 0xA5) {
                ok = false;
            }
        }
        print(abi, if ok { "[hello] alloc 128B pattern OK\n" } else { "[hello] alloc pattern MISMATCH\n" });
        if !ok {
            return 4;
        }
    }

    print(abi, "[hello] done, returning 7\n");
    7
}
