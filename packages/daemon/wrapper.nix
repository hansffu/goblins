{ pkgs, ghostty-vt }:
let
  helper = import ../mount-helper { inherit pkgs; };
  controller = import ./. { inherit pkgs ghostty-vt; };
  supervisor = import ../supervisor-bwrap { inherit pkgs ghostty-vt; };
  # Both launchers exec the controller directly, with the same pinned tools.
  launcher =
    fallback:
    pkgs.writeShellScriptBin "goblins" ''
      ${fallback}
      export GOBLINS_SUPERVISOR_RUNTIME=${supervisor}/bin/goblins-supervisor-bwrap
      export PATH=${pkgs.nix}/bin:$PATH
      exec ${controller}/bin/goblins "$@"
    '';
  host = (launcher "unset GOBLINS_DEFAULT_MANIFEST").overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.installShellFiles ];
    buildCommand = old.buildCommand + ''
      for shell in bash fish zsh; do
        ${controller}/bin/goblins completions "$shell" > "goblins.$shell"
      done
      installShellCompletion --bash --name goblins goblins.bash
      installShellCompletion --fish --name goblins.fish goblins.fish
      installShellCompletion --zsh --name _goblins goblins.zsh
    '';
  });
  withManifest =
    config:
    (launcher "export GOBLINS_DEFAULT_MANIFEST=${config}").overrideAttrs (old: {
      buildCommand = old.buildCommand + ''
        ln -s ${host}/share "$out/share"
      '';
    });
in
host
// {
  inherit
    controller
    helper
    supervisor
    withManifest
    ;
}
