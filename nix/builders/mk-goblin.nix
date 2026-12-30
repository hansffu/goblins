{
  pkgs,
  commonTools,
  protocol ? "terminal",
}:
let
  inherit (pkgs) lib;
  validate = import ../internal/validate.nix { inherit lib; };
  client = import ../../packages/sandbox-cli { inherit pkgs; };
  dockerDaemon = import ../../packages/docker { inherit pkgs; };
  # Used only with runtime = "boxlite": nothing else may refer to BoxLite.
  vmRunner = import ../../packages/vm-runner { inherit pkgs; };
  guestAgent = import ../../packages/guest-agent { inherit pkgs; };
  boxDocker = import ../../packages/box-docker { inherit pkgs; };
  # Scope defaults come first; the goblin's own values win on conflicts.
  withDefaults =
    defaults: options:
    let
      list = name: fallback: lib.unique ((defaults.${name} or [ ]) ++ (options.${name} or fallback));
      attrs = name: (defaults.${name} or { }) // (options.${name} or { });
    in
    options
    // {
      allowedPackages = list "allowedPackages" commonTools;
      allowedDevices = list "allowedDevices" [ ];
      rw = list "rw" [ ];
      ro = list "ro" [ ];
      env = attrs "env";
      injectedFiles = attrs "injectedFiles";
      scopeStorage = attrs "scopeStorage";
    };
  mkGoblin =
    {
      pkg,
      binName,
      description ? "${binName} running in a Goblins sandbox",
      # "boxlite" runs the goblin in a virtual machine of its own instead of a
      # Bubblewrap sandbox. See docs/guides/BOXLITE.org.
      runtime ? "bubblewrap",
      # The virtual machine: { image, cpus ? 4, memoryMiB ? 4096, diskGB ? 40,
      # docker ? false, nestedVirtualization ? false, hostNixCache ? false }. image
      # is an OCI layout directory; see docs/guides/BOX-IMAGES.org. docker starts a
      # Docker engine in the machine, which gives the goblin root there.
      # nestedVirtualization gives the machine a /dev/kvm of its own. hostNixCache
      # lets its Nix copy what the host's store has, but not change it.
      boxlite ? { },
      allowedPackages ? commonTools,
      args ? [ ],
      # The agent's arguments when `goblins recreate` resumes its recorded
      # conversation, instead of `args`: {key} is the variable the goblin
      # recorded (`goblin variable set`), {{ and }} are literal braces. Each
      # element stays one argument. Null: a recreated goblin starts afresh.
      resumeCommand ? null,
      # { command, timeout ? 30, waitFor ? [ ] }: run the main command without
      # a terminal for the goblin's whole life, and start `command` on a new
      # terminal at each attach, once every {key} in it and every waitFor name
      # was set during this run (`goblin variable set`), waiting up to timeout
      # seconds. Placeholders work as in resumeCommand.
      onAttach ? null,
      # The argument list run when a detach is requested, before the attached
      # client is stopped; {attach.pid} is that client's process ID. Null:
      # hang up the client.
      onDetach ? null,
      env ? { },
      allowNix ? false,
      allowedDomains ? null,
      allowedDevices ? [ ],
      rw ? [ ],
      ro ? [ ],
      injectedFiles ? { },
      # Mounted like injectedFiles, only in sandboxes launched with a dev shell.
      devShellInjectedFiles ? { },
      integration ? null,
      docker ? { },
      # enable: the goblin may ask the host to run commands outside its
      # sandbox (`goblin host run`), each approved like a package request.
      hostCommands ? { },
      # The agent skips its own permission prompts: Claude Code's
      # --dangerously-skip-permissions, Codex's approval policy "never". Off,
      # Goblins requests no bypass and the agent's own settings decide. Agent
      # goblins only.
      bypassPermissions ? false,
      scope ? null,
      allowedScopes ? [ ],
      scopeStorage ? { },
      # Configurations this one may run as raid members (goblin run); none by default, not
      # even itself. Not a scope default: mkGoblins resolves it once per
      # configuration.
      allowedRunTargets ? [ ],
      # Git worktrees (docs/specs/WORKTREES.org); they need
      # mkGoblins.worktrees.directory. enable: false gives this configuration no
      # worktree folder and no `goblin-worktree` command.
      worktrees ? { },
      # Options a raid owner picks when it runs this configuration (goblin run
      # -o NAME=CHOICE): { NAME = { description ? null; choices.CHOICE =
      # { description ? null; args; }; }; }. A choice's args follow `args`.
      # Not a scope default. See docs/specs/LAUNCH-OPTIONS.org.
      launchOptions ? { },
      # Port mappings (ADR 0023): forward lists specs [[ADDR:]HOST:]GOBLIN and
      # reverse specs [HOST:]GOBLIN made while this goblin runs; requests:
      # false refuses `goblin request-port`.
      ports ? { },
      # Options for features linked into the supervisor (docs/FEATURES.org), by
      # feature name: { NAME = { ... }; }. Only the feature reads its table. It
      # is in the Nix store, so it must not hold secrets.
      features ? { },
      # Secrets (docs/specs/SECRETS.org): { VARIABLE = "secret-name"; }, names
      # and never values. Short for features.secrets.
      secrets ? { },
    }@options:
    let
      worktreeOptions = {
        enable = true;
      }
      // worktrees;
      dockerOptions = {
        enable = false;
      }
      // docker;
      hostCommandOptions = {
        enable = false;
      }
      // hostCommands;
      portOptions = {
        forward = [ ];
        reverse = [ ];
        requests = true;
      }
      // ports;
      inBox = runtime == "boxlite";
      boxOptions = {
        image = vmRunner.image;
        cpus = 4;
        memoryMiB = 4096;
        diskGB = 40;
        docker = false;
        nestedVirtualization = false;
        hostNixCache = false;
      }
      // boxlite;
      dockerInBox = inBox && boxOptions.docker;
      featureOptions = if secrets == { } then features else features // { inherit secrets; };
      # In PATH order; where two provide the same command, the earlier wins.
      initialPackages =
        # The client for the box's engine, also if allowedPackages has another.
        lib.optional dockerInBox pkgs.docker-client
        ++ allowedPackages
        ++ [ client ]
        ++ [ (import ../../features/secrets { inherit pkgs; }).package ]
        ++ lib.optional worktreeOptions.enable (import ../../features/worktrees { inherit pkgs; }).package
        ++ lib.optional dockerOptions.enable pkgs.docker-client
        # bash is on PATH whatever allowedPackages holds.
        ++ [ pkgs.bashInteractive ]
        ++ lib.optional allowNix pkgs.nix;
      outputs = select: lib.unique (map (package: "${select package}") initialPackages);
      binOutputs = outputs lib.getBin;
      devOutputs = outputs lib.getDev;
      # Each development output's two pkg-config directories; Nix cannot tell
      # which exist, and pkg-config skips missing ones.
      pkgConfigPath = lib.concatMapStringsSep ":" (
        dev: "${dev}/lib/pkgconfig:${dev}/share/pkgconfig"
      ) devOutputs;
      # References exactly the initial store view: the launcher roots this
      # output once and mounts its requisites.
      initialRoots = pkgs.writeText "goblin-${binName}-roots" (
        lib.concatLines (
          lib.unique (
            binOutputs
            ++ devOutputs
            ++ [
              "${pkgs.cacert}"
              "${pkg}"
            ]
            ++ lib.optional inBox "${guestAgent}"
            ++ lib.optional dockerInBox "${boxDocker}"
          )
        )
      );
      effectiveEnv = {
        PKG_CONFIG_PATH = pkgConfigPath;
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
        SSL_CERT_DIR = "${pkgs.cacert}/etc/ssl/certs";
        # Ryuk needs the session Docker socket, not a writable sysfs mount.
        # Keep its cleanup enabled without requesting a privileged container.
        TESTCONTAINERS_RYUK_CONTAINER_PRIVILEGED = "false";
      }
      # The sandbox has no /etc/nix: enable the flake CLI. A goblin's own
      # env.NIX_CONFIG wins.
      // lib.optionalAttrs allowNix {
        NIX_CONFIG = "experimental-features = nix-command flakes\naccept-flake-config = false";
      }
      // lib.optionalAttrs dockerInBox {
        # packages/box-docker/start.sh makes it.
        DOCKER_HOST = "unix:///run/goblins/docker/docker.sock";
      }
      // env;
      launchManifest = lib.mapAttrs (_: option: {
        description = option.description or null;
        choices = lib.mapAttrs (_: choice: {
          description = choice.description or null;
          inherit (choice) args;
        }) option.choices;
      }) launchOptions;
      etcFiles = lib.mapAttrs (
        name: value:
        if builtins.isString value then
          pkgs.writeText "goblins-etc-${builtins.baseNameOf name}" value
        else
          value
      );
    in
    assert validate.goblin {
      inherit
        binName
        runtime
        boxlite
        allowNix
        allowedDomains
        allowedDevices
        rw
        ro
        env
        args
        resumeCommand
        onAttach
        onDetach
        description
        integration
        injectedFiles
        devShellInjectedFiles
        scope
        allowedScopes
        scopeStorage
        allowedRunTargets
        bypassPermissions
        launchOptions
        worktrees
        ports
        ;
      features = featureOptions;
      docker = dockerOptions;
      hostCommands = hostCommandOptions;
    };
    assert lib.assertMsg (builtins.stringLength (builtins.toJSON launchManifest) <= 16384)
      "mkGoblin: launchOptions of '${binName}' exceed 16 KiB in the configuration manifest";
    {
      # mkGoblins renders one configuration per scope the goblin may join.
      # A box gets none of the scope's devices: its manifest names them, so
      # that the launch can say so.
      withScopeDefaults =
        defaults:
        let
          devices = lib.unique (defaults.allowedDevices or [ ]);
          value = mkGoblin (withDefaults (removeAttrs defaults [ "allowedDevices" ]) options);
        in
        if inBox && devices != [ ] then
          value // { goblin = value.goblin // { allowed_devices = devices; }; }
        else
          mkGoblin (withDefaults defaults options);
      goblin = {
        allow_nix = allowNix;
        entry = "${pkg}/bin/${binName}";
        posix_shell = "${pkgs.bashInteractive}/bin/bash";
        initial_packages = binOutputs;
        initial_roots = initialRoots;
        binds = {
          inherit rw ro;
        };
        inherit
          args
          description
          integration
          scope
          ;
        allowed_scopes = allowedScopes;
        allowed_run_targets = allowedRunTargets;
        resume_command = resumeCommand;
        on_attach =
          if onAttach == null then
            null
          else
            {
              inherit (onAttach) command;
              timeout = onAttach.timeout or 30;
              wait_for = onAttach.waitFor or [ ];
            };
        on_detach = onDetach;
        scope_storage = scopeStorage;
        env = effectiveEnv;
        client_package = client;
        network = allowedDomains == null;
        host_commands = hostCommandOptions.enable;
        bypass_permissions = bypassPermissions;
        worktrees = {
          inherit (worktreeOptions) enable;
        };
        docker = {
          daemon = "${dockerDaemon}/bin/dockerd";
          client = "${pkgs.docker-client}";
          enabled = dockerOptions.enable;
        };
        sandbox_etc = etcFiles injectedFiles;
        dev_shell_sandbox_etc = etcFiles devShellInjectedFiles;
      }
      # Omitted when empty, so a manifest without options stays readable by
      # a daemon that predates them.
      // lib.optionalAttrs (protocol != "terminal") { inherit protocol; }
      // lib.optionalAttrs (launchOptions != { }) { launch_options = launchManifest; }
      // lib.optionalAttrs (allowedDevices != [ ]) { allowed_devices = lib.unique allowedDevices; }
      # Omitted at the defaults, as launch_options is.
      // lib.optionalAttrs (
        portOptions.forward != [ ] || portOptions.reverse != [ ] || !portOptions.requests
      ) {
        ports = {
          inherit (portOptions) forward reverse requests;
        };
      }
      // lib.optionalAttrs (featureOptions != { }) { features = featureOptions; }
      // lib.optionalAttrs inBox {
        boxlite = {
          runner = "${vmRunner}/bin/goblins-vm-runner";
          guest_agent = "${guestAgent}";
          image = "${boxOptions.image}";
          inherit (boxOptions) cpus;
          memory_mib = boxOptions.memoryMiB;
          disk_gb = boxOptions.diskGB;
        }
        # Omitted when off, as launch_options is.
        // lib.optionalAttrs dockerInBox { docker = "${boxDocker}/bin/goblins-box-docker"; }
        // lib.optionalAttrs boxOptions.nestedVirtualization { nested_virtualization = true; }
        // lib.optionalAttrs boxOptions.hostNixCache { host_nix_cache = true; };
      };
    };
in
mkGoblin
