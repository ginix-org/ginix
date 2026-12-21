//! What finix-init does differently on each kernel. Each module provides:
//!
//!   - `adopt_root(root)`: make `/` what is declared, starting from what the kernel mounted
//!   - `mount(source, target, fstype, options)`: one filesystem, from fstab-style options
//!   - `resolve_device(device)`: a name such as `PARTUUID=` to a device node

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
mod partuuid;
#[cfg(target_os = "linux")]
pub use linux::*;

#[cfg(target_os = "freebsd")]
mod freebsd;
#[cfg(target_os = "freebsd")]
pub use freebsd::*;

#[cfg(not(any(target_os = "linux", target_os = "freebsd")))]
compile_error!("finix-init supports Linux and FreeBSD; src/sys/mod.rs lists what another kernel needs");
