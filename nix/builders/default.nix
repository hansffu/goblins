{ pkgs, ghostty-vt }:
let
  commonTools = import ./common-tools.nix { inherit pkgs; };
  mkGoblin = import ./mk-goblin.nix { inherit pkgs commonTools; };
in
{
  inherit mkGoblin;
  mkGoblins = import ./mk-goblins.nix { inherit pkgs ghostty-vt; };
  mkScope = import ./mk-scope.nix { inherit pkgs; };
  mkCodexGoblin = import ./mk-codex.nix { inherit pkgs mkGoblin commonTools; };
  mkClaudeGoblin = import ./mk-claude.nix { inherit pkgs mkGoblin commonTools; };
}
