{ pkgs }:
let
  command = import ../../nix/builders/rust.nix {
    inherit pkgs;
    package = "goblin-worktree";
    source = ./cli;
    libs = [
      ./metadata.rs
      ../../libs/api
      ../../libs/jsonrpc
      ../../libs/unix
    ];
    nativeBuildInputs = [ pkgs.installShellFiles ];
  };
in
{
  skill = builtins.readFile ./SKILL.md;
  package = command.overrideAttrs (old: {
    postInstall = old.postInstall + ''
      for shell in bash fish zsh; do
        "$out/bin/goblin-worktree" --completions "$shell" > "goblin-worktree.$shell"
      done
      installShellCompletion --bash --name goblin-worktree goblin-worktree.bash
      installShellCompletion --fish --name goblin-worktree.fish goblin-worktree.fish
      installShellCompletion --zsh --name _goblin-worktree goblin-worktree.zsh
    '';
  });
}
