//! What finix-init and finix-initrd share: console messages and mounting the early filesystems.

use std::fs;
use std::path::Path;

#[cfg(target_os = "linux")]
use nix::mount::{mount, MsFlags};

/// The program's name for messages, set by each binary as it starts.
pub static PROGRAM: std::sync::OnceLock<&'static str> = std::sync::OnceLock::new();

/// The name `say!` prints: the binary's own at compile time, or what it set in `PROGRAM`.
pub fn program() -> &'static str {
    PROGRAM.get().copied().unwrap_or("finix")
}

/// A message on the console, prefixed with the program's name.
#[macro_export]
macro_rules! say {
    ($($arg:tt)*) => {{
        use std::io::Write as _;
        let name = option_env!("CARGO_BIN_NAME").unwrap_or_else($crate::program);
        let mut err = std::io::stderr();
        let _ = writeln!(err, "{}: {}", name, format_args!($($arg)*));
        let _ = err.flush();
    }};
}

/// Mount `target` unless something is already mounted there.
#[cfg(target_os = "linux")]
pub fn ensure_mount(source: &str, target: &str, fstype: &str, flags: MsFlags, data: &str) {
    if is_mounted(target) {
        return;
    }

    // an initramfs may lack the mount point
    if let Err(e) = fs::create_dir_all(target) {
        say!("cannot create {target}: {e}");
        return;
    }

    if let Err(e) = mount(Some(source), target, Some(fstype), flags, Some(data)) {
        say!("cannot mount {fstype} on {target}: {e}");
    }
}

/// Whether something is mounted at `target`: it and its parent are on different devices.
/// Works without /proc.
pub fn is_mounted(target: &str) -> bool {
    let path = Path::new(target);
    let Ok(here) = fs::metadata(path) else {
        return false;
    };
    let Some(parent) = path.parent() else {
        return false;
    };
    let Ok(up) = fs::metadata(parent) else {
        return false;
    };

    use std::os::unix::fs::MetadataExt;
    here.dev() != up.dev()
}

/// `init=` from the kernel command line, if given.
#[cfg(target_os = "linux")]
pub fn cmdline_init() -> Option<String> {
    let cmdline = fs::read_to_string("/proc/cmdline").ok()?;
    cmdline
        .split_whitespace()
        .filter_map(|p| p.strip_prefix("init="))
        .last()
        .map(str::to_string)
}
