{
  pkgs,
  builders,
  commonTools,
  agents,
}:
# Codex and Claude Code in BoxLite boxes, with your login, settings and
# conversations. See docs/guides/BOXLITE.org.
let
  options = {
    runtime = "boxlite";
    allowedPackages = commonTools ++ [ pkgs.fish ];
  };
in
{
  box-codex = builders.mkCodexGoblin (
    options
    // {
      pkg = agents.codex;
      description = "Codex in a virtual machine";
    }
  );
  box-claude = builders.mkClaudeGoblin (
    options
    // {
      pkg = agents.claude-code;
      description = "Claude Code in a virtual machine";
    }
  );
}
