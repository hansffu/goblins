{
  pkgs,
  nixpkgs,
  # The flake's dev shell, and its inputs' sources that evaluating it needs.
  devShell,
  sources,
}:
# The options of a box in which `nix develop -c just test-merge` runs every test
# of Goblins, those that start boxes among them. See docs/guides/BOXLITE.org.
{
  runtime = "boxlite";
  boxlite = {
    nestedVirtualization = true;
    # Before the caches below, for what the host has built or fetched already.
    hostNixCache = true;
    # Four jobs in the 4 GB default ran out of memory.
    memoryMiB = 8192;
  };
  # The dev shell then keeps builds, caches and temporary files on the box's own
  # disk (nix/dev-shell.nix), and tests that cannot start a box fail.
  env.GOBLINS_TEST_BOX = "1";
  injectedFiles = {
    # What a file names comes along from the host's store.
    "goblins-dev-shell" = pkgs.lib.concatLines (
      [ "${devShell.inputDerivation}" ] ++ map toString sources
    );
    # The image's settings, and the binary caches that GitHub Actions uses:
    # without them the box would compile Codex. <nixpkgs> is the pinned source:
    # the restricted evaluation of a package request resolves it too, and the
    # image's flake:nixpkgs is a download for each test with a cache of its own.
    "nix/nix.conf" = ''
      build-users-group = nixbld
      experimental-features = nix-command flakes
      nix-path = nixpkgs=${nixpkgs}
      sandbox = true
      sandbox-fallback = false
      extra-substituters = https://cache.numtide.com https://ghostty.cachix.org https://hansffu.cachix.org
      extra-trusted-public-keys = niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g= ghostty.cachix.org-1:QB389yTa6gTyneehvqG58y0WnHjQOqgnA+wBnpWWxns= hansffu.cachix.org-1:M0CtL9sGk1tYPiuCvfum1LDzg9gMrOobtqv3zoCiet0=
    '';
  };
}
