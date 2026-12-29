{ pkgs }:
import ../../nix/builders/rust.nix {
  inherit pkgs;
  package = "goblins-acp";
  source = ./.;
  nativeBuildInputs = [ pkgs.python3 ];
  libs = [
    ../../libs/api
    ../../libs/jsonrpc
  ];
}
