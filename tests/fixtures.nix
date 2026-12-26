{
  pkgs,
  helper,
}:
let
  prototype = import ./path-grants { inherit helper; };
in
{
  # Retain the already-realized mount gate and runtime-dependency fixtures.
  runtime = pkgs.writeText "goblins-runtime.json" (
    builtins.toJSON {
      shell = "${pkgs.bashInteractive}/bin/bash";
      posix_shell = "${pkgs.bashInteractive}/bin/bash";
      flake = "path:${pkgs.path}";
      nixpkgs = "${pkgs.path}";
      client_package = import ../packages/sandbox-cli { inherit pkgs; };
      # Duplicate Bash commands must coexist just as they do on a Nix shell PATH.
      initial_packages = [
        pkgs.python3
        pkgs.bashInteractive
        pkgs.bashNonInteractive
      ];
      python = "${pkgs.python3}/bin/python3";
      helper = "${helper}/bin/goblins-mount-helper";
      prototype = "${prototype}/bin/goblins-mount-helper";
      bwrap = "${pkgs.bubblewrap}/bin/bwrap";
    }
  );
  inherit (pkgs)
    nix
    jq
    hello
    tree
    cowsay
    ;
  # Its closure holds an output that is itself a symlink to a directory,
  # as Chromium's sandbox output is in mermaid-cli's closure.
  symlink-tool =
    let
      target = pkgs.writeScriptBin "symlink-target" ''
        #!${pkgs.dash}/bin/dash
        printf '%s\n' symlink-output-ok
      '';
      linked = pkgs.runCommand "goblins-symlink-output" { } "ln -s ${target} $out";
    in
    pkgs.writeScriptBin "symlink-tool" ''
      #!${pkgs.dash}/bin/dash
      exec ${linked}/bin/symlink-target
    '';
}
