{
  pkgs,
  builders,
  commonTools,
  agents,
  # More scopes the agents may join as children, such as the dev shell's.
  agentScopes ? [ ],
  # More goblins the agents may start.
  agentRunTargets ? [ ],
  codexDevices ? [ ],
}:
let
  # Fish too, for a shell inside the agent goblins (goblins-shell-program).
  tools = commonTools ++ [ pkgs.fish ];
  # Every demo goblin may start the agents as helpers; none may start
  # goblins-dev, the only one with Nix and host commands.
  allowedRunTargets = [
    "claude"
    "codex"
    "codex-acp"
  ]
  ++ agentRunTargets;
  codexOptions = {
    pkg = agents.codex;
    allowedDevices = codexDevices;
    allowedPackages = tools;
    allowedScopes = [ "goblins-dev" ] ++ agentScopes;
    inherit allowedRunTargets;
    # Picked by the goblin that runs it: goblin run codex -o effort=high.
    launchOptions = {
      model = [
        "gpt-6.1-sol"
        "gpt-6-luna"
      ];
      effort = [
        "low"
        "medium"
        "high"
      ];
    };
  };
in
{
  shell = import ./shell.nix {
    inherit pkgs;
    inherit (builders) mkGoblin;
  };
  # Unscoped when started directly; as goblins-dev's children they join its
  # scope.
  codex = builders.mkCodexGoblin codexOptions;
  codex-acp = builders.mkCodexGoblin (
    codexOptions
    // {
      protocol = "acp";
      description = "Codex with a detachable ACP chat";
      acp = {
        render-html.enable = true;
        mcp-apps.enable = true;
        mcpServers.commits = {
          type = "stdio";
          command = "${pkgs.python3}/bin/python3";
          args = [
            "-I"
            "${./commits.py}"
            "${./commits.html}"
            "${pkgs.gitMinimal}/bin/git"
          ];
          apps.enable = true;
        };
      };
    }
  );
  claude = builders.mkClaudeGoblin {
    pkg = agents.claude-code;
    allowedPackages = tools;
    allowedScopes = [ "goblins-dev" ] ++ agentScopes;
    inherit allowedRunTargets;
    # Aliases follow Claude Code's latest models.
    launchOptions = {
      model = [
        "opus"
        "sonnet"
        "haiku"
      ];
      effort = [
        "low"
        "medium"
        "high"
        "xhigh"
        "max"
      ];
    };
  };
  # For developing Goblins from a goblin: ordinary Nix commands against the
  # host daemon, and approved host commands for the Bubblewrap, namespace and
  # Docker tests. The self-hosting setup joins it as it is implemented
  # (docs/specs/NIX-AND-HOST-COMMANDS.org).
  goblins-dev = builders.mkClaudeGoblin {
    pkg = agents.claude-code;
    description = "Claude Code with the host's Nix, for developing Goblins";
    allowedPackages = tools;
    allowNix = true;
    hostCommands.enable = true;
    # Cargo and Nix fetcher caches that outlive the session (scopes.nix).
    scope = "goblins-dev";
    inherit allowedRunTargets;
  };
}
