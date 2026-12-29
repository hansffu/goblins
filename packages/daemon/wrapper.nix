{ pkgs, ghostty-vt }:
let
  version = pkgs.lib.removeSuffix "\n" (builtins.readFile ../../VERSION);
  helper = import ../mount-helper { inherit pkgs; };
  controller = import ./. { inherit pkgs ghostty-vt; };
  supervisor = import ../supervisor-bwrap { inherit pkgs ghostty-vt; };
  secrets = (import ../../features/secrets { inherit pkgs; }).host;
  # Both launchers exec the controller directly, with the same pinned tools.
  launcher =
    fallback:
    (pkgs.writeShellScriptBin "goblins" ''
      ${fallback}
      export GOBLINS_RELEASE_VERSION=${pkgs.lib.escapeShellArg version}
      export GOBLINS_SUPERVISOR_RUNTIME=${supervisor}/bin/goblins-supervisor-bwrap
      export PATH=${pkgs.nix}/bin:$PATH
      exec ${controller}/bin/goblins "$@"
    '').overrideAttrs {
      pname = "goblins";
      inherit version;
      name = "goblins-${version}";
    };
  host = (launcher "unset GOBLINS_DEFAULT_MANIFEST").overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.installShellFiles ];
    buildCommand = old.buildCommand + ''
      ln -s ${secrets}/bin/goblins-secret "$out/bin/"
      mkdir -p "$out/share"
      cp -r --no-preserve=mode ${secrets}/share/. "$out/share/"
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
        ln -s ${secrets}/bin/goblins-secret "$out/bin/"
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
