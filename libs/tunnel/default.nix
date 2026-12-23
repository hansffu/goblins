{ pkgs }:
import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-tunnel";
  source = ./.;
  libs = [
    ../api
    ../init
    ../jsonrpc
    ../unix
  ];
}
