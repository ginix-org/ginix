// Runs a login session: what a session command runs instead of its payload.
//
// No shell runs, so configuration values cannot execute anything; see `expand`. The
// configuration is a directory of files written by modules/providers/services/users.nix.
//
// In order:
//
//   1. set the user's session variables, so the payload passes them on
//   2. start the session bus, unless there is one, before the payload registers on it
//   3. start the payload: a compositor, a shell, whatever the session is
//   4. run `--session-env` until it succeeds, which is readiness, and export what it prints
//      (e.g. the wayland socket)
//   5. start the supervisor, which inherits all of that and passes it to its units
//   6. wait for the payload, then stop the tree, then the bus

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::fs;
use std::io::{self, BufRead, BufReader, PipeWriter, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::Mutex;
use std::thread::sleep;
use std::time::Duration;

/// the generated configuration. A fixed path, as `sessionLauncher` is used with no arguments.
const CONFIG_DIR: &str = "/etc/finix/session-launch";

const POLL: Duration = Duration::from_millis(100);

/// how long the payload may take to become ready before a warning. The wait itself is
/// unbounded; it ends when the payload exits.
const READY_REPORT_AFTER: u32 = 300;

/// how long a supervisor has to stop before SIGKILL
const STOP_GRACE: u32 = 50;

/// how long teardown waits for the logger to drain; a payload's last lines say why it died
const DRAIN_GRACE: u32 = 10;

/// the writing end of the pipe to the `--log` logger, if any. `warn` writes here too.
static LOG: Mutex<Option<PipeWriter>> = Mutex::new(None);

fn warn(args: std::fmt::Arguments) {
    let line = format!("session-launch: {args}\n");

    if let Ok(log) = LOG.lock() {
        if let Some(mut writer) = log.as_ref() {
            let _ = writer.write_all(line.as_bytes());
            return;
        }
    }

    let _ = io::stderr().write_all(line.as_bytes());
}

macro_rules! warn {
    ($($arg:tt)*) => { warn(format_args!($($arg)*)) };
}

/// what the system knows about one user's tree.
struct UserConfig {
    /// the argv that supervises the user's units, run as the user in the session
    supervisor: Vec<String>,
    /// the signal that asks the supervisor to stop (`supervisor.stopSignal`)
    stop_signal: String,
    /// what stops it, if not a signal; see `supervisor.stop`
    stop: Option<Vec<String>>,
    /// the user's logger argv (`users.<name>.log.command`), `%n` not yet substituted
    log: Option<Vec<String>>,
    /// the user's session environment, set before the payload, in a stable order
    variables: BTreeMap<String, String>,
}

struct Config {
    /// `kill`, by store path: std can only send SIGKILL
    kill: PathBuf,
    /// the session bus daemon argv, or None without dbus. From the configuration, not PATH.
    bus: Option<Vec<String>>,
    users: BTreeMap<String, UserConfig>,
}

/// A file's contents without the trailing newline, or None if missing (distinct from empty).
fn read_field(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    Some(text.trim_end_matches('\n').to_string())
}

/// An argv, one argument per line, so nothing needs quoting. Arguments cannot contain newlines.
fn read_argv(path: &Path) -> Option<Vec<String>> {
    let text = read_field(path)?;
    let argv: Vec<String> = text.lines().map(str::to_string).collect();
    if argv.is_empty() {
        None
    } else {
        Some(argv)
    }
}

impl Config {
    fn load(dir: &Path) -> io::Result<Config> {
        let kill = PathBuf::from(
            read_field(&dir.join("kill"))
                .unwrap_or_else(|| "/run/current-system/sw/bin/kill".into()),
        );

        let mut users = BTreeMap::new();
        let users_dir = dir.join("users");
        if users_dir.is_dir() {
            for entry in fs::read_dir(&users_dir)? {
                let entry = entry?;
                let name = entry.file_name().to_string_lossy().into_owned();
                let path = entry.path();

                // not an error here; the contract refuses that at evaluation
                let Some(supervisor) = read_argv(&path.join("supervisor")) else {
                    continue;
                };

                let mut variables = BTreeMap::new();
                if let Some(text) = read_field(&path.join("variables")) {
                    for line in text.lines() {
                        // NAME=VALUE, split on the first `=` only: a value may contain them.
                        if let Some((name, value)) = line.split_once('=') {
                            variables.insert(name.to_string(), value.to_string());
                        }
                    }
                }

                users.insert(
                    name,
                    UserConfig {
                        supervisor,
                        stop_signal: read_field(&path.join("stop-signal"))
                            .unwrap_or_else(|| "TERM".into()),
                        stop: read_argv(&path.join("stop")),
                        log: read_argv(&path.join("log")),
                        variables,
                    },
                );
            }
        }

        Ok(Config {
            kill,
            bus: read_argv(&dir.join("bus")),
            users,
        })
    }
}

struct Args {
    user: String,
    /// an executable, run with no arguments (no shell)
    session_env: Option<PathBuf>,
    /// the name the user's logger gets as `%n`, or None to leave output where it was
    log: Option<String>,
    payload: Vec<OsString>,
}

unsafe extern "C" {
    fn getuid() -> u32;
}

/// The user this process runs as, by name: the default for `--user`. From the real uid and
/// /etc/passwd, not `$USER`, which may be stale under `setpriv --reuid`.
fn current_user() -> Option<String> {
    let uid = unsafe { getuid() }.to_string();

    fs::read_to_string("/etc/passwd")
        .ok()?
        .lines()
        .find_map(|line| {
            let mut fields = line.split(':');
            let name = fields.next()?;
            (fields.nth(1)? == uid).then(|| name.to_string())
        })
}

fn usage(message: &str) -> ! {
    warn!("{message}");
    std::process::exit(2);
}

fn parse_args() -> Args {
    let mut user = None;
    let mut session_env = None;
    let mut log = None;
    let mut payload = Vec::new();

    let mut args = env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_string_lossy().as_ref() {
            "--user" => {
                user = Some(match args.next() {
                    Some(v) => v.to_string_lossy().into_owned(),
                    None => usage("--user needs a value"),
                })
            }
            "--session-env" => {
                session_env = Some(match args.next() {
                    Some(v) => PathBuf::from(v),
                    None => usage("--session-env needs a value"),
                })
            }
            "--log" => {
                log = Some(match args.next() {
                    Some(v) => v.to_string_lossy().into_owned(),
                    None => usage("--log needs a name"),
                })
            }
            "--" => {
                payload.extend(args);
                break;
            }
            other => usage(&format!("unrecognised argument {other}")),
        }
    }

    let Some(user) = user.or_else(current_user) else {
        usage("--user was not given, and the current uid has no entry in /etc/passwd")
    };
    if payload.is_empty() {
        usage("nothing to run");
    }

    Args {
        user,
        session_env,
        log,
        payload,
    }
}

/// Substitute variable references in a session variable's value.
///
/// Recognises `$NAME`, `${NAME}`, `${NAME:+text}` and `${NAME:-text}`, as in a shell. Anything
/// else is literal, so `$(cmd)` is text. Unset is empty. Variables are set in order, so a
/// reference sees earlier ones.
///
/// Needed for `SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent` and environment.d(5)'s
/// `${XDG_CONFIG_DIRS:+:$XDG_CONFIG_DIRS}`.
fn expand(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] != b'$' {
            // not a reference. Byte indexing is safe: the matched bytes are ASCII.
            let start = i;
            while i < bytes.len() && bytes[i] != b'$' {
                i += 1;
            }
            out.push_str(&input[start..i]);
            continue;
        }

        // `${...}`
        if let Some(b'{') = bytes.get(i + 1) {
            if let Some(end) = input[i + 2..].find('}') {
                let body = &input[i + 2..i + 2 + end];
                i = i + 3 + end;

                let (name, alternate) = match body.find(":+") {
                    Some(at) => (&body[..at], Some((true, &body[at + 2..]))),
                    None => match body.find(":-") {
                        Some(at) => (&body[..at], Some((false, &body[at + 2..]))),
                        None => (body, None),
                    },
                };

                if !is_name(name) {
                    // not a reference after all, so it is the text it looks like
                    out.push_str("${");
                    out.push_str(body);
                    out.push('}');
                    continue;
                }

                let value = env::var(name).unwrap_or_default();
                match alternate {
                    Some((when_set, text)) => {
                        if when_set == !value.is_empty() {
                            out.push_str(&expand(text));
                        }
                    }
                    None => out.push_str(&value),
                }
                continue;
            }

            // an unclosed `${`, which is text
            out.push('$');
            i += 1;
            continue;
        }

        // `$NAME`
        let start = i + 1;
        let mut end = start;
        while end < bytes.len() && is_name_byte(bytes[end], end == start) {
            end += 1;
        }

        if end == start {
            // a bare `$`: literal, which is what makes `$(hostname)` text rather than a command
            out.push('$');
            i += 1;
            continue;
        }

        out.push_str(&env::var(&input[start..end]).unwrap_or_default());
        i = end;
    }

    out
}

fn is_name_byte(b: u8, first: bool) -> bool {
    b == b'_' || b.is_ascii_alphabetic() || (!first && b.is_ascii_digit())
}

fn is_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .enumerate()
            .all(|(i, b)| is_name_byte(b, i == 0))
}

/// A command from an argv. No shell, so a redirection or pipe is a literal argument.
fn command(argv: &[String]) -> Command {
    let mut c = Command::new(&argv[0]);
    c.args(&argv[1..]);
    c
}

/// the status a process exited with, as a shell would report it: a signal becomes 128 + n.
fn status_code(status: ExitStatus) -> i32 {
    status
        .code()
        .unwrap_or_else(|| 128 + status.signal().unwrap_or(0))
}

/// Run `--session-env` until it succeeds, exporting what it printed.
///
/// Err with the payload's status if the payload exits first.
fn await_session(probe: &Path, payload: &mut Child, payload_argv0: &str) -> Result<(), i32> {
    let mut waited = 0u32;

    loop {
        let output = Command::new(probe).stderr(Stdio::null()).output();

        if let Ok(output) = output {
            if output.status.success() {
                // one NAME=VALUE per line
                for line in String::from_utf8_lossy(&output.stdout).lines() {
                    if let Some((name, value)) = line.split_once('=') {
                        env::set_var(name, value);
                    }
                }
                return Ok(());
            }
        }

        if let Ok(Some(status)) = payload.try_wait() {
            warn!("{payload_argv0} exited before the session was ready");
            return Err(status_code(status));
        }

        sleep(POLL);
        waited += 1;

        if waited == READY_REPORT_AFTER {
            warn!("still waiting for the session after 30s");
        }
    }
}

/// Wait for the payload, polling so a failed supervisor is reported when it fails.
fn await_payload(payload: &mut Child, supervisor: Option<&mut Child>, user: &str) -> i32 {
    let mut supervisor = supervisor;
    let mut reported = false;

    loop {
        if let Ok(Some(status)) = payload.try_wait() {
            return status_code(status);
        }

        if let Some(child) = supervisor.as_deref_mut() {
            if let Ok(Some(status)) = child.try_wait() {
                if !reported {
                    reported = true;
                    let code = status_code(status);
                    if code != 0 {
                        warn!("the supervisor for {user} exited {code}");
                    }
                }
                // reaped; the session continues without a tree
                supervisor = None;
            }
        }

        sleep(POLL);
    }
}

/// Wait for a child asked to stop, killing it after the grace period.
fn reap_within_grace(child: &mut Child, what: &str) {
    let mut waited = 0u32;
    while waited < STOP_GRACE {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        sleep(POLL);
        waited += 1;
    }

    warn!("{what} did not stop; killing it");
    let _ = child.kill();
    let _ = child.wait();
}

/// stop the supervisor, by whichever means the implementation named, and make sure it is gone.
fn stop_supervisor(config: &Config, user: &UserConfig, name: &str, child: &mut Child) {
    if let Ok(Some(_)) = child.try_wait() {
        // already gone, and already reported by `await_payload` if it mattered
        return;
    }

    match &user.stop {
        Some(argv) => {
            let _ = command(argv).status();
        }
        None => {
            let _ = Command::new(&config.kill)
                .arg(format!("-{}", user.stop_signal))
                .arg(child.id().to_string())
                .status();
        }
    }

    reap_within_grace(child, &format!("the supervisor for {name}"));
}

/// stdout and stderr for a child: the logger's pipe with `--log`, otherwise inherited.
fn output() -> (Stdio, Stdio) {
    let clone = || {
        LOG.lock()
            .ok()?
            .as_ref()
            .and_then(|writer| writer.try_clone().ok())
            .map(Stdio::from)
    };

    match (clone(), clone()) {
        (Some(out), Some(err)) => (out, err),
        _ => (Stdio::inherit(), Stdio::inherit()),
    }
}

/// Start the user's logger, `%n` replaced with `name`, reading a pipe. Returns the pipe's
/// writing end and the logger. It runs as this process does: as the user.
fn start_logger(argv: &[String], name: &str) -> io::Result<(PipeWriter, Child)> {
    let argv: Vec<String> = argv.iter().map(|arg| arg.replace("%n", name)).collect();
    let (reader, writer) = io::pipe()?;
    let child = command(&argv).stdin(Stdio::from(reader)).spawn()?;
    Ok((writer, child))
}

/// Start the session bus, unless the session already has one.
///
/// The socket is `unix:dir=` in the runtime directory, so two sessions of one user do not
/// collide. Children learn the address by inheritance.
fn start_bus(argv: &[String]) -> Option<Child> {
    if env::var_os("DBUS_SESSION_BUS_ADDRESS").is_some() {
        return None;
    }

    let mut daemon = command(argv);
    daemon.arg("--nofork").arg("--print-address");
    if let Some(dir) = env::var_os("XDG_RUNTIME_DIR") {
        let mut address = OsString::from("--address=unix:dir=");
        address.push(dir);
        daemon.arg(address);
    }

    let (_, err) = output();
    let mut child = match daemon.stdout(Stdio::piped()).stderr(err).spawn() {
        Ok(child) => child,
        Err(error) => {
            warn!("could not start the session bus: {error}");
            return None;
        }
    };

    // the daemon prints its address once listening, which is the readiness check
    let mut address = String::new();
    let read = child
        .stdout
        .take()
        .map(|stdout| BufReader::new(stdout).read_line(&mut address));

    let address = address.trim_end();
    if !matches!(read, Some(Ok(n)) if n > 0) || address.is_empty() {
        warn!("the session bus exited without an address; the session has no bus");
        let _ = child.kill();
        let _ = child.wait();
        return None;
    }

    env::set_var("DBUS_SESSION_BUS_ADDRESS", address);
    Some(child)
}

/// stop the bus, after the tree, and wait for it.
fn stop_bus(config: &Config, child: &mut Child) {
    if let Ok(Some(_)) = child.try_wait() {
        return;
    }

    let _ = Command::new(&config.kill)
        .arg("-TERM")
        .arg(child.id().to_string())
        .status();

    reap_within_grace(child, "the session bus");
}

/// The end of every session: stop the bus, let the logger drain, exit with the payload's status.
fn finish(
    config: &Config,
    bus: Option<&mut Child>,
    logger: Option<&mut Child>,
    status: i32,
) -> ! {
    if let Some(child) = bus {
        stop_bus(config, child);
    }

    if let Some(child) = logger {
        // the logger ends when the last writer closes. Bounded: a bus-activated process may
        // still hold the pipe. Not killed after: it finishes on its own once that process ends.
        if let Ok(mut log) = LOG.lock() {
            log.take();
        }

        let mut waited = 0u32;
        while !matches!(child.try_wait(), Ok(Some(_))) && waited < DRAIN_GRACE {
            sleep(POLL);
            waited += 1;
        }
    }

    std::process::exit(status);
}

fn main() {
    let args = parse_args();

    let config = match Config::load(Path::new(CONFIG_DIR)) {
        Ok(config) => config,
        Err(error) => {
            warn!("could not read {CONFIG_DIR}: {error}");
            std::process::exit(1);
        }
    };

    let user = config.users.get(&args.user);

    // before anything else starts, so this program's own warnings go to the log too
    let mut logger = match (&args.log, user.and_then(|user| user.log.as_deref())) {
        (Some(name), Some(argv)) => match start_logger(argv, name) {
            Ok((writer, child)) => {
                if let Ok(mut log) = LOG.lock() {
                    *log = Some(writer);
                }
                Some(child)
            }
            Err(error) => {
                warn!("could not start the logger for {}: {error}", args.user);
                None
            }
        },
        _ => None,
    };

    if user.is_none() {
        // not fatal: the session still starts
        warn!("no service tree is declared for {}", args.user);
    }

    // before the payload, so everything it spawns inherits them
    if let Some(user) = user {
        for (name, value) in &user.variables {
            env::set_var(name, expand(value));
        }
    }

    let mut bus = config.bus.as_deref().and_then(start_bus);

    let payload_argv0 = args.payload[0].to_string_lossy().into_owned();
    let (out, err) = output();
    let mut payload = match Command::new(&args.payload[0])
        .args(&args.payload[1..])
        .stdout(out)
        .stderr(err)
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            warn!("could not run {payload_argv0}: {error}");
            finish(&config, bus.as_mut(), logger.as_mut(), 1);
        }
    };

    if let Some(probe) = &args.session_env {
        if let Err(status) = await_session(probe, &mut payload, &payload_argv0) {
            finish(&config, bus.as_mut(), logger.as_mut(), status);
        }
    }

    // after readiness, so the supervisor passes on what `--session-env` printed
    let mut supervisor = user.and_then(|user| {
        let (out, err) = output();
        match command(&user.supervisor).stdout(out).stderr(err).spawn() {
            Ok(child) => Some(child),
            Err(error) => {
                warn!("could not start the supervisor for {}: {error}", args.user);
                None
            }
        }
    });

    let status = await_payload(&mut payload, supervisor.as_mut(), &args.user);

    // the session is over; stop the tree
    if let (Some(user), Some(child)) = (user, supervisor.as_mut()) {
        stop_supervisor(&config, user, &args.user, child);
    }

    finish(&config, bus.as_mut(), logger.as_mut(), status);
}
