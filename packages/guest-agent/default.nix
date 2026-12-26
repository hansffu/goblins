{ pkgs }:
(import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-guest-agent";
  source = ./.;
  libs = [
    ../../libs/api
    ../../libs/init
    ../../libs/jsonrpc
    ../../libs/tunnel
    ../../libs/unix
  ];
}).overrideAttrs
  (old: {
    # A runner may encounter an older agent that does not know --mount-store.
    postInstall = old.postInstall + ''
      mkdir -p "$out/libexec"
      ln -s ../bin/goblins-guest-agent "$out/libexec/goblins-mount-store"
    '';
  })
