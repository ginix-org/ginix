//! PID 1's preamble on every finix boot: mounts, activation, then exec of the service manager.
//!
//! With an initrd most of it is a no-op. Without one, nothing is mounted and /etc does not exist
//! yet. It decides from what it finds, not from flags.
//!
//! Failures either continue or end in `rescue`; PID 1 must not exit.

use std::ffi::OsString;
use std::fs;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use nix::sys::stat::{mode_t, Mode};
use nix::unistd::mkfifo;

mod sys;
use finix_init::{is_mounted, say};
use serde::Deserialize;



/// This binary's configuration: `finix-init.json` in the toplevel. Fields added later are
/// optional, so generations stay compatible.
#[derive(Deserialize)]
struct Config {
    #[allow(dead_code)]
    version: u32,
    /// The toplevel's path once the store is mounted. It may differ from the one this was started
    /// by; see `toplevel`.
    system: PathBuf,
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
/// mounts the store's filesystem instead; see `sys::adopt_root`.
#[derive(Deserialize)]
struct Root {
    #[serde(rename = "fsType")]
    fs_type: String,
    // FreeBSD keeps the root the kernel mounted
    #[cfg_attr(target_os = "freebsd", allow(dead_code))]
    #[serde(default)]
    options: Vec<String>,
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

        // mount(2) needs a path, so names such as PARTUUID= are resolved first
        let mounted = sys::resolve_device(&m.device)
            .and_then(|device| sys::mount(&device, &m.mount_point, &m.fs_type, &m.options));
        if let Err(e) = mounted {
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
        mode: mode_t,
    },
}

fn fifo_mode() -> mode_t {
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
                mkfifo(path, Mode::from_bits_truncate(*mode)).map_err(|e| e.to_string())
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
    let _ = finix_init::PROGRAM.set(env!("CARGO_BIN_NAME"));

    // a panic here would otherwise be a kernel panic with a worse message attached
    std::panic::set_hook(Box::new(|info| {
        say!("panicked: {info}");
        say!("this is PID 1, so there is nowhere to return to");
    }));

    // step 1: the configuration, from the toplevel this was started in
    let config = match toplevel().and_then(|dir| read_config(&dir)) {
        Ok(c) => c,
        Err(e) => rescue(&e),
    };

    // step 2: the declared root, starting from what the kernel mounted
    sys::adopt_root(config.root.as_ref());

    // step 3: the filesystems the configuration mounts first
    mount_all(&config.mounts);

    // the store is now at `system`
    say!("system is {}", config.system.display());

    // step 4: activation, which writes the service manager's /etc
    activate(&config.system);

    // step 5: whatever the backend needs in place first
    run_pre(&config.pre);

    // step 6: exec the service manager
    exec_manager(&config)
}

/// The directory of argv[0], which is `init=` as written: `<toplevel>/init`. That is a symlink to
/// this binary, so it must not be resolved.
///
/// With a tmpfs root this is the toplevel's path on the device the kernel mounted. Its real path
/// is `Config::system`.
fn toplevel() -> Result<PathBuf, String> {
    let argv0 = PathBuf::from(std::env::args_os().next().unwrap_or_default());
    match argv0.parent() {
        Some(dir) if argv0.is_absolute() => Ok(dir.to_path_buf()),
        _ => Err(format!("started as {argv0:?}, not <toplevel>/init; is init= right?")),
    }
}

fn read_config(toplevel: &Path) -> Result<Config, String> {
    let path = toplevel.join("finix-init.json");
    let text = fs::read_to_string(&path)
        .map_err(|e| format!("cannot read {}: {e} - is init= right?", path.display()))?;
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

fn exec_manager(config: &Config) -> ! {
    let Some((program, args)) = config.exec.split_first() else {
        rescue("finix-init.json names no exec, so there is no service manager to hand over to")
    };

    // pass on the kernel's arguments after the init path
    let passed: Vec<OsString> = std::env::args_os().skip(1).collect();

    say!("exec {program}");
    let err = Command::new(program).args(args).args(&passed).exec();

    // exec only returns on failure
    say!("cannot exec {program}: {err}");
    rescue(&format!("the service manager named by {}/finix-init.json did not start", config.system.display()))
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

/// Whether the store is mounted. Counts entries, since the mount point exists either way.
fn count_store() -> usize {
    fs::read_dir("/nix/store").map(|d| d.count()).unwrap_or(0)
}
