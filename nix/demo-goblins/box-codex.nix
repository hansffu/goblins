{
  pkgs,
  mkGoblin,
  commonTools,
  codex,
}:
# Codex in a BoxLite box, as an ordinary program in its terminal: a box does
# not support mkCodexGoblin yet. See docs/guides/BOXLITE.org.
let
  # Codex keeps databases in its home, and file locks do not cross between the
  # box and the host, so its home is in the box and only the login is the
  # host's. Codex follows the link when it renews the login, and replaces the
  # file: that works in a shared folder, but not on a file shared by itself.
  start = pkgs.writeShellScriptBin "codex" ''
    export CODEX_HOME=$HOME/.codex-box
    if [ ! -e "$CODEX_HOME" ]; then
      ${pkgs.coreutils}/bin/mkdir "$CODEX_HOME"
      ${pkgs.coreutils}/bin/ln -s ../.codex/auth.json "$CODEX_HOME/auth.json"
    fi
    # The box is the sandbox.
    exec ${codex}/bin/codex --sandbox danger-full-access "$@"
  '';
in
mkGoblin {
  pkg = start;
  binName = "codex";
  description = "Codex in a virtual machine";
  runtime = "boxlite";
  allowedPackages = commonTools ++ [ pkgs.fish ];
  rw = [ "$HOME/.codex" ];
}
