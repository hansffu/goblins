# Internal Claude Code setup; the public constructor only composes these pieces.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Claude's inbox wakeups and activity: the launcher, hooks, monitor and mod use it.
  adapter = import ../../../packages/adapter-claude { inherit pkgs; };
  hooks = import ./hooks.nix { inherit pkgs adapter; };
  plugin = import ./plugin.nix { inherit pkgs adapter; };
  skills = import ../skills.nix { inherit pkgs; };
  userSkills = import ../user-skills.nix { inherit pkgs; };
  skillFile = name: "claude-code/.claude/skills/${name}/SKILL.md";
  skillFiles = lib.mapAttrs' (name: text: lib.nameValuePair (skillFile name) text);
  managedFiles = [ "claude-code/managed-settings.json" ] ++ map skillFile (skills { }).managed;
  runtimeDirectory =
    path:
    assert lib.assertMsg (builtins.isString path)
      "mkClaudeGoblin: claudeConfigDir must be a runtime path string";
    let
      prefixes = [
        "$HOME/"
        "\${HOME}/"
        "~/"
      ];
      prefix = lib.findFirst (candidate: lib.hasPrefix candidate path) null prefixes;
    in
    assert lib.assertMsg (
      path != "" && (lib.hasPrefix "/" path || prefix != null)
    ) "mkClaudeGoblin: claudeConfigDir must be absolute or start with ~/ or $HOME/";
    if prefix != null then
      ''"$HOME"/${lib.escapeShellArg (lib.removePrefix prefix path)}''
    else
      lib.escapeShellArg path;
in
{
  # `goblins-claude status` and `pause` on PATH.
  packages = [
    hooks.package
    adapter
  ];
  inherit plugin;
  inherit runtimeDirectory;
  mkLauncher = import ./launcher.nix { inherit pkgs runtimeDirectory adapter; };
  mkInjectedFiles =
    {
      settings,
      native ? true,
      nix,
      host,
      worktrees,
      box,
    }:
    let
      selected = skills {
        inherit
          nix
          host
          worktrees
          box
          ;
      };
    in
    {
      "claude-code/managed-settings.json" =
        (pkgs.formats.json { }).generate "goblins-claude-settings.json"
          (
            settings
            // {
              # The dev shell skill is mounted only in dev shell sandboxes.
              skillOverrides =
                (settings.skillOverrides or { })
                // lib.mapAttrs (_: _: "on") (selected.always // selected.devShell);
            }
            // lib.optionalAttrs native { hooks = hooks.mkHooks (settings.hooks or { }); }
          );
    }
    // skillFiles selected.always;
  # Your own skills (`skills`), as injectedFiles.
  mkUserSkills = userSkills "mkClaudeGoblin" {
    directory = "claude-code/.claude/skills";
    agentsFolder = false;
  };
  devShellInjectedFiles = nix: box: skillFiles (skills { inherit nix box; }).devShell;

  goblinOptions =
    options:
    builtins.removeAttrs options [
      "protocol"
      "acpPkg"
      "acp"
      "skills"
      "claudeConfigDir"
      "claudeSettings"
    ];
  validate =
    {
      claudeConfigDir,
      env,
      injectedFiles,
      devShellInjectedFiles,
      userSkillFiles,
    }:
    assert lib.assertMsg (
      !(env ? CLAUDE_CONFIG_DIR)
    ) "mkClaudeGoblin: use claudeConfigDir instead of env.CLAUDE_CONFIG_DIR";
    assert lib.assertMsg (
      lib.intersectLists managedFiles (
        builtins.attrNames injectedFiles ++ builtins.attrNames devShellInjectedFiles
      ) == [ ]
    ) "mkClaudeGoblin: injectedFiles cannot replace the Goblins Claude settings or skills";
    # A skill file would silently replace an injectedFiles entry of the same name.
    assert lib.assertMsg (
      lib.intersectLists (builtins.attrNames userSkillFiles) (
        builtins.attrNames injectedFiles ++ builtins.attrNames devShellInjectedFiles
      ) == [ ]
    ) "mkClaudeGoblin: skills and injectedFiles cannot name the same file";
    builtins.seq (runtimeDirectory claudeConfigDir) true;
}
