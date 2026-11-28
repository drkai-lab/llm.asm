//! netprobe — Rust helper exercising the Helper ABI v1 network calls.
//!
//! Flow: print NIC state -> ensure DHCP -> print lease -> ping the
//! gateway (10.0.2.2 under QEMU user-net) -> UDP echo round-trip to
//! 10.0.2.2:7777 (a host-side echo server) -> report. Exit code 0 only
//! if every step succeeded, so the serial log is machine-checkable.
#![no_std]
#![no_main]

use core::panic::PanicInfo;

#[path = "../../abi.rs"]
mod abi;
use abi::{print, Buf, HelperAbi, NetInfo};

#[panic_handler]
fn panic_handler(_info: &PanicInfo) -> ! {
    loop {
        core::hint::spin_loop();
    }
}

const HOST_IP: u32 = (10 << 24) | (2 << 8) | 2; // 10.0.2.2
const ECHO_PORT: u16 = 7777;
const LOCAL_PORT: u16 = 5000;

fn print_info(abi: &HelperAbi, tag: &str) {
    let mut info = NetInfo::zeroed();
    let rc = (abi.net_info)(&mut info);
    let mut b = Buf::<256>::new();
    b.push_str("[netprobe] ");
    b.push_str(tag);
    b.push_str(" rc=");
    b.push_i64(rc as i64);
    b.push_str(" mac=");
    b.push_mac(&info.mac);
    b.push_str(" ip=");
    b.push_ip(info.ip);
    b.push_str(" gw=");
    b.push_ip(info.gw);
    b.push_str(" dhcp=");
    b.push_u64(info.dhcp_done as u64);
    b.push_str(" link=");
    b.push_u64(info.link_up as u64);
    b.push_str("\n");
    print(abi, b.as_str());
}

#[no_mangle]
pub extern "C" fn _start(abi_ptr: *const HelperAbi, _args: *const u8) -> i32 {
    let abi = unsafe { &*abi_ptr };
    print(abi, "[netprobe] start\n");

    print_info(abi, "before-dhcp");

    let rc = (abi.dhcp_ensure)();
    let mut b = Buf::<128>::new();
    b.push_str("[netprobe] dhcp_ensure rc=");
    b.push_i64(rc as i64);
    b.push_str("\n");
    print(abi, b.as_str());
    if rc != 0 {
        print(abi, "[netprobe] FAIL dhcp\n");
        return 11;
    }
    print_info(abi, "after-dhcp ");

    // ICMP ping to the gateway/host.
    let rtt = (abi.ping)(HOST_IP, 3000);
    let mut b = Buf::<128>::new();
    b.push_str("[netprobe] ping 10.0.2.2 rtt_ns=");
    b.push_i64(rtt);
    b.push_str("\n");
    print(abi, b.as_str());
    if rtt < 0 {
        print(abi, "[netprobe] FAIL ping\n");
        return 12;
    }

    // UDP echo round-trip.
    let msg = b"netprobe-udp-hello";
    let sent = (abi.udp_sendto)(LOCAL_PORT, HOST_IP, ECHO_PORT, msg.as_ptr(), msg.len() as u64);
    let mut b = Buf::<128>::new();
    b.push_str("[netprobe] udp_sendto rc=");
    b.push_i64(sent);
    b.push_str("\n");
    print(abi, b.as_str());
    if sent < 0 {
        print(abi, "[netprobe] FAIL udp send\n");
        return 13;
    }

    let mut rxbuf = [0u8; 256];
    let mut src_ip: u32 = 0;
    let mut src_port: u16 = 0;
    let n = (abi.udp_recvfrom)(
        LOCAL_PORT,
        rxbuf.as_mut_ptr(),
        rxbuf.len() as u64,
        5000,
        &mut src_ip,
        &mut src_port,
    );
    if n < 0 {
        print(abi, "[netprobe] FAIL udp recv (timeout)\n");
        return 14;
    }
    let got = &rxbuf[..n as usize];
    let mut b = Buf::<384>::new();
    b.push_str("[netprobe] udp echo from ");
    b.push_ip(src_ip);
    b.push_str(":");
    b.push_u64(src_port as u64);
    b.push_str(" len=");
    b.push_u64(n as u64);
    b.push_str(" data=\"");
    b.push_str(core::str::from_utf8(got).unwrap_or("<binary>"));
    b.push_str("\"\n");
    print(abi, b.as_str());
    if got != msg {
        print(abi, "[netprobe] FAIL udp echo mismatch\n");
        return 15;
    }

    print(abi, "[netprobe] ALL OK\n");
    0
}
