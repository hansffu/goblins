//! Agent mailbox wire data. Sender identity comes from the authenticated endpoint.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::io::{self, Read};
use std::{
    fs::OpenOptions,
    os::unix::{fs::OpenOptionsExt, net::UnixStream},
    path::Path,
};

pub const FEATURE: &str = "agent-inbox-v1";
pub const MAX_BODY: usize = 8 * 1024;
pub const MAX_REQUEST: usize = 64 * 1024;

use crate::contract::{self, Method};
pub use crate::contract::{
    MailboxClaimParams as Claim, MailboxMessage as Message, MailboxNextParams as Next,
    MailboxOperation as Operation, MailboxRaidNotice as RaidNotice, MailboxReplyParams as Reply,
    MailboxRequeueParams as Requeue, MailboxSendParams as Send, MailboxState as State,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "method", content = "params")]
pub enum Mutation {
    #[serde(rename = "messages.send")]
    Send(Send),
    #[serde(rename = "messages.read")]
    Read(contract::MessageReadParams),
    #[serde(rename = "threads.set-status")]
    Status(contract::ThreadStatusParams),
    #[serde(rename = "inbox.next")]
    Next(Next),
    #[serde(rename = "messages.reply")]
    Reply(Reply),
    #[serde(rename = "inbox.complete")]
    Complete(Claim),
    #[serde(rename = "inbox.requeue")]
    Requeue(Requeue),
}

impl Mutation {
    pub fn parse(method: &str, params: Value) -> Result<Self, String> {
        if matches!(method, "messages.read" | "threads.set-status") && !params.is_object() {
            return Err("expected named parameters".into());
        }
        if method == "messages.send"
            && (params.get("to").is_some_and(Value::is_null)
                || params.get("question").is_some_and(|q| {
                    !q.is_object() || q.get("recommendation").is_some_and(Value::is_null)
                })
                || params
                    .as_array()
                    .is_some_and(|a| a.len() > 4 || a.iter().take(3).any(Value::is_null))
                || [
                    "kind",
                    "type",
                    "question",
                    "thread_status",
                    "subject",
                    "in_reply_to",
                    "delivery",
                ]
                .iter()
                .any(|name| params.get(name).is_some_and(Value::is_null)))
        {
            return Err("invalid positional or null message parameters".into());
        }
        let mutation: Self = serde_json::from_value(serde_json::json!({
            "method": method, "params": params,
        }))
        .map_err(|e| e.to_string())?;
        mutation.validate()?;
        Ok(mutation)
    }

    pub fn method(&self) -> &'static str {
        match self {
            Self::Read(_) => contract::host::MessagesRead::NAME,
            Self::Status(_) => contract::host::ThreadsSetStatus::NAME,
            Self::Send(_) => contract::host::MessagesSend::NAME,
            Self::Next(_) => contract::host::InboxNext::NAME,
            Self::Reply(_) => contract::host::MessagesReply::NAME,
            Self::Complete(_) => contract::host::InboxComplete::NAME,
            Self::Requeue(_) => contract::host::InboxRequeue::NAME,
        }
    }

    pub fn key(&self) -> &str {
        match self {
            Self::Send(p) => &p.key,
            Self::Read(p) => &p.key,
            Self::Status(p) => &p.key,
            Self::Next(p) => &p.key,
            Self::Reply(p) => &p.key,
            Self::Complete(p) => &p.key,
            Self::Requeue(p) => &p.key,
        }
    }

    pub fn validate(&self) -> Result<(), String> {
        if !crate::identifier(self.key()) {
            return Err("invalid operation key".into());
        }
        match self {
            Self::Send(p) => {
                if p.to
                    .as_ref()
                    .is_some_and(|to| to.is_empty() || to.len() > 512)
                    || (p.kind != Some(contract::ThreadKind::Host) && p.to.is_none())
                    || p.conversation
                        .as_ref()
                        .is_some_and(|id| !crate::identifier(id))
                {
                    return Err("invalid recipient or conversation".into());
                }
                validate_body(&p.body)?;
                if p.delivery == Some(contract::MessageDelivery::Direct)
                    && (p.kind != Some(contract::ThreadKind::Host) || p.question.is_some())
                {
                    return Err(
                        "direct delivery takes a text message of a host conversation".into(),
                    );
                }
                if p.kind != Some(contract::ThreadKind::Host) {
                    if p.type_.is_some()
                        || p.question.is_some()
                        || p.thread_status.is_some()
                        || p.subject.is_some()
                        || p.in_reply_to.is_some()
                    {
                        return Err("host conversation fields require kind host".into());
                    }
                } else {
                    let invalid_line = |s: &str| s.trim().is_empty() || s.contains(['\r', '\n']);
                    if p.body.trim().is_empty()
                        || p.subject.as_ref().is_some_and(|s| {
                            invalid_line(s) || s.len() > 256 || p.conversation.is_some()
                        })
                        || p.in_reply_to
                            .as_ref()
                            .is_some_and(|id| !crate::identifier(id) || p.conversation.is_none())
                    {
                        return Err("invalid host message, subject or parent".into());
                    }
                    if (p.type_ == Some(contract::MessageType::Question)) != p.question.is_some() {
                        return Err(
                            "question metadata requires type question and vice versa".into()
                        );
                    }
                    if let Some(q) = &p.question {
                        if invalid_line(&p.body)
                            || q.context.trim().is_empty()
                            || q.options.len() > 9
                            || q.options.iter().any(|s| invalid_line(s))
                            || p.body.len()
                                + q.context.len()
                                + q.options.iter().map(String::len).sum::<usize>()
                                + q.recommendation.as_ref().map_or(0, String::len)
                                > MAX_BODY
                        {
                            return Err("provide a single-line question, context and up to nine single-line options within 8 KiB".into());
                        }
                    }
                }
            }
            Self::Reply(p) => {
                validate_claim(&p.message, p.claim_generation)?;
                validate_body(&p.body)?;
            }
            Self::Complete(p) => validate_claim(&p.message, p.claim_generation)?,
            Self::Requeue(p) => {
                validate_claim(&p.message, p.claim_generation)?;
                if p.reason.is_empty() || p.reason.len() > 512 {
                    return Err("requeue reason must contain 1..512 UTF-8 bytes".into());
                }
            }
            Self::Status(p) if !crate::identifier(&p.conversation) => {
                return Err("invalid conversation".into());
            }
            Self::Read(p) if !crate::identifier(&p.message) => return Err("invalid message".into()),
            Self::Status(_) | Self::Read(_) | Self::Next(_) => (),
        }
        Ok(())
    }
}

fn validate_claim(message: &str, generation: u64) -> Result<(), String> {
    if !crate::identifier(message) || generation == 0 {
        return Err("invalid message ID or claim generation".into());
    }
    Ok(())
}

pub fn validate_body(body: &str) -> Result<(), String> {
    if body.len() > MAX_BODY {
        Err("message exceeds 8 KiB of UTF-8 text".into())
    } else {
        Ok(())
    }
}

/// Used for sender-local file/stdin input. Never transmit a pathname to the host.
/// Read at most one extra byte so oversized input does not allocate without bound.
pub fn read_body(reader: impl Read) -> io::Result<String> {
    let mut bytes = Vec::new();
    reader.take((MAX_BODY + 1) as u64).read_to_end(&mut bytes)?;
    if bytes.len() > MAX_BODY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "message exceeds 8 KiB",
        ));
    }
    String::from_utf8(bytes).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

pub fn load_body(message: Option<String>, file: Option<&Path>) -> io::Result<String> {
    match (message, file) {
        (Some(text), None) => {
            validate_body(&text).map_err(io::Error::other)?;
            Ok(text)
        }
        (None, Some(path)) if path == Path::new("-") => read_body(io::stdin().lock()),
        (None, Some(path)) => {
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(path)?;
            if !file.metadata()?.is_file() {
                return Err(io::Error::other(
                    "message input must be a regular file or stdin",
                ));
            }
            read_body(file)
        }
        _ => Err(io::Error::other(
            "provide exactly one of --message or --file",
        )),
    }
}

pub fn operation_key(key: Option<String>) -> io::Result<String> {
    let key = match key {
        Some(key) => key,
        None => {
            let mut bytes = [0; 16];
            std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
            bytes.iter().map(|b| format!("{b:02x}")).collect()
        }
    };
    if !crate::identifier(&key) {
        return Err(io::Error::other("invalid operation key"));
    }
    Ok(key)
}

/// Separate known daemon rejection from transport uncertainty, unlike the
/// general convenience RPC helper which combines both in an io::Error.
pub fn exchange(
    stream: &mut UnixStream,
    id: Value,
    method: &str,
    params: Value,
) -> io::Result<Result<Value, Value>> {
    use std::io::Write;
    // A direct send is answered once the agent took it or the daemon gave up.
    let wait = match params["delivery"].as_str() {
        Some("direct") => std::time::Duration::from_secs(12),
        _ => std::time::Duration::ZERO,
    };
    stream.set_write_timeout(Some(goblins_jsonrpc::TIMEOUT))?;
    stream.write_all(&goblins_jsonrpc::encode(&goblins_jsonrpc::request(
        id.clone(),
        method,
        params,
    ))?)?;
    let reply = goblins_jsonrpc::read_started(stream, Some(std::time::Instant::now() + wait))?;
    goblins_jsonrpc::validate_response(&reply, &id)?;
    Ok(match reply.get("error") {
        Some(e) => Err(e.clone()),
        None => Ok(reply["result"].clone()),
    })
}

/// `print_outcome` for a direct send, which must not invite a retry: the
/// agent may act twice.
pub fn print_direct_outcome(result: io::Result<Result<Value, Value>>, key: Option<&str>) -> i32 {
    let error = match result {
        Ok(Err(error)) if error["code"] == UNCONFIRMED => error.to_string(),
        Err(error) => error.to_string(),
        known => return print_outcome(known, key),
    };
    eprintln!(
        "goblins: outcome unknown; the agent may have received the message, so check its chat before sending it again: {error}"
    );
    2
}

pub fn print_outcome(result: io::Result<Result<Value, Value>>, key: Option<&str>) -> i32 {
    match result {
        Ok(Ok(mut value)) => {
            if let (Some(key), Some(object)) = (key, value.as_object_mut()) {
                object.insert("key".into(), key.into());
            }
            println!("{value}");
            0
        }
        Ok(Err(error)) => {
            eprintln!("goblins: {error}");
            1
        }
        Err(error) => {
            eprintln!(
                "goblins: outcome unknown; retry only with the same key and contents: {error}"
            );
            2
        }
    }
}

impl State {
    pub fn unresolved(self) -> bool {
        matches!(self, Self::Queued | Self::Claimed)
    }
}
/// Sender of daemon-authored operation and raid notices.
pub const NOTICE_SENDER: &str = "goblins";

/// The daemon's answer to a direct send whose prompt the agent may have
/// received without confirming it.
pub const UNCONFIRMED: i32 = -32011;

/// CLI send retains its original absent conversation field.
pub fn send_request(key: String, to: String, body: String) -> serde_json::Result<Value> {
    request(key, to, body, false)
}
/// A new host conversation whose message goes to the agent's own chat.
pub fn direct_request(key: String, to: String, body: String) -> serde_json::Result<Value> {
    request(key, to, body, true)
}
fn request(key: String, to: String, body: String, direct: bool) -> serde_json::Result<Value> {
    let mut params = serde_json::to_value(Send {
        key,
        to: Some(to),
        body,
        conversation: None,
        kind: direct.then_some(contract::ThreadKind::Host),
        type_: None,
        question: None,
        thread_status: None,
        subject: None,
        in_reply_to: None,
        delivery: direct.then_some(contract::MessageDelivery::Direct),
    })?;
    params.as_object_mut().unwrap().remove("conversation");
    Ok(params)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn positional_send_only_accepts_the_legacy_fields() {
        assert!(Mutation::parse("messages.send", json!(["k", "c", "hi", null])).is_ok());
        assert!(Mutation::parse("messages.send", json!(["k", "c", "hi", null, "host"])).is_err());
    }

    #[test]
    fn sender_identity_and_file_paths_are_not_wire_parameters() {
        for extra in ["sender", "file", "session", "claim_generation"] {
            let mut params = json!({"key":"k", "to":"scout", "body":"hello"});
            params[extra] = json!("host");
            assert!(Mutation::parse("messages.send", params).is_err());
        }
    }

    #[test]
    fn content_limits_count_utf8_bytes_and_allow_json_escaping() {
        let body = "\0".repeat(MAX_BODY);
        let mutation = Mutation::parse(
            "messages.send",
            json!({
                "key":"k", "to":"scout", "body":body,
            }),
        )
        .unwrap();
        let encoded = serde_json::to_vec(&mutation).unwrap();
        assert!(encoded.len() > MAX_BODY);
        assert!(encoded.len() < MAX_REQUEST);
        assert!(read_body("🐟".repeat(MAX_BODY / 4).as_bytes()).is_ok());
        assert!(read_body("🐟".repeat(MAX_BODY / 4 + 1).as_bytes()).is_err());
        assert!(read_body(&[0xff][..]).is_err());
        // A --message argument has the same bound.
        assert!(load_body(Some("x".repeat(MAX_BODY)), None).is_ok());
        assert!(load_body(Some("x".repeat(MAX_BODY + 1)), None).is_err());
        assert!(
            Mutation::parse(
                "messages.send",
                json!({"key":"k", "to":"scout", "body":"x".repeat(MAX_BODY + 1)})
            )
            .is_err()
        );
        assert_eq!(
            read_body("literal $(false)\nsecond line".as_bytes()).unwrap(),
            "literal $(false)\nsecond line"
        );
    }
}
