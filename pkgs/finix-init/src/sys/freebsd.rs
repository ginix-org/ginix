//! finix-init on FreeBSD. The kernel mounts `/` (`vfs.root.mountfrom`) and devfs itself.

use std::path::Path;
use std::time::{Duration, Instant};

use finix_init::say;
use nix::mount::{MntFlags, Nmount};
use nix::sys::statfs::statfs;

use crate::Root;

/// There is no pivot_root, so a declared root the kernel did not mount is only reported.
pub fn adopt_root(root: Option<&Root>) {
    let Some(root) = root else { return };
    let mounted = statfs("/")
        .map(|s| s.filesystem_type_name().to_string())
        .unwrap_or_else(|_| "unknown".to_string());
    if mounted != root.fs_type {
        say!("/ is declared {} but is {mounted}; FreeBSD cannot replace it, so it stays", root.fs_type);
    }
}

/// Through nmount(2), where a filesystem refuses options it does not know. Linux's own are
/// dropped.
pub fn mount(source: &str, target: &Path, fstype: &str, options: &[String]) -> Result<(), String> {
    let mut args = Nmount::new();
    args.str_opt_owned("fstype", fstype)
        .str_opt_owned("fspath", target)
        .str_opt_owned("from", source);

    for option in options {
        match option.as_str() {
            // the defaults
            "defaults" | "rw" | "atime" | "suid" | "exec" | "async" => {}

            // Linux only
            "dev" | "nodev" | "relatime" | "strictatime" | "nodiratime" | "dirsync" | "silent" => {}

            other => {
                match other.split_once('=') {
                    Some((name, value)) => args.str_opt_owned(name, value),
                    None => args.null_opt_owned(other),
                };
            }
        }
    }

    args.nmount(MntFlags::empty()).map_err(|e| e.to_string())
}

/// `PARTUUID=` to its GEOM label in /dev/gptid, waiting for it to appear. Needs
/// `kern.geom.label.gptid.enable`, which is on by default.
pub fn resolve_device(device: &str) -> Result<String, String> {
    let Some(uuid) = device.strip_prefix("PARTUUID=") else {
        return Ok(device.to_string());
    };
    let node = format!("/dev/gptid/{}", uuid.to_ascii_lowercase());

    let deadline = Instant::now() + Duration::from_secs(10);
    while !Path::new(&node).exists() {
        if Instant::now() >= deadline {
            return Err(format!("{node} did not appear; is kern.geom.label.gptid.enable off?"));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Ok(node)
}
