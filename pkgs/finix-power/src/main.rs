//! `finix-power reboot|poweroff|halt`: sync, then reboot(2). Does not return.
//!
//! The last step of a minimal PID 1's shutdown. halt is poweroff.
//!
//! `sync` only, no unmount: unmounting hung on swap-backed filesystems and failed with no
//! console left to report it. Unclean filesystems are only cosmetic (vfat's dirty bit).

use std::process::ExitCode;

#[cfg(target_os = "linux")]
use libc::{RB_AUTOBOOT as REBOOT, RB_POWER_OFF as POWER_OFF};

// RB_AUTOBOOT and RB_POWEROFF in sys/reboot.h
#[cfg(target_os = "freebsd")]
const REBOOT: libc::c_int = 0;
#[cfg(target_os = "freebsd")]
const POWER_OFF: libc::c_int = 0x4000;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();

    let cmd = match args.as_slice() {
        [a] if a == "reboot" => REBOOT,
        [a] if a == "poweroff" || a == "halt" => POWER_OFF,
        _ => {
            eprintln!("usage: finix-power reboot|poweroff|halt");
            return ExitCode::from(2);
        }
    };

    unsafe {
        libc::sync();
        libc::reboot(cmd);
    }

    eprintln!(
        "finix-power: reboot(2) returned, which means it failed: {}",
        std::io::Error::last_os_error()
    );
    ExitCode::from(1)
}
