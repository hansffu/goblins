# Internal Codex setup; the public constructor only composes these pieces.
{ pkgs }:
let
  inherit (pkgs) lib;
  skills = import ../skills.nix { inherit pkgs; };
  userSkills = import ../user-skills.nix { inherit pkgs; };
  skillFile = name: "codex/skills/${name}/SKILL.md";
  skillFiles = lib.mapAttrs' (name: text: lib.nameValuePair (skillFile name) text);
  managedFiles = [ "codex/config.toml" ] ++ map skillFile (skills { }).managed;
  # Only Codex goblins carry the adapter: it is part of their launcher.
  adapter = import ../../../packages/adapter-codex { inherit pkgs; };
  runtimeDirectory =
    path:
    assert lib.assertMsg (builtins.isString path)
      "mkCodexGoblin: codexConfigDir must be a runtime path string";
    let
      # Credentials stay outside the store. Expand HOME/tilde only at launch.
      prefixes = [
        "$HOME/"
        "\${HOME}/"
        "~/"
      ];
      prefix = lib.findFirst (prefix: lib.hasPrefix prefix path) null prefixes;
    in
    assert lib.assertMsg (
      path != "" && (lib.hasPrefix "/" path || prefix != null)
    ) "mkCodexGoblin: codexConfigDir must be absolute or start with ~/ or $HOME/";
    if prefix != null then
      ''"$HOME"/${lib.escapeShellArg (lib.removePrefix prefix path)}''
    else
      lib.escapeShellArg path;
in
{
  packages = [ pkgs.fish ];
  inherit runtimeDirectory;
  mkLauncher = import ./launcher.nix { inherit pkgs runtimeDirectory adapter; };
  mkInjectedFiles =
    {
      settings,
      nix,
      host,
      worktrees,
      box,
    }:
    {
      "codex/config.toml" = (pkgs.formats.toml { }).generate "goblins-codex.toml" settings;
    }
    // skillFiles
      (skills {
        inherit
          nix
          host
          worktrees
          box
          ;
      }).always;
  # Your own skills (`skills`), as injectedFiles.
  mkUserSkills = userSkills "mkCodexGoblin" {
    directory = "codex/skills";
    agentsFolder = true;
  };
  devShellInjectedFiles = nix: box: skillFiles (skills { inherit nix box; }).devShell;

  # Preserve ordinary mkGoblin options, including ones added in the future.
  goblinOptions =
    options:
    builtins.removeAttrs options [
      "protocol"
      "acpPkg"
      "acp"
      "skills"
      "codexConfigDir"
      "codexSettings"
      "filterUnavailableMcp"
    ];
  validate =
    {
      pkg,
      codexConfigDir,
      env,
      injectedFiles,
      devShellInjectedFiles,
      userSkillFiles,
    }:
    assert lib.assertMsg (
      !(pkg ? version) || lib.versionAtLeast pkg.version "0.163.0"
    ) "mkCodexGoblin: Codex 0.163.0 or later is required for the App Server adapter";
    assert lib.assertMsg (
      !(env ? CODEX_HOME)
    ) "mkCodexGoblin: use codexConfigDir instead of env.CODEX_HOME";
    assert lib.assertMsg (
      lib.intersectLists managedFiles (
        builtins.attrNames injectedFiles ++ builtins.attrNames devShellInjectedFiles
      ) == [ ]
    ) "mkCodexGoblin: injectedFiles cannot replace the Goblins Codex config or skill";
    # A skill file would silently replace an injectedFiles entry of the same name.
    assert lib.assertMsg (
      lib.intersectLists (builtins.attrNames userSkillFiles) (
        builtins.attrNames injectedFiles ++ builtins.attrNames devShellInjectedFiles
      ) == [ ]
    ) "mkCodexGoblin: skills and injectedFiles cannot name the same file";
    builtins.seq (runtimeDirectory codexConfigDir) true;
}
