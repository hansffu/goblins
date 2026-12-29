//! Keep blocking daemon calls and long polls off the ACP and viewer paths.
use crate::{Input, Sender};
use anyhow::Result;
use goblins_protocol::{
    AgentState, REQUEST_SOCKET,
    contract::{self as api, sandbox},
};
use serde_json::json;
use std::{
    os::unix::net::UnixStream,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

fn socket() -> std::path::PathBuf {
    std::env::var_os("GOBLINS_ACP_REQUEST_SOCKET")
        .map(Into::into)
        .unwrap_or_else(|| REQUEST_SOCKET.into())
}

fn connect() -> Result<UnixStream> {
    let mut s = UnixStream::connect(socket())?;
    s.set_read_timeout(Some(Duration::from_secs(3)))?;
    s.set_write_timeout(Some(Duration::from_secs(3)))?;
    api::initialize(&mut s, json!(0), api::EndpointRole::Sandbox)?;
    Ok(s)
}

fn call<M: api::Method>(params: M::Params) -> Result<M::Result> {
    Ok(api::exchange::<M>(&mut connect()?, json!(1), params)?)
}

pub fn start(tx: Sender, session: String) -> Result<mpsc::Sender<AgentState>> {
    let (states, rx) = mpsc::channel();
    // Standalone use (including adapter interoperability tests) has no daemon.
    if !socket().exists() {
        return Ok(states);
    }
    // Attach waits for session_id. A lost acknowledgement is safe to
    // replay, and must not block chat, state reports or prompt delivery.
    thread::Builder::new().spawn(move || {
        let mut delay = Duration::from_millis(100);
        while let Err(e) = call::<sandbox::SessionsSetVariables>(api::SetVariablesParams {
            variables: [("session_id".into(), session.clone())].into(),
        }) {
            eprintln!("ACP session ID report failed: {e}");
            thread::sleep(delay);
            delay = (delay * 2).min(Duration::from_secs(10));
        }
    })?;
    thread::spawn(move || {
        let mut state = AgentState::Idle;
        loop {
            match rx.recv_timeout(Duration::from_secs(10)) {
                Ok(next) => state = next,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(_) => {}
            }
            if let Err(e) = call::<sandbox::SessionsSetState>(api::SetStateParams {
                state,
                problem: None,
            }) {
                eprintln!("ACP activity report failed: {e}");
            }
        }
    });
    let prompts = tx.clone();
    thread::spawn(move || {
        loop {
            let next = connect().and_then(|mut s| {
                Ok(api::exchange_waiting::<sandbox::PromptsNext>(
                    &mut s,
                    json!(1),
                    api::EmptyParams {},
                )?)
            });
            if let Ok(api::PromptsNextResult {
                prompt: Some(prompt),
            }) = next
            {
                let (reply, answer) = mpsc::channel();
                if prompts
                    .send(Input::Direct(prompt.body, Instant::now(), reply))
                    .is_err()
                {
                    break;
                }
                let Ok(refused) = answer.recv() else { break };
                if let Err(e) = call::<sandbox::PromptsFinish>(api::PromptsFinishParams {
                    id: prompt.id,
                    refused,
                }) {
                    eprintln!("direct prompt unconfirmed: {e}");
                }
            } else {
                thread::sleep(Duration::from_secs(1))
            }
        }
    });
    thread::spawn(move || {
        loop {
            if let Ok(status) = call::<sandbox::InboxStatus>(api::MailboxStatusParams {}) {
                // Match the revision and head before attributing a reminder. Neither
                // a first line nor a mailbox body crosses into transcript storage.
                let mut evidence = json!(status);
                if status.queued > 0
                    && !status.audit_failed
                    && status.claim.is_none()
                    && let Ok(list) = call::<sandbox::InboxList>(api::MailboxStatusParams {})
                    && list.revision == status.revision
                    && let Some(item) = list.items.first()
                    && evidence["head"][0] == item.id
                    && matches!(
                        item.kind,
                        api::InboxItemKind::Message | api::InboxItemKind::Reply
                    )
                {
                    evidence["participant"] = json!(item.sender_name);
                }
                if tx.send(Input::Inbox(evidence)).is_err() {
                    break;
                }
            }
            thread::sleep(Duration::from_secs(1));
        }
    });
    Ok(states)
}
