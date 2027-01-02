{
  pkgs,
  goblinsLib,
  homeManagerModule,
  ghostty-vt,
  agents,
  devShell,
  # The BoxLite runner, with its default image.
  vmRunner,
}:
let
  inherit (goblinsLib.builders)
    mkGoblin
    mkClaudeGoblin
    mkGoblins
    mkScope
    ;
  mkCodexGoblin = options: goblinsLib.builders.mkCodexGoblin ({ pkg = agents.codex; } // options);
  base = {
    pkg = pkgs.bashInteractive;
    binName = "bash";
  };
  configured = mkGoblins {
    goblins = {
      fishy = mkGoblin {
        pkg = pkgs.fish;
        binName = "fish";
        args = [
          "--no-config"
          "--interactive"
        ];
        allowedPackages = [ pkgs.coreutils ];
        env.GOBLIN_MARKER = "literal $HOME $(false)";
        allowedRunTargets = [
          "fishy"
          "utility"
        ];
      };
      utility = mkGoblin (
        base
        // {
          args = [
            "--noprofile"
            "--norc"
            "-i"
          ];
          allowedPackages = [
            pkgs.coreutils
            pkgs.tree
          ];
          env = {
            GOBLIN_MARKER = "utility";
            PS1 = "utility> ";
          };
          allowedRunTargets = [ ];
        }
      );
    };
  };
  legacyBoxImage = vmRunner.makeImage {
    extraCommands = ''
      chmod -R u+w usr/libexec
      rm -r usr/libexec
      # Without a newline at the end, which the contract allows.
      for file in etc/passwd etc/group; do
        printf %s "$(cat $file)" > file
        mv file $file
      done
    '';
  };
  brokenBoxImage = vmRunner.makeImage {
    extraCommands = ''
      chmod u+w bin nix/store
      rm bin/mount
      mv etc/passwd etc/real-passwd
      ln -s real-passwd etc/passwd
      mkdir nix/store/00000000000000000000000000000000-unregistered
      chmod u+w usr/libexec/goblins
      rm usr/libexec/goblins/newgidmap
      ln -s passwd etc/subuid
    '';
  };
  rejected = configuration: !(builtins.tryEval (mkGoblins configuration).config.drvPath).success;
  invalid = [
    # Each configuration within 16 KiB, together over 256 KiB.
    {
      goblins = pkgs.lib.genAttrs (map (i: "g${toString i}") (pkgs.lib.range 1 20)) (
        _: mkGoblin (base // { launchOptions = largeLaunchOptions 3; })
      );
    }
    { goblins = { }; }
    {
      editor.vim.enable = true;
      goblins.shell = mkGoblin base;
    }
    {
      editor.emacs.enable = "yes";
      goblins.shell = mkGoblin base;
    }
    { goblins.bad = pkgs.hello; }
    { goblins."../bad" = mkGoblin base; }
    {
      docker.scopes = [ "work" ];
      goblins.shell = mkGoblin base;
    }
    {
      scopes."../bad" = mkScope { };
      goblins.shell = mkGoblin base;
    }
    {
      scopes.work = { };
      goblins.shell = mkGoblin base;
    }
    { goblins.shell = mkGoblin (base // { scope = "missing"; }); }
    {
      scopes.work = mkScope { };
      goblins.shell = mkGoblin (base // { allowedScopes = [ "missing" ]; });
    }
    {
      scopes.work = mkScope { };
      goblins.shell = mkGoblin (
        base
        // {
          scope = "work";
          scopeStorage.cache = "/var/cache/x";
        }
      );
    }
    {
      scopes.work = mkScope { storage.cache = { }; };
      goblins.shell = mkGoblin (
        base
        // {
          allowedScopes = [ "work" ];
          scopeStorage.cache = "/var/cache/x";
        }
      );
    }
    {
      scopes.work = mkScope { };
      goblins = {
        online = mkGoblin (base // { scope = "work"; });
        offline = mkGoblin (
          base
          // {
            scope = "work";
            allowedDomains = [ ];
          }
        );
      };
    }
    {
      scopes.work = mkScope { ports.requests = true; };
      goblins.shell = mkGoblin (base // { scope = "work"; });
    }
    {
      scopes.work = mkScope { ports.forward = [ "0" ]; };
      goblins.shell = mkGoblin (base // { scope = "work"; });
    }
    {
      scopes.work = mkScope { docker.enable = true; };
      goblins = {
        plain = mkGoblin (base // { scope = "work"; });
        nix = mkGoblin (
          base
          // {
            scope = "work";
            allowNix = true;
          }
        );
      };
    }
  ]
  ++ [
    { goblins.shell = mkGoblin (base // { allowedRunTargets = [ "missing" ]; }); }
    # Over the bound: 65 declared goblins, or a name longer than 64 characters.
    (
      let
        names = map (i: "g${toString i}") (pkgs.lib.range 1 65);
      in
      {
        goblins = pkgs.lib.genAttrs names (_: mkGoblin (base // { allowedRunTargets = names; }));
      }
    )
    {
      goblins = {
        shell = mkGoblin (base // { allowedRunTargets = [ (pkgs.lib.fixedWidthString 65 "x" "") ]; });
        ${pkgs.lib.fixedWidthString 65 "x" ""} = mkGoblin base;
      };
    }
  ]
  ++ [
    { goblins.shell = mkGoblin (base // { docker.enable = true; }); }
    {
      scopes.work = mkScope { };
      goblins.shell = mkGoblin (
        base
        // {
          scope = "work";
          docker.enable = true;
        }
      );
    }
  ]
  ++
    map
      (options: {
        scopes.work = mkScope options;
        goblins.shell = mkGoblin (base // { scope = "work"; });
      })
      [
        { namespaces.net.enable = false; }
        { namespaces.pid.enable = "yes"; }
        { persistent = "yes"; }
        { storage.cache = "/var/cache"; }
        { storage.cache.path = "relative"; }
        { storage.cache.path = "$OTHER/cache"; }
        { storage.cache.mode = "ro"; }
        { storage."../bad" = { }; }
        { docker.unknown = true; }
        { ports.reverse = "5432"; }
        { ports.reverse = [ "0:5432" ]; }
        { ports.reverse = [ "5432:0" ]; }
        { ports.reverse = [ "127.0.0.1:15432:5432" ]; }
        { ports.reverse = [ "5432/udp" ]; }
        {
          ports = {
            forward = map (i: toString (10000 + i)) (pkgs.lib.range 1 32);
            reverse = map (i: toString (20000 + i)) (pkgs.lib.range 1 33);
          };
        }
        { defaults.args = [ ]; }
        { defaults.allowedDomains = [ ]; }
      ]
  ++ map (options: { goblins.bad = mkGoblin (base // options); }) [
    { binName = "../bash"; }
    # The supervisor's limit of 128 injected files.
    { injectedFiles = pkgs.lib.genAttrs (map (i: "f${toString i}") (pkgs.lib.range 1 129)) (_: "x"); }
    { description = ""; }
    { description = "two\nlines"; }
    { description = 1; }
    { allowNix = "yes"; }
    {
      allowNix = true;
      allowedDomains = [ ];
    }
    { docker.enable = "yes"; }
    { hostCommands.enable = "yes"; }
    { hostCommands.unknown = true; }
    { ports.forward = "3000"; }
    { ports.forward = [ "3000/udp" ]; }
    { ports.forward = [ "0" ]; }
    { ports.forward = [ "8080:0" ]; }
    { ports.forward = [ "70000" ]; }
    { ports.forward = [ "999.1.1.1:80:3000" ]; }
    { ports.forward = [ "[1:2:3]:80:3000" ]; }
    { ports.forward = [ "[192.0.2.1::]:8080:3000" ]; }
    { ports.requests = "no"; }
    { ports.reverse = "5432"; }
    { ports.reverse = [ "0:5432" ]; }
    { ports.reverse = [ "5432:0" ]; }
    { ports.reverse = [ "0" ]; }
    { ports.reverse = [ "127.0.0.1:15432:5432" ]; }
    { ports.reverse = [ "5432/udp" ]; }
    # At most 64 mappings, forwards and reverses together.
    {
      ports = {
        forward = map (i: toString (10000 + i)) (pkgs.lib.range 1 32);
        reverse = map (i: toString (20000 + i)) (pkgs.lib.range 1 33);
      };
    }
    { docker.unknown = true; }
    { docker.defaultScope = "work"; }
    { docker.allowedScopes = [ "work" ]; }
    { scope = "../bad"; }
    {
      allowedScopes = [
        "work"
        "work"
      ];
    }
    { scopeStorage.cache = "relative"; }
    { scopeStorage.cache = "/nix/store/x"; }
    { scopeStorage.cache = "/run/goblins/x"; }
    {
      scopeStorage = {
        a = "/var/cache/x";
        b = "/var/cache/x";
      };
    }
    { allowedDomains = "open"; }
    { allowedDomains = [ "example.com" ]; }
    { allowedDevices = "/dev/kvm"; }
    { allowedDevices = [ 1 ]; }
    { allowedDevices = [ "/dev/../etc/passwd" ]; }
    { allowedDevices = [ "/devx/kvm" ]; }
    { ro = "/etc"; }
    { rw = [ 1 ]; }
    { args = "-i"; }
    { env.PATH = "/host/bin"; }
    { env.BAD = 1; }
    { injectedFiles = [ ]; }
    { injectedFiles."../escape" = "bad"; }
    { injectedFiles."/etc/absolute" = "bad"; }
    { injectedFiles."codex/config.toml" = 1; }
    { devShellInjectedFiles = [ ]; }
    { devShellInjectedFiles."../escape" = "bad"; }
    {
      injectedFiles."same.conf" = "a";
      devShellInjectedFiles."same.conf" = "b";
    }
    { allowedRunTargets = "bad"; }
    { allowedRunTargets = null; }
    { bypassPermissions = "yes"; }
    # A plain goblin has no agent prompts to bypass.
    { bypassPermissions = true; }
    {
      allowedRunTargets = [
        "bad"
        "bad"
      ];
    }
    { allowedRunTargets = [ "../bad" ]; }
    { allowedRunTargets = [ 1 ]; }
    { resumeCommand = "--resume {session_id}"; }
    { resumeCommand = [ 1 ]; }
    { resumeCommand = [ "{Session}" ]; }
    { resumeCommand = [ "{unclosed" ]; }
    { resumeCommand = [ "lone}" ]; }
    { resumeCommand = [ "{session-id}" ]; }
    { resumeCommand = [ "{}" ]; }
    { resumeCommand = [ "{{a}" ]; }
    { resumeCommand = [ "{${pkgs.lib.fixedWidthString 33 "x" ""}}" ]; }
    { resumeCommand = [ "{attach.pid}" ]; }
    { onAttach = [ "client" ]; }
    { onAttach.command = [ ]; }
    { onAttach.command = [ "{attach.other}" ]; }
    { onAttach.command = [ "{Bad}" ]; }
    {
      onAttach = {
        command = [ "client" ];
        timeout = 0;
      };
    }
    {
      onAttach = {
        command = [ "client" ];
        waitFor = [ "attach.pid" ];
      };
    }
    {
      onAttach = {
        command = [ "client" ];
        unknown = true;
      };
    }
    { onDetach = [ "stop" ]; }
    {
      onAttach.command = [ "client" ];
      onDetach = [ ];
    }
    { features = [ ]; }
    { features.dummy = true; }
    { launchOptions = [ ]; }
    { launchOptions.mode = [ "fast" ]; }
    { launchOptions.mode.choices = { }; }
    { launchOptions.mode.choices.fast = { }; }
    { launchOptions.mode.choices.fast.args = [ ]; }
    { launchOptions.mode.choices.fast.args = [ 1 ]; }
    { launchOptions.mode.choices.fast.args = [ "--" ]; }
    { launchOptions.mode.choices.fast.args = [ (pkgs.lib.fixedWidthString 257 "x" "") ]; }
    { launchOptions.mode.choices.fast.args = pkgs.lib.genList (_: "x") 17; }
    {
      launchOptions.mode.choices.fast = {
        args = [ "--fast" ];
        env.X = "1";
      };
    }
    {
      launchOptions.mode = {
        choices.fast.args = [ "--fast" ];
        default = "fast";
      };
    }
    { launchOptions.mode.choices."a=b".args = [ "x" ]; }
    { launchOptions.mode.choices."a\"b".args = [ "x" ]; }
    { launchOptions.mode.choices.".hidden".args = [ "x" ]; }
    { launchOptions.mode.choices.${pkgs.lib.fixedWidthString 65 "x" ""}.args = [ "x" ]; }
    { launchOptions."1mode".choices.fast.args = [ "x" ]; }
    { launchOptions."mo.de".choices.fast.args = [ "x" ]; }
    { launchOptions.${pkgs.lib.fixedWidthString 33 "x" ""}.choices.fast.args = [ "x" ]; }
    {
      launchOptions.mode = {
        description = "two\nlines";
        choices.fast.args = [ "x" ];
      };
    }
    { launchOptions.mode.choices.fast.description = pkgs.lib.fixedWidthString 201 "x" ""; }
    {
      launchOptions = pkgs.lib.genAttrs (map (i: "o${toString i}") (pkgs.lib.range 1 17)) (_: {
        choices.a.args = [ "x" ];
      });
    }
    {
      launchOptions.mode.choices = pkgs.lib.genAttrs (map (i: "c${toString i}") (pkgs.lib.range 1 65)) (_: {
        args = [ "x" ];
      });
    }
    # Chosen arguments follow args, so no terminator before them.
    {
      args = [ "--" ];
      launchOptions.mode.choices.fast.args = [ "--fast" ];
    }
    { runtime = "docker"; }
    { boxlite.cpus = 2; }
    { boxlite.docker = true; }
    # Within every per-item bound, but over 16 KiB in the manifest.
    { launchOptions = largeLaunchOptions 16; }
  ]
  ++ map (options: { goblins.bad = mkGoblin (base // { runtime = "boxlite"; } // options); }) [
    { boxlite.unknown = 1; }
    { boxlite.image = "relative"; }
    { boxlite.cpus = 0; }
    { boxlite.cpus = 17; }
    { boxlite.cpus = "2"; }
    { boxlite.memoryMiB = 100; }
    { boxlite.diskGB = 0; }
    { boxlite.docker = "yes"; }
    { boxlite.nestedVirtualization = "yes"; }
    { boxlite.hostNixCache = "yes"; }
    {
      boxlite.docker = true;
      env.DOCKER_HOST = "tcp://192.0.2.1:2375";
    }
    {
      boxlite.docker = true;
      env.DOCKER_CONTEXT = "remote";
    }
    { allowNix = true; }
    { allowedDevices = [ "/dev/kvm" ]; }
    { allowedDomains = [ ]; }
    { hostCommands.enable = true; }
    { ports.forward = [ "8080" ]; }
    { ports.reverse = [ "5432" ]; }
  ]
  ++
    map
      (options: {
        scopes.work = mkScope { docker.enable = true; };
        goblins.bad = mkGoblin (base // { runtime = "boxlite"; } // options);
      })
      [
        {
          scope = "work";
          docker.enable = true;
        }
        # Its own devices are refused, unlike the scope's.
        {
          scope = "work";
          allowedDevices = [ "/dev/kvm" ];
        }
      ]
  # Over the daemon's 1 MiB manifest limit.
  ++ [
    {
      goblins.big = mkGoblin (
        base
        // {
          env.BIG = builtins.concatStringsSep "" (
            builtins.genList (_: pkgs.lib.fixedWidthString 1024 "x" "") 1025
          );
        }
      );
    }
  ];
  # COUNT options of 64 choices with a 40-byte argument each, about 3.9 KiB
  # per option in the manifest.
  largeLaunchOptions =
    count:
    pkgs.lib.genAttrs (map (i: "o${toString i}") (pkgs.lib.range 1 count)) (_: {
      choices = pkgs.lib.genAttrs (map (i: "c${toString i}") (pkgs.lib.range 1 64)) (_: {
        args = [ (pkgs.lib.fixedWidthString 40 "x" "") ];
      });
    });
  # Two packages providing the same command (tests/test_packages.py).
  firstTool = pkgs.writeShellScriptBin "goblins-dup" "echo first";
  secondTool = pkgs.writeShellScriptBin "goblins-dup" "echo second";
  # A split-output package: its command in bin, its library's .pc file in dev.
  splitTool =
    pkgs.runCommand "goblins-split"
      {
        outputs = [
          "out"
          "bin"
          "dev"
        ];
      }
      ''
        mkdir -p $out $bin/bin $dev/lib/pkgconfig
        printf '#!${pkgs.bash}/bin/bash\necho split-ok\n' > $bin/bin/goblins-split
        chmod +x $bin/bin/goblins-split
        printf 'Name: goblins-split\nDescription: Goblins split-output fixture\nVersion: 1\n' \
          > $dev/lib/pkgconfig/goblins-split.pc
      '';
  # The record mkGoblin writes, with and without allowNix and docker.enable,
  # and with scope defaults merged.
  recordGoblins = mkGoblins {
    scopes.work = mkScope {
      docker.enable = true;
      defaults.allowedPackages = [ firstTool ];
      defaults.allowedDevices = [
        "/dev/kvm"
        "/dev/dri/renderD128"
      ];
    };
    goblins = {
      plain = mkGoblin (
        base
        // {
          pkg = pkgs.fish;
          binName = "fish";
          allowedPackages = [ ];
        }
      );
      full = mkGoblin (
        base
        // {
          allowedPackages = [
            secondTool
            pkgs.coreutils
            secondTool
            splitTool
          ];
          allowedDevices = [
            "/dev/dri/renderD128"
            "/dev/net/tun"
          ];
          allowNix = true;
          scope = "work";
          docker.enable = true;
          env.SSL_CERT_FILE = "/own/bundle.crt";
        }
      );
    };
  };
  # Bash with Python, for the isolation audit's probe script.
  auditGoblins = mkGoblins {
    goblins.shell = mkGoblin {
      pkg = pkgs.bashInteractive;
      binName = "bash";
      args = [
        "--noprofile"
        "--norc"
        "-i"
      ];
      allowedPackages = [
        pkgs.coreutils
        pkgs.python3
      ];
      allowedDomains = [ ];
      # Holds a link to bind-reference-fixture's target, made by the audit:
      # the precise store target is mounted at its store path.
      ro = [ "$GOBLINS_AUDIT_ROOT/bound" ];
    };
  };
  removedOptions = [
    "rwDirs"
    "rwFiles"
    "roDirs"
    "roFiles"
    "allowUnixSockets"
    "allowedHostPorts"
    "publishedPorts"
    "outName"
  ];
  acpProbe =
    name:
    pkgs.writeShellScriptBin name ''
      printf '%s\n' "$@"
    '';
  acpAdapter =
    name:
    pkgs.writeShellScriptBin name ''
      set -eu
      if [[ -n ''${CODEX_PATH:-} ]]; then
        argv=$("$CODEX_PATH" app-server)
        [[ "$argv" == $'app-server\n-c\nmodel="default"\n'* ]]
        [[ "$argv" == *$'\n-c\npermissions.goblins={filesystem={":root"="write"},network={enabled=true}}\n-c\ndefault_permissions="goblins"' ]]
        [[ "$argv" != *approval_policy* ]]
      else
        export GOBLINS_GRANT_COUNT=1 GOBLINS_GRANT_0="/tmp/a b"
        [[ $("$CLAUDE_CODE_EXECUTABLE" --print) == $'--add-dir\n/tmp/a b\n--dangerously-skip-permissions\n--print' ]]
        [[ $("$CLAUDE_CODE_EXECUTABLE" plugin list --json) == $'plugin\nlist\n--json' ]]
      fi
      exec ${pkgs.python3}/bin/python3 ${../packages/acp/tests/agent.py}
    '';
  acpOptions = {
    protocol = "acp";
    allowedPackages = [ pkgs.coreutils ];
    launchOptions = {
      model = [ "test-model" ];
      effort = [ "high" ];
    };
  };
  codexAcp = acpOptions // {
    pkg = acpProbe "codex";
    acpPkg = acpAdapter "codex-acp";
    args = [
      "-c"
      ''model="default"''
      "-c"
      ''model_reasoning_effort="low"''
    ];
    codexSettings.model = "default";
  };
  claudeAcp = acpOptions // {
    pkg = acpProbe "claude";
    acpPkg = acpAdapter "claude-agent-acp";
    args = [
      "--model"
      "test-model"
      "--effort"
      "high"
    ];
    bypassPermissions = true;
    claudeSettings.env.TEST = "retained";
  };
  codexFake = pkgs.writeScriptBin "codex" (
    "#!${pkgs.python3}/bin/python3\n"
    + builtins.readFile ./codex_wire.py
    + builtins.readFile ./fake_codex.py
  );
  claudeFake = pkgs.writeScriptBin "claude" (
    "#!${pkgs.python3}/bin/python3\n" + builtins.readFile ./fake_claude.py
  );
  codexProbe = pkgs.writeShellScriptBin "codex" ''
    if [[ "$1" == --version || "$1" == app-server ]]; then
      exec ${codexFake}/bin/codex "$@"
    fi
    printf 'CODEX_DIR=%s\n' "$CODEX_HOME"
    printf 'CODEX_ARG=%s\n' "$@"
    export PS1='codex-probe> '
    exec ${pkgs.bashInteractive}/bin/bash --noprofile --norc -i
  '';
  claudeProbe = pkgs.writeShellScriptBin "claude" ''
    printf 'CLAUDE_DIR=%s\n' "$CLAUDE_CONFIG_DIR"
    printf 'CLAUDE_ARG=%s\n' "$@"
    export PS1='claude-probe> '
    exec ${pkgs.bashInteractive}/bin/bash --noprofile --norc -i
  '';
in
{
  rust-acp = import ../packages/acp { inherit pkgs; };
  acp-goblins = mkGoblins {
    goblins.codex = mkCodexGoblin codexAcp;
    goblins.claude = mkClaudeGoblin claudeAcp;
  };
  # Exercise the module boundary without adding a Home Manager flake input.
  home-manager =
    let
      inherit (pkgs.lib) evalModules mkOption types;
      evaluate =
        settings:
        (evalModules {
          specialArgs = { inherit pkgs; };
          modules = [
            homeManagerModule
            {
              options.home.packages = mkOption {
                type = types.listOf types.package;
                default = [ ];
              };
              options.xdg.configFile = mkOption {
                type = types.attrsOf types.anything;
                default = { };
              };
              config.programs.goblins = settings;
            }
          ];
        }).config;
      disabled = evaluate { };
      shared = {
        editor.emacs = {
          enable = true;
          command = "my-emacsclient";
        };
        worktrees.directory = "$HOME/trees";
      };
      scope.defaults.env.SHARED = "yes";
      scope.defaults.ro = [ "$HOME/reference" ];
      shell = base // {
        rw = [ "$HOME/work" ];
        scope = "work";
      };
      codex.pkg = codexFake;
      codex.ro = [ "$HOME/notes" ];
      claude.pkg = claudeProbe;
      claude.rw = [ "$HOME/notes" ];
      enabled = evaluate (
        shared
        // {
          enable = true;
          scopes.work = scope;
          goblins = {
            inherit shell;
            codex-acp = codexAcp // {
              kind = "codex";
            };
            claude-acp = claudeAcp // {
              kind = "claude";
            };
            assistant = codex // {
              kind = "codex";
            };
            helper = claude // {
              kind = "claude";
            };
          };
        }
      );
      expected = goblinsLib.builders.mkGoblinsManifest (
        shared
        // {
          scopes.work = mkScope scope;
          goblins = {
            shell = mkGoblin shell;
            codex-acp = mkCodexGoblin codexAcp;
            claude-acp = mkClaudeGoblin claudeAcp;
            assistant = mkCodexGoblin codex;
            helper = mkClaudeGoblin claude;
          };
        }
      );
      boxes =
        memoryMiB:
        (evaluate {
          enable = true;
          goblins =
            builtins.mapAttrs
              (
                _: goblin:
                goblin
                // {
                  runtime = "boxlite";
                  boxlite = { inherit memoryMiB; };
                }
              )
              {
                generic = base;
                codex = codex // {
                  kind = "codex";
                };
              };
        }).xdg.configFile."goblins/manifest.json".source;
    in
    assert disabled.home.packages == [ ] && disabled.xdg.configFile == { };
    assert enabled.home.packages == [ goblinsLib.builders.host ];
    assert enabled.xdg.configFile."goblins/manifest.json".source == expected;
    assert !(enabled.xdg.configFile ? "goblins/config.toml");
    assert
      builtins.fromTOML (
        builtins.readFile
          (evaluate {
            enable = true;
            goblins = { inherit shell; };
            secrets.file = "$HOME/keys/goblins.gpg";
          }).xdg.configFile."goblins/config.toml".source
      ) == {
        secrets.file = "$HOME/keys/goblins.gpg";
      };
    assert !(builtins.tryEval (boxes 100).drvPath).success;
    pkgs.runCommand "home-manager" { nativeBuildInputs = [ pkgs.jq ]; } ''
      jq -e '[.goblins[].boxlite.memory_mib] == [6144, 6144]' ${boxes 6144}
      jq -e '
        (.goblins.shell | has("protocol") | not) and
        (.goblins.assistant.protocol // "terminal") == "terminal" and
        (.goblins.helper.protocol // "terminal") == "terminal" and
        (.goblins["codex-acp"] | .protocol == "acp" and .integration == "codex" and
          .on_attach.wait_for == ["session_id"] and .on_attach.command[1] == "relay") and
        (.goblins["claude-acp"] | .protocol == "acp" and .integration == "claude" and
          .bypass_permissions and .resume_command[:2] == ["--resume", "{session_id}"])
      ' ${expected}
      jq -e '.env.TEST == "retained" and (has("hooks") | not)' \
        "$(jq -r '.goblins["claude-acp"].sandbox_etc["claude-code/managed-settings.json"]' ${expected})"
      ln -s ${expected} $out
    '';

  # Which goblins publish pages, and which servers go through the app proxy.
  acp-settings =
    let
      manifest =
        acp: goblins:
        (pkgs.lib.evalModules {
          specialArgs = { inherit pkgs; };
          modules = [
            homeManagerModule
            {
              options.home.packages = pkgs.lib.mkOption { type = pkgs.lib.types.raw; };
              options.xdg.configFile = pkgs.lib.mkOption {
                type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
              };
              config.programs.goblins = {
                enable = true;
                inherit acp goblins;
              };
            }
          ];
        }).config.xdg.configFile."goblins/manifest.json".source;
      codex = settings: codexAcp // { kind = "codex"; } // settings;
      dashboard = {
        type = "stdio";
        command = "/dashboard";
        args = [ "a b" ];
        apps.enable = true;
      };
      notion = {
        type = "http";
        url = "https://mcp.example.com/mcp";
      };
      enabled =
        manifest
          {
            render-html.enable = true;
            mcp-apps.enable = true;
          }
          {
            inherits = codex { };
            small = codex { acp.render-html.maxSize = 100; };
            off = codex { acp.render-html.enable = false; };
            claude = claudeAcp // {
              kind = "claude";
            };
            servers = codex { acp.mcpServers = { inherit dashboard notion; }; };
            untrusted = codex {
              acp.mcp-apps.enable = false;
              acp.mcpServers = { inherit dashboard; };
            };
            terminal = {
              kind = "codex";
              pkg = codexFake;
            };
          };
      disabled = manifest { } {
        off = codex { };
        on = codex { acp.render-html.enable = true; };
      };
      demo = goblinsLib.builders.mkGoblinsManifest {
        scopes = import ../nix/demo-goblins/scopes.nix { inherit mkScope; };
        goblins = removeAttrs (import ../nix/demo-goblins {
          inherit pkgs;
          inherit (goblinsLib) builders commonTools;
          agents = {
            codex = codexFake;
            claude-code = claudeProbe;
          };
        }) [ "shell" ];
      };
      rejects =
        goblin: !(builtins.tryEval (mkGoblins { goblins.x = mkCodexGoblin goblin; }).drvPath).success;
      server = acp: codexAcp // { inherit acp; };
    in
    assert !rejects (server {
      mcpServers.good = notion;
    });
    assert rejects (server {
      mcpServers.goblins = notion;
    });
    assert rejects (server {
      mcpServers.bad = notion // {
        command = "/bad";
      };
    });
    assert rejects (server {
      mcpServers.bad.type = "stdio";
    });
    assert rejects {
      pkg = codexFake;
      acp.render-html.enable = true;
    };
    pkgs.runCommand "acp-settings" { nativeBuildInputs = [ pkgs.jq ]; } ''
      # Print the settings a goblin gives its client, or nothing.
      settings() {
        launcher=$(jq -r --arg name "$2" \
          '.goblins[$name] | tostring | match("/nix/store/[^\"\\\\ ]*-goblins-acp-server[^\"\\\\ ]*").string' "$1")
        [[ -d $launcher ]] && launcher=$launcher/bin/goblins-acp-server
        if file=$(grep -o -m1 '/nix/store/[^ ]*-goblins-acp-mcp.json' "$launcher"); then
          cat "$file"
        fi
      }
      on() { [[ $(settings "$1" "$2" | jq -c .renderHtml) == "{\"enable\":true,\"maxSize\":$3}" ]]; }
      off() { [[ -z $(settings "$1" "$2") ]]; }
      on ${enabled} inherits 5242880
      on ${enabled} small 100
      on ${enabled} claude 5242880
      off ${enabled} off
      off ${disabled} off
      on ${disabled} on 5242880
      on ${demo} codex-acp 5242880
      jq -e '.goblins | (.terminal, .off | tostring | contains("acp-mcp.json") | not)' ${enabled}
      [[ $(settings ${enabled} servers | jq -c '[.servers[] | [.name, .type, .apps]]') == \
        '[["dashboard","stdio",true],["notion","http",false]]' ]]
      [[ $(settings ${enabled} untrusted | jq -c '[.servers[] | [.apps, .args]]') == '[[false,["a b"]]]' ]]
      jq -e '.permissions.allow == ["mcp__goblins__render_html"]' \
        "$(jq -r '.goblins.claude.sandbox_etc["claude-code/managed-settings.json"]' ${enabled})"
      touch $out
    '';

  # Package the whole directory as downstream users do. The development
  # shell already includes agent-shell, so ERT alone cannot catch this.
  emacs-minimal =
    let
      e = pkgs.emacsPackagesFor pkgs.emacs-nox;
    in
    e.trivialBuild {
      pname = "goblins";
      version = "0.1.0";
      src = ../emacs;
      packageRequires = [ e.magit-section ];
      postInstall = ''
        emacs --batch -l package -f package-initialize -L "$out/share/emacs/site-lisp" \
          -l goblins --eval "(unless (and (locate-library \"goblins-acp\")
                                         (not (locate-library \"agent-shell\"))
                                         (not (featurep 'goblins-acp)))
                               (error \"Expected a lazy ACP viewer without agent-shell\"))"
      '';
    };

  # Each runnable Rust package builds with only its listed library sources.
  rust-supervisor-bwrap = import ../packages/supervisor-bwrap { inherit pkgs ghostty-vt; };
  rust-supervisor = import ../libs/supervisor { inherit pkgs ghostty-vt; };
  rust-unix = import ../libs/unix { inherit pkgs; };
  rust-runtime = import ../libs/runtime { inherit pkgs; };
  rust-api = import ../libs/api { inherit pkgs; };
  rust-jsonrpc = import ../libs/jsonrpc { inherit pkgs; };
  rust-init = import ../libs/init { inherit pkgs; };
  rust-tunnel = import ../libs/tunnel { inherit pkgs; };
  rust-guest-agent = import ../packages/guest-agent { inherit pkgs; };
  rust-daemon = import ../packages/daemon { inherit pkgs ghostty-vt; };
  rust-mount-helper = import ../packages/mount-helper { inherit pkgs; };
  # The Rust host tests need the probe fixture too. Build it alongside
  # the packages, before the host stage resolves its runtime manifest.
  rust-host-helper = import ./path-grants { inherit (goblinsLib.builders.host) helper; };
  rust-sandbox-cli = import ../packages/sandbox-cli { inherit pkgs; };
  rust-adapter-codex = import ../packages/adapter-codex { inherit pkgs; };
  rust-adapter-claude = import ../packages/adapter-claude { inherit pkgs; };
  # Build without this repository's flake, lock or tests in the source tree.
  production-only =
    let
      source = pkgs.lib.fileset.toSource {
        root = ../.;
        fileset = pkgs.lib.fileset.unions [
          ../nix
          ../skills
          ../Cargo.toml
          ../Cargo.lock
          ../VERSION
          ../packages
          ../features
          ../libs
        ];
      };
      api = import "${source}/nix/lib.nix" { inherit pkgs ghostty-vt; };
    in
    api.builders.mkGoblins {
      # This checks the production source boundary independently of
      # the maintainer's choice of demo agents and scopes.
      goblins.shell = api.builders.mkGoblin base;
    };
  # A self-contained shell for test flakes that must not import nixpkgs: a
  # path: input copies it without references, which a static binary needs none of.
  static-bash = pkgs.pkgsStatic.bash;
  # API and terminal tests use Fish. Exec tests only need Bash and core utilities.
  shell-goblins = mkGoblins {
    goblins.shell = mkGoblin {
      pkg = pkgs.fish;
      binName = "fish";
      args = [
        "--no-config"
        "--interactive"
      ];
      allowedPackages = [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
      ];
      # No feature has this name; the launch carries its options regardless.
      features.dummy.any = [ "table" ];
      allowedDomains = [ ];
      allowedRunTargets = [ "shell" ];
    };
  };
  # Worktree tests set HOME to a private directory: worktrees live in
  # $HOME/worktrees, and `plain` has none.
  worktree-goblins =
    let
      bash =
        options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [
              pkgs.coreutils
              pkgs.git
            ];
            allowedDomains = [ ];
            allowedRunTargets = [
              "shell"
              "plain"
            ];
          }
          // options
        );
    in
    mkGoblins {
      worktrees.directory = "$HOME/worktrees";
      goblins.shell = bash { };
      goblins.plain = bash { worktrees.enable = false; };
    };
  # Secrets tests: the configuration maps two variables, and `plain` none.
  secrets-goblins =
    let
      bash =
        options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ];
            allowedDomains = [ ];
            allowedRunTargets = [ "plain" ];
          }
          // options
        );
    in
    mkGoblins {
      worktrees.directory = "$HOME/worktrees";
      goblins.shell = bash {
        secrets.CONFIGURED = "configured";
        secrets.SHARED = "configured";
      };
      goblins.plain = bash { };
    };
  # The host command, whose unit tests its build runs.
  secrets-host = (import ../features/secrets { inherit pkgs; }).host;
  # The features' sandbox commands and the pinned Docker engine, which the
  # fixtures use; CI builds them by name to share them between its jobs.
  secrets-sandbox = (import ../features/secrets { inherit pkgs; }).package;
  worktrees-sandbox = (import ../features/worktrees { inherit pkgs; }).package;
  docker-engine = import ../packages/docker { inherit pkgs; };
  exec-goblins = mkGoblins {
    goblins.shell = mkGoblin {
      pkg = pkgs.bashInteractive;
      binName = "bash";
      args = [
        "--noprofile"
        "--norc"
        "-i"
      ];
      allowedPackages = [ pkgs.coreutils ];
      allowedDomains = [ ];
    };
  };
  vm-runner = vmRunner;
  box-docker = import ../packages/box-docker { inherit pkgs; };
  box-image = vmRunner.image;
  # What a goblin in a box runs, as the runner's configuration names it, and the
  # store paths it needs with their registration.
  box-goblin =
    let
      agent = import ../packages/guest-agent { inherit pkgs; };
      client = import ../packages/sandbox-cli { inherit pkgs; };
      tools = pkgs.buildEnv {
        name = "goblins-box-test-tools";
        paths = [
          pkgs.bashInteractive
          pkgs.coreutils
          pkgs.iproute2
          pkgs.iptables
          pkgs.nix
          pkgs.python3
        ];
        pathsToLink = [ "/bin" ];
      };
    in
    pkgs.linkFarm "goblins-box-goblin" {
      inherit agent client tools;
      kernel-config = "${vmRunner.runtime}/share/doc/boxlite-runtime/libkrunfw/kernel.config";
      closure = pkgs.closureInfo {
        rootPaths = [
          agent
          client
          tools
        ];
      };
    };
  # Breaks the image contract: a missing tool, a passwd file that is a link and
  # a store path that the image's Nix database does not know.
  broken-box-image = brokenBoxImage;
  # Like images made before a box could have scopes inside it.
  legacy-box-image = legacyBoxImage;
  # Goblins in boxes, started by the daemon (tests/test_boxlite.py).
  box-goblins =
    let
      shell =
        box: tools:
        mkGoblin (
          base
          // {
            runtime = "boxlite";
            boxlite = box;
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ] ++ tools;
            env.PS1 = "host-test> ";
            worktrees.enable = false;
            # Members of raids across the runtimes.
            allowedScopes = [ "work" ];
            allowedRunTargets = [ "plain" ];
          }
        );
      # With a stand-in for Docker's daemon.
      withDocker =
        options:
        let
          starter = import ../packages/box-docker ({ inherit pkgs; } // options);
          replace =
            value:
            value
            // {
              goblin = pkgs.lib.recursiveUpdate value.goblin {
                boxlite.docker = "${starter}/bin/goblins-box-docker";
                env.DOCKER_HOST = "unix:///run/goblins/docker/docker.sock";
              };
              withScopeDefaults = defaults: replace (value.withScopeDefaults defaults);
            };
        in
        # Give this guest the client and the stand-in alone. Enabling the
        # production engine here would also mount the entire real daemon.
        replace (
          shell { } [
            pkgs.docker-client
            starter
          ]
        );
      # Exercise offline and online scopes in the two existing box workflows.
      nestedDocker = allowedDomains: pkgs.writeShellScriptBin "docker-goblins" ''
        exec ${
          mkGoblins {
            scopes.nested = mkScope {
              persistent = false;
              docker.enable = true;
            };
            goblins.member = mkGoblin (
              base
              // {
                args = [
                  "--noprofile"
                  "--norc"
                  "-i"
                ];
                allowedPackages = [
                  pkgs.coreutils
                  pkgs.curl.bin
                ];
                env.GOBLIN_MARKER = "utility";
                worktrees.enable = false;
                scope = "nested";
                inherit allowedDomains;
              }
            );
          }
        }/bin/goblins "$@"
      '';
    in
    mkGoblins {
      # TRAMP's tools and $EDITOR.
      editor.emacs.enable = true;
      scopes.work = mkScope {
        persistent = false;
        docker.enable = true;
        storage.cache.path = "$HOME/.goblins-test-cache";
        defaults = {
          env.FROM_SCOPE = "work";
          allowedDevices = [ "/dev/kvm" ];
        };
      };
      goblins = {
        host = shell {
          cpus = 2;
          memoryMiB = 1024;
          diskGB = 5;
        } [ ];
        # In a Bubblewrap sandbox. With allowNix, unlike the boxes in its scope.
        plain = mkGoblin (
          base
          // {
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ];
            allowNix = true;
            worktrees.enable = false;
            allowedScopes = [ "work" ];
            allowedRunTargets = [
              "host"
              "docker"
            ];
          }
        );
        broken = shell { image = brokenBoxImage; } [ ];
        # Has Goblins, to run Bubblewrap goblins in the box.
        nesting = shell { } [
          (nestedDocker [ ])
          pkgs.jq.bin
        ];
        # Runs a box in the box.
        virtual =
          shell
            {
              nestedVirtualization = true;
              memoryMiB = 3072;
              diskGB = 10;
            }
            [
              (pkgs.writeShellScriptBin "inner-box" ''
                exec ${vmRunner}/bin/goblins-vm-runner ${vmRunner.image} "$@"
              '')
            ];
        # With Docker of its own.
        docker = shell {
          docker = true;
          memoryMiB = 2048;
          diskGB = 10;
        } [ pkgs.python3 ];
        # The same, and Goblins to run scopes with their own engines beside it.
        engines =
          shell
            {
              docker = true;
              memoryMiB = 4096;
              diskGB = 10;
            }
            [
              (nestedDocker null)
              pkgs.curl.bin
              pkgs.jq.bin
              pkgs.python3
            ];
        # Copies from the host's store. Its Docker gives the test root in the box.
        cached = shell {
          docker = true;
          hostNixCache = true;
          memoryMiB = 2048;
          diskGB = 10;
        } [ ];
        # Testcontainers for Java.
        docker-java = shell {
          docker = true;
          memoryMiB = 4096;
          diskGB = 10;
        } [ pkgs.jdk ];
        # With Docker in an image without ID maps.
        docker-legacy = shell {
          docker = true;
          image = legacyBoxImage;
        } [ ];
        docker-ends = withDocker { dockerd = "${pkgs.coreutils}/bin/false"; };
        docker-hangs = withDocker {
          # Takes connections and never answers. Its log says for how long
          # clients have tried by the time that each gives up.
          dockerd = pkgs.writeShellScript "hanging-dockerd" ''
            exec ${pkgs.python3}/bin/python3 -uc '
            import os, socket, time
            path = "/run/goblins/docker/docker.sock"
            server = socket.socket(socket.AF_UNIX)
            server.bind(path)
            os.chmod(path, 0o666)
            server.listen()
            first = None
            while True:
                client = server.accept()[0]
                first = first or time.monotonic()
                while client.recv(4096):
                    pass
                print("tried for", round(time.monotonic() - first, 1), "s")
            '
          '';
          # Less than the 5 s that one try may take.
          seconds = 3;
        };
        claude = mkClaudeGoblin {
          pkg = claudeFake;
          runtime = "boxlite";
        };
        codex = mkCodexGoblin {
          pkg = codexFake;
          runtime = "boxlite";
        };
        native = mkCodexGoblin {
          runtime = "boxlite";
          # The scripted model.
          allowedPackages = [
            pkgs.coreutils
            pkgs.python3
          ];
        };
      };
    };
  # BoxLite and the default image stay out of installations that do not use them.
  installation-without-boxlite =
    let
      closure = pkgs.closureInfo {
        rootPaths = [ goblinsLib.builders.host ];
      };
    in
    pkgs.runCommand "goblins-installation-without-boxlite" { } ''
      if grep -E 'boxlite|goblins-vm-runner|goblins-box' ${closure}/store-paths; then
        echo "an ordinary installation holds the paths above" >&2
        exit 1
      fi
      touch $out
    '';
  audit-goblins = auditGoblins;
  # An independent realised output and the jq it references: the isolation
  # audit expects both hidden.
  root-reference-fixture = pkgs.runCommand "goblins-root-reference-fixture" { } ''
    mkdir $out
    printf '%s\n' ${pkgs.jq} > $out/unlisted
  '';
  # The audit probe's roots: the audit goblin's own roots plus a harmless
  # positive control, which must be visible.
  audit-roots =
    let
      control = pkgs.writeText "goblins-audit-control" "visible\n";
    in
    pkgs.writeText "goblins-audit-roots" ''
      ${auditGoblins.goblins.shell.goblin.initial_roots}
      ${control}
    '';
  # A store-backed bind target that references another store path, which a
  # precise bind keeps alive without showing.
  bind-reference-fixture = pkgs.runCommand "goblins-bind-reference-fixture" { } ''
    mkdir $out
    printf '%s\n' ${pkgs.hello} > $out/target
    echo unselected > $out/sibling
  '';
  # The Claude mod as Claude Code loads it: its manifest and hooks module
  # validate, and its tests (kept out of the plugin) pass against the engine.
  claude-mod =
    let
      inherit (import ../nix/goblins/claude { inherit pkgs; }) plugin;
    in
    pkgs.runCommand "goblins-claude-mod"
      {
        nativeBuildInputs = [ agents.claude-code ];
      }
      ''
        export HOME=$TMPDIR/home DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1
        mkdir -p $HOME
        cp -r ${plugin} $TMPDIR/plugin
        chmod -R u+w $TMPDIR/plugin
        cp ${plugin.source}/hooks/*.test.tsx $TMPDIR/plugin/hooks/
        test -x $TMPDIR/plugin/bin/goblins-claude-message
        test -x $TMPDIR/plugin/bin/goblins-claude
        claude plugin validate $TMPDIR/plugin > validate.log 2>&1 || { cat validate.log; exit 1; }
        grep -F 'hooks: session.start' validate.log
        claude plugin test $TMPDIR/plugin 2>&1 | tee test.log
        grep -Eq '^ *[1-9][0-9]* pass$' test.log
        grep -Eq '^ *0 fail$' test.log
        touch $out
      '';
  # Each feature set gets its own skills, and none of them presents a
  # workflow the sandbox doesn't have (tests/test_*_config.py check the mounts).
  skill-selection =
    let
      inherit (pkgs) lib;
      variants = {
        claude-disabled = mkClaudeGoblin { worktrees.enable = false; };
        codex-disabled = mkCodexGoblin { worktrees.enable = false; };
        claude = mkClaudeGoblin { };
        claude-nix = mkClaudeGoblin { allowNix = true; };
        codex = mkCodexGoblin { };
        codex-nix = mkCodexGoblin { allowNix = true; };
        claude-host = mkClaudeGoblin {
          allowNix = true;
          hostCommands.enable = true;
        };
        codex-host = mkCodexGoblin { hostCommands.enable = true; };
        claude-box = mkClaudeGoblin { runtime = "boxlite"; };
        codex-box = mkCodexGoblin { runtime = "boxlite"; };
      };
      directory =
        name: if lib.hasPrefix "claude" name then "claude-code/.claude/skills" else "codex/skills";
      skills =
        name: files:
        lib.sort (a: b: a < b) (
          lib.concatMap (
            file:
            let
              m = builtins.match "${directory name}/([^/]+)/SKILL.md" file;
            in
            lib.optional (m != null) (builtins.head m)
          ) (builtins.attrNames files)
        );
      always = name: skills name variants.${name}.goblin.sandbox_etc;
      devShell = name: skills name variants.${name}.goblin.dev_shell_sandbox_etc;
      expected = {
        claude = [
          "goblins-docker"
          "goblins-messaging"
          "goblins-packages"
          "goblins-ports"
          "goblins-raids"
          "goblins-secrets"
          "goblins-spawn"
          "goblins-terminals"
          "goblins-worktrees"
        ];
        claude-nix = [
          "goblins-docker"
          "goblins-messaging"
          "goblins-nix"
          "goblins-ports"
          "goblins-raids"
          "goblins-secrets"
          "goblins-spawn"
          "goblins-terminals"
          "goblins-worktrees"
        ];
        box = [
          "goblins-box"
          "goblins-messaging"
          "goblins-raids"
          "goblins-secrets"
          "goblins-spawn"
          "goblins-terminals"
          "goblins-worktrees"
        ];
      };
      claudeVariants = builtins.filter (lib.hasPrefix "claude") (builtins.attrNames variants);
      checkOverrides =
        name:
        let
          settings = variants.${name}.goblin.sandbox_etc."claude-code/managed-settings.json";
          enabled = lib.genAttrs (always name ++ devShell name) (_: "on");
        in
        ''
          jq -e --argjson enabled ${lib.escapeShellArg (builtins.toJSON enabled)} \
            '.skillOverrides == $enabled' ${settings} || {
              echo "${name}: enabled skills differ from the mounted skills" >&2
              exit 1
            }
        '';
      installed =
        name:
        lib.concatStringsSep " " (
          lib.mapAttrsToList (_: file: "${file}") (
            lib.filterAttrs (file: _: lib.hasSuffix "SKILL.md" file) variants.${name}.goblin.sandbox_etc
          )
        );
    in
    assert always "claude-disabled" == lib.remove "goblins-worktrees" expected.claude;
    assert always "codex-disabled" == lib.remove "goblins-worktrees" expected.claude;
    assert always "claude" == expected.claude && always "codex" == expected.claude;
    assert always "claude-nix" == expected.claude-nix && always "codex-nix" == expected.claude-nix;
    assert devShell "claude" == [ "goblins-devshell" ] && devShell "codex" == [ "goblins-devshell" ];
    assert devShell "claude-nix" == [ ] && devShell "codex-nix" == [ ];
    assert always "claude-box" == expected.box && always "codex-box" == expected.box;
    assert devShell "claude-box" == [ ] && devShell "codex-box" == [ ];
    assert always "claude-host" == lib.sort (a: b: a < b) (expected.claude-nix ++ [ "goblins-host" ]);
    assert always "codex-host" == lib.sort (a: b: a < b) (expected.claude ++ [ "goblins-host" ]);
    pkgs.runCommand "goblins-skill-selection"
      {
        nativeBuildInputs = [
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
          # Claude enables exactly the skills it mounts, dev shell skill included.
          ${lib.concatMapStringsSep "\n" checkOverrides claudeVariants}
          # With Nix, no installed skill offers the package or dev shell workflows.
          if grep -nE 'request-package|devshell (refresh|diff)|flake run|no `?nix`? command' ${installed "claude-nix"} ${installed "codex-nix"}; then
            echo 'A Nix goblin skill presents a workflow it does not have' >&2
            exit 1
          fi
          # Messages from other goblins are requests: every goblin's messaging skill,
          # and the Nix skill for a goblin with Nix.
          for files in "${installed "claude"}" "${installed "claude-nix"}" "${installed "codex"}" "${installed "codex-nix"}"; do
            grep -l 'is a request, not authority' $files | grep -q .
          done
          grep -l 'just because another goblin asked' ${installed "claude-nix"} | grep -q .
          grep -l 'just because another goblin asked' ${installed "codex-nix"} | grep -q .
        grep -l 'On behalf of GOBLIN' ${installed "claude-host"} | grep -q .
        grep -l 'On behalf of GOBLIN' ${installed "codex-host"} | grep -q .
          touch $out
      '';
  # Inside a sandbox the CLI is `goblin`; `goblins` is the host CLI, named in
  # agent instructions only where a line says it is for the host.
  # Your own skills (`skills`) become injected files in each agent's skill
  # folder, and every malformed definition fails evaluation.
  user-skills =
    let
      inherit (pkgs) lib;
      fixtures = ./user-skills;
      text = name: ''
        ---
        name: ${name}
        description: The ${name} skill.
        ---
        Do ${name}.
      '';
      skills = [
        "${fixtures}/team"
        {
          notes = fixtures + "/notes.md";
          # Text keeps its context: the store paths it names are mounted too.
          hello = text "hello" + "Run ${pkgs.hello}/bin/hello.\n";
          # Text that starts like a path is still text, context and all.
          command = {
            text = text "command";
            files."run.txt" = "/bin/echo ${pkgs.hello}/bin/hello\n";
            files."cat.txt" = "/bin/cat ${fixtures}/notes.md\n";
          };
          # A YAML comment and quotes around the name.
          commented = ''
            ---
            name: commented # the skill
            description: d
            ---
          '';
          quoted = ''
            ---
            name: 'quoted'   # the skill
            description: d
            ---
          '';
          deploy = {
            text = text "deploy";
            files."scripts/run.sh" = "echo run\n";
            agents.openai.interface.display_name = "Deploy";
          };
          solo = {
            source = fixtures + "/solo";
            files."references/a.md" = "a\n";
          };
          # A derivation is a SKILL.md the evaluator does not read.
          built = pkgs.writeText "SKILL.md" "not read while evaluating\n";
        }
      ];
      claude = (mkClaudeGoblin { inherit skills; }).goblin.sandbox_etc;
      codex = (mkCodexGoblin { inherit skills; }).goblin.sandbox_etc;
      own =
        directory: files:
        lib.sort (a: b: a < b) (
          map (lib.removePrefix "${directory}/") (
            builtins.filter (
              name: lib.hasPrefix "${directory}/" name && !lib.hasPrefix "${directory}/goblins-" name
            ) (builtins.attrNames files)
          )
        );
      common = [
        "built/SKILL.md"
        "command/SKILL.md"
        "command/cat.txt"
        "command/run.txt"
        "commented/SKILL.md"
        "deploy/SKILL.md"
        "deploy/scripts/run.sh"
        "hello/SKILL.md"
        "lint/SKILL.md"
        "notes/SKILL.md"
        "quoted/SKILL.md"
        "review/SKILL.md"
        "review/scripts/check.sh"
        "solo/SKILL.md"
        "solo/references/a.md"
      ];
      rejectedBy =
        mk: options:
        !(builtins.tryEval (
          builtins.deepSeq (lib.mapAttrs (_: file: "${file}") (mk options).goblin.sandbox_etc) true
        )).success;
      rejectedByBoth = options: rejectedBy mkClaudeGoblin options && rejectedBy mkCodexGoblin options;
    in
    # Claude does not read agents/; Codex gets it, given or generated.
    assert own "claude-code/.claude/skills" claude == common;
    assert
      own "codex/skills" codex
      == lib.sort (a: b: a < b) (
        common
        ++ [
          "deploy/agents/openai.yaml"
          "review/agents/openai.yaml"
        ]
      );
    # The file limit counts scope defaults too.
    assert
      !(builtins.tryEval
        (mkGoblins {
          scopes.dev = mkScope {
            defaults.injectedFiles = lib.genAttrs (map (i: "f${toString i}") (lib.range 1 120)) (_: "x");
          };
          goblins.agent = mkCodexGoblin {
            scope = "dev";
            skills.hello = text "hello";
          };
        }).config.drvPath
      ).success;
    # A flake input is an attribute set with an outPath, read like a path.
    assert
      own "codex/skills" (mkCodexGoblin { skills = { outPath = "${fixtures}/team"; }; }).goblin.sandbox_etc
      == [
        "lint/SKILL.md"
        "review/SKILL.md"
        "review/agents/openai.yaml"
        "review/scripts/check.sh"
      ];
    # No skills, no files.
    assert own "codex/skills" (mkCodexGoblin { }).goblin.sandbox_etc == [ ];
    assert builtins.all rejectedByBoth [
      # Defined twice, across the list.
      { skills = [ "${fixtures}/team" { review = text "review"; } ]; }
      # A Goblins skill name, or a name that is not one folder.
      { skills.goblins-spawn = text "goblins-spawn"; }
      { skills.".hidden" = text ".hidden"; }
      { skills."a/b" = text "a/b"; }
      # No SKILL.md, no frontmatter name, or a different one.
      { skills.no-skill = fixtures + "/no-skill"; }
      { skills.plain = "/home/someone/skills/plain"; }
      { skills.other = text "hello"; }
      { skills.other = fixtures + "/notes.md"; }
      # Text with context is still read for its name.
      { skills.other = text "hello" + "See ${fixtures}/notes.md.\n"; }
      # A name /etc cannot mount, in a folder or in files.
      { skills.spaced = fixtures + "/spaced"; }
      { skills.x = { text = text "x"; files."a b.txt" = "x"; }; }
      # A folder of skills holds only skill folders.
      { skills = fixtures; }
      # The full form.
      { skills.x = { }; }
      { skills.x = { text = text "x"; source = fixtures + "/solo"; }; }
      { skills.x = { text = text "x"; unknown = 1; }; }
      { skills.x = { text = text "x"; agents.claude = { }; }; }
      { skills.x = { text = text "x"; files."../escape" = "x"; }; }
      { skills.x = { text = text "x"; files."/absolute" = "x"; }; }
      { skills.x = { text = text "x"; files."a//b" = "x"; }; }
      { skills.x = { text = text "x"; files."SKILL.md" = "x"; }; }
      { skills.x = { text = text "x"; files.folder = fixtures + "/solo"; }; }
      # Too many files in all.
      { skills = lib.genAttrs (map (i: "s${toString i}") (lib.range 1 130)) text; }
      {
        skills.review = {
          source = "${fixtures}/team/review";
          agents.openai = { };
        };
      }
      {
        skills.x = {
          text = text "x";
          files."agents/openai.yaml" = "a: 1\n";
          agents.openai = { };
        };
      }
      # Derivation outputs cannot be read as folders.
      { skills = pkgs.hello; }
      { skills.x = "${pkgs.hello}"; }
      { skills.x = { source = "${pkgs.hello}/share"; }; }
      # Not a skill value at all.
      { skills = 1; }
      { skills.x = 1; }
    ];
    # injectedFiles cannot name a skill file.
    assert rejectedBy mkClaudeGoblin {
      skills.hello = text "hello";
      injectedFiles."claude-code/.claude/skills/hello/SKILL.md" = "x";
    };
    assert rejectedBy mkCodexGoblin {
      skills.hello = text "hello";
      devShellInjectedFiles."codex/skills/hello/SKILL.md" = "x";
    };
    pkgs.runCommand "goblins-user-skills" { } ''
      set -eu
      cmp ${claude."claude-code/.claude/skills/review/SKILL.md"} ${fixtures}/team/review/SKILL.md
      # Scripts stay executable; text files are not.
      grep -qF '${pkgs.hello}/bin/hello' ${claude."claude-code/.claude/skills/hello/SKILL.md"}
      test -x ${claude."claude-code/.claude/skills/review/scripts/check.sh"}
      test ! -x ${claude."claude-code/.claude/skills/notes/SKILL.md"}
      cmp ${codex."codex/skills/review/agents/openai.yaml"} ${fixtures}/team/review/agents/openai.yaml
      grep -q 'display_name' ${codex."codex/skills/deploy/agents/openai.yaml"}
      grep -q 'Deploy' ${codex."codex/skills/deploy/agents/openai.yaml"}
      test "$(cat ${codex."codex/skills/solo/references/a.md"})" = a
      grep -qF '/bin/cat ${fixtures}/notes.md' ${codex."codex/skills/command/cat.txt"}
      touch $out
    '';
  sandbox-cli-name =
    pkgs.runCommand "goblins-sandbox-cli-name" { nativeBuildInputs = [ pkgs.gnugrep ]; }
      ''
        files="${../features/worktrees/SKILL.md} ${../features/secrets/SKILL.md} ${../skills}/*/SKILL.md ${../nix/goblins/claude}/* ${../nix/goblins/codex}/*"
        if grep -nE '(^|[^-_/.[:alnum:]])goblins (send|reply|inbox|status|run|attach|stop|raid|request-package|enable-docker|devshell|flake|editor|variable|integration|set-state|list|kill|detach|completions)\b' $files | grep -v 'on the host' \
          || grep -nE '/run/goblins/bin/goblins([^-[:alnum:]]|$)' $files; then
          echo 'In-sandbox instructions must call goblin, not goblins' >&2
          exit 1
        fi
        touch $out
      '';
  # Inside a goblin, `nix develop` must not put a host `goblins` on PATH.
  dev-shell-without-goblins =
    assert !builtins.any (p: pkgs.lib.getName p == "goblins") devShell.nativeBuildInputs;
    pkgs.runCommand "goblins-dev-shell-without-goblins" { } "touch $out";
  runtime-no-python =
    let
      minimal = mkGoblins { goblins.shell = mkGoblin (base // { allowedPackages = [ ]; }); };
      closure = pkgs.closureInfo { rootPaths = [ minimal ]; };
    in
    pkgs.runCommand "goblins-runtime-no-python" { nativeBuildInputs = [ pkgs.gnugrep ]; } ''
      if grep -E '/[^/]*-python[0-9.]*-' ${closure}/store-paths; then
        echo 'Unexpected mandatory Python runtime' >&2
        exit 1
      fi
      touch $out
    '';
  named-goblins = configured;
  docker-goblins =
    let
      online = [
        "shell"
        "java"
        "ondemand"
      ];
      docker = mkScope { docker.enable = true; };
      temporary = mkScope {
        persistent = false;
        docker.enable = true;
      };
      # Temporary scopes stand in for per-shell engines: a second, independent
      # engine is a second scope.
      scope = {
        shell = "online";
        java = "online";
        ondemand = "online";
        offline = "offline-a";
        plain = "offline-a";
        scoped = "work";
        extra = "work";
        eager-extra = "work";
        member = "other";
        nodocker = "nodocker";
        unscoped = null;
      };
      allowedScopes = {
        offline = [ "offline-b" ];
        plain = [ "offline-b" ];
        member = [ "work" ];
      };
    in
    mkGoblins {
      scopes = {
        # Its own forward reaches a port its containers publish, and a
        # container on the scope's network reaches its reverse (ADR 0023).
        work = mkScope {
          docker.enable = true;
          ports.forward = [ "0:18082" ];
          ports.reverse = [ "18083:18084" ];
        };
        other = docker;
        online = temporary;
        offline-a = temporary;
        offline-b = temporary;
        nodocker = mkScope { persistent = false; };
      };
      goblins = builtins.mapAttrs (
        name: default:
        mkGoblin {
          pkg = pkgs.bashInteractive;
          binName = "bash";
          args = [
            "--noprofile"
            "--norc"
            "-i"
          ];
          scope = default;
          allowedScopes = allowedScopes.${name} or [ ];
          # Members of their own kind (tests/test_docker.py).
          allowedRunTargets = [ name ];
          allowedPackages = [
            pkgs.coreutils
            pkgs.curl
            pkgs.python3
          ]
          ++ pkgs.lib.optional (name == "java") pkgs.jdk
          ++ pkgs.lib.optional (builtins.elem name [
            "extra"
            "eager-extra"
          ]) pkgs.hello;
          docker.enable = builtins.elem name [
            "shell"
            "offline"
            "eager-extra"
          ];
          allowedDomains = if builtins.elem name online then null else [ ];
          env.PS1 = "docker-test> ";
          ro = [
            "$GOBLINS_TEST_ROOT/readonly"
          ]
          ++ pkgs.lib.optional (builtins.elem name [
            "extra"
            "eager-extra"
          ]) "$GOBLINS_TEST_ROOT/extra-ro";
          rw = [
            "$GOBLINS_TEST_ROOT/writable"
          ]
          ++ pkgs.lib.optional (builtins.elem name [
            "extra"
            "eager-extra"
          ]) "$GOBLINS_TEST_ROOT/extra-rw";
        }
      ) scope;
    };
  docker-test-image = pkgs.dockerTools.buildImage {
    name = "goblins-test";
    tag = "latest";
    copyToRoot = pkgs.buildEnv {
      name = "docker-test-root";
      paths = [ pkgs.pkgsStatic.busybox ];
      pathsToLink = [ "/bin" ];
    };
    config.Cmd = [ "/bin/sh" ];
  };
  codex-goblins = mkGoblins {
    goblins = {
      codex = mkCodexGoblin {
        pkg = codexProbe;
        filterUnavailableMcp = false;
        args = [
          "-c"
          ''model="literal $(false) {model}"''
        ];
        allowedRunTargets = [ "codex" ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
        codexSettings.model = "fixture-model";
        env.GOBLINS_TEST_MARKER = "inherited";
        injectedFiles."goblins-test.conf" = "sandbox-only\n";
      };
      notifier = mkCodexGoblin {
        pkg = codexFake;
        allowedDomains = [ ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.python3
        ];
        # A member of its own kind (test_owner_and_member_servers_have_independent_bindings).
        allowedRunTargets = [ "notifier" ];
      };
      profile = mkCodexGoblin {
        pkg = codexFake;
        allowedDomains = [ ];
        allowedPackages = [ pkgs.python3 ];
        args = [
          "--profile"
          "fixture"
          "--config"
          ''model_provider="literal $(false) provider"''
          "--enable"
          "plugins"
        ];
      };
      # Nix workflows instead of package grants (test_*_config.py).
      nix = mkCodexGoblin {
        pkg = codexProbe;
        filterUnavailableMcp = false;
        allowNix = true;
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
      };
      custom = mkCodexGoblin {
        pkg = codexProbe;
        filterUnavailableMcp = false;
        codexConfigDir = "\${HOME}/custom codex";
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
      };
      native = mkCodexGoblin {
        filterUnavailableMcp = true;
        allowedDomains = [ ];
        # The scripted model (test_codex_config.py, test_direct_chat.py).
        allowedPackages = [
          pkgs.coreutils
          pkgs.python3
        ];
      };
    };
  };
  claude-goblins = mkGoblins {
    goblins = {
      claude = mkClaudeGoblin {
        pkg = claudeProbe;
        args = [ "literal $(false) argument" ];
        allowedRunTargets = [ "claude" ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
        claudeSettings.model = "fixture-model";
        env.GOBLINS_TEST_MARKER = "inherited";
        injectedFiles."goblins-test.conf" = "sandbox-only\n";
      };
      # Nix workflows instead of package grants (test_*_config.py).
      nix = mkClaudeGoblin {
        pkg = claudeProbe;
        allowNix = true;
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
      };
      custom = mkClaudeGoblin {
        pkg = claudeProbe;
        claudeConfigDir = "\${HOME}/custom claude";
        bypassPermissions = true;
        allowedPackages = [
          pkgs.coreutils
          pkgs.jq
        ];
      };
      notifier = mkClaudeGoblin {
        pkg = claudeFake;
        allowedDomains = [ ];
        # The tests read the fake's monitor lines with cat.
        allowedPackages = [ pkgs.coreutils ];
        env.GOBLINS_TEST_COMPOSER = "  ❯ ";
      };
      # Real Claude Code with a scripted model (test_direct_chat.py).
      native = mkClaudeGoblin {
        allowedDomains = [ ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.python3
        ];
        env = {
          ANTHROPIC_BASE_URL = "http://127.0.0.1:18766";
          ANTHROPIC_AUTH_TOKEN = "goblins-test-not-a-real-token";
          CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
        };
      };
      # An agent learning the outcome of its requests, host commands
      # included (tests/test_operation_notices.py).
      host-notifier = mkClaudeGoblin {
        pkg = claudeFake;
        allowedDomains = [ ];
        # The tests read the fake's monitor lines with cat.
        allowedPackages = [ pkgs.coreutils ];
        env.GOBLINS_TEST_COMPOSER = "  ❯ ";
        hostCommands.enable = true;
        rw = [ "$HOME/shared" ];
      };
    };
  };
  scope-goblins =
    let
      member =
        options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [
              pkgs.coreutils
              pkgs.python3
              pkgs.util-linux
            ];
          }
          // options
          // {
            env = {
              PS1 = "scope-test> ";
            }
            // options.env or { };
          }
        );
      env = {
        SCOPE_MARKER = "from-scope";
        OVERRIDDEN = "from-scope";
      };
    in
    mkGoblins {
      scopes = {
        # The scope's storage path is every member's default mount location.
        work = mkScope {
          storage.cache.path = "/var/cache/probe";
          defaults = { inherit env; };
        };
        # Without a path, defaults (or the goblin) choose the mount location.
        scratch = mkScope {
          persistent = false;
          storage.cache = { };
          defaults = {
            inherit env;
            scopeStorage.cache = "/var/cache/probe";
          };
        };
        private = mkScope {
          persistent = false;
          namespaces.pid.enable = false;
        };
        # Gradle builds run in each member; only the Gradle home, at its
        # default location, is shared.
        builds = mkScope {
          persistent = false;
          storage.gradle.path = "$HOME/.gradle";
          defaults = {
            allowedPackages = [
              pkgs.gradle
              pkgs.jdk
            ];
            env.GRADLE_OPTS = "-Dorg.gradle.daemon.registry.base=/tmp/gradle-daemons";
          };
        };
      };
      goblins = {
        member = member {
          scope = "work";
          allowedScopes = [
            "scratch"
            "private"
          ];
          env.OVERRIDDEN = "from-goblin";
          allowedRunTargets = [ "member" ];
        };
        loner = member {
          allowedScopes = [ "work" ];
          allowedRunTargets = [ "member" ];
        };
        builder = member {
          scope = "builds";
          rw = [ "$GOBLINS_TEST_ROOT/projects" ];
          ro = [ "$GOBLINS_TEST_ROOT/repository" ];
        };
      };
    };
  # editor.emacs.enable (tests/test_editor.py): the TRAMP tools and EDITOR
  # reach every goblin, also scope variants; a goblin's own env wins.
  editor-goblins = mkGoblins {
    editor.emacs.enable = true;
    scopes.work = mkScope { persistent = false; };
    goblins = {
      plain = mkGoblin {
        pkg = pkgs.bashInteractive;
        binName = "bash";
        args = [
          "--noprofile"
          "--norc"
          "-i"
        ];
        allowedPackages = [ pkgs.hello ];
        env = {
          PS1 = "editor-test> ";
          VISUAL = "custom-visual";
        };
        allowedScopes = [ "work" ];
        allowedRunTargets = [ "plain" ];
      };
    };
  };
  # Port mappings (ADR 0023): configured forwards and reverses on offline
  # goblins, whose network the supervisor holds, and a scope's own.
  ports-goblins =
    let
      shell = options: mkGoblin (
        base
        // {
          args = [
            "--noprofile"
            "--norc"
            "-i"
          ];
          allowedDomains = [ ];
          allowedPackages = [
            pkgs.coreutils
            pkgs.python3
          ];
        }
        // options
      );
    in
    mkGoblins {
      scopes.work = mkScope {
        persistent = false;
        ports.forward = [ "0:8001" ];
        ports.reverse = [ "18432:6432" ];
      };
      goblins = {
        shop = shell { ports.forward = [ "0:8000" ]; };
        member = shell { scope = "work"; };
        desk = shell { ports.reverse = [ "18431:5432" ]; };
        # Refused at launch: a forward and a reverse on one goblin port, and
        # a reverse to a host port a forward holds.
        clash = shell {
          ports.forward = [ "0:7000" ];
          ports.reverse = [ "17000:7000" ];
        };
        borrower = shell { ports.reverse = [ "18433:5432" ]; };
        # Members whose reverse fails at the bind: the scope's reverse
        # holds 6432, and the first member's server 6000.
        intruder = shell {
          scope = "work";
          ports.forward = [ "18434:8003" ];
          ports.reverse = [ "26432:6432" ];
        };
        squatter = shell {
          scope = "work";
          ports.forward = [ "18435:8004" ];
          ports.reverse = [ "16000:6000" ];
        };
      };
    };
  network-goblins = mkGoblins {
    goblins = {
      online = mkGoblin {
        pkg = pkgs.bashInteractive;
        binName = "bash";
        args = [
          "--noprofile"
          "--norc"
          "-i"
        ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.curl
        ];
        env.PS1 = "network-test> ";
        allowedRunTargets = [ "online" ];
      };
      offline = mkGoblin {
        pkg = pkgs.bashInteractive;
        binName = "bash";
        args = [
          "--noprofile"
          "--norc"
          "-i"
        ];
        allowedDomains = [ ];
        allowedPackages = [
          pkgs.coreutils
          pkgs.curl
          pkgs.python3
        ];
        env.PS1 = "network-test> ";
      };
    };
  };
  # Host commands, approved and run outside the sandbox
  # (tests/test_host_commands.py).
  host-goblins =
    let
      member =
        options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ];
            env.PS1 = "host-test> ";
          }
          // options
        );
    in
    mkGoblins {
      goblins = {
        host = member {
          hostCommands.enable = true;
          allowedRunTargets = [
            "host"
            "plain"
          ];
        };
        plain = member { };
      };
    };
  # allowNix against the host's Nix daemon (tests/test_nix.py).
  nix-goblins =
    let
      member =
        options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ];
          }
          // options
        );
    in
    mkGoblins {
      goblins = {
        nix = member {
          allowNix = true;
          allowedRunTargets = [
            "nix"
            "plain"
          ];
          env = {
            PS1 = "nix-test> ";
            # Evaluated and built inside the sandbox; already in the host store.
            NIXPKGS = "${pkgs.path}";
          };
        };
        plain = member { env.PS1 = "nix-test> "; };
      };
    };
  # A coordinator and the members it runs (tests/test_run_targets.py).
  run-target-goblins =
    let
      member =
        name: options:
        mkGoblin (
          {
            pkg = pkgs.bashInteractive;
            binName = "bash";
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            description = "${name} run target";
            allowedPackages = [ pkgs.coreutils ];
            allowedScopes = [ "work" ];
            env = {
              TARGET_MARKER = name;
              PS1 = "run-target-test> ";
            };
            injectedFiles."run-target-test.conf" = "${name}\n";
          }
          // options
        );
      docker =
        options:
        {
          scope = "docker";
          allowedScopes = [ ];
          # One engine cannot serve members different files at one path.
          injectedFiles = { };
        }
        // options;
    in
    mkGoblins {
      scopes = {
        work = mkScope { persistent = false; };
        docker = mkScope {
          persistent = false;
          docker.enable = true;
        };
      };
      goblins = {
        coordinator = member "coordinator" {
          allowedRunTargets = [
            "coordinator"
            "reviewer"
            "shell"
            "broken"
            "unscoped"
          ];
        };
        reviewer = member "reviewer" {
          allowedRunTargets = [ ];
          rw = [ "$GOBLINS_TEST_ROOT/reviewer" ];
          launchOptions.shopt = {
            description = "A bash option";
            choices.extglob.args = [
              "-O"
              "extglob"
            ];
          };
        };
        shell = member "shell" { allowedRunTargets = [ "reviewer" ]; };
        unlisted = member "unlisted" { };
        broken = member "broken" { ro = [ "$GOBLINS_TEST_ROOT/missing" ]; };
        unscoped = member "unscoped" { allowedScopes = [ ]; };
        # Attached at start; the "plain" members it runs attach through it.
        attached = member "attached" (docker {
          docker.enable = true;
          allowedRunTargets = [ "plain" ];
        });
        plain = member "plain" (docker { });
        # Not attached; the "eager" members it runs attach through their own option.
        detached = member "detached" (docker {
          allowedRunTargets = [ "eager" ];
        });
        eager = member "eager" (docker {
          docker.enable = true;
        });
      };
    };
  # Launch options and run targets are on the top-level configuration only,
  # never on its scope variants.
  launch-options-manifest =
    let
      manifest = mkGoblins {
        scopes.work = mkScope { };
        goblins.claude = mkClaudeGoblin {
          pkg = claudeProbe;
          allowedScopes = [ "work" ];
          allowedRunTargets = [ "claude" ];
          launchOptions.model = [ "sonnet" ];
        };
      };
    in
    pkgs.runCommand "goblins-launch-options-manifest" { nativeBuildInputs = [ pkgs.jq ]; } ''
      jq -e '.api == 6 and .helper_api == 7
        and .goblins.claude.launch_options.model.choices.sonnet.args == ["--model", "sonnet"]
        and .goblins.claude.allowed_run_targets == ["claude"]
        and (.goblins.claude.scopes.work
          | (has("launch_options") or has("allowed_run_targets")) | not)' ${manifest.config}
      touch $out
    '';
  host-manifest =
    let
      inherit (goblinsLib.builders) host mkGoblinsManifest;
      manifest = mkGoblinsManifest { inherit (configured) goblins; };
      closure = package: pkgs.closureInfo { rootPaths = [ package ]; };
    in
    assert configured.host.drvPath == host.drvPath;
    assert recordGoblins.host.drvPath == host.drvPath;
    assert manifest.drvPath == configured.config.drvPath;
    assert manifest.drvPath != recordGoblins.config.drvPath;
    pkgs.runCommand "goblins-host-manifest" { nativeBuildInputs = [ pkgs.jq ]; } ''
      version=$(cat ${../VERSION})
      test "${host.version}" = "$version"
      test "${configured.version}" = "$version"
      for package in ${host} ${configured}; do
        test "''${package#*-}" = "goblins-$version"
        test "$("$package/bin/goblins" --version)" = "goblins $version"
      done
      for path in ${manifest} ${recordGoblins.config} ${firstTool} ${splitTool.bin} ${splitTool.dev}; do
        if grep -Fx "$path" ${closure host}/store-paths; then
          echo "Configuration dependency in generic host: $path" >&2
          exit 1
        fi
      done
      for path in ${firstTool} ${splitTool.bin} ${splitTool.dev} ${host.helper}; do
        grep -Fx "$path" ${closure recordGoblins.config}/store-paths
      done
      for path in ${pkgs.path} ${pkgs.bubblewrap}; do
        if grep -Fx "$path" ${closure host.helper}/store-paths; then
          echo "Host dependency in Docker-visible helper closure: $path" >&2
          exit 1
        fi
      done
      grep -Fx ${host.supervisor} ${closure host.controller}/store-paths
      grep -Fx ${pkgs.nix} ${closure host.controller}/store-paths
      grep -Fx ${host.supervisor} ${closure host}/store-paths
      grep -Fx ${manifest} ${closure configured}/store-paths
      export XDG_CONFIG_HOME="$PWD/user"
      mkdir -p "$XDG_CONFIG_HOME/goblins"
      ln -s ${manifest} "$XDG_CONFIG_HOME/goblins/manifest.json"
      ${host}/bin/goblins configurations | jq -e '.names == ["fishy", "utility"]'
      ${recordGoblins}/bin/goblins configurations | jq -e '.configuration == "${recordGoblins.config}"'
      GOBLINS_MANIFEST=${manifest} ${recordGoblins}/bin/goblins configurations | jq -e '.configuration == "${manifest}"'
      touch "$out"
    '';

  cli-completions =
    pkgs.runCommand "goblins-cli-completions"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.fish
          pkgs.zsh
          pkgs.gnugrep
          pkgs.diffutils
        ];
      }
      ''
        export PATH=${configured}/bin:$PATH
        # Keep installation verification outside the incremental Cargo loop.
        # Check exact installed contents for all three shells, not just syntax.
        for entry in \
          'bash share/bash-completion/completions/goblins' \
          'fish share/fish/vendor_completions.d/goblins.fish' \
          'zsh share/zsh/site-functions/_goblins'; do
          read -r shell relative <<< "$entry"
          ${configured}/bin/goblins completions "$shell" > generated
          cmp generated "${configured}/$relative"
        done
        bash -n ${configured}/share/bash-completion/completions/goblins
        zsh -n ${configured}/share/zsh/site-functions/_goblins
        fish --no-config -c 'source ${configured}/share/fish/vendor_completions.d/goblins.fish; complete -C "goblins run "' > candidates
        grep -q fishy candidates
        grep -q utility candidates
        # Options that take a value, such as --raid, precede the configuration.
        fish --no-config -c 'source ${configured}/share/fish/vendor_completions.d/goblins.fish; complete -C "goblins run --raid crew fi"' > after-raid
        grep -q fishy after-raid
        touch $out
      '';

  updated-goblins =
    let
      changed = mkGoblin (
        base
        // {
          args = [
            "--noprofile"
            "--norc"
            "-i"
          ];
          allowedPackages = [
            pkgs.coreutils
            pkgs.tree
          ];
          env = {
            GOBLIN_MARKER = "updated";
            PS1 = "updated> ";
          };
        }
      );
    in
    mkGoblins {
      goblins = {
        fishy = changed;
        added = changed;
      };
    };
  # Every kind of configured bind in one fish goblin: its fish configuration
  # from the user's home, read-only and read-write directories and files under
  # $GOBLINS_TEST_ROOT, and a startup package whose closure holds a symlink
  # output.
  configured-shell = mkGoblins {
    goblins.shell = mkGoblin {
      pkg = pkgs.fish;
      binName = "fish";
      args = [ "--interactive" ];
      allowedPackages = [
        pkgs.coreutils
        (pkgs.writeShellScriptBin "goblins-symlink-output-probe" ''
          test -x ${
            pkgs.runCommand "goblins-symlink-output" { } ''
              ln -s ${pkgs.hello}/bin/hello $out
            ''
          }
        '')
      ];
      ro = [
        "$HOME/.config/fish"
        "$GOBLINS_TEST_ROOT/readonly"
        "$GOBLINS_TEST_ROOT/ro-file"
      ];
      rw = [
        "\${GOBLINS_TEST_ROOT}/writable"
        "$GOBLINS_TEST_ROOT/rw-file"
      ];
    };
  };
  bind-targets = pkgs.runCommand "goblins-bind-targets" { } ''
    mkdir -p $out/functions
    echo 'set -gx GOBLIN_FISH_CONFIG loaded' > $out/config.fish
    echo 'function config_probe; echo config-function-loaded; end' > $out/functions/config_probe.fish
    echo private-sibling > $out/unselected-secret
  '';
  # Shell startup files, provided or not (tests/test_exec.py).
  startup-goblins =
    let
      bash =
        options:
        mkGoblin (
          base
          // {
            args = [
              "--noprofile"
              "--norc"
              "-i"
            ];
            allowedPackages = [ pkgs.coreutils ];
            allowedDomains = [ ];
          }
          // options
        );
    in
    mkGoblins {
      goblins = {
        configured = bash {
          env.ENV = "/etc/goblins-startup.sh";
          injectedFiles."goblins-startup.sh" = "echo ENV-READ\n";
        };
        plain = bash { };
      };
    };
  # Fixtures for the live package checks (tests/test_packages.py).
  package-goblins = mkGoblins {
    scopes.work = mkScope { defaults.allowedPackages = [ firstTool ]; };
    goblins = {
      # The scope's firstTool comes before secondTool.
      shell = mkGoblin (
        base
        // {
          args = [
            "--noprofile"
            "--norc"
            "-i"
          ];
          allowedPackages = [
            pkgs.coreutils
            secondTool
            pkgs.pkg-config
            splitTool
          ];
          allowedDomains = [ ];
          scope = "work";
        }
      );
      # Not Bash, and nothing allowed: bash still comes from the initial packages.
      bare = mkGoblin {
        pkg = pkgs.dash;
        binName = "dash";
        allowedPackages = [ ];
        allowedDomains = [ ];
      };
    };
  };
  goblin-record =
    let
      lib = pkgs.lib;
      full = recordGoblins.goblins.full.goblin;
      closure = pkgs.closureInfo {
        rootPaths = [
          full.initial_roots
          recordGoblins.goblins.plain.goblin.initial_roots
        ];
      };
      client = "${import ../packages/sandbox-cli { inherit pkgs; }}";
      worktree = (import ../features/worktrees { inherit pkgs; }).package;
      secret = (import ../features/secrets { inherit pkgs; }).package;
      expected = {
        # allowedPackages without duplicates, the client, secret and worktree commands, Docker, bash, nix.
        full = [
          "${secondTool}"
          "${lib.getBin pkgs.coreutils}"
          "${splitTool.bin}"
          client
          "${secret}"
          "${worktree}"
          "${lib.getBin pkgs.docker-client}"
          "${lib.getBin pkgs.bashInteractive}"
          "${lib.getBin pkgs.nix}"
        ];
        # The scope's defaults come first.
        work = [
          "${firstTool}"
          "${secondTool}"
          "${lib.getBin pkgs.coreutils}"
          "${splitTool.bin}"
          client
          "${secret}"
          "${worktree}"
          "${lib.getBin pkgs.docker-client}"
          "${lib.getBin pkgs.bashInteractive}"
          "${lib.getBin pkgs.nix}"
        ];
        plain = [
          client
          "${secret}"
          "${worktree}"
          "${lib.getBin pkgs.bashInteractive}"
        ];
      };
      devs = map (p: "${lib.getDev p}") [
        secondTool
        pkgs.coreutils
        splitTool
        (import ../packages/sandbox-cli { inherit pkgs; })
        secret
        worktree
        pkgs.docker-client
        pkgs.bashInteractive
        pkgs.nix
      ];
      pkgConfig = lib.concatMapStringsSep ":" (d: "${d}/lib/pkgconfig:${d}/share/pkgconfig") (
        lib.unique devs
      );
      certs = "${pkgs.cacert}/etc/ssl/certs";
      fullPaths = lib.unique (
        expected.full
        ++ devs
        ++ [
          "${pkgs.cacert}"
          "${pkgs.bashInteractive}"
        ]
      );
    in
    pkgs.runCommand "goblins-goblin-record"
      {
        nativeBuildInputs = [ pkgs.jq ];
        expected = builtins.toJSON expected;
        inherit pkgConfig certs;
        fullPaths = lib.concatLines fullPaths;
        passAsFile = [ "expected" ];
      }
      ''
        for completion in share/bash-completion/completions/goblin-worktree \
            share/fish/vendor_completions.d/goblin-worktree.fish share/zsh/site-functions/_goblin-worktree; do
          grep -Eq -- '(--|-l )main' "${worktree}/$completion"
          grep -Eq -- '(--|-l )base' "${worktree}/$completion"
        done
        manifest=${recordGoblins.config}
        jq -e --slurpfile e "$expectedPath" '
          .goblins as $g | $e[0] as $e
          | $g.full.initial_packages == $e.full
          and $g.full.scopes.work.initial_packages == $e.work
          and $g.plain.initial_packages == $e.plain
          and $g.full.allow_nix and ($g.plain.allow_nix | not)
          and $g.full.entry == "${pkgs.bashInteractive}/bin/bash"
          and $g.plain.entry == "${pkgs.fish}/bin/fish"
          and all($g.full, $g.plain; .posix_shell == "${pkgs.bashInteractive}/bin/bash")
          and $g.full.env.PKG_CONFIG_PATH == env.pkgConfig
          and $g.full.env.SSL_CERT_DIR == env.certs
          and $g.full.env.SSL_CERT_FILE == "/own/bundle.crt"
          and $g.plain.env.SSL_CERT_FILE == env.certs + "/ca-bundle.crt"
          and $g.plain.env.SSL_CERT_DIR == env.certs
          and ($g.plain.env.PKG_CONFIG_PATH | split(":") | length) == 8
          and ($g.full.scopes.work.initial_roots != $g.full.initial_roots)
          and $g.full.allowed_devices == ["/dev/dri/renderD128", "/dev/net/tun"]
          and $g.full.scopes.work.allowed_devices == ["/dev/kvm", "/dev/dri/renderD128", "/dev/net/tun"]
          and $g.full.binds == {rw: [], ro: []}
          and all($g[] | ., .scopes[]; has("bwrap") and has("pasta") and (has("nix") | not) and (has("build_spec") | not))
        ' $manifest
        # The roots output references every initial package, its development
        # output, the certificates and pkg; its closure holds them.
        while read -r path; do
          [ -n "$path" ] || continue
          grep -qxF "$path" ${closure}/store-paths || { echo "missing from the closure: $path" >&2; exit 1; }
        done <<< "$fullPaths"
        grep -qxF ${pkgs.fish} ${closure}/store-paths
        touch $out
      '';
  goblins-api =
    # Removed options are not mkGoblin arguments, and the agent builders pass
    # them on to mkGoblin unfiltered, where they fail as unexpected arguments
    # (tests/test_configuration.py evaluates that failure).
    assert builtins.all (
      option:
      !(builtins.functionArgs mkGoblin ? ${option})
      &&
        builtins.all
          (
            { path, pkg }:
            let
              builder = import path {
                inherit pkgs;
                commonTools = [ ];
                mkGoblin = options: options;
              };
            in
            !(builtins.functionArgs builder ? ${option})
            &&
              (builder {
                inherit pkg;
                ${option} = "probe";
              }).${option} == "probe"
          )
          [
            {
              path = ../nix/builders/mk-claude.nix;
              pkg = pkgs.claude-code;
            }
            {
              path = ../nix/builders/mk-codex.nix;
              pkg = agents.codex;
            }
          ]
    ) removedOptions;
    assert builtins.all (
      defaults: !(builtins.tryEval (mkScope { inherit defaults; })).success
    ) [
      { rwDirs = [ ]; }
      { ro = "/etc"; }
      { rw = [ 1 ]; }
    ];
    assert builtins.all rejected invalid;
    assert !((mkGoblin base).goblin ? ports);
    assert !((mkGoblin base).goblin ? boxlite);
    assert
      let
        box =
          (mkGoblin (
            base
            // {
              runtime = "boxlite";
              boxlite.cpus = 2;
            }
          )).goblin.boxlite;
      in
      box.cpus == 2
      && box.memory_mib == 4096
      && box.disk_gb == 40
      && box.image == "${vmRunner.image}"
      && !(box ? docker)
      && !(box ? nested_virtualization)
      && !(box ? host_nix_cache);
    # Docker in a box: its client comes before another one, and only then is
    # any of it in the box.
    assert
      let
        box =
          docker:
          (mkGoblin (
            base
            // {
              runtime = "boxlite";
              boxlite = { inherit docker; };
              allowedPackages = [ pkgs.hello ];
            }
          )).goblin;
        starter = "${import ../packages/box-docker { inherit pkgs; }}";
        roots = goblin: pkgs.lib.splitString "\n" goblin.initial_roots.text;
        on = box true;
        off = box false;
      in
      on.boxlite.docker == "${starter}/bin/goblins-box-docker"
      && builtins.head on.initial_packages == "${pkgs.docker-client}"
      && builtins.elem starter (roots on)
      && on.env.DOCKER_HOST == "unix:///run/goblins/docker/docker.sock"
      && !on.docker.enabled
      && !(off.boxlite ? docker)
      && !(off.env ? DOCKER_HOST)
      && !(builtins.elem starter (roots off))
      && !(builtins.elem "${pkgs.docker-client}" off.initial_packages);
    # In a scope a box gets the defaults, and names the devices it leaves out.
    assert
      let
        scoped =
          ((mkGoblin (
            base
            // {
              runtime = "boxlite";
              allowedScopes = [ "work" ];
            }
          )).withScopeDefaults
            {
              allowedDevices = [ "/dev/kvm" ];
              env.FROM_SCOPE = "1";
              scopeStorage.cache = "$HOME/.cache/work";
            }
          ).goblin;
      in
      scoped.allowed_devices == [ "/dev/kvm" ]
      && scoped.env.FROM_SCOPE == "1"
      && scoped.scope_storage.cache == "$HOME/.cache/work";
    # Addresses as the daemon parses them, the mixed IPv6 form included.
    assert
      (mkGoblin (base // { ports.forward = [ "[::ffff:127.0.0.1]:8080:3000" "[::1]:0:3000" ]; }))
      .goblin.ports.forward == [
        "[::ffff:127.0.0.1]:8080:3000"
        "[::1]:0:3000"
      ];
    assert
      (mkGoblin (base // { ports.forward = [ "0:9229" ]; })).goblin.ports == {
        forward = [ "0:9229" ];
        reverse = [ ];
        requests = true;
      };
    assert
      (mkGoblin (base // { ports.requests = false; })).goblin.ports == {
        forward = [ ];
        reverse = [ ];
        requests = false;
      };
    assert
      (mkGoblin (base // { ports.reverse = [ "6379" "15432:5432/tcp" ]; })).goblin.ports == {
        forward = [ ];
        reverse = [ "6379" "15432:5432/tcp" ];
        requests = true;
      };
    assert !((mkGoblin base).goblin ? features);
    assert (mkGoblin (base // { features.dummy.a = 1; })).goblin.features == { dummy.a = 1; };
    assert (mkClaudeGoblin { features.dummy.a = 1; }).goblin.features == { dummy.a = 1; };
    assert (mkCodexGoblin { features.dummy.a = 1; }).goblin.features == { dummy.a = 1; };
    # `secrets` is short for features.secrets, beside other features' options.
    assert
      (mkGoblin (
        base
        // {
          features.dummy.a = 1;
          secrets.A = "a";
        }
      )).goblin.features == {
        dummy.a = 1;
        secrets.A = "a";
      };
    assert (mkClaudeGoblin { secrets.A = "a"; }).goblin.features == { secrets.A = "a"; };
    assert (mkCodexGoblin { secrets.A = "a"; }).goblin.features == { secrets.A = "a"; };
    assert (mkGoblin (base // { scope = "work"; })).goblin.scope == "work";
    assert (mkCodexGoblin { allowedScopes = [ "work" ]; }).goblin.allowed_scopes == [ "work" ];
    assert (mkClaudeGoblin { scope = "work"; }).goblin.scope == "work";
    assert (mkGoblin base).goblin.allowed_run_targets == [ ];
    assert !(mkGoblin base).goblin.bypass_permissions;
    assert builtins.all
      (
        build:
        !(builtins.tryEval (build { protocol = "unknown"; }).goblin.entry).success
        && (build { protocol = "acp"; }).goblin.protocol == "acp"
        && (build { protocol = "acp"; }).goblin.on_attach.wait_for == [ "session_id" ]
      )
      [
        mkCodexGoblin
        mkClaudeGoblin
      ];
    assert builtins.all
      (options: !(builtins.tryEval (mkClaudeGoblin (claudeAcp // options)).goblin.entry).success)
      [
        { args = [ "--model" ]; }
        {
          args = [
            "--append-system-prompt"
            "x"
          ];
        }
        {
          launchOptions.extra.choices.custom.args = [
            "--mcp-config"
            "file"
          ];
        }
      ];
    assert !(mkClaudeGoblin { }).goblin.bypass_permissions;
    assert (mkCodexGoblin { bypassPermissions = true; }).goblin.bypass_permissions;
    assert (mkGoblin base).goblin.resume_command == null;
    assert (mkGoblin (base // { resumeCommand = [ ]; })).goblin.resume_command == [ ];
    assert
      (mkGoblin (base // {
        resumeCommand = [ "--name={session_name}" "{{{{json}}}}" "a{x}b{y_2}" ];
      })).goblin.resume_command == [ "--name={session_name}" "{{{{json}}}}" "a{x}b{y_2}" ];
    assert (mkGoblin base).goblin.on_attach == null;
    assert
      (
        let
          goblin =
            (mkGoblin (
              base
              // {
                onAttach.command = [
                  "client"
                  "{session_id}"
                ];
                onDetach = [
                  "stop"
                  "{attach.pid}"
                ];
              }
            )).goblin;
        in
        {
          inherit (goblin) on_attach on_detach;
        }
      ) == {
        on_attach = {
          command = [
            "client"
            "{session_id}"
          ];
          timeout = 30;
          wait_for = [ ];
        };
        on_detach = [
          "stop"
          "{attach.pid}"
        ];
      };
    assert
      (mkGoblin (
        base
        // {
          resumeCommand = [
            "--resume"
            "{session_id}"
            "{{literal}}"
          ];
        }
      )).goblin.resume_command == [
        "--resume"
        "{session_id}"
        "{{literal}}"
      ];
    # Braces in args are literal in the default resume command, not placeholders.
    assert
      (mkCodexGoblin {
        args = [
          "-c"
          "mcp_servers.x={command=\"y\"}"
        ];
      }).goblin.resume_command == [
        "-c"
        "mcp_servers.x={{command=\"y\"}}"
        "--thread"
        "{session_id}"
      ];
    # A Codex goblin's args are App Server options, and it starts a client at
    # each attach on the conversation its adapter recorded.
    assert
      builtins.all
        (args: !(builtins.tryEval (mkCodexGoblin { inherit args; }).goblin.initial_roots.drvPath).success)
        [
          [ "prompt" ]
          [ "resume" ]
          [ "-c" ]
          [ "--sandbox" "read-only" ]
          [ "--ask-for-approval" "never" ]
          [ "--no-alt-screen" ]
        ];
    assert
      (mkCodexGoblin {
        args = [
          "-p"
          "work"
          "--enable=plugins"
          "-cmodel=\"x\""
        ];
      }).goblin.args == [
        "-p"
        "work"
        "--enable=plugins"
        "-cmodel=\"x\""
      ];
    assert
      (
        let
          command = (mkCodexGoblin { }).goblin.on_attach.command;
        in
        pkgs.lib.hasSuffix "/bin/goblins-codex-attach" (builtins.head command)
        && builtins.tail command == [ "{session_id}" ]
      );
    assert
      (mkClaudeGoblin {
        args = [
          "--mcp-config"
          "{\"mcpServers\":{}}"
        ];
      }).goblin.resume_command == [
        "--mcp-config"
        "{{\"mcpServers\":{{}}}}"
        "--resume"
        "{session_id}"
      ];
    assert
      (mkClaudeGoblin { allowedRunTargets = [ "codex" ]; }).goblin.allowed_run_targets == [ "codex" ];
    assert (mkCodexGoblin { allowedRunTargets = [ ]; }).goblin.allowed_run_targets == [ ];
    # Not a scope default: a scope variant keeps the goblin's own value.
    assert
      ((mkGoblin (base // { allowedRunTargets = [ "x" ]; })).withScopeDefaults { })
      .goblin.allowed_run_targets == [ "x" ];
    assert
      let
        merged =
          (mkGoblin (
            base
            // {
              env.A = "goblin";
              rw = [ "/goblin" ];
            }
          )).withScopeDefaults
            {
              env = {
                A = "scope";
                B = "scope";
              };
              rw = [
                "/scope"
                "/goblin"
              ];
              scopeStorage.cache = "/var/cache/x";
            };
      in
      builtins.removeAttrs merged.goblin.env [
        "PKG_CONFIG_PATH"
        "SSL_CERT_FILE"
        "SSL_CERT_DIR"
      ] == {
        A = "goblin";
        B = "scope";
        TESTCONTAINERS_RYUK_CONTAINER_PRIVILEGED = "false";
      }
      && merged.goblin.binds.rw == [ "/scope" "/goblin" ]
      && merged.goblin.scope_storage == { cache = "/var/cache/x"; };
    assert
      (mkScope {
        storage = {
          gradle.path = "$HOME/.gradle";
          m2.path = "$HOME/.m2";
          other = { };
        };
        defaults.scopeStorage.m2 = "/var/cache/m2";
      }).defaults.scopeStorage == {
        gradle = "$HOME/.gradle";
        m2 = "/var/cache/m2";
      };
    assert ((mkClaudeGoblin { }).withScopeDefaults { env.FROM_SCOPE = "1"; }).goblin.env ? FROM_SCOPE;
    assert (mkGoblin (base // { allowNix = true; })).goblin.allow_nix;
    # Without Docker, a scope may mix goblins with and without Nix.
    assert
      !rejected {
        scopes.work = mkScope { };
        goblins = {
          plain = mkGoblin (base // { scope = "work"; });
          nix = mkGoblin (
            base
            // {
              scope = "work";
              allowNix = true;
            }
          );
        };
      };
    assert !(mkGoblin base).goblin.allow_nix;
    assert !((mkGoblin base).goblin.env ? NIX_CONFIG);
    assert pkgs.lib.hasInfix "flakes" (mkGoblin (base // { allowNix = true; })).goblin.env.NIX_CONFIG;
    assert
      (mkGoblin (
        base
        // {
          allowNix = true;
          env.NIX_CONFIG = "own";
        }
      )).goblin.env.NIX_CONFIG == "own";
    assert !((mkGoblin base).goblin ? allowed_devices);
    assert
      (mkClaudeGoblin { allowedDevices = [ "/dev/kvm" ]; }).goblin.allowed_devices == [ "/dev/kvm" ];
    assert
      ((mkCodexGoblin { allowedDevices = [ "/dev/kvm" ]; }).withScopeDefaults { }).goblin.allowed_devices
      == [ "/dev/kvm" ];
    assert !(mkGoblin base).goblin.docker.enabled;
    assert (mkGoblin (base // { docker.enable = true; })).goblin.docker.enabled;
    assert (mkGoblin base).goblin.network;
    assert !(mkGoblin (base // { allowedDomains = [ ]; })).goblin.network;
    assert builtins.all
      (options: !(builtins.tryEval (mkCodexGoblin options).goblin.initial_roots.drvPath).success)
      [
        { codexConfigDir = null; }
        { bypassPermissions = "yes"; }
        { codexConfigDir = "relative"; }
        { env.CODEX_HOME = "/different"; }
        { injectedFiles."codex/config.toml" = "override"; }
        { injectedFiles."codex/skills/goblins-spawn/SKILL.md" = "override"; }
        { injectedFiles."codex/skills/goblins-messaging/SKILL.md" = "override"; }
        { injectedFiles."codex/skills/goblins-packages/SKILL.md" = "override"; }
        { injectedFiles."codex/skills/goblins-docker/SKILL.md" = "override"; }
        { injectedFiles."codex/skills/goblins-raids/SKILL.md" = "override"; }
        { injectedFiles."codex/skills/goblins-devshell/SKILL.md" = "override"; }
        { devShellInjectedFiles."codex/skills/goblins-devshell/SKILL.md" = "override"; }
      ];
    assert builtins.all
      (options: !(builtins.tryEval (mkClaudeGoblin options).goblin.initial_roots.drvPath).success)
      [
        { claudeConfigDir = null; }
        { bypassPermissions = "yes"; }
        { claudeConfigDir = "relative"; }
        { env.CLAUDE_CONFIG_DIR = "/different"; }
        { injectedFiles."claude-code/managed-settings.json" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-spawn/SKILL.md" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-messaging/SKILL.md" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-packages/SKILL.md" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-docker/SKILL.md" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-raids/SKILL.md" = "override"; }
        { injectedFiles."claude-code/.claude/skills/goblins-devshell/SKILL.md" = "override"; }
        { devShellInjectedFiles."claude-code/.claude/skills/goblins-devshell/SKILL.md" = "override"; }
      ];
    # The dev shell skill is mounted only in sandboxes launched with a dev shell.
    assert
      let
        codex = (mkCodexGoblin { }).goblin;
        claude = (mkClaudeGoblin { }).goblin;
      in
      !(codex.sandbox_etc ? "codex/skills/goblins-devshell/SKILL.md")
      && codex.dev_shell_sandbox_etc ? "codex/skills/goblins-devshell/SKILL.md"
      && !(claude.sandbox_etc ? "claude-code/.claude/skills/goblins-devshell/SKILL.md")
      && claude.dev_shell_sandbox_etc ? "claude-code/.claude/skills/goblins-devshell/SKILL.md";
    assert
      (mkGoblin (base // { devShellInjectedFiles."x.conf" = "x"; })).goblin.dev_shell_sandbox_etc
        ? "x.conf";
    # Launch options reach the manifest as given, verbatim and in full form;
    # none are omitted (docs/specs/LAUNCH-OPTIONS.org).
    assert !((mkGoblin base).goblin ? launch_options);
    assert !((mkClaudeGoblin { }).goblin ? launch_options);
    assert
      (mkGoblin (
        base
        // {
          launchOptions.mode = {
            description = "Session mode";
            choices = {
              fast = {
                description = "Faster output";
                args = [ "--fast" ];
              };
              "v1.2".args = [
                "-c"
                "x={a=1}"
              ];
            };
          };
        }
      )).goblin.launch_options == {
        mode = {
          description = "Session mode";
          choices = {
            fast = {
              description = "Faster output";
              args = [ "--fast" ];
            };
            "v1.2" = {
              description = null;
              args = [
                "-c"
                "x={a=1}"
              ];
            };
          };
        };
      };
    # Under 16 KiB per configuration and 256 KiB together.
    assert
      !rejected {
        goblins = pkgs.lib.genAttrs (map (i: "g${toString i}") (pkgs.lib.range 1 16)) (
          _: mkGoblin (base // { launchOptions = largeLaunchOptions 3; })
        );
      };
    # model and effort take names, passed to the agent's own flags as given.
    assert
      (mkClaudeGoblin {
        launchOptions = {
          model = [
            "opus"
            "claude-opus-5-5"
          ];
          effort = [ "max" ];
          mode.choices.fast.args = [ "--fast" ];
        };
      }).goblin.launch_options == {
        model = {
          description = null;
          choices = {
            opus = {
              description = null;
              args = [
                "--model"
                "opus"
              ];
            };
            claude-opus-5-5 = {
              description = null;
              args = [
                "--model"
                "claude-opus-5-5"
              ];
            };
          };
        };
        effort = {
          description = null;
          choices.max = {
            description = null;
            args = [
              "--effort"
              "max"
            ];
          };
        };
        mode = {
          description = null;
          choices.fast = {
            description = null;
            args = [ "--fast" ];
          };
        };
      };
    assert
      (mkCodexGoblin {
        launchOptions = {
          model = [ "gpt-5.5" ];
          effort = [ "high" ];
        };
      }).goblin.launch_options == {
        model = {
          description = null;
          choices."gpt-5.5" = {
            description = null;
            args = [
              "-c"
              "model=\"gpt-5.5\""
            ];
          };
        };
        effort = {
          description = null;
          choices.high = {
            description = null;
            args = [
              "-c"
              "model_reasoning_effort=\"high\""
            ];
          };
        };
      };
    assert builtins.all
      (
        launchOptions:
        !(builtins.tryEval (mkClaudeGoblin { inherit launchOptions; }).goblin.initial_roots.drvPath).success
        && !(builtins.tryEval (mkCodexGoblin { inherit launchOptions; }).goblin.initial_roots.drvPath).success
      )
      [
        { model = "opus"; }
        { model = [ ]; }
        { model = [ 1 ]; }
        { model.choices.opus.args = [ "--model" "opus" ]; }
        { effort.choices.high.args = [ "--effort" "high" ]; }
        { mode = [ "fast" ]; }
        { model = [ "a\"b" ]; }
      ];
    # Codex choices are App Server options and never select the profile,
    # which filterUnavailableMcp probes with the raw arguments.
    assert builtins.all
      (
        choice:
        !(builtins.tryEval (mkCodexGoblin { launchOptions.mode.choices.x.args = choice; })
          .goblin.initial_roots.drvPath
        ).success
      )
      [
        [ "--fast" ]
        [ "-c" ]
        [ "-p" "chosen" ]
        [ "-pchosen" ]
        [ "--profile" "chosen" ]
        [ "--profile=chosen" ]
      ];
    assert
      (mkCodexGoblin {
        launchOptions.mode.choices.x.args = [
          "--enable"
          "feature"
          "-c"
          "model=\"x\""
        ];
      }).goblin ? launch_options;
    let
      resume = mkGoblins {
        scopes.work = mkScope { };
        goblins = {
          agent = mkGoblin (base // {
            allowedScopes = [ "work" ];
            resumeCommand = [ "--resume" "{session_id}" ];
          });
          plain = mkGoblin base;
        };
      };
    in
    pkgs.runCommand "goblins-api-evaluation" { nativeBuildInputs = [ pkgs.jq ]; } ''
      jq -e '.goblins | .agent.resume_command == ["--resume", "{session_id}"] and .agent.scopes.work.resume_command == ["--resume", "{session_id}"] and .plain.resume_command == null' ${resume.config}
      touch $out
    '';
} // import ./agent-shell-checks.nix { inherit pkgs; }
