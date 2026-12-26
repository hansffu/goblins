//! Boxes, as every use of the runner needs them.
use crate::{Error, image};
use boxlite::{
    AdvancedBoxOptions, BoxCommand, BoxOptions, BoxliteError, BoxliteOptions, BoxliteRuntime,
    LiteBox, NetworkSpec, RootfsSpec, SecurityOptions,
    experimental::{ExperimentalFeature, RuntimeBuilder},
    runtime::options::VolumeSpec,
};
use futures::StreamExt;
use std::{
    net::Ipv4Addr,
    path::{Path, PathBuf},
    time::Instant,
};

/// BoxLite starts the VM without its jail if there is no bwrap.
pub fn check_jail() -> Result<(), Error> {
    let runtime =
        std::env::var_os("BOXLITE_RUNTIME_DIR").ok_or("BOXLITE_RUNTIME_DIR is not set")?;
    let bwrap = Path::new(&runtime).join("bwrap");
    let output = std::process::Command::new(&bwrap).arg("--version").output();
    match output {
        Ok(output) if output.status.success() => Ok(()),
        _ => Err(format!(
            "BoxLite's jail needs {}, which does not run",
            bwrap.display()
        )
        .into()),
    }
}

/// BoxLite refuses a box with nested virtualization unless its runtime allows it.
pub fn runtime(home: PathBuf, nested_virtualization: bool) -> Result<BoxliteRuntime, Error> {
    let mut builder = RuntimeBuilder::new(BoxliteOptions {
        home_dir: home,
        ..Default::default()
    });
    if nested_virtualization {
        builder = builder.enable(ExperimentalFeature::NestedVirtualization);
    }
    Ok(builder.build()?)
}

pub fn options(image: &Path, jail: bool) -> BoxOptions {
    let mut advanced = AdvancedBoxOptions::default();
    advanced.security = if jail {
        SecurityOptions::enabled()
    } else {
        SecurityOptions::disabled()
    };
    // The VM's process keeps a descriptor for every shared file in the guest's
    // cache, and a dev shell alone has more than BoxLite's 65536. BoxLite lowers
    // this to the host's hard limit.
    advanced.security.resource_limits.max_open_files = Some(1 << 20);
    // For the guest's mounts and devices. The VM is the boundary.
    advanced.privileged = true;
    BoxOptions {
        rootfs: RootfsSpec::RootfsPath(image.to_string_lossy().into_owned()),
        // The image's own command does not matter; this one keeps the box up.
        entrypoint: Some(
            ["/bin/sh", "-c", "exec sleep infinity"]
                .map(String::from)
                .into(),
        ),
        network: NetworkSpec::Enabled {
            allow_net: everything_but_the_host(),
        },
        advanced,
        ..Default::default()
    }
}

pub fn folder(host: &Path, guest: &str, read_only: bool) -> VolumeSpec {
    VolumeSpec {
        host_path: host.to_string_lossy().into_owned(),
        guest_path: guest.into(),
        read_only,
        ..Default::default()
    }
}

/// Every address except the box's own network, where BoxLite forwards one to
/// the host's loopback interface.
fn everything_but_the_host() -> Vec<String> {
    let network = u32::from(Ipv4Addr::new(192, 168, 127, 0));
    let sibling = |length: u32| {
        let bit = 1 << (32 - length);
        let address = Ipv4Addr::from((network ^ bit) & !(bit - 1));
        format!("{address}/{length}")
    };
    (1..=24).map(sibling).collect()
}

/// Boot a box and check that its image meets the contract.
pub async fn start(vm: LiteBox) -> Result<LiteBox, Error> {
    let started = Instant::now();
    vm.start().await.map_err(|error| match error {
        BoxliteError::Unsupported(_) => format!("this host cannot run the box: {error}"),
        _ => format!(
            "the box did not start, which an image without /bin/sh or sleep also causes: {error}"
        ),
    })?;
    eprintln!(
        "goblins-vm-runner: started in {:.1} s",
        started.elapsed().as_secs_f32()
    );
    let check = BoxCommand::new("/bin/sh").args(["-c", image::GUEST_CHECK]);
    if run(&vm, check).await? != 0 {
        return Err("the image does not meet the image contract; see above".into());
    }
    Ok(vm)
}

/// Runs a command as root and passes on its output. Returns its exit code.
pub async fn run(vm: &LiteBox, command: BoxCommand) -> Result<i32, Error> {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn goblins_publish_no_ports_and_exclude_the_box_network() {
        let options = options(Path::new("/image"), true);
        assert!(options.ports.is_empty());
        let NetworkSpec::Enabled { allow_net: blocks } = options.network else {
            panic!("a goblin needs outbound access");
        };
        assert!(!blocks.is_empty(), "an empty allowlist grants full access");
        let contains = |block: &String, address: Ipv4Addr| {
            let (network, length) = block.split_once('/').unwrap();
            let network = u32::from(network.parse::<Ipv4Addr>().unwrap());
            let length: u32 = length.parse().unwrap();
            u32::from(address) >> (32 - length) == network >> (32 - length)
        };
        for last in 0..=255 {
            let address = Ipv4Addr::new(192, 168, 127, last);
            assert!(
                !blocks.iter().any(|block| contains(block, address)),
                "{address}"
            );
        }
        for address in [
            [0, 0, 0, 0],
            [192, 168, 126, 255],
            [192, 168, 128, 0],
            [1, 1, 1, 1],
            [255, 255, 255, 255],
        ] {
            let found = blocks.iter().any(|block| contains(block, address.into()));
            assert!(found, "{address:?}");
        }
    }
}
