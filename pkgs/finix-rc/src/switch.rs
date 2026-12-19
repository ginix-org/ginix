//! `switch-to-configuration` operations and `ctl status`, all read from the latch directory.

use crate::latch::Latches;
use crate::manifest::Manifest;
use crate::proc;
use std::ffi::OsString;
use std::io::BufRead;
use std::os::unix::ffi::OsStringExt;
use std::process::{Command, ExitCode};
use std::time::Duration;

const GRACE: Duration = Duration::from_secs(5);
const POLL: Duration = Duration::from_millis(100);

/// Every unit this generation considers active, with its fingerprint. Active means a job was
/// launched, as for `fork` readiness.
pub fn list(manifest: &Manifest) -> ExitCode {
    let latches = Latches::new(&manifest.latch_dir);
    for name in latches.with_suffix(".fingerprint") {
        if let Ok(fingerprint) = std::fs::read_to_string(latches.fingerprint(&name)) {
            println!("{name}\t{fingerprint}");
        }
    }

    ExitCode::SUCCESS
}

/// Start each unit named on stdin. Names not in this generation are skipped.
///
/// The stop file is cleared here, just before starting, where it cannot race a running loop.
///
/// Each job gets the environment it would have at boot, not the caller's: a switch runs from
/// whatever shell started it.
pub fn activate(manifest: &Manifest, manifest_path: &str) -> ExitCode {
    let latches = Latches::new(&manifest.latch_dir);
    if let Err(e) = latches.ensure() {
        eprintln!("finix-rc activate: {}: {e}", manifest.latch_dir);
        return ExitCode::from(1);
    }

    let Ok(exe) = std::env::current_exe() else {
        eprintln!("finix-rc activate: cannot read /proc/self/exe");
        return ExitCode::from(1);
    };

    let environment = boot_environment();

    for name in names_on_stdin() {
        if !manifest.units.contains_key(&name) {
            continue;
        }

        let _ = std::fs::remove_file(latches.stop(&name));

        let mut cmd = Command::new(&exe);
        cmd.arg("job")
            .arg(manifest_path)
            .arg(&name)
            .env_clear()
            .envs(environment.iter().map(|(k, v)| (k, v)));

        if let Err(e) = proc::spawn_detached(&mut cmd) {
            eprintln!("finix-rc activate: {name}: {e}");
        }
    }

    ExitCode::SUCCESS
}

/// Stop each unit named on stdin, as shutdown does.
///
/// The stop file is written first, even with no pid: a unit between restarts has no pidfile and
/// would otherwise respawn. Only `activate` clears it. Oneshots have nothing to signal.
pub fn deactivate(manifest: &Manifest) -> ExitCode {
    let latches = Latches::new(&manifest.latch_dir);

    for name in names_on_stdin() {
        let _ = std::fs::write(latches.stop(&name), "");

        if let Some(pid) = latches.read_pid(&name) {
            proc::kill_group(pid, libc::SIGTERM);

            let deadline = std::time::Instant::now() + GRACE;
            while std::time::Instant::now() < deadline && proc::group_alive(pid) {
                proc::sleep(POLL);
            }

            proc::kill_group(pid, libc::SIGKILL);
        }

        let _ = std::fs::remove_file(latches.ready(&name));
        let _ = std::fs::remove_file(latches.fingerprint(&name));
        let _ = std::fs::remove_file(latches.pid(&name));
    }

    ExitCode::SUCCESS
}

/// The state for `ctl status`: `.pid` is running, `.ready` latched, and a `.fingerprint` alone
/// means the job finished (normal for a oneshot).
pub fn status(manifest: &Manifest) -> ExitCode {
    let latches = Latches::new(&manifest.latch_dir);

    for name in latches.with_suffix(".fingerprint") {
        let state = if Latches::exists(&latches.pid(&name)) {
            "running"
        } else if Latches::exists(&latches.ready(&name)) {
            "done"
        } else {
            "stopped"
        };

        println!("{name}\t{state}");
    }

    ExitCode::SUCCESS
}

fn names_on_stdin() -> Vec<String> {
    std::io::stdin()
        .lock()
        .lines()
        .map_while(Result::ok)
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

/// PID 1's environment, which is what `finix-rc init` and every job it starts inherit: no PID 1
/// that hosts finix-rc changes it. Empty if it cannot be read.
fn boot_environment() -> Vec<(OsString, OsString)> {
    let Ok(raw) = std::fs::read("/proc/1/environ") else {
        return Vec::new();
    };

    raw.split(|&b| b == 0)
        .filter_map(|pair| {
            let eq = pair.iter().position(|&b| b == b'=')?;
            Some((
                OsString::from_vec(pair[..eq].to_vec()),
                OsString::from_vec(pair[eq + 1..].to_vec()),
            ))
        })
        .collect()
}
