{
  pkgs,
  ghostty-vt,
  goblins,
  configurations,
  scopes ? { },
  editor ? null,
  worktrees ? { },
}:
let
  inherit (pkgs) lib;
  helper = import ../mount-helper { inherit pkgs; };
  controller = import ./. { inherit pkgs ghostty-vt; };
  supervisor = import ../supervisor-bwrap { inherit pkgs ghostty-vt; };
  # Paths that depend on the Goblins package, not on the goblin.
  prepare =
    configuration:
    configuration
    // {
      bwrap = "${pkgs.bubblewrap}/bin/bwrap";
      pasta = "${pkgs.passt}/bin/pasta";
      helper = "${helper}/bin/goblins-mount-helper";
      # Resolve approved attributes directly from our pinned nixpkgs source.
      flake = "path:${pkgs.path}";
      nixpkgs = "${pkgs.path}";
    };
  # The daemon reads the manifest with this limit.
  maxManifestBytes = 1024 * 1024;
  manifest = builtins.toJSON {
    api = 5;
    helper_api = 6;
    inherit scopes editor worktrees;
    goblins = lib.mapAttrs (
      _: configuration:
      prepare configuration
      // {
        scopes = lib.mapAttrs (_: prepare) (configuration.scopes or { });
      }
    ) configurations;
  };
  config =
    assert lib.assertMsg (builtins.stringLength manifest <= maxManifestBytes)
      "mkGoblins: the configuration manifest exceeds the daemon's 1 MiB limit (${toString (builtins.stringLength manifest)} bytes)";
    pkgs.writeText "goblins-config.json" manifest;
  package =
    (pkgs.writeShellScriptBin "goblins" ''
      export GOBLINS_SUPERVISOR_RUNTIME=${supervisor}/bin/goblins-supervisor-bwrap
      export PATH=${pkgs.nix}/bin:$PATH
      exec ${controller}/bin/goblins --runtime ${config} "$@"
    '').overrideAttrs
      (old: {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.installShellFiles ];
        buildCommand = old.buildCommand + ''
          for shell in bash fish zsh; do
            ${controller}/bin/goblins --runtime ${config} completions "$shell" > "goblins.$shell"
          done
          installShellCompletion --bash --name goblins goblins.bash
          installShellCompletion --fish --name goblins.fish goblins.fish
          installShellCompletion --zsh --name _goblins goblins.zsh
        '';
      });
in
package // { inherit config goblins helper supervisor; }
