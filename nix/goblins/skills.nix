# The Goblins skills a sandbox gets, by feature. A goblin with Nix runs
# ordinary nix commands, so it gets goblins-nix instead of the package and dev
# shell skills, whose workflows would contradict it.
{ pkgs }:
{
  nix ? false,
  # hostCommands.enable: the goblins-host skill for `goblin host run`.
  host ? false,
  worktrees ? true,
  # runtime = "boxlite": goblins-box instead of the skills for requests that a
  # box refuses.
  box ? false,
}:
let
  inherit (pkgs) lib;
  skill = name: builtins.readFile ../../skills/${name}/SKILL.md;
  common = [
    "goblins-spawn"
    "goblins-messaging"
    "goblins-raids"
    "goblins-terminals"
  ];
  requests = [
    "goblins-docker"
    "goblins-ports"
  ];
in
{
  # Mounted in every sandbox of the configuration.
  always =
    lib.genAttrs (
      common
      ++ (
        if box then
          [ "goblins-box" ]
        else
          requests ++ [ (if nix then "goblins-nix" else "goblins-packages") ]
      )
      ++ lib.optional host "goblins-host"
    ) skill
    // {
      goblins-secrets = (import ../../features/secrets { inherit pkgs; }).skill;
    }
    // lib.optionalAttrs worktrees {
      goblins-worktrees = (import ../../features/worktrees { inherit pkgs; }).skill;
    };
  # Mounted only in sandboxes launched with a dev shell.
  devShell = lib.optionalAttrs (!nix && !box) { goblins-devshell = skill "goblins-devshell"; };
  # Every skill Goblins manages, installed or not: injectedFiles cannot take
  # one of these names.
  managed = common ++ requests ++ [
    "goblins-box"
    "goblins-secrets"
    "goblins-worktrees"
    "goblins-packages"
    "goblins-devshell"
    "goblins-nix"
    "goblins-host"
  ];
}
