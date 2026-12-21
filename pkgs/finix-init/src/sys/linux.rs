//! finix-init on Linux.

use std::fs;
use std::path::Path;

use finix_init::{ensure_mount, say};
use nix::mount::{mount as mount2, umount2, MntFlags, MsFlags};
use nix::sys::statfs::{statfs, TMPFS_MAGIC};
use nix::unistd::{chdir, pivot_root};

use super::partuuid;
use crate::{rescue, Root};

/// Pivot to the declared root if the kernel could not mount it, then mount /proc, which
/// activation and the service manager need.
pub fn adopt_root(root: Option<&Root>) {
    make_root_private();

    if let Some(root) = root {
        pivot_to_declared_root(root);
    }

    // after the pivot, which would detach it
    let flags = MsFlags::MS_NOSUID | MsFlags::MS_NODEV | MsFlags::MS_NOEXEC;
    ensure_mount("proc", "/proc", "proc", flags, "");
}

pub fn mount(source: &str, target: &Path, fstype: &str, options: &[String]) -> Result<(), String> {
    let (flags, data) = split_options(options);
    mount2(Some(source), target, Some(fstype), flags, Some(data.as_str())).map_err(|e| e.to_string())
}

/// `PARTUUID=` to a device node, by reading the partition tables: see partuuid.rs.
pub fn resolve_device(device: &str) -> Result<String, String> {
    partuuid::resolve(device)
}

/// Make every mount below `/` private, which pivot_root requires.
fn make_root_private() {
    let private = MsFlags::MS_REC | MsFlags::MS_PRIVATE;
    if let Err(e) = mount2(None::<&str>, "/", None::<&str>, private, None::<&str>) {
        say!("cannot make / private: {e} - pivot_root may refuse");
    }
}

fn is_tmpfs(path: &str) -> bool {
    statfs(path).is_ok_and(|s| s.filesystem_type() == TMPFS_MAGIC)
}

/// Put the declared root in place.
///
/// The tmpfs is mounted on `/.finix-root` and pivoted to. The old root, the store's filesystem
/// with the kernel's flags, is lazily detached; the configuration mounts the store again with
/// its own options.
fn pivot_to_declared_root(root: &Root) {
    if root.fs_type != "tmpfs" {
        return;
    }
    if is_tmpfs("/") {
        // a stage already built this, or the kernel did. Nothing to do.
        return;
    }

    say!("/ is not the declared tmpfs; pivoting");

    let new_root = "/.finix-root";
    let old_root = format!("{new_root}/.old-root");

    if let Err(e) = fs::create_dir_all(new_root) {
        rescue(&format!("cannot create {new_root}: {e}"));
    }

    if let Err(e) = mount("tmpfs", Path::new(new_root), "tmpfs", &root.options) {
        rescue(&format!("cannot mount the declared tmpfs on {new_root}: {e}"));
    }

    if let Err(e) = fs::create_dir_all(&old_root) {
        rescue(&format!("cannot create {old_root}: {e}"));
    }

    if let Err(e) = pivot_root(new_root, old_root.as_str()) {
        rescue(&format!(
            "pivot_root({new_root}, {old_root}) failed: {e} - / may still be shared"
        ));
    }

    if let Err(e) = chdir("/") {
        say!("cannot chdir to the new root: {e}");
    }

    if let Err(e) = umount2("/.old-root", MntFlags::MNT_DETACH) {
        // not fatal: what it costs is a mount nothing can see rather than a boot
        say!("cannot detach the old root: {e}");
    } else if let Err(e) = fs::remove_dir("/.old-root") {
        say!("cannot remove /.old-root: {e}");
    }
}

/// Split fstab-style options into mount(2) flags and filesystem data. `defaults` is dropped.
fn split_options(options: &[String]) -> (MsFlags, String) {
    let mut flags = MsFlags::empty();
    let mut data: Vec<&str> = Vec::new();

    for opt in options {
        match opt.as_str() {
            // fstab's word for "no options", which is not an option
            "defaults" => {}

            "nosuid" => flags |= MsFlags::MS_NOSUID,
            "nodev" => flags |= MsFlags::MS_NODEV,
            "noexec" => flags |= MsFlags::MS_NOEXEC,
            "ro" => flags |= MsFlags::MS_RDONLY,
            "sync" => flags |= MsFlags::MS_SYNCHRONOUS,
            "dirsync" => flags |= MsFlags::MS_DIRSYNC,
            "noatime" => flags |= MsFlags::MS_NOATIME,
            "nodiratime" => flags |= MsFlags::MS_NODIRATIME,
            "relatime" => flags |= MsFlags::MS_RELATIME,
            "strictatime" => flags |= MsFlags::MS_STRICTATIME,
            "silent" => flags |= MsFlags::MS_SILENT,

            // `rw` and `atime` are the absence of their opposites rather than bits of their own
            "rw" | "atime" | "suid" | "dev" | "exec" | "async" => {}

            // everything else is the filesystem's business
            other => data.push(other),
        }
    }

    (flags, data.join(","))
}
