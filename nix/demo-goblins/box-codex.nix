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
  description = "Codex in a virtual machine, with a Docker engine of its own (runtime boxlite); it can also run Goblins inside, with scopes and their Docker";
  runtime = "boxlite";
  boxlite = {
    memoryMiB = 8192;
    # The agent is root in its machine through Docker's socket.
    docker = true;
  };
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
