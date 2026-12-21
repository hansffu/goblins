//! Create or select a worktree inside the sandbox.
use clap::{CommandFactory, Parser};
use goblins_protocol::{REQUEST_SOCKET, contract};
use serde_json::json;
use std::{
    fs::{self, File},
    os::{fd::AsRawFd, unix::net::UnixStream},
    path::Path,
    process::Command,
};

#[path = "../../metadata.rs"]
mod metadata;
use metadata::valid_name;

/// Create or select a Git worktree and print its absolute path.
///
/// Run inside the repository. An existing branch NAME is checked out.
/// A new branch starts at HEAD or --base REF. Work in the printed path.
#[derive(Parser)]
struct Args {
    #[arg(required_unless_present_any = ["main", "completions"], conflicts_with = "main")]
    name: Option<String>,
    /// Start a new branch at REF
    #[arg(long, value_name = "REF", conflicts_with = "main")]
    base: Option<String>,
    /// Select the main checkout and print its path
    #[arg(long)]
    main: bool,
    #[arg(long, hide = true, exclusive = true)]
    completions: Option<clap_complete::Shell>,
}

fn main() {
    let args = Args::parse();
    if let Some(shell) = args.completions {
        clap_complete::generate(
            shell,
            &mut Args::command(),
            "goblin-worktree",
            &mut std::io::stdout(),
        );
    } else if let Err(error) = run(args) {
        eprintln!("goblin-worktree: {error}");
        std::process::exit(1);
    }
}

const NO_FOLDER: &str =
    "this goblin has no worktree folder: check its launch directory and worktree configuration";

fn run(args: Args) -> Result<(), String> {
    let folder = std::env::var_os("GOBLINS_WORKTREES").ok_or(NO_FOLDER)?;
    let checkout = std::env::var_os("GOBLINS_CHECKOUT").ok_or(NO_FOLDER)?;
    let path = if let Some(name) = &args.name {
        if !valid_name(name) {
            return Err(format!(
                "'{name}' is not a valid worktree name: use letters, digits, '.', '_' and '-', starting with a letter or digit"
            ));
        }
        let target = Path::new(&folder).join(name);
        match fs::symlink_metadata(&target) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                create(name, &target, args.base.as_deref())?
            }
            Err(e) => return Err(format!("{}: {e}", target.display())),
            Ok(_) => (),
        }
        verify(&target, Path::new(&checkout)).map_err(|e| {
            format!(
                "{} is not a worktree of {}: {e}",
                target.display(),
                Path::new(&checkout).display()
            )
        })?;
        target
    } else {
        checkout.into()
    };
    let mut socket = UnixStream::connect(REQUEST_SOCKET).map_err(|e| e.to_string())?;
    contract::initialize(&mut socket, json!(0), contract::EndpointRole::Sandbox)
        .map_err(|e| e.to_string())?;
    contract::exchange::<contract::sandbox::SessionsSetDirectory>(
        &mut socket,
        json!(1),
        contract::SetDirectoryParams {
            path: Some(path.clone()),
            label: args.name,
        },
    )
    .map_err(|e| e.to_string())?;
    println!("{}", path.display());
    Ok(())
}

fn verify(target: &Path, checkout: &Path) -> Result<(), String> {
    let dir = metadata::pin(target)?;
    let git = metadata::open_beneath(dir.as_raw_fd(), ".git", libc::O_RDONLY | libc::O_NONBLOCK)
        .map_err(|e| format!(".git: {e}"))?;
    let (actual, _) = metadata::checkout_of(target, File::from(git))?;
    if actual != checkout {
        return Err(format!("belongs to {}", actual.display()));
    }
    Ok(())
}

/// `git worktree add` from the current directory, which is in the repository:
/// on the branch `name` if it exists, otherwise on a new one from `base`.
fn create(name: &str, target: &Path, base: Option<&str>) -> Result<(), String> {
    let target_text = target.to_string_lossy();
    let branch = format!("refs/heads/{name}");
    let exists = git(&["show-ref", "--verify", "--quiet", &branch])?
        .status
        .success();
    let output = git(&add_arguments(name, &target_text, base, exists)?)?;
    if output.status.success() {
        return Ok(());
    }
    let mut message = String::from_utf8_lossy(&output.stderr).trim().to_string();
    if message.is_empty() {
        message = String::from_utf8_lossy(&output.stdout).trim().to_string();
    }
    Err(format!("git worktree add: {message}"))
}

/// `git worktree add` on the existing branch `name`, or on a new one from
/// `base` (HEAD by default); a base for an existing branch is refused.
fn add_arguments<'a>(
    name: &'a str,
    target: &'a str,
    base: Option<&'a str>,
    exists: bool,
) -> Result<Vec<&'a str>, String> {
    if exists {
        if base.is_some() {
            return Err(format!(
                "branch '{name}' exists; --base only applies to a new branch"
            ));
        }
        return Ok(vec!["worktree", "add", target, name]);
    }
    let mut args = vec!["worktree", "add", "-b", name, target];
    args.extend(base);
    Ok(args)
}

fn git(args: &[&str]) -> Result<std::process::Output, String> {
    Command::new("git")
        .args(args)
        .output()
        .map_err(|e| format!("cannot run git: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn select_a_name_or_main() {
        for args in ["fix", "fix --base main", "--main"] {
            assert!(
                Args::try_parse_from(
                    std::iter::once("goblin-worktree").chain(args.split_whitespace())
                )
                .is_ok()
            );
        }
        for args in ["", "--base main", "--main fix", "--main --base main"] {
            assert!(
                Args::try_parse_from(
                    std::iter::once("goblin-worktree").chain(args.split_whitespace())
                )
                .is_err()
            );
        }
    }

    #[test]
    fn names_are_branch_and_directory_names() {
        for good in [
            "a",
            "fix",
            "fix-2",
            "fix-login",
            "v1.2_x",
            "9lives",
            &"a".repeat(100),
        ] {
            assert!(valid_name(good), "{good}");
        }
        for bad in [
            "",
            "a/b",
            "../x",
            "../api/fix",
            "..",
            ".hidden",
            ".git",
            "-x",
            "_x",
            "a b",
            &"a".repeat(101),
        ] {
            assert!(!valid_name(bad), "{bad}");
        }
    }

    #[test]
    fn verify_requires_the_real_worktree_of_the_expected_checkout() {
        let root = fs::canonicalize(goblins_unix::temp_directory().unwrap()).unwrap();
        let checkout = root.join("code/api");
        let target = root.join("trees/api/fix");
        let admin = checkout.join(".git/worktrees/fix");
        fs::create_dir_all(&admin).unwrap();
        fs::create_dir_all(&target).unwrap();
        fs::write(
            target.join(".git"),
            format!("gitdir: {}\n", admin.display()),
        )
        .unwrap();
        fs::write(
            admin.join("gitdir"),
            format!("{}\n", target.join(".git").display()),
        )
        .unwrap();
        verify(&target, &checkout).unwrap();
        let alias = root.join("trees/api/alias");
        std::os::unix::fs::symlink(&target, &alias).unwrap();
        assert!(verify(&alias, &checkout).is_err());
        let other = root.join("code/other");
        fs::create_dir_all(other.join(".git")).unwrap();
        assert_eq!(
            verify(&target, &other).unwrap_err(),
            format!("belongs to {}", checkout.display())
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn an_existing_branch_is_checked_out_and_a_new_one_starts_at_its_base() {
        assert_eq!(
            add_arguments("fix", "/w/fix", None, true).unwrap(),
            ["worktree", "add", "/w/fix", "fix"]
        );
        assert_eq!(
            add_arguments("two", "/w/two", Some("main"), false).unwrap(),
            ["worktree", "add", "-b", "two", "/w/two", "main"]
        );
        assert_eq!(
            add_arguments("two", "/w/two", None, false).unwrap(),
            ["worktree", "add", "-b", "two", "/w/two"]
        );
        assert_eq!(
            add_arguments("third", "/w/third", Some("main"), true).unwrap_err(),
            "branch 'third' exists; --base only applies to a new branch"
        );
    }
}
