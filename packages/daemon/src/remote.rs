//! `--host`: run this same command on another machine through ssh. Nothing
//! else here knows about the network; only the client's standard streams cross.
use std::{io, os::unix::process::CommandExt, process::Command};

/// Options that belong to this machine and are not sent to the other one.
const LOCAL: [&str; 3] = ["--host", "--remote-program", "--runtime"];

/// One word as sh, bash and fish all read it back. ssh joins its arguments
/// with spaces for the remote login shell, and fish treats a backslash
/// inside single quotes specially, so quotes and backslashes stay outside.
pub fn quote(word: &str) -> String {
    if word.is_empty() {
        return "''".into();
    }
    let mut quoted = String::new();
    let mut open = false;
    for character in word.chars() {
        let bare = matches!(character, '\'' | '\\');
        if bare == open {
            quoted.push('\'');
            open = !open;
        }
        if bare {
            quoted.push('\\');
        }
        quoted.push(character);
    }
    if open {
        quoted.push('\'');
    }
    quoted
}

/// The command line for the other machine: this process's own arguments
/// without the options in `LOCAL` and their values. Everything from the first
/// `--` on belongs to the command being run and passes through untouched.
pub fn forwarded(args: &[String]) -> Vec<String> {
    let mut kept = Vec::new();
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        if arg == "--" {
            kept.push(arg.clone());
            kept.extend(rest.cloned());
            break;
        }
        if LOCAL.contains(&arg.as_str()) {
            rest.next();
        } else if !LOCAL
            .iter()
            .any(|option| arg.strip_prefix(option).is_some_and(|value| value.starts_with('=')))
        {
            kept.push(arg.clone());
        }
    }
    kept
}

/// The arguments for ssh. A destination ssh would read as an option is refused.
pub fn command(
    destination: &str,
    program: &str,
    args: &[String],
    terminal: bool,
    new_terminal: bool,
) -> io::Result<Vec<String>> {
    if destination.is_empty() || destination.starts_with('-') {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("--host needs an ssh destination, not '{destination}'"),
        ));
    }
    let mut command = vec![
        if terminal { "-t" } else { "-T" }.to_string(),
        destination.to_string(),
    ];
    // SSH normally leaves this flag behind. Clearing a fresh PTY would
    // put escape sequences before the ACP viewer's first JSON frame.
    if terminal && new_terminal {
        command.extend(["env".into(), "GOBLINS_NEW_TERMINAL=1".into()]);
    }
    command.push(quote(program));
    command.extend(args.iter().map(|arg| quote(arg)));
    Ok(command)
}

/// Replace this process with ssh running `program` on `destination` with this
/// process's own arguments `args`. Returns only when that failed.
pub fn run(destination: &str, program: &str, args: &[String]) -> io::Error {
    let terminal = unsafe { libc::isatty(0) == 1 && libc::isatty(1) == 1 };
    let new_terminal = std::env::var_os("GOBLINS_NEW_TERMINAL").is_some();
    let command = match command(destination, program, &forwarded(args), terminal, new_terminal) {
        Ok(command) => command,
        Err(error) => return error,
    };
    let ssh = std::env::var_os("GOBLINS_SSH").unwrap_or_else(|| "ssh".into());
    let error = Command::new(&ssh)
        .env_remove("GOBLINS_MANIFEST")
        .env_remove("GOBLINS_DEFAULT_MANIFEST")
        .args(command)
        .exec();
    io::Error::new(
        error.kind(),
        format!("cannot run {}: {error}", ssh.to_string_lossy()),
    )
}

/// `port open` on another machine's daemon: forward the port there and say
/// where it is; no browser opens, since the endpoint is on that machine.
/// The remote command is built from the parsed command line: `state_dir`
/// is the only option that crosses. `ask` decides whether to forward any
/// free host port when the port is taken there.
pub fn open(
    destination: &str,
    program: &str,
    state_dir: Option<&std::path::Path>,
    goblin: &str,
    port: u16,
    ask: impl Fn(u16) -> bool,
) -> io::Result<String> {
    let mut args = vec![];
    if let Some(state_dir) = state_dir {
        let state_dir = state_dir
            .to_str()
            .ok_or_else(|| io::Error::other("--state-dir must be valid UTF-8"))?;
        args.extend(["--state-dir".to_string(), state_dir.to_string()]);
    }
    args.extend([
        "port".into(),
        "forward".into(),
        goblin.into(),
        port.to_string(),
    ]);
    let ssh = std::env::var_os("GOBLINS_SSH").unwrap_or_else(|| "ssh".into());
    let forward = |args: &[String]| -> io::Result<std::process::Output> {
        Command::new(&ssh)
            .env_remove("GOBLINS_MANIFEST")
            .env_remove("GOBLINS_DEFAULT_MANIFEST")
            .args(command(destination, program, args, false, false)?)
            .stdin(std::process::Stdio::null())
            .output()
    };
    let mut output = forward(&args)?;
    if !output.status.success()
        && crate::port::taken(&String::from_utf8_lossy(&output.stderr))
        && ask(port)
    {
        *args.last_mut().unwrap() = format!("0:{port}");
        output = forward(&args)?;
    }
    if !output.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&output.stderr).trim().to_string(),
        ));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let endpoint = stdout
        .lines()
        .next()
        .and_then(|line| line.split('\t').next())
        .filter(|e| !e.is_empty())
        .ok_or_else(|| io::Error::other("the remote forward printed no endpoint"))?;
    Ok(format!(
        "http://{endpoint} on {destination}: the forward is on the daemon's machine; open it there, or reach it with ssh -L"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| word.to_string()).collect()
    }

    #[test]
    fn quote_survives_posix_shells_and_fish() {
        assert_eq!(quote(""), "''");
        assert_eq!(quote("list"), "'list'");
        assert_eq!(quote(r"a'b\c d"), r"'a'\''b'\\'c d'");
        assert_eq!(quote("'"), r"\'");
        assert_eq!(quote(r"\\x"), r"\\\\'x'");
    }

    #[test]
    fn a_remote_port_open_forwards_there_and_opens_nothing_here() {
        use std::os::unix::fs::PermissionsExt;
        let _forking = goblins_unix::forking();
        let directory = goblins_unix::temp_directory().unwrap();
        let log = directory.join("calls");
        // A fake ssh: the first forward finds the port taken, the second
        // gets a free one. An opener on PATH would leave a mark.
        let ssh = directory.join("ssh");
        std::fs::write(
            &ssh,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$*\" >> {log}\ncase \"$*\" in\n  *\"'0:8080'\"*) printf '127.0.0.1:41234\\t8080\\n' ;;\n  *) echo 'goblins: 8080: cannot bind host 127.0.0.1:8080: Address in use' >&2; exit 1 ;;\nesac\n",
                log = log.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&ssh, std::fs::Permissions::from_mode(0o755)).unwrap();
        // SAFETY: no other thread of this test reads the environment.
        unsafe { std::env::set_var("GOBLINS_SSH", &ssh) };
        let asked = std::cell::Cell::new(None);
        // A state directory named like the subcommand is no subcommand.
        let message = open(
            "box",
            "goblins",
            Some(std::path::Path::new("open")),
            "snikk",
            8080,
            |port| {
                asked.set(Some(port));
                true
            },
        )
        .unwrap();
        unsafe { std::env::remove_var("GOBLINS_SSH") };
        assert_eq!(asked.get(), Some(8080));
        assert!(
            message.starts_with("http://127.0.0.1:41234 on box:"),
            "{message}"
        );
        let calls = std::fs::read_to_string(&log).unwrap();
        assert_eq!(
            calls,
            "-T box 'goblins' '--state-dir' 'open' 'port' 'forward' 'snikk' '8080'\n-T box 'goblins' '--state-dir' 'open' 'port' 'forward' 'snikk' '0:8080'\n"
        );
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn forwarded_drops_the_local_options() {
        assert_eq!(
            forwarded(&words(&[
                "--runtime", "/nix/local.json", "--host", "box", "--state-dir", "/s",
                "--remote-program", "/bin/goblins", "list",
            ])),
            words(&["--state-dir", "/s", "list"])
        );
        assert_eq!(
            forwarded(&words(&[
                "--runtime=/nix/local.json", "--host=box", "--remote-program=/bin/goblins",
                "--state-dir=/s", "list",
            ])),
            words(&["--state-dir=/s", "list"])
        );
        // Not an option of ours just because it starts like one.
        assert_eq!(forwarded(&words(&["--hostile", "x"])), words(&["--hostile", "x"]));
    }

    #[test]
    fn forwarded_leaves_the_command_after_the_separator_alone() {
        assert_eq!(
            forwarded(&words(&[
                "exec", "--host", "box", "grub", "--", "ssh", "--host", "other", "--runtime=x", "--",
            ])),
            words(&["exec", "grub", "--", "ssh", "--host", "other", "--runtime=x", "--"])
        );
    }

    #[test]
    fn command_is_what_ssh_receives() {
        let args = words(&["exec", "grub", "--", "echo", "it's"]);
        assert_eq!(
            command("hans@box", "goblins", &args, true, false).unwrap(),
            words(&["-t", "hans@box", "'goblins'", "'exec'", "'grub'", "'--'", "'echo'", r"'it'\''s'"])
        );
        assert_eq!(command("box", "/opt/my goblins", &[], false, false).unwrap(), words(&["-T", "box", "'/opt/my goblins'"]));
    }

    #[test]
    fn command_refuses_a_destination_ssh_would_read_as_an_option() {
        for destination in ["", "-oProxyCommand=evil"] {
            let error = command(destination, "goblins", &[], false, false).unwrap_err();
            assert!(error.to_string().contains("--host needs an ssh destination"), "{error}");
        }
    }
}
