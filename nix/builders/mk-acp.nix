# Both adapters start an agent inside the same sandbox. Only the relay has a PTY.
{ pkgs, commonTools }:
{
  pkg,
  binName,
  acpPkg,
  directory,
  filterUnavailableMcp ? false,
  box ? false,
  acp ? { },
}:
options:
let
  inherit (pkgs) lib;
  inherit (options) integration;
  bypassPermissions = options.bypassPermissions or false;
  mkGoblin = import ./mk-goblin.nix {
    inherit pkgs commonTools;
    protocol = "acp";
  };
  client = import ../../packages/acp { inherit pkgs; };
  codex = integration == "codex";
  html = ((import ./acp-options.nix { inherit pkgs; }).resolve acp).render-html;
  adapter = if codex then "codex-acp" else "claude-agent-acp";
  executable = lib.escapeShellArg "${pkg}/bin/${binName}";
  # The ACP adapter launches the App Server. Preserve configuration arguments
  # (including literal TOML and MCP overrides) without a shell round trip.
  codexPath = pkgs.writeShellScript "goblins-acp-codex" ''
    set -e
    if [[ $1 == app-server ]]; then
      mapfile -d "" -t overrides < /tmp/goblins-acp-codex/args
      set -- "$@" "''${overrides[@]}"
    fi
    exec ${executable} "$@"
  '';
  claudePath = pkgs.writeShellScript "goblins-acp-claude" ''
    # --add-dir consumes positional arguments, including CLI subcommands.
    if [[ $1 != -* ]]; then
      exec ${executable} "$@"
    fi
    directories=()
    for ((i=0; i<''${GOBLINS_GRANT_COUNT:-0}; i++)); do
      key=GOBLINS_GRANT_$i
      directories+=(--add-dir "''${!key}")
    done
    exec ${executable} "''${directories[@]}" ${lib.optionalString bypassPermissions "--dangerously-skip-permissions"} "$@"
  '';
  setup =
    if codex then
      ''
        export CODEX_HOME=${directory}
        export CODEX_PATH=${codexPath}
        codex_executable=${executable}
        mcp_overrides=()
        ${lib.optionalString filterUnavailableMcp (
          lib.replaceStrings [ "\${coreutils}" "\${jq}" ] [ "${pkgs.coreutils}" "${pkgs.jq}" ] (
            builtins.readFile ../goblins/codex/mcp.sh
          )
        )}
        ${import ../goblins/codex/server-options.nix {
          inherit pkgs;
          runtime = "/tmp/goblins-acp-codex";
          adapter = import ../../packages/adapter-codex { inherit pkgs; };
        }}
        overrides=("''${profile_overrides[@]}" "''${server_overrides[@]}" "''${mcp_overrides[@]}")
        # codex-acp chooses a policy per turn. Use the outer Goblins sandbox
        # without changing the user's approval policy in ordinary sessions.
        ${
          if bypassPermissions then
            ''
              export INITIAL_AGENT_MODE=agent-full-access
              overrides+=(-c 'sandbox_mode="danger-full-access"' -c 'approval_policy="never"')
            ''
          else
            ''
              overrides+=(-c 'permissions.goblins={filesystem={":root"="write"},network={enabled=true}}' -c 'default_permissions="goblins"')
            ''
        }
        ${lib.optionalString box ''
          overrides+=(-c "sqlite_home='$HOME/.goblins-codex'" -c "log_dir='$HOME/.goblins-codex'" --disable memories)
        ''}
        (umask 077; printf '%s\0' "''${overrides[@]}" > /tmp/goblins-acp-codex/args)
      ''
    else
      ''
        export CLAUDE_CONFIG_DIR=${directory}
        export CLAUDE_CODE_EXECUTABLE=${claudePath}
        export DISABLE_AUTOUPDATER=1
      '';
  launcher = pkgs.writeShellScriptBin "goblins-acp-server" ''
    set -e
    resume=()
    if [[ $1 == --resume ]]; then
      resume=(--resume "$2")
      shift 2
    fi
    ${setup}
    exec ${client}/bin/goblins-acp serve --kind ${integration} \
      --adapter ${acpPkg}/bin/${adapter} ${lib.optionalString bypassPermissions "--bypass-permissions"} \
      ${lib.optionalString html.enable "--render-html-max-size ${toString html.maxSize}"} \
      "''${resume[@]}" -- "$@"
  '';
in
mkGoblin (
  options
  // {
    pkg = launcher;
    binName = "goblins-acp-server";
    onAttach = {
      command = [
        "${client}/bin/goblins-acp"
        "relay"
      ];
      waitFor = [ "session_id" ];
    };
  }
)
