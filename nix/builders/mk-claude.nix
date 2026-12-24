{
  pkgs,
  mkGoblin,
  commonTools,
}:
let
  claude = import ../goblins/claude { inherit pkgs; };
  # Arguments as literal template elements: their braces are text, not
  # placeholders, as in -c inline tables or --mcp-config JSON.
  literal = map (builtins.replaceStrings [ "{" "}" ] [ "{{" "}}" ]);
  agentLaunchOptions = import ./agent-launch-options.nix { inherit (pkgs) lib; };
in
{
  pkg ? pkgs.claude-code,
  binName ? "claude",
  description ? "Claude Code running in a Goblins sandbox",
  claudeConfigDir ? "$HOME/.claude",
  claudeSettings ? { },
  allowedPackages ? commonTools,
  args ? [ ],
  # Passed to mkGoblin too, which validates and records it.
  bypassPermissions ? false,
  # `goblins resume` resumes the conversation the hooks recorded. This
  # default appends to args, so it suits args made of options only: a goblin
  # whose args contain a prompt, a subcommand or -- sets its own (or null).
  resumeCommand ? literal args ++ [
    "--resume"
    "{session_id}"
  ],
  rw ? [ ],
  env ? { },
  injectedFiles ? { },
  devShellInjectedFiles ? { },
  # Your own skills: a folder of skill folders, an attribute set of skills or
  # a list of those; see "Your own skills" in docs/USAGE.org.
  skills ? { },
  # model and effort take a list of names; see agent-launch-options.nix.
  launchOptions ? { },
  ...
}@options:
let
  userSkills = claude.mkUserSkills skills;
  box = options.runtime or "bubblewrap" == "boxlite";
in
assert claude.validate {
  inherit
    claudeConfigDir
    env
    injectedFiles
    devShellInjectedFiles
    ;
  userSkillFiles = userSkills;
};
mkGoblin (
  claude.goblinOptions options
  // {
    inherit
      binName
      description
      args
      resumeCommand
      env
      ;
    integration = "claude";
    launchOptions = agentLaunchOptions "mkClaudeGoblin" {
      model = name: [
        "--model"
        name
      ];
      effort = name: [
        "--effort"
        name
      ];
    } launchOptions;
    pkg = claude.mkLauncher {
      inherit
        pkg
        binName
        bypassPermissions
        claudeConfigDir
        ;
      inherit (claude) plugin;
    };
    allowedPackages = allowedPackages ++ claude.packages;
    rw = pkgs.lib.unique (rw ++ [ claudeConfigDir ]);
    injectedFiles =
      injectedFiles
      // userSkills
      // claude.mkInjectedFiles {
        settings = claudeSettings;
        nix = options.allowNix or false;
        host = options.hostCommands.enable or false;
        worktrees = options.worktrees.enable or true;
        inherit box;
      };
    devShellInjectedFiles =
      devShellInjectedFiles // claude.devShellInjectedFiles (options.allowNix or false) box;
  }
)
