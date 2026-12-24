{
  pkgs,
  mkCodexGoblin,
  commonTools,
  codex,
}:
# Codex in a BoxLite box, with your login, settings and conversations. See
# docs/guides/BOXLITE.org.
mkCodexGoblin {
  pkg = codex;
  description = "Codex in a virtual machine";
  runtime = "boxlite";
  boxlite.memoryMiB = 8192;
  allowedPackages = commonTools ++ [ pkgs.fish ];
  # Those of the other agents.
  allowedScopes = [
    "goblins-dev"
    "dev"
  ];
  allowedRunTargets = [
    "claude"
    "codex"
  ];
}
