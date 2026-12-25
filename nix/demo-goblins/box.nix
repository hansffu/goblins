{
  pkgs,
  mkGoblin,
  commonTools,
  # The flake's dev shell, and its inputs' sources that evaluating it needs.
  devShell,
  sources,
}:
# For developing Goblins in a BoxLite box: `nix develop`, Cargo and a Goblins
# daemon of its own, with nothing asked of the host. See docs/guides/BOXLITE.org.
import ./shell.nix {
  inherit pkgs mkGoblin;
  options = {
    description = "A shell in a virtual machine, for developing Goblins, also its scopes and Docker";
    runtime = "boxlite";
    boxlite = {
      cpus = 8;
      memoryMiB = 8192;
    };
    allowedPackages = commonTools;
    allowedRunTargets = [ ];
    # A box starts with an empty store. What a file names comes along from the
    # host's, so `nix develop` has nothing to download or build.
    injectedFiles."goblins-dev-shell" = pkgs.lib.concatLines (
      [ "${devShell.inputDerivation}" ] ++ map toString sources
    );
  };
}
