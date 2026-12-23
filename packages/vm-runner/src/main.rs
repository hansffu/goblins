//! Boots one BoxLite box from an image in an OCI layout directory. This is the
//! only program that links BoxLite. So far it runs one command in the box and
//! removes the box again; docs/specs/BOXLITE-PLAN.org says what comes next.

mod image;

use boxlite::{
    AdvancedBoxOptions, BoxCommand, BoxOptions, BoxliteOptions, BoxliteRuntime, LiteBox,
    NetworkSpec, RootfsSpec, SecurityOptions,
};
use futures::StreamExt;
use std::error::Error;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Instant;

const USAGE: &str = "usage: goblins-vm-runner [--without-jail] IMAGE HOME COMMAND [ARGUMENT...]

Boots IMAGE, an OCI layout directory, and runs COMMAND in it as root.
HOME is a directory for this box alone, on a disk rather than a tmpfs.
--without-jail is for trying an image inside a goblin, which cannot create
the namespaces that BoxLite's jail needs.";

struct Arguments {
    jail: bool,
    image: PathBuf,
    home: PathBuf,
    command: Vec<String>,
}

fn arguments(mut given: Vec<String>) -> Option<Arguments> {
    let jail = given.first().is_none_or(|first| first != "--without-jail");
    if !jail {
        given.remove(0);
    }
    if given.len() < 3 {
        return None;
    }
    let command = given.split_off(2);
    Some(Arguments {
        jail,
        image: given.remove(0).into(),
        home: given.remove(0).into(),
        command,
    })
}

/// Runs a command as root and passes on its output. Returns its exit code.
async fn run(vm: &LiteBox, command: BoxCommand) -> Result<i32, Box<dyn Error>> {
    let mut execution = vm.exec(command.user("0:0")).await?;
    let (stdout, stderr) = (execution.stdout(), execution.stderr());
    let copy_out = async {
        if let Some(mut stream) = stdout {
            while let Some(text) = stream.next().await {
                print!("{text}");
            }
        }
    };
    let copy_err = async {
        if let Some(mut stream) = stderr {
            while let Some(text) = stream.next().await {
                eprint!("{text}");
            }
        }
    };
    tokio::join!(copy_out, copy_err);
    Ok(execution.wait().await?.exit_code)
}

async fn boot(arguments: Arguments) -> Result<i32, Box<dyn Error>> {
    image::check_layout(&arguments.image)?;
    let started = Instant::now();
    let runtime = BoxliteRuntime::new(BoxliteOptions {
        home_dir: arguments.home,
        ..Default::default()
    })?;
    let mut advanced = AdvancedBoxOptions::default();
    advanced.security = if arguments.jail {
        SecurityOptions::enabled()
    } else {
        SecurityOptions::disabled()
    };
    // For the guest's mounts and devices. The VM is the boundary.
    advanced.privileged = true;
    let options = BoxOptions {
        rootfs: RootfsSpec::RootfsPath(arguments.image.to_string_lossy().into_owned()),
        // The image's own command does not matter; this one keeps the box up.
        entrypoint: Some(
            ["/bin/sh", "-c", "exec sleep infinity"]
                .map(String::from)
                .into(),
        ),
        // Sparse; the guest grows the image to fill it.
        disk_size_gb: Some(10),
        // Nothing here needs the network yet. The tunnel to the guest agent will.
        network: NetworkSpec::Disabled,
        advanced,
        ..Default::default()
    };
    let vm = runtime.create(options, None).await?;
    let result = async {
        vm.start().await.map_err(|error| {
            format!("the box did not start, which an image without /bin/sh or sleep also causes: {error}")
        })?;
        eprintln!("goblins-vm-runner: started in {:.1} s", started.elapsed().as_secs_f32());
        let check = BoxCommand::new("/bin/sh").args(["-c", image::GUEST_CHECK]);
        if run(&vm, check).await? != 0 {
            return Err("the image does not meet the image contract; see above".into());
        }
        let mut command = arguments.command.into_iter();
        let program = command.next().expect("arguments() requires a command");
        run(&vm, BoxCommand::new(program).args(command)).await
    }
    .await;
    // Stopping also removes the box.
    let stopped = vm.stop().await;
    runtime.shutdown(None).await?;
    let code = result?;
    stopped?;
    Ok(code)
}

fn main() -> ExitCode {
    let Some(arguments) = arguments(std::env::args().skip(1).collect()) else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let runtime = tokio::runtime::Runtime::new().expect("start the async runtime");
    match runtime.block_on(boot(arguments)) {
        Ok(code) => ExitCode::from(u8::try_from(code).unwrap_or(1)),
        Err(error) => {
            eprintln!("goblins-vm-runner: {error}");
            ExitCode::FAILURE
        }
    }
}
