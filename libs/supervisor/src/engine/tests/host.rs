//! Engine behaviour that needs user namespaces and the Nix-built helper.
use super::*;
use goblins_runtime::ports::{Call, Reply};
use std::os::unix::fs::MetadataExt;
use std::time::{Duration, Instant};

fn runtime_field(name: &str) -> PathBuf {
    let path = std::env::var_os("GOBLINS_TEST_RUNTIME")
        .expect("GOBLINS_TEST_RUNTIME is unset; run host tests with `just test-rust-host`");
    let value: serde_json::Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    value[name].as_str().unwrap().into()
}

#[test]
#[ignore = "needs user namespaces and the runtime fixture; run with `just test-rust-host`"]
fn listings_share_one_scan_that_sees_the_goblins_servers() {
    let directory = unix::temp_directory().unwrap();
    let network = {
        let _forking = unix::forking();
        crate::network::Network::hold(
            &runtime_field("posix_shell"),
            &directory,
            &Default::default(),
        )
        .unwrap()
    };
    let helper = runtime_field("helper");
    // A server in the goblin's network, on its loopback only.
    let mut keeper = {
        let _forking = unix::forking();
        crate::ports::Keeper::start(&helper, network.user.as_raw_fd(), network.net.as_raw_fd())
            .unwrap()
    };
    use crate::ports::Sockets;
    let socket = keeper.socket(crate::ports::Family::V4).unwrap();
    let server = std::net::TcpListener::from(socket);
    // Bind through a std listener made from the namespace's socket.
    let address = libc::sockaddr_in {
        sin_family: libc::AF_INET as _,
        sin_port: 0,
        sin_addr: libc::in_addr {
            s_addr: u32::from(std::net::Ipv4Addr::LOCALHOST).to_be(),
        },
        sin_zero: [0; 8],
    };
    unix::cvt(unsafe {
        libc::bind(
            server.as_raw_fd(),
            (&address as *const libc::sockaddr_in).cast(),
            std::mem::size_of::<libc::sockaddr_in>() as _,
        )
    })
    .unwrap();
    unix::cvt(unsafe { libc::listen(server.as_raw_fd(), 4) }).unwrap();
    let port = server.local_addr().unwrap().port();

    let (worker, _commands, _results) = worker();
    let mut local = ready(worker);
    local.ports = Some(crate::ports::Holder::new(
        None,
        Some(crate::ports::Network {
            helper,
            user: network.user.try_clone().unwrap(),
            net: network.net.try_clone().unwrap(),
            directory: directory.clone(),
        }),
    ));
    let me = std::process::id();
    let mountns = fs::metadata(format!("/proc/{me}/ns/mnt")).unwrap().ino();
    local.identity = Some((me, mountns));
    for request in [21, 22] {
        let _forking = unix::forking();
        local
            .send(Command::Ports {
                request,
                call: Call::Listeners,
            })
            .unwrap();
    }
    let mut answered = vec![];
    let deadline = Instant::now() + Duration::from_secs(20);
    while answered.len() < 2 && Instant::now() < deadline {
        for event in std::iter::from_fn(|| local.poll()) {
            if let Event::Ports { request, result } = event {
                answered.push((request, result));
            }
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(answered.iter().map(|a| a.0).collect::<Vec<_>>(), [21, 22]);
    for (_, result) in &answered {
        let Ok(Reply::Listeners { listeners, .. }) = result else {
            panic!("not a listing: {result:?}");
        };
        let row = listeners
            .iter()
            .find(|l| l.port == port)
            .expect("the goblin's server is listed");
        assert_eq!(row.address, std::net::IpAddr::from([127, 0, 0, 1]));
    }
    drop(local);
    drop(server);
    drop(keeper);
    drop(network);
    let _ = fs::remove_dir_all(directory);
}
