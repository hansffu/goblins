//! A single owner serializes history writes, snapshot boundaries and subscriptions.
//! Only the current turn and its activity summary need to stay resident.
use crate::viewer::*;
use anyhow::{Result, ensure};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

const PREVIEW: usize = 4096;
pub fn tool_key(tool: &Value) -> String {
    format!("tool:{}:{}", tool["sessionId"], tool["toolCallId"])
}
fn preview(b: &Block) -> Block {
    let end = b
        .text
        .floor_char_boundary(if b.kind == "tool" { 256 } else { PREVIEW });
    Block {
        id: b.id.clone(),
        kind: b.kind.clone(),
        revision: b.revision,
        text: b.text[..end].to_owned(),
        truncated: end < b.text.len() || b.detail.is_some(),
        title: b.title.clone(),
        status: b.status.clone(),
        category: b.category.clone(),
        detail: None,
        r#type: b.r#type.clone(),
        path: b.path.clone(),
    }
}
fn block(id: String, kind: &str) -> Block {
    Block {
        id,
        kind: kind.into(),
        revision: 0,
        text: String::new(),
        truncated: false,
        title: None,
        status: None,
        category: None,
        detail: None,
        r#type: None,
        path: None,
    }
}
fn embed(id: String, revision: u64, title: &str) -> Block {
    Block {
        revision: revision + 1,
        text: title.into(),
        r#type: Some("html".into()),
        path: Some(format!("/embeds/{id}/")),
        ..block(id, "embed")
    }
}
fn patch(b: &mut Block, text: &str, detail: Option<Value>) {
    b.revision += 1;
    if let Some(d) = detail {
        if let Some(title) = d["title"].as_str() {
            b.title = Some(title.chars().take(256).collect())
        }
        if let Some(status) = d["status"].as_str() {
            b.status = Some(status.into())
        }
        if let Some(category) = d["kind"].as_str() {
            b.category = Some(category.chars().take(64).collect())
        }
        let meta = &d["_meta"];
        // A terminal exit can carry a cancellation notice after unrelated
        // progress metadata. Keep the output and store the notice in detail.
        let streamed = b.detail.as_ref().is_some_and(|old| {
            old["_meta"]["terminal_output"].is_object()
                || old["_meta"]["terminal_output_delta"].is_object()
        });
        let preserve_output = !b.text.is_empty()
            && (meta["terminal_exit"].is_object() || (streamed && d["rawOutput"].is_string()));
        if let Some(output) = meta["terminal_output"]["data"].as_str() {
            b.text = output.into();
        } else if b.kind == "subagent" && !d["entries"].is_array() {
            b.text.push_str(text)
        } else if !text.is_empty() && !preserve_output {
            b.text = text.into()
        }
        if let Some(delta) = meta["terminal_output_delta"]["data"].as_str() {
            b.text.push_str(delta);
        }
        if let (Some(Value::Object(old)), Some(new)) = (&mut b.detail, d.as_object()) {
            old.extend(new.clone());
        } else {
            b.detail = Some(d)
        }
    } else {
        b.text.push_str(text)
    }
}
fn turn(id: String, kind: &str, parent: Option<String>) -> Turn {
    Turn {
        id,
        kind: kind.into(),
        active: true,
        before: None,
        parent,
        blocks: vec![],
        summary: None,
    }
}

// Keep the newest contiguous suffix on the wire. The local database
// keeps the entire turn so an older page can use a stable block ID.
fn window(mut turn: Turn) -> Result<Turn> {
    let mut bytes = 0;
    for (index, block) in turn.blocks.iter().enumerate().rev() {
        bytes += serde_json::to_vec(block)?.len() + 1;
        if bytes > 256 * 1024 && index + 1 < turn.blocks.len() {
            turn.blocks.drain(..=index);
            turn.before = Some(turn.blocks[0].id.clone());
            break;
        }
    }
    Ok(turn)
}

#[derive(PartialEq, Eq)]
pub enum Patch {
    Current,
    Patched,
    Missing,
}

pub enum PagePart {
    Title,
    Html,
}

pub struct Embed {
    pub title: String,
    pub html: String,
}

/// A stored embed of the current turn whose tool call has not shown up yet.
struct Held {
    id: String,
    invocation: Option<String>,
    title: String,
}

pub struct History {
    held: Vec<Held>,
    /// Tool blocks that became embeds.
    pub replaced: Vec<String>,
    db: Connection,
    next: u64,
    current: Option<Turn>,
    activity: Option<Turn>,
    tools: HashMap<String, usize>,
    child_messages: HashMap<String, String>,
    dirty: HashSet<usize>,
    pub changes: Vec<Change>,
    pub follows: HashSet<String>,
}
impl History {
    pub fn new() -> Result<Self> {
        // Empty filename requests a private temporary database, deleted on close.
        let db = Connection::open("")?;
        db.execute_batch(
            "PRAGMA synchronous=OFF;
            CREATE TABLE turns (pos INTEGER PRIMARY KEY, id TEXT UNIQUE, parent TEXT, body TEXT);
            CREATE INDEX pages ON turns(parent,pos);
            CREATE TABLE blocks (id TEXT PRIMARY KEY, body TEXT);
            CREATE TABLE block_keys (key TEXT PRIMARY KEY, turn TEXT, block TEXT);
            CREATE TABLE embeds (id TEXT PRIMARY KEY, title TEXT, html TEXT);",
        )?;
        Ok(Self {
            held: vec![],
            replaced: vec![],
            db,
            next: 0,
            current: None,
            activity: None,
            tools: Default::default(),
            child_messages: Default::default(),
            dirty: Default::default(),
            changes: vec![],
            follows: Default::default(),
        })
    }
    pub fn id(&mut self, prefix: &str) -> String {
        self.next += 1;
        format!("{prefix}{}", self.next)
    }
    pub fn active(&self) -> bool {
        self.current.is_some()
    }
    // An update by itself never creates a turn. Patch the original cached
    // block and its page preview, even if a new turn is already running.
    pub fn patch_previous(&mut self, key: &str, text: &str, detail: &Value) -> Result<Patch> {
        if self.tools.contains_key(key) {
            return Ok(Patch::Current);
        }
        let rows = self
            .db
            .query_row(
                "SELECT t.body,b.body FROM block_keys c JOIN turns t ON t.id=c.turn
             JOIN blocks b ON b.id=c.block WHERE c.key=?",
                [key],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            )
            .optional()?;
        let Some((turn, body)) = rows else {
            return Ok(Patch::Missing);
        };
        let mut t: Turn = serde_json::from_str(&turn)?;
        let mut b: Block = serde_json::from_str(&body)?;
        if b.kind == "embed" {
            return Ok(Patch::Patched);
        }
        patch(&mut b, text, Some(detail.clone()));
        let block = preview(&b);
        let slot = t
            .blocks
            .iter_mut()
            .find(|x| x.id == b.id)
            .ok_or_else(|| anyhow::anyhow!("missing block preview"))?;
        *slot = block.clone();
        let tx = self.db.transaction()?;
        tx.execute(
            "UPDATE blocks SET body=? WHERE id=?",
            params![serde_json::to_string(&b)?, b.id],
        )?;
        tx.execute(
            "UPDATE turns SET body=? WHERE id=?",
            params![serde_json::to_string(&t)?, t.id],
        )?;
        tx.commit()?;
        if t.parent.as_ref().is_none_or(|id| self.follows.contains(id)) {
            self.changes.push(Change::Block {
                turn_id: t.id,
                block,
            });
        }
        if self.follows.contains(&b.id) {
            self.changes.push(Change::Invalidate {
                id: b.id,
                revision: b.revision,
            });
        }
        Ok(Patch::Patched)
    }
    pub fn pending_tool(&self) -> bool {
        self.current.as_ref().is_some_and(|turn| {
            turn.blocks.iter().any(|b| {
                b.kind == "tool" && !matches!(b.status.as_deref(), Some("completed" | "failed"))
            })
        })
    }
    pub fn background(&self) -> bool {
        self.current.as_ref().is_some_and(|t| t.parent.is_some())
    }
    fn visible(&self) -> bool {
        self.current
            .as_ref()
            .and_then(|t| t.parent.as_ref())
            .is_none_or(|p| self.follows.contains(p))
    }
    fn publish(&mut self, t: &Turn) -> Result<()> {
        let mut p = turn(t.id.clone(), &t.kind, t.parent.clone());
        p.active = t.active;
        p.summary = t.summary.clone();
        p.blocks = t.blocks.iter().map(preview).collect();
        self.db.execute("INSERT INTO turns(id,parent,body) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body,parent=excluded.parent",
            params![p.id,p.parent,serde_json::to_string(&p)?])?;
        if p.parent.as_ref().is_none_or(|id| self.follows.contains(id)) {
            self.changes.push(Change::Turn { turn: window(p)? })
        }
        Ok(())
    }
    pub fn begin(&mut self, human: bool) -> Result<()> {
        ensure!(!self.active(), "turn already running");
        if human {
            self.activity = None
        } else {
            let mut group = self.activity.take().unwrap_or_else(|| {
                let mut t = turn(self.id("a"), "activity", None);
                t.summary = Some(Summary {
                    participants: vec![],
                    count: None,
                    assessment: String::new(),
                });
                t
            });
            group.active = true;
            self.publish(&group)?;
            self.activity = Some(group);
        }
        let t = turn(
            self.id("t"),
            if human { "human" } else { "background" },
            self.activity.as_ref().map(|a| a.id.clone()),
        );
        self.publish(&t)?;
        self.current = Some(t);
        Ok(())
    }
    pub fn promote(&mut self) -> Result<()> {
        if let Some(mut group) = self.activity.take() {
            let mut t = self.current.take().unwrap();
            t.parent = None;
            t.kind = "human".into();
            self.publish(&t)?;
            self.current = Some(t);
            let prior: bool = self.db.query_row(
                "SELECT EXISTS(SELECT 1 FROM turns WHERE parent=?)",
                [&group.id],
                |r| r.get(0),
            )?;
            if prior {
                group.active = false;
                self.publish(&group)?
            } else {
                self.db
                    .execute("DELETE FROM turns WHERE id=?", [&group.id])?;
                self.changes.push(Change::Remove { id: group.id });
            }
        }
        Ok(())
    }
    pub fn flush(&mut self) -> Result<()> {
        if self.dirty.is_empty() {
            return Ok(());
        }
        self.transaction(Self::write_dirty)
    }
    fn write_dirty(&mut self) -> Result<()> {
        for i in self.dirty.drain() {
            let b = &self.current.as_ref().unwrap().blocks[i];
            self.db.execute(
                "INSERT OR REPLACE INTO blocks VALUES(?,?)",
                params![b.id, serde_json::to_string(b)?],
            )?;
        }
        Ok(())
    }
    pub fn participant(&mut self, name: &str) -> Result<()> {
        if let Some(mut group) = self.activity.take() {
            let s = group.summary.as_mut().unwrap();
            *s.count.get_or_insert(0) += 1;
            if !s.participants.iter().any(|n| n == name) {
                s.participants.push(name.into())
            }
            self.publish(&group)?;
            self.activity = Some(group);
        }
        Ok(())
    }
    pub fn end(&mut self, success: bool) -> Result<()> {
        self.settle()?;
        for held in std::mem::take(&mut self.held) {
            let block = embed(held.id, 0, &held.title);
            let visible = self.visible();
            let t = self.current.as_mut().unwrap();
            self.dirty.insert(t.blocks.len());
            if visible {
                self.changes.push(Change::Block {
                    turn_id: t.id.clone(),
                    block: preview(&block),
                });
            }
            t.blocks.push(block);
        }
        self.flush()?;
        if let Some(mut t) = self.current.take() {
            t.active = false;
            self.publish(&t)?;
            for (key, i) in &self.tools {
                let b = &t.blocks[*i];
                if matches!(b.kind.as_str(), "tool" | "subagent" | "embed") {
                    self.db.execute(
                        "INSERT OR REPLACE INTO block_keys VALUES(?,?,?)",
                        params![key, t.id, b.id],
                    )?;
                }
            }
            if let Some(mut group) = self.activity.take() {
                group.active = false;
                let s = group.summary.as_mut().unwrap();
                if success && let Some(b) = t.blocks.iter().rev().find(|b| b.kind == "assistant") {
                    s.assessment = preview(b).text;
                }
                self.publish(&group)?;
                self.activity = Some(group);
            }
        }
        self.tools.clear();
        self.child_messages.clear();
        Ok(())
    }
    pub fn message(&mut self, id: &str, text: &str, chunk: bool, has_content: bool) -> Result<()> {
        let previous: Option<String> = self
            .db
            .query_row("SELECT body FROM blocks WHERE id=?", [id], |r| r.get(0))
            .optional()?;
        let mut block: Block = if let Some(body) = previous {
            serde_json::from_str(&body)?
        } else {
            block(id.into(), "message")
        };
        if !has_content && block.revision > 0 {
            return Ok(());
        }
        if !chunk {
            block.text.clear();
        }
        patch(&mut block, text, None);
        self.db.execute(
            "INSERT OR REPLACE INTO blocks VALUES(?,?)",
            params![id, serde_json::to_string(&block)?],
        )?;
        if self.follows.contains(id) {
            self.changes.push(Change::Invalidate {
                id: id.into(),
                revision: block.revision,
            });
        }
        Ok(())
    }

    pub fn keyed(&self, key: &str) -> Option<&Block> {
        self.current.as_ref()?.blocks.get(*self.tools.get(key)?)
    }

    pub fn permission_block(&mut self, tool: &Value) -> Option<String> {
        self.current.as_ref()?;
        tool.get("toolCallId")?;
        let key = tool_key(tool);
        self.update("tool", "", Some(tool.clone()), Some(key.clone()));
        Some(self.current.as_ref()?.blocks[self.tools[&key]].id.clone())
    }
    pub fn child_text(
        &mut self,
        key: String,
        mut text: String,
        record: Value,
        message: Option<&str>,
    ) -> Result<()> {
        if let Some(id) = message {
            match self.child_messages.get_mut(&key) {
                Some(old) if old != id => {
                    text.insert_str(0, "\n\n");
                    id.clone_into(old);
                }
                None => {
                    self.child_messages.insert(key.clone(), id.into());
                }
                _ => {}
            }
        }
        let first = !self.tools.contains_key(&key);
        // Transfer the live session status only when opening a new answer.
        if first && record.get("status").is_some() {
            self.patch_previous(&key, "", &serde_json::json!({"status": "continued"}))?;
        }
        self.update("subagent", &text, first.then_some(record), Some(key));
        Ok(())
    }

    pub fn update(&mut self, kind: &str, text: &str, detail: Option<Value>, key: Option<String>) {
        let visible = self.visible();
        let id = self.id("b");
        let t = self.current.as_mut().unwrap();
        let index = key
            .as_ref()
            .and_then(|k| self.tools.get(k).copied())
            .or_else(|| {
                (key.is_none()
                    && detail.is_none()
                    && t.blocks
                        .last()
                        .is_some_and(|b| b.kind == kind && b.detail.is_none()))
                .then(|| t.blocks.len() - 1)
            });
        let i = index.unwrap_or_else(|| {
            let i = t.blocks.len();
            if let Some(k) = key {
                self.tools.insert(k, i);
            }
            t.blocks.push(block(id, kind));
            i
        });
        self.dirty.insert(i);
        let b = &mut t.blocks[i];
        // The publication already replaced its tool call.
        if b.kind == "embed" {
            return;
        }
        let offset = b.text.len();
        // Coalesce adjacent text in this unpublished batch. A request always
        // flushes events first, so no reader has observed this revision yet.
        if detail.is_none()
            && offset + text.len() <= PREVIEW
            && let Some(Change::Append {
                id, text: delta, ..
            }) = self.changes.last_mut()
            && *id == b.id
        {
            delta.push_str(text);
            b.text.push_str(text);
            return;
        }
        let append = detail.is_none();
        patch(b, text, detail);
        // Appends beyond the truncated preview change only the retrievable
        // detail. Publish the final revision with the completed turn.
        if !visible || (offset > PREVIEW && append) {
            if self.follows.contains(&b.id) {
                self.changes.push(Change::Invalidate {
                    id: b.id.clone(),
                    revision: b.revision,
                });
            }
            return;
        }
        if index.is_some() && append && b.text.len() <= PREVIEW {
            self.changes.push(Change::Append {
                turn_id: t.id.clone(),
                id: b.id.clone(),
                field: "text".into(),
                revision: b.revision,
                offset: offset as u64,
                text: text.into(),
            });
        } else {
            self.changes.push(Change::Block {
                turn_id: t.id.clone(),
                block: preview(b),
            });
        }
        if self.follows.contains(&b.id) {
            self.changes.push(Change::Invalidate {
                id: b.id.clone(),
                revision: b.revision,
            })
        }
    }
    /// Store the page and its history reference together. Return false if no turn is known.
    pub fn embed(&mut self, invocation: Option<&str>, embed: &Embed) -> Result<bool> {
        self.transaction(|history| {
            let id = match history.place(invocation, &embed.title)? {
                Some(id) => id,
                None if history.active() => {
                    let id = history.id("b");
                    history.held.push(Held {
                        id: id.clone(),
                        invocation: invocation.map(Into::into),
                        title: embed.title.clone(),
                    });
                    id
                }
                None => return Ok(false),
            };
            history.db.execute(
                "INSERT INTO embeds VALUES(?,?,?)",
                params![id, embed.title, embed.html],
            )?;
            history.write_dirty()?;
            Ok(true)
        })
    }
    fn transaction<T>(&mut self, f: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
        self.db.execute_batch("BEGIN")?;
        let result = f(self);
        self.db
            .execute_batch(if result.is_ok() { "COMMIT" } else { "ROLLBACK" })?;
        result
    }
    /// Place what waited for its tool call.
    pub fn settle(&mut self) -> Result<()> {
        if self.held.is_empty() {
            return Ok(());
        }
        self.transaction(|history| {
            for held in std::mem::take(&mut history.held) {
                if let Some(id) = history.place(held.invocation.as_deref(), &held.title)? {
                    history
                        .db
                        .execute("UPDATE embeds SET id=? WHERE id=?", params![id, held.id])?;
                } else {
                    history.held.push(held);
                }
            }
            history.write_dirty()
        })
    }
    /// Replace the matching tool block and return its stable ID.
    fn place(&mut self, invocation: Option<&str>, title: &str) -> Result<Option<String>> {
        let Some(invocation) = invocation else {
            return Ok(None);
        };
        // Tool keys end in the quoted call ID. Two sessions could use the
        // same one, and then neither is certain.
        let suffix = format!(":{}", Value::from(invocation));
        let mut current = self
            .tools
            .iter()
            .filter(|(k, _)| k.starts_with("tool:") && k.ends_with(&suffix))
            .map(|(_, i)| *i);
        let index = match (current.next(), current.next()) {
            (Some(i), None) => i,
            (Some(_), Some(_)) => return Ok(None),
            _ => return self.place_previous(title, &suffix),
        };
        let visible = self.visible();
        let t = self.current.as_mut().unwrap();
        let b = &mut t.blocks[index];
        if b.kind == "embed" {
            return Ok(None);
        }
        *b = embed(b.id.clone(), b.revision, title);
        let b = preview(b);
        let id = b.id.clone();
        self.dirty.insert(index);
        if visible {
            self.changes.push(Change::Block {
                turn_id: t.id.clone(),
                block: b,
            });
        }
        self.replaced.push(id.clone());
        Ok(Some(id))
    }
    fn place_previous(&mut self, title: &str, suffix: &str) -> Result<Option<String>> {
        let rows = self
            .db
            .prepare(
                "SELECT t.body,c.block FROM block_keys c JOIN turns t ON t.id=c.turn
                 WHERE substr(c.key,1,5)='tool:' AND substr(c.key,-length(?1))=?1 LIMIT 2",
            )?
            .query_map([suffix], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let [(body, tool)] = rows.as_slice() else {
            return Ok(None);
        };
        let mut t: Turn = serde_json::from_str(body)?;
        let block = t
            .blocks
            .iter_mut()
            .find(|b| b.id == *tool)
            .ok_or_else(|| anyhow::anyhow!("missing block preview"))?;
        if block.kind == "embed" {
            return Ok(None);
        }
        *block = embed(tool.clone(), block.revision, title);
        self.replaced.push(tool.clone());
        self.db.execute(
            "INSERT OR REPLACE INTO blocks VALUES(?,?)",
            params![block.id, serde_json::to_string(block)?],
        )?;
        self.publish(&t)?;
        Ok(Some(tool.clone()))
    }
    pub fn document(&self, id: &str, part: PagePart) -> Result<Option<String>> {
        let query = match part {
            PagePart::Title => "SELECT title FROM embeds WHERE id=?",
            PagePart::Html => "SELECT html FROM embeds WHERE id=?",
        };
        Ok(self.db.query_row(query, [id], |r| r.get(0)).optional()?)
    }

    pub fn page(&mut self, parent: Option<&str>, cursor: Option<&str>, limit: u64) -> Result<Page> {
        ensure!(limit <= 100, "page limit exceeded");
        if let Some(id) = parent {
            ensure!(
                id.starts_with('a')
                    && self.db.query_row(
                        "SELECT EXISTS(SELECT 1 FROM turns WHERE id=?)",
                        [id],
                        |r| r.get::<_, bool>(0)
                    )?,
                "unknown activity"
            );
        }
        if let Some(t) = self.current.take() {
            let n = self.changes.len();
            self.publish(&t)?;
            self.changes.truncate(n);
            self.current = Some(t);
        }
        let before = if let Some(id) = cursor.filter(|id| *id != "latest") {
            self.db
                .query_row(
                    "SELECT pos FROM turns WHERE id=? AND parent IS ?",
                    params![id, parent],
                    |r| r.get::<_, i64>(0),
                )
                .optional()?
                .ok_or_else(|| anyhow::anyhow!("stale cursor"))?
        } else {
            i64::MAX
        };
        let mut query = self
            .db
            .prepare("SELECT body FROM turns WHERE parent IS ? AND pos<? ORDER BY pos DESC")?;
        let mut rows = query.query(params![parent, before])?;
        let mut turns: Vec<Turn> = vec![];
        let mut bytes = 0;
        let mut count = 0;
        let mut next = None;
        while let Some(row) = rows.next()? {
            let body: String = row.get(0)?;
            let t: Turn = serde_json::from_str(&body)?;
            let slot = t.kind != "activity";
            if (slot && count >= limit && !t.active)
                || (!turns.is_empty() && bytes + body.len() > 1048576)
            {
                next = turns.last().map(|t| t.id.clone());
                // A zero-window attachment to an idle human turn still needs a way back.
                if turns.is_empty() {
                    next = Some("latest".into())
                }
                break;
            }
            bytes += body.len();
            count += u64::from(slot);
            turns.push(window(t)?);
        }
        turns.reverse();
        Ok(Page {
            turns,
            cursor: next,
        })
    }
    pub fn blocks(&self, id: &str, before: &str) -> Result<Turn> {
        let mut page = if let Some(current) = self.current.as_ref().filter(|t| t.id == id) {
            let mut page = turn(current.id.clone(), &current.kind, current.parent.clone());
            page.blocks = current.blocks.iter().map(preview).collect();
            page
        } else {
            let body: String =
                self.db
                    .query_row("SELECT body FROM turns WHERE id=?", [id], |r| r.get(0))?;
            serde_json::from_str(&body)?
        };
        let end = page
            .blocks
            .iter()
            .position(|b| b.id == before)
            .ok_or_else(|| anyhow::anyhow!("stale block cursor"))?;
        page.blocks.truncate(end);
        window(page)
    }

    pub fn chunk(&mut self, id: String, revision: Option<u64>, offset: u64) -> Result<Chunk> {
        self.flush()?;
        let body: String = self
            .db
            .query_row("SELECT body FROM blocks WHERE id=?", [&id], |r| r.get(0))?;
        let b: Block = serde_json::from_str(&body)?;
        ensure!(revision.is_none_or(|r| r == b.revision), "stale revision");
        let start = offset as usize;
        ensure!(body.is_char_boundary(start), "invalid UTF-8 offset");
        let end = body.floor_char_boundary(start + 65536);
        Ok(Chunk {
            id,
            revision: b.revision,
            offset,
            data: body[start..end].into(),
            next: (end < body.len()).then_some(end as u64),
        })
    }
}

#[test]
fn cancelled_tool_keeps_output_across_progress_updates() -> Result<()> {
    use serde_json::json;

    let mut history = History::new()?;
    history.begin(true)?;
    let mut update =
        |text, detail| history.update("tool", text, Some(detail), Some("build".into()));
    update(
        "",
        json!({"status":"in_progress", "_meta":{"terminal_info":{"terminal_id":"build"}}}),
    );
    update(
        "",
        json!({"_meta":{"terminal_output_delta":{"data":"compile error"}}}),
    );
    update("", json!({"_meta":{"claudeCode":{"progress":true}}}));
    update(
        "Cancelled",
        json!({
            "status":"failed", "content":[{"content":{"type":"text","text":"Cancelled"}}],
            "_meta":{"terminal_exit":{"exit_code":null}}
        }),
    );
    let block = history.keyed("build").unwrap();
    assert_eq!(block.text, "compile error");
    assert_eq!(block.status.as_deref(), Some("failed"));
    assert_eq!(
        block.detail.as_ref().unwrap()["content"][0]["content"]["text"],
        "Cancelled"
    );
    Ok(())
}

#[test]
fn a_page_waits_for_a_turn_without_writing_the_document() -> Result<()> {
    let mut history = History::new()?;
    let page = Embed {
        title: "Chart".into(),
        html: "<p>snapshot".into(),
    };
    let before = history.db.total_changes();
    assert!(!history.embed(Some("call"), &page)?);
    assert_eq!(history.db.total_changes(), before);

    // A publication can also arrive after its turn has ended.
    history.begin(true)?;
    let key = tool_key(&serde_json::json!({"sessionId":"s","toolCallId":"call"}));
    history.update("tool", "Chart", None, Some(key.clone()));
    let id = history.keyed(&key).unwrap().id.clone();
    history.end(true)?;
    assert!(history.embed(Some("call"), &page)?);
    assert_eq!(history.document(&id, PagePart::Html)?, Some(page.html));
    Ok(())
}
