use super::*;
use std::net::IpAddr;
use std::{
    io::{Read, Write},
    net::{Shutdown, TcpListener, TcpStream},
    sync::{Arc, Mutex},
    time::Duration,
};

fn spec(text: &str) -> Spec {
    Spec::parse(text).unwrap()
}

fn forwarder() -> Forwarder {
    Forwarder::new(Box::new(Local), Box::new(|_, _| ())).unwrap()
}

/// Echo every connection until its client shuts down, then close.
fn echo(listener: TcpListener) -> u16 {
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                while let Ok(n) = stream.read(&mut buffer) {
                    if n == 0 || stream.write_all(&buffer[..n]).is_err() {
                        return;
                    }
                }
            });
        }
    });
    port
}

fn client(endpoint: SocketAddr) -> TcpStream {
    let stream = TcpStream::connect(endpoint).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream
}

fn roundtrip(stream: &mut TcpStream, payload: &[u8]) {
    stream.write_all(payload).unwrap();
    let mut answer = vec![0; payload.len()];
    stream.read_exact(&mut answer).unwrap();
    assert_eq!(answer, payload);
}

/// The connection ends: end of stream or a reset, not a timeout.
fn ended(stream: &mut TcpStream) {
    let mut byte = [0u8; 1];
    match stream.read(&mut byte) {
        Ok(0) => {}
        Ok(_) => panic!("unexpected data"),
        Err(e) => assert!(
            matches!(
                e.kind(),
                io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe
            ),
            "{e}"
        ),
    }
}

fn free_port() -> u16 {
    TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

#[test]
fn bytes_flow_both_ways_through_a_kernel_assigned_host_port() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut forwards = forwarder();
    let (_, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    assert_eq!(endpoint.ip(), IpAddr::V4(Ipv4Addr::LOCALHOST));
    assert_ne!(endpoint.port(), 0);
    let mut stream = client(endpoint);
    roundtrip(&mut stream, b"hello");
    // Larger than one buffer, both ways, then a half close.
    let payload: Vec<u8> = (0..BUFFER * 3).map(|i| (i % 251) as u8).collect();
    let mut writer = stream.try_clone().unwrap();
    let sent = payload.clone();
    let sender = thread::spawn(move || {
        writer.write_all(&sent).unwrap();
        writer.shutdown(Shutdown::Write).unwrap();
    });
    let mut received = vec![];
    stream.read_to_end(&mut received).unwrap();
    sender.join().unwrap();
    assert_eq!(received, payload);
}

#[test]
fn a_server_only_on_ipv6_loopback_is_reached() {
    let Ok(listener) = TcpListener::bind((Ipv6Addr::LOCALHOST, 0)) else {
        eprintln!("no IPv6 loopback here");
        return;
    };
    let goblin = echo(listener);
    if TcpListener::bind((Ipv4Addr::LOCALHOST, goblin)).is_err() {
        return; // Something holds the IPv4 port; the test would prove nothing.
    }
    let mut forwards = forwarder();
    let (_, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    roundtrip(&mut client(endpoint), b"six");
}

#[test]
fn with_no_server_the_accepted_connection_is_closed_at_once() {
    let mut forwards = forwarder();
    let (id, endpoint) = forwards
        .forward(&spec(&format!("0:{}", free_port())))
        .unwrap();
    ended(&mut client(endpoint));
    assert_eq!(forwards.connections(Some(id)).unwrap(), 0);
}

#[test]
fn a_server_started_after_the_forward_is_reached() {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let goblin = listener.local_addr().unwrap().port();
    drop(listener);
    let mut forwards = forwarder();
    let (_, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    ended(&mut client(endpoint));
    let Ok(listener) = TcpListener::bind((Ipv4Addr::LOCALHOST, goblin)) else {
        return; // Taken meanwhile.
    };
    echo(listener);
    roundtrip(&mut client(endpoint), b"later");
}

#[test]
fn removal_cuts_live_connections_and_frees_the_endpoint() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut forwards = forwarder();
    let (id, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    let mut stream = client(endpoint);
    roundtrip(&mut stream, b"live");
    assert_eq!(forwards.connections(Some(id)).unwrap(), 1);
    forwards.remove(id).unwrap();
    ended(&mut stream);
    assert_eq!(forwards.connections(None).unwrap(), 0);
    assert!(TcpStream::connect(endpoint).is_err());
    // SO_REUSEADDR: the endpoint can be bound again at once.
    let (_, again) = forwards
        .forward(&spec(&format!("{}:{goblin}", endpoint.port())))
        .unwrap();
    assert_eq!(again, endpoint);
    assert!(forwards.remove(id).is_err());
}

#[test]
fn a_taken_host_endpoint_fails_and_names_it() {
    let taken = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = taken.local_addr().unwrap().port();
    let error = forwarder()
        .bind(&spec(&format!("{port}:3000")))
        .unwrap_err()
        .to_string();
    assert!(
        error.contains(&format!("cannot bind host 127.0.0.1:{port}")),
        "{error}"
    );
}

#[test]
fn two_forwards_to_one_goblin_port_are_independent() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut forwards = forwarder();
    let (first, one) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    let (_, two) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    let mut kept = client(two);
    roundtrip(&mut kept, b"a");
    forwards.remove(first).unwrap();
    assert!(TcpStream::connect(one).is_err());
    roundtrip(&mut kept, b"b");
    roundtrip(&mut client(two), b"c");
}

#[test]
fn a_staged_endpoint_accepts_nothing_until_it_listens_and_discarding_frees_it() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut forwards = forwarder();
    let (a, first) = forwards.bind(&spec(&format!("0:{goblin}"))).unwrap();
    let (b, second) = forwards.bind(&spec(&format!("0:{goblin}"))).unwrap();
    assert_eq!(
        TcpStream::connect(first).unwrap_err().kind(),
        io::ErrorKind::ConnectionRefused
    );
    assert!(forwards.enable(&[a]).is_err(), "not listening yet");
    forwards.discard(&[a]);
    TcpListener::bind(first).expect("a discarded endpoint is free");
    forwards.listen(&[b]).unwrap();
    forwards.enable(&[b]).unwrap();
    roundtrip(&mut client(second), b"batch");
    assert!(forwards.listen(&[a]).is_err());
}

#[test]
fn connections_beyond_the_limit_are_closed_and_logged_once() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let logged = Arc::new(Mutex::new(vec![]));
    let log = logged.clone();
    let mut forwards = Forwarder::with_limits(
        Box::new(Local),
        Box::new(move |event, _| log.lock().unwrap().push(event.to_string())),
        1,
        10,
    )
    .unwrap();
    let (_, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    let mut first = client(endpoint);
    roundtrip(&mut first, b"1");
    ended(&mut client(endpoint));
    ended(&mut client(endpoint));
    roundtrip(&mut first, b"2");
    assert_eq!(*logged.lock().unwrap(), ["port-forward-full"]);
}

#[test]
fn dropping_the_forwarder_closes_everything() {
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut forwards = forwarder();
    let (_, endpoint) = forwards.forward(&spec(&format!("0:{goblin}"))).unwrap();
    let mut stream = client(endpoint);
    roundtrip(&mut stream, b"x");
    drop(forwards);
    ended(&mut stream);
    assert!(TcpStream::connect(endpoint).is_err());
}

// Reverses here listen in the test's own network, which stands in for the
// goblin's; the namespace tests are in `host`.

#[test]
fn a_reverse_reaches_its_host_server_again_after_it_restarts() {
    let host = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = host.local_addr().unwrap().port();
    let goblin = free_port();
    let mut mappings = forwarder();
    let (id, _) = mappings
        .reverse(&spec(&format!("{port}:{goblin}")))
        .unwrap();
    let inside: SocketAddr = (Ipv4Addr::LOCALHOST, goblin).into();
    let mut stream = client(inside);
    let (mut served, _) = host.accept().unwrap();
    stream.write_all(b"up").unwrap();
    let mut received = [0u8; 2];
    served.read_exact(&mut received).unwrap();
    assert_eq!(&received, b"up");
    // The server stops: its connection ends, and new ones are closed at once.
    drop((host, served));
    ended(&mut stream);
    ended(&mut client(inside));
    // The first connection is half closed until its client closes too.
    drop(stream);
    settle(&mappings, 0);
    assert_eq!(mappings.connections(Some(id)).unwrap(), 0);
    echo(TcpListener::bind((Ipv4Addr::LOCALHOST, port)).unwrap());
    roundtrip(&mut client(inside), b"again");
}

#[test]
fn a_reverse_fails_on_a_taken_goblin_address_and_names_it() {
    let error = forwarder().bind_reverse(&spec("0:5432")).unwrap_err();
    assert!(
        error.to_string().contains("must name its host port"),
        "{error}"
    );
    let taken = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let goblin = taken.local_addr().unwrap().port();
    let error = forwarder()
        .bind_reverse(&spec(&format!("1:{goblin}")))
        .unwrap_err()
        .to_string();
    assert!(
        error.contains(&format!("cannot bind goblin 127.0.0.1:{goblin}")),
        "{error}"
    );
    // `::1` alone taken: the reverse fails and leaves `127.0.0.1` free.
    let Ok(taken) = TcpListener::bind((Ipv6Addr::LOCALHOST, 0)) else {
        eprintln!("no IPv6 loopback here");
        return;
    };
    let goblin = taken.local_addr().unwrap().port();
    let error = forwarder()
        .bind_reverse(&spec(&format!("1:{goblin}")))
        .unwrap_err()
        .to_string();
    assert!(
        error.contains(&format!("cannot bind goblin [::1]:{goblin}")),
        "{error}"
    );
    TcpListener::bind((Ipv4Addr::LOCALHOST, goblin)).expect("127.0.0.1 is released too");
}

/// Wait until the forwarder carries `count` connections.
fn settle(mappings: &Forwarder, count: usize) {
    for _ in 0..500 {
        if mappings.connections(None).unwrap() == count {
            return;
        }
        thread::sleep(Duration::from_millis(10));
    }
    panic!("the forwarder never carried {count} connections");
}

#[test]
fn the_limits_count_forwards_and_reverses_together() {
    let server = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let logged = Arc::new(Mutex::new(vec![]));
    let log = logged.clone();
    let mut mappings = Forwarder::with_limits(
        Box::new(Local),
        Box::new(move |event, fields| {
            assert_eq!(event, "port-forward-full");
            log.lock()
                .unwrap()
                .push((fields["direction"].clone(), fields["goblin_port"].clone()));
        }),
        1,
        2,
    )
    .unwrap();
    let (_, forward) = mappings.forward(&spec(&format!("0:{server}"))).unwrap();
    let (one, two) = (free_port(), free_port());
    mappings.reverse(&spec(&format!("{server}:{one}"))).unwrap();
    mappings.reverse(&spec(&format!("{server}:{two}"))).unwrap();
    let (one, two): (SocketAddr, SocketAddr) = (
        (Ipv4Addr::LOCALHOST, one).into(),
        (Ipv4Addr::LOCALHOST, two).into(),
    );
    let mut forwarded = client(forward);
    roundtrip(&mut forwarded, b"forward");
    let mut kept = client(one);
    roundtrip(&mut kept, b"reverse");
    // The total counts the forward's connection: the second reverse, with
    // none of its own, gets none.
    ended(&mut client(two));
    ended(&mut client(forward));
    drop(forwarded);
    settle(&mappings, 1);
    // Room in the total, but the first reverse carries its one.
    ended(&mut client(one));
    roundtrip(&mut client(two), b"room");
    roundtrip(&mut kept, b"kept");
    use serde_json::json;
    assert_eq!(
        *logged.lock().unwrap(),
        [
            (json!("reverse"), json!(two.port())),
            (json!("forward"), json!(server)),
            (json!("reverse"), json!(one.port())),
        ]
    );
}

#[test]
fn proc_net_addresses_read_as_the_kernel_writes_them() {
    assert_eq!(
        proc_address("0100007F", false),
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST))
    );
    assert_eq!(
        proc_address("00000000000000000000000001000000", true),
        Some(IpAddr::V6(Ipv6Addr::LOCALHOST))
    );
    assert_eq!(proc_address("zz", false), None);
}

#[test]
fn this_process_listeners_are_listed_and_attributed_to_its_own_mount_namespace() {
    use std::os::unix::fs::MetadataExt;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    let me = std::process::id();
    let mountns = std::fs::metadata(format!("/proc/{me}/ns/mnt"))
        .unwrap()
        .ino();
    let tables = || Tables::open(me).unwrap();
    // No such process: an error, not an empty listing.
    assert!(Tables::open(u32::MAX).is_err());
    let goblins_runtime::ports::Reply::Listeners {
        listeners: rows, ..
    } = listeners(tables(), mountns).unwrap()
    else {
        panic!("not a listing");
    };
    let row = rows
        .iter()
        .find(|l| l.port == port)
        .expect("the listener is listed");
    assert_eq!(row.address, IpAddr::V4(Ipv4Addr::LOCALHOST));
    assert!(row.owner.as_ref().is_some_and(|o| !o.program.is_empty()));
    // Another mount namespace attributes nothing.
    let goblins_runtime::ports::Reply::Listeners {
        listeners: rows, ..
    } = listeners(tables(), 1).unwrap()
    else {
        panic!("not a listing");
    };
    assert!(rows.iter().all(|l| l.owner.is_none()));
}

#[test]
fn a_holder_binds_listens_commits_and_removes_in_the_daemons_order() {
    use goblins_runtime::ports::{Call, Endpoint, Key, Reply};
    let goblin = echo(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap());
    let mut holder = Holder::new(Some(forwarder()), None);
    let Some(Ok(Reply::Bound { mappings: forwards })) = holder.call(
        7,
        Call::Bind {
            direction: goblins_runtime::ports::Direction::Forward,
            specs: vec![format!("0:{goblin}")],
        },
    ) else {
        panic!("not bound");
    };
    let endpoint: SocketAddr = (forwards[0].host_address, forwards[0].host_port).into();
    assert_eq!(
        TcpStream::connect(endpoint).unwrap_err().kind(),
        io::ErrorKind::ConnectionRefused
    );
    assert_eq!(holder.call(7, Call::Listen), Some(Ok(Reply::Listening)));
    assert_eq!(holder.call(7, Call::Commit), Some(Ok(Reply::Committed)));
    let mut stream = client(endpoint);
    roundtrip(&mut stream, b"runtime");
    let remove = Call::Remove {
        keys: vec![Key::Forward(Endpoint {
            host_address: endpoint.ip(),
            host_port: endpoint.port(),
        })],
    };
    assert_eq!(holder.call(8, remove), Some(Ok(Reply::Removed)));
    ended(&mut stream);
    // An aborted batch frees its endpoints and answers nothing.
    let Some(Ok(Reply::Bound { mappings: forwards })) = holder.call(
        9,
        Call::Bind {
            direction: goblins_runtime::ports::Direction::Forward,
            specs: vec![format!("0:{goblin}"), "0:2".into()],
        },
    ) else {
        panic!("not bound");
    };
    assert_eq!(forwards.len(), 2);
    assert_eq!(holder.call(9, Call::Listen), Some(Ok(Reply::Listening)));
    assert_eq!(
        holder.call(
            9,
            Call::Abort {
                reason: "denied".into()
            }
        ),
        None
    );
    TcpListener::bind((forwards[0].host_address, forwards[0].host_port))
        .expect("an aborted forward's endpoint is free");
    // A batch with a failing bind binds nothing.
    let taken = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let taken = taken.local_addr().unwrap().port();
    let Some(Err(error)) = holder.call(
        10,
        Call::Bind {
            direction: goblins_runtime::ports::Direction::Forward,
            specs: vec![format!("0:{goblin}"), format!("{taken}:1")],
        },
    ) else {
        panic!("bound a taken endpoint");
    };
    assert!(error.contains(&format!("127.0.0.1:{taken}")), "{error}");
    assert!(holder.call(10, Call::Listen).unwrap().is_err());
}

#[test]
fn staged_listeners_close_even_while_a_copy_of_them_lives() {
    // A forked child's copy of a descriptor must not keep a listener alive,
    // however the forward goes: dropped, removed or discarded staged.
    for how in ["drop", "remove", "discard"] {
        let mut forwards = forwarder();
        let (id, endpoint) = forwards.bind(&spec("0:3000")).unwrap();
        forwards.listen(&[id]).unwrap();
        let copy = forwards.staged[&id].sockets[0].0.try_clone().unwrap();
        match how {
            "drop" => drop(forwards),
            "remove" => forwards.remove(id).unwrap(),
            _ => forwards.discard(&[id]),
        }
        TcpListener::bind(endpoint)
            .unwrap_or_else(|e| panic!("{how}: the endpoint is still held: {e}"));
        drop(copy);
    }
}

#[test]
fn a_commit_that_fails_closes_the_whole_batch() {
    use goblins_runtime::ports::{Call, Reply};
    let mut holder = Holder::new(Some(forwarder()), None);
    let Some(Ok(Reply::Bound { mappings: forwards })) = holder.call(
        5,
        Call::Bind {
            direction: goblins_runtime::ports::Direction::Forward,
            specs: vec!["0:3000".into(), "0:3001".into()],
        },
    ) else {
        panic!("not bound");
    };
    assert_eq!(holder.call(5, Call::Listen), Some(Ok(Reply::Listening)));
    // The relay is gone: nothing can be enabled.
    holder.forwarder.as_mut().unwrap().stop_relay();
    assert!(matches!(holder.call(5, Call::Commit), Some(Err(_))));
    for forward in &forwards {
        TcpListener::bind((forward.host_address, forward.host_port))
            .expect("every endpoint of the failed batch is free again");
    }
    assert!(holder.live.is_empty());
    // An abort after it has nothing left to find, and answers nothing.
    assert_eq!(
        holder.call(
            5,
            Call::Abort {
                reason: "late".into()
            }
        ),
        None
    );
}

#[test]
fn a_keeper_answering_late_is_retired_and_a_refusal_is_not() {
    let (channel, peer) = seqpacket().unwrap();
    let child = {
        let _forking = unix::forking();
        Command::new("sleep").arg("30").spawn().unwrap()
    };
    let mut keeper = Keeper {
        channel,
        child,
        answered: None,
        retired: false,
        patience: 100,
    };
    let answer = |status: u8, socket: Option<&OwnedFd>| {
        let fds: Vec<RawFd> = socket.map(AsRawFd::as_raw_fd).into_iter().collect();
        unix::ancillary::send(peer.as_raw_fd(), &[status], &fds, 1).unwrap();
    };
    let mut request = [0u8; 1];
    // A definite refusal leaves the channel in use.
    answer(libc::EAFNOSUPPORT as u8, None);
    let refused = keeper.socket(Family::V6).unwrap_err();
    assert_eq!(refused.raw_os_error(), Some(libc::EAFNOSUPPORT));
    unix::recv(peer.as_raw_fd(), &mut request).unwrap();
    let socket = Local.socket(Family::V4).unwrap();
    answer(0, Some(&socket));
    assert!(keeper.socket(Family::V4).is_ok());
    unix::recv(peer.as_raw_fd(), &mut request).unwrap();
    // No answer in time: a late one must not answer the next request.
    assert_eq!(
        keeper.socket(Family::V4).unwrap_err().kind(),
        io::ErrorKind::TimedOut
    );
    answer(0, Some(&socket));
    let error = keeper.socket(Family::V6).unwrap_err();
    assert_eq!(error.to_string(), "the socket keeper stopped answering");
}

mod host;
