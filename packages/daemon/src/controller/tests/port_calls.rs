//! `ports.*` on the host endpoint, against runtimes the test drives.
use super::*;
use goblins_runtime::ports::{Bound, Call, Endpoint, Reply};

type Received = std::sync::Arc<std::sync::Mutex<VecDeque<Command>>>;

/// A running goblin `id` whose runtime records its commands.
fn goblin(d: &mut Controller, id: &str) -> (std::sync::mpsc::SyncSender<Event>, Received) {
    live(d, id);
    let (runtime, events, received) = goblins_runtime::Fake::new();
    let a = d.sessions.get_mut(id).unwrap();
    a.runtime = Some(Box::new(runtime));
    a.record.agent_name = format!("{id}-name");
    (events, received)
}
fn take(received: &Received) -> Command {
    received
        .lock()
        .unwrap()
        .pop_front()
        .expect("the runtime was sent a command")
}
fn ports_call(received: &Received) -> (u64, Call) {
    match take(received) {
        Command::Ports { request, call } => (request, call),
        _ => panic!("expected a port call"),
    }
}
fn frame(c: &mut Connection) -> Value {
    let data = c.output.pop_front().expect("the connection has an answer");
    let body = data.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
    rpc::parse(&data[body..]).unwrap()
}
fn host(d: &mut Controller) -> Connection {
    let (mut c, _peer) = connection(Role::Host);
    c.id = d.number();
    c.initialized = true;
    c
}
fn call(d: &mut Controller, c: &mut Connection, method: &str, params: Value) {
    d.dispatch(
        c,
        rpc::Call {
            jsonrpc: "2.0".into(),
            id: Some(json!(5)),
            method: method.into(),
            params,
        },
    );
}
fn bound(spec: &str, port: u16, goblin: u16) -> Bound {
    Bound {
        spec: spec.into(),
        host_address: "127.0.0.1".parse().unwrap(),
        host_port: port,
        goblin_port: goblin,
    }
}
/// Answer an owner's call the way the daemon's loop does.
fn answer(
    d: &mut Controller,
    session: &str,
    request: u64,
    result: std::result::Result<Reply, String>,
) {
    let _ = d.port_event(session, Event::Ports { request, result });
}
/// Make a forward for goblin `id` through the whole sequence.
fn forward(
    d: &mut Controller,
    id: &str,
    received: &Received,
    spec: &str,
    port: u16,
    goblin: u16,
) -> Value {
    let mut c = host(d);
    call(
        d,
        &mut c,
        "ports.forward",
        json!({"session": id, "specs": [spec]}),
    );
    assert!(c.output.is_empty(), "the answer waits for the supervisor");
    d.connections.push(c);
    let (request, call) = ports_call(received);
    assert_eq!(
        call,
        Call::Bind {
            specs: vec![spec.into()]
        }
    );
    answer(
        d,
        id,
        request,
        Ok(Reply::Bound {
            forwards: vec![bound(spec, port, goblin)],
        }),
    );
    assert_eq!(ports_call(received), (request, Call::Listen));
    answer(d, id, request, Ok(Reply::Listening));
    assert_eq!(ports_call(received), (request, Call::Commit));
    let mut c = d.connections.pop().unwrap();
    frame(&mut c)
}

#[test]
fn a_forward_is_bound_admitted_listened_committed_and_published() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let reply = forward(&mut d, "a", &received, "0:9229", 41000, 9229);
    assert_eq!(
        reply["result"]["mappings"],
        json!([{"direction":"forward","host_address":"127.0.0.1","host_port":41000,"goblin_port":9229,"spec":"0:9229","source":"host","session":"a","agent_name":"a-name","scope":null}])
    );
    assert_eq!(d.sessions["a"].record.ports.len(), 1);
    // Listed for everyone, with no listeners when no network is named.
    let mut c = host(&mut d);
    call(&mut d, &mut c, "ports.list", json!({}));
    let list = frame(&mut c)["result"].clone();
    assert_eq!(list["mappings"].as_array().unwrap().len(), 1);
    assert_eq!(list["listeners"], Value::Null);
}

#[test]
fn a_refused_admission_aborts_the_batch_and_names_the_holder() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_a, a_received) = goblin(&mut d, "a");
    let (_b, b_received) = goblin(&mut d, "b");
    forward(&mut d, "a", &a_received, "8080:3000", 8080, 3000);
    let mut c = host(&mut d);
    call(
        &mut d,
        &mut c,
        "ports.forward",
        json!({"session": "b", "specs": ["9000", "8080:1"]}),
    );
    d.connections.push(c);
    let (request, _) = ports_call(&b_received);
    answer(
        &mut d,
        "b",
        request,
        Ok(Reply::Bound {
            forwards: vec![bound("9000", 9000, 9000), bound("8080:1", 8080, 1)],
        }),
    );
    assert!(matches!(ports_call(&b_received), (r, Call::Abort { .. }) if r == request));
    let mut c = d.connections.pop().unwrap();
    let reply = frame(&mut c);
    assert_eq!(
        reply["error"]["message"],
        "host endpoint 127.0.0.1:8080 is already forwarded by goblin a-name"
    );
    // Nothing of the batch was reserved.
    assert!(
        d.ports
            .live()
            .all(|(h, _, _)| h == &ports::Holder::Session("a".into()))
    );
    assert!(d.sessions["b"].record.ports.is_empty());
}

#[test]
fn a_listen_failure_releases_the_batch_without_a_reply_of_success() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let mut c = host(&mut d);
    call(
        &mut d,
        &mut c,
        "ports.forward",
        json!({"session": "a", "specs": ["3000"]}),
    );
    d.connections.push(c);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            forwards: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Err("cannot listen on host 127.0.0.1:3000".into()),
    );
    let mut c = d.connections.pop().unwrap();
    assert!(
        frame(&mut c)["error"]["message"]
            .as_str()
            .unwrap()
            .contains("cannot listen")
    );
    assert_eq!(d.ports.holders().len(), 0);
    assert!(received.lock().unwrap().is_empty(), "nothing is committed");
}

#[test]
fn remove_and_free_select_by_endpoint_or_spec_and_refuse_ambiguity() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    forward(&mut d, "a", &received, "0:9229", 41000, 9229);
    forward(&mut d, "a", &received, "0:9229", 41001, 9229);
    forward(&mut d, "a", &received, "3000", 3000, 3000);
    // The spec both were made with names two forwards: nothing is removed.
    let mut c = host(&mut d);
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"session": "a", "selectors": ["0:9229"]}),
    );
    let refusal = frame(&mut c)["error"]["message"]
        .as_str()
        .unwrap()
        .to_string();
    assert!(
        refusal.contains("127.0.0.1:41000") && refusal.contains("127.0.0.1:41001"),
        "{refusal}"
    );
    assert!(received.lock().unwrap().is_empty());
    // A batch with one unknown selector removes nothing.
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"session": "a", "selectors": ["3000", "4000"]}),
    );
    assert_eq!(
        frame(&mut c)["error"]["message"],
        "no port mapping matches 4000"
    );
    // By endpoint: answered once the supervisor closed it.
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"session": "a", "selectors": ["127.0.0.1:41000", "3000"]}),
    );
    assert!(c.output.is_empty());
    d.connections.push(c);
    let (request, call_) = ports_call(&received);
    let endpoint = |port| Endpoint {
        host_address: "127.0.0.1".parse().unwrap(),
        host_port: port,
    };
    assert_eq!(
        call_,
        Call::Remove {
            endpoints: vec![endpoint(41000), endpoint(3000)]
        }
    );
    answer(&mut d, "a", request, Ok(Reply::Removed));
    let mut c = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut c)["result"]["mappings"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    // free finds the holder itself.
    call(&mut d, &mut c, "ports.free", json!({"endpoint": "41001"}));
    d.connections.push(c);
    let (request, call_) = ports_call(&received);
    assert_eq!(
        call_,
        Call::Remove {
            endpoints: vec![endpoint(41001)]
        }
    );
    answer(&mut d, "a", request, Ok(Reply::Removed));
    let mut c = d.connections.pop().unwrap();
    assert_eq!(frame(&mut c)["result"]["mappings"][0]["host_port"], 41001);
    assert!(d.sessions["a"].record.ports.is_empty());
    call(&mut d, &mut c, "ports.free", json!({"endpoint": "41001"}));
    assert_eq!(
        frame(&mut c)["error"]["message"],
        "host endpoint 41001 is not held by Goblins"
    );
}

#[test]
fn a_goblin_listing_merges_listeners_and_a_stopped_goblin_answers_its_calls() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let mut c = host(&mut d);
    call(&mut d, &mut c, "ports.list", json!({"session": "a"}));
    d.connections.push(c);
    let (request, call_) = ports_call(&received);
    assert_eq!(call_, Call::Listeners);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Listeners {
            listeners: vec![
                goblins_runtime::ports::Listener {
                    address: "127.0.0.1".parse().unwrap(),
                    port: 3000,
                    inode: 7,
                    owner: Some(goblins_runtime::ports::Owner {
                        pid: 41,
                        program: "node".into(),
                    }),
                },
                goblins_runtime::ports::Listener {
                    address: "0.0.0.0".parse().unwrap(),
                    port: 5173,
                    inode: 8,
                    owner: None,
                },
            ],
            omitted: 3,
        }),
    );
    let mut c = d.connections.pop().unwrap();
    let list = frame(&mut c)["result"].clone();
    assert_eq!(
        list["listeners"],
        json!([
            {"address":"127.0.0.1","port":3000,"pid":41,"program":"node","agent_name":"a-name"},
            {"address":"0.0.0.0","port":5173,"pid":null,"program":null,"agent_name":null}
        ])
    );
    assert_eq!(list["omitted"], 3);
    // A forward waiting on a supervisor that goes is answered and released.
    call(
        &mut d,
        &mut c,
        "ports.forward",
        json!({"session": "a", "specs": ["3000"]}),
    );
    d.connections.push(c);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            forwards: vec![bound("3000", 3000, 3000)],
        }),
    );
    d.sessions.get_mut("a").unwrap().runtime = None;
    d.sync_ports();
    let mut c = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut c)["error"]["message"],
        "the goblin or scope has stopped"
    );
    assert!(d.ports.holders().is_empty());
}
