{
  pkgs,
  mkCodexGoblin,
  commonTools,
  codex,
  demoBox,
}:
# Codex in a BoxLite box, with your login, settings and conversations. See
# docs/guides/BOXLITE.org.
mkCodexGoblin (
  demoBox
  // {
    pkg = codex;
    description = "Codex in a virtual machine with Docker, nested KVM and the host Nix cache (runtime boxlite). Runs every test with nix develop -c just test-merge without host commands.";
    allowedPackages = commonTools ++ [ pkgs.fish ];
    # A scoped owner can launch this box without sharing its Cargo and Nix caches.
    allowedScopes = [ ];
    allowedRunTargets = [
      "claude"
      "codex"
      "codex-acp"
    ];
  }
)
