{ lib }:
let
  fail = message: throw "mkGoblin: ${message}";
  validName = name: builtins.match "[A-Za-z_][A-Za-z0-9_-]*" name != null;
  validScope = name: builtins.isString name && builtins.stringLength name <= 64 && validName name;
  scopes = names: builtins.isList names && builtins.all validScope names && lib.unique names == names;
  validEtcPath =
    path:
    builtins.isString path
    && builtins.all (
      part: part != "." && part != ".." && builtins.match "[A-Za-z0-9_.-]+" part != null
    ) (lib.splitString "/" path);
  # Absolute, or beneath the sandbox home ($HOME, ${HOME} or ~), which is the
  # host user's home path.
  mountPath =
    path:
    builtins.isString path
    && builtins.match "(~|\\$HOME|\\$\\{HOME})?(/[A-Za-z0-9_.@+-]+)+" path != null
    && builtins.all (part: part != "." && part != "..") (lib.splitString "/" path)
    && builtins.all (reserved: path != reserved && !lib.hasPrefix "${reserved}/" path) [
      "/nix"
      "/proc"
      "/dev"
      "/run/goblins"
    ];
  etcFiles =
    files:
    builtins.isAttrs files
    && builtins.all (
      name: validEtcPath name && (builtins.isString files.${name} || lib.isDerivation files.${name})
    ) (builtins.attrNames files);
  storageMounts =
    mounts:
    builtins.isAttrs mounts
    && builtins.all (name: validName name && mountPath mounts.${name}) (builtins.attrNames mounts)
    && lib.unique (builtins.attrValues mounts) == builtins.attrValues mounts;
  # {key} placeholders for recorded variables; {{ and }} are literal braces.
  resumeElement =
    element:
    builtins.isString element
    && builtins.match "([^{}]|\\{\\{|}}|\\{[a-z][a-z0-9_]{0,31}})*" element != null;
  # Attach handlers also accept {attach.pid}.
  handlerElement =
    element:
    builtins.isString element
    && builtins.match "([^{}]|\\{\\{|}}|\\{([a-z][a-z0-9_]{0,31}|attach\\.pid)})*" element != null;
  handler = command: builtins.isList command && command != [ ] && builtins.all handlerElement command;
  variableName = name: builtins.isString name && builtins.match "[a-z][a-z0-9_]{0,31}" name != null;
  # mkGoblin's launchOptions: the bounds and grammars the daemon applies too.
  optionName = name: builtins.match "[A-Za-z_][A-Za-z0-9_-]{0,31}" name != null;
  choiceName = name: builtins.match "[A-Za-z0-9_][A-Za-z0-9._-]{0,63}" name != null;
  optionDescription =
    text:
    text == null
    || builtins.isString text
      && builtins.stringLength text <= 200
      && !lib.hasInfix "\n" text
      && !lib.hasInfix "\r" text;
  onlyKeys = keys: value: builtins.all (name: builtins.elem name keys) (builtins.attrNames value);
  launchChoice =
    choice:
    builtins.isAttrs choice
    && onlyKeys [ "description" "args" ] choice
    && optionDescription (choice.description or null)
    && builtins.isList (choice.args or null)
    && choice.args != [ ]
    && builtins.length choice.args <= 16
    && builtins.all (
      arg: builtins.isString arg && builtins.stringLength arg <= 256 && arg != "--"
    ) choice.args;
  launchOption =
    option:
    builtins.isAttrs option
    && onlyKeys [ "description" "choices" ] option
    && optionDescription (option.description or null)
    && builtins.isAttrs (option.choices or null)
    && option.choices != { }
    && builtins.length (builtins.attrNames option.choices) <= 64
    && builtins.all choiceName (builtins.attrNames option.choices)
    && builtins.all launchChoice (builtins.attrValues option.choices);
  # An IPv4 address as Rust parses one: four decimal octets without leading
  # zeros.
  ipv4 =
    text:
    let
      octets = lib.splitString "." text;
    in
    builtins.length octets == 4
    && builtins.all (
      octet: builtins.match "0|[1-9][0-9]{0,2}" octet != null && lib.toIntBase10 octet <= 255
    ) octets;
  # An IPv6 address as Rust parses one: hexadecimal groups, eight of them
  # or fewer around one "::", the last two optionally written as IPv4.
  ipv6 =
    text:
    let
      halves = lib.splitString "::" text;
      groups = half: if half == "" then [ ] else lib.splitString ":" half;
      all = lib.concatMap groups halves;
      # A dotted IPv4 tail must end the text, after any "::".
      textual = lib.splitString ":" text;
      dotted = lib.hasInfix "." (lib.last textual);
      last = lib.last textual;
      hex = if dotted then lib.init all else all;
      count = builtins.length hex + (if dotted then 2 else 0);
    in
    (
      builtins.length halves == 1 && count == 8
      || builtins.length halves == 2 && count <= 7
    )
    && (!dotted || ipv4 last)
    && builtins.all (group: !lib.hasInfix "." group) (lib.init textual)
    && builtins.all (group: builtins.match "[0-9A-Fa-f]{1,4}" group != null) hex;
  # A port mapping spec, [[ADDR:]HOST:]GOBLIN[/tcp] (ADR 0023); the daemon
  # parses it again and is authoritative.
  portSpec =
    spec:
    let
      parts =
        if builtins.isString spec && builtins.stringLength spec <= 64 then
          builtins.match "((([0-9]+[.]){3}[0-9]+|\\[([0-9A-Fa-f:.]+)]):)?(([0-9]{1,5}):)?([0-9]{1,5})(/tcp)?" spec
        else
          null;
      at = builtins.elemAt parts;
      port = text: text == null || lib.toIntBase10 text <= 65535;
      address =
        if at 0 == null then
          true
        else if at 3 != null then
          ipv6 (at 3)
        else
          ipv4 (at 1);
    in
    parts != null
    && address
    && (at 0 == null || at 4 != null)
    && port (at 5)
    && port (at 6)
    && lib.toIntBase10 (at 6) > 0;
  # A reverse's spec, [HOST:]GOBLIN[/tcp]: no address, as its host side is
  # always the host's 127.0.0.1, and both ports 1-65535.
  reverseSpec =
    spec:
    let
      parts =
        if builtins.isString spec then builtins.match "(([0-9]{1,5}):)?([0-9]{1,5})(/tcp)?" spec else null;
      port =
        text: text == null || lib.toIntBase10 text > 0 && lib.toIntBase10 text <= 65535;
    in
    parts != null && port (builtins.elemAt parts 1) && port (builtins.elemAt parts 2);
  # Forwards and reverses of one goblin or scope, at most 64 together.
  portMappings =
    ports:
    let
      forward = ports.forward or [ ];
      reverse = ports.reverse or [ ];
    in
    builtins.isList forward
    && builtins.isList reverse
    && builtins.length forward + builtins.length reverse <= 64
    && builtins.all portSpec forward
    && builtins.all reverseSpec reverse;
  # What a goblin in a box cannot have, by the name of the setting.
  unsupportedInBox =
    options:
    builtins.attrNames (
      lib.filterAttrs (_: used: used) {
        allowNix = options.allowNix;
        allowedDevices = options.allowedDevices != [ ];
        allowedDomains = options.allowedDomains != null;
        "docker.enable" = options.docker.enable;
        "hostCommands.enable" = options.hostCommands.enable;
        "ports.forward" = options.ports.forward or [ ] != [ ];
        "ports.reverse" = options.ports.reverse or [ ] != [ ];
      }
    );
  between =
    low: high: value:
    builtins.isInt value && value >= low && value <= high;
  boxOptions =
    box:
    builtins.isAttrs box
    && onlyKeys [ "image" "cpus" "memoryMiB" "diskGB" "docker" "nestedVirtualization" "hostNixCache" ] box
    && builtins.isBool (box.docker or false)
    && builtins.isBool (box.nestedVirtualization or false)
    && builtins.isBool (box.hostNixCache or false)
    # BoxLite's guest kernel starts at most 16 processors.
    && between 1 16 (box.cpus or 1)
    && between 512 1048576 (box.memoryMiB or 512)
    && between 1 65536 (box.diskGB or 1)
    && (
      !box ? image
      || lib.isDerivation box.image
      || builtins.isPath box.image
      || builtins.isString box.image && lib.hasPrefix "/" box.image
    );
  pathList = paths: builtins.isList paths && builtins.all builtins.isString paths;
  defaultKeys = [
    "allowedPackages"
    "allowedDevices"
    "env"
    "rw"
    "ro"
    "injectedFiles"
    "scopeStorage"
  ];
in
{
  inherit
    scopes
    validName
    storageMounts
    portMappings
    ;
  # Absolute, or beneath the sandbox home like file grants, and outside the
  # paths no mount may cover.
  worktreesDirectory = mountPath;
  scopeDefaults =
    defaults:
    lib.assertMsg (
      builtins.isAttrs defaults
      && builtins.all (name: builtins.elem name defaultKeys) (builtins.attrNames defaults)
    ) "mkScope: defaults accepts only ${lib.concatStringsSep ", " defaultKeys}"
    && lib.assertMsg (
      pathList (defaults.rw or [ ]) && pathList (defaults.ro or [ ])
    ) "mkScope: defaults.rw and defaults.ro must be lists of path strings";
  goblin =
    options:
    let
      inherit (options)
        binName
        runtime
        boxlite
        description
        integration
        allowNix
        allowedDomains
        allowedDevices
        rw
        ro
        args
        resumeCommand
        onAttach
        onDetach
        injectedFiles
        devShellInjectedFiles
        env
        docker
        hostCommands
        scope
        allowedScopes
        scopeStorage
        allowedRunTargets
        bypassPermissions
        worktrees
        launchOptions
        ports
        features
        ;
    in
    if !validName binName then
      fail "binName must be a simple executable name"
    else if
      !builtins.isString description
      || description == ""
      || builtins.stringLength description > 256
      || lib.hasInfix "\n" description
      || lib.hasInfix "\r" description
    then
      fail "description must be a nonempty single-line string of at most 256 characters"
    else if
      integration != null
      && !builtins.elem integration [
        "codex"
        "claude"
      ]
    then
      fail "unsupported integration driver"
    else if docker ? defaultScope || docker ? allowedScopes then
      fail "docker.defaultScope and docker.allowedScopes were replaced by scope and allowedScopes; declare the scope with mkScope { docker.enable = true; }"
    else if
      !builtins.isAttrs docker
      || builtins.attrNames docker != [ "enable" ]
      || !builtins.isBool docker.enable
    then
      fail "docker accepts only enable (boolean)"
    else if
      !builtins.isAttrs hostCommands
      || builtins.attrNames hostCommands != [ "enable" ]
      || !builtins.isBool hostCommands.enable
    then
      fail "hostCommands accepts only enable (boolean)"
    else if
      !(
        builtins.isAttrs worktrees
        && builtins.all (name: name == "enable") (builtins.attrNames worktrees)
        && builtins.isBool (worktrees.enable or true)
      )
    then
      fail "worktrees accepts only enable (boolean)"
    else if
      !(
        builtins.isAttrs ports
        && onlyKeys [ "forward" "reverse" "requests" ] ports
        && portMappings ports
        && builtins.isBool (ports.requests or true)
      )
    then
      fail "ports accepts only forward (specs [[ADDR:]HOST:]GOBLIN[/tcp], goblin port 1-65535), reverse (specs [HOST:]GOBLIN[/tcp], ports 1-65535), at most 64 together, and requests (boolean)"
    else if !(builtins.isAttrs features && builtins.all builtins.isAttrs (builtins.attrValues features)) then
      fail "features must map feature names to attribute sets of options"
    else if !builtins.isBool bypassPermissions then
      fail "bypassPermissions must be a boolean"
    # Only an agent has permission prompts to bypass.
    else if bypassPermissions && integration == null then
      fail "bypassPermissions needs an agent goblin (mkClaudeGoblin or mkCodexGoblin)"
    else if !(scope == null || validScope scope) || !scopes allowedScopes then
      fail "scope must be null or a scope name, and allowedScopes a list of unique scope names"
    else if
      !(
        builtins.isList allowedRunTargets
        && builtins.all (name: builtins.isString name && validName name) allowedRunTargets
        && lib.unique allowedRunTargets == allowedRunTargets
      )
    then
      fail "allowedRunTargets must be a list of unique goblin names"
    else if !storageMounts scopeStorage then
      fail "scopeStorage must map storage names to distinct absolute or $HOME paths outside /nix, /proc, /dev and /run/goblins"
    else if !builtins.isBool allowNix then
      fail "allowNix must be a boolean"
    # The host Nix daemon fetches substitutes and fixed-output derivations over
    # the host's network, so an offline goblin with Nix would not be offline.
    else if allowNix && allowedDomains != null then
      fail "allowNix requires allowedDomains = null: the host Nix daemon downloads over the host network"
    else if allowedDomains != null && allowedDomains != [ ] then
      fail "allowedDomains must be null (open) or [] (offline); domain filters are not supported"
    else if !pathList rw || !pathList ro then
      fail "rw and ro must be lists of path strings"
    else if
      !builtins.isList allowedDevices
      || !builtins.all (
        path:
        builtins.isString path
        && builtins.match "/dev(/[^/]+)+" path != null
        && builtins.all (part: part != "." && part != "..") (lib.splitString "/" path)
      ) allowedDevices
    then
      fail "allowedDevices must be a list of absolute device paths under /dev"
    else if !builtins.isList args || !builtins.all builtins.isString args then
      fail "args must be a list of strings"
    else if
      !(
        builtins.isAttrs launchOptions
        && builtins.length (builtins.attrNames launchOptions) <= 16
        && builtins.all optionName (builtins.attrNames launchOptions)
        && builtins.all launchOption (builtins.attrValues launchOptions)
      )
    then
      fail "launchOptions must map at most 16 option names ([A-Za-z_][A-Za-z0-9_-], at most 32 characters) to { description ? null; choices; }, where choices maps 1 to 64 choice names ([A-Za-z0-9_][A-Za-z0-9._-], at most 64 characters) to { description ? null; args; } with 1 to 16 arguments of at most 256 bytes, none of them --, and descriptions are single lines of at most 200 bytes"
    else if launchOptions != { } && builtins.elem "--" args then
      fail "args cannot contain -- when launchOptions is set: chosen arguments follow args"
    else if
      !(
        resumeCommand == null || builtins.isList resumeCommand && builtins.all resumeElement resumeCommand
      )
    then
      fail "resumeCommand must be null or a list of strings whose placeholders are {key} (key: a lowercase letter, then up to 31 lowercase letters, digits or _), with {{ and }} for literal braces"
    else if
      !(
        onAttach == null
        || builtins.isAttrs onAttach
          && builtins.all (name: builtins.elem name [
            "command"
            "timeout"
            "waitFor"
          ]) (builtins.attrNames onAttach)
          && handler (onAttach.command or null)
          && (
            let
              timeout = onAttach.timeout or 30;
            in
            builtins.isInt timeout && timeout >= 1 && timeout <= 3600
          )
          && builtins.isList (onAttach.waitFor or [ ])
          && builtins.all variableName (onAttach.waitFor or [ ])
      )
    then
      fail "onAttach must be null or { command; timeout ? 30; waitFor ? [ ]; }: command a non-empty list of strings whose placeholders are {key} or {attach.pid}, timeout 1 to 3600 seconds, waitFor variable names"
    else if !(onDetach == null || handler onDetach) then
      fail "onDetach must be null or a non-empty list of strings whose placeholders are {key} or {attach.pid}"
    else if onDetach != null && onAttach == null then
      fail "onDetach requires onAttach"
    else if !etcFiles injectedFiles || !etcFiles devShellInjectedFiles then
      fail "injectedFiles and devShellInjectedFiles must map relative /etc file names to text or file derivations"
    else if
      lib.intersectLists (builtins.attrNames injectedFiles) (builtins.attrNames devShellInjectedFiles)
      != [ ]
    then
      fail "injectedFiles and devShellInjectedFiles cannot name the same file"
    # The supervisor's limit (libs/supervisor/src/sandbox_etc.rs), checked on
    # the merged maps, scope defaults and agent helpers' files included.
    else if
      builtins.length (builtins.attrNames injectedFiles ++ builtins.attrNames devShellInjectedFiles)
      > 128
    then
      fail "at most 128 injectedFiles and devShellInjectedFiles files are supported, Goblins' own included"
    else if
      !builtins.isAttrs env
      || !builtins.all (
        name: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null && builtins.isString env.${name}
      ) (builtins.attrNames env)
    then
      fail "env must map environment variable names to literal strings"
    else if
      lib.intersectLists (builtins.attrNames env) [
        "PATH"
        "HOME"
        "SHELL"
        "USER"
        "LOGNAME"
        "PYTHONNOUSERSITE"
      ] != [ ]
    then
      fail "env cannot override PATH, HOME, SHELL, USER, LOGNAME or PYTHONNOUSERSITE"
    else if
      !builtins.elem runtime [
        "bubblewrap"
        "boxlite"
      ]
    then
      fail "runtime must be \"bubblewrap\" or \"boxlite\""
    else if runtime == "bubblewrap" && boxlite != { } then
      fail "boxlite needs runtime = \"boxlite\""
    else if !boxOptions boxlite then
      fail "boxlite accepts only image (a package or an absolute path), cpus (1-16), memoryMiB (at least 512), diskGB (at least 1), docker, nestedVirtualization and hostNixCache (booleans)"
    else if runtime == "boxlite" && unsupportedInBox options != [ ] then
      fail "runtime = \"boxlite\" does not support ${lib.concatStringsSep ", " (unsupportedInBox options)}"
    else if
      boxlite.docker or false
      && lib.intersectLists (builtins.attrNames env) [
        "DOCKER_CONTEXT"
        "DOCKER_HOST"
        "DOCKER_TLS"
        "DOCKER_TLS_VERIFY"
      ] != [ ]
    then
      fail "boxlite.docker sets DOCKER_HOST to the box's own engine, so env cannot set DOCKER_HOST, DOCKER_CONTEXT, DOCKER_TLS or DOCKER_TLS_VERIFY"
    else
      true;

  goblins =
    goblins:
    if !builtins.isAttrs goblins || goblins == { } then
      throw "mkGoblins: goblins must be a nonempty attrset of mkGoblin results"
    else if !builtins.all validName (builtins.attrNames goblins) then
      throw "mkGoblins: goblin names must be simple identifiers"
    else
      true;
}
