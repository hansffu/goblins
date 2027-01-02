"""Generate the public viewer contracts and bindings from one field catalogue."""
import json
import re
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]

# Prefix ? on a type permits null. Suffix ? on a field permits omission.
records = {
    "Choice": "id:string label:string kind?:string",
    "Queued": "id:string text:string source?:string",
    "Form": "schema:object blocking:boolean",
    "Pending": "id:string title:string options:Choice[] block?:string form?:Form",
    "Control": "id:string label:string value:string options:Choice[] category?:string",
    "Command": "name:string description:string",
    "State": ("status:string queue:Queued[] pending:Pending[] controls:Control[] "
              "commands:Command[] usage:?object subagents:object[] error:?string "
              "embedServer?:string"),
    "Block": ("id:string kind:string revision:integer text:string truncated:boolean "
              "title?:string status?:string category?:string detail?:object "
              "type?:string path?:string source?:string"),
    "Summary": "count:?integer participants:string[] assessment:string",
    "Turn": "id:string kind:string active:boolean blocks:Block[] summary?:Summary parent?:string before?:string",
    "Page": "turns:Turn[] cursor:?string",
    "Snapshot": "seq:integer state:State turns:Turn[] cursor:?string",
    "Chunk": "id:string revision:integer offset:integer data:string next:?integer",
    "Accepted": "returned:string[]",
    "Connected": "ticket:?string",
    "Events": "seq:integer changes:Change[]",
    "Ready": "version:integer",
    "Disconnected": "reason:string",
}
methods = {
    "attach": ("version:integer limit:integer", "Snapshot"),
    "history": ("cursor:string limit:integer", "Page"),
    "activity": ("id:string cursor?:string limit?:integer", "Page"),
    "blocks": ("id:string before:string", "Turn"),
    "block": ("id:string revision?:integer offset?:integer follow?:boolean", "Chunk"),
    "collapse": ("id:string", "Accepted"),
    "submit": ("text:string", "Accepted"),
    "steer": ("text:string", "Accepted"),
    "interrupt": ("", "Accepted"),
    "stop": ("id:string", "Accepted"),
    "continue": ("", "Accepted"),
    "remove": ("id:string", "Accepted"),
    "answer": ("id:string option:string", "Accepted"),
    "respond": ("id:string action:string content?:object", "Accepted"),
    "configure": ("id:string value:string", "Accepted"),
    "connect": ("id:string origin:string", "Connected"),
}
changes = {
    "state": "state:State",
    "turn": "turn:Turn",
    "block": "turnId:string block:Block",
    "append": "turnId:string id:string revision:integer field:string offset:integer text:string",
    "invalidate": "id:string revision:integer",
    "remove": "id:string",
}
primitives = {"integer": "u64", "string": "String", "boolean": "bool", "object": "serde_json::Value"}


def fields(spec):
    for pair in spec.split():
        key, typ = pair.split(":")
        yield key.rstrip("?"), typ, key.endswith("?")


def schema(typ):
    if typ.startswith("?"):
        return {"anyOf": [schema(typ[1:]), {"type": "null"}]}
    if typ.endswith("[]"):
        return {"type": "array", "items": schema(typ[:-2])}
    if typ == "integer":
        return {"type": "integer", "minimum": 0, "maximum": 2**64 - 1}
    if typ in primitives:
        return {"type": typ}
    return {"$ref": "#/definitions/" + typ}


def record(spec):
    return {"type": "object",
            "properties": {k: schema(t) for k, t, _ in fields(spec)},
            "required": [k for k, _, optional in fields(spec) if not optional]}


def definitions():
    result = {name: record(spec) for name, spec in records.items()}
    variants = []
    for tag, spec in changes.items():
        variant = record("type:string " + spec)
        variant["properties"]["type"]["enum"] = [tag]
        variants.append(variant)
    result["Change"] = {"oneOf": variants}
    return result


def openrpc():
    def descriptor(name, typ, required=True):
        return {"name": name, "schema": schema(typ), "required": required}

    calls = []
    for name, (spec, result) in methods.items():
        calls.append({"name": name, "paramStructure": "by-name",
                      "params": [descriptor(k, t, not opt) for k, t, opt in fields(spec)],
                      "result": descriptor("result", result)})
    doc = {"openrpc": "1.3.2", "info": {"title": "Goblins ACP viewer", "version": "1.0.0"},
           "methods": calls, "x-notifications": {k: schema(k.title()) for k in ("ready", "events", "disconnected")}}
    return json.dumps(doc, indent=2).replace('"#/definitions/', '"viewer.json#/definitions/') + "\n"


def rust_type(typ):
    if typ.startswith("?"):
        return f"Option<{rust_type(typ[1:])}>"
    if typ.endswith("[]"):
        return f"Vec<{rust_type(typ[:-2])}>"
    return primitives.get(typ, typ)


def rust_fields(spec, visibility=""):
    for key, typ, optional in fields(spec):
        if optional:
            yield '#[serde(skip_serializing_if="Option::is_none")]'
            typ = "?" + typ
        name = re.sub("[A-Z]", lambda m: "_" + m[0].lower(), key)
        if visibility and name != key:
            yield f'#[serde(rename="{key}")]'
        if name == "type":
            name = "r#type"
        yield f"{visibility}{name}: {rust_type(typ)},"


def rust():
    yield "// Generated by schema/generate.py."
    yield "#![allow(dead_code)]"
    yield "use serde::{Deserialize, Serialize};"
    derive = "#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]"
    for name, spec in records.items():
        yield derive
        yield f"pub struct {name} {{"
        yield from rust_fields(spec, "pub ")
        yield "}"
    for name, tag, variants in [
        ("Change", 'tag="type"', changes),
        ("Request", 'tag="method", content="params"', {k: v[0] for k, v in methods.items()}),
    ]:
        yield derive
        yield f'#[serde({tag}, rename_all="camelCase", rename_all_fields="camelCase")]'
        yield f"pub enum {name} {{"
        for key, spec in variants.items():
            yield key.title() + " {"
            yield from rust_fields(spec)
            yield "},"
        yield "}"


def elisp():
    yield ";;; goblins-acp-generated.el --- Generated viewer readers -*- lexical-binding: t; -*-"
    yield ";; Generated by packages/acp/schema/generate.py."
    for name, spec in records.items():
        keys = " ".join(":" + k for k, _, opt in fields(spec) if not opt)
        yield f"""
(defun goblins-acp-read-{name.lower()} (value)
  "Check required {name} fields in plist VALUE and return it."
  (dolist (key '({keys}))
    (unless (plist-member value key)
      (error "Missing %s in {name}" key)))
  value)"""
    yield "\n(provide 'goblins-acp-generated)"
    yield ";;; goblins-acp-generated.el ends here"


def outputs():
    source = "\n".join(rust())
    formatted = subprocess.run(["rustfmt", "--edition", "2024"], input=source,
                               text=True, capture_output=True, check=True)
    yield HERE.parent / "src/viewer.rs", formatted.stdout
    yield ROOT / "emacs/goblins-acp-generated.el", "\n".join(elisp()) + "\n"
    yield HERE / "viewer.json", json.dumps({
        "$schema": "http://json-schema.org/draft-07/schema#", "definitions": definitions()
    }, indent=2) + "\n"
    yield HERE / "viewer.openrpc.json", openrpc()


if __name__ == "__main__":
    for path, content in outputs():
        path.write_text(content)
