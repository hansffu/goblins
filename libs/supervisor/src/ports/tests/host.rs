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

/// A socket inside the network bound to `address`, as a goblin's server
/// binds one (`SO_REUSEADDR`).
fn bind_inside(keeper: &mut Keeper, address: SocketAddr) -> io::Result<OwnedFd> {
    let socket = keeper.socket(if address.is_ipv4() {
        Family::V4
    } else {
        Family::V6
    })?;
    bind_to(&socket, address)?;
    Ok(socket)
}

/// An echo server inside the network, on `address`, from a keeper's socket.
fn serve(keeper: &mut Keeper, address: SocketAddr) -> u16 {
    let socket = bind_inside(keeper, address).unwrap();
    unix::cvt(unsafe { libc::listen(socket.as_raw_fd(), 16) }).unwrap();
    echo(TcpListener::from(socket))
}

/// A client inside the network, connected to `address`.
fn inside(keeper: &mut Keeper, address: SocketAddr) -> TcpStream {
    let socket = keeper
        .socket(if address.is_ipv4() {
            Family::V4
        } else {
            Family::V6
        })
        .unwrap();
    let (storage, length) = sockaddr(address);
    unix::cvt(unsafe {
        libc::connect(
            socket.as_raw_fd(),
            (&storage as *const libc::sockaddr_storage).cast(),
            length,
        )
    })
    .unwrap();
    let stream = TcpStream::from(socket);
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream
}

/// A forwarder with its own socket keeper in the network.
fn mappings(network: &crate::network::Network) -> Forwarder {
    let [user, net] = network.fds();
    let keeper = Keeper::start(&helper(), user, net).unwrap();
    Forwarder::new(Box::new(keeper), Box::new(|_, _| ())).unwrap()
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

#[test]
#[ignore = "needs user namespaces and the runtime fixture; run with `just test-rust-host`"]
fn reverses_reach_a_host_server_from_either_loopback_and_hold_their_port() {
    let directory = unix::temp_directory().unwrap();
    let network = crate::network::Network::hold(&shell(), &directory, &Default::default()).unwrap();
    let [user, net] = network.fds();
    let mut goblin = Keeper::start(&helper(), user, net).unwrap();
    let host = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut mappings = mappings(&network);
    // A port below 1024 too: the keeper's sockets are bound by the owner of
    // the network's user namespace.
    let (id, ipv4_only) = mappings.reverse(&spec(&format!("{host}:80"))).unwrap();
    assert!(!ipv4_only);
    let addresses: [SocketAddr; 2] = [
        (Ipv4Addr::LOCALHOST, 80).into(),
        (Ipv6Addr::LOCALHOST, 80).into(),
    ];
    // A client that tries `::1` first, as Node does for `localhost`.
    let mut six = inside(&mut goblin, addresses[1]);
    roundtrip(&mut six, b"six");
    roundtrip(&mut inside(&mut goblin, addresses[0]), b"four");
    for address in addresses {
        let taken = bind_inside(&mut goblin, address).unwrap_err();
        assert_eq!(taken.raw_os_error(), Some(libc::EADDRINUSE), "{address}");
    }
    mappings.remove(id).unwrap();
    ended(&mut six);
    for address in addresses {
        bind_inside(&mut goblin, address)
            .unwrap_or_else(|e| panic!("{address} is still held: {e}"));
    }
}

#[test]
#[ignore = "needs user namespaces and the runtime fixture; run with `just test-rust-host`"]
fn without_ipv6_loopback_a_reverse_listens_on_ipv4_alone() {
    let directory = unix::temp_directory().unwrap();
    let network = crate::network::Network::hold(&shell(), &directory, &Default::default()).unwrap();
    let [user, net] = network.fds();
    let mut disable = Command::new(shell());
    disable.args(["-c", "printf 1 > /proc/sys/net/ipv6/conf/lo/disable_ipv6"]);
    unsafe {
        disable.pre_exec(move || {
            unix::cvt(libc::setns(user, libc::CLONE_NEWUSER))?;
            unix::cvt(libc::setns(net, libc::CLONE_NEWNET))?;
            Ok(())
        });
    }
    assert!(disable.status().unwrap().success());
    let mut goblin = Keeper::start(&helper(), user, net).unwrap();
    let host = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut mappings = mappings(&network);
    let (_, ipv4_only) = mappings.reverse(&spec(&format!("{host}:5432"))).unwrap();
    assert!(ipv4_only);
    roundtrip(
        &mut inside(&mut goblin, (Ipv4Addr::LOCALHOST, 5432).into()),
        b"four",
    );
}
