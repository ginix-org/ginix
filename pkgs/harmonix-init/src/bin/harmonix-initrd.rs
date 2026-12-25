//! The initrd's PID 1, and the commands its units call.
//!
//!   harmonix-initrd              PID 1: start the supervisor, wait for `done`, stop the
//!                             supervisor, then switch_root to the real system.
//!   harmonix-initrd done         the system is mounted on /sysroot: switch to it.
//!   harmonix-initrd rescue WHY   a step failed: PID 1 opens the rescue shell, or reboots, as
//!                             `boot.initrd.emergencyAccess` says.
//!
//! The configuration is `/etc/harmonix-initrd.json`.

use std::fs;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use harmonix_init::{cmdline_init, ensure_mount, is_mounted, say};
use nix::mount::MsFlags;
use serde::Deserialize;

const CONFIG: &str = "/etc/harmonix-initrd.json";

/// Where the real system is mounted before the switch.
const SYSROOT: &str = "/sysroot";

/// Why rescue was asked for, one line per request.
const FAILED: &str = "/run/harmonix-initrd/failed";

/// How long processes left after the supervisor stops get between TERM and KILL.
const SWEEP_GRACE: Duration = Duration::from_secs(5);

#[derive(Deserialize)]
struct Config {
    /// Run by `/bin/sh -c`. Does not exit while the supervisor runs.
    child: String,

    /// Run by `/bin/sh -c` after `done`: stops every unit, then returns.
    stop: String,

    /// `none`, `shell` or `password`.
    access: String,
}

fn read_config() -> Result<Config, String> {
    let text = fs::read_to_string(CONFIG).map_err(|e| format!("cannot read {CONFIG}: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("cannot parse {CONFIG}: {e}"))
}

fn main() {
    let _ = harmonix_init::PROGRAM.set(env!("CARGO_BIN_NAME"));

    let args: Vec<String> = std::env::args().skip(1).collect();

    match args.first().map(String::as_str) {
        Some("done") => signal_pid1(libc::SIGUSR1),
        Some("rescue") => {
            let why = args[1..].join(" ");
            let _ = fs::create_dir_all("/run/harmonix-initrd");
            let _ = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(FAILED)
                .and_then(|mut f| {
                    use std::io::Write;
                    writeln!(f, "{}", if why.is_empty() { "a step failed" } else { &why })
                });
            signal_pid1(libc::SIGUSR2);
            std::process::exit(1);
        }
        _ if std::process::id() == 1 => pid1(),
        _ => {
            eprintln!("usage: harmonix-initrd [done | rescue WHY]  (as PID 1, no arguments)");
            std::process::exit(2);
        }
    }
}

fn signal_pid1(signal: libc::c_int) {
    if unsafe { libc::kill(1, signal) } != 0 {
        say!("cannot signal PID 1: {}", std::io::Error::last_os_error());
        std::process::exit(1);
    }
}

fn pid1() -> ! {
    std::panic::set_hook(Box::new(|info| say!("panicked: {info}")));

    mount_early();

    let config = match read_config() {
        Ok(c) => c,
        Err(e) => {
            // without a configuration there is no access setting either: no shell
            say!("{e}");
            reboot_after(10);
        }
    };

    // SIGCHLD, SIGUSR1 and SIGUSR2 are taken with sigwaitinfo, so block them. Children get an
    // empty mask back in `shell`.
    let mask = signal_set(&[libc::SIGCHLD, libc::SIGUSR1, libc::SIGUSR2]);
    unsafe { libc::sigprocmask(libc::SIG_BLOCK, &mask, std::ptr::null_mut()) };

    match shell(&config.child).spawn() {
        Ok(c) => {
            let supervisor = c.id() as i32;
            loop {
                let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
                let signal = unsafe { libc::sigwaitinfo(&mask, &mut info) };

                if signal == libc::SIGUSR1 {
                    break;
                }

                if signal == libc::SIGUSR2 {
                    let why = fs::read_to_string(FAILED).unwrap_or_default();
                    let _ = fs::remove_file(FAILED);
                    rescue(&config, why.trim_end());
                    break;
                }

                // SIGCHLD
                if reap_all().contains(&supervisor) {
                    rescue(&config, "the supervisor exited before the system was mounted");
                    break;
                }
            }
        }
        Err(e) => rescue(&config, &format!("cannot start the supervisor: {e}")),
    }

    say!("switching to the real system");
    stop(&config);

    loop {
        let why = switch_root();
        rescue(&config, &why);
    }
}

/// What the supervisor and the units need before anything starts.
fn mount_early() {
    let hardened = MsFlags::MS_NOSUID | MsFlags::MS_NODEV | MsFlags::MS_NOEXEC;
    ensure_mount("proc", "/proc", "proc", hardened, "");
    ensure_mount("sysfs", "/sys", "sysfs", hardened, "");
    ensure_mount("devtmpfs", "/dev", "devtmpfs", MsFlags::MS_NOSUID, "mode=0755");
    ensure_mount("tmpfs", "/run", "tmpfs", MsFlags::MS_NOSUID | MsFlags::MS_NODEV, "mode=0755");

    for (target, link) in [
        ("/proc/self/fd", "/dev/fd"),
        ("/proc/self/fd/0", "/dev/stdin"),
        ("/proc/self/fd/1", "/dev/stdout"),
        ("/proc/self/fd/2", "/dev/stderr"),
    ] {
        let _ = fs::remove_file(link);
        let _ = std::os::unix::fs::symlink(target, link);
    }

    for dir in [SYSROOT, "/tmp"] {
        let _ = fs::create_dir_all(dir);
    }
}

fn signal_set(signals: &[libc::c_int]) -> libc::sigset_t {
    unsafe {
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        for &s in signals {
            libc::sigaddset(&mut set, s);
        }
        set
    }
}

/// `/bin/sh -c command`, with an empty signal mask.
fn shell(command: &str) -> Command {
    let mut cmd = Command::new("/bin/sh");
    cmd.arg("-c").arg(command).env("PATH", "/bin:/sbin");
    unmasked(&mut cmd);
    cmd
}

fn unmasked(cmd: &mut Command) {
    unsafe {
        cmd.pre_exec(|| {
            let empty = signal_set(&[]);
            libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
            Ok(())
        });
    }
}

/// Reap every child that has exited, without blocking. Their pids.
fn reap_all() -> Vec<i32> {
    let mut reaped = Vec::new();
    loop {
        let mut status = 0;
        let pid = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
        if pid <= 0 {
            return reaped;
        }
        reaped.push(pid);
    }
}

/// Stop the supervisor's units, then end every process left: the supervisor itself, and
/// anything a unit left behind. Nothing may keep the initramfs busy.
fn stop(config: &Config) {
    // Reap while it runs: a supervisor that exits must be gone, not a zombie the stop command
    // still sees.
    match shell(&config.stop).spawn() {
        Ok(c) => {
            let stopper = c.id() as i32;
            loop {
                let pid = unsafe { libc::waitpid(-1, std::ptr::null_mut(), 0) };
                if pid == stopper || pid < 0 {
                    break;
                }
            }
        }
        Err(e) => say!("cannot stop the supervisor: {e}"),
    }

    unsafe {
        libc::kill(-1, libc::SIGTERM);
        libc::kill(-1, libc::SIGCONT);
    }

    let deadline = Instant::now() + SWEEP_GRACE;
    while Instant::now() < deadline {
        reap_all();
        // ECHILD: nothing left
        if unsafe { libc::waitpid(-1, std::ptr::null_mut(), libc::WNOHANG) } < 0 {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    say!("processes are still running after {}s; killing them", SWEEP_GRACE.as_secs());
    unsafe { libc::kill(-1, libc::SIGKILL) };
    while unsafe { libc::waitpid(-1, std::ptr::null_mut(), 0) } > 0 {}
}

/// Hand PID 1 to the real system's init with util-linux's `switch_root`, which moves /dev,
/// /proc, /sys and /run along and frees the initramfs. Returns only why it could not.
fn switch_root() -> String {
    let init = cmdline_init().unwrap_or_else(|| "/init".to_string());

    if !is_mounted(SYSROOT) {
        return format!("nothing is mounted on {SYSROOT}");
    }
    if !Path::new(&format!("{SYSROOT}{init}")).exists() {
        return format!("{SYSROOT}{init} does not exist; is init= right?");
    }

    // switch_root moves these into the new root, but detaches any whose directory is missing
    // there, as on a fresh tmpfs root
    for dir in ["dev", "proc", "sys", "run"] {
        let _ = fs::create_dir_all(format!("{SYSROOT}/{dir}"));
    }

    let empty = signal_set(&[]);
    unsafe { libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut()) };

    let err = Command::new("/bin/switch_root")
        .arg(SYSROOT)
        .arg(&init)
        .env("PATH", "/bin:/sbin")
        .exec();

    format!("cannot run switch_root: {err}")
}

/// Say why, then open the rescue shell until it is left with the system mounted on /sysroot.
/// Without access, reboot.
fn rescue(config: &Config, why: &str) {
    console_stdio();
    say!("{why}");

    if config.access != "shell" && config.access != "password" {
        say!("the rescue shell is disabled (boot.initrd.emergencyAccess)");
        reboot_after(10);
    }

    loop {
        say!("to continue:  mount the system on {SYSROOT}, then leave the shell");
        say!("to reboot:    reboot -f");

        let mut cmd = if config.access == "password" {
            let mut c = Command::new("/bin/sulogin");
            c.arg("/dev/console");
            c
        } else {
            let mut c = Command::new("/bin/sh");
            c.arg("-i");
            c
        };
        cmd.env("PATH", "/bin:/sbin")
            .stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        unmasked(&mut cmd);

        match cmd.spawn() {
            Ok(mut c) => {
                let _ = c.wait();
            }
            Err(e) => {
                say!("cannot start the rescue shell: {e}");
                reboot_after(10);
            }
        }

        reap_all();
        if is_mounted(SYSROOT) {
            return;
        }
    }
}

/// stdin, stdout and stderr on /dev/console.
fn console_stdio() {
    use std::os::fd::AsRawFd;
    if let Ok(console) = fs::OpenOptions::new().read(true).write(true).open("/dev/console") {
        for fd in 0..3 {
            unsafe { libc::dup2(console.as_raw_fd(), fd) };
        }
    }
}

fn reboot_after(seconds: u64) -> ! {
    say!("rebooting in {seconds}s");
    std::thread::sleep(Duration::from_secs(seconds));
    unsafe {
        libc::sync();
        libc::reboot(libc::RB_AUTOBOOT);
    }
    // reboot(2) returns only on failure, and PID 1 must not exit
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}
