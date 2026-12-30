# The development shell. GitHub Actions caches it by this file and flake.lock, so
# it must depend on nothing else: it takes only flake inputs and reads no other
# file.
{ nixpkgs, ghostty }:
let
  system = "x86_64-linux";
  pkgs = import nixpkgs { inherit system; };
  # The demo runs the developer's Emacs, which may use a different bytecode
  # version. Supply only source as a fallback for optional viewer packages.
  viewerSources =
    let
      e = pkgs.emacsPackagesFor pkgs.emacs-nox;
    in
    pkgs.runCommand "goblins-viewer-elisp" { } ''
      mkdir "$out"
      for package in ${e.agent-shell} ${e.shell-maker} ${e.acp}; do
        ln -s "$package"/share/emacs/site-lisp/elpa/*/*.el "$out/"
      done
    '';
  # The Emacs the tests run, with the packages the Emacs code and its
  # optional integrations need, so no test depends on a local Emacs.
  testEmacs =
    let
      # Bridged terminals and snapshot restore need Ghostel 0.65 or
      # later, newer than nixpkgs' package. It bundles libghostty-vt
      # 1.0.2, whose snapshot format is that of the supervisor's 1.1.0.
      ghostel =
        e:
        e.ghostel.overrideAttrs (
          final: _: {
            version = "0.68.0";
            src = pkgs.fetchFromGitHub {
              owner = "dakra";
              repo = "ghostel";
              tag = "v${final.version}";
              hash = "sha256-HkvBuLGQIayE97UHECIAlcyXiCeR46DegN45wsnWieo=";
            };
            zig = pkgs.zig_0_17;
            zigDeps = final.zig.fetchDeps {
              inherit (final) src pname version;
              fetchAll = true;
              hash = "sha256-3pDE8/KCzHR08VqAHJR6rdMOGARCyH0tc5UTOeCvs14=";
            };
          }
        );
    in
    (pkgs.emacsPackagesFor pkgs.emacs-nox).emacsWithPackages (e: [
      e.magit-section
      e.markdown-mode
      e.agent-shell
      e.shell-maker
      e.rust-mode
      e.transient
      (ghostel e)
      e.evil
      e.evil-collection
      e.consult
      e.embark
      e.embark-consult
      e.marginalia
    ]);
  testGrammars = (pkgs.emacsPackagesFor pkgs.emacs-nox).treesit-grammars.with-grammars (g: [
    g.tree-sitter-markdown
    g.tree-sitter-markdown-inline
  ]);
in
pkgs.mkShell {
  # Not on PATH: `just emacs` keeps running the developer's own Emacs.
  GOBLINS_TEST_GRAMMARS = "${testGrammars}/lib";
  GOBLINS_ACP_ELISP = viewerSources;
  GOBLINS_TEST_EMACS = "${testEmacs}/bin/emacs";
  buildInputs = [ ghostty.packages.${system}.libghostty-vt ];
  packages = [
    pkgs.pkg-config
    pkgs.rustc
    pkgs.cargo
    pkgs.cargo-nextest
    pkgs.rustfmt
    pkgs.clippy
    pkgs.just
    pkgs.git
    (pkgs.python3.withPackages (p: [
      p.pyte
      p.jsonschema
    ]))
    pkgs.bubblewrap
    pkgs.nix
    pkgs.nixfmt
    pkgs.jq
    pkgs.nodejs
    pkgs.bashInteractive
    pkgs.fish
    pkgs.zsh
  ];
  # In a box for the tests (nix/demo-goblins/test-box.nix): its shared folders
  # have no file locks and its /tmp is in memory. A short TMPDIR, because the
  # paths of the tests' sockets must stay below 108 characters.
  shellHook = ''
    if [ -n "''${GOBLINS_TEST_BOX-}" ]; then
      export CARGO_TARGET_DIR=$HOME/target GOBLINS_TEST_CACHE=$HOME/test-cache TMPDIR=$HOME/tmp
      # For its processors and memory.
      export GOBLINS_TEST_JOBS=4
      mkdir -p "$TMPDIR"
    fi
  '';
}
