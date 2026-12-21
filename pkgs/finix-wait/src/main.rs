//! Block until a unit is live, for the `waitFor` readiness kinds. One subcommand per kind.
//!
//! Polls on a short backoff: a stat costs microseconds, and unlike inotify there is no window
//! between arming a watch and checking.

use std::io::{Error, ErrorKind};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::ExitCode;
use std::thread::sleep;
use std::time::Duration;

/// Starts tight and backs off to a ceiling, so a missing target does not spin.
const FIRST_DELAY: Duration = Duration::from_millis(1);
const MAX_DELAY: Duration = Duration::from_millis(20);

fn backoff(delay: &mut Duration) {
    sleep(*delay);
    *delay = (*delay * 2).min(MAX_DELAY);
}

/// `[ -e ]`, which follows symlinks: a dangling one is not something a dependent can use.
fn exists(path: &Path) -> bool {
    path.metadata().is_ok()
}

fn wait_path(path: &Path) {
    let mut delay = FIRST_DELAY;
    while !exists(path) {
        backoff(&mut delay);
    }
}

/// Connects rather than checking the path: the socket exists from `bind()`, before `listen()`.
fn wait_socket(path: &Path) {
    wait_path(path);

    let mut delay = FIRST_DELAY;
    while UnixStream::connect(path).is_err() {
        backoff(&mut delay);
    }
}

unsafe extern "C" {
    fn kill(pid: i32, signal: i32) -> i32;
}

/// The pid in the file must be alive; a stale file outlives its process.
fn pid_is_live(path: &Path) -> bool {
    let Ok(contents) = std::fs::read_to_string(path) else {
        return false;
    };

    let Ok(pid) = contents.trim().parse::<i32>() else {
        return false;
    };

    // signal 0 only checks; EPERM means it is alive and someone else's
    pid > 0
        && (unsafe { kill(pid, 0) } == 0
            || Error::last_os_error().kind() == ErrorKind::PermissionDenied)
}

fn wait_pidfile(path: &Path) {
    let mut delay = FIRST_DELAY;
    while !pid_is_live(path) {
        backoff(&mut delay);
    }
}

fn usage() -> ExitCode {
    eprintln!(
        "usage: finix-wait <path|socket|pidfile> PATH

  path     return once PATH exists
  socket   return once PATH exists and accepts a connection
  pidfile  return once PATH names a process which is running"
    );
    ExitCode::from(2)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();

    let [kind, target] = args.as_slice() else {
        return usage();
    };

    let target = Path::new(target);

    match kind.as_str() {
        "path" => wait_path(target),
        "socket" => wait_socket(target),
        "pidfile" => wait_pidfile(target),
        _ => return usage(),
    }

    ExitCode::SUCCESS
}
