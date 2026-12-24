{ pkgs }:
import ../../nix/builders/rust.nix {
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
}
