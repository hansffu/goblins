{ pkgs }:
import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-acp";
  source = ./.;
  nativeBuildInputs = [ pkgs.python3 pkgs.pkg-config ];
  buildInputs = [ pkgs.sqlite ];
  libs = [
    ../../libs/api
    ../../libs/jsonrpc
  ];
}
