{
  pkgs,
  runtimeDirectory,
  adapter,
}:
{
  pkg,
  binName,
  bypassPermissions,
  claudeConfigDir,
  plugin,
}:
let
  inherit (pkgs) lib;
  directory = runtimeDirectory claudeConfigDir;
in
pkgs.writeShellScriptBin binName ''
  export CLAUDE_CONFIG_DIR=${directory}
  export DISABLE_AUTOUPDATER=1
  claude_executable=${lib.escapeShellArg "${pkg}/bin/${binName}"}
  # Without bypassPermissions, Claude Code's own settings choose the
  # permission mode.
  permissions=(${lib.optionalString bypassPermissions "--dangerously-skip-permissions"})
  # A Claude started from inside the goblin's Claude (claude --version, claude
  # -p) is plain Claude Code: it keeps the goblin's wakeup ledger, has no
  # plugin monitor, and its hooks change nothing.
  if [[ -n ''${GOBLINS_CLAUDE_SESSION:-} ]]; then
    export GOBLINS_CLAUDE_SESSION=nested
    exec "$claude_executable" "''${permissions[@]}" "$@"
  fi
  export GOBLINS_CLAUDE_SESSION=main
  # A fresh wakeup ledger for this launch; an earlier launch's monitor exits.
  ${adapter}/bin/goblins-claude start >/dev/null
  # Claude Code asks whether to trust a worktree before any hook runs, even
  # when its checkout is trusted: copy the checkout's trust to the worktree
  # this launch is in. Any failure leaves only that question.
  ${adapter}/bin/goblins-claude trust-worktree
  # The supervisor lists explicit directories once, including any worktree
  # grants. Keep --add-dir before --plugin-dir so it cannot swallow a prompt.
  directories=()
  for ((i=0; i<''${GOBLINS_GRANT_COUNT:-0}; i++)); do
    key=GOBLINS_GRANT_$i
    directories+=(--add-dir "''${!key}")
  done
  exec "$claude_executable" "''${directories[@]}" --plugin-dir ${lib.escapeShellArg plugin} "''${permissions[@]}" "$@"
''
