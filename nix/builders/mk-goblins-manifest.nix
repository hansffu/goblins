{ pkgs, helper }:
let
  inherit (pkgs) lib;
  validate = import ../internal/validate.nix { inherit lib; };
in
{
  goblins,
  scopes ? { },
  docker ? null,
  # editor.emacs.enable: sandboxes open files in the host's Emacs over TRAMP
  # (EDITOR and VISUAL), and get the tools the /goblins: TRAMP method needs.
  editor ? { },
  # directory: where Git worktrees live (DIRECTORY/REPO/NAME), an absolute or
  # $HOME-relative path expanded from the daemon's environment. Null turns
  # worktrees off. See docs/specs/WORKTREES.org.
  worktrees ? { },
}:
let
  fail = message: throw "mkGoblins: ${message}";
  emacs = {
    enable = false;
    command = "emacsclient";
  }
  // (editor.emacs or { });
  # Defaults for every goblin; a goblin's own env still wins.
  editorDefaults = {
    allowedPackages = with pkgs; [
      coreutils
      gnused
      gnugrep
      findutils
      gawk
    ];
    env = {
      EDITOR = "/run/goblins/bin/goblins-editor";
      VISUAL = "/run/goblins/bin/goblins-editor";
    };
  };
  withEditor = value: if emacs.enable then value.withScopeDefaults editorDefaults else value;
  names =
    goblin: lib.unique (lib.optional (goblin.scope != null) goblin.scope ++ goblin.allowed_scopes);
  # One complete configuration per scope: scope defaults are merged in Nix.
  variant =
    name: value: scope:
    let
      definition = scopes.${scope} or (fail "'${name}' references undeclared scope '${scope}'");
      goblin = (value.withScopeDefaults definition.defaults).goblin;
      missing = lib.subtractLists definition.storage (builtins.attrNames goblin.scope_storage);
    in
    if missing != [ ] then
      fail "'${name}' mounts storage not declared by scope '${scope}': ${lib.concatStringsSep ", " missing}"
    else
      builtins.removeAttrs goblin [
        "scope"
        "allowed_scopes"
        "allowed_run_targets"
        # Read from the top-level configuration only.
        "launch_options"
      ];
  # The daemon applies the same bounds.
  allowedRunTargets =
    name: goblin:
    let
      children = goblin.allowed_run_targets;
      undeclared = builtins.filter (child: !(goblins ? ${child})) children;
    in
    if builtins.length children > 64 then
      fail "'${name}' allowedRunTargets lists more than 64 goblins"
    else if builtins.any (child: builtins.stringLength child > 64) children then
      fail "'${name}' allowedRunTargets names must be at most 64 characters"
    else if undeclared != [ ] then
      fail "'${name}' allowedRunTargets references undeclared goblin '${builtins.head undeclared}'"
    else
      children;
  configurations = lib.mapAttrs (
    name: original:
    let
      value = withEditor original;
    in
    if !(builtins.isAttrs original && original ? goblin && original ? withScopeDefaults) then
      fail "'${name}' must be built with mkGoblin"
    else if value.goblin.scope == null && value.goblin.scope_storage != { } then
      fail "'${name}' sets scopeStorage without a default scope"
    else if
      value.goblin.docker.enabled
      && (
        value.goblin.scope == null
        || !builtins.all (scope: scopes.${scope}.docker or true) (names value.goblin)
      )
    then
      fail "'${name}' sets docker.enable, so it needs a default scope and every scope it may join must enable Docker"
    else
      value.goblin
      // {
        scopes = lib.genAttrs (names value.goblin) (variant name value);
        allowed_run_targets = allowedRunTargets name value.goblin;
      }
  ) goblins;
  # The values of `field` among these configurations that may join each scope.
  perScope =
    configurations: field:
    lib.mapAttrs (
      scope: _:
      lib.unique (
        lib.concatMap (
          configuration: lib.optional (configuration.scopes ? ${scope}) configuration.${field}
        ) (builtins.attrValues configurations)
      )
    ) scopes;
  # Members share one network namespace, so they must agree on network policy.
  networks = perScope configurations "network";
  # A shared Docker engine's store view comes from its members, so they must
  # agree on allowNix in a scope with Docker. A box never uses the engine.
  nixAccess = lib.filterAttrs (scope: _: scopes.${scope}.docker) (
    perScope (lib.filterAttrs (_: configuration: !configuration ? boxlite) configurations) "allow_nix"
  );
  # Options count once per configuration against the 1 MiB manifest limit.
  launchOptionBytes = lib.foldl' (
    total: configuration:
    total
    + builtins.stringLength (
      # Omitted when there are none.
      lib.optionalString (configuration ? launch_options) (builtins.toJSON configuration.launch_options)
    )
  ) 0 (builtins.attrValues configurations);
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
    api = 6;
    helper_api = 7;
    worktrees = {
      directory = worktrees.directory or null;
    };
    editor =
      if emacs.enable then
        {
          kind = "emacs";
          inherit (emacs) command;
        }
      else
        null;
    scopes = lib.mapAttrs (
      _: scope:
      {
        inherit (scope)
          persistent
          pid
          storage
          docker
          ;
      }
      # Omitted without mappings, so the definition stays as it was.
      // lib.optionalAttrs (scope.forward != [ ] || scope.reverse != [ ]) {
        ports = { inherit (scope) forward reverse; };
      }
    ) scopes;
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
in
assert validate.goblins goblins;
assert lib.assertMsg
  (
    builtins.isAttrs worktrees
    && builtins.all (name: name == "directory") (builtins.attrNames worktrees)
    && (worktrees.directory or null == null || validate.worktreesDirectory worktrees.directory)
  )
  "mkGoblins: worktrees accepts only directory = null or an absolute or $HOME path outside /nix, /proc, /dev and /run/goblins";
assert lib.assertMsg (
  builtins.isAttrs editor
  && builtins.all (name: name == "emacs") (builtins.attrNames editor)
  && builtins.isAttrs (editor.emacs or { })
  && builtins.all (
    name:
    builtins.elem name [
      "enable"
      "command"
    ]
  ) (builtins.attrNames (editor.emacs or { }))
  && builtins.isBool emacs.enable
  && builtins.isString emacs.command
  && emacs.command != ""
) "mkGoblins: editor accepts only emacs = { enable = BOOL; command = \"emacsclient\"; }";
assert
  docker == null
  || fail "docker.scopes was replaced by scopes = { NAME = mkScope { docker.enable = true; }; }";
assert lib.assertMsg (
  builtins.isAttrs scopes
  && builtins.all (
    name: validate.scopes [ name ] && (scopes.${name}._type or null) == "goblinsScope"
  ) (builtins.attrNames scopes)
) "mkGoblins: scopes must map simple scope names to mkScope results";
assert lib.assertMsg (builtins.all (n: builtins.length n <= 1) (
  builtins.attrValues networks
)) "mkGoblins: members of a scope must have the same allowedDomains network policy";
assert lib.assertMsg (builtins.all (n: builtins.length n <= 1) (
  builtins.attrValues nixAccess
)) "mkGoblins: members of a scope with Docker must have the same allowNix";
assert lib.assertMsg (launchOptionBytes <= 262144)
  "mkGoblins: the launchOptions of all goblins together exceed 256 KiB in the configuration manifest";
config
