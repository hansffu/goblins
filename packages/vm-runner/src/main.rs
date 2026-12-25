//! Runs a goblin in a BoxLite box, or one command in a box to try an image.
//! This is the only program that links BoxLite. docs/specs/BOXLITE.org
//! describes its place.

mod goblin;
mod image;
mod share;
mod terminal;
mod vm;

use boxlite::{BoxCommand, NetworkSpec};
use std::process::ExitCode;

type Error = Box<dyn std::error::Error + Send + Sync>;

const USAGE: &str = "usage: goblins-vm-runner [--without-jail] IMAGE HOME COMMAND [ARGUMENT...]
       goblins-vm-runner [--without-jail] --goblin CONFIGURATION

Boots IMAGE, an OCI layout directory, and runs COMMAND in it as root.
HOME is a directory for this box alone, on a disk rather than a tmpfs.
--goblin is for the supervisor: it runs the goblin that the file describes.
--without-jail is for trying things inside a goblin, which cannot create
the namespaces that BoxLite's jail and the shared files need.";

/// Try an image: run one command in it.
fn try_image(image: &str, home: &str, command: &[String], jail: bool) -> Result<i32, Error> {
    image::check_layout(image.as_ref())?;
    if jail {
        vm::check_jail()?;
    }
    tokio::runtime::Runtime::new()?.block_on(async {
        let runtime = vm::runtime(home.into(), false)?;
        let mut options = vm::options(image.as_ref(), jail);
        options.disk_size_gb = Some(10);
        options.network = NetworkSpec::Disabled;
        let result = async {
            let vm = vm::start(runtime.create(options, None).await?).await?;
            vm::run(&vm, BoxCommand::new(&command[0]).args(&command[1..])).await
        }
        .await;
        // Also stops and removes the box.
        let stopped = runtime.shutdown(None).await;
        let code = result?;
        stopped?;
        Ok(code)
    })
}

/// Reports an error, if there is one.
fn exit_code(result: Result<i32, Error>) -> i32 {
    result.unwrap_or_else(|error| {
        eprintln!("goblins-vm-runner: {error}");
        1
    })
}

fn main() -> ExitCode {
    let mut arguments: Vec<_> = std::env::args().skip(1).collect();
    let jail = arguments
        .first()
        .is_none_or(|first| first != "--without-jail");
    if !jail {
        arguments.remove(0);
    }
    let result = match arguments.as_slice() {
        [leader] if leader == terminal::ARGUMENT => {
            terminal::lead().map(|()| 0).map_err(Into::into)
        }
        [flag, configuration] if flag == "--goblin" => goblin::run(configuration, jail),
        [image, home, command @ ..] if !command.is_empty() => try_image(image, home, command, jail),
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    // Exit without waiting for threads that still relay.
    std::process::exit(exit_code(result))
}
