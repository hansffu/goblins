{ pkgs, adapter }:
let
  hook = pkgs.writeShellApplication {
    name = "goblins-claude-hook";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.util-linux
      adapter
    ];
    text = builtins.readFile ./hook.sh;
  };
  handler = matcher: {
    inherit matcher;
    hooks = [
      {
        type = "command";
        command = "${hook}/bin/goblins-claude-hook";
        timeout = 5;
      }
    ];
  };
  # Turn boundaries drive inbox wakeups; no hook reports activity, the Goblins
  # mod does (ADR 0024). StopFailure and Interrupt end a turn that has no Stop
  # (an API error, Esc, a rejected permission prompt), also without the mod.
  events = {
    SessionStart = "";
    UserPromptSubmit = "";
    Stop = "";
    StopFailure = "";
    Interrupt = "";
  };
in
{
  package = hook;
  mkHooks =
    hooks:
    hooks
    // builtins.mapAttrs (event: matcher: [ (handler matcher) ] ++ (hooks.${event} or [ ])) events;
}
