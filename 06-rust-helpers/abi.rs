//! Helper ABI v1 — shared between Rust helpers and the bare-metal kernel.
//!
//! The kernel passes a pointer to this table (RDI) and an args string
//! (RSI, NUL-terminated, may be empty) to the helper entry point
//! `helper_main` (exported as the ELF entry symbol `_start`, called by
//! the kernel as an ordinary SysV function; its i32 return value is the
//! exit code). See ~/workspace/llm-os/NET-DESIGN.md for the full spec.

#[repr(C)]
pub struct NetInfo {
    pub mac: [u8; 6],
    pub _pad: u16,
    pub ip: u32,        // a<<24 | b<<16 | c<<8 | d
    pub mask: u32,
    pub gw: u32,
    pub dhcp_done: u32, // 1 once a DHCP lease is held
    pub link_up: u32,
}

impl NetInfo {
    pub const fn zeroed() -> Self {
        NetInfo { mac: [0; 6], _pad: 0, ip: 0, mask: 0, gw: 0, dhcp_done: 0, link_up: 0 }
    }
}

#[repr(C)]
pub struct HelperAbi {
    pub abi_version: u64, // = 1
    pub puts: extern "C" fn(*const u8),
    pub write: extern "C" fn(*const u8, u64) -> u64,
    pub now_ns: extern "C" fn() -> u64,
    pub alloc: extern "C" fn(u64) -> *mut u8,
    pub net_info: extern "C" fn(*mut NetInfo) -> i32,
    pub dhcp_ensure: extern "C" fn() -> i32,
    pub udp_sendto: extern "C" fn(u16, u32, u16, *const u8, u64) -> i64,
    pub udp_recvfrom: extern "C" fn(u16, *mut u8, u64, u32, *mut u32, *mut u16) -> i64,
    pub ping: extern "C" fn(u32, u32) -> i64,
}

pub fn print(abi: &HelperAbi, s: &str) {
    (abi.write)(s.as_ptr(), s.len() as u64);
}

/// Minimal stack-buffer string builder for no_std helpers.
pub struct Buf<const N: usize> {
    pub data: [u8; N],
    pub len: usize,
}

impl<const N: usize> Buf<N> {
    pub const fn new() -> Self {
        Buf { data: [0; N], len: 0 }
    }
    pub fn push_str(&mut self, s: &str) {
        for &b in s.as_bytes() {
            if self.len < N {
                self.data[self.len] = b;
                self.len += 1;
            }
        }
    }
    pub fn push_u64(&mut self, mut v: u64) {
        let mut tmp = [0u8; 20];
        let mut n = 0;
        if v == 0 {
            self.push_str("0");
            return;
        }
        while v > 0 {
            tmp[n] = b'0' + (v % 10) as u8;
            v /= 10;
            n += 1;
        }
        for i in (0..n).rev() {
            if self.len < N {
                self.data[self.len] = tmp[i];
                self.len += 1;
            }
        }
    }
    pub fn push_i64(&mut self, v: i64) {
        if v < 0 {
            self.push_str("-");
            self.push_u64((-(v as i128)) as u64);
        } else {
            self.push_u64(v as u64);
        }
    }
    pub fn push_ip(&mut self, ip: u32) {
        self.push_u64((ip >> 24) as u64);
        self.push_str(".");
        self.push_u64(((ip >> 16) & 0xFF) as u64);
        self.push_str(".");
        self.push_u64(((ip >> 8) & 0xFF) as u64);
        self.push_str(".");
        self.push_u64((ip & 0xFF) as u64);
    }
    pub fn push_mac(&mut self, mac: &[u8; 6]) {
        const HEX: &[u8] = b"0123456789abcdef";
        for (i, b) in mac.iter().enumerate() {
            if i > 0 {
                self.push_str(":");
            }
            let hi = HEX[(b >> 4) as usize] as char;
            let lo = HEX[(b & 0xF) as usize] as char;
            let mut tmp = [0u8; 4];
            let s = {
                tmp[0] = hi as u8;
                tmp[1] = lo as u8;
                core::str::from_utf8(&tmp[..2]).unwrap()
            };
            let _ = s;
            if self.len < N {
                self.data[self.len] = tmp[0];
                self.len += 1;
            }
            if self.len < N {
                self.data[self.len] = tmp[1];
                self.len += 1;
            }
        }
    }
    pub fn as_str(&self) -> &str {
        core::str::from_utf8(&self.data[..self.len]).unwrap_or("")
    }
}
