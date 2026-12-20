#[path = "src/schema.rs"]
mod schema;
use serde_json::Value;
use std::{env, fs, path::PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=schema");
    let common: Value = schema::expand_common(
        serde_json::from_str(&fs::read_to_string("schema/common.json").unwrap()).unwrap(),
    );
    println!("cargo:rerun-if-changed=src/schema.rs");
    let mut settings = typify::TypeSpaceSettings::default();
    settings.with_map_type("::std::collections::BTreeMap");
    settings.with_replacement(
        "Variables",
        "std::collections::BTreeMap<String, String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "HistoryVariables",
        "std::collections::BTreeMap<String, String>",
        [].into_iter(),
    );
    settings.with_replacement("WorktreeName", "std::string::String", [].into_iter());
    settings.with_replacement(
        "EmptyParams",
        "crate::contract::EmptyParams",
        [].into_iter(),
    );
    settings.with_replacement("HostPath", "std::path::PathBuf", [].into_iter());
    settings.with_replacement(
        "HistoryStatus",
        "crate::contract::HistoryStatus",
        [].into_iter(),
    );
    for name in [
        "OperationKey",
        "LaunchConfigurationName",
        "LaunchAgentName",
        "LaunchScope",
        "LaunchManifest",
    ] {
        settings.with_replacement(name, "std::string::String", [].into_iter());
    }
    settings.with_replacement("LaunchDimension", "u16", [].into_iter());
    settings.with_replacement("ExecArguments", "std::vec::Vec<String>", [].into_iter());
    settings.with_replacement("ExecDirectory", "std::string::String", [].into_iter());
    settings.with_replacement("ExecText", "std::string::String", [].into_iter());
    settings.with_replacement(
        "ExecEnvironment",
        "std::vec::Vec<(String, String)>",
        [].into_iter(),
    );
    settings.with_replacement("ExecSignalNumber", "i32", [].into_iter());
    settings.with_replacement("TerminalName", "std::string::String", [].into_iter());
    settings.with_replacement("TerminalDimension", "u16", [].into_iter());
    for name in [
        "TerminalReadSource",
        "TerminalKey",
        "TerminalRegex",
        "TerminalSendText",
    ] {
        settings.with_replacement(name, "std::string::String", [].into_iter());
    }
    settings.with_replacement("TerminalLines", "usize", [].into_iter());
    settings.with_replacement("TerminalTimeout", "u64", [].into_iter());
    settings.with_replacement("TerminalKeys", "std::vec::Vec<String>", [].into_iter());
    settings.with_replacement("DevShellGeneration", "u32", [].into_iter());
    settings.with_replacement("FlakeAppName", "std::string::String", [].into_iter());
    settings.with_replacement("AttachVersion", "u64", [].into_iter());
    settings.with_replacement("AttachDimension", "u16", [].into_iter());
    for name in ["LaunchOptions", "HostLaunchOptions"] {
        settings.with_replacement(
            name,
            "std::collections::BTreeMap<String, String>",
            [].into_iter(),
        );
    }
    settings.with_replacement("DevShellInputName", "std::string::String", [].into_iter());
    settings.with_replacement("DevShellInputs", "std::vec::Vec<String>", [].into_iter());
    settings.with_replacement("PreviewCount", "usize", [].into_iter());
    for name in ["DevShellLocked", "DevShellIncoming"] {
        settings.with_patch(
            name,
            typify::TypeSpacePatch::default().with_derive("PartialEq"),
        );
    }
    for name in ["RaidOwnerSetOwnerWire", "RaidOwnerDestroyWire"] {
        settings.with_patch(
            name,
            typify::TypeSpacePatch::default().with_derive("PartialEq"),
        );
    }
    settings.with_patch(
        "SessionRaid",
        typify::TypeSpacePatch::default()
            .with_derive("PartialEq")
            .with_derive("Eq"),
    );
    settings.with_replacement("EditorPath", "std::string::String", [].into_iter());
    settings.with_replacement("EditorPosition", "u32", [].into_iter());
    settings.with_replacement("EditorExitCode", "i32", [].into_iter());
    settings.with_replacement("EditorDiagnostic", "std::string::String", [].into_iter());
    settings.with_replacement("EditorFiles", "std::vec::Vec<EditorFile>", [].into_iter());
    for name in ["EditorFile", "EditorOpenParams"] {
        settings.with_patch(
            name,
            typify::TypeSpacePatch::default().with_derive("PartialEq"),
        );
    }
    for name in [
        "PermissionKind",
        "PermissionPackage",
        "PermissionPackageAttribute",
        "HostCommandText",
        "HostCommandDirectory",
        "HostCommandName",
        "HostCommandEnvName",
        "PermissionGrantState",
        "LegacyGrantState",
        "PermissionHostLog",
        "PermissionReason",
    ] {
        settings.with_replacement(name, "std::string::String", [].into_iter());
    }
    settings.with_replacement(
        "HostCommandArguments",
        "std::vec::Vec<String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "HostCommandEnvironment",
        "std::vec::Vec<(String, String)>",
        [].into_iter(),
    );
    settings.with_replacement("HostCommandTimeout", "u64", [].into_iter());
    settings.with_replacement("PermissionHostCode", "i32", [].into_iter());
    settings.with_replacement(
        "PermissionRequestResult",
        "crate::contract::PermissionRequestResult",
        [].into_iter(),
    );
    settings.with_patch(
        "HostCommandParams",
        typify::TypeSpacePatch::default().with_derive("PartialEq"),
    );
    settings.with_replacement(
        "PermissionRecordKind",
        "std::string::String",
        [].into_iter(),
    );
    settings.with_replacement(
        "PermissionPreviewValue",
        "serde_json::Value",
        [].into_iter(),
    );
    settings.with_replacement("HostJob", "crate::contract::HostJob", [].into_iter());
    settings.with_replacement(
        "IgnoredResult",
        "crate::contract::IgnoredResult",
        [].into_iter(),
    );
    settings.with_replacement("RaidNameRule", "std::string::String", [].into_iter());
    settings.with_replacement(
        "RaidLegacyOptions",
        "std::collections::BTreeMap<String,String>",
        [].into_iter(),
    );
    for name in [
        "MailboxSendParams",
        "MailboxNextParams",
        "MailboxClaimParams",
        "MailboxReplyParams",
        "MailboxRequeueParams",
        "MailboxMessage",
        "MailboxOperation",
        "MailboxRaidNotice",
        "MailboxGetParams",
        "CommunicationsListParams",
        "CommunicationsEvent",
        "HistoryPruneParams",
        "StateUnsubscribeParams",
        "StateMessagingHealth",
        "SessionResizeParams",
    ] {
        settings.with_patch(
            name,
            typify::TypeSpacePatch::default()
                .with_derive("PartialEq")
                .with_derive("Eq")
                .with_rename(
                    common["x-rust-serde-records"][name]["name"]
                        .as_str()
                        .unwrap(),
                ),
        );
    }
    settings.with_replacement("InboxHead", "crate::contract::InboxHead", [].into_iter());
    settings.with_replacement(
        "MailboxStatusParams",
        "crate::contract::MailboxStatusParams",
        [].into_iter(),
    );
    settings.with_replacement("CommunicationsLimit", "usize", [].into_iter());
    for name in [
        "InheritedCwd",
        "LaunchGrant",
        "PathGrant",
        "PathGrantSource",
        "MessageQuestion",
        "MessageReadParams",
        "ThreadStatusParams",
    ] {
        settings.with_patch(
            name,
            typify::TypeSpacePatch::default()
                .with_derive("PartialEq")
                .with_derive("Eq"),
        );
    }
    for name in ["CommRaidLeaveReason", "CommRaidDissolveReason"] {
        settings.with_replacement(name, "String", [].into_iter());
    }
    for name in [
        "CommMutationMethod",
        "CommMessageRoute",
        "CommMessageAcceptedMethod",
        "CommMessageClaimedMethod",
        "CommInboxEmptyMethod",
        "CommMessageRepliedMethod",
        "CommMessageCompletedMethod",
        "CommMessageRequeuedMethod",
    ] {
        settings.with_replacement(name, "String", [].into_iter());
    }
    settings.with_replacement("CommClaimGeneration", "u64", [].into_iter());
    settings.with_replacement("CommRequeueReason", "String", [].into_iter());
    settings.with_replacement("HistoryKeep", "usize", [].into_iter());
    settings.with_replacement("HistoryRecordVersion", "u32", [].into_iter());
    settings.with_patch(
        "StateSnapshotReply",
        typify::TypeSpacePatch::default().with_rename("Snapshot"),
    );
    settings.with_replacement("SupervisorPath", "::std::path::PathBuf", [].into_iter());
    settings.with_replacement("SupervisorSequence", "u64", [].into_iter());
    settings.with_replacement(
        "SupervisorMaintenanceOutcome",
        "::std::result::Result<(), String>",
        [].into_iter(),
    );
    for name in common["x-rust-tagged-enums"].as_array().unwrap() {
        let name = name.as_str().unwrap();
        settings.with_replacement(
            name,
            format!(
                "crate::contract::{}",
                common["definitions"][name]["x-rust-name"].as_str().unwrap()
            ),
            [].into_iter(),
        );
    }
    for name in common["x-rust-explicit-records"].as_array().unwrap() {
        let name = name.as_str().unwrap();
        let schema = &common["definitions"][name];
        let rust = schema["x-rust-name"].as_str().unwrap();
        let path = match schema["x-rust-module"].as_str() {
            Some(module) => format!("crate::contract::{module}::{rust}"),
            None => format!("crate::contract::{rust}"),
        };
        settings.with_replacement(name, path, [].into_iter());
    }
    settings.with_replacement(
        "SupervisorOptionalPath",
        "Option<::std::path::PathBuf>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorPreviewOutcome",
        "Result<crate::contract::WirePreview,String>",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorDescriptorIndex", "usize", [].into_iter());
    settings.with_replacement(
        "SupervisorOptionalDescriptor",
        "Option<crate::contract::Descriptor>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorDimensions",
        "crate::contract::SupervisorDimensions",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorPayloadLimit", "Option<u64>", [].into_iter());
    settings.with_replacement(
        "SupervisorSourceSlot",
        "crate::contract::WireSource",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorHandoffSlot",
        "Option<crate::contract::WireHandoff>",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorLeaseCount", "usize", [].into_iter());
    settings.with_replacement(
        "SupervisorSourceRead",
        "::serde_json::Value",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorHandoffRead",
        "Option<::serde_json::Value>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorHandoffOutcome",
        "::std::result::Result<crate::contract::WireHandoff, String>",
        [].into_iter(),
    );
    for name in common["x-rust-external-enums"]
        .as_array()
        .unwrap()
        .iter()
        .chain(common["x-rust-wire-enums"].as_array().unwrap())
    {
        let name = name.as_str().unwrap();
        let schema = &common["definitions"][name];
        let rust = schema["x-rust-name"].as_str().unwrap();
        let path = match schema["x-rust-module"].as_str() {
            Some(module) => format!("crate::contract::{module}::{rust}"),
            None => format!("crate::contract::{rust}"),
        };
        settings.with_replacement(name, path, [].into_iter());
    }
    settings.with_replacement("ScopeApi", "u32", [].into_iter());
    settings.with_replacement("SupervisorDimension", "u16", [].into_iter());
    settings.with_replacement("SupervisorOptionalString", "Option<String>", [].into_iter());
    settings.with_replacement("SupervisorTerminalResult", "String", [].into_iter());
    settings.with_replacement("SupervisorI32", "i32", [].into_iter());
    settings.with_replacement("SupervisorOptionalI32", "Option<i32>", [].into_iter());
    settings.with_replacement(
        "SupervisorOptionalArguments",
        "Option<Vec<String>>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorOptionalDirectory",
        "Option<String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorEnvironment",
        "Vec<(String, String)>",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorGeneration", "u32", [].into_iter());
    for name in [
        "SupervisorRefreshResult",
        "SupervisorCallResult",
        "SupervisorDevShellSummaryText",
    ] {
        settings.with_replacement(name, "String", [].into_iter());
    }
    settings.with_replacement("SupervisorArguments", "Vec<String>", [].into_iter());
    settings.with_replacement("SupervisorOptionalSequence", "Option<u64>", [].into_iter());
    settings.with_replacement(
        "SupervisorHostPreparedOutcome",
        "Result<::std::path::PathBuf,String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorHostFinishedOutcome",
        "Result<crate::contract::HostOutcome,String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorScopeMembershipOutcome",
        "Result<crate::contract::Descriptor,String>",
        [].into_iter(),
    );
    settings.with_replacement(
        "SupervisorStartedSupport",
        "crate::contract::SupervisorStartedSupport",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorStartedPid", "u32", [].into_iter());
    settings.with_replacement(
        "SupervisorStartedPackages",
        "Vec<(String,::std::path::PathBuf)>",
        [].into_iter(),
    );
    settings.with_replacement("SupervisorStartedDevShellText", "String", [].into_iter());
    for name in [
        "SupervisorOpaqueJson",
        "SupervisorRelayCallText",
        "SupervisorPortsCall",
        "SupervisorPortsResult",
    ] {
        settings.with_replacement(name, "String", [].into_iter());
    }
    let mut types = typify::TypeSpace::new(&settings);
    // Typify 0.7 cannot process if/then/else. Keep the canonical producer
    // schema precise; Edit::outcome enforces this named dependency while
    // the generated DTO describes its common fields (see exceptions.json).
    let mut generation_schema = common.clone();
    let editor_result = generation_schema["definitions"]["EditorOpenResult"]
        .as_object_mut()
        .unwrap();
    for keyword in ["if", "then", "else"] {
        assert!(editor_result.remove(keyword).is_some());
    }
    // Public record kind/preview dependencies follow the existing producer
    // branches. Keep the canonical schema; Typify cannot compile conditionals.
    assert!(
        generation_schema["definitions"]["PermissionRecord"]
            .as_object_mut()
            .unwrap()
            .remove("allOf")
            .is_some()
    );
    for name in ["MailboxNextResult", "MailboxCompleteResult"] {
        assert_eq!(
            generation_schema["definitions"][name]["x-generator-omit"],
            serde_json::json!(["allOf"])
        );
        assert!(
            generation_schema["definitions"][name]
                .as_object_mut()
                .unwrap()
                .remove("allOf")
                .is_some()
        );
    }
    for name in [
        "CommunicationsEvent",
        "CommRaidNoticeData",
        "CommOperationCompletedData",
        "CommMessageAcceptedChange",
        "CommMessageRepliedChange",
        "HistoryListResult",
    ] {
        assert_eq!(
            generation_schema["definitions"][name]["x-generator-omit"],
            serde_json::json!(["allOf"])
        );
        assert!(
            generation_schema["definitions"][name]
                .as_object_mut()
                .unwrap()
                .remove("allOf")
                .is_some()
        );
    }
    types
        .add_root_schema(serde_json::from_value(generation_schema).unwrap())
        .unwrap();
    // Keep schema-declared Serde details in generated fields, including direct
    // sequence readers used by the mailbox's existing public Rust records.
    let mut generated: syn::File = syn::parse2(types.to_stream()).unwrap();
    for (name, record) in common["x-rust-serde-records"].as_object().unwrap() {
        let legacy_name = record["name"].as_str().unwrap();
        let item = generated
            .items
            .iter_mut()
            .find_map(|item| match item {
                syn::Item::Struct(item) if item.ident == legacy_name => Some(item),
                _ => None,
            })
            .unwrap_or_else(|| panic!("missing generated Serde record {name}"));
        let fields = match &mut item.fields {
            syn::Fields::Named(fields) => fields,
            _ => panic!("record must have named fields"),
        };
        let mut by_name: std::collections::BTreeMap<_, _> = std::mem::take(&mut fields.named)
            .into_iter()
            .map(|f| (f.ident.as_ref().unwrap().to_string(), f))
            .collect();
        for key in record["order"].as_array().unwrap() {
            let key = key.as_str().unwrap();
            let mut field = by_name
                .remove(if key == "type" { "type_" } else { key })
                .unwrap_or_else(|| panic!("unknown Serde field {name}.{key}"));
            if record["required-nullable"]
                .as_array()
                .is_some_and(|keys| keys.iter().any(|v| v == key))
            {
                for attr in &mut field.attrs {
                    if attr.path().is_ident("serde") {
                        let entries=attr.parse_args_with(syn::punctuated::Punctuated::<syn::Meta,syn::Token![,]>::parse_terminated).unwrap();
                        let entries: syn::punctuated::Punctuated<syn::Meta, syn::Token![,]> =
                            entries
                                .into_iter()
                                .filter(|m| {
                                    !m.path().is_ident("default")
                                        && !m.path().is_ident("skip_serializing_if")
                                })
                                .collect();
                        *attr = syn::parse_quote!(#[serde(#entries)]);
                    }
                }
            }
            if record["emit-defaults"]
                .as_array()
                .is_some_and(|keys| keys.iter().any(|v| v == key))
            {
                for attr in &mut field.attrs {
                    if attr.path().is_ident("serde") {
                        let entries=attr.parse_args_with(syn::punctuated::Punctuated::<syn::Meta,syn::Token![,]>::parse_terminated).unwrap();
                        let entries: syn::punctuated::Punctuated<syn::Meta, syn::Token![,]> =
                            entries
                                .into_iter()
                                .filter(|m| !m.path().is_ident("skip_serializing_if"))
                                .collect();
                        *attr = syn::parse_quote!(#[serde(#entries)]);
                    }
                }
            }
            for alias in record["aliases"][key].as_array().into_iter().flatten() {
                let alias = alias.as_str().unwrap();
                field
                    .attrs
                    .push(syn::parse_quote!(#[serde(alias = #alias)]));
            }
            if let Some(path) = record["deserialize-with"].get(key).and_then(Value::as_str) {
                field
                    .attrs
                    .push(syn::parse_quote!(#[serde(deserialize_with = #path)]));
            }
            fields.named.push(field);
        }
        assert!(
            by_name.is_empty(),
            "Serde order must contain every generated field of {name}"
        );
    }
    let mut output = quote::quote!(#generated).to_string();
    let support_type = common["definitions"]["SupervisorStartedSupport"]["x-rust-type"]
        .as_str()
        .unwrap();
    output.push_str(&format!(
        "pub type SupervisorStartedSupport = {support_type};\n"
    ));
    // A canonical explicit record preserves externally visible Rust field names
    // when the wire property (such as $fd) is not that Rust identifier.
    let mut metadata_modules: std::collections::BTreeMap<String, String> =
        std::collections::BTreeMap::new();
    for name in common["x-rust-explicit-records"].as_array().unwrap() {
        let name = name.as_str().unwrap();
        let schema = &common["definitions"][name];
        let rust = schema["x-rust-name"].as_str().unwrap();
        let derives = schema["x-rust-derives"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| match v.as_str().unwrap() {
                "Serialize" => "::serde::Serialize",
                "Deserialize" => "::serde::Deserialize",
                other => other,
            })
            .collect::<Vec<_>>()
            .join(",");
        let closed = if schema["additionalProperties"] == false {
            "#[serde(deny_unknown_fields)]"
        } else {
            ""
        };
        let mut record_output = String::new();
        if let Some(description) = schema["description"].as_str() {
            record_output.push_str(&format!("#[doc = {description:?}]"));
        }
        record_output.push_str(&format!(
            "#[derive({derives})] {closed} pub struct {rust} {{"
        ));
        for field in schema["x-rust-field-order"].as_array().unwrap() {
            let wire = field.as_str().unwrap();
            let property = &schema["properties"][wire];
            let field = property["x-rust-field-name"].as_str().unwrap();
            let ty = property["x-rust-type"].as_str().unwrap();
            if property["x-rust-default"] == true {
                record_output.push_str("#[serde(default)]");
            } else if let Some(path) = property["x-rust-default"].as_str() {
                record_output.push_str(&format!("#[serde(default={path:?})]"));
            }
            if let Some(path) = property["x-rust-skip-serializing-if"].as_str() {
                record_output.push_str(&format!("#[serde(skip_serializing_if={path:?})]"));
            }
            record_output.push_str(&format!("#[serde(rename={wire:?})] pub {field}: {ty},"));
        }
        record_output.push_str("}\n");
        if let Some(module) = schema["x-rust-module"].as_str() {
            metadata_modules
                .entry(module.to_owned())
                .or_default()
                .push_str(&record_output);
            output.push_str(&format!("pub type {name} = {module}::{rust};\n"));
        } else {
            output.push_str(&record_output);
            if name != rust {
                output.push_str(&format!("pub type {name} = {rust};\n"));
            }
        }
    }
    // Default external-tag Serde enums retain their original public variants
    // and payload permissiveness; canonical branch metadata supplies fields.
    for name in common["x-rust-external-enums"]
        .as_array()
        .unwrap()
        .iter()
        .chain(common["x-rust-wire-enums"].as_array().unwrap())
    {
        let name = name.as_str().unwrap();
        let schema = &common["definitions"][name];
        let rust = schema["x-rust-name"].as_str().unwrap();
        let derives = schema["x-rust-derives"]
            .as_array()
            .unwrap()
            .iter()
            .map(|d| match d.as_str().unwrap() {
                "Serialize" => "::serde::Serialize",
                "Deserialize" => "::serde::Deserialize",
                other => other,
            })
            .collect::<Vec<_>>()
            .join(",");
        let mut enum_output = String::new();
        if let Some(description) = schema["description"].as_str() {
            enum_output.push_str(&format!("#[doc = {description:?}]"));
        }
        enum_output.push_str(&format!("#[derive({derives})] "));
        if let Some(rename_all) = schema["x-rust-rename-all"].as_str() {
            enum_output.push_str(&format!("#[serde(rename_all={rename_all:?})] "));
        }
        if let Some(tag) = schema["x-rust-tag"].as_str() {
            if let Some(content) = schema["x-rust-content"].as_str() {
                enum_output.push_str(&format!(
                    "#[serde(tag={tag:?},content={content:?},deny_unknown_fields)] "
                ));
            } else {
                enum_output.push_str(&format!("#[serde(tag={tag:?},deny_unknown_fields)] "));
            }
        }
        enum_output.push_str(&format!("pub enum {rust} {{"));
        for variant in schema["x-rust-variants"].as_array().unwrap() {
            let name = variant["name"].as_str().unwrap();
            if let Some(description) = variant["description"].as_str() {
                enum_output.push_str(&format!("#[doc = {description:?}]"));
            }
            match variant["kind"].as_str().unwrap() {
                "unit" => enum_output.push_str(&format!("{name},")),
                "newtype" => {
                    let ty = variant["x-rust-type"].as_str().unwrap();
                    enum_output.push_str(&format!("{name}({ty}),"));
                }
                "struct" => {
                    let payload = common
                        .pointer(
                            variant["schema-ref"]
                                .as_str()
                                .unwrap()
                                .strip_prefix('#')
                                .unwrap(),
                        )
                        .unwrap();
                    enum_output.push_str(&format!("{name} {{"));
                    for field in payload["x-rust-field-order"].as_array().unwrap() {
                        let field = field.as_str().unwrap();
                        let ty = payload["properties"][field]["x-rust-type"]
                            .as_str()
                            .unwrap();
                        if let Some(description) =
                            payload["properties"][field]["description"].as_str()
                        {
                            enum_output.push_str(&format!("#[doc = {description:?}]"));
                        }
                        if payload["properties"][field]["x-rust-default"] == true {
                            enum_output.push_str("#[serde(default)]");
                        }
                        enum_output.push_str(&format!("{field}: {ty},"));
                    }
                    enum_output.push_str("},");
                }
                _ => panic!("unsupported external wire variant"),
            }
        }
        enum_output.push_str("}\n");
        if let Some(module) = schema["x-rust-module"].as_str() {
            metadata_modules
                .entry(module.to_owned())
                .or_default()
                .push_str(&enum_output);
            output.push_str(&format!("pub type {name} = {module}::{rust};\n"));
        } else {
            output.push_str(&enum_output);
            output.push_str(&format!("pub type {name} = {rust};\n"));
        }
    }
    for (module, content) in metadata_modules {
        output.push_str(&format!("pub mod {module} {{ {content} }}\n"));
    }
    // Generate the original internally tagged enum directly from its canonical
    // branches. This preserves Serde variant names, optional-null emission and
    // diagnostics while Typify references the generated type as a replacement.
    for name in common["x-rust-tagged-enums"].as_array().unwrap() {
        let name = name.as_str().unwrap();
        let schema = &common["definitions"][name];
        let rust = schema["x-rust-name"].as_str().unwrap();
        let derives = schema["x-rust-derives"]
            .as_array()
            .map(|ds| {
                ds.iter()
                    .map(|d| match d.as_str().unwrap() {
                        "Serialize" => "::serde::Serialize",
                        "Deserialize" => "::serde::Deserialize",
                        other => other,
                    })
                    .collect::<Vec<_>>()
                    .join(",")
            })
            .unwrap_or_else(|| "Clone,Debug,::serde::Serialize,::serde::Deserialize".into());
        output.push_str(&format!(
            "#[derive({derives})] #[serde(tag=\"kind\", deny_unknown_fields)] pub enum {rust} {{"
        ));
        for variant in schema["oneOf"].as_array().unwrap() {
            let tag = variant["properties"]["kind"]["enum"][0].as_str().unwrap();
            output.push_str(&format!("{tag} {{"));
            for field in variant["x-rust-field-order"].as_array().unwrap() {
                let field = field.as_str().unwrap();
                let ty = variant["properties"][field]["x-rust-type"]
                    .as_str()
                    .unwrap();
                if variant["properties"][field]["x-rust-default"] == true {
                    output.push_str("#[serde(default)]");
                }
                output.push_str(&format!("{field}: {ty},"));
            }
            output.push_str("},");
        }
        output.push_str("}\n");
        output.push_str(&format!("pub type {name} = {rust};\n"));
    }
    for (name, record) in common["x-rust-serde-records"].as_object().unwrap() {
        let legacy_name = record["name"].as_str().unwrap();
        if name != legacy_name {
            output.push_str(&format!("pub type {name} = {legacy_name};\n"));
        }
    }
    output.push_str(&format!(
        "\npub const API_VERSION: u32 = {};\n",
        common["x-api-version"]
    ));
    output.push_str(&format!(
        "pub const ATTACH_VERSION: u64 = {};\n",
        common["x-attach-version"]
    ));
    output.push_str("pub mod communication_events { use super::*;\n");
    let mut kinds = Vec::new();
    for row in common["x-communications-payloads"].as_array().unwrap() {
        let name = row["x-rust-name"].as_str().unwrap();
        let kind = row["kind"].as_str().unwrap();
        let data = row["schema"]["$ref"]
            .as_str()
            .unwrap()
            .strip_prefix("#/definitions/")
            .unwrap();
        kinds.push(kind);
        output.push_str(&format!("pub struct {name}; impl crate::contract::CommunicationKind for {name} {{ type Data={data}; const KIND:&'static str={kind:?}; }}\n"));
    }
    output.push_str(&format!("pub const KINDS:&[&str]=&{kinds:?}; }}\n"));
    // Compatible views project fields independently before using the DTO.
    // Malformed or nonobject retained data stays raw in the event envelope.
    for row in common["x-communication-string-readers"].as_array().unwrap() {
        let record = row["record"].as_str().unwrap();
        let binding = row["binding"].as_str().unwrap();
        output.push_str(&format!(
            "impl {record} {{ pub const KIND: &'static str = <communication_events::{binding} as crate::contract::CommunicationKind>::KIND; pub fn project(value: &::serde_json::Value) -> Self {{ Self {{"
        ));
        for field in row["fields"].as_array().unwrap() {
            let name = field.as_str().unwrap();
            output.push_str(&format!("{name}: value.get({name:?}).and_then(::serde_json::Value::as_str).map(str::to_owned),"));
        }
        output.push_str("} } }\n");
    }
    let mut decoded = std::collections::BTreeSet::from([
        "InitializeResult".to_string(),
        "ServerStatusResult".to_string(),
        "ServerStopResult".to_string(),
        "SetVariablesResult".to_string(),
        "ExecReply".to_string(),
        "TerminalCreateReply".to_string(),
        "TerminalListReply".to_string(),
        "TerminalCloseReply".to_string(),
        "TerminalReadReply".to_string(),
        "TerminalWaitReply".to_string(),
        "AttachResult".to_string(),
        "FlakeRunReply".to_string(),
        "DevShellLockReply".to_string(),
        "DevShellPreviewReply".to_string(),
        "EditorOpenReply".to_string(),
        "PermissionDecisionReply".to_string(),
        "PermissionRequestReply".to_string(),
        "PermissionRecordReply".to_string(),
        "PermissionListReply".to_string(),
        "IgnoredResult".to_string(),
        "RaidDisplayReply".to_string(),
        "CommunicationsPageReply".to_string(),
        "HistoryListReply".to_string(),
        "HistoryPruneReply".to_string(),
        "StateSubscribeReply".to_string(),
    ]);
    for endpoint in [
        "host",
        "sandbox",
        "attach",
        "supervisor",
        "scope",
        "guardian",
    ] {
        let document: Value = schema::expand_document(
            serde_json::from_str(
                &fs::read_to_string(format!("schema/{endpoint}.openrpc.json")).unwrap(),
            )
            .unwrap(),
            &common,
        );
        output.push_str(&format!(
            "pub mod {endpoint} {{ #[allow(unused_imports)] use super::*;\n"
        ));
        let mut names = Vec::new();
        for method in document["methods"].as_array().unwrap() {
            let name = method["name"].as_str().unwrap();
            let rust = method["x-rust-name"].as_str().unwrap();
            let definition = |value: &Value| {
                value["$ref"]
                    .as_str()
                    .unwrap()
                    .strip_prefix("common.json#/definitions/")
                    .unwrap()
                    .to_owned()
            };
            let params = definition(&method["x-params-schema"]);
            let result = definition(&method["result"]["schema"]);
            let reply = method
                .get("x-client-result-schema")
                .map(definition)
                .unwrap_or_else(|| result.clone());
            assert!(common["definitions"].get(&params).is_some());
            assert!(common["definitions"].get(&result).is_some());
            assert!(common["definitions"].get(&reply).is_some());
            if decoded.insert(reply.clone()) {
                output.push_str(&format!(
                    "impl crate::contract::Response for {reply} {{ const SCHEMA: &'static str = {reply:?}; }}\n"
                ));
            }
            let positional = &method["x-positional-schema"];
            let positional = if let Some(reference) = positional.get("$ref").and_then(Value::as_str)
            {
                common
                    .pointer(reference.strip_prefix("common.json#").unwrap())
                    .unwrap()
            } else {
                positional
            };
            let positional_allowed = method["paramStructure"] != "by-name";
            let minimum = positional["minItems"].as_u64().unwrap_or(0);
            let null_as_empty = method["x-null-params-as-empty"].as_bool().unwrap_or(false);
            let direct_serde = method["x-direct-serde-params"].as_bool().unwrap_or(false);
            let omit_false: Vec<_> = method
                .get("x-client-omit-default-false")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|v| v.as_str().unwrap())
                .collect();
            let omit_empty: Vec<_> = method
                .get("x-client-omit-empty-objects")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|v| v.as_str().unwrap())
                .collect();
            let presence = &method["x-client-param-presence"];
            let switch = presence.get("switch").and_then(Value::as_str);
            let nullable: Vec<_> = presence
                .get("absent-null-fields")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|v| v.as_str().unwrap())
                .collect();
            let empty_strings: Vec<_> = presence
                .get("present-empty-strings")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|v| v.as_str().unwrap())
                .collect();
            let order: Vec<_> = method["params"]
                .as_array()
                .unwrap()
                .iter()
                .map(|p| p["name"].as_str().unwrap())
                .collect();
            let nested: Vec<_> = method["x-nested-positional-params"].as_array().into_iter().flatten().map(|row| {
                let field = row["field"].as_str().unwrap();
                let order: Vec<_> = row["order"].as_array().unwrap().iter().map(|v| v.as_str().unwrap()).collect();
                let minimum = row["minimum"].as_u64().unwrap();
                let array_items = row.get("array-items").and_then(Value::as_bool).unwrap_or(true);
                format!("crate::contract::NestedPositional {{ field: {field:?}, order: &{order:?}, minimum: {minimum}, array_items: {array_items} }}")
            }).collect();
            let nested = nested.join(",");
            let param_normalization = method
                .get("x-client-param-normalization")
                .and_then(Value::as_str);
            output.push_str(&format!("pub struct {rust}; impl crate::contract::Method for {rust} {{ type Params = {params}; type Produced = {result}; type Result = {reply}; const NAME: &'static str = {name:?}; const PARAM_ORDER: &'static [&'static str] = &{order:?}; const MIN_POSITIONAL: usize = {minimum}; const POSITIONAL: bool = {positional_allowed}; const NULL_AS_EMPTY: bool = {null_as_empty}; const DIRECT_SERDE_PARAMS: bool = {direct_serde}; const PARAM_NORMALIZATION: Option<&'static str> = {param_normalization:?}; const NESTED_POSITIONAL: &'static [crate::contract::NestedPositional] = &[{nested}]; const OMIT_FALSE: &'static [&'static str] = &{omit_false:?}; const OMIT_EMPTY_OBJECTS: &'static [&'static str] = &{omit_empty:?}; const PRESENCE: crate::contract::ParamPresence = crate::contract::ParamPresence {{ switch:{switch:?}, absent_null_fields:&{nullable:?}, present_empty_strings:&{empty_strings:?} }}; }}\n"));
            names.push(name);
        }
        output.push_str(&format!("pub const METHODS: &[&str] = &{names:?}; }}\n"));
        output.push_str(&format!(
            "pub mod {endpoint}_param_profiles {{ #[allow(unused_imports)] use super::*;\n"
        ));
        for method in document["methods"].as_array().unwrap() {
            for profile in method["x-client-param-profiles"]
                .as_array()
                .into_iter()
                .flatten()
            {
                let rust = profile["x-rust-name"].as_str().unwrap();
                let method_rust = method["x-rust-name"].as_str().unwrap();
                let params = profile["x-params-schema"]["$ref"]
                    .as_str()
                    .unwrap()
                    .strip_prefix("common.json#/definitions/")
                    .unwrap();
                output.push_str(&format!("pub struct {rust}; impl crate::contract::ParamsProfile for {rust} {{ type Method = super::{endpoint}::{method_rust}; type Params = {params}; }}\n"));
            }
        }
        output.push_str("}\n");
        output.push_str(&format!(
            "pub mod {endpoint}_reply_profiles {{ #[allow(unused_imports)] use super::*;\n"
        ));
        for method in document["methods"].as_array().unwrap() {
            for profile in method["x-client-result-profiles"]
                .as_array()
                .into_iter()
                .flatten()
            {
                let rust = profile["x-rust-name"].as_str().unwrap();
                let method_rust = method["x-rust-name"].as_str().unwrap();
                let reply = profile["x-client-result-schema"]["$ref"]
                    .as_str()
                    .unwrap()
                    .strip_prefix("common.json#/definitions/")
                    .unwrap();
                output.push_str(&format!("pub struct {rust}; impl crate::contract::ResultProfile for {rust} {{ type Method = super::{endpoint}::{method_rust}; type Reply = {reply}; }}\n"));
            }
        }
        output.push_str("}\n");
        output.push_str(&format!(
            "pub mod {endpoint}_notifications {{ #[allow(unused_imports)] use super::*;\n"
        ));
        let mut notifications = Vec::new();
        for notification in document["x-notifications"].as_array().into_iter().flatten() {
            let name = notification["name"].as_str().unwrap();
            let rust = notification["x-rust-name"].as_str().unwrap();
            let params = notification["x-params-schema"]["$ref"]
                .as_str()
                .unwrap()
                .strip_prefix("common.json#/definitions/")
                .unwrap();
            let positional = &notification["x-positional-schema"];
            let positional = if let Some(reference) = positional["$ref"].as_str() {
                common
                    .pointer(reference.strip_prefix("common.json#").unwrap())
                    .unwrap()
            } else {
                positional
            };
            let minimum = positional["minItems"].as_u64().unwrap_or(0);
            let positional_allowed = notification["paramStructure"] != "by-name";
            let order: Vec<_> = notification["params"]
                .as_array()
                .unwrap()
                .iter()
                .map(|p| p["name"].as_str().unwrap())
                .collect();
            let direction = notification["direction"].as_str().unwrap();
            output.push_str(&format!("pub struct {rust}; impl crate::contract::Notification for {rust} {{ type Params = {params}; const NAME: &'static str = {name:?}; const DIRECTION: &'static str = {direction:?}; const PARAM_ORDER: &'static [&'static str] = &{order:?}; const MIN_POSITIONAL: usize = {minimum}; const POSITIONAL: bool = {positional_allowed}; }}\n"));
            notifications.push(name);
        }
        output.push_str(&format!(
            "pub const NOTIFICATIONS: &[&str] = &{notifications:?}; }}\n"
        ));
        output.push_str(&format!(
            "pub mod {endpoint}_exchanges {{ #[allow(unused_imports)] use super::*;\n"
        ));
        let mut exchanges = Vec::new();
        for exchange in document["x-completions"].as_array().into_iter().flatten() {
            let name = exchange["name"].as_str().unwrap();
            let rust = exchange["x-rust-name"].as_str().unwrap();
            let result = exchange["result"]["schema"]["$ref"]
                .as_str()
                .unwrap()
                .strip_prefix("common.json#/definitions/")
                .unwrap();
            let id = exchange["id"].as_u64().unwrap();
            let error = exchange["errors"][0]["code"].as_i64().unwrap();
            output.push_str(&format!("pub struct {rust}; impl crate::contract::Completion for {rust} {{ type Produced = {result}; type Result = {result}; const NAME: &'static str = {name:?}; const ID: u64 = {id}; const ERROR_CODE: i32 = {error}; }}\n"));
            exchanges.push(name);
        }
        output.push_str(&format!(
            "pub const COMPLETIONS: &[&str] = &{exchanges:?}; }}\n"
        ));
    }
    let supervisor: Value =
        serde_json::from_str(&fs::read_to_string("schema/supervisor.openrpc.json").unwrap())
            .unwrap();
    let scope: Value =
        serde_json::from_str(&fs::read_to_string("schema/scope.openrpc.json").unwrap()).unwrap();
    output.push_str("pub mod supervisor_phases {\n");
    for phase in supervisor["x-phases"].as_array().unwrap() {
        let rust = phase["x-rust-name"].as_str().unwrap();
        let allowed = phase["allowed"].as_array().unwrap();
        let identities = allowed.iter().map(|name| {
            let name = name.as_str().unwrap();
            if let Some(notification) = supervisor["x-notifications"].as_array().unwrap().iter().find(|n| n["name"] == name) {
                let binding = notification["x-rust-name"].as_str().unwrap();
                format!("<super::supervisor_notifications::{binding} as crate::contract::Notification>::NAME")
            } else if let Some(notification) = scope["x-notifications"].as_array().unwrap().iter().find(|n| n["name"] == name) {
                let binding = notification["x-rust-name"].as_str().unwrap();
                format!("<super::scope_notifications::{binding} as crate::contract::Notification>::NAME")
            } else {
                assert!(phase["pending-identities"][name].is_object(), "unassigned supervisor phase identity");
                format!("{name:?}")
            }
        }).collect::<Vec<_>>();
        let dispatch = phase["x-dispatch-variants"].as_object();
        if let Some(variants) = dispatch {
            let names = allowed
                .iter()
                .map(|name| variants[name.as_str().unwrap()].as_str().unwrap())
                .collect::<Vec<_>>()
                .join(",");
            output.push_str(&format!(
                "#[derive(Clone,Copy,Debug,PartialEq,Eq)] pub enum {rust} {{ {names} }}\n"
            ));
        } else {
            output.push_str(&format!("pub struct {rust};\n"));
        }
        output.push_str(&format!("impl {rust} {{ pub const NAMES: &'static [&'static str] = &[{}]; pub fn allows(method: &str) -> bool {{ Self::NAMES.contains(&method) }}", identities.join(",")));
        if let Some(variants) = dispatch {
            output.push_str("pub fn classify(method: &str) -> Option<Self> {");
            for (name, identity) in allowed.iter().zip(identities.iter()) {
                let variant = variants[name.as_str().unwrap()].as_str().unwrap();
                output.push_str(&format!(
                    "if method == {identity} {{ return Some(Self::{variant}); }}"
                ));
            }
            output.push_str("None }");
        }
        output.push_str("}\n");
    }
    output.push_str("}\n");
    fs::write(
        PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("contract.rs"),
        output,
    )
    .unwrap();
}
