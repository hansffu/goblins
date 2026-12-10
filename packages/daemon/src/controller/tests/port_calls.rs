//! `ports.*` on the host endpoint, against runtimes the test drives.
use super::*;
use goblins_runtime::ports::{Bound, Call, Direction, Endpoint, Key, Reply};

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
/// The next port call, past the cancellations a decision sends for work a
/// request may have started.
fn ports_call(received: &Received) -> (u64, Call) {
    loop {
        match take(received) {
            Command::Ports { request, call } => return (request, call),
            Command::Cancel(_) => (),
            _ => panic!("expected a port call"),
        }
    }
}
/// No port call is pending.
fn no_port_calls(received: &Received) -> bool {
    received
        .lock()
        .unwrap()
        .iter()
        .all(|c| !matches!(c, Command::Ports { .. }))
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
        direction: Direction::Forward,
        spec: spec.into(),
        host_address: "127.0.0.1".parse().unwrap(),
        host_port: port,
        goblin_port: goblin,
        ipv4_only: false,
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
            direction: Direction::Forward,
            specs: vec![spec.into()]
        }
    );
    answer(
        d,
        id,
        request,
        Ok(Reply::Bound {
            mappings: vec![bound(spec, port, goblin)],
        }),
    );
    assert_eq!(ports_call(received), (request, Call::Listen));
    answer(d, id, request, Ok(Reply::Listening));
    assert_eq!(ports_call(received), (request, Call::Commit));
    answer(d, id, request, Ok(Reply::Committed));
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
            mappings: vec![bound("9000", 9000, 9000), bound("8080:1", 8080, 1)],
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
            mappings: vec![bound("3000", 3000, 3000)],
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
    let endpoint = |port| {
        Key::Forward(Endpoint {
            host_address: "127.0.0.1".parse().unwrap(),
            host_port: port,
        })
    };
    assert_eq!(
        call_,
        Call::Remove {
            keys: vec![endpoint(41000), endpoint(3000)]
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
            keys: vec![endpoint(41001)]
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
            mappings: vec![bound("3000", 3000, 3000)],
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

/// Goblin `a` asks for `spec`; its connection waits for the answer.
fn ask_port(d: &mut Controller, spec: &str) -> (String, Connection) {
    let (mut c, _peer) = connection(Role::Sandbox("a".into()));
    c.id = d.number();
    c.initialized = true;
    let before = crate::messaging::now() / 1000;
    call(
        d,
        &mut c,
        "permissions.request",
        json!({"kind": "port", "package": spec, "reason": "open the dev server"}),
    );
    assert!(c.output.is_empty(), "the request waits for the human");
    let r = d.permissions.back().unwrap();
    assert_eq!((r.kind.as_str(), r.state.as_str()), ("port", "pending"));
    // Stamped when the daemon records the request.
    assert!((before..=crate::messaging::now() / 1000).contains(&r.created_at));
    assert_eq!(r.preview.as_ref().unwrap()["goblin_port"], 3000);
    (r.id.clone(), c)
}
fn decide(d: &mut Controller, id: &str, approved: bool, port: Option<&str>) -> Connection {
    let r = d.permissions.iter().find(|r| r.id == id).unwrap().clone();
    let mut c = host(d);
    call(
        d,
        &mut c,
        "permissions.decide",
        json!({"session": r.session, "request": r.id, "approval": r.approval, "approved": approved, "port": port}),
    );
    c
}
fn granted(c: &mut Connection) -> Value {
    frame(c)["result"].clone()
}

#[test]
fn an_approved_port_request_is_granted_with_the_endpoint_it_got() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    // Approved with another host port: the goblin port stays.
    let decider = decide(&mut d, &id, true, Some("9000"));
    assert!(decider.output.is_empty(), "decided only once committed");
    d.connections.push(decider);
    let (request, call_) = ports_call(&received);
    assert_eq!(
        call_,
        Call::Bind {
            direction: Direction::Forward,
            specs: vec!["9000:3000".into()]
        }
    );
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("9000:3000", 9000, 3000)],
        }),
    );
    assert_eq!(ports_call(&received), (request, Call::Listen));
    assert_eq!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "pending"
    );
    answer(&mut d, "a", request, Ok(Reply::Listening));
    assert_eq!(ports_call(&received), (request, Call::Commit));
    // Decided at the commit, answered once the owner relays.
    assert_eq!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "realizing"
    );
    assert!(d.connections.last().unwrap().output.is_empty());
    answer(&mut d, "a", request, Ok(Reply::Committed));
    let mut decider = d.connections.pop().unwrap();
    assert_eq!(
        granted(&mut decider),
        json!({"accepted": true, "request": id, "approved": true})
    );
    let mut requester = d.connections.pop().unwrap();
    assert_eq!(
        granted(&mut requester),
        json!({"request": id, "status": "ready", "message": "127.0.0.1:9000"})
    );
    let r = d.permissions.iter().find(|r| r.id == id).unwrap();
    assert_eq!(
        (r.state.as_str(), r.package.as_str()),
        ("ready", "9000:3000")
    );
    assert_eq!(
        d.sessions["a"].record.ports[0].source,
        contract::PortSource::Approved
    );
}

#[test]
fn a_taken_replacement_leaves_the_request_pending_for_another_decision() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_a, a_received) = goblin(&mut d, "a");
    let (_b, b_received) = goblin(&mut d, "b");
    forward(&mut d, "b", &b_received, "9000:1", 9000, 1);
    let (id, requester) = ask_port(&mut d, "0:3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, Some("127.0.0.1:9000"));
    d.connections.push(decider);
    let (request, call_) = ports_call(&a_received);
    assert_eq!(
        call_,
        Call::Bind {
            direction: Direction::Forward,
            specs: vec!["127.0.0.1:9000:3000".into()]
        }
    );
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("127.0.0.1:9000:3000", 9000, 3000)],
        }),
    );
    assert!(matches!(ports_call(&a_received), (r, Call::Abort { .. }) if r == request));
    let mut decider = d.connections.pop().unwrap();
    assert!(
        frame(&mut decider)["error"]["message"]
            .as_str()
            .unwrap()
            .contains("already forwarded by goblin b-name")
    );
    assert_eq!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "pending"
    );
    // A second decision with another port succeeds.
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, call_) = ports_call(&a_received);
    assert_eq!(
        call_,
        Call::Bind {
            direction: Direction::Forward,
            specs: vec!["0:3000".into()]
        }
    );
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("0:3000", 41000, 3000)],
        }),
    );
    let _ = ports_call(&a_received);
    answer(&mut d, "a", request, Ok(Reply::Listening));
    assert_eq!(ports_call(&a_received), (request, Call::Commit));
    answer(&mut d, "a", request, Ok(Reply::Committed));
    let mut decider = d.connections.pop().unwrap();
    assert_eq!(granted(&mut decider)["approved"], true);
    // A goblin port must stay as requested.
    let (other, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let mut decider = decide(&mut d, &other, true, Some("9001:3001"));
    assert_eq!(
        frame(&mut decider)["error"]["message"],
        "the goblin port stays 3000 as requested"
    );
}

#[test]
fn a_denial_cancels_an_approval_in_flight_and_its_late_reply_is_discarded() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    // A second approval is busy; a denial wins at once.
    let mut busy = decide(&mut d, &id, true, None);
    assert_eq!(
        frame(&mut busy)["error"]["message"],
        "an approval of this request is in progress"
    );
    let mut denial = decide(&mut d, &id, false, None);
    assert_eq!(granted(&mut denial)["approved"], false);
    assert!(matches!(ports_call(&received), (r, Call::Abort { .. }) if r == request));
    let mut approver = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut approver)["error"]["message"],
        "the request was denied meanwhile"
    );
    let mut requester = d.connections.pop().unwrap();
    assert_eq!(granted(&mut requester)["status"], "denied");
    // The cancelled attempt's late success is never published or committed.
    answer(&mut d, "a", request, Ok(Reply::Listening));
    assert!(no_port_calls(&received));
    assert!(d.ports.holders().is_empty());
    assert!(d.sessions["a"].record.ports.is_empty());
}

#[test]
fn a_withdrawn_request_or_a_stopped_goblin_ends_the_approval_in_flight() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    let requester_id = requester.id;
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    // The goblin's caller hangs up while the bind is outstanding.
    d.withdraw(requester_id);
    assert!(matches!(ports_call(&received), (r, Call::Abort { .. }) if r == request));
    assert_eq!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "withdrawn"
    );
    let mut decider = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut decider)["error"]["message"],
        "the request was withdrawn"
    );
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    assert!(d.ports.holders().is_empty());
    // A goblin that stops answers its approver and releases the batch.
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    d.sessions.get_mut("a").unwrap().runtime = None;
    d.sync_ports();
    let mut decider = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut decider)["error"]["message"],
        "the goblin or scope has stopped"
    );
    assert!(d.ports.holders().is_empty());
}

#[test]
fn the_sandbox_lists_its_network_and_removes_only_its_own_forwards() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (_b, b_received) = goblin(&mut d, "b");
    forward(&mut d, "a", &received, "3000", 3000, 3000);
    forward(&mut d, "b", &b_received, "4000", 4000, 4000);
    let (mut c, _peer) = connection(Role::Sandbox("a".into()));
    c.id = d.number();
    c.initialized = true;
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"selectors": ["4000"]}),
    );
    assert_eq!(
        frame(&mut c)["error"]["message"],
        "no port mapping matches 4000"
    );
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"selectors": ["3000"]}),
    );
    d.connections.push(c);
    let (request, call_) = ports_call(&received);
    assert!(matches!(call_, Call::Remove { .. }));
    answer(&mut d, "a", request, Ok(Reply::Removed));
    let mut c = d.connections.pop().unwrap();
    assert_eq!(frame(&mut c)["result"]["mappings"][0]["host_port"], 3000);
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"session": "b", "selectors": ["4000"]}),
    );
    assert_eq!(frame(&mut c)["error"]["code"], -32602);
}

#[test]
fn a_failure_after_the_commit_releases_the_forward_and_reports_it() {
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
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    answer(&mut d, "a", request, Ok(Reply::Listening));
    assert_eq!(ports_call(&received), (request, Call::Commit));
    assert!(
        d.connections.last().unwrap().output.is_empty(),
        "success waits for the relay"
    );
    answer(&mut d, "a", request, Err("the relay stopped".into()));
    let mut c = d.connections.pop().unwrap();
    assert_eq!(frame(&mut c)["error"]["message"], "the relay stopped");
    assert!(d.ports.holders().is_empty());
    assert!(d.sessions["a"].record.ports.is_empty());
}

#[test]
fn a_denial_naming_another_approval_changes_nothing() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    let mut c = host(&mut d);
    let r = d.permissions.iter().find(|r| r.id == id).unwrap().clone();
    call(
        &mut d,
        &mut c,
        "permissions.decide",
        json!({"session": r.session, "request": r.id, "approval": "stale", "approved": false}),
    );
    assert!(frame(&mut c)["error"].is_object());
    assert!(no_port_calls(&received), "the approval in flight goes on");
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    assert_eq!(ports_call(&received), (request, Call::Listen));
}

#[test]
fn a_withdrawal_earlier_in_the_same_batch_wins_over_a_listening_reply() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (events, received) = goblin(&mut d, "a");
    let (id, mut requester) = ask_port(&mut d, "3000");
    requester.relay = Some(77);
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    // The goblin's caller hangs up, then the owner reports listening.
    events
        .send(Event::SandboxClosed { connection: 77 })
        .unwrap();
    events
        .send(Event::Ports {
            request,
            result: Ok(Reply::Listening),
        })
        .unwrap();
    d.tick().unwrap();
    assert!(matches!(ports_call(&received), (r, Call::Abort { .. }) if r == request));
    assert!(no_port_calls(&received), "nothing is committed");
    assert!(d.ports.holders().is_empty());
    assert_ne!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "ready"
    );
}

#[test]
fn configured_forwards_are_published_only_once_listening_and_released_on_failure() {
    use goblins_runtime::ports::CONFIGURED;
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (events, received) = goblin(&mut d, "a");
    let staged = Reply::Staged {
        mappings: vec![bound("0:8000", 41000, 8000)],
    };
    events
        .send(Event::Ports {
            request: CONFIGURED,
            result: Ok(staged),
        })
        .unwrap();
    d.tick().unwrap();
    assert_eq!(ports_call(&received), (CONFIGURED, Call::Listen));
    assert!(
        d.sessions["a"].record.ports.is_empty(),
        "reserved, not yet published"
    );
    events
        .send(Event::Ports {
            request: CONFIGURED,
            result: Ok(Reply::Listening),
        })
        .unwrap();
    d.tick().unwrap();
    assert_eq!(ports_call(&received), (CONFIGURED, Call::Commit));
    d.sync_ports();
    assert_eq!(d.sessions["a"].record.ports.len(), 1);
    // A failure to relay, or a late launch failure, releases them.
    events
        .send(Event::Ports {
            request: CONFIGURED,
            result: Err("cannot relay".into()),
        })
        .unwrap();
    d.tick().unwrap();
    d.sync_ports();
    assert!(d.sessions["a"].record.ports.is_empty());
    assert!(d.ports.holders().is_empty());
}

#[test]
fn a_listing_reports_scan_failures_and_bounds_its_rows() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let mut c = host(&mut d);
    call(&mut d, &mut c, "ports.list", json!({"session": "a"}));
    d.connections.push(c);
    let (request, _) = ports_call(&received);
    answer(&mut d, "a", request, Err("the socket keeper exited".into()));
    let mut c = d.connections.pop().unwrap();
    assert_eq!(
        frame(&mut c)["error"]["message"],
        "cannot read the listening sockets: the socket keeper exited"
    );
    call(&mut d, &mut c, "ports.list", json!({"session": "a"}));
    d.connections.push(c);
    let (request, _) = ports_call(&received);
    let listeners = (0..600u64)
        .map(|i| goblins_runtime::ports::Listener {
            address: "127.0.0.1".parse().unwrap(),
            port: 1000 + i as u16,
            inode: i,
            owner: None,
        })
        .collect();
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Listeners {
            listeners,
            omitted: 5,
        }),
    );
    let mut c = d.connections.pop().unwrap();
    let list = frame(&mut c)["result"].clone();
    assert_eq!(list["listeners"].as_array().unwrap().len(), 512);
    assert_eq!(list["omitted"], 600 + 5 - 512);
}

/// The decisions and completions the approval of `id` queued.
fn outcomes(d: &Controller, id: &str) -> (usize, Vec<String>) {
    let events: Vec<_> = d
        .operation_outbox
        .iter()
        .filter(|e| e.request == id)
        .collect();
    let decided = events
        .iter()
        .filter(|e| matches!(e.change, crate::operation::Change::Decided { .. }))
        .count();
    let completed = events
        .iter()
        .filter_map(|e| match &e.change {
            crate::operation::Change::Completed { status, .. } => Some(status.clone()),
            _ => None,
        })
        .collect();
    (decided, completed)
}

#[test]
fn an_approval_is_decided_once_and_ends_once() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    answer(&mut d, "a", request, Ok(Reply::Listening));
    let _ = ports_call(&received);
    answer(&mut d, "a", request, Ok(Reply::Committed));
    assert_eq!(outcomes(&d, &id), (1, vec!["ready".to_string()]));
}

#[test]
fn a_stop_after_the_commit_ends_the_approval_and_a_late_success_changes_nothing() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, received) = goblin(&mut d, "a");
    let (id, requester) = ask_port(&mut d, "3000");
    d.connections.push(requester);
    let decider = decide(&mut d, &id, true, None);
    d.connections.push(decider);
    let (request, _) = ports_call(&received);
    answer(
        &mut d,
        "a",
        request,
        Ok(Reply::Bound {
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    answer(&mut d, "a", request, Ok(Reply::Listening));
    let _ = ports_call(&received);
    let _ = d.stop("a", None);
    let ended = d
        .permissions
        .iter()
        .find(|r| r.id == id)
        .unwrap()
        .state
        .clone();
    assert_eq!(ended, "cancelled");
    answer(&mut d, "a", request, Ok(Reply::Committed));
    assert_eq!(
        d.permissions.iter().find(|r| r.id == id).unwrap().state,
        "cancelled"
    );
    let (decided, completed) = outcomes(&d, &id);
    assert_eq!((decided, completed.len()), (1, 1));
    let mut decider = d.connections.pop().unwrap();
    assert!(frame(&mut decider)["error"].is_object());
    d.sync_ports();
    assert_eq!(outcomes(&d, &id).1.len(), 1, "no second completion");
}

#[test]
fn a_host_forward_answered_in_the_batch_that_stops_its_goblin_is_refused() {
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (events, received) = goblin(&mut d, "a");
    // A host connection that stays open through the daemon's loop.
    let (mut c, mut peer) = connection(Role::Host);
    c.id = d.number();
    c.initialized = true;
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
            mappings: vec![bound("3000", 3000, 3000)],
        }),
    );
    let _ = ports_call(&received);
    events
        .send(Event::Ports {
            request,
            result: Ok(Reply::Listening),
        })
        .unwrap();
    events.send(Event::Stopped { exit_code: Some(0) }).unwrap();
    d.tick().unwrap();
    let sent: Vec<_> = received.lock().unwrap().drain(..).collect();
    assert!(
        !sent.iter().any(|c| matches!(
            c,
            Command::Ports {
                call: Call::Commit,
                ..
            }
        )),
        "no commit after the stop"
    );
    let reply = rpc::read(&mut peer).unwrap();
    assert_eq!(reply["error"]["message"], "the goblin has stopped");
    assert!(d.ports.holders().is_empty());
}

#[test]
fn a_reaped_scope_process_takes_its_port_work_along_even_when_replaced_at_once() {
    use goblins_runtime::ports::CONFIGURED;
    let mut d = daemon();
    let holder = ports::Holder::Scope("work".into());
    d.ports
        .admit(
            &holder,
            "work",
            &[bound("5173", 5173, 5173)],
            goblins_runtime::ports::Source::Configuration,
            CONFIGURED,
            |_| String::new(),
        )
        .unwrap();
    d.ports.commit(&holder, CONFIGURED);
    // A replacement runs under the same name by the time the old one's end
    // is seen.
    let child = {
        let _forking = unix::forking();
        std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap()
    };
    let (control, _scope) = UnixStream::pair().unwrap();
    d.scopes.insert_fake_process("work", child, control, 1);
    d.scope_port_calls.push(("work".into(), Call::Listen));
    let mut c = host(&mut d);
    call(
        &mut d,
        &mut c,
        "ports.remove",
        json!({"scope": "work", "selectors": ["5173"]}),
    );
    assert!(c.output.is_empty());
    d.connections.push(c);
    d.scopes.fake_ended("work");
    d.scope_ports();
    assert!(d.ports.holders().is_empty());
    assert!(d.scope_port_calls.is_empty());
    let mut c = d.connections.pop().unwrap();
    assert_eq!(frame(&mut c)["error"]["message"], "scope work has stopped");
}

/// A reverse from goblin port `goblin` to host port `host`.
fn reverse(spec: &str, host: u16, goblin: u16, ipv4_only: bool) -> Bound {
    Bound {
        direction: Direction::Reverse,
        spec: spec.into(),
        host_address: "127.0.0.1".parse().unwrap(),
        host_port: host,
        goblin_port: goblin,
        ipv4_only,
    }
}

#[test]
fn a_members_reserved_configured_batch_rolls_back_without_touching_its_scope() {
    use goblins_runtime::ports::{CONFIGURED, Source};
    let scope = ports::Holder::Scope("work".into());
    let batch = || {
        vec![
            bound("18434:8003", 18434, 8003),
            reverse("26432:6433", 26432, 6433, false),
        ]
    };
    // The member's owner fails to listen, or exits, after its batch was
    // reserved.
    for ending in ["listen", "exit"] {
        let mut d = daemon();
        d.ports
            .admit(
                &scope,
                "work",
                &[reverse("18432:6432", 18432, 6432, false)],
                Source::Configuration,
                CONFIGURED,
                |_| String::new(),
            )
            .unwrap();
        d.ports.commit(&scope, CONFIGURED);
        // The scope's process runs throughout.
        let child = {
            let _forking = unix::forking();
            std::process::Command::new("sleep")
                .arg("30")
                .spawn()
                .unwrap()
        };
        let (control, _process) = UnixStream::pair().unwrap();
        d.scopes.insert_fake_process("work", child, control, 1);
        let (events, received) = goblin(&mut d, "a");
        d.sessions.get_mut("a").unwrap().member_scope = Some("work".into());
        events
            .send(Event::Ports {
                request: CONFIGURED,
                result: Ok(Reply::Staged { mappings: batch() }),
            })
            .unwrap();
        d.tick().unwrap();
        assert_eq!(ports_call(&received), (CONFIGURED, Call::Listen));
        let member = ports::Holder::Session("a".into());
        assert!(d.ports.holders().contains(&member), "{ending}: reserved");
        assert!(d.ports.of(&member).is_empty(), "{ending}: not yet live");
        if ending == "listen" {
            let failed = Err("cannot listen on goblin 127.0.0.1:6433".into());
            events
                .send(Event::Ports {
                    request: CONFIGURED,
                    result: failed,
                })
                .unwrap();
        } else {
            // The supervisor ends: its runtime is released.
            events.send(Event::Stopped { exit_code: Some(1) }).unwrap();
            drop(events);
        }
        d.tick().unwrap();
        d.tick().unwrap();
        d.sync_ports();
        assert!(!d.ports.holders().contains(&member), "{ending}: released");
        // The same endpoints and goblin port can be admitted again, and the
        // scope's mapping stays live.
        let other = ports::Holder::Session("b".into());
        d.ports
            .admit(&other, "work", &batch(), Source::Host, 9, |_| String::new())
            .unwrap();
        assert_eq!(d.ports.of(&scope).len(), 1, "{ending}");
        // The stand-in scope process ends with the test, not at the
        // daemon's shutdown deadline.
        d.scopes.abort();
        drop(d);
    }
}

#[test]
fn a_listing_marks_only_a_reverse_without_ipv6_as_ipv4_only() {
    use goblins_runtime::ports::Source;
    let _no_forks = unix::no_forks();
    let mut d = daemon();
    let (_events, _received) = goblin(&mut d, "a");
    let holder = ports::Holder::Session("a".into());
    d.ports
        .admit(
            &holder,
            "a",
            &[
                reverse("15432:5432", 15432, 5432, true),
                reverse("6379", 6379, 6379, false),
            ],
            Source::Configuration,
            0,
            |_| String::new(),
        )
        .unwrap();
    d.ports.commit(&holder, 0);
    let mut c = host(&mut d);
    call(&mut d, &mut c, "ports.list", json!({}));
    let list = frame(&mut c)["result"]["mappings"].clone();
    assert_eq!(list[0]["direction"], "reverse");
    assert_eq!(
        (&list[0]["goblin_port"], &list[0]["ipv4_only"]),
        (&json!(5432), &json!(true))
    );
    assert_eq!(list[1]["goblin_port"], 6379);
    assert!(list[1].get("ipv4_only").is_none(), "{list}");
}
