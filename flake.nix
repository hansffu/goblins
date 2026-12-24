{
  description = "Goblins: sandboxed shells with approved live Nix package grants";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # libghostty-vt 1.1.0 (tag vt-1.1.0). libghostty-vt-sys links it as
    # installed; its bindings, from the 1.0.2 headers, are a subset of the
    # stable 1.x ABI.
    ghostty.url = "github:ghostty-org/ghostty/58deb5fb92503433c9da25047f9e7932b0ef1a2c";
    # Agent packages for the demo goblins, updated daily. Not following
    # nixpkgs: this is the combination numtide builds and caches.
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs =
    {
      nixpkgs,
      ghostty,
      llm-agents,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: nixpkgs.lib.getName pkg == "claude-code";
      };
      ghostty-vt = ghostty.packages.${system}.libghostty-vt;
      goblinsLib = import ./nix/lib.nix { inherit pkgs ghostty-vt; };
      homeManagerModule = import ./nix/home-manager.nix { inherit (goblinsLib) builders; };
      # Development-only configurations: the dev shell's goblins and the
      # test suite's daemon. Users declare their own with the builders.
      demoGoblins = import ./nix/demo-goblins {
        inherit pkgs;
        inherit (goblinsLib) builders commonTools;
        agents = llm-agents.packages.${system};
      };
      demoScopes = import ./nix/demo-goblins/scopes.nix { inherit (goblinsLib.builders) mkScope; };
      demo = goblinsLib.builders.mkGoblins {
        goblins = demoGoblins;
        scopes = demoScopes;
      };
      # The demo goblins for the Python tests, whose shells start shells.
      testGoblins = goblinsLib.builders.mkGoblins {
        goblins = demoGoblins // {
          shell = import ./nix/demo-goblins/shell.nix {
            inherit pkgs;
            inherit (goblinsLib.builders) mkGoblin;
            options.allowedRunTargets = [ "shell" ];
          };
        };
        scopes = demoScopes;
      };
      # Links BoxLite. Nothing an ordinary installation holds refers to it.
      vmRunner = import ./packages/vm-runner { inherit pkgs; };
      dockerShell = import ./nix/demo-goblins/shell.nix {
        inherit pkgs;
        inherit (goblinsLib.builders) mkGoblin;
        options = {
          scope = "dev";
          docker.enable = true;
        };
      };
      # A temporary scope: its Docker data is deleted after the last member.
      devScopes.dev = goblinsLib.builders.mkScope {
        persistent = false;
        docker.enable = true;
      };
      devGoblins = goblinsLib.builders.mkGoblins {
        scopes = demoScopes // devScopes;
        editor.emacs.enable = true;
        # Worktrees of this checkout live in DIRECTORY/goblins/NAME, so a dev
        # shell launched in one evaluates with the checkout's .git.
        worktrees.directory = "$HOME/code/goblin-worktrees";
        # The shell runs in the dev scope, which its agent children join.
        goblins =
          import ./nix/demo-goblins {
            inherit pkgs;
            inherit (goblinsLib) builders commonTools;
            agents = llm-agents.packages.${system};
            agentScopes = [ "dev" ];
            agentRunTargets = [ "box-codex" ];
            codexDevices = [ "/dev/kvm" ];
          }
          // {
            shell = dockerShell;
            # Only here, because it brings BoxLite and the default image.
            box-codex = import ./nix/demo-goblins/box-codex.nix {
              inherit pkgs;
              inherit (goblinsLib) commonTools;
              inherit (goblinsLib.builders) mkCodexGoblin;
              inherit (llm-agents.packages.${system}) codex;
            };
          };
      };
      # A box for developing Goblins. A package of its own, because it holds
      # the whole dev shell.
      boxGoblins = goblinsLib.builders.mkGoblins {
        worktrees.directory = "$HOME/code/goblin-worktrees";
        goblins.box = import ./nix/demo-goblins/box.nix {
          inherit pkgs devShell;
          inherit (goblinsLib) commonTools;
          inherit (goblinsLib.builders) mkGoblin;
          sources = [
            nixpkgs
            ghostty
            llm-agents
          ];
        };
      };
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
          e.rust-mode
          e.transient
          (ghostel e)
          e.evil
          e.consult
          e.embark
          e.embark-consult
          e.marginalia
        ]);
      testGrammars = (pkgs.emacsPackagesFor pkgs.emacs-nox).treesit-grammars.with-grammars (g: [
        g.tree-sitter-markdown
        g.tree-sitter-markdown-inline
      ]);
      devShell = pkgs.mkShell {
        # Not on PATH: `just emacs` keeps running the developer's own Emacs.
        GOBLINS_TEST_GRAMMARS = "${testGrammars}/lib";
        GOBLINS_TEST_EMACS = "${testEmacs}/bin/emacs";
        buildInputs = [ ghostty-vt ];
        packages = [
          pkgs.pkg-config
          pkgs.rustc
          pkgs.cargo
          pkgs.cargo-nextest
          pkgs.rustfmt
          pkgs.clippy
          pkgs.just
          pkgs.git
          (pkgs.python3.withPackages (p: [ p.pyte p.jsonschema ]))
          pkgs.bubblewrap
          pkgs.nix
          pkgs.nixfmt
          pkgs.jq
          pkgs.nodejs
          pkgs.bashInteractive
          pkgs.fish
          pkgs.zsh
        ];
      };
    in
    {
      lib.${system} = goblinsLib;
      homeManagerModules.default = homeManagerModule;
      packages.${system} = {
        goblins = goblinsLib.builders.host;
        inherit (goblinsLib.builders.host) helper;
        # The demo goblins, for trying and testing a checkout (`just emacs-daemon`).
        # Not in the dev shell: inside a goblin, `nix develop` would put this
        # host CLI ahead of the sandbox's own `goblin`.
        dev-goblins = devGoblins;
        box-goblins = boxGoblins;
        openrpc-playground = import ./nix/openrpc-playground.nix { inherit pkgs; };
        vm-runner = vmRunner;
        box-image = vmRunner.image;
      }
      // import ./tests/fixtures.nix {
        inherit pkgs;
        inherit (goblinsLib.builders.host) helper;
      };
      checks.${system} = import ./tests/checks.nix {
        inherit
          pkgs
          goblinsLib
          homeManagerModule
          ghostty-vt
          devShell
          devGoblins
          vmRunner
          ;
        demo = testGoblins;
        agents = llm-agents.packages.${system};
      };
      formatter.${system} = pkgs.nixfmt;
      devShells.${system}.default = devShell;
      # Only validated attributes from this pinned package set are requestable.
      legacyPackages.${system} = pkgs;
    };
}
