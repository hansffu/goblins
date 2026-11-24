//! The forwarder with a real socket keeper in a goblin's network: a network
//! the supervisor holds, as for an unscoped offline goblin.
use super::*;

fn helper() -> std::path::PathBuf {
    let path = std::env::var_os("GOBLINS_TEST_RUNTIME")
        .expect("GOBLINS_TEST_RUNTIME is unset; run host tests with `just test-rust-host`");
    let value: serde_json::Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    value["helper"].as_str().unwrap().into()
}

fn shell() -> std::path::PathBuf {
    let path = std::env::var_os("GOBLINS_TEST_RUNTIME").unwrap();
    let value: serde_json::Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    value["posix_shell"].as_str().unwrap().into()
}

/// An echo server inside the network, on `address`, from a keeper's socket.
fn serve(keeper: &mut Keeper, address: SocketAddr) -> u16 {
    let family = if address.is_ipv4() {
        Family::V4
    } else {
        Family::V6
    };
    let socket = keeper.socket(family).unwrap();
    if address.is_ipv6() {
        set_option(socket.as_raw_fd(), libc::IPPROTO_IPV6, libc::IPV6_V6ONLY, 1).unwrap();
    }
    let (storage, length) = sockaddr(address);
    unix::cvt(unsafe {
        libc::bind(
            socket.as_raw_fd(),
            (&storage as *const libc::sockaddr_storage).cast(),
            length,
        )
    })
    .unwrap();
    unix::cvt(unsafe { libc::listen(socket.as_raw_fd(), 16) }).unwrap();
    echo(TcpListener::from(socket))
}

#[test]
#[ignore = "needs user namespaces and the runtime fixture; run with `just test-rust-host`"]
fn forwards_reach_servers_on_either_loopback_inside_a_held_network() {
    let directory = unix::temp_directory().unwrap();
    let network = crate::network::Network::hold(&shell(), &directory, &Default::default()).unwrap();
    let [user, net] = network.fds();
    let mut servers = Keeper::start(&helper(), user, net).unwrap();
    let four = serve(&mut servers, (Ipv4Addr::LOCALHOST, 0).into());
    let six = serve(&mut servers, (Ipv6Addr::LOCALHOST, 0).into());
    // The network's servers are not the host's.
    TcpListener::bind((Ipv4Addr::LOCALHOST, four)).expect("free on the host");
    // A listing with no keeper running starts one of its own to read the
    // network through, and reads that network after it is gone.
    let holder = Holder::new(
        None,
        Some(Network {
            helper: helper(),
            user: network.user.try_clone().unwrap(),
            net: network.net.try_clone().unwrap(),
            directory: directory.clone(),
        }),
    );
    let tables = holder.scan_source().unwrap().tables().unwrap();
    let goblins_runtime::ports::Reply::Listeners {
        listeners: rows, ..
    } = listeners(tables, 0).unwrap()
    else {
        panic!("not a listing");
    };
    assert!(rows.iter().any(|l| l.port == four), "{rows:?}");
    assert!(rows.iter().any(|l| l.port == six), "{rows:?}");
    let keeper = Keeper::start(&helper(), user, net).unwrap();
    let pid = keeper.pid();
    let listening = std::fs::read_to_string(format!("/proc/{pid}/net/tcp")).unwrap();
    assert!(
        listening.contains(&format!(":{four:04X} 00000000:0000 0A")),
        "{listening}"
    );
    let mut forwards = Forwarder::new(Box::new(keeper), Box::new(|_, _| ())).unwrap();
    let (_, to_four) = forwards.forward(&spec(&format!("0:{four}"))).unwrap();
    let (_, to_six) = forwards.forward(&spec(&format!("0:{six}"))).unwrap();
    roundtrip(&mut client(to_four), b"four");
    roundtrip(&mut client(to_six), b"six");
    let (_, nothing) = forwards
        .forward(&spec(&format!("0:{}", free_port())))
        .unwrap();
    ended(&mut client(nothing));
    drop(forwards);
    assert!(
        !std::path::Path::new(&format!("/proc/{pid}")).exists(),
        "the socket keeper outlived its forwarder"
    );
    drop(servers);
    drop(network);
}
