//! PID 1's preamble on every finix boot: mounts, activation, then exec of the service manager.
//!
//! With an initrd most of it is a no-op. Without one, nothing is mounted and /etc does not exist
//! yet. It decides from what it finds, not from flags.
//!
//! Failures either continue or end in `rescue`; PID 1 must not exit.

use std::ffi::OsString;
use std::fs;
use std::io::Write;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use rustix::mount::{mount, MountFlags};

mod partuuid;
use serde::Deserialize;

/// A message on the console. Defined before use, as `macro_rules!` is textual.
macro_rules! say {
    ($($arg:tt)*) => {{
        let mut err = std::io::stderr();
        let _ = writeln!(err, "finix-init: {}", format_args!($($arg)*));
        let _ = err.flush();
    }};
}



/// This binary's configuration: `finix-init.json` in the toplevel. Fields added later are
/// optional, so generations stay compatible.
#[derive(Deserialize)]
struct Config {
    #[allow(dead_code)]
    version: u32,
    /// The service manager and its arguments. The last thing this process does.
    exec: Vec<String>,

    /// What `/` is declared to be, when the kernel could not mount that itself.
    #[serde(default)]
    root: Option<Root>,

    /// Filesystems to mount before activation, shallowest first.
    #[serde(default)]
    mounts: Vec<Mount>,

    /// Steps to take before the exec. Absent in a file from a configuration that needed none.
    #[serde(default)]
    pre: Vec<PreOp>,
}

/// What `/` is declared to be, when the kernel could not mount it (a tmpfs root). The kernel
/// mounts the store's filesystem instead, and this binary pivots.
#[derive(Deserialize)]
struct Root {
    #[serde(rename = "fsType")]
    fs_type: String,
    #[serde(default)]
    options: Vec<String>,
}

const TMPFS_MAGIC: i64 = 0x0102_1994;

/// Make every mount below `/` private, which pivot_root requires.
fn make_root_private() {
    // propagation is set with `mount_change`, not a mount flag
    if let Err(e) = rustix::mount::mount_change(
        "/",
        rustix::mount::MountPropagationFlags::REC | rustix::mount::MountPropagationFlags::PRIVATE,
    ) {
        say!("cannot make / private: {e} - pivot_root may refuse");
    }
}

fn is_tmpfs(path: &str) -> bool {
    rustix::fs::statfs(path)
        .map(|s| s.f_type as i64 == TMPFS_MAGIC)
        .unwrap_or(false)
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

    // split into flags and data, as for any mount
    let (flags, data) = split_options(&root.options);
    if let Err(e) = mount("tmpfs", new_root, "tmpfs", flags, data.as_str()) {
        rescue(&format!("cannot mount the declared tmpfs on {new_root}: {e}"));
    }

    if let Err(e) = fs::create_dir_all(&old_root) {
        rescue(&format!("cannot create {old_root}: {e}"));
    }

    if let Err(e) = rustix::process::pivot_root(new_root, &old_root) {
        rescue(&format!(
            "pivot_root({new_root}, {old_root}) failed: {e} - / may still be shared"
        ));
    }

    if let Err(e) = rustix::process::chdir("/") {
        say!("cannot chdir to the new root: {e}");
    }

    if let Err(e) = rustix::mount::unmount("/.old-root", rustix::mount::UnmountFlags::DETACH) {
        // not fatal: what it costs is a mount nothing can see rather than a boot
        say!("cannot detach the old root: {e}");
    } else if let Err(e) = fs::remove_dir("/.old-root") {
        say!("cannot remove /.old-root: {e}");
    }
}

/// A filesystem to mount before the service manager starts (`neededForBoot`).
#[derive(Deserialize)]
struct Mount {
    device: String,
    #[serde(rename = "mountPoint")]
    mount_point: PathBuf,
    #[serde(rename = "fsType")]
    fs_type: String,
    #[serde(default)]
    options: Vec<String>,
}

/// Split fstab-style options into mount(2) flags and filesystem data. `defaults` is dropped.
fn split_options(options: &[String]) -> (MountFlags, String) {
    let mut flags = MountFlags::empty();
    let mut data: Vec<&str> = Vec::new();

    for opt in options {
        match opt.as_str() {
            // fstab's word for "no options", which is not an option
            "defaults" => {}

            "nosuid" => flags |= MountFlags::NOSUID,
            "nodev" => flags |= MountFlags::NODEV,
            "noexec" => flags |= MountFlags::NOEXEC,
            "ro" => flags |= MountFlags::RDONLY,
            "sync" => flags |= MountFlags::SYNCHRONOUS,
            "dirsync" => flags |= MountFlags::DIRSYNC,
            "noatime" => flags |= MountFlags::NOATIME,
            "nodiratime" => flags |= MountFlags::NODIRATIME,
            "relatime" => flags |= MountFlags::RELATIME,
            "strictatime" => flags |= MountFlags::STRICTATIME,
            "silent" => flags |= MountFlags::SILENT,

            // `rw` and `atime` are the absence of their opposites rather than bits of their own
            "rw" | "atime" | "suid" | "dev" | "exec" | "async" => {}

            // everything else is the filesystem's business
            other => data.push(other),
        }
    }

    (flags, data.join(","))
}

/// Mount them in the order given, which is shallowest first.
fn mount_all(mounts: &[Mount]) {
    for m in mounts {
        if is_mounted_path(&m.mount_point) {
            continue;
        }

        if let Err(e) = fs::create_dir_all(&m.mount_point) {
            say!("cannot create {}: {e}", m.mount_point.display());
            continue;
        }

        let (flags, data) = split_options(&m.options);

        // mount(2) needs a path, so PARTUUID= is resolved (see partuuid.rs)
        let device = match partuuid::resolve(&m.device) {
            Ok(d) => d,
            Err(e) => {
                say!("cannot mount {} on {}: {e}", m.device, m.mount_point.display());
                continue;
            }
        };

        if let Err(e) = mount(
            device.as_str(),
            &m.mount_point,
            m.fs_type.as_str(),
            flags,
            data.as_str(),
        ) {
            // not fatal; a missing store is caught when the configuration is read
            say!(
                "cannot mount {} on {} ({}): {e}",
                m.device,
                m.mount_point.display(),
                m.fs_type
            );
        }
    }
}

fn is_mounted_path(target: &Path) -> bool {
    is_mounted(&target.to_string_lossy())
}

/// A step a backend needs before the exec, as data. dinit and openrc both copy trees from the
/// store to writable paths.
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum PreOp {
    /// Replace `to` with a writable copy of `from`, following symlinks out of the store.
    CopyTree {
        from: PathBuf,
        to: PathBuf,
        #[serde(default)]
        writable: bool,
    },
    Mkdir {
        path: PathBuf,
    },
    Symlink {
        from: PathBuf,
        to: PathBuf,
    },
    /// A named pipe, which a store path cannot contain.
    Mkfifo {
        path: PathBuf,
        #[serde(default = "fifo_mode")]
        mode: u32,
    },
}

fn fifo_mode() -> u32 {
    0o600
}

fn run_pre(ops: &[PreOp]) {
    for op in ops {
        let result = match op {
            PreOp::CopyTree { from, to, writable } => copy_tree(from, to, *writable),
            PreOp::Mkdir { path } => fs::create_dir_all(path).map_err(|e| e.to_string()),
            PreOp::Symlink { from, to } => {
                let _ = fs::remove_file(to);
                std::os::unix::fs::symlink(from, to).map_err(|e| e.to_string())
            }
            PreOp::Mkfifo { path, mode } => {
                let _ = fs::remove_file(path);
                rustix::fs::mknodat(
                    rustix::fs::CWD,
                    path,
                    rustix::fs::FileType::Fifo,
                    rustix::fs::Mode::from_bits_truncate(*mode),
                    0,
                )
                .map_err(|e| e.to_string())
            }
        };

        // not fatal: a backend missing its state reports that more precisely
        if let Err(e) = result {
            say!("pre step failed: {e}");
        }
    }
}

/// `rm -rf to && cp -rL from to && chmod -R u+w to`, which is what this replaces.
fn copy_tree(from: &Path, to: &Path, writable: bool) -> Result<(), String> {
    if to.exists() {
        let meta = fs::symlink_metadata(to).map_err(|e| e.to_string())?;
        if meta.is_dir() {
            fs::remove_dir_all(to).map_err(|e| format!("cannot replace {}: {e}", to.display()))?;
        } else {
            fs::remove_file(to).map_err(|e| format!("cannot replace {}: {e}", to.display()))?;
        }
    }
    copy_into(from, to, writable)
}

fn copy_into(from: &Path, to: &Path, writable: bool) -> Result<(), String> {
    // `metadata` rather than `symlink_metadata`, so a symlink is copied as what it points at
    let meta = fs::metadata(from).map_err(|e| format!("cannot read {}: {e}", from.display()))?;

    if meta.is_dir() {
        fs::create_dir_all(to).map_err(|e| format!("cannot create {}: {e}", to.display()))?;
        for entry in fs::read_dir(from).map_err(|e| format!("cannot list {}: {e}", from.display()))? {
            let entry = entry.map_err(|e| e.to_string())?;
            copy_into(&entry.path(), &to.join(entry.file_name()), writable)?;
        }
        if writable {
            make_writable(to, &meta)?;
        }
        return Ok(());
    }

    fs::copy(from, to).map_err(|e| format!("cannot copy {} to {}: {e}", from.display(), to.display()))?;
    if writable {
        make_writable(to, &meta)?;
    }
    Ok(())
}

fn make_writable(path: &Path, from: &fs::Metadata) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    let mut perms = from.permissions();
    perms.set_mode(perms.mode() | 0o200);
    fs::set_permissions(path, perms).map_err(|e| format!("cannot make {} writable: {e}", path.display()))
}


fn main() {
    // a panic here would otherwise be a kernel panic with a worse message attached
    std::panic::set_hook(Box::new(|info| {
        say!("panicked: {info}");
        say!("this is PID 1, so there is nowhere to return to");
    }));

    // step 1: /proc, to read the command line. Without an initrd nothing has mounted it.
    ensure_mount("proc", "/proc", "proc", MountFlags::NOSUID | MountFlags::NODEV | MountFlags::NOEXEC);

    let Boot { system, here } = match find_system() {
        Some(b) => b,
        None => rescue("cannot tell which system to activate: no finix_system= or init= on the kernel command line, no FINIX_SYSTEM, and no /run/current-system"),
    };

    // through `here`: `system` may not be reachable until the store is mounted
    let config = match read_config(&here) {
        Ok(c) => c,
        Err(e) => rescue(&format!("{e}")),
    };

    // step 2: propagation, before anything tries to pivot on it
    make_root_private();

    // step 3: the declared root, where the kernel could not mount it itself
    if let Some(root) = &config.root {
        pivot_to_declared_root(root);

        // /proc again: the first one went with the old root
        ensure_mount("proc", "/proc", "proc", MountFlags::NOSUID | MountFlags::NODEV | MountFlags::NOEXEC);
    }

    // step 4: the filesystems the configuration mounts first
    mount_all(&config.mounts);

    // the store is now at `system`
    say!("system is {}", system.display());

    // step 5: activation, which writes the service manager's /etc
    activate(&system);

    // step 6: whatever the backend needs in place first
    run_pre(&config.pre);

    // step 7: exec the service manager
    exec_manager(&config, &system)
}

/// Mount `target` unless something is already mounted there.
fn ensure_mount(source: &str, target: &str, fstype: &str, flags: MountFlags) {
    if is_mounted(target) {
        return;
    }

    // an initramfs may lack the mount point
    if let Err(e) = fs::create_dir_all(target) {
        say!("cannot create {target}: {e}");
        return;
    }

    if let Err(e) = mount(source, target, fstype, flags, "") {
        say!("cannot mount {fstype} on {target}: {e}");
    }
}

/// Whether something is mounted at `target`: it and its parent are on different devices.
/// Works without /proc.
fn is_mounted(target: &str) -> bool {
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

/// The toplevel, by two paths.
///
/// `system` is its real path, resolved by `resolve_system`. `here` is
/// where it is reachable now: the directory of `init=`. They differ with a tmpfs root until
/// `mount_all` mounts the store.
struct Boot {
    system: PathBuf,
    here: PathBuf,
}

/// The two names the kernel command line can give, parsed apart from reading it so the
/// precedence in `resolve_system` can be tested without a machine.
fn parse_cmdline(cmdline: &str) -> (Option<PathBuf>, Option<PathBuf>) {
    let mut named = None;
    let mut from_init = None;
    for param in cmdline.split_whitespace() {
        if let Some(v) = param.strip_prefix("finix_system=") {
            named.get_or_insert_with(|| PathBuf::from(v));
        }
        if let Some(v) = param.strip_prefix("init=") {
            from_init = Path::new(v).parent().map(Path::to_path_buf);
        }
    }
    (named, from_init)
}

/// Which system this boot is, in the order the answers are believed.
///
/// The command line first, because the kernel and the bootloader spelling it are this
/// machine's own boot contract. Then the environment, for a stage 1 that is not the
/// kernel's to begin with — a foreign initramfs, a container, unkernel's kw-init —
/// where there may be no finix command line to read at all and whoever execs this
/// binary is the only one who knows. Then the symlink activation left naming the
/// running generation, for a hand-off where /run survived the exec.
fn resolve_system(
    named: Option<PathBuf>,
    from_init: Option<PathBuf>,
    env_system: Option<String>,
    current_link: Option<PathBuf>,
) -> Option<PathBuf> {
    named
        .or(from_init)
        .or_else(|| env_system.filter(|v| !v.is_empty()).map(PathBuf::from))
        .or(current_link)
}

fn find_system() -> Option<Boot> {
    let cmdline = fs::read_to_string("/proc/cmdline").ok()?;
    let (named, from_init) = parse_cmdline(&cmdline);

    let env_system = std::env::var("FINIX_SYSTEM").ok();
    let current_link = fs::read_link("/run/current-system").ok().map(|target| {
        if target.is_absolute() {
            target
        } else {
            Path::new("/run").join(target)
        }
    });

    let system = resolve_system(named, from_init.clone(), env_system, current_link)?;
    let here = from_init
        .filter(|d| d.join("finix-init.json").exists())
        .unwrap_or_else(|| system.clone());
    Some(Boot { system, here })
}

fn read_config(system: &Path) -> Result<Config, String> {
    let path = system.join("finix-init.json");
    let text = fs::read_to_string(&path)
        .map_err(|e| format!("cannot read {}: {e} - is the store mounted?", path.display()))?;
    serde_json::from_str(&text).map_err(|e| format!("cannot parse {}: {e}", path.display()))
}

/// Run the closure's `activate`, wait for it, and place the two symlinks naming this generation.
fn activate(system: &Path) {
    let script = system.join("activate");
    match Command::new(&script).status() {
        Ok(status) if status.success() => {}
        Ok(status) => {
            // not fatal: activate carries on past failed snippets, and a booted machine is
            // easier to fix
            say!("activation reported {status} - the system may be incomplete");
        }
        Err(e) => rescue(&format!("cannot run {}: {e}", script.display())),
    }

    // written through a temporary and renamed, so never dangling
    link_atomically(system, "/run/booted-system");
    link_atomically(system, "/run/current-system");
}

fn link_atomically(target: &Path, link: &str) {
    let tmp = format!("{link}.finix-init");
    let _ = fs::remove_file(&tmp);
    if let Err(e) = std::os::unix::fs::symlink(target, &tmp) {
        say!("cannot create {tmp}: {e}");
        return;
    }
    if let Err(e) = fs::rename(&tmp, link) {
        say!("cannot move {tmp} to {link}: {e}");
    }
}

fn exec_manager(config: &Config, system: &Path) -> ! {
    let Some((program, args)) = config.exec.split_first() else {
        rescue("finix-init.json names no exec, so there is no service manager to hand over to")
    };

    // pass on the kernel's arguments after the init path
    let passed: Vec<OsString> = std::env::args_os().skip(1).collect();

    say!("exec {program}");
    let err = Command::new(program).args(args).args(&passed).exec();

    // exec only returns on failure
    say!("cannot exec {program}: {err}");
    rescue(&format!("the service manager named by {}/finix-init.json did not start", system.display()))
}

/// The end of every path that cannot continue: a shell from the store if reachable, otherwise
/// sleep, since PID 1 must not exit.
fn rescue(why: &str) -> ! {
    say!("{why}");

    for shell in ["/run/current-system/sw/bin/bash", "/bin/sh"] {
        if Path::new(shell).exists() {
            say!("dropping to {shell}");
            let _ = Command::new(shell).arg("-i").exec();
        }
    }

    say!("no shell is reachable, so there is nothing further to try");
    say!("the store holds {} entries", count_store());
    loop {
        std::thread::sleep(std::time::Duration::from_secs(3600));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_named_system() {
        let (named, from_init) = parse_cmdline("console=ttyS0 finix_system=/nix/store/aaa-system quiet");
        assert_eq!(named, Some(PathBuf::from("/nix/store/aaa-system")));
        assert_eq!(from_init, None);
    }

    #[test]
    fn parses_init_parent() {
        let (named, from_init) = parse_cmdline("init=/nix/store/aaa-system/init root=/dev/vda");
        assert_eq!(named, None);
        assert_eq!(from_init, Some(PathBuf::from("/nix/store/aaa-system")));
    }

    #[test]
    fn first_named_system_wins() {
        let (named, _) = parse_cmdline("finix_system=/first finix_system=/second");
        assert_eq!(named, Some(PathBuf::from("/first")));
    }

    #[test]
    fn resolve_prefers_cmdline_over_env() {
        let got = resolve_system(
            Some(PathBuf::from("/named")),
            Some(PathBuf::from("/initdir")),
            Some("/env".to_string()),
            Some(PathBuf::from("/current")),
        );
        assert_eq!(got, Some(PathBuf::from("/named")));
    }

    #[test]
    fn resolve_falls_back_to_env_then_current() {
        let got = resolve_system(None, None, Some("/env".to_string()), Some(PathBuf::from("/current")));
        assert_eq!(got, Some(PathBuf::from("/env")));

        let got = resolve_system(None, None, None, Some(PathBuf::from("/current")));
        assert_eq!(got, Some(PathBuf::from("/current")));
    }

    #[test]
    fn resolve_ignores_empty_env() {
        let got = resolve_system(None, None, Some(String::new()), Some(PathBuf::from("/current")));
        assert_eq!(got, Some(PathBuf::from("/current")));
    }

    #[test]
    fn resolve_none_when_nothing_names_a_system() {
        assert_eq!(resolve_system(None, None, None, None), None);
    }
}

/// Whether the store is mounted. Counts entries, since the mount point exists either way.
fn count_store() -> usize {
    fs::read_dir("/nix/store").map(|d| d.count()).unwrap_or(0)
}
