{ pkgs }:
let
  # A command with its shell completions, from its hidden `completions`.
  command =
    name: arguments:
    (import ../../nix/builders/rust.nix (
      {
        inherit pkgs;
        nativeBuildInputs = [ pkgs.installShellFiles ];
      }
      // arguments
    )).overrideAttrs
      (old: {
        postInstall = old.postInstall + ''
          for shell in bash fish zsh; do
            "$out/bin/${name}" completions "$shell" > "${name}.$shell"
          done
          installShellCompletion --bash --name ${name} ${name}.bash
          installShellCompletion --fish --name ${name}.fish ${name}.fish
          installShellCompletion --zsh --name _${name} ${name}.zsh
        '';
      });
in
{
  skill = builtins.readFile ./SKILL.md;
  # goblin-secret, in every sandbox.
  package = command "goblin-secret" {
    package = "goblin-secret";
    source = ./cli;
    libs = [
      ../../libs/api
      ../../libs/jsonrpc
    ];
  };
  # goblins-secret, beside the host's goblins. It runs the human's own gpg.
  host = command "goblins-secret" {
    package = "goblins-secrets";
    source = ./src;
    libs = [
      ../worktrees/src
      ../worktrees/metadata.rs
      ../../libs/runtime
      ../../libs/api
      ../../libs/jsonrpc
      ../../libs/unix
    ];
  };
}
