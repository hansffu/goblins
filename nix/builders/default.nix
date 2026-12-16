{ pkgs, ghostty-vt }:
let
  host = import ../../packages/daemon/wrapper.nix { inherit pkgs ghostty-vt; };
  mkGoblinsManifest = import ./mk-goblins-manifest.nix {
    inherit pkgs;
    inherit (host) helper;
  };
  commonTools = import ./common-tools.nix { inherit pkgs; };
  mkGoblin = import ./mk-goblin.nix { inherit pkgs commonTools; };
in
{
  inherit mkGoblin mkGoblinsManifest host;
  mkGoblins = import ./mk-goblins.nix { inherit host mkGoblinsManifest; };
  mkScope = import ./mk-scope.nix { inherit pkgs; };
  mkCodexGoblin = import ./mk-codex.nix { inherit pkgs mkGoblin commonTools; };
  mkClaudeGoblin = import ./mk-claude.nix { inherit pkgs mkGoblin commonTools; };
}
