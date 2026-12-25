{
  pkgs,
  mkCodexGoblin,
  commonTools,
  codex,
  testBox,
}:
# Codex in a box that can run all of Goblins' tests. It joins no scope: Cargo's
# and Nix's caches rely on file locks, which do not reach the other members.
mkCodexGoblin (
  testBox
  // {
    pkg = codex;
    description = "Codex in a virtual machine for developing Goblins: runs every test itself, also those with boxes, with `nix develop -c just test-merge` and no host commands (runtime boxlite, nested KVM)";
    allowedPackages = commonTools ++ [ pkgs.fish ];
    allowedRunTargets = [
      "claude"
      "codex"
    ];
  }
)
