//! Direct delivery: a host message waits for the goblin's agent to take it.
use super::*;
use goblins_protocol::messages::Mutation;
use std::time::Duration;

/// A daemon with goblin `a`, whose agent has an integration, and one host
/// connection.
fn serving() -> Controller {
    let mut d = daemon();
    live(&mut d, "a");
    d.sessions
        .get_mut("a")
        .unwrap()
        .policy
        .as_mut()
        .unwrap()
        .integration = Some("test".into());
    connect(&mut d, 1, Role::Host);
    d
}
fn connect(d: &mut Controller, id: u64, role: Role) {
    let (socket, _) = UnixStream::pair().unwrap();
    let mut c = Connection::new(id, role, socket).unwrap();
    c.initialized = true;
    d.connections.push(c);
}
fn connection_of(d: &mut Controller, id: u64) -> &mut Connection {
    d.connections.iter_mut().find(|c| c.id == id).unwrap()
}
fn call(d: &mut Controller, id: u64, method: &str, params: Value) {
    let index = d.connections.iter().position(|c| c.id == id).unwrap();
    let mut c = d.connections.remove(index);
    let call = rpc::Call {
        jsonrpc: "2.0".into(),
        id: Some(json!(method)),
        method: method.into(),
        params,
    };
    d.dispatch(&mut c, call);
    d.connections.push(c);
}
fn reply(d: &mut Controller, id: u64) -> Option<Value> {
    let data = connection_of(d, id).output.pop_front()?;
    let body = data.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
    Some(rpc::parse(&data[body..]).unwrap())
}
/// Handle the messaging worker's answers, without reading the test's sockets.
fn work(d: &mut Controller) {
    let done = d.messaging.results.recv_timeout(Duration::from_secs(10));
    let done = done.unwrap();
    match done.direct {
        Some((session, command)) => d.prompt_offer((done.connection, done.id), session, command),
        None => d.reply_call(done.connection, done.id, done.result),
    }
}
fn send(d: &mut Controller, key: &str) {
    call(
        d,
        1,
        "messages.send",
        json!({"key":key,"to":"a","kind":"host","body":"/review\n now","delivery":"direct"}),
    );
    work(d);
}
/// The agent's integration asks for a prompt on a connection of its own.
fn take(d: &mut Controller, id: u64) -> Option<Value> {
    connect(d, id, Role::Sandbox("a".into()));
    call(d, id, "prompts.next", json!({}));
    reply(d, id).map(|r| {
        assert!(r["error"].is_null(), "{r}");
        r["result"]["prompt"].clone()
    })
}
fn finish(d: &mut Controller, id: u64, params: Value) -> Value {
    connect(d, id, Role::Sandbox("a".into()));
    call(d, id, "prompts.finish", params);
    reply(d, id).unwrap()
}
fn threads(d: &mut Controller) -> usize {
    call(d, 1, "threads.list", json!({}));
    work(d);
    let page = reply(d, 1).unwrap();
    page["result"]["threads"].as_array().unwrap().len()
}
fn end(d: Controller) {
    let path = d.state.clone();
    drop(d);
    fs::remove_dir_all(path).unwrap();
}

#[test]
fn a_taken_prompt_is_recorded_and_answers_the_host() {
    let mut d = serving();
    // The integration's parked call is answered as soon as a prompt comes.
    assert!(take(&mut d, 2).is_none());
    send(&mut d, "k");
    let prompt = reply(&mut d, 2).unwrap()["result"]["prompt"].clone();
    assert_eq!(prompt["body"], "/review\n now");
    assert!(reply(&mut d, 1).is_none(), "the agent has not taken it yet");
    // Handed out once, and one at a time.
    assert!(take(&mut d, 3).is_none());
    connect(&mut d, 4, Role::Host);
    call(
        &mut d,
        4,
        "messages.send",
        json!({"key":"other","to":"a","kind":"host","body":"x","delivery":"direct"}),
    );
    work(&mut d);
    assert_eq!(reply(&mut d, 4).unwrap()["error"]["code"], -32009);
    let done = json!({"id":prompt["id"]});
    assert_eq!(
        finish(&mut d, 5, done.clone())["result"],
        json!({"accepted":true})
    );
    work(&mut d);
    let sent = reply(&mut d, 1).unwrap()["result"].clone();
    assert_eq!(sent["delivery"], "direct");
    assert_eq!(sent["state"], "completed");
    assert_eq!(finish(&mut d, 6, done)["error"]["code"], -32009);
    // Repeated, it is answered and logged like any other retry.
    send(&mut d, "k");
    assert_eq!(reply(&mut d, 1).unwrap()["result"], sent);
    assert!(take(&mut d, 7).is_none());
    call(&mut d, 1, "communications.list", json!({}));
    work(&mut d);
    let events = reply(&mut d, 1).unwrap()["result"]["events"].clone();
    assert_eq!(
        events.as_array().unwrap().last().unwrap()["kind"],
        "operation.retried"
    );
    end(d);
}

#[test]
fn a_refused_or_unclaimed_prompt_leaves_no_conversation() {
    let mut d = serving();
    send(&mut d, "k");
    let prompt = take(&mut d, 2).unwrap();
    finish(
        &mut d,
        3,
        json!({"id":prompt["id"],"refused":"an approval is waiting"}),
    );
    let refused = reply(&mut d, 1).unwrap()["error"].clone();
    assert_eq!(refused["code"], -32009);
    assert_eq!(refused["message"], "an approval is waiting");
    // No integration running: withdrawn, so it cannot be submitted later.
    send(&mut d, "k2");
    d.prompts_tick(Instant::now() + Duration::from_secs(4));
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32009);
    assert!(take(&mut d, 4).is_none());
    // No integration at all: refused at once.
    let a = d.sessions.get_mut("a").unwrap();
    a.policy.as_mut().unwrap().integration = None;
    send(&mut d, "k3");
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32009);
    assert_eq!(threads(&mut d), 0);
    end(d);
}

#[test]
fn an_unconfirmed_prompt_is_reported_and_recorded_only_if_confirmed_late() {
    let mut d = serving();
    send(&mut d, "k");
    let prompt = take(&mut d, 2).unwrap();
    d.prompts_tick(Instant::now() + Duration::from_secs(8));
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32011);
    // The same operation is not submitted again.
    send(&mut d, "k");
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32011);
    assert_eq!(threads(&mut d), 0);
    finish(&mut d, 3, json!({"id":prompt["id"]}));
    assert_eq!(threads(&mut d), 1);
    assert!(reply(&mut d, 1).is_none(), "the host was answered already");
    // A check made before the first was recorded is not offered again.
    let again =
        json!({"key":"k","to":"a","kind":"host","body":"/review\n now","delivery":"direct"});
    let command = Mutation::parse("messages.send", again).unwrap();
    d.prompt_offer((1, json!("stale")), "a".into(), command);
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32011);
    assert!(take(&mut d, 5).is_none());
    // The goblin stops before its agent confirms.
    send(&mut d, "k2");
    assert!(!reply(&mut d, 5).unwrap()["result"]["prompt"].is_null());
    d.sessions.get_mut("a").unwrap().record.state = "stopped".into();
    d.prompts_tick(Instant::now());
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32011);
    // Nor does its operation reach the next goblin of that name.
    d.sessions.get_mut("a").unwrap().record.state = "running".into();
    send(&mut d, "k2");
    assert_eq!(reply(&mut d, 1).unwrap()["error"]["code"], -32011);
    assert!(take(&mut d, 6).is_none());
    end(d);
}
