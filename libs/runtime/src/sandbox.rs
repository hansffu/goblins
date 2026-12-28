//! Sandbox-side request gate. No daemon state or Linux transport belongs here.
use crate::policy::{Capabilities, Operation, Refusal};
use goblins_jsonrpc::Call;
use goblins_protocol::contract::{self, Method};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::Value;

pub type Fault = (i32, String);

/// Current wire mapping. A Bubblewrap goblin has every feature, so Unsupported
/// is for one in a BoxLite box.
pub fn fault(refusal: Refusal) -> Fault {
    match refusal {
        Refusal::Policy { code, message } => (code, message),
        Refusal::Unsupported(feature) => (
            -32009,
            format!(
                "not supported by this sandbox: {}",
                serde_json::to_value(feature)
                    .ok()
                    .and_then(|v| v.as_str().map(str::to_string))
                    .unwrap_or_default()
            ),
        ),
    }
}
fn invalid(message: impl Into<String>) -> Refusal {
    Refusal::Policy {
        code: -32602,
        message: message.into(),
    }
}
fn parse<T: DeserializeOwned>(value: &Value) -> Result<T, Refusal> {
    serde_json::from_value(value.clone()).map_err(|e| invalid(e.to_string()))
}
pub use goblins_protocol::contract::MemberLaunchParams as MemberStart;
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

pub fn messaging(method: &str) -> bool {
    matches!(
        method,
        contract::sandbox::ThreadsList::NAME
            | contract::sandbox::ThreadsGet::NAME
            | contract::sandbox::ThreadsSetStatus::NAME
            | contract::sandbox::MessagesList::NAME
            | contract::sandbox::MessagesRead::NAME
            | contract::sandbox::MessagesSend::NAME
            | contract::sandbox::MessagesGet::NAME
            | contract::sandbox::MessagesReply::NAME
            | contract::sandbox::InboxNext::NAME
            | contract::sandbox::InboxStatus::NAME
            | contract::sandbox::InboxList::NAME
            | contract::sandbox::InboxComplete::NAME
            | contract::sandbox::InboxRequeue::NAME
    )
}

/// Called only for requests with an ID. Initialize and messaging are answered
/// by the daemon, including between Stop and Stopped. Notifications are dropped
/// by the relay before entering this gate.
pub fn check(
    capabilities: &Capabilities<'_>,
    call: &Call,
    body_bytes: usize,
    initialized: bool,
    stopping: bool,
    trailing: bool,
) -> Result<(), Refusal> {
    let method = call.method.as_str();
    let limit = match method {
        "sessions.set-variables"
        | contract::sandbox::PermissionsRequest::NAME
        | contract::sandbox::TerminalsCreate::NAME => 16384,
        // A terminal takes up to 64 KiB of text to type.
        contract::sandbox::TerminalsSend::NAME => goblins_protocol::messages::MAX_REQUEST,
        _ => 4096,
    };
    if !messaging(method) && method != "communications.list" && body_bytes > limit {
        return Err(invalid("request exceeds method frame limit"));
    }
    if method == "initialize" {
        return Ok(());
    }
    if !initialized {
        return Err(Refusal::Policy {
            code: -32001,
            message: "initialize first".into(),
        });
    }
    if messaging(method) {
        return Ok(());
    }
    if stopping {
        return Err(Refusal::Policy {
            code: -32009,
            message: "stale or conflicting operation".into(),
        });
    }
    // Match the sandbox allowlist, never the host endpoint's methods.
    if !matches!(
        method,
        contract::sandbox::PermissionsRequest::NAME
            | contract::sandbox::FlakeRun::NAME
            | contract::sandbox::DevShellDiff::NAME
            | "sessions.detach"
            | "sessions.attach"
            | contract::sandbox::EditorOpen::NAME
            | "sessions.set-state"
            | "sessions.set-variables"
            | "sessions.set-directory"
            | "sessions.status"
            | "sessions.list"
            | "sessions.get"
            | contract::sandbox::HistoryList::NAME
            | contract::sandbox::SessionsResume::NAME
            | "sessions.start"
            | "sessions.stop"
            | "targets.list"
            | contract::sandbox::DevShellLock::NAME
            | contract::sandbox::RaidsCreate::NAME
            | contract::sandbox::RaidsLeave::NAME
            | contract::sandbox::RaidsMembers::NAME
            | contract::sandbox::RaidsSetRole::NAME
            | contract::sandbox::HostStatus::NAME
            | contract::sandbox::HostList::NAME
            | contract::sandbox::HostCancel::NAME
            | contract::sandbox::TerminalsCreate::NAME
            | contract::sandbox::TerminalsList::NAME
            | contract::sandbox::TerminalsRead::NAME
            | contract::sandbox::TerminalsSend::NAME
            | contract::sandbox::TerminalsWait::NAME
            | contract::sandbox::TerminalsClose::NAME
            | contract::sandbox::PortsList::NAME
            | contract::sandbox::PortsRemove::NAME
            | contract::sandbox::FeaturesCall::NAME
            | contract::sandbox::PromptsNext::NAME
            | contract::sandbox::PromptsFinish::NAME
    ) {
        return Err(Refusal::Policy {
            code: -32601,
            message: "method unavailable on sandbox endpoint".into(),
        });
    }
    if method == "sessions.attach" {
        return Err(Refusal::Policy { code: -32601, message: "goblins do not attach to other goblins' terminals; the host can, with goblins attach NAME".into() });
    }
    if trailing
        && matches!(
            method,
            contract::sandbox::PermissionsRequest::NAME
                | contract::sandbox::FlakeRun::NAME
                | contract::sandbox::DevShellDiff::NAME
                | contract::sandbox::EditorOpen::NAME
                | contract::sandbox::FeaturesCall::NAME
        )
    {
        return Err(Refusal::Policy {
            code: -32600,
            message: "unexpected trailing input".into(),
        });
    }
    let operation = match method {
        contract::sandbox::PermissionsRequest::NAME => {
            let p = contract::decode_params::<contract::sandbox::PermissionsRequest>(
                call.params.clone(),
            )
            .map_err(|e| invalid(e.to_string()))?;
            if p.host
                .as_ref()
                .and_then(|h| h.name.as_deref())
                .is_some_and(|n| !goblins_protocol::rpc::host_name(n))
            {
                return Err(invalid(goblins_protocol::rpc::HOST_NAME_RULE));
            }
            if !p.validate() {
                return Err(invalid("invalid permission request or reason"));
            }
            Some(match p.kind.as_str() {
                "package" => Operation::Package,
                "devshell" => Operation::DevShellRefresh,
                "docker" => Operation::Docker,
                "host-command" => Operation::HostCommand,
                "port" => Operation::Port {
                    loopback: goblins_protocol::ports::Spec::parse(&p.package)
                        .is_ok_and(|s| s.loopback()),
                },
                _ => unreachable!("validated permission kind"),
            })
        }
        contract::sandbox::FlakeRun::NAME => {
            let p = contract::decode_params::<contract::sandbox::FlakeRun>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            if !p.validate() {
                return Err(invalid("invalid app name"));
            }
            Some(Operation::FlakeRun)
        }
        contract::sandbox::DevShellDiff::NAME => {
            let p = contract::decode_params::<contract::sandbox::DevShellDiff>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            if !p.validate() {
                return Err(invalid("invalid flake inputs"));
            }
            Some(Operation::DevShellDiff)
        }
        contract::sandbox::SessionsResume::NAME => {
            contract::decode_params::<contract::sandbox::SessionsResume>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        "sessions.start" => {
            let p = goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::SessionsStart,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            if !goblins_protocol::identifier(&p.key)
                || !goblins_protocol::identifier(&p.name)
                || p.options.len() > goblins_protocol::MAX_LAUNCH_OPTIONS
                || !p.options.iter().all(|(option, choice)| {
                    goblins_protocol::launch_option_name(option)
                        && goblins_protocol::launch_choice(choice)
                })
            {
                return Err(invalid("invalid launch parameters"));
            }
            Some(Operation::RunMember {
                configuration: p.name,
            })
        }
        contract::sandbox::EditorOpen::NAME => {
            let p = contract::decode_params::<contract::sandbox::EditorOpen>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            p.validate().map_err(invalid)?;
            if capabilities.policy.editor.is_none() {
                return Err(Refusal::Policy {
                    code: -32009,
                    message: "no editor is configured; enable editor.emacs in mkGoblins".into(),
                });
            }
            None
        }
        "sessions.status" | "sessions.list" | contract::sandbox::HistoryList::NAME => {
            let _: goblins_protocol::contract::EmptyParams = parse(&call.params)?;
            None
        }
        "sessions.set-state" => {
            goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::SessionsSetState,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            None
        }
        "sessions.set-variables" => {
            let p: goblins_protocol::SetVariables = parse(&call.params)?;
            p.validate().map_err(invalid)?;
            None
        }
        "sessions.set-directory" => {
            let p = goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::SessionsSetDirectory,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            if let Some(path) = p.path.as_deref() {
                crate::path_mount::check(path).map_err(|_| invalid("invalid directory path"))?;
            }
            if p.label.as_ref().is_some_and(|label| {
                p.path.is_none()
                    || label.is_empty()
                    || label.len() > 100
                    || label.chars().any(char::is_control)
            }) {
                return Err(invalid("invalid directory label"));
            }
            None
        }
        "sessions.get" => {
            let _: goblins_protocol::contract::SessionSelectorParams = parse(&call.params)?;
            None
        }
        "sessions.stop" => {
            let _ = goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::SessionsStop,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            None
        }
        "targets.list" => {
            let _ = goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::TargetsList,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            None
        }
        "sessions.detach" => {
            let _ = goblins_protocol::contract::decode_params::<
                goblins_protocol::contract::sandbox::SessionsDetach,
            >(call.params.clone())
            .map_err(|e| invalid(e.to_string()))?;
            if trailing {
                return Err(Refusal::Policy {
                    code: -32600,
                    message: "unexpected trailing input".into(),
                });
            }
            None
        }
        contract::sandbox::HostStatus::NAME => {
            let _ = contract::decode_params::<contract::sandbox::HostStatus>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::HostCancel::NAME => {
            let _ = contract::decode_params::<contract::sandbox::HostCancel>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        // A terminal is an exec. The daemon checks the parameters; the call
        // never names a goblin, so it reaches only the caller's own.
        contract::sandbox::TerminalsCreate::NAME => Some(Operation::Exec),
        contract::sandbox::TerminalsList::NAME
        | contract::sandbox::TerminalsRead::NAME
        | contract::sandbox::TerminalsSend::NAME
        | contract::sandbox::TerminalsWait::NAME
        | contract::sandbox::TerminalsClose::NAME => None,
        // A goblin's own network and forwards; removing gives access back.
        contract::sandbox::PortsList::NAME => {
            let _ = contract::decode_params::<contract::sandbox::PortsList>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::PortsRemove::NAME => {
            let _ = contract::decode_params::<contract::sandbox::PortsRemove>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        // The caller's own prompts; the daemon checks the parameters.
        contract::sandbox::PromptsNext::NAME | contract::sandbox::PromptsFinish::NAME => None,
        // The supervisor decodes and answers it, never the daemon.
        contract::sandbox::FeaturesCall::NAME => None,
        contract::sandbox::RaidsCreate::NAME => {
            let _ = contract::decode_params::<contract::sandbox::RaidsCreate>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::RaidsSetRole::NAME => {
            let _ = contract::decode_params::<contract::sandbox::RaidsSetRole>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::RaidsLeave::NAME => {
            let _ = contract::decode_params::<contract::sandbox::RaidsLeave>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::RaidsMembers::NAME => {
            let _ = contract::decode_params::<contract::sandbox::RaidsMembers>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            None
        }
        contract::sandbox::DevShellLock::NAME => {
            let _ = contract::decode_params::<contract::sandbox::DevShellLock>(call.params.clone())
                .map_err(|e| invalid(e.to_string()))?;
            if capabilities.policy.dev_shell.is_none() {
                return Err(invalid("this sandbox was not started with a dev shell"));
            }
            None
        }
        _ => {
            let _: Empty = parse(&call.params)?;
            None
        }
    };
    operation
        .as_ref()
        .map_or(Ok(()), |op| capabilities.check(op))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::{DevShellPolicy, Feature, Policy, ScopePolicy, Support};
    use serde_json::json;

    fn call(method: &str, params: Value) -> Call {
        Call {
            jsonrpc: "2.0".into(),
            id: Some(json!(1)),
            method: method.into(),
            params,
        }
    }
    fn policy() -> Policy {
        let mut p = Policy::fixture("shell", &["shell"]);
        p.host_commands = true;
        p.scope = Some(ScopePolicy {
            name: "net".into(),
            docker: true,
            pid: false,
        });
        p.dev_shell = Some(DevShellPolicy {
            reference: ".".into(),
            path: "/work".into(),
        });
        p
    }
    #[test]
    fn sandbox_raid_gate_preserves_structural_decoding_and_defers_domain_syntax() {
        let policy = policy();
        let support = Support::linux();
        let caps = Capabilities {
            policy: &policy,
            support: &support,
        };
        let fixtures: Value =
            serde_json::from_str(include_str!("../../api/tests/fixtures.json")).unwrap();
        for case in fixtures["sandbox_raid_parameter_cases"].as_array().unwrap() {
            let c = call(case["method"].as_str().unwrap(), case["params"].clone());
            assert_eq!(
                check(&caps, &c, 100, true, false, false).is_ok(),
                case["decoded"].as_bool().unwrap(),
                "{case}"
            );
        }
        // Caller readiness and the body limit still precede parameter decoding.
        let malformed = call("raids.set_role", json!({"session":"other"}));
        assert_eq!(
            fault(check(&caps, &malformed, 100, false, false, false).unwrap_err()).0,
            -32001
        );
        assert_eq!(
            fault(check(&caps, &malformed, 4097, true, false, false).unwrap_err()),
            (-32602, "request exceeds method frame limit".into())
        );
    }
    #[test]
    fn a_port_request_asks_for_a_loopback_forward_the_configuration_allows() {
        let mut policy = policy();
        let support = Support::linux();
        let name = contract::sandbox::PermissionsRequest::NAME;
        let gate = |policy: &Policy, support: &Support, params: Value| {
            let caps = Capabilities { policy, support };
            check(&caps, &call(name, params), 100, true, false, false).map_err(fault)
        };
        for spec in ["3000", "9000:3000", "0:3000", "127.0.0.1:9000:3000/tcp"] {
            assert!(
                gate(
                    &policy,
                    &support,
                    json!({"kind":"port","package":spec,"reason":"tests"})
                )
                .is_ok(),
                "{spec}"
            );
        }
        for bad in [
            json!({"kind":"port","reason":"tests"}),
            json!({"kind":"port","package":"3000/udp","reason":"tests"}),
            json!({"kind":"port","package":"0","reason":"tests"}),
            json!({"kind":"port","package":"3000","reason":"tests","lock":true}),
        ] {
            assert_eq!(
                gate(&policy, &support, bad.clone()).unwrap_err().0,
                -32602,
                "{bad}"
            );
        }
        assert_eq!(
            gate(
                &policy,
                &support,
                json!({"kind":"port","package":"0.0.0.0:3000:3000","reason":"tests"})
            ),
            Err((
                -32602,
                "a goblin may request forwards only on the host's 127.0.0.1".into()
            ))
        );
        let mut lacking = support.clone();
        lacking.0.remove(&crate::policy::Feature::PortForwards);
        assert!(
            gate(&policy, &lacking, json!({"kind":"port","package":"3000","reason":"tests"}))
                .is_err()
        );
        policy.port_requests = false;
        assert_eq!(
            gate(
                &policy,
                &support,
                json!({"kind":"port","package":"3000","reason":"tests"})
            ),
            Err((
                -32602,
                "this goblin may not request ports (mkGoblin ports.requests)".into()
            ))
        );
        // The sandbox's own listing and removal need no permission.
        for (method, params) in [
            ("ports.list", json!({})),
            ("ports.remove", json!({"selectors":["3000"]})),
        ] {
            let caps = Capabilities {
                policy: &policy,
                support: &support,
            };
            assert!(check(&caps, &call(method, params), 100, true, false, false).is_ok());
        }
    }
    #[test]
    fn a_docker_request_names_only_a_reason_and_needs_a_docker_scope() {
        let mut policy = policy();
        let support = Support::linux();
        let name = contract::sandbox::PermissionsRequest::NAME;
        let gate = |policy: &Policy, params: Value| {
            let caps = Capabilities {
                policy,
                support: &support,
            };
            check(&caps, &call(name, params), 100, true, false, false).map_err(fault)
        };
        assert!(gate(&policy, json!({"kind":"docker","reason":"tests"})).is_ok());
        // The scope is chosen at launch and the engine by the host: a request
        // names neither, nor a package or another goblin.
        for bad in [
            json!({"kind":"docker","package":"hello","reason":"tests"}),
            json!({"kind":"docker","reason":""}),
            json!({"kind":"docker","reason":"tests","daemon":"/bin/true"}),
            json!({"kind":"docker","reason":"tests","session":"other"}),
            json!({"kind":"docker","reason":"tests","scope":"work"}),
            json!({"kind":"docker","reason":"tests","anonymous":true}),
            json!({"kind":"docker","reason":"tests","lock":true}),
            json!({"kind":"docker","reason":"tests","host":{"argv":["true"],"cwd":"/p"}}),
        ] {
            assert_eq!(gate(&policy, bad.clone()).unwrap_err().0, -32602, "{bad}");
        }
        // A scope without an engine, or no scope, has nothing to ask for.
        policy.scope.as_mut().unwrap().docker = false;
        let refused = (
            -32602,
            "Docker requires a scope with docker.enable".to_string(),
        );
        assert_eq!(
            gate(&policy, json!({"kind":"docker","reason":"tests"})).unwrap_err(),
            refused
        );
        policy.scope = None;
        assert_eq!(
            gate(&policy, json!({"kind":"docker","reason":"tests"})).unwrap_err(),
            refused
        );
    }
    #[test]
    fn permission_requests_keep_nested_forms_name_diagnostics_and_policy_order() {
        let mut policy = policy();
        policy.host_commands = false;
        let support = Support::linux();
        let caps = Capabilities {
            policy: &policy,
            support: &support,
        };
        let name = contract::sandbox::PermissionsRequest::NAME;
        for (params, trailing, code, message) in [
            (
                json!([
                    "host-command",
                    "",
                    "",
                    null,
                    false,
                    [["true"], "/p", [], null, false, " bad"]
                ]),
                true,
                -32600,
                "unexpected trailing input",
            ),
            (
                json!([
                    "host-command",
                    "",
                    "",
                    null,
                    false,
                    [["true"], "/p", [], null, false, " bad"]
                ]),
                false,
                -32602,
                goblins_protocol::rpc::HOST_NAME_RULE,
            ),
            (
                json!(["host-command", "", "", null, false, [["true"], "/p"]]),
                false,
                -32602,
                "invalid permission request or reason",
            ),
            (
                json!(["host-command", "", "tests", null, false, [["true"], "/p"]]),
                false,
                -32602,
                "this goblin may not run host commands (mkGoblin hostCommands.enable)",
            ),
        ] {
            assert_eq!(
                fault(check(&caps, &call(name, params), 100, true, false, trailing).unwrap_err()),
                (code, message.into())
            );
        }
    }

    #[test]
    fn editor_request_validation_precedes_policy_and_trailing_input_is_first() {
        let policy = policy();
        let support = Support::linux();
        for (params, trailing, code, message) in [
            (
                json!({"files":[["/a",null,1]],"wait":true}),
                false,
                -32602,
                "a column needs a line",
            ),
            (
                json!({"files":[["/a",0]],"wait":true}),
                false,
                -32602,
                "lines and columns start at 1",
            ),
            (
                json!({"files":[["/a"]],"wait":true}),
                false,
                -32009,
                "no editor is configured; enable editor.emacs in mkGoblins",
            ),
            (
                json!({"files":[["/a",0]],"wait":true}),
                true,
                -32600,
                "unexpected trailing input",
            ),
        ] {
            assert_eq!(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support
                    },
                    &call(contract::sandbox::EditorOpen::NAME, params),
                    100,
                    true,
                    false,
                    trailing
                ),
                Err(Refusal::Policy {
                    code,
                    message: message.into()
                })
            );
        }
    }

    #[test]
    fn generated_devshell_requests_preserve_gate_checks_and_precedence() {
        let mut policy = policy();
        let support = Support::linux();
        for params in [json!({}), json!([])] {
            let c = call(contract::sandbox::DevShellLock::NAME, params);
            assert_eq!(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support
                    },
                    &c,
                    100,
                    true,
                    false,
                    false
                ),
                Ok(())
            );
        }
        policy.dev_shell = None;
        for (method, params, trailing, code, message) in [
            (
                contract::sandbox::FlakeRun::NAME,
                json!({"app":"../bad"}),
                true,
                -32600,
                "unexpected trailing input",
            ),
            (
                contract::sandbox::FlakeRun::NAME,
                json!({"app":"../bad"}),
                false,
                -32602,
                "invalid app name",
            ),
            (
                contract::sandbox::DevShellLock::NAME,
                json!({}),
                false,
                -32602,
                "this sandbox was not started with a dev shell",
            ),
        ] {
            assert_eq!(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support
                    },
                    &call(method, params),
                    100,
                    true,
                    false,
                    trailing
                ),
                Err(Refusal::Policy {
                    code,
                    message: message.into()
                })
            );
        }
    }

    #[test]
    fn every_operation_is_checked_before_a_call_can_reach_daemon_state() {
        let rows = [
            (
                contract::sandbox::PermissionsRequest::NAME,
                json!({"kind":"package","package":"hello","reason":"t"}),
                Feature::LivePackages,
            ),
            (
                contract::sandbox::PermissionsRequest::NAME,
                json!({"kind":"devshell","reason":"t"}),
                Feature::DevShells,
            ),
            (
                contract::sandbox::PermissionsRequest::NAME,
                json!({"kind":"docker","reason":"t"}),
                Feature::Docker,
            ),
            (
                contract::sandbox::PermissionsRequest::NAME,
                json!({"kind":"host-command","reason":"t","host":{"argv":["true"],"cwd":"/work"}}),
                Feature::HostJobs,
            ),
            (
                contract::sandbox::FlakeRun::NAME,
                json!({"app":"hello"}),
                Feature::FlakeApps,
            ),
            (
                contract::sandbox::DevShellDiff::NAME,
                json!({}),
                Feature::DevShells,
            ),
        ];
        for (method, params, feature) in rows {
            let call = call(method, params);
            let mut policy = policy();
            let mut support = Support::linux();
            assert_eq!(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support
                    },
                    &call,
                    100,
                    true,
                    false,
                    false
                ),
                Ok(())
            );
            support.0.remove(&feature);
            assert_eq!(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support
                    },
                    &call,
                    100,
                    true,
                    false,
                    false
                ),
                Err(Refusal::Unsupported(feature))
            );
            policy.nix = true;
            policy.host_commands = false;
            policy.scope = None;
            policy.dev_shell = None;
            let (code, message) = fault(
                check(
                    &Capabilities {
                        policy: &policy,
                        support: &support,
                    },
                    &call,
                    100,
                    true,
                    false,
                    false,
                )
                .unwrap_err(),
            );
            assert_eq!(code, -32602);
            let expected = match feature {
                Feature::LivePackages => crate::NIX_PACKAGES,
                Feature::DevShells | Feature::FlakeApps => crate::NIX_DEV_SHELL,
                Feature::Docker => "Docker requires a scope with docker.enable",
                Feature::HostJobs => {
                    "this goblin may not run host commands (mkGoblin hostCommands.enable)"
                }
                _ => unreachable!(),
            };
            assert_eq!(message, expected);
            // Parameters and trailing input precede even a forbidden policy.
            let mut malformed = call;
            malformed.params = json!({"invalid":true});
            let caps = Capabilities {
                policy: &policy,
                support: &support,
            };
            assert_eq!(
                fault(check(&caps, &malformed, 100, true, false, true).unwrap_err()),
                (-32600, "unexpected trailing input".into())
            );
            assert_eq!(
                fault(check(&caps, &malformed, 100, true, false, false).unwrap_err()).0,
                -32602
            );
        }
    }
    #[test]
    fn stop_and_initialize_keep_their_place_before_method_checks() {
        let policy = policy();
        let support = Support::linux();
        let caps = Capabilities {
            policy: &policy,
            support: &support,
        };
        for method in [
            "unknown",
            contract::sandbox::PermissionsRequest::NAME,
            "sessions.start",
            "sessions.attach",
        ] {
            let c = call(method, json!({"invalid":true}));
            assert_eq!(
                fault(check(&caps, &c, 100, false, true, false).unwrap_err()).0,
                -32001
            );
            assert_eq!(
                fault(check(&caps, &c, 100, true, true, false).unwrap_err()),
                (-32009, "stale or conflicting operation".into())
            );
        }
        for method in ["initialize", "messages.send", "inbox.next"] {
            assert_eq!(
                check(
                    &caps,
                    &call(method, json!({"invalid":true})),
                    100,
                    true,
                    true,
                    true
                ),
                Ok(())
            );
        }
        assert_eq!(
            fault(
                check(
                    &caps,
                    &call("initialize", json!({})),
                    4097,
                    false,
                    true,
                    false
                )
                .unwrap_err()
            )
            .1,
            "request exceeds method frame limit"
        );
    }
    #[test]
    fn run_targets_are_policy_before_raid_or_launch_state() {
        let policy = policy();
        let support = Support::linux();
        let caps = Capabilities {
            policy: &policy,
            support: &support,
        };
        let c = call("sessions.start", json!({"key":"k","name":"other"}));
        assert_eq!(
            fault(check(&caps, &c, 100, true, false, false).unwrap_err()),
            (
                -32602,
                "configuration 'other' is not an allowed run target of 'shell'; allowed: shell"
                    .into()
            )
        );
        let c = call("sessions.start", json!({"key":"!","name":"other"}));
        assert_eq!(
            fault(check(&caps, &c, 100, true, false, false).unwrap_err()).1,
            "invalid launch parameters"
        );
    }
    #[test]
    fn launch_options_are_checked_at_the_gate_and_the_largest_selection_fits() {
        let policy = policy();
        let support = Support::linux();
        let caps = Capabilities {
            policy: &policy,
            support: &support,
        };
        let start = |options: Value| {
            let c = call(
                "sessions.start",
                json!({"key":"k".repeat(64),"name":"shell","agent_name":"a".repeat(32),
                    "detached":true,"cwd":format!("/{}", "w".repeat(64)),"options":options}),
            );
            let bytes = serde_json::to_vec(&json!({"jsonrpc":"2.0","id":4096,
                "method":c.method,"params":c.params}))
            .unwrap()
            .len();
            check(&caps, &c, bytes, true, false, false).map_err(fault)
        };
        let largest: serde_json::Map<_, _> = (0..16)
            .map(|i| (format!("o{i:x<31}"), json!(format!("{i:x<64}"))))
            .collect();
        assert_eq!(start(json!(largest)), Ok(()));
        let mut many = largest.clone();
        many.insert("extra".into(), json!("x"));
        for bad in [
            json!(many),
            json!({"mo.de": "x"}),
            json!({"mode": "a=b"}),
            json!({"mode": ""}),
            json!({"x".repeat(33): "x"}),
            json!({"mode": "x".repeat(65)}),
        ] {
            assert_eq!(
                start(bad.clone()).unwrap_err().1,
                "invalid launch parameters",
                "{bad}"
            );
        }
        assert_eq!(
            check(
                &caps,
                &call("targets.list", json!({})),
                100,
                true,
                false,
                false
            ),
            Ok(())
        );
        assert!(
            check(
                &caps,
                &call("targets.list", json!({"x":1})),
                100,
                true,
                false,
                false
            )
            .is_err()
        );
    }
    #[test]
    fn terminals_are_an_exec_and_the_sandbox_endpoint_has_no_attachment_methods() {
        let policy = policy();
        let mut support = Support::linux();
        let gate = |support: &Support, method: &str, bytes: usize| {
            check(
                &Capabilities {
                    policy: &policy,
                    support,
                },
                &call(method, json!({})),
                bytes,
                true,
                false,
                false,
            )
        };
        for method in [
            "terminals.create",
            "terminals.list",
            "terminals.read",
            "terminals.send",
            "terminals.wait",
            "terminals.close",
        ] {
            assert_eq!(gate(&support, method, 100), Ok(()), "{method}");
        }
        // A goblin cannot attach, detach or resize a terminal.
        for method in ["terminals.attach", "terminals.detach", "terminals.resize"] {
            assert_eq!(
                fault(gate(&support, method, 100).unwrap_err()),
                (-32601, "method unavailable on sandbox endpoint".into()),
                "{method}"
            );
        }
        // Only text for a terminal may fill a request, and a program its arguments.
        let limit = goblins_protocol::messages::MAX_REQUEST;
        assert_eq!(gate(&support, "terminals.send", limit), Ok(()));
        assert!(gate(&support, "terminals.send", limit + 1).is_err());
        assert_eq!(gate(&support, "terminals.create", 16384), Ok(()));
        assert!(gate(&support, "terminals.create", 16385).is_err());
        assert!(gate(&support, "terminals.read", 4097).is_err());
        // Creating one is the exec operation: without exec it is refused.
        support.0.remove(&Feature::Exec);
        assert_eq!(
            gate(&support, "terminals.create", 100),
            Err(Refusal::Unsupported(Feature::Exec))
        );
        assert_eq!(gate(&support, "terminals.list", 100), Ok(()));
    }
}
